param(
    [Parameter(Mandatory)][string]$ModuleRoot,
    [ValidateSet('original','candidate')][string]$Mode,
    [string]$Report
)
$ErrorActionPreference = 'Stop'
$fixed = $Mode -eq 'candidate'
Import-Module (Join-Path $ModuleRoot PowerShellProTools.psd1) -Force
$dll = (Get-Command Merge-Script -CommandType Cmdlet).ImplementingType.Assembly.Location
if ($dll -ne (Join-Path $ModuleRoot PowerShellToolsPro.Cmdlets.dll)) { throw "Wrong cmdlet $dll" }
if ($env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) { throw 'Requires an ephemeral Windows runner' }
$root = Join-Path $env:RUNNER_TEMP ("bundle-check-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $root
$beforeTemp,$beforeTmp = $env:TEMP,$env:TMP
$results = [ordered]@{}
$errorsFound = [Collections.Generic.List[string]]::new()
function Check([string]$name,$actual,$wanted) {
    $results.Add($name,$actual)
    Write-Host "$name = $actual"
    if ($actual -cne $wanted) { $errorsFound.Add("$name expected '$wanted', got '$actual'") }
}
function Fixture([string]$id) {
    $script:dir = Join-Path $root $id
    $script:scratch = Join-Path $dir scratch
    $script:src = Join-Path $dir 'source folder'
    $script:out = Join-Path $dir output
    $null = New-Item -ItemType Directory -Path $dir,$scratch,$src,$out
    $env:TEMP = $env:TMP = $scratch
    if ([IO.Path]::GetTempPath().TrimEnd('\') -ine $scratch -or !$scratch.StartsWith($root+'\')) {
        throw 'Refusing to run outside the disposable fixture'
    }
    $script:shared = Join-Path $scratch 'sample.ps1'
    $script:dest = Join-Path $out 'sample.ps1'
}
function Add-Root($folder,$label) {
    $entry = Join-Path $folder sample.ps1
    [IO.File]::WriteAllText($entry,". .\helper.ps1"+[Environment]::NewLine+'Get-Fixture')
    [IO.File]::WriteAllText((Join-Path $folder helper.ps1),'function Get-Fixture { "'+$label+'" }')
    $entry
}
function Hash($path) { (Get-FileHash -LiteralPath $path).Hash }
function Check-Bundle($name,$result,$expected,$marker) {
    if (!$result.Success -or $result.OutputFileName -ine $expected) { throw "Unexpected output in $name" }
    $data = [IO.File]::ReadAllBytes($expected)
    Check "$name BOM" ([BitConverter]::ToString($data,0,3)) 'EF-BB-BF'
    Check "$name inlined" (![IO.File]::ReadAllText($expected).Contains('helper.ps1')) $true
    Check "$name result" (& $expected) $marker
}

try {
    Fixture 'unrelated'
    $entry = Add-Root $src 'from-script'
    [IO.File]::WriteAllText($shared,'# unrelated fixture')
    [IO.File]::WriteAllText($dest,('# long previous output' * 80))
    $prior = Hash $shared
    $source = Hash $entry
    $r = Merge-Script -Script $entry -OutputPath $out -Bundle -ErrorAction Stop
    Check-Bundle 'normal' $r $dest 'from-script'
    Check 'ordinary source unchanged' ((Hash $entry) -eq $source) $true
    Check 'unrelated temp file unchanged' ((Hash $shared) -eq $prior) $fixed
    Check 'unrelated temp file equals bundle' ((Hash $shared) -eq (Hash $dest)) (!$fixed)
    Check 'old output truncated' (![IO.File]::ReadAllText($dest).Contains('previous output')) $true

    Fixture 'source-temp'
    $entry = Add-Root $scratch 'from-temp'
    $source = Hash $entry
    $r = Merge-Script -Script $entry -OutputPath $out -Bundle -ErrorAction Stop
    Check-Bundle 'temp source' $r $dest 'from-temp'
    Check 'temp source unchanged' ((Hash $entry) -eq $source) $fixed
    Check 'temp source replaced by bundle' ((Hash $entry) -eq (Hash $dest)) (!$fixed)

    Fixture 'same-destination'
    $entry = Add-Root $src 'same-directory'
    $source = Hash $entry
    $rejection = ''
    try { $null = Merge-Script -Script $entry -OutputPath $src -Bundle -ErrorAction Stop }
    catch { $rejection = $_.Exception.Message }
    Write-Host "In-place response '$rejection'"
    Check 'same directory rejected' ($rejection.Length -gt 0) $fixed
    Check 'same directory source unchanged' ((Hash $entry) -eq $source) $fixed

    Fixture 'same-name'
    $entry = Add-Root $src 'first'
    $other = Add-Root $out 'second'
    [IO.File]::WriteAllText($shared,'# independent scratch file')
    $prior = Hash $shared
    $owned = [Collections.Generic.List[object]]::new()
    $stages = foreach ($inputPath in $entry,$other) {
        $process = [PowerShellToolsPro.Packager.PackageProcess]::new()
        $process.Bundle = $true
        $process.PackAsExecutable = $true
        $process.Script = $inputPath
        $process.OutputDirectory = $dir
        $stage = [PowerShellToolsPro.Packager.BundleStage]::new()
        $item = $stage.Execute($process,$null)
        if (!$item.Success -or !$item.Data.ContainsKey('Modules')) { throw 'Missing stage metadata' }
        if ([IO.Path]::GetFileName($item.OutputFileName) -cne 'sample.ps1') { throw 'Changed output basename' }
        $owned.Add($item)
        $item.OutputFileName
    }
    Check 'distinct executable intermediates' ($stages[0] -ine $stages[1]) $fixed
    Check 'first intermediate still intact' ([IO.File]::ReadAllText($stages[0]).Contains('"first"')) $fixed
    Check 'second intermediate intact' ([IO.File]::ReadAllText($stages[1]).Contains('"second"')) $true
    Check 'executable staging preserves bystander' ((Hash $shared) -eq $prior) $fixed

    if ($fixed) {
        foreach ($bundle in $owned) { $bundle.Dispose() }
        Check 'direct executable stages cleaned' (@(Get-ChildItem -LiteralPath $scratch -Directory).Count) 0
        Check 'unrelated scratch file retained after cleanup' ((Hash $shared) -eq $prior) $true

        foreach ($alias in 'hardlink','junction') {
            Fixture $alias
            $entry = Add-Root $src 'alias'
            $hash = Hash $entry
            $target = $out
            if ($alias -eq 'hardlink') {
                $null = New-Item -ItemType HardLink -Path $dest -Target $entry
            } else {
                $target = Join-Path $dir sourceAlias
                $null = New-Item -ItemType Junction -Path $target -Target $src
            }
            $rejected = $false
            try { $null = Merge-Script -Script $entry -OutputPath $target -Bundle -ErrorAction Stop }
            catch { Write-Host "$alias rejected $($_.Exception.Message)"; $rejected = $true }
            Check "$alias output rejected" $rejected $true
            Check "$alias original bytes" ((Hash $entry) -eq $hash) $true
            Check "$alias staging cleaned" (@(Get-ChildItem -LiteralPath $scratch -Directory).Count) 0
        }
        Fixture 'output-under-temp'
        $entry = Add-Root $src 'temp-result'
        $r = Merge-Script -Script $entry -OutputPath $scratch -Bundle -ErrorAction Stop
        Check-Bundle 'explicit temp output' $r $shared 'temp-result'
        Check 'bundle-only staging cleaned' (@(Get-ChildItem -LiteralPath $scratch -Directory).Count) 0

        foreach ($failure in 'blocked-bin','event-exception') {
            Fixture $failure
            $entry = Add-Root $src 'intact'
            $source = Hash $entry
            [IO.File]::WriteAllText($shared,'# bystander')
            $prior = Hash $shared
            [IO.File]::WriteAllText((Join-Path $out 'bin'),'# prevent compiler writes')
            $process = [PowerShellToolsPro.Packager.PackageProcess]::new()
            $process.Bundle = $true
            $process.PackAsExecutable = $true
            $process.Script = $entry
            $process.OutputDirectory = $out
            $script:observed = $null
            $process.add_OnMessage({
                param($sender,$message)
                if ($message -like 'Packaging *sample.ps1') {
                    $script:observed = $message.Substring('Packaging '.Length)
                    if ($failure -eq 'event-exception') { throw 'fixture stop after staging' }
                }
            })
            $outcome = try { $process.Execute().Success.ToString() } catch { $_.Exception.Message }
            Write-Host "$failure status $outcome"
            if ($failure -eq 'event-exception') {
                Check 'injected exception surfaced' ($outcome -like '*fixture stop after staging*') $true
            } else {
                Check 'failed compilation reported' $outcome 'False'
            }
            Check "$failure observed staged input" ([bool]$script:observed -and $script:observed.StartsWith($scratch+'\')) $true
            Check "$failure staging cleaned" (@(Get-ChildItem -LiteralPath $scratch -Directory).Count) 0
            Check "$failure source and bystander unchanged" ((Hash $entry) -eq $source -and (Hash $shared) -eq $prior) $true
        }
    }
} finally {
    $env:TEMP,$env:TMP = $beforeTemp,$beforeTmp
    [ordered]@{source=$env:REVISION;workflow=$env:GITHUB_SHA;mode=$Mode;pwsh=$PSVersionTable.PSVersion.ToString();cmdlets=(Hash $dll);outcomes=$results;errors=$errorsFound} |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Report -Encoding utf8
}
if ($errorsFound.Count) { throw ($errorsFound -join [Environment]::NewLine) }
Write-Host "Verified $($results.Count) staging checks on $env:REVISION ($Mode)"
