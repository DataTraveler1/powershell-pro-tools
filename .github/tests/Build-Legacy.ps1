$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:RUNNER_TEMP/$env:BUILD_KIND"
dotnet restore PowerShellTools.sln --force-evaluate -v quiet
git diff --stat -- '*/packages.lock.json'
foreach ($project in 'PowerShellToolsPro.MsBuild','PowerShellTools','PowerShellTools.2022','PowerShellTools.Test') {
    $lock = "$project/packages.lock.json"
    $before = (git show "HEAD:$lock") -join [Environment]::NewLine
    $after = (Get-Content $lock) -join [Environment]::NewLine
    if ($after -cne $before) {
        if ($project -ne 'PowerShellTools.Test' -or $after.Replace('PowerShellTools.2026.2.1','PowerShellTools.2025.11.0') -cne $before) {
            git diff -- $lock
            throw "Unexpected restore change $lock"
        }
        Write-Host 'Only drift is the existing date-suffixed PowerShellTools project name'
    }
    $assets = Get-Content "$project/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable
    $refs = @($assets.libraries.Keys -match '^Microsoft.Build.Tasks.Core/')
    Write-Host "$project registered task packages [$refs]"
    $kind = if ($project -eq 'PowerShellToolsPro.MsBuild') { 'Direct' } else { 'Transitive' }
    $entries = @((ConvertFrom-Json $after -AsHashtable).dependencies.Values |
        ForEach-Object { $_['Microsoft.Build.Tasks.Core'] } | Where-Object { $_ })
    if ($refs.Count -ne 1 -or $refs[0] -cne 'Microsoft.Build.Tasks.Core/15.9.20' -or
        $entries.Count -ne 1 -or $entries[0].type -cne $kind -or $entries[0].resolved -ne '15.9.20') {
        throw "Expected $kind Microsoft.Build.Tasks.Core 15.9.20 in $project (B2 held)"
    }
}
nuget restore PowerShellTools.sln -NonInteractive -Verbosity quiet
$xml = [xml](Get-Content Build/Common.Build.settings)
$version = $xml.Project.PropertyGroup[1].appveyor_build_version
.\PowerShellTools\prebuild.ps1 -Version $version
.\PowerShellTools.2022\prebuild.ps1 -Version $version
dotnet publish -f net472 -c Release .\IronmanPowerShellHost\IronmanPowerShellHost.csproj -v quiet
$devenv = .\Build\vswhere.exe -latest -property productPath | Split-Path
msbuild PowerShellTools.sln -p:Configuration=Release -p:Platform="Any CPU" -p:DevEnvDir="$devenv" -verbosity:minimal "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot\ObserveLegacy.targets"
