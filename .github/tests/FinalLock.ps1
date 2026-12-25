$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$lock = 'PowerShellTools.Test/packages.lock.json'
$oldKey = '"PowerShellTools.2025.11.0":'
$newKey = '"PowerShellTools.2026.2.1":'
$reason = 'A new project reference to PowerShellTools.2026.2.1 was found for net472 target framework.'
$results = @{}

foreach ($side in 'control','candidate') {
    Push-Location "$env:RUNNER_TEMP/$side"
    try {
        $PSNativeCommandUseErrorActionPreference = $false
        $log = @(dotnet restore PowerShellTools.sln --locked-mode -v quiet 2>&1 | ForEach-Object { [string]$_ })
        $exitCode = $LASTEXITCODE
        $PSNativeCommandUseErrorActionPreference = $true
        $log | ForEach-Object { Write-Host $_ }
        Write-Host "$side unmodified locked restore exit $exitCode"
        git diff --exit-code HEAD -- '*/packages.lock.json'
        $errors = @($log | Where-Object { $_ -match '\berror\b' })
        if ($exitCode -eq 0 -and !$errors.Count) {
            $results[$side] = 'Unmodified restore passed'
            continue
        }
        $prefix = "$($PWD.Path)\PowerShellTools.Test\PowerShellTools.Test.csproj : error NU1004: $reason"
        if ($exitCode -ne 1 -or $errors.Count -ne 1 -or !$errors[0].Trim().StartsWith($prefix)) {
            throw "$side failed outside the known PowerShellTools.Test restore error"
        }
        $results[$side] = $errors[0].Trim().Replace($PWD.Path,'<tree>')
        $original = Get-Content $lock -Raw
        if ((Get-Content poshtools.version.txt -Raw).Trim() -ne '2026.2.1' -or
            [regex]::Matches($original,[regex]::Escape($oldKey)).Count -ne 1) {
            throw 'Expected exactly one stale test project key'
        }
        $expected = $original.Replace($oldKey,$newKey)
        $path = (Resolve-Path $lock).Path
        $bytes = [IO.File]::ReadAllBytes($path)
        try {
            Set-Content $lock -Value $expected -Encoding utf8NoBOM -NoNewline
            git diff -- $lock
            dotnet restore PowerShellTools.sln --locked-mode --force -v quiet
            $changed = @(git diff --name-only HEAD -- '*/packages.lock.json')
            if ($changed.Count -ne 1 -or $changed[0] -cne $lock -or (Get-Content $lock -Raw) -cne $expected) {
                throw "$side unexpected lockfile changes"
            }
            Write-Host "$side locked restore passed after the temporary project key correction"
        } finally {
            [IO.File]::WriteAllBytes($path,$bytes)
        }
        git diff --exit-code HEAD -- '*/packages.lock.json'
    } finally { Pop-Location }
}
if ($results.control -cne $results.candidate) { throw 'Unmodified solution restore outcomes differ' }
if ($results.control -eq 'Unmodified restore passed') {
    'Both unmodified solutions passed locked restore.' >> $env:GITHUB_STEP_SUMMARY
} else {
    'Both unmodified solutions failed locked restore with the same NU1004 in PowerShellTools.Test. Both passed after temporarily correcting only the stale project key.' >> $env:GITHUB_STEP_SUMMARY
}
