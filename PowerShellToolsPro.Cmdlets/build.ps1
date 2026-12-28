param($Configuration = "Release", [string]$OutputDirectory)

Push-Location $PSScriptRoot
try {
    $platyps = Import-Module Microsoft.PowerShell.PlatyPS -RequiredVersion 1.0.1 -PassThru -ErrorAction SilentlyContinue
    if ($platyps -eq $null) {
        Install-Module Microsoft.PowerShell.PlatyPS -RequiredVersion 1.0.1 -Force -Scope CurrentUser -AllowClobber
        Import-Module Microsoft.PowerShell.PlatyPS -RequiredVersion 1.0.1
    }

    dotnet publish -f netstandard2.0 -c $Configuration
    if ($LASTEXITCODE -ne 0) { throw "Cmdlet publish failed with exit code $LASTEXITCODE." }

    if (-not $OutputDirectory) {
        $OutputDirectory = Join-Path $PSScriptRoot "out"
    }

    $FormDesigner = Join-Path $OutputDirectory "FormDesigner"
    # The caller can supply any directory. Never recursively remove it or mix
    # previous outputs into the new module.
    if (Test-Path -LiteralPath $OutputDirectory -ErrorAction Stop) {
        $target = Get-Item -LiteralPath $OutputDirectory -Force -ErrorAction Stop
        if (!$target.PSIsContainer -or ($target.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-ChildItem -LiteralPath $target.FullName -Force -ErrorAction Stop | Select-Object -First 1)) {
            throw "Cmdlet output must be a new or empty directory: $OutputDirectory"
        }
    }
    else {
        New-Item -ItemType Directory -Path $OutputDirectory -ErrorAction Stop
    }
    New-Item -ItemType Directory -Path $FormDesigner -ErrorAction Stop

    Copy-Item -Path (Join-Path $PSScriptRoot 'PowerShellProTools.psm1') -Destination $OutputDirectory

    $WinFormDesigner = (Join-Path $PSScriptRoot '..\WinFormDesigner\bin\x64\Release\WinFormDesigner.exe')
    if (-not (Test-Path $WinFormDesigner)) {
        $WinFormDesigner = (Join-Path $PSScriptRoot '..\WinFormDesigner\bin\Release\WinFormDesigner.exe')
    }

    & $PSScriptRoot\..\Build\sign.ps1 -Path $WinFormDesigner

    Copy-Item -Path $WinFormDesigner -Destination $FormDesigner

    $OpenAuthenticode = Import-Module OpenAuthenticode -PassThru -ErrorAction Ignore
    if ($null -eq $OpenAuthenticode) {
        Install-Module OpenAuthenticode -Force -Scope CurrentUser -AllowClobber
    }

    if ($ENV:APPVEYOR) {
        Copy-Item -Path (Join-Path $PSScriptRoot "bin\Any CPU\$Configuration\netstandard2.0\publish\*") -Destination $OutputDirectory -Recurse
        Copy-Item -Path (Join-Path $PSScriptRoot "bin\Any CPU\$Configuration\netstandard2.0\PowerShellProTools.psd1") -Destination $OutputDirectory -Recurse
    }
    else {
        Copy-Item -Path (Join-Path $PSScriptRoot "bin\$Configuration\netstandard2.0\publish\*") -Destination $OutputDirectory -Recurse
        Copy-Item -Path (Join-Path $PSScriptRoot "bin\$Configuration\netstandard2.0\PowerShellProTools.psd1") -Destination $OutputDirectory -Recurse
    }
}
finally {
    Pop-Location
}