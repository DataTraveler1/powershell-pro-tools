# Called only for the two tagged terminal processes in this runner's disposable
# profile. The independent SDK runspace never submits terminal input as commands.
param(
    [Parameter(Mandatory)][int]$TargetProcess,
    [ValidateSet('read','by-name')][string]$Action='read',
    [string]$TerminalName=''
)
$ErrorActionPreference='Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or
    $env:PPT08_PROFILE -notmatch '^[a-f0-9]{32}$') {throw 'Runner scope'}
$target=[Diagnostics.Process]::GetProcessById($TargetProcess)
$client=[Diagnostics.Process]::GetCurrentProcess()
if ($target.StartTime -gt $client.StartTime -or $target.MainModule.FileName -ne $client.MainModule.FileName) {throw 'Unexpected process'}
$probe={
    param($proc,$started,$tag,$action,$name)
    $ErrorActionPreference='Stop'
    if ($PID -ne $proc -or ($tag -cne $env:PPT08_PROFILE) -or [Diagnostics.Process]::GetCurrentProcess().StartTime.ToFileTimeUtc() -ne $started) {
        throw 'Fixture process changed'
    }
    if ($action -eq 'by-name') {
        $text = switch -CaseSensitive ($name) {
            'PowerShell Extension' { '#PPT08D' }
            'PPT08 Ordinary' { '#PPT08E' }
            default { throw 'Unexpected synthetic terminal name' }
        }
        $path=$env:PPT08_DLL
        if ((Get-FileHash -LiteralPath $path).Hash -cne 'A6A3DFAB5F53F2365CEF6AF3E5085C68160007158E4A2E6C98498100D8E750F4') {throw 'Bridge mismatch'}
        $module=Import-Module -Name $path -PassThru -ErrorAction Stop
        $send=$module.ExportedCmdlets['Send-VSCodeTerminalText']
        if ($send.ImplementingType.Assembly.Location -ne $path) {throw 'Unexpected cmdlet'}
        & $send -Name $name -Text $text -AddNewLine:$false -Wait -ErrorAction Stop
        return (@{pid=$PID; invoked=$true} | ConvertTo-Json -Compress)
    }
    $types=@(foreach($assembly in [AppDomain]::CurrentDomain.GetAssemblies()) {
        $type=$assembly.GetType('Microsoft.PowerShell.PSConsoleReadLine',$false)
        if ($type) { $type }
    })
    if ($types.Count -ne 1) {
        return (@{pid=$PID; count=$types.Count} | ConvertTo-Json -Compress)
    }
    $reader=$types[0]
    $line=''
    $cursor=0
    $reader::GetBufferState([ref]$line,[ref]$cursor)
    # Only return known markers. Never include arbitrary terminal contents.
    if ($line -cnotmatch '\A(?:#PPT08[A-G]){0,7}\z') { throw 'Unrecognized buffer' }
    @{pid=$PID; count=1; started=$started.ToString(); markers=$line; cursor=$cursor} | ConvertTo-Json -Compress
}
$info=[System.Management.Automation.Runspaces.NamedPipeConnectionInfo]::new($TargetProcess)
$info.OpenTimeout=5000
$worker=[runspacefactory]::CreateRunspace($info)
$ps=[powershell]::Create()
try {
    $worker.Open()
    $ps.Runspace=$worker
    $null=$ps.AddScript($probe.ToString()).AddArgument($TargetProcess).AddArgument($target.StartTime.ToFileTimeUtc())
    $null=$ps.AddArgument($env:PPT08_PROFILE).AddArgument($Action).AddArgument($TerminalName)
    $result=$ps.Invoke()
    if ($ps.Streams.Error.Count) { throw $ps.Streams.Error[0] }
    if ($result.Count -ne 1) {throw 'Unexpected observer response'}
    [Console]::WriteLine([string]$result[0])
} finally {
    $ps.Dispose()
    $worker.Dispose()
}
