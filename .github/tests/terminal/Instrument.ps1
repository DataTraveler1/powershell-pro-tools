$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
# Instrument disposable copies only. Record method labels, thread IDs and times. Never record request bodies or terminal streams.
function Update-TraceSource($path,[string]$anchor,[string]$replacement) {
    $script = Get-Content -LiteralPath $path -Raw
    if ([regex]::Matches($script,[regex]::Escape($anchor)).Count -ne 1) {throw "Trace anchor $path $anchor"}
    $script.Replace($anchor,$replacement) | Set-Content -LiteralPath $path -NoNewline
}
@'
internal static class TimingFixture
{
    static readonly object Gate = new object();
    public static void Emit(string signal, string operation=null)
    {
        long now = System.DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        int thread = System.Threading.Thread.CurrentThread.ManagedThreadId;
        var file = System.Environment.GetEnvironmentVariable("PPT_TRACE");
        if (!string.IsNullOrEmpty(file))
            lock (Gate)
            {
                System.IO.File.AppendAllText(file + ".server", now+"|"+signal+"|"+operation+"|"+thread+"\n");
            }
    }
}
'@ | Set-Content 'HostInjection/TimingFixture.cs'
$server='HostInjection/PoshToolsServer.cs'
$session='HostInjection/PoshToolsServer.Session.cs'
$helper='HostInjection/VSCodeHelpers.cs'
Update-TraceSource $server 'methodName = method?.Name;' 'methodName = method?.Name; TimingFixture.Emit("dispatch", methodName);'
Update-TraceSource $server 'response.Data = method.Invoke(this, args.ToArray());' 'response.Data = method.Invoke(this, args.ToArray()); TimingFixture.Emit("dispatched", methodName);'
Update-TraceSource $session 'var response = Dispatch(request);' 'TimingFixture.Emit("received"); var response = Dispatch(request); TimingFixture.Emit("reply");'
Update-TraceSource $session 'timeout.CancelAfter(1500);' 'TimingFixture.Emit("sent"); timeout.CancelAfter(1500);'
Update-TraceSource $session 'pipe.ReadAsync(buffer, 0, 1, timeout.Token).GetAwaiter().GetResult();' 'pipe.ReadAsync(buffer, 0, 1, timeout.Token).GetAwaiter().GetResult(); TimingFixture.Emit("eof");'
Update-TraceSource $session 'var remaining = expires -' 'TimingFixture.Emit("execute", operation); var remaining = expires -'
Update-TraceSource $helper 'var task = (Task)_enqueue.Invoke' 'TimingFixture.Emit("enqueue", operation); var task = (Task)_enqueue.Invoke'
Update-TraceSource $helper 'current.ThrowIfCancellationRequested();' 'TimingFixture.Emit("editor-thread", operation); current.ThrowIfCancellationRequested();'
Update-TraceSource $helper 'host.PopRunspace();' 'TimingFixture.Emit("pop", operation); host.PopRunspace(); TimingFixture.Emit("popped", operation);'
Update-TraceSource $helper 'task.GetAwaiter().GetResult();' 'task.GetAwaiter().GetResult(); TimingFixture.Emit("return", operation);'
$transport='vscode/powershellprotools/src/services/sessionTransport.ts'
$pins='vscode/powershellprotools/src/commands/sessionPins.ts'
foreach($file in $transport,$pins) {
@'

function traceTime(signal: string, operation: string = "") {
    if (process.env.PPT_TRACE) require('fs').appendFileSync(process.env.PPT_TRACE+'.client',Date.now()+'|'+signal+'|'+operation+'|\n');
}
'@ | Add-Content -LiteralPath $file
}
Update-TraceSource $transport 'const request = Buffer.from' 'const name=method==="ExecuteEditorCommand" ? args[0] : method; traceTime("open", name); const request = Buffer.from'
Update-TraceSource $transport 'if (!this.closed) socket.write' 'traceTime("write", name); if (!this.closed) socket.write'
Update-TraceSource $transport 'socket.end();' 'traceTime("read", name); socket.end();'
Update-TraceSource $pins 'this.route(editor).catch' 'traceTime("route"); this.route(editor).catch'
Update-TraceSource $pins 'await this.service.ExitSession(session);' 'traceTime("leave"); await this.service.ExitSession(session); traceTime("left");'
