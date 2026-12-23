$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$base = '73d0c4afcf90e1678c5dee981d6c74e97bb274f1'
$control = Join-Path $env:RUNNER_TEMP 'ppt-upstream'
$ext = 'vscode/powershellprotools'
git worktree add --detach $control $base
git diff --stat $base HEAD -- vscode
node --version
npm --version
$digests = @{}
foreach ($name in 'baseline','locked') {
    $repo = if ($name -eq 'baseline') { $control } else { $env:GITHUB_WORKSPACE }
    Push-Location "$repo/$ext"
    try {
        npm ci --no-audit --no-fund
        npm run compile
        node --check out/extension.js
        $original = (Get-FileHash out/extension.js).Hash
        npm run bundle -- --metafile=out/inputs.json
        if ((Get-FileHash out/extension.js).Hash -ne $original) { throw 'Metafile changed the bundle' }
        git diff --exit-code -- package.json package-lock.json
        foreach ($file in 'out/extension.js','src/generated/vscodeApiMetadata.ts','../../HostInjection/Generated/VSCodeApi.g.cs') {
            $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash
            Write-Host "$name $file bytes $((Get-Item $file).Length) SHA256 $hash"
            if ($name -eq 'baseline') { $digests[$file] = $hash }
            elseif ($hash -ne $digests[$file]) {
                if ($file -ne 'out/extension.js' -or $env:BATCH -notmatch 'A[456]') { throw "Changed generated output $file" }
                Write-Host "Bundle changed for $env:BATCH, comparing command behavior"
            }
        }
        & "$PSScriptRoot/Test-Extension.ps1" -Stage $name
    } finally { Pop-Location }
}
Write-Host "Locked comparison for $env:BATCH passed"
