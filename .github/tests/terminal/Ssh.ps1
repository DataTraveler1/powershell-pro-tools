$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$dir = Join-Path $env:RUNNER_TEMP 'ps-ssh'
$null = New-Item -ItemType Directory -Path $dir
$python = (Get-Command python.exe).Source
$pwsh = (Get-Command pwsh.exe).Source
& $python -m pip install --disable-pip-version-check --only-binary=:all: --target "$dir/lib" asyncssh==2.25.0
try {
    & "$env:WINDIR/System32/OpenSSH/ssh-keygen.exe" -t ed25519 -q -N '' -f "$dir/client"
    $srv = Start-Process -FilePath $python -ArgumentList @('-I', ('"{0}/server.py"' -f $PSScriptRoot), ('"{0}"' -f $pwsh)) -WindowStyle Hidden -PassThru -RedirectStandardError "$dir/server.err"
    $deadline = [datetime]::UtcNow.AddSeconds(25)
    while (!(Test-Path "$dir/ready.json")) {
        if ($srv.HasExited -or [datetime]::UtcNow -gt $deadline) {
            Get-Content "$dir/server.err" | Select-Object -Last 4
            throw 'SSH service did not become ready'
        }
        Start-Sleep -Milliseconds 200
    }
    $endpoint = Get-Content "$dir/ready.json" -Raw | ConvertFrom-Json
    $bound = @(Get-NetTCPConnection -State Listen -OwningProcess $endpoint.pid)
    if ($bound.Count -ne 1 -or $bound[0].LocalAddress -ne '127.0.0.1' -or $bound[0].LocalPort -ne $endpoint.port) { throw 'SSH listener mismatch' }
    $endpoint | ConvertTo-Json -Compress | Tee-Object "$env:RUNNER_TEMP/reports/listener.json"
    & "$PSScriptRoot/Run.ps1"
} finally {
    if ($srv -and !$srv.HasExited) { $srv.Kill($true); $srv.WaitForExit() }
    foreach ($file in 'client','client.pub','known_hosts') {
        $path = Join-Path $dir $file
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
}
