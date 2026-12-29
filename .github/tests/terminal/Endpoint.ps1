$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job only' }
$root=$env:RUNNER_TEMP
$fixture=(New-Item -Type Directory "$root/Wsman").FullName
$address='127.0.0.1'
$selector=@{Address='IP:127.0.0.1';Transport='HTTPS'}
$port=36586
try {
    $secret=[Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))+'!4aZ'
    Write-Host "::add-mask::$secret"
    $cred=[PSCredential]::new("$env:COMPUTERNAME\ProbeRemote",(ConvertTo-SecureString $secret -AsPlainText -Force))
    $user=New-LocalUser -Name ProbeRemote -Password $cred.Password -AccountExpires (Get-Date).AddHours(1)
    Add-LocalGroupMember Users -Member $user
    Add-LocalGroupMember 'Remote Management Users' -Member $user
    $cred | Export-Clixml "$fixture/user.xml"
    $markers=(New-Item -Type Directory -Path 'C:\Markers').FullName
    $acl=Get-Acl $markers
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user.SID,'Modify','ContainerInherit,ObjectInherit','None','Allow'))
    Set-Acl -Path $markers -AclObject $acl

    $leaf = New-SelfSignedCertificate -Subject "CN=$address" -Type SSLServerAuthentication -CertStoreLocation Cert:\LocalMachine\My -NotAfter (Get-Date).AddHours(1) -TextExtension @("2.5.29.17={text}IPAddress=$address","2.5.29.19={critical}{text}CA=false")
    $null = Export-Certificate -Cert $leaf -FilePath "$fixture/leaf.cer"
    $trust=Import-Certificate -FilePath "$fixture/leaf.cer" -CertStoreLocation Cert:\LocalMachine\Root
    if (Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue) { throw 'Port in use' }
    # Bind WinRM only to IPv4 loopback. Block inbound traffic to the new port on all network interfaces first.
    $block = New-NetFirewallRule -DisplayName 'Disposable WSMan probe network block' -Direction Inbound -Action Block -Protocol TCP -LocalPort $port
    $api = New-Object -ComObject WSMan.Automation
    $mgr = $api.CreateSession()
    $resource='http://schemas.microsoft.com/wbem/wsman/1/config/listener'
    $locator=$api.CreateResourceLocator($resource)
    $locator.AddSelector('Address', $selector.Address)
    $locator.AddSelector('Transport', $selector.Transport)
    $xml = '<Listener xmlns="{0}"><Port>{1}</Port><Hostname>{2}</Hostname><CertificateThumbprint>{3}</CertificateThumbprint></Listener>' -f $resource,$port,$address,$leaf.Thumbprint
    $null = $mgr.Create($locator,$xml,0)
    $listener=$true
    Start-Sleep -Seconds 2
    $bound=([xml]$mgr.Get($locator,0)).Listener
    if ($bound.Address -ne $selector.Address -or $bound.Port -ne $port -or $bound.Transport -ne 'HTTPS' -or @($bound.ListeningOn).Count -ne 1 -or $bound.ListeningOn -ne $address) { throw 'Incorrect listener' }
    $bound | Select-Object Address,Port,Transport,ListeningOn | Format-List
    $session=New-PSSession -ComputerName $address -UseSSL -Port $port -Authentication Negotiate -Credential $cred -ConfigurationName Microsoft.PowerShell -SessionOption (New-PSSessionOption -OpenTimeout 18000)
    try {
        $remote=Invoke-Command -Session $session { [pscustomobject]@{ pid=$PID; user=$env:USERNAME; host=$Host.Name; engine=$PSVersionTable.PSVersion.ToString() } }
        if ($remote.pid -eq $PID -or $remote.user -ne $user.Name -or $remote.PSComputerName -ne $address) { throw 'Incorrect session identity' }
        [ordered]@{
            pid=$remote.pid; host=$remote.host; engine=$remote.engine; network='IPv4 loopback'; bound=$bound.ListeningOn
            port=$port; scheme=$session.Runspace.ConnectionInfo.ConnectionUri.Scheme
            connection=$session.Runspace.ConnectionInfo.GetType().Name
        } | ConvertTo-Json | Tee-Object "$root/reports/endpoint.json"
    } finally { Remove-PSSession $session }
    & "$PSScriptRoot/Run.ps1"
} finally {
    if ($user) { Remove-LocalUser -SID $user.SID }
    if ($listener) { $mgr.Delete($locator,0) }
    if ($block) { Remove-NetFirewallRule -Name $block.Name }
    if ($trust) { Remove-Item -LiteralPath "Cert:\LocalMachine\Root\$($trust.Thumbprint)" }
    if ($leaf) { Remove-Item -LiteralPath "Cert:\LocalMachine\My\$($leaf.Thumbprint)" -DeleteKey }
    if (Test-Path "$fixture/user.xml") { Remove-Item -LiteralPath "$fixture/user.xml" }
}
