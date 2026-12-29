param([int]$Index)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$dir = Join-Path $env:RUNNER_TEMP 'ps-ssh'
$result=[ordered]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString() }
try {
    $endpoint = Get-Content "$dir/ready.json" -Raw | ConvertFrom-Json
    $opts = @{
        StrictHostKeyChecking='yes'; UserKnownHostsFile="$dir/known_hosts".Replace('\','/')
        BatchMode='yes'; IdentitiesOnly='yes'; ConnectTimeout='10'; PreferredAuthentications='publickey'
    }
    $global:ProbeSshSession = New-PSSession -HostName '127.0.0.1' -Port $endpoint.port -UserName 'ppt' -KeyFilePath "$dir/client" -Subsystem 'powershell' -Options $opts -ConnectingTimeout 18000
    $p = $global:ProbeSshSession
    $p.Name = @('unused','Moon','River','Sand')[$Index]
    $result.name = $p.Name
    $result.initialState = [string]$p.State
    $result.sessionId = $p.Id
    $result.order = @(Microsoft.PowerShell.Core\Get-PSSession -ErrorAction Stop | ForEach-Object { $_.Id })
    $result.sessionRunspace = $p.Runspace.InstanceId.ToString()
    $result.transport = $p.Runspace.ConnectionInfo.GetType().Name
    $remote = Invoke-Command -Session $p -ScriptBlock {
        [pscustomobject]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString()
            version=$PSVersionTable.PSVersion.ToString(); sender=($null -ne $PSSenderInfo) }
    }
    $result.childPid = [int]$remote.pid
    $result.serverRunspace = $remote.runspace
    $result.serverVersion = $remote.version
    $result.sender = $remote.sender
    $result.computer = $remote.PSComputerName
    $result.remoteId = $remote.RunspaceId.ToString()
    $info = Get-Content "$dir/connection$($remote.pid).json" -Raw | ConvertFrom-Json
    $result.socket = $info
    $result.established = [bool]([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections() | Where-Object {
        $_.LocalEndPoint.ToString() -eq "127.0.0.1:$($endpoint.port)" -and
        $_.RemoteEndPoint.ToString() -eq "127.0.0.1:$($info.peerPort)" -and $_.State -eq 'Established'
    })
} catch {
    $result.errorId = $_.FullyQualifiedErrorId
    $result.line = $_.InvocationInfo.ScriptLineNumber
}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot "session$Index.json"),($result | ConvertTo-Json -Depth 5 -Compress))
