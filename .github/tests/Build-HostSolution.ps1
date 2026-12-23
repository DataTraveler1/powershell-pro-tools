$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:RUNNER_TEMP/source"
dotnet restore PowerShellTools.sln --force-evaluate -v quiet
git diff --stat -- '*/packages.lock.json'
git diff --exit-code -- 'PowerShellProTools.Host*/packages.lock.json'
nuget restore PowerShellTools.sln -NonInteractive -Verbosity quiet
$xml = [xml](Get-Content Build/Common.Build.settings)
$version = $xml.Project.PropertyGroup[1].appveyor_build_version
.\PowerShellTools\prebuild.ps1 -Version $version
.\PowerShellTools.2022\prebuild.ps1 -Version $version
dotnet publish -f net472 -c Release .\IronmanPowerShellHost\IronmanPowerShellHost.csproj -v quiet
$devenv = .\Build\vswhere.exe -latest -property productPath | Split-Path
msbuild PowerShellTools.sln -p:Configuration=Release -p:Platform="Any CPU" -p:DevEnvDir="$devenv" -verbosity:minimal
