$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job only' }
$root = $env:RUNNER_TEMP
$fixture = (New-Item -Type Directory -Path "$root/Wsman").FullName
$image = 'mcr.microsoft.com/windows/servercore:ltsc2022'
try {
    # Private Docker NAT only. No host listener, host filesystem sharing or published ports.
    $container = docker run --pull never -d --name pptw --hostname PPTW --network nat --isolation process $image powershell.exe -NoLogo -NoProfile -NonInteractive -Command 'Start-Sleep -Seconds 1800'
    $inspect = @(docker inspect pptw | ConvertFrom-Json)[0]
    $address = $inspect.NetworkSettings.Networks.nat.IPAddress
    if ($address -notmatch '^(10\.|172\.(1[6-9]|2\d|3[01])\.|192\.168\.)' -or $inspect.HostConfig.PublishAllPorts -or (docker port pptw)) { throw 'Expected private container with no published ports' }
    $secret = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)) + '!4aZ'
    Write-Host "::add-mask::$secret"
    docker cp "$PSScriptRoot/Server.ps1" pptw:C:\Server.ps1
    $secret | docker exec -i pptw powershell.exe -NoLogo -NoProfile -NonInteractive -File C:\Server.ps1 -Address $address
    docker cp pptw:C:\leaf.cer "$fixture/leaf.cer"
    # Trust this short-lived, non-CA public leaf only on this ephemeral Windows runner.
    $leaf = Import-Certificate -FilePath "$fixture/leaf.cer" -CertStoreLocation Cert:\LocalMachine\Root
    if ($leaf.HasPrivateKey -or $leaf.Subject -ne "CN=$address") { throw 'Unexpected server certificate' }
    Write-Host 'Verified container certificate identity'
    $cred = [PSCredential]::new('PPTW\ProbeRemote',(ConvertTo-SecureString $secret -AsPlainText -Force))
    $cred | Export-Clixml -Path "$fixture/user.xml"
    $address | Set-Content "$fixture/ip.txt"
    docker exec --user ProbeRemote pptw powershell.exe -NoLogo -NoProfile -NonInteractive -Command 'Write-Host $env:USERNAME; Test-Path $env:USERPROFILE; Test-Path C:\Windows\System32\wsmprovhost.exe'
    Test-WSMan -ComputerName $address -UseSSL -Authentication Negotiate -Credential $cred
    $session = New-PSSession -ComputerName $address -UseSSL -Authentication Negotiate -Credential $cred -ConfigurationName ProbeShell -SessionOption (New-PSSessionOption -OpenTimeout 24000 -NoMachineProfile)
    try {
        $remote = Invoke-Command -Session $session { [pscustomobject]@{ name=$env:COMPUTERNAME; pid=$PID; host=$Host.Name; engine=$PSVersionTable.PSVersion.ToString() } }
        $uri = $session.Runspace.ConnectionInfo.ConnectionUri
        if ($remote.name -ne 'PPTW' -or $remote.name -eq $env:COMPUTERNAME -or $remote.PSComputerName -ne $address -or $uri.Scheme -ne 'https' -or $uri.Port -ne 5986) { throw 'Incorrect destination' }
        [ordered]@{
            image=$inspect.Image; name=$remote.name; pid=$remote.pid; host=$remote.host; engine=$remote.engine
            network='Docker NAT'; publishedPorts=0; scheme=$uri.Scheme; port=$uri.Port
            connection=$session.Runspace.ConnectionInfo.GetType().Name
        } | ConvertTo-Json | Tee-Object "$root/reports/endpoint.json"
    } finally { Remove-PSSession $session }
    if ($env:PSEXT) { & "$PSScriptRoot/Run.ps1" }
} catch {
    if ($container) {
        docker exec pptw powershell.exe -NoLogo -NoProfile -NonInteractive -Command "Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-WinRM/Operational'; Level=2,3} -MaxEvents 5 -ErrorAction SilentlyContinue | Format-List Id,Message; Get-WinEvent -FilterHashtable @{LogName='Application'; Level=2,3} -MaxEvents 5 -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{Id=`$_.Id; Account=`$_.Properties[5].Value; LogonType=`$_.Properties[8].Value } }; exit 0"
    }
    throw
} finally {
    if ($container) { docker rm -f pptw }
    if ($leaf) { Remove-Item -LiteralPath "Cert:\LocalMachine\Root\$($leaf.Thumbprint)" }
    if (Test-Path "$fixture/user.xml") { Remove-Item -LiteralPath "$fixture/user.xml" }
}
