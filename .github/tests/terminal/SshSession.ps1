param([int]$Index)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$dir = Join-Path $env:RUNNER_TEMP 'ps-ssh'
$result=[ordered]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString() }
try {
    $label=@('unused','A','B')[$Index]
    $endpoint = Get-Content "$dir/ready$label.json" -Raw | ConvertFrom-Json
    $opts = @{
        StrictHostKeyChecking='yes'; UserKnownHostsFile="$dir/known_hosts$label".Replace('\','/')
        BatchMode='yes'; IdentitiesOnly='yes'; ConnectTimeout='10'; PreferredAuthentications='publickey'
    }
    $global:ProbeSshSession = New-PSSession -HostName $endpoint.address -Port $endpoint.port -UserName 'ppt' -KeyFilePath "$dir/client" -Subsystem 'powershell' -Options $opts -ConnectingTimeout 18000
    $p = $global:ProbeSshSession
    $p.Name = "Target$label"
    $result.name = $p.Name
    $result.options = @(Microsoft.PowerShell.Core\Get-PSSession | ForEach-Object { $_.Id })
    $result.initialState = [string]$p.State
    $result.sessionId = $p.Id
    $result.sessionRunspace = $p.Runspace.InstanceId.ToString()
    $result.transport = $p.Runspace.ConnectionInfo.GetType().Name
    $remote = Invoke-Command -Session $p -ScriptBlock {
        [pscustomobject]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString()
            name=$env:COMPUTERNAME; socket=[IO.File]::ReadAllText("C:\portable\connection$PID.json")
            version=$PSVersionTable.PSVersion.ToString(); sender=($null -ne $PSSenderInfo) }
    }
    $result.childPid = [int]$remote.pid
    $result.serverRunspace = $remote.runspace
    $result.serverVersion = $remote.version
    $result.sender = $remote.sender
    $result.computer = $remote.PSComputerName
    $result.remoteId = $remote.RunspaceId.ToString()
    $result.childName = $remote.name
    $info = $remote.socket | ConvertFrom-Json
    $result.socket = $info
    $result.established = [bool]([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections() | Where-Object {
        $_.LocalEndPoint.ToString() -eq "$($endpoint.gateway):$($info.peerPort)" -and
        $_.RemoteEndPoint.ToString() -eq "$($endpoint.address):$($endpoint.port)" -and $_.State -eq 'Established'
    })
} catch {
    $result.errorId = $_.FullyQualifiedErrorId
    $result.line = $_.InvocationInfo.ScriptLineNumber
}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot "session$Index.json"),($result | ConvertTo-Json -Depth 5 -Compress))
