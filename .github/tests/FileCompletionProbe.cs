using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using HostInjection;
using HostInjection.Models;
using NSubstitute;
using PowerShellProTools.Host;
using PowerShellTools.Common.ServiceManagement.DebuggingContract;
using PowerShellToolsPro.Cmdlets.VSCode;
using Xunit;

namespace ForkOnly
{
    public sealed class FileCompletionProbe : IDisposable
    {
        private readonly Runspace runspace;
        private readonly RapidSenseService service;
        private readonly RapidSenseOptions options = new RapidSenseOptions();
        private const string Special = "O'Brien [1]";

        public FileCompletionProbe()
        {
            var root = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), Path.GetRandomFileName()));
            foreach (var folder in new[] { "plain", Special, "with spaces" })
            {
                var dir = root.CreateSubdirectory(folder);
                dir.CreateSubdirectory("child");
                File.WriteAllText(Path.Combine(dir.FullName, "keep.txt"), "sample");
                File.WriteAllText(Path.Combine(dir.FullName, "hide.log"), "sample");
            }
            // A wildcard lookup of [1] would hit this other directory.
            var other = root.CreateSubdirectory("O'Brien 1");
            File.WriteAllText(Path.Combine(other.FullName, "wrong.txt"), "other");
            var state = InitialSessionState.CreateDefault();
            state.ImportPSModule(typeof(Variable).Assembly.Location);
            state.ImportPSModule(typeof(GetCompletionItemCommand).Assembly.Location);
            runspace = RunspaceFactory.CreateRunspace(state);
            runspace.Open();
            runspace.SessionStateProxy.Path.SetLocation(root.FullName);
            Run("$PSDefaultParameterValues['Get-Command:ListImported'] = $true");
            var server = Substitute.For<IPoshToolsServer>();
            server.ExecutePowerShellMainRunspace<PSObject>(Arg.Any<string>())
                .Returns(call => Run(call.ArgAt<string>(0)));
            service = new RapidSenseService(server);
        }

        private IEnumerable<PSObject> Run(string script)
        {
            using var ps = PowerShell.Create();
            ps.Runspace = runspace;
            var result = ps.AddScript(script).Invoke<PSObject>();
            Assert.False(ps.HadErrors, string.Join(" | ", ps.Streams.Error));
            return result;
        }

        private void Expect(string line, params string[] expected)
        {
            var cursor = line.IndexOf('|');
            var items = service.Complete("\\", line.Remove(cursor, 1), cursor);
            Assert.NotNull(items);
            Assert.Equal(expected.OrderBy(n => n).ToArray(), items.Select(t => t.InsertText).OrderBy(n => n).ToArray());
            foreach (var item in items)
                Assert.Equal(item.InsertText == "child" ? CompletionKind.Folder : CompletionKind.File, item.CompletionKind);
        }

        [Fact]
        public void DefaultFilter()
        {
            service.UpdateCache(options, false);
            Expect(@".\plain\|", "keep.txt", "hide.log", "child");
        }

        [Fact]
        public void EmptyFilterSegments()
        {
            options.IgnoredPaths = @";^CHILD$;;\.LOG$;";
            service.UpdateCache(options, false);
            Expect(@".\plain\|", "keep.txt");
        }

        [Fact]
        public void ClearAndRefresh()
        {
            options.IgnoredPaths = @"\.LOG$";
            service.UpdateCache(options, false);
            Expect(@".\plain\|", "keep.txt", "child");
            options.IgnoredPaths = null;
            service.RefreshCache();
            Expect(@".\plain\|", "keep.txt", "hide.log", "child");
        }

        [Fact]
        public void ExistingFilter()
        {
            options.IgnoredPaths = @"^chILD$;\.lOg$";
            service.UpdateCache(options, false);
            Expect(@".\plain\|", "keep.txt");
        }

        [Fact]
        public void BareAndQuotedArguments()
        {
            options.IgnoredPaths = @"\.log$";
            service.UpdateCache(options, false);
            Expect(@"Get-Item .\plain\|", "keep.txt", "child");
            Expect(@"Get-Item '.\with spaces\|'", "keep.txt", "child");
            Expect("Get-Item \".\\with spaces\\|\"", "keep.txt", "child");
            Expect("Get-Item \".\\with spaces\\|more.txt\"", "keep.txt", "child");
            Expect(@"Get-Item '.\with spaces\|", "keep.txt", "child");
        }

        [Fact]
        public void LiteralDirectory()
        {
            options.IgnoredPaths = @"\.log$";
            service.UpdateCache(options, false);
            Expect("Get-Item \".\\O'Brien [1]\\|\"", "keep.txt", "child");
            Expect(@"Get-Item '.\O''Brien [1]\|'", "keep.txt", "child");
        }

        public void Dispose() => runspace.Dispose();
    }
}
