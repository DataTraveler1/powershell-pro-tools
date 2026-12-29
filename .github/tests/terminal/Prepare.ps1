$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
git merge-base --is-ancestor $env:PRODUCT HEAD
git diff --exit-code $env:PRODUCT HEAD -- . ':!.github/workflows/test-terminal.yml' ':!.github/tests/terminal/'
$root = $env:RUNNER_TEMP
$null = New-Item -ItemType Directory "$root/reports"
$ProgressPreference = 'SilentlyContinue'
$versions = @{
    '2025.4.0' = @{ size=20672771; hash='458eef45b6110e3d9867d23943b843ca4a9d0d96d1672db5ad156bc178f6b283' }
    '2026.1.2' = @{ size=20830854; hash='63109b41e76fc9df07b8a3ed75b4e0d35251e3c0c8100ef7d93efe16d753bd4b'; suffix='-preview' }
}
$v = $versions[$env:PSEXT]
if (!$v) { throw 'Unrecognized extension' }
$release = "https://github.com/PowerShell/vscode-powershell/releases/download/v$env:PSEXT$($v.suffix)/powershell-$env:PSEXT.vsix"
Invoke-WebRequest $release -OutFile "$root/microsoft.vsix" -MaximumRetryCount 2
$hash = (Get-FileHash "$root/microsoft.vsix").Hash
if ((Get-Item "$root/microsoft.vsix").Length -ne $v.size -or ($v.hash -and $hash -ne $v.hash)) { throw 'Unexpected VSIX' }
[IO.Compression.ZipFile]::ExtractToDirectory("$root/microsoft.vsix","$root/microsoft")
$ms = Get-Content "$root/microsoft/extension/package.json" -Raw | ConvertFrom-Json
if ($ms.version -ne $env:PSEXT -or "$($ms.publisher).$($ms.name)" -ne 'ms-vscode.powershell') { throw 'Unexpected extension identity' }
$editor = Invoke-RestMethod "https://update.code.visualstudio.com/api/versions/$env:EDITOR/win32-x64-archive/stable"
if ($editor.name -ne $env:EDITOR -or $editor.url -notlike 'https://vscode.download.prss.microsoft.com/*') { throw 'Unexpected editor source' }
Invoke-WebRequest $editor.url -OutFile "$root/editor.zip" -MaximumRetryCount 2
if ((Get-FileHash "$root/editor.zip").Hash -ne $editor.sha256hash) { throw 'Unexpected editor zip' }
[IO.Compression.ZipFile]::ExtractToDirectory("$root/editor.zip","$root/editor")
$record = [ordered]@{
    validation=$env:GITHUB_SHA; editor=$editor.name; editorHash=$editor.sha256hash
    extension=$ms.version; extensionHash=$hash; engine=$ms.engines.vscode
    image=$env:ImageVersion; bundles=@{}
}
$revisions = [ordered]@{ guarded=$env:PRODUCT; filtered=$env:PRODUCT }
foreach ($variant in $revisions.Keys) {
    $sha = $revisions[$variant]
    $source = "$root/src-$variant"
    git worktree add --quiet --detach $source $sha
    Push-Location $source
    try {
        if ((git rev-parse HEAD) -cne $sha -or (git status --porcelain)) { throw 'Unexpected source' }
        if ($variant -eq 'filtered') {
            # Runner experiment only. Exclude remote runspaces before inspecting their host.
            $needle='$_.RunspaceStateInfo.State -eq ''Opened'' -and'
            foreach ($sourceFile in 'HostInjection/PoshToolsServer.Session.cs','vscode/powershellprotools/src/services/editorBootstrap.ts') {
                $file=(Resolve-Path -LiteralPath $sourceFile).Path
                $body=[IO.File]::ReadAllText($file)
                if ($body.Split($needle,[StringSplitOptions]::None).Count -ne 2) {throw 'Unexpected scan'}
                [IO.File]::WriteAllText($file,$body.Replace($needle,'-not $_.RunspaceIsRemote -and '+$needle))
            }
            git diff --stat
        }
        $out = "$root/$variant"
        $null = New-Item -ItemType Directory "$out/out"
        Push-Location vscode/powershellprotools
        try {
            npm ci --no-audit --no-fund
            npm run compile
            Copy-Item package.json,media,resources,logo.png $out -Recurse
            Copy-Item out/extension.js "$out/out"
            $record.bundles[$variant] = @{ sha=$sha; hash=(Get-FileHash out/extension.js).Hash }
            node "$PSScriptRoot/observe.cjs" "$root/$variant.js"
            $record.bundles["$variant-observed"] = @{sha=$sha;hash=(Get-FileHash "$root/$variant.js").Hash}
        } finally { Pop-Location }
        foreach ($project in 'HostInjection/PowerShellProTools.Common.csproj','PowerShellToolsPro.Cmdlets/PowerShellToolsPro.Cmdlets.csproj') {
            dotnet restore $project --locked-mode --verbosity quiet
        }
        dotnet build HostInjection/PowerShellProTools.Common.csproj --no-restore -c Release -o "$out/Modules/PowerShellProTools.VSCode" --verbosity quiet
        dotnet publish PowerShellToolsPro.Cmdlets/PowerShellToolsPro.Cmdlets.csproj --no-restore -f netstandard2.0 -c Release -p:SkipPowerShellProToolsPostBuild=true -o "$out/Modules/PowerShellProTools" --verbosity quiet
        git diff --exit-code HEAD -- '*/packages.lock.json' 'vscode/powershellprotools/package*.json'
    } finally { Pop-Location }
}
$record | ConvertTo-Json -Depth 5 | Tee-Object -FilePath "$root/reports/versions.json"
