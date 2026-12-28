using Newtonsoft.Json;
using System;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Management.Automation;
using System.Text;
using System.Threading;

namespace PowerShellToolsPro.Cmdlets.VSCode
{
    public class VSCodeCmdlet : PSCmdlet
    {
        private static int processId;
        static VSCodeCmdlet() {
            processId = Process.GetCurrentProcess().Id;
        }

        [Parameter()]
        public SwitchParameter Wait { get; set; }

        [Parameter()]
        public int ResponseTimeout { get; set; } = 5000;

        internal static string SendCommand(string command, object argument, bool wait, int responseTimeout)
        {
            // Keep an explicit long UI response timeout (e.g. Out-GridView) without
            // waiting indefinitely for a listener that no longer exists.
            var connectTimeout = responseTimeout > 0 ? Math.Min(responseTimeout, 5000) : 5000;
            using (var namedPipeClient = new NamedPipeClientStream(".", $"PPTPipeCode{processId}",
                PipeDirection.InOut, PipeOptions.Asynchronous))
            using (var deadline = new CancellationTokenSource(connectTimeout))
            {
                namedPipeClient.Connect(connectTimeout);
                var data = Encoding.UTF8.GetBytes(JsonConvert.SerializeObject(new { type = command, args = argument }) + "!PS");
                namedPipeClient.WriteAsync(data, 0, data.Length, deadline.Token).GetAwaiter().GetResult();
                if (!wait) return null;

                if (command != "SessionProbe") deadline.CancelAfter(responseTimeout);
                using (var response = new MemoryStream())
                {
                    var buffer = new byte[4096];
                    int read;
                    while ((read = namedPipeClient.ReadAsync(buffer, 0, buffer.Length, deadline.Token).GetAwaiter().GetResult()) > 0)
                    {
                        response.Write(buffer, 0, read);
                        if (command == "SessionProbe" && response.Length > 32)
                            throw new InvalidDataException("Invalid session probe response.");
                    }
                    return Encoding.UTF8.GetString(response.ToArray());
                }
            }
        }

        protected string SendCommand(string command, object argument)
        {
            return SendCommand(command, argument, Wait, ResponseTimeout);
        }
    }
}
