$ErrorActionPreference = 'Stop'
$marker = (Resolve-Path -LiteralPath WinFormDesigner/version.txt).Path
$alternate = '2030.4.17'
foreach ($case in 'missing-version','blank-version','missing-exe','alternate') {
    $path = "$env:RUNNER_TEMP/$case"
    $null = New-Item -Path "$path/WinFormDesigner/bin/Release" -ItemType Directory -Force
    $transfers = "$path/transfers"
    Push-Location $path
    try {
        $env:GITHUB_OUTPUT = "$path/outputs.txt"
        if ($case -ne 'missing-version') {
            $value = if ($case -eq 'blank-version') { '  ' } else { " $alternate " }
            Set-Content -LiteralPath WinFormDesigner/version.txt -Value $value
        }
        Copy-Item -LiteralPath $marker -Destination 'WinFormDesigner/bin/Release/Other.exe'
        if ($case -ne 'missing-exe') {
            Copy-Item -LiteralPath $marker -Destination 'WinFormDesigner/bin/Release/WinFormDesigner.exe'
        }
        $failure = $null
        try { & "$PSScriptRoot/Stage.ps1" -Transfers $transfers } catch { $failure = $_ }
        if ($case -eq 'alternate') {
            if ($failure) { throw $failure }
            & "$PSScriptRoot/Verify.ps1" -Transfers $transfers -ExpectedVersion $alternate -Hash (Get-FileHash -LiteralPath $marker).Hash
        } else {
            if (!$failure -or (Get-ChildItem -LiteralPath $transfers -Force) -or (Test-Path -LiteralPath $env:GITHUB_OUTPUT)) { throw "Expected $case to fail before copying" }
            Write-Host "$case stopped before any transfer or artifact output. $($failure.Exception.Message)"
        }
    } finally { Pop-Location }
}
