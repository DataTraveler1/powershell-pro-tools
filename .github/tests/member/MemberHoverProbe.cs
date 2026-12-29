using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Management.Automation;
using System.Reflection;
using System.Text.Json;
using HostInjection;
using NSubstitute;
using PowerShellProTools.Host;
using PowerShellProTools.Host.Refactoring;
using PowerShellTools.Common.ServiceManagement.DebuggingContract;
using Xunit;

namespace ForkOnly
{
    public class MemberHoverProbe
    {
        private const string IisAssembly = "Microsoft.IIS.PowerShell.Provider";
        private const string IisType = "Microsoft.IIs.PowerShell.Provider.GetWebsiteCommand";
        private const string LoaderFailure = "ReflectionTypeLoadException: PSSnapIn";
        private static string Env(string key) => Environment.GetEnvironmentVariable(key);

        [Fact]
        public void Check()
        {
            var side = Env("D4_SIDE");
            var sdk = typeof(PowerShell).Assembly.GetName().Version.ToString(3);
            Assert.Contains(side, new[] { "control", "candidate" });
            Assert.Equal(Env("SDK"), sdk);
            var fixedBuild = side == "candidate";
            var assemblyHash = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(
                File.ReadAllBytes(typeof(HoverService).Assembly.Location)));
            var packagedHash = Env("PACKAGED_HOVER_SHA");
            if (!string.IsNullOrEmpty(packagedHash)) Assert.Equal(packagedHash, assemblyHash);
            var cases = new List<object>();
            var failures = new List<string>();
            var server = Substitute.For<IPoshToolsServer>();
            server.GetVariables(false).Returns(new[] {
                new Variable { VarName = "name", VarValue = "Ada", Type = "System.String" },
                new Variable { VarName = "shortName", VarValue = "Ada", Type = "String" },
                new Variable { VarName = "missing", Type = "ForkOnly.NoSuchType" },
                new Variable { VarName = "iis", Type = IisType }
            });
            var service = new HoverService(server);
            string phase = "before";
            string Read(string id, string marked, string expected, string expectedError = null)
            {
                int cursor = marked.IndexOf('~');
                Assert.True(cursor >= 0 && cursor == marked.LastIndexOf('~'));
                var pos = new TextPosition { Line = 0, Character = cursor };
                var source = marked.Remove(cursor, 1);
                string markdown = null, error = null;
                try
                {
                    markdown = service.GetHover(new TextEditorState {
                        Content = source, FileName = @"C:\Hover.ps1", SelectionStart = pos, SelectionEnd = pos
                    })?.Markdown;
                }
                catch (ReflectionTypeLoadException ex) when
                    (ex.LoaderExceptions.Any(e => e != null && e.ToString().Contains("PSSnapIn")))
                {
                    error = LoaderFailure;
                }
                catch (NullReferenceException ex) when
                    (ex.StackTrace?.Contains("HoverService.GetHover") == true)
                {
                    error = nameof(NullReferenceException);
                }

                var ok = error == expectedError && (error != null || markdown?.Contains(expected) == true);
                cases.Add(new { id, phase, source, cursor, expected, expectedError, markdown, error, ok });
                if (!ok) failures.Add($"{phase}/{id}: expected {expectedError ?? expected}, got {error ?? markdown}");
                return error ?? markdown;
            }

