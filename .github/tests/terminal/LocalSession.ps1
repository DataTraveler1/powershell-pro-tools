$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$result=[ordered]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString() }
try {
    $fixture = "$env:RUNNER_TEMP/Wsman"
    $ip = Get-Content -LiteralPath "$fixture/ip.txt"
    $cred = Import-Clixml "$fixture/user.xml"
    $global:ProbeSession = New-PSSession -ComputerName $ip -UseSSL -Authentication Negotiate -Credential $cred -ConfigurationName Microsoft.PowerShell
    $p = $global:ProbeSession
    $result.initialState = [string]$p.State
    $result.sessionId = $p.Id
    $result.sessionRunspace = $p.Runspace.InstanceId.ToString()
    $info = $p.Runspace.ConnectionInfo
    $result.transport = $info.GetType().Name
    $result.tls = $info.ConnectionUri.Scheme -eq 'https' -and $info.ConnectionUri.Host -eq $ip -and $info.ConnectionUri.Port -eq 5986
    $remote = Invoke-Command -Session $p {
        $global:PptTestId = [guid]::NewGuid().ToString('N')
        [pscustomobject]@{ pid=$PID; name=$env:COMPUTERNAME; token=$global:PptTestId; edition=$PSVersionTable.PSEdition }
    }
    $result.childPid = $remote.pid
    $result.childName = $remote.name
    $result.childToken = $remote.token
    $result.sameRunspace = $remote.RunspaceId -eq $p.Runspace.InstanceId
    $result.remote = $remote.PSComputerName -eq $ip -and $remote.name -ne $env:COMPUTERNAME -and $remote.edition -eq 'Desktop'
    $result.tcp = @([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections() | Where-Object {
        $_.State -eq 'Established' -and $_.RemoteEndPoint.Address.ToString() -eq $ip -and $_.RemoteEndPoint.Port -eq 5986
    }).Count
} catch {
    $result.errorId = $_.FullyQualifiedErrorId
}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot "session.json"),($result | ConvertTo-Json -Compress))
