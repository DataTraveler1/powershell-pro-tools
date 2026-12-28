$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellToolsPro.Cmdlets'
$file = 'PowerShellProTools.psd1'
$original = (Get-FileHash -LiteralPath "$project/$file").Hash
foreach ($rev in $env:BASE,$env:FIX,$env:ALL27,$env:ALL28,$env:COMBINED) {
    $stable = $rev -in $env:FIX,$env:ALL28,$env:COMBINED
    $integrated = $rev -in $env:ALL27,$env:ALL28,$env:COMBINED
    $root = "$env:RUNNER_TEMP/generator $($rev.Substring(0,7))"
    $target = "$root/$project"
    $other = "$root/alternate path"
    $null = New-Item -ItemType Directory -Path "$target/en-US","$root/Build",$other
    Copy-Item -LiteralPath ./Build/sign.ps1 -Destination "$root/Build"
    Copy-Item -LiteralPath ./poshtools.version.txt -Destination $root
    foreach ($inputFile in 'PowerShellProTools.psm1','CreateHelp.ps1','Help') {
        Copy-Item -LiteralPath "$project/$inputFile" -Destination $target -Recurse
    }
    $script = "$target/post-build.ps1"
    git show "${rev}:$project/post-build.ps1" | Set-Content -LiteralPath $script -Encoding utf8
    $ids = foreach ($case in 'missing','repeat','stale','alternate','future') {
        if ($case -eq 'future' -and !$integrated) { continue }
        $options = @{}
        $result = "$target/$file"
        if ($case -eq 'stale') {
            Set-Content -LiteralPath $result -Value "@{ GUID = '$env:GALLERY' }"
        }
        if ($case -eq 'alternate') {
            $options.OutDir = $other
            $result = "$other/$file"
            Copy-Item -LiteralPath "$target/PowerShellProTools.psm1" -Destination $other
        }
        if ($case -eq 'future') { Set-Content -LiteralPath "$root/poshtools.version.txt" -Value '  2030.4.17  ' }
        $expected = if ($case -eq 'future') { '2030.4.17' } elseif ($integrated) { '2026.2.1' } else { '2025.2.0' }
        try {
            $ErrorActionPreference = 'Continue'
            $output = @(& $script @options 2>&1)
        } finally { $ErrorActionPreference = 'Stop' }
        $problems = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        foreach ($problem in $problems) {
            if ($problem.Exception.Message -notmatch 'PowerShellToolsPro\.Cmdlets\.dll' -or
                $problem.InvocationInfo.Line -notmatch 'Import-Module \$ManifestPath') { throw $problem }
        }
        if ($problems.Count -ne [int](!$integrated)) { throw "Unexpected pre-build errors for $case" }
        $data = Import-PowerShellDataFile -LiteralPath $result
        $identity = [guid]$data.GUID
        if ($identity -eq [guid]::Empty -or $data.ModuleVersion -cne $expected -or
            (($identity -eq [guid]$env:WANTED) -ne $stable)) { throw "Unexpected metadata at $result" }
        if (!(Test-Path -LiteralPath "$target/en-US/PowerShellToolsPro.Cmdlets.dll-Help.xml")) { throw 'No help output' }
        Write-Host "GEN $rev $case $expected $identity early-errors $($problems.Count)"
        $identity.ToString()
    }
    $unique = @($ids | Sort-Object -Unique)
    if (($stable -and $unique.Count -ne 1) -or (!$stable -and $unique.Count -ne $ids.Count)) {
        throw "Unexpected GUID sequence for $rev"
    }
}
if ((Get-FileHash -LiteralPath "$project/$file").Hash -ne $original) { throw 'Source was changed' }
