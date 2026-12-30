param([string]$Scenario)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:FIXTURE -ne (Join-Path $env:RUNNER_TEMP 'files08')) {throw 'Fixture scope'}
$names = @('Panel.ps1','Panel.designer.ps1','Panel.exe')
$prior = @('prior logic','prior designer','prior app')
$replacement = @('new logic','new designer','new app')
$cases = @('success','third-locked','third-changed','writer','interrupt-1','interrupt-2','interrupt-3','new-only-1','new-only-2')
if ($Scenario) {
    if ($Scenario -notin $cases) {throw 'Unexpected case'}
    $directory = Join-Path $env:FIXTURE $Scenario
    $files = [string[]]@($names | ForEach-Object {Join-Path $directory $_})
    $code = Get-Content -LiteralPath './FormDesigner.Generator/FormOutputTransaction.cs' -Raw
    # Control cases use unchanged source. Interruptions and the edit during
    # rollback add one hook after a successful publication on this runner.
    if ($Scenario -like 'interrupt-*' -or $Scenario -like 'new-only-*' -or $Scenario -eq 'writer') {
        $statement = 'published.Push(file);'
        if (!$code.Contains($statement)) {throw 'Publication checkpoint missing'}
        if ($Scenario -eq 'writer') {
            $hook = 'if (published.Count == 2) { File.WriteAllText(files[0], "concurrent edit"); throw new IOException("synthetic late failure"); }'
        } else {
            $threshold = [int]($Scenario.Split('-')[-1])
            $hook = "if (published.Count == $threshold) Environment.Exit(73);"
        }
        $code = $code.Replace($statement,"$statement $hook")
    }
    Add-Type -TypeDefinition $code
    $transaction = [IMS.FormDesigner.FormOutputTransaction]::new($files)
    $held = $null
    $outcome = [ordered]@{success=$false; recoveryMessage=$false; errorType=$null}
    try {
        for ($i=0; $i -lt $files.Count; $i++) {
            [IO.File]::WriteAllText($transaction.Stage($files[$i]),$replacement[$i])
        }
        if ($Scenario -eq 'third-locked') { $held = [IO.File]::Open($files[2],'Open','Read','Read') }
        if ($Scenario -eq 'third-changed') { [IO.File]::WriteAllText($files[2],'concurrent edit') }
        try {
            $transaction.Commit()
            $outcome.success = $true
        } catch {
            $outcome.errorType=$_.Exception.GetBaseException().GetType().Name
            $outcome.recoveryMessage=$_.Exception.Message -match 'Recover previous files from'
        }
    } finally {
        if ($held) { $held.Dispose() }
        $transaction.Dispose()
    }
    $outcome | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $directory 'outcome.json')
    exit 0
}
$rows = [Collections.Generic.List[object]]::new()
foreach ($case in $cases) {
    $directory = (New-Item -ItemType Directory -Path (Join-Path $env:FIXTURE $case)).FullName
    $existing = $case -notlike 'new-only-*'
    if ($existing) {
        for ($i=0; $i -lt $names.Count; $i++) { [IO.File]::WriteAllText((Join-Path $directory $names[$i]),$prior[$i]) }
    }
    $PSNativeCommandUseErrorActionPreference = $false
    pwsh -NoProfile -NonInteractive -File $PSCommandPath -Scenario $case
    $code = $LASTEXITCODE
    $interrupt = $case -like 'interrupt-*' -or !$existing
    if (($interrupt -and $code -ne 73) -or (!$interrupt -and $code -ne 0)) {throw "Unexpected exit $case $code"}
    $outcome = if (!$interrupt) { Get-Content -LiteralPath (Join-Path $directory 'outcome.json') -Raw | ConvertFrom-Json }
    $stage = @(Get-ChildItem -LiteralPath $directory -Directory -Filter '.form-*' -Force)
    $values = for ($i=0; $i -lt $names.Count; $i++) {
        $path = Join-Path $directory $names[$i]
        $visible = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) }
        $previous = if ($stage.Count -eq 1) {
            $backup = Join-Path $stage[0].FullName ($names[$i]+'.previous')
            if ([IO.File]::Exists($backup)) { [IO.File]::ReadAllText($backup) }
        }
        [ordered]@{file=$names[$i]; content=$visible; backup=$previous; priorPresent=($prior[$i] -in @($visible,$previous))}
    }
    $row = [ordered]@{
        case=$case; exitCode=$code; instrumented=($interrupt -or $case -eq 'writer')
        outcome=$outcome; stageCount=$stage.Count; files=$values
    }
    $rows.Add($row)
    Write-Host ($row | ConvertTo-Json -Depth 6 -Compress)
    [ordered]@{product=$env:PRODUCT; validation=$env:GITHUB_SHA; reports=$rows} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $env:REPORT
    if ($case -eq 'success' -and (!$outcome.success -or $stage.Count -or ($values.content -join ',') -ne ($replacement -join ','))) {throw 'Successful control'}
    if ($case -eq 'third-locked' -and ($outcome.success -or ($values.content -join ',') -ne ($prior -join ','))) {throw 'Rollback control'}
    if ($case -eq 'third-changed' -and ($outcome.success -or $values[2].content -ne 'concurrent edit' -or $values[0].content -ne $prior[0])) {throw 'Changed destination'}
    if ($case -eq 'writer' -and (!$outcome.recoveryMessage -or $values[0].content -ne 'concurrent edit' -or !$values[0].priorPresent)) {throw 'Writer control'}
    if ($existing -and $interrupt -and ($false -in $values.priorPresent)) {throw 'Unaccounted original'}
}
exit 0
