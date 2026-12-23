$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:RUNNER_TEMP/$env:BUILD_KIND/PowerShellProTools.Host/bin/Release/net6.0"
$sdk = if ($env:BUILD_KIND -eq 'control') { '7.2.2' } else { '7.2.3' }
$exe = (Resolve-Path PowerShellProTools.Host.exe).Path
$metadata = Get-Content PowerShellProTools.Host.deps.json -Raw | ConvertFrom-Json -AsHashtable
if (!$metadata.libraries["System.Management.Automation/$sdk"]) { throw 'Host runtime dependency mismatch' }
$dll = (Resolve-Path 'runtimes/win/lib/net6.0/System.Management.Automation.dll').Path
Write-Host "Built SMA $([Reflection.AssemblyName]::GetAssemblyName($dll).FullName) $([Diagnostics.FileVersionInfo]::GetVersionInfo($dll).ProductVersion)"
$usage = (& $exe --help) -join ' '
Write-Host $usage
$option = [regex]::Match($usage,'--pipe-?name','IgnoreCase').Value
if (!$option) { throw 'Host pipe option absent' }
$name = 'host' + [Guid]::NewGuid().ToString('N')
Set-Content fixture.ps1 'Get-Command Get-Item' -NoNewline
$p = Start-Process -FilePath $exe -ArgumentList $option,$name -WindowStyle Hidden -PassThru -RedirectStandardOutput stdout.log -RedirectStandardError stderr.log
$log = [IO.Pipes.NamedPipeClientStream]::new('.',($name + '_log'),[IO.Pipes.PipeDirection]::In)
$data = [IO.Pipes.NamedPipeClientStream]::new('.',$name,[IO.Pipes.PipeDirection]::InOut)
try {
    $log.Connect(15000)
    $data.Connect(10000)
    $req = @{ Method='ParseAst'; Args=@((Resolve-Path fixture.ps1).Path); Id=1 } | ConvertTo-Json -Compress
    $utf8 = [Text.Encoding]::UTF8
    $bytes = $utf8.GetBytes([Convert]::ToBase64String($utf8.GetBytes($req)) + [char]10)
    $data.Write($bytes,0,$bytes.Length)
    $data.Flush()
    $read = [IO.StreamReader]::new($data).ReadToEndAsync()
    if (!$read.Wait(15000)) { throw 'Timeout waiting for AST' }
    $res = $utf8.GetString([Convert]::FromBase64String($read.Result)) | ConvertFrom-Json
    Write-Host "Host AST $($res.Data.AstType) $($res.Data.AstContent) $($res.Error)"
    if ($res.Error -or $res.Data.AstType -ne 'ScriptBlockAst' -or $res.Data.AstContent -ne 'Get-Command Get-Item') { throw 'Bad AST' }
    $p.Refresh()
    $live = @($p.Modules | Where-Object ModuleName -eq 'System.Management.Automation.dll')
    Write-Host "Host loaded SMA $($live.FileName)"
    if ($live.FileName -notcontains $dll) { throw 'Unexpected runtime assembly path' }
    $exitPipe = [IO.Pipes.NamedPipeClientStream]::new('.',$name,[IO.Pipes.PipeDirection]::InOut)
    $exitPipe.Connect(5000)
    $end = $utf8.GetBytes('exit' + [char]10)
    $exitPipe.Write($end,0,$end.Length)
    $exitPipe.Flush()
    if (!$p.WaitForExit(10000) -or $p.ExitCode -ne 0) { throw 'Host did not stop normally' }
    $exitPipe.Dispose()
    Write-Host 'Host request, response and shutdown passed'
} finally {
    $data.Dispose()
    $log.Dispose()
    if (!$p.HasExited) { $p.Kill() }
    Get-Content stdout.log,stderr.log
}
