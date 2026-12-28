$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required.' }
$probe=[PowerShell]::Create()
try {
    $null=$probe.AddCommand('Import-Module').AddParameter('Name',"$env:RUNNER_TEMP/host/PowerShellProTools.VSCode.psd1").Invoke()
    $probe.Commands.Clear()
    $null=$probe.AddCommand('Get-VSCodeTextEditor').AddParameter('ResponseTimeout',250)
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $pending=$probe.BeginInvoke()
    $finished=$pending.AsyncWaitHandle.WaitOne(1500)
    $elapsed=$clock.ElapsedMilliseconds
    if (!$finished) {
        # Release the original blocking Connect. The safety timer also bounds this fixture.
        $server=[IO.Pipes.NamedPipeServerStream]::new("PPTPipeCode$PID",[IO.Pipes.PipeDirection]::InOut,1,[IO.Pipes.PipeTransmissionMode]::Byte,[IO.Pipes.PipeOptions]::Asynchronous)
        try {
            $server.WaitForConnectionAsync().WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
            $buffer=[byte[]]::new(4096)
            $count=$server.ReadAsync($buffer,0,4096).WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
            if ([Text.Encoding]::UTF8.GetString($buffer,0,$count) -notlike '*visibleTextEditors*') {throw 'Expected reverse request'}
            $data=[Text.Encoding]::UTF8.GetBytes('[]')
            $server.Write($data,0,$data.Length)
        } finally {$server.Dispose()}
    }
    if (!$pending.AsyncWaitHandle.WaitOne(4000)) { throw 'Request not retired' }
    $problem=''
    try { $null=$probe.EndInvoke($pending) } catch { $problem=$_.Exception.GetBaseException().GetType().Name }
    if (!$problem -and $probe.Streams.Error.Count) { $problem=$probe.Streams.Error[0].Exception.GetBaseException().GetType().Name }
    @{completedBeforeListener=$finished;elapsed=$elapsed;problem=$problem}|ConvertTo-Json|Tee-Object "$env:RUNNER_TEMP/reports/reverse.json"
    if ($finished -ne ($env:PPT_FIXED -eq 'yes')) {throw 'Unexpected missing reverse endpoint behavior'}
    if ($finished -and $problem -notmatch 'Timeout|Canceled') { throw 'Expected a bounded timeout' }
} finally { $probe.Dispose() }
