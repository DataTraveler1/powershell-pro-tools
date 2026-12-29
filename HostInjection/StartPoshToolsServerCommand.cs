using PowerShellToolsPro;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Threading.Tasks;

namespace PowerShellProTools.Common
{
    [Cmdlet("Start", "PoshToolsServer")]
    public class StartPoshToolsServerCommand : PSCmdlet
    {
        [Parameter(Position = 0)]
        public string PipeName { get; set; }

        [Parameter()]
        public SwitchParameter Session { get; set; }

        // Called from a short-lived local SDK runspace. ConnectSession verifies
        // the selected editor by reference before scheduling anything in it.
        public static void StartEditorSession(string pipeName, Runspace editor)
        {
            if (editor == null || editor.RunspaceStateInfo.State != RunspaceState.Opened)
                throw new PSInvalidOperationException("A running Visual Studio Code host is required.");
            PoshToolsServer.StartSession(pipeName, editor, true);
        }

        protected override void EndProcessing()
        {
            if (Session)
            {
                if (Host?.Name != "Visual Studio Code Host" || Runspace.DefaultRunspace == null)
                    throw new PSInvalidOperationException("A session requires the Visual Studio Code host.");

                PoshToolsServer.StartSession(PipeName, Runspace.DefaultRunspace);
                return;
            }

            var server = new PoshToolsServer();

            _ = Task.Run(() =>
            {
                server.Start(PipeName);
            });
        }
    }
}
