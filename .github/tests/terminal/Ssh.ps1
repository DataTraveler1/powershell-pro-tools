$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$dir = Join-Path $env:RUNNER_TEMP 'ps-ssh'
$bundle = "$dir/portable"
$null = New-Item -ItemType Directory -Path "$bundle/py/Lib"
$python = (Get-Command python.exe).Source
$base = & $python -I -c 'import sys; print(sys.base_prefix)'
# Copy the runner's interpreter and its standard library, never its site packages.
Copy-Item "$base/python.exe","$base/*.dll","$base/DLLs" "$bundle/py" -Recurse
Get-ChildItem -LiteralPath "$base/Lib" | Where-Object { $_.Name -notin "site-packages","__pycache__","test" } | Copy-Item -Destination "$bundle/py/Lib" -Recurse
& $python -m pip install --disable-pip-version-check --only-binary=:all: --target "$bundle/lib" asyncssh==2.25.0
Copy-Item "$PSScriptRoot/server.py" $bundle
# Some fresh runners report Docker installed before its Windows service accepts requests.
$service=Get-Service -Name docker
if($service.Status -eq 'Stopped'){ Start-Service -Name docker }
$deadline=[datetime]::UtcNow.AddSeconds(90)
$available=$false
do {
    $available=try { (docker version --format '{{.Server.Os}}' 2>$null) -eq 'windows' } catch { $false }
    if (!$available) { Start-Sleep -Seconds 3 }
} until ($available -or [datetime]::UtcNow -ge $deadline)
if (!$available) {throw 'Windows container service unavailable'}
$image = 'mcr.microsoft.com/windows/servercore:ltsc2022'
try {
    & "$env:WINDIR/System32/OpenSSH/ssh-keygen.exe" -t ed25519 -q -N '' -f "$dir/client"
    Copy-Item "$dir/client.pub" $bundle
    $active = @()
    foreach ($target in 'A','B') {
        $name='pptssh'+$target.ToLowerInvariant()
        $hostname='PPTSSH'+$target
        $null = docker run --pull never -d --name $name --hostname $hostname --network nat --isolation process $image powershell.exe -NoLogo -NoProfile -NonInteractive -Command 'Start-Sleep -Seconds 1800'
        $active += $name
        $inspect = @(docker inspect $name | ConvertFrom-Json)[0]
        $address = $inspect.NetworkSettings.Networks.nat.IPAddress
        $gateway = $inspect.NetworkSettings.Networks.nat.Gateway
        $private = '^(10\.|172\.(1[6-9]|2\d|3[01])\.|192\.168\.)'
        if ($address -notmatch $private -or $gateway -notmatch $private -or $address -eq $gateway -or
            $inspect.Mounts.Count -ne 0 -or $inspect.HostConfig.PublishAllPorts -or (docker port $name)) {
            throw 'Expected a private, unmounted NAT container with no published ports'
        }
        Write-Host 'Copying disposable server runtimes'
        docker cp "$bundle" "${name}:C:\portable"
        docker cp "$PSHOME" "${name}:C:\pwsh"
        $srv = Start-Process docker.exe -ArgumentList @('exec',$name,'C:\portable\py\python.exe','-I','C:\portable\server.py','C:\pwsh\pwsh.exe',$address,$gateway) -WindowStyle Hidden -PassThru -RedirectStandardError "$dir/server$target.err"
        $deadline = [datetime]::UtcNow.AddSeconds(30)
        do {
            if ($srv.HasExited -or [datetime]::UtcNow -gt $deadline) {
                Get-Content "$dir/server$target.err" | Select-Object -Last 5
                throw 'SSH service did not become ready'
            }
            Start-Sleep -Seconds 1
            $ready = docker exec $name cmd.exe /d /c 'if exist C:\portable\ready.json echo ok'
        } until ($ready -match 'ok')
        docker cp "${name}:C:\portable\known_hosts" "$dir/known_hosts$target"
        docker cp "${name}:C:\portable\ready.json" "$dir/ready$target.json"
        $endpoint = Get-Content "$dir/ready$target.json" -Raw | ConvertFrom-Json
        if ($endpoint.address -ne $address -or $endpoint.gateway -ne $gateway) { throw 'SSH listener mismatch' }
        [ordered]@{image=$inspect.Image; name=$hostname; network='Docker NAT'; publishedPorts=0; mounts=0; endpoint=$endpoint} |
            ConvertTo-Json -Depth 5 -Compress | Tee-Object "$env:RUNNER_TEMP/reports/listener$target.json"
    }
    $east=Get-Content "$dir/readyA.json" -Raw|ConvertFrom-Json
    if ($east.address -eq $address) { throw 'Expected distinct private addresses' }
    & "$PSScriptRoot/Run.ps1"
} finally {
    foreach ($name in $active) { docker rm -f $name }
    foreach ($file in 'client','client.pub','known_hostsA','known_hostsB') {
        $path = Join-Path $dir $file
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
}
