using Newtonsoft.Json;
using PowerShellProTools;
using PowerShellProTools.Common;
using PowerShellProTools.Host;
using PowerShellToolsPro.Cmdlets.VSCode;
using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace PowerShellToolsPro
{
    public partial class PoshToolsServer
    {
        private static PoshToolsServer _sessionOwner;
        private CancellationTokenSource _sessionLifetime;
        private IntelliSenseManager.Scheduler _sessionScheduler;
        private Runspace _editorRunspace;
        private bool _sessionReady;
        private bool _retire;

        private bool _initializeEditor;

        internal static void StartSession(string pipeName, Runspace editorRunspace, bool initializeEditor = false)
        {
            if (string.IsNullOrWhiteSpace(pipeName)) throw new ArgumentException("Missing session pipe name.");
            var instance = new PoshToolsServer
            {
                _editorRunspace = editorRunspace,
                _initializeEditor = initializeEditor,
                _sessionLifetime = new CancellationTokenSource(45000)
            };

            // Only opt-in servers participate in replacement. Never dispose the editor's runspace.
            var previous = Interlocked.Exchange(ref _sessionOwner, instance);
            previous?.StopSession();
            _ = Task.Run(() => instance.ServeSession(pipeName));
        }

        private void StopSession()
        {
            try { _sessionLifetime.Cancel(); }
            catch (ObjectDisposedException) { }
        }

        private void CloseWorker()
        {
            // A command can be blocking the dispatch loop. Signal only the runspace
            // created for this server, never the editor runspace which launched it.
            try { _runspace.CloseAsync(); }
            catch (InvalidOperationException) { } // Already closing or disposed.
        }

        private void ServeSession(string pipeName)
        {
            var lifetime = _sessionLifetime.Token;
            try
            {
                lifetime.ThrowIfCancellationRequested();
                using (var pipe = new NamedPipeServerStream(pipeName, PipeDirection.InOut, 1,
                    PipeTransmissionMode.Byte, PipeOptions.Asynchronous))
                using (var logger = new PipeLogger(pipeName, lifetime))
                {
                    _serverLogger = logger;
                    _ = logger.WatchDisconnect(lifetime, StopSession);
                    using (lifetime.Register(pipe.Dispose))
                    using (lifetime.Register(logger.Dispose))
                    {
                        while (!_retire && !lifetime.IsCancellationRequested)
                        {
                            pipe.WaitForConnectionAsync(lifetime).GetAwaiter().GetResult();
                            try { ServeRequest(pipe, lifetime); }
                            catch (IOException) { } // The client closed a request early.
                            catch (OperationCanceledException) when (!lifetime.IsCancellationRequested) { }
                            finally
                            {
                                if (!lifetime.IsCancellationRequested) pipe.Disconnect();
                            }
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                if (!lifetime.IsCancellationRequested) WriteLog("Session stopped: " + ex.Message);
            }
            finally
            {
                Interlocked.CompareExchange(ref _sessionOwner, null, this);
                StopSession();
                _runspace?.Dispose();
                _connected.Dispose();
                _sessionLifetime.Dispose();
            }
        }

        private void ServeRequest(NamedPipeServerStream pipe, CancellationToken lifetime)
        {
            using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(lifetime))
            using (var input = new MemoryStream())
            {
                timeout.CancelAfter(15000);
                var buffer = new byte[8192];
                while (true)
                {
                    var read = pipe.ReadAsync(buffer, 0, buffer.Length, timeout.Token).GetAwaiter().GetResult();
                    if (read == 0) return;
                    var end = Array.IndexOf(buffer, (byte)'\n', 0, read);
                    input.Write(buffer, 0, end < 0 ? read : end);
                    if (end >= 0) break;
                }

                timeout.CancelAfter(Timeout.Infinite);
                var request = Encoding.ASCII.GetString(input.ToArray()).TrimEnd('\r');
                if (request == "exit") { _retire = true; return; }
                var response = Dispatch(request);
                var json = Encoding.UTF8.GetBytes(JsonConvert.SerializeObject(response));
                var data = Encoding.ASCII.GetBytes(Convert.ToBase64String(json) + "\n");

                timeout.CancelAfter(15000);
                pipe.WriteAsync(data, 0, data.Length, timeout.Token).GetAwaiter().GetResult();
                // Allow the peer to consume the final frame before Disconnect discards buffered bytes.
                timeout.CancelAfter(1500);
                pipe.ReadAsync(buffer, 0, 1, timeout.Token).GetAwaiter().GetResult();
            }
        }

        private int RequireEditorRunspace()
        {
            const string query = @"
Get-Runspace | Where-Object {
    -not $_.RunspaceIsRemote -and $_.RunspaceStateInfo.State -eq 'Opened' -and
    $_.GetType().GetProperty('Host', [System.Reflection.BindingFlags]'Instance, NonPublic').GetValue($_).Name -eq 'Visual Studio Code Host'
}";
            using (var ps = PowerShell.Create())
            {
                ps.Runspace = _runspace;
                var matches = ps.AddScript(query).Invoke();
                if (ps.HadErrors || matches.Count != 1 ||
                    !ReferenceEquals(matches[0].BaseObject, _editorRunspace))
                    throw new InvalidOperationException("Expected exactly one matching Visual Studio Code runspace.");

                return (int)matches[0].Properties["Id"].Value;
            }
        }

        private bool ConnectSession()
        {
            if (_runspace != null) return false;
            _runspace = RunspaceFactory.CreateRunspace();
            _runspace.Open();
            _sessionLifetime.Token.Register(CloseWorker);
            _sessionLifetime.Token.ThrowIfCancellationRequested();
            RequireEditorRunspace();

            var manifest = Path.Combine(Path.GetDirectoryName(typeof(PoshToolsServer).Assembly.Location),
                "PowerShellProTools.VSCode.psd1");
            using (var ps = PowerShell.Create())
            {
                ps.Runspace = _runspace;
                var imported = ps.AddCommand("Import-Module").AddParameter("Name", WildcardPattern.Escape(manifest))
                    .AddParameter("PassThru").AddParameter("ErrorAction", "Stop").Invoke();
                // The module probes optional variables with -ErrorAction SilentlyContinue.
                // HadErrors includes those probes even when import completed normally.
                if (imported.Count != 1 || !(imported[0].BaseObject is PSModuleInfo module) ||
                    module.Name != "PowerShellProTools.VSCode" ||
                    !module.ExportedCmdlets.TryGetValue("Start-PoshToolsServer", out var start) ||
                    start.ImplementingType != typeof(StartPoshToolsServerCommand) || ps.Streams.Error.Count != 0)
                    throw new InvalidOperationException("Failed to import the VS Code host module. " +
                        string.Join("; ", ps.Streams.Error.Select(error => error.ToString())));
            }

            _sessionScheduler = new IntelliSenseManager.Scheduler(_editorRunspace, _sessionLifetime.Token, bindToEditor: true);
            using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(_sessionLifetime.Token))
            {
                timeout.CancelAfter(20000);
                var actual = _sessionScheduler.Invoke("[Runspace]::DefaultRunspace.InstanceId.ToString()", timeout.Token);
                if (actual.Count != 1 || actual[0].ToString() != _editorRunspace.InstanceId.ToString())
                    throw new InvalidOperationException("The editor scheduler did not reach the starting runspace.");

                if (_initializeEditor)
                {
                    var tools = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(manifest), "..",
                        "PowerShellProTools", "PowerShellProTools.psd1"));
                    var load = new PSCommand().AddScript(@"
param($expected, $bridge, $tools)
if ([Runspace]::DefaultRunspace.InstanceId -ne $expected -or $Host.Name -ne 'Visual Studio Code Host') {
    throw 'PowerShell editor runspace changed during startup.'
}
Microsoft.PowerShell.Core\Import-Module -Name ([System.Management.Automation.WildcardPattern]::Escape($bridge)) -Global -ErrorAction Stop
Microsoft.PowerShell.Core\Import-Module -Name ([System.Management.Automation.WildcardPattern]::Escape($tools)) -Global -ErrorAction Stop
", true).AddArgument(_editorRunspace.InstanceId).AddArgument(manifest).AddArgument(tools);
                    _sessionScheduler.Invoke(load, timeout.Token);
                }
            }

            _v3 = true;
            _rapidSenseService = new RapidSenseService(this);
            _hoverService = new HoverService(this);
            _connected.Set();
            return true;
        }

        internal static int GetEditorCommandTimeout(long expires, long now)
        {
            const int maxWait = 10000;
            // Date.now() can lead the host clock by several milliseconds.
            // Allow small differences at receipt only. Both the timer and
            // the editor-thread cutoff still use the capped queue budget.
            const int clockTolerance = 50;
            // Check the ordering as well as the difference in case subtraction wraps.
            var remaining = unchecked(expires - now);
            if (expires <= now || remaining <= 0 || remaining > maxWait + clockTolerance)
                throw new TimeoutException("Editor command expired.");
            return Math.Min((int)remaining, maxWait);
        }

        private static PSCommand CreateJobCommand(string operation, string value, string version)
        {
            if (!int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out var id) || id <= 0 ||
                value != id.ToString(CultureInfo.InvariantCulture) ||
                !Guid.TryParseExact(version, "D", out var instanceId) || instanceId == Guid.Empty ||
                !string.Equals(instanceId.ToString("D"), version, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("A PowerShell job ID and instance ID are required.");

            // Job numbers can be reused. Resolve the selection on the editor thread
            // after the queue wait and pass the same object to the requested cmdlet.
            return new PSCommand().AddScript(@"
param($operation, $id, $instanceId)
$selected = @(Microsoft.PowerShell.Core\Get-Job -ErrorAction Stop |
    Microsoft.PowerShell.Core\Where-Object { $_.Id -eq $id })
if ($selected.Count -ne 1 -or $selected[0].InstanceId -ne $instanceId) {
    throw 'The selected PowerShell job has changed.'
}
$job = $selected[0]
switch -Exact -CaseSensitive ($operation) {
    'ReceiveJob' { Microsoft.PowerShell.Core\Receive-Job -Job $job | Out-Default }
    'DebugJob' {
        # A statement-terminating error must not fall through to the job acknowledgement.
        try {
            Microsoft.PowerShell.Core\Debug-Job -Job $job -ErrorAction Stop | Out-Default
            if (-not $?) { throw 'PowerShell could not debug the selected job.' }
        } catch {
            if (($_.FullyQualifiedErrorId -split ',', 2)[0] -ceq 'DebugJobWrongDebugMode') {
                return 'DebugJobWrongDebugMode'
            }
            throw
        }
    }
    'StopJob' {
        Microsoft.PowerShell.Core\Stop-Job -Job $job -ErrorAction Stop
        if ($job.JobStateInfo.State -ne 'Stopped') { throw 'The selected PowerShell job did not stop.' }
    }
    'RemoveJob' {
        Microsoft.PowerShell.Core\Remove-Job -Job $job -ErrorAction Stop
        foreach ($remaining in (Microsoft.PowerShell.Core\Get-Job -ErrorAction Stop)) {
            if ($remaining.InstanceId -eq $instanceId) { throw 'The selected PowerShell job was not removed.' }
        }
    }
    default { throw 'Unsupported job command.' }
}
$instanceId.ToString('D')
", true).AddArgument(operation).AddArgument(id).AddArgument(instanceId);
        }

        public void ExecuteEditorCommand(string operation, string value, string version, long expires)
        {
            if (_sessionScheduler == null) throw new InvalidOperationException("A live editor session is required.");

            // A session number can be reused. The version argument carries the
            // selected runspace identity for session operations. Only an explicit
            // user exit has no target.
            Guid? expectedSession = null;
            if (operation == "Enter" || operation == "RemoveSession" ||
                (operation == "Exit" && (!string.IsNullOrEmpty(value) || !string.IsNullOrEmpty(version))))
            {
                if (!Guid.TryParseExact(version, "D", out var instanceId) || instanceId == Guid.Empty)
                    throw new InvalidOperationException("A PowerShell session instance ID is required.");
                expectedSession = instanceId;
            }

            // Bound time in both queues (pipe and PSES). Cancel only a waiting
            // operation. Once started, packaging or a job can legitimately run longer.
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var remaining = GetEditorCommandTimeout(expires, now);
            using (var pending = CancellationTokenSource.CreateLinkedTokenSource(_sessionLifetime.Token))
            {
                pending.CancelAfter(remaining);
                var jobCommand = operation == "ReceiveJob" || operation == "DebugJob" ||
                    operation == "StopJob" || operation == "RemoveJob";
                var command = jobCommand ? CreateJobCommand(operation, value, version) : new PSCommand().AddScript(@"
param($operation, $value, $version)
if ($operation -in 'Enter', 'RemoveSession') {
    $selected = Microsoft.PowerShell.Core\Get-PSSession -Id ([int]$value) -ErrorAction Stop
    if (!$selected -or $selected.Runspace.InstanceId -ne [guid]$version) {
        throw 'The selected PowerShell session has changed.'
    }
}
switch -Exact -CaseSensitive ($operation) {
    'Package' { Merge-Script -ConfigFile $value -Verbose | Out-Default }
    'Update' { Update-Module -Name $value -RequiredVersion $version -ErrorAction Stop | Out-Default }
    'Enter' { Microsoft.PowerShell.Core\Enter-PSSession -Session $selected -ErrorAction Stop }
    'RemoveSession' {
        Microsoft.PowerShell.Core\Remove-PSSession -Session $selected -ErrorAction Stop
        'Removed'
    }
    'History' {
        $line = ''
        $cursor = 0
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
        if ($line.Length) { throw 'Finish editing the current line before inserting history.' }
        [Microsoft.PowerShell.PSConsoleReadLine]::Insert($value)
    }
    default { throw 'Unsupported editor command.' }
}
", true).AddArgument(operation).AddArgument(value).AddArgument(version);
                var result = _sessionScheduler.Invoke(command, pending.Token, operation, pending, now + remaining, expectedSession);
                if (operation == "DebugJob" && result?.Count == 1 && result[0]?.ToString() == "DebugJobWrongDebugMode")
                    throw new InvalidOperationException("The current PowerShell debugger mode does not support Debug-Job (DebugJobWrongDebugMode).");
                if (jobCommand && (result?.Count != 1 || !string.Equals(result[0]?.ToString(), version, StringComparison.OrdinalIgnoreCase)))
                    throw new InvalidOperationException("PowerShell did not confirm the selected job operation.");
                if (operation == "RemoveSession" && (result?.Count != 1 || result[0]?.ToString() != "Removed"))
                    throw new InvalidOperationException("PowerShell did not confirm session removal.");
            }
        }

        public object ConfirmSession(int expectedPid, string challenge)
        {
            if (_sessionLifetime == null || !_connected.WaitOne(0))
                throw new InvalidOperationException("Connect the session before confirming it.");

            _sessionReady = false;
            _sessionLifetime.CancelAfter(45000);
            var pid = Process.GetCurrentProcess().Id;
            if (expectedPid != pid || !Guid.TryParseExact(challenge, "N", out var parsed) ||
                parsed.ToString("N") != challenge)
                throw new ArgumentException("Unexpected session process or challenge.");

            var identity = new
            {
                Protocol = 1,
                ProcessId = pid,
                RunspaceId = RequireEditorRunspace(),
                RunspaceInstanceId = _editorRunspace.InstanceId,
                Challenge = challenge
            };

            if (VSCodeCmdlet.SendCommand("SessionProbe", identity, true, 3000) != challenge)
                throw new InvalidDataException("The editor did not confirm the session challenge.");

            _sessionLifetime.Token.ThrowIfCancellationRequested();
            _sessionLifetime.CancelAfter(Timeout.Infinite);
            _sessionReady = true;
            return identity;
        }

        public bool RetireSession()
        {
            if (_sessionLifetime == null) return false;
            _retire = true;
            return true;
        }
    }
}
