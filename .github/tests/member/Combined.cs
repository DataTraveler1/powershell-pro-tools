using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Reflection.Emit;
using System.Text.Json;
using System.Text.RegularExpressions;
using HostInjection;
using HostInjection.Models;
using NSubstitute;
using PowerShellProTools.Host;
using PowerShellTools.Common.ServiceManagement.DebuggingContract;
using PowerShellProTools.Host.Refactoring;
using Xunit;

namespace ForkOnly
{
    public class CombinedProbe
    {
        private const string IIS = "Microsoft.IIS.PowerShell.Provider";
        private const string Later = "D4.AfterProvider";
        private static string Env(string name) => Environment.GetEnvironmentVariable(name);

        [Fact]
        public void Discover()
        {
            string mode = Env("D4_MODE"), side = Env("D4_SIDE");
            var sdk = typeof(PowerShell).Assembly.GetName().Version.ToString(3);
            Assert.Equal(Env("SDK"), sdk);
            Assert.Contains(side, new[] { "control", "candidate" });
            string Hover(string marked)
            {
                int cursor = marked.IndexOf('~');
                var pos = new TextPosition { Line = 0, Character = cursor };
                var svc = new HoverService(Substitute.For<IPoshToolsServer>());
                try
                {
                    var result = svc.GetHover(new TextEditorState {
                        Content = marked.Remove(cursor, 1), FileName = @"C:\Hover.ps1", SelectionStart = pos, SelectionEnd = pos
                    });
                    return result?.Markdown;
                }
                catch (ReflectionTypeLoadException ex)
                {
                    if (!ex.LoaderExceptions.Any(x => x != null && x.ToString().Contains("PSSnapIn"))) throw;
                    return "ReflectionTypeLoadException: PSSnapIn";
                }
            }
            var qualifiedBefore = Hover("[System.Math]::A~bs(-1)");
            var shortBefore = Hover("[Math]::A~bs(-1)");
            Assert.Contains("**Signature:**", qualifiedBefore);
            Assert.Contains("**Signature:**", shortBefore);
            var state = InitialSessionState.CreateDefault();
            state.ImportPSModule(typeof(Variable).Assembly.Location);
            using var runspace = RunspaceFactory.CreateRunspace(state);
            runspace.Open();
            using (var ps = PowerShell.Create())
            {
                ps.Runspace = runspace;
                ps.AddCommand("Import-Module").AddParameter("Name", typeof(GetCompletionItemCommand).Assembly.Location)
                    .AddParameter("ErrorAction", ActionPreference.Stop).Invoke();
                ps.Commands.Clear();
                var info = ps.AddCommand("Get-Command").AddParameter("Name", "Get-CompletionItem")
                    .AddParameter("CommandType", CommandTypes.Cmdlet).Invoke<CmdletInfo>().Single();
                Assert.Equal(typeof(GetCompletionItemCommand), info.ImplementingType);
            }

            if (mode == "forced" || mode == "partial")
                Assembly.LoadFrom(Env("D4_DLL"));

            // Use real discovery and the real production pipelines. Capture the assemblies
            // available immediately before the first type enumeration, without loading their types.
            int attempts = 0;
            Assembly[] snapshot = null;
            var server = Substitute.For<IPoshToolsServer>();
            server.ExecutePowerShellMainRunspace<PSObject>(Arg.Any<string>()).Returns(call =>
            {
                var script = call.ArgAt<string>(0);
                if (script.StartsWith("Get-CompletionItem -Types", StringComparison.Ordinal) && ++attempts == 1)
                {
                    Assert.Contains("-IgnoredAssemblies '' -IgnoredTypes ''", script);
                    var assembly = AssemblyBuilder.DefineDynamicAssembly(new AssemblyName("D4Tail"), AssemblyBuilderAccess.Run);
                    assembly.DefineDynamicModule("Tail").DefineType(Later, TypeAttributes.Public).CreateType();
                    snapshot = AppDomain.CurrentDomain.GetAssemblies();
                }

                using var ps = PowerShell.Create();
                ps.Runspace = runspace;
                var items = ps.AddScript(script).Invoke<PSObject>(script);
                if (ps.HadErrors)
                    throw new InvalidOperationException(string.Join(" | ", ps.Streams.Error.Select(e => e + " " + e.Exception)));
                return items;
            });

            var service = new RapidSenseService(server);
            var error = Record.Exception(() => service.UpdateCache(new RapidSenseOptions()));
            Assert.Equal(1, attempts);
            Assert.NotNull(snapshot);
            var name = mode == "partial" ? "D4Partial" : IIS;
            var provider = snapshot.SingleOrDefault(a => string.Equals(a.GetName().Name, name, StringComparison.OrdinalIgnoreCase));
            if (mode == "cold" || mode == "forced" || mode == "partial") Assert.NotNull(provider);
            if (mode == "sdk") Assert.Null(provider);
            if (mode == "forced" || mode == "partial")
                Assert.True(string.Equals(Env("D4_DLL"), provider.Location, StringComparison.OrdinalIgnoreCase));

            var expected = mode == "partial" ? "D4Missing" : "PSSnapIn";
            var usable = Array.Empty<string>();
            var holes = 0;
            if (provider != null)
            {
                if (mode != "partial") Assert.Equal(new Version(10, 0, 0, 0), provider.GetName().Version);
                Assert.True(Array.IndexOf(snapshot, provider) < Array.FindIndex(snapshot, a => a.GetName().Name == "D4Tail"));
                // Require independent evidence of the actual loader failure on both revisions.
                var load = Assert.Throws<ReflectionTypeLoadException>(() => { provider.GetTypes(); });
                Assert.Contains(load.LoaderExceptions, e => e != null && e.ToString().Contains(expected));
                holes = load.Types.Count(t => t == null);
                Assert.True(holes > 0);
                usable = load.Types.Where(t => t?.FullName != null).Select(t => t.FullName).OrderBy(s => s).ToArray();
                Assert.NotEmpty(usable);
                if (mode == "partial")
                {
                    Assert.Equal(1, holes);
                    Assert.Equal(new[] { "D4Fixture.Alpha", "D4Fixture.Beta" }, usable);
                }
            }

            var exclude = "^" + Regex.Escape(name) + ",";
            if (side == "control" && provider != null)
            {
                Assert.NotNull(error);
                Assert.Contains(expected, error.ToString());
                // Only the old code can retry, and only after reproducing the known failure.
                service.UpdateCache(new RapidSenseOptions { IgnoredAssemblies = exclude });
                Assert.Equal(2, attempts);
            }
            else
            {
                Assert.Null(error);
                Assert.Equal(1, attempts);
            }

            Assert.Contains(service.Complete("-", "Get-", 4), x => x.InsertText == "Get-Variable");
            Assert.Contains(service.Complete("-", "Get-Variable -", 14), x => x.InsertText == "-Name");
            var types = service.Complete("[", "[", 1).ToArray();
            Assert.All(types, t =>
            {
                Assert.False(string.IsNullOrEmpty(t.InsertText));
                Assert.Equal(PowerShellToolsPro.Cmdlets.VSCode.CompletionKind.Class, t.CompletionKind);
            });
            var names = types.Select(t => t.InsertText).ToHashSet(StringComparer.Ordinal);
            Assert.Contains("System.Type", names);
            Assert.Contains("System.Management.Automation.PowerShell", names);
            Assert.Contains(Later, names);
            Assert.DoesNotContain("D4Fixture.Broken", names);
            var exports = typeof(PowerShell).Assembly.GetExportedTypes().Select(t => t.FullName).ToArray();
            Assert.Empty(exports.Except(names));

            bool filters = false;
            if (provider != null && side == "candidate")
            {
                Assert.Empty(usable.Except(names));
                if (mode == "forced" || mode == "partial")
                {
                    // Distinguish provider-specific names from names shared with other assemblies.
                    var without = Filter(runspace, "IgnoredAssemblies", exclude);
                    var unique = usable.Except(without).Where(n => n.Contains(".") && !n.StartsWith("<")).ToArray();
                    Assert.True(unique.Length >= 2, "Missing distinct provider completions");
                    var ignored = unique[0];
                    var byType = Filter(runspace, "IgnoredTypes", "^" + Regex.Escape(ignored) + "$");
                    Assert.DoesNotContain(ignored, byType);
                    Assert.Empty(usable.Where(n => n != ignored).Except(byType));
                    Assert.Contains(Later, byType);
                    Assert.Contains("System.Type", without);
                    if (mode == "partial") Assert.Equal(2, unique.Length);
                    filters = true;
                }
            }
            if (mode == "partial" && side == "control") Assert.Empty(usable.Intersect(names));

            if (mode == "cold")
            {
                var file = Env("PSModuleAnalysisCachePath");
                long previous = 0;
                for (int i = 0; i < 35; i++)
                {
                    var cache = new FileInfo(file);
                    var length = cache.Exists ? cache.Length : 0;
                    if (length > 0 && previous == length) break;
                    previous = length;
                    System.Threading.Thread.Sleep(1000);
                }
                Assert.True(new FileInfo(file).Length > 0);
            }
            var qualifiedAfter = Hover("[System.Math]::A~bs(-1)");
            var shortAfter = Hover("[Math]::A~bs(-1)");
            Assert.Equal(qualifiedBefore, qualifiedAfter);
            File.WriteAllText(Env("D4_REPORT"), JsonSerializer.Serialize(new
            {
                qualifiedBefore, shortBefore, qualifiedAfter, shortAfter, side, mode, sdk, attempts, firstPass = error == null, provider = provider?.FullName,
                missing = provider == null ? null : expected, holes, usable, typeCount = types.Length,
                exports = exports.Length, filters
            }));
        }

        private static HashSet<string> Filter(Runspace runspace, string parameter, string pattern)
        {
            using var ps = PowerShell.Create();
            ps.Runspace = runspace;
            var results = ps.AddCommand("Get-CompletionItem").AddParameter("Types")
                .AddParameter(parameter, pattern).Invoke();
            Assert.False(ps.HadErrors, string.Join(" | ", ps.Streams.Error));
            return results.Select(r => (string)r.Properties["InsertText"].Value).ToHashSet(StringComparer.Ordinal);
        }
    }
}
