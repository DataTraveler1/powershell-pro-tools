using System;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using HostInjection;
using HostInjection.Models;
using PowerShellProTools.Host;
using PowerShellToolsPro.Test;
using Xunit;

namespace ForkOnly
{
    // Run the inherited tests verbatim, with the completion cmdlet made available
    // in addition to the SharedCommands module imported by the base fixture.
    public sealed class ImportedRapidSenseTests : RapidSenseServiceTest
    {
        private readonly CmdletInfo completion;

        public ImportedRapidSenseTests()
        {
            var field = typeof(RapidSenseServiceTest).GetField("_runspace", BindingFlags.NonPublic | BindingFlags.Instance);
            var runspace = (Runspace)field.GetValue(this);
            using var ps = PowerShell.Create();
            ps.Runspace = runspace;
            ps.AddCommand("Import-Module")
              .AddParameter("Name", typeof(GetCompletionItemCommand).Assembly.Location)
              .AddParameter("ErrorAction", ActionPreference.Stop)
              .Invoke();
            ps.Commands.Clear();
            completion = ps.AddCommand("Get-Command")
                           .AddParameter("Name", "Get-CompletionItem")
                           .AddParameter("CommandType", CommandTypes.Cmdlet)
                           .Invoke<CmdletInfo>().Single();
            Assert.Equal(typeof(GetCompletionItemCommand), completion.ImplementingType);
        }

        [Fact]
        public void DiscoversGetVariableAndNameParameterWithoutEnumeratingAllTypes()
        {
            var field = typeof(RapidSenseServiceTest).GetField("rapidSenseService", BindingFlags.NonPublic | BindingFlags.Instance);
            var service = (RapidSenseService)field.GetValue(this);
            service.UpdateCache(new RapidSenseOptions(), false);
            Assert.Contains(service.Complete("-", "Get-", 4), item => item.InsertText == "Get-Variable");
            var line = "Get-Variable -";
            Assert.Contains(service.Complete("-", line, line.Length), item => item.InsertText == "-Name");
        }

        [Fact]
        public void HasActualCompletionCmdlet()
        {
            Assert.Equal("PowerShellProTools.VSCode", completion.ImplementingType.Assembly.GetName().Name);
        }
    }
}
