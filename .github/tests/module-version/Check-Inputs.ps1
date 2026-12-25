$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$hook = (Resolve-Path 'PowerShellToolsPro.Cmdlets/post-build.ps1').Path
$observations = [ordered]@{}
foreach ($case in 'missing','blank','invalid') {
    # Isolate invalid inputs from the real checkout and preserve a valid output.
    $folder = "$env:RUNNER_TEMP/$case"
    $cmdlets = (New-Item -ItemType Directory -Path "$folder/PowerShellToolsPro.Cmdlets" -Force).FullName
    Copy-Item -LiteralPath $hook -Destination $cmdlets
    $existing = "$cmdlets/PowerShellProTools.psd1"
    Copy-Item -LiteralPath ./PowerShellToolsPro.Cmdlets/PowerShellProTools.psd1 -Destination $existing
    $original = (Get-FileHash -LiteralPath $existing).Hash
    if ($case -eq 'invalid') { Set-Content -LiteralPath "$folder/poshtools.version.txt" -Value '2026.not-a-version' }
    if ($case -eq 'blank') { Set-Content -LiteralPath "$folder/poshtools.version.txt" -Value '  ' }
    try {
        $PSNativeCommandUseErrorActionPreference = $false
        $log = @(pwsh -NoProfile -NonInteractive -File "$cmdlets/post-build.ps1" 2>&1)
        $exit = $LASTEXITCODE
    } finally { $PSNativeCommandUseErrorActionPreference = $true }
    if (!$exit -or ($log -join ' ') -notmatch 'poshtools\.version\.txt' -or
        (Get-FileHash -LiteralPath $existing).Hash -cne $original) {
        $log | Out-Host
        throw "Check version handling for $case"
    }
    Write-Host "$case input failed before replacing the existing manifest"
    $observations[$case] = 'Rejected, previous manifest intact'
}
$observations | ConvertTo-Json | Set-Content "$env:REPORTS/invalid.json"

# Change only the release input in a fresh, disposable runner checkout. Keep the source manifest at its original version.
$future = '2030.4.17'
$isolated = "$env:RUNNER_TEMP/rollover"
git worktree add --detach $isolated $env:PRODUCT_SHA
Push-Location $isolated
try {
    [IO.File]::WriteAllText("$isolated/poshtools.version.txt", "  $future `r`n")
    $checkedIn = Import-PowerShellDataFile ./PowerShellToolsPro.Cmdlets/PowerShellProTools.psd1
    if ($checkedIn.ModuleVersion -cne '2026.2.1') { throw 'Unexpected original source manifest' }
    $designer = New-Item -ItemType Directory -Path "$isolated/WinFormDesigner/bin/Release" -Force
    Copy-Item -LiteralPath "$env:RUNNER_TEMP/product/WinFormDesigner/bin/Release/WinFormDesigner.exe" -Destination $designer.FullName
    $output = "$env:RUNNER_TEMP/alternate path/PowerShellProTools"
    ./PowerShellToolsPro.Cmdlets/build.ps1 -OutputDirectory $output
    if ($LASTEXITCODE) { throw 'Follow-up version build failed' }
    foreach ($path in "./PowerShellToolsPro.Cmdlets/PowerShellProTools.psd1","$output/PowerShellProTools.psd1") {
        if ((Import-PowerShellDataFile $path).ModuleVersion -cne $future) { throw "Stale metadata in $path" }
    }
    pwsh -NoProfile -NonInteractive -File "$PSScriptRoot/Test-Import.ps1" -ModuleRoot $output -Expected $future -Kind rollover
    if ($LASTEXITCODE) { throw 'Follow-up import failed' }
    Write-Host "Rebuilt with space and CRLF padded version $future using an alternate output folder."
    "All invalid inputs preserved the manifest. Release value $future survived a clean build and fresh import." >> $env:GITHUB_STEP_SUMMARY
} finally { Pop-Location }
