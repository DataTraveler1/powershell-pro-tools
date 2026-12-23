using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Runtime.ExceptionServices;
using System.Text.Json;
using HostInjection;
using HostInjection.Models;
using NSubstitute;
using PowerShellProTools.Host;
using PowerShellTools.Common.ServiceManagement.DebuggingContract;
using Xunit;

namespace ForkOnly
{
    public sealed class DiscoveryProbe
    {
        [Fact]
        public void Discover()
        {
            var report = Environment.GetEnvironmentVariable("B3_DISCOVERY_REPORT");
            var expected = Environment.GetEnvironmentVariable("B3_EXPECTED_SDK");
            var stage = "sdk";
            string failure = null, smaVersion = null, smaPath = null, modulesError = null;
            var modulePaths = Array.Empty<string>();
            var loadedModules = Array.Empty<object>();
            var assemblies = Array.Empty<Assembly>();
            bool cmdlet = false, command = false, parameter = false, type = false;
            int typeCount = 0;
            try
            {
                var sma = typeof(PowerShell).Assembly;
                smaPath = sma.Location;
                var version = sma.GetName().Version;
                smaVersion = version.ToString();
                Assert.Contains(version.ToString(3), new[] { "7.2.2", "7.2.3" });
                if (!string.IsNullOrEmpty(expected)) Assert.Equal(expected, version.ToString(3));

                stage = "runspace";
                var state = InitialSessionState.CreateDefault();
                state.ImportPSModule(typeof(Variable).Assembly.Location);
                using var runspace = RunspaceFactory.CreateRunspace(state);
                runspace.Open();
                using (var ps = PowerShell.Create())
                {
                    ps.Runspace = runspace;
                    modulePaths = ps.AddScript("$env:PSModulePath").Invoke<string>().Single()
                        .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries);
                }

                try
                {
                    stage = "cmdlet";
                    using (var ps = PowerShell.Create())
                    {
                        ps.Runspace = runspace;
                        ps.AddCommand("Import-Module")
                            .AddParameter("Name", typeof(GetCompletionItemCommand).Assembly.Location)
                            .AddParameter("ErrorAction", ActionPreference.Stop).Invoke();
                        ps.Commands.Clear();
                        var info = ps.AddCommand("Get-Command").AddParameter("Name", "Get-CompletionItem")
                            .AddParameter("CommandType", CommandTypes.Cmdlet).Invoke<CmdletInfo>().Single();
                        cmdlet = info.ImplementingType == typeof(GetCompletionItemCommand);
                        Assert.True(cmdlet, "Unexpected Get-CompletionItem implementation");
                    }

                    // Match the existing fixture's server boundary. The service, pipelines and
                    // completion cmdlet all execute unmodified, including full type enumeration.
                    var server = Substitute.For<IPoshToolsServer>();
                    server.ExecutePowerShellMainRunspace<PSObject>(Arg.Any<string>()).Returns(call =>
                    {
                        var script = call.ArgAt<string>(0);
                        if (script.StartsWith("Get-CompletionItem -Types", StringComparison.Ordinal))
                        {
                            stage = "types";
                            assemblies = AppDomain.CurrentDomain.GetAssemblies();
                        }
                        using var ps = PowerShell.Create();
                        ps.Runspace = runspace;
                        var items = ps.AddScript(script).Invoke<PSObject>(script);
                        if (ps.HadErrors)
                        {
                            var errors = ps.Streams.Error.Select(e =>
                                e.FullyQualifiedErrorId + ": " + e + " " + string.Join(" | ", Causes(e.Exception)));
                            throw new InvalidOperationException(string.Join(" | ", errors.Distinct()));
                        }
                        return items;
                    });
                    var service = new RapidSenseService(server);
                    stage = "cache";
                    ExceptionDispatchInfo typeError = null;
                    try { service.UpdateCache(new RapidSenseOptions()); }
                    catch (Exception ex) when (stage == "types") { typeError = ExceptionDispatchInfo.Capture(ex); }

                    // A type-load failure happens after the command cache was populated.
                    // Exercise that cache too, preserving the original exception if it failed.
                    try
                    {
                        stage = "command";
                        command = service.Complete("-", "Get-", 4).Any(x => x.InsertText == "Get-Variable");
                        Assert.True(command, "Missing Get-Variable completion");
                        stage = "parameter";
                        parameter = service.Complete("-", "Get-Variable -", 14).Any(x => x.InsertText == "-Name");
                        Assert.True(parameter, "Missing -Name completion");
                    }
                    finally
                    {
                        if (typeError != null)
                        {
                            stage = "types";
                            typeError.Throw();
                        }
                    }
                    stage = "types";
                    var types = service.Complete("[", "[", 1).ToArray();
                    typeCount = types.Length;
                    type = types.Any(x => x.InsertText == "System.Type");
                    Assert.True(type, "Missing System.Type completion");
                }
                finally
                {
                    try
                    {
                        using var ps = PowerShell.Create();
                        ps.Runspace = runspace;
                        loadedModules = ps.AddCommand("Get-Module").Invoke<PSModuleInfo>()
                            .OrderBy(m => m.Name, StringComparer.Ordinal).ThenBy(m => m.Path, StringComparer.Ordinal)
                            .Select(m => (object)new { name = m.Name, path = m.Path, version = m.Version.ToString() })
                            .ToArray();
                    }
                    catch (Exception ex) { modulesError = ex.Message; }
                }
                stage = "modules";
                Assert.Null(modulesError);
                Assert.NotEmpty(modulePaths);
                Assert.NotEmpty(loadedModules);
                stage = "complete";
            }
            catch (Exception ex)
            {
                failure = string.Join(" | ", Causes(ex));
                throw;
            }
            finally
            {
                // Diagnose the original snapshot only after the real cmdlet has run. A second
                // GetTypes pass identifies the referring assembly instead of just the missing type.
                var assemblyFailures = new List<object>();
                foreach (var entry in assemblies.OrderBy(a => a.FullName, StringComparer.Ordinal))
                {
                    try { entry.GetTypes(); }
                    catch (Exception ex)
                    {
                        var errors = Causes(ex).Distinct().OrderBy(s => s, StringComparer.Ordinal).ToArray();
                        assemblyFailures.Add(new
                        {
                            assembly = entry.FullName,
                            path = entry.IsDynamic ? "<dynamic>" : entry.Location,
                            pssnapin = errors.Any(IsSnapIn),
                            errors
                        });
                    }
                }
                File.WriteAllText(report, JsonSerializer.Serialize(new
                {
                    success = failure == null, stage, failure, smaVersion, smaPath, modulePaths, loadedModules,
                    modulesError, cmdlet, command, parameter, type, typeCount, pssnapin = IsSnapIn(failure),
                    assemblyCount = assemblies.Length, assemblyFailures
                }, new JsonSerializerOptions { WriteIndented = true }));
            }
        }

        private static bool IsSnapIn(string text) =>
            text?.IndexOf("PSSnapIn", StringComparison.OrdinalIgnoreCase) >= 0;

        private static IEnumerable<string> Causes(Exception error)
        {
            for (var current = error; current != null; current = current.InnerException)
            {
                yield return current.GetType().FullName + ": " + current.Message;
                if (current is ReflectionTypeLoadException load)
                    foreach (var loader in load.LoaderExceptions)
                        if (loader != null) yield return loader.GetType().FullName + ": " + loader.Message;
            }
        }
    }
}
