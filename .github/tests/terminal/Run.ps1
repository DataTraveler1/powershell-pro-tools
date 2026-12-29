using namespace System.Management.Automation.Language
using namespace System.Reflection.PortableExecutable
using namespace System.Reflection.Metadata

# Read the .NET Framework host's embedded script without loading or running it.
function Read-EmbeddedScript($File, $Record) {
    $stream = [IO.File]::OpenRead($File)
    try {
        $pe = [PEReader]::new($stream)
        try {
            $md = [PEReaderExtensions]::GetMetadataReader($pe)
            $Record.assembly = $md.GetString($md.GetAssemblyDefinition().Name)
            if ($Record.assembly -cne [IO.Path]::GetFileNameWithoutExtension($File)) { throw 'Unexpected assembly name' }
            $resources = @(foreach ($handle in $md.ManifestResources) {
                $item = $md.GetManifestResource($handle)
                if ($md.GetString($item.Name).EndsWith('.script.ps1')) { $item }
            })
            if ($resources.Count -ne 1) { throw "Found $($resources.Count) script resources in $File" }
            $Record.resource = $md.GetString($resources[0].Name)
            $rva = $pe.PEHeaders.CorHeader.ResourcesDirectory.RelativeVirtualAddress + [int]$resources[0].Offset
            $block = $pe.GetSectionData($rva)
            $length = [BitConverter]::ToInt32([byte[]]$block.GetContent(0,4),0)
            return [Text.Encoding]::UTF8.GetString([byte[]]$block.GetContent(4,$length)).TrimStart([char]0xfeff)
        } finally { $pe.Dispose() }
    } finally { $stream.Dispose() }
}

$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-TerminalCase([string]$Mode, [bool]$Enabled, [switch]$Restart, [switch]$Cycle, [switch]$Override, [string]$Scenario='') {
    $name = "$Mode-$Enabled$Scenario" + $(if ($Override) { '-override' })
    $profile = "$root/$name"
    $user = "$profile/user"
    $extensions = "$profile/ext"
    $probe = "$extensions/fixture.ppt-probe-0.0.1"
    $project = "$profile/project"
    $report = "$root/reports/$name.jsonl"
    Write-Host "Testing $name on VS Code $env:EDITOR, Microsoft PowerShell $env:PSEXT"
    $null = New-Item -Type Directory -Path "$user/User",$probe,"$project/.vscode"
    $settings = @{
        'update.mode'='none'; 'extensions.autoUpdate'='off'; 'extensions.autoCheckUpdates'=$false
        'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
        'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
        'powershell.startAutomatically'=($Scenario -ne '-manual')
        'powershell.integratedConsole.startInBackground'=($Scenario -eq '-hidden')
        'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
        'terminal.integrated.enablePersistentSessions'=$Enabled -xor $Override.IsPresent
        'terminal.integrated.persistentSessionReviveProcess'='onExitAndWindowClose'
    }
    $settings | ConvertTo-Json | Set-Content "$user/User/settings.json"
    $workspace = @{}
    'class Fixture {}' | Set-Content "$project/seed.cs"
    'function Get-PairMarker {}' | Set-Content "$project/seed.ps1"

    if ($Override) { $workspace['terminal.integrated.enablePersistentSessions'] = $Enabled }
    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    if ($Mode -ne 'microsoft') {
        $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
        Copy-Item "$root/unpacked/extension" $target -Recurse

    }
    Copy-Item "$PSScriptRoot/probe.js" $probe

    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        ambiguity=($Scenario -eq '-selection'); manual=($Scenario -eq '-manual')
        debug=($Scenario -eq '-debug')
        candidate=($env:PRODUCT -ne $env:CONTROL); scenario=$Scenario
        restart=$Restart.IsPresent; cycle=$Cycle.IsPresent
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    foreach ($launch in 1,2) {
        $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
        $deadline = [datetime]::UtcNow.AddSeconds($(if ($Cycle) { 240 } else { 380 }))
        while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Seconds 1
            if (Test-Path $report) {
                $items = @(Get-Content $report)
                $items | Select-Object -Skip $lines | ForEach-Object { Write-Host $_ }
                $lines = $items.Count
            }
        }
        if (!$editor.HasExited) {
            $editor.Kill($true)
            throw 'Disposable editor timeout'
        }
        if (!(Test-Path $report)) { throw "Probe did not activate. Editor exit $($editor.ExitCode)" }
        $events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
        if ('failure' -in $events.event) { throw "Probe failed: $(($events | Where-Object event -eq failure).message)" }
        if ('done' -in $events.event) { break }
        if ($launch -ne 1 -or !$Cycle -or (Get-Content "$probe/phase") -ne 'relaunch') { throw 'Unexpected early exit' }
    }
    if (!(($events | Where-Object event -eq done))) { throw 'Missing completion' }
    if ($Cycle -and (Compare-Object @('cold','reload','extension-host','relaunch') @($events | Where-Object event -eq start | ForEach-Object phase))) { throw 'Incomplete lifecycle' }
    $checks = foreach ($i in 0,1) {
        $old = @($settings,$workspace)[$i]
        $new = Get-Content -LiteralPath $files[$i] -Raw | ConvertFrom-Json -AsHashtable
        $keys = @($old.Keys) + @($new.Keys) | Sort-Object -Unique
        $changed = @($keys | Where-Object {
            !$old.ContainsKey($_) -or !$new.ContainsKey($_) -or
            (ConvertTo-Json $old[$_] -Compress) -cne (ConvertTo-Json $new[$_] -Compress)
        })
        [ordered]@{ scope=@('user','workspace')[$i]; keys=$changed
            identical=($initial[$i] -ceq (Get-FileHash -LiteralPath $files[$i]).Hash) }
    }
    $checks | ConvertTo-Json -Depth 5 -Compress | Tee-Object "$root/reports/$name-settings.json"
    if ($checks | Where-Object { $_['keys'] -match '^(terminal|poshProTools)\.' }) { throw 'Terminal or product settings changed' }
    if ($checks | Where-Object {!$_.identical}) { throw 'Settings changed' }
    if (@($events | Where-Object event -eq result).Count -ne 1) { throw 'Missing observation' }
}
Invoke-TerminalCase exact $true -Scenario 'forms'
$exe = "$root/exact-Trueforms/project/tool.form.exe"
$record = [ordered]@{product=$env:PRODUCT; sha=(Get-FileHash -LiteralPath $exe).Hash}
$content = Read-EmbeddedScript $exe $record
$errorsFound = $null
$ast = [Parser]::ParseInput($content,[ref]$null,[ref]$errorsFound)
$record.functions = @($ast.FindAll({param($n) $n -is [FunctionDefinitionAst]},$true)|ForEach-Object Name)
if ($errorsFound -or !$content.Contains('live-marker:') -or $content.Contains('.form.designer.ps1') -or $content.Contains('\.form-') -or
    !$content.Contains('$Form1.ShowDialog()') -or $record.functions -notcontains 'Get-Fixture' -or
    $record.functions -notcontains 'InitializeComponent') { throw 'Unexpected embedded source' }
$record | ConvertTo-Json -Depth 4 | Tee-Object "$root/reports/executable.json"