            bool IsProvider(Assembly a) => string.Equals(a.GetName().Name, IisAssembly, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain(AppDomain.CurrentDomain.GetAssemblies(), IsProvider);
            // Hover the variable itself before member lookups, which consult the service's cached variables.
            var valueBefore = Read("value", "$na~me", "**Value:** Ada");
            var propertyBefore = Read("property", "$name.Le~ngth", "**Type:** System.Int32");
            var fallbackBefore = Read("short-variable", "$shortName.Le~ngth", "**Type:** System.Int32");
            var qualifiedBefore = Read("qualified", "[System.Math]::A~bs(-1)", "**Signature:**");
            var shortBefore = Read("short", "[Math]::A~bs(-1)", "**Signature:**");
            var mixedBefore = Read("mixed", "[sYsTem.MaTH]::a~Bs(-1)", "**Signature:**");
            var missingBefore = Read("unknown-type", "[ForkOnly.NoSuchType]::A~bs(-1)", "**AST Type:**");
            var unresolvedBefore = Read("unknown-variable-type", "$missing.Le~ngth", "**AST Type:**",
                fixedBuild ? null : nameof(NullReferenceException));
            Assert.DoesNotContain(AppDomain.CurrentDomain.GetAssemblies(), IsProvider);

            // Require a real, only partially loadable IIS assembly in this exact test process.
            var provider = Assembly.LoadFrom(Env("D4_DLL"));
            Assert.True(IsProvider(provider));
            Assert.Equal(new Version(10, 0, 0, 0), provider.GetName().Version);
            Assert.True(string.Equals(Env("D4_DLL"), provider.Location, StringComparison.OrdinalIgnoreCase));
            var fault = Assert.Throws<ReflectionTypeLoadException>(() => { provider.GetTypes(); });
            Assert.Contains(fault.LoaderExceptions, e => e != null && e.ToString().Contains("PSSnapIn"));
            var holes = fault.Types.Count(t => t == null);
            Assert.True(holes > 0);
            var usable = fault.Types.Where(t => t?.FullName != null).Select(t => t.FullName).OrderBy(n => n).ToArray();
            Assert.Contains(IisType, usable);

            phase = "after";
            var failure = fixedBuild ? null : LoaderFailure;
            var qualifiedAfter = Read("qualified", "[System.Math]::A~bs(-1)", "**Signature:**");
            var shortAfter = Read("short", "[Math]::A~bs(-1)", "**Signature:**", failure);
            var mixedAfter = Read("mixed", "[sYsTem.MaTH]::a~Bs(-1)", "**Signature:**");
            var missingAfter = Read("unknown-type", "[ForkOnly.NoSuchType]::A~bs(-1)", "**AST Type:**", failure);
            var valueAfter = Read("value", "$na~me", "**Value:** Ada");
            var propertyAfter = Read("property", "$name.Le~ngth", "**Type:** System.Int32");
            var fallbackAfter = Read("short-variable", "$shortName.Le~ngth", "**Type:** System.Int32", failure);
            var unresolvedAfter = Read("unknown-variable-type", "$missing.Le~ngth", "**AST Type:**", failure);
            var providerMember = Read("provider-member", "$iis.To~String()", "String **ToString**()", failure);
            var recovered = Read("qualified-again", "[System.Math]::A~bs(-1)", "**Signature:**");

            File.WriteAllText(Env("D4_REPORT"), JsonSerializer.Serialize(new {
                side, sdk, provider = provider.FullName, providerType = IisType, missing = "PSSnapIn", holes, usable,
                qualifiedBefore, qualifiedAfter, shortBefore, shortAfter, unresolvedBefore, unresolvedAfter,
                providerMember, cases, failures, assemblyHash
            }, new JsonSerializerOptions { WriteIndented = true }));
            Assert.True(failures.Count == 0, string.Join(Environment.NewLine, failures));
            Assert.Equal(qualifiedBefore, shortBefore);
            Assert.Equal(qualifiedBefore, mixedBefore);
            Assert.Equal(qualifiedBefore, qualifiedAfter);
            Assert.Equal(qualifiedBefore, recovered);
            Assert.Equal(mixedBefore, mixedAfter);
            Assert.Equal(valueBefore, valueAfter);
            Assert.Equal(propertyBefore, propertyAfter);
            Assert.Equal(propertyBefore, fallbackBefore);
            Assert.StartsWith("**AST Type:**", missingBefore);
            if (fixedBuild)
            {
                Assert.Equal(shortBefore, shortAfter);
                Assert.Equal(missingBefore, missingAfter);
                Assert.Equal(fallbackBefore, fallbackAfter);
                Assert.Equal(unresolvedBefore, unresolvedAfter);
                Assert.StartsWith("**AST Type:**", unresolvedAfter);
            }
        }
    }
}
