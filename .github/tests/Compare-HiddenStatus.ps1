$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$fix = $env:FIX
$base = $env:BASE
$source = $env:SOURCE
$extension = 'vscode/powershellprotools'
$file = "$extension/src/services/rapidsense.ts"
git merge-base --is-ancestor $base $fix
git merge-base --is-ancestor $fix HEAD
git diff --exit-code $fix HEAD -- . ':!.github/'
if ((git diff --name-only $base $fix) -join ',' -cne $file) { throw 'Unexpected fix scope' }
git diff --exit-code $base $source -- $file
node --version
npm --version
& $env:NODE12 --version
$original = @{}
foreach ($side in 'control','candidate') {
    $tree = Join-Path $env:RUNNER_TEMP "d6-$side"
    git worktree add --quiet --detach $tree $source
    Push-Location $tree
    try {
        if ($side -eq 'candidate') {
            git restore "--source=$fix" --worktree -- $file
            if ((git diff --name-only HEAD) -join ',' -cne $file) { throw 'Unexpected candidate delta' }
        }
        $revision = if ($side -eq 'control') { $source } else { $fix }
        Write-Host "$side on $source taking $file from $revision"
        git diff --exit-code $revision -- $file
        Push-Location $extension
        try {
            npm ci --no-audit --no-fund
            npm run compile
            node --check out/extension.js
            & $env:NODE12 --check out/extension.js
            node node_modules/typescript/bin/tsc -p ./ --outDir out/rapid
            foreach ($asset in 'src/generated/vscodeApiMetadata.ts','../../HostInjection/Generated/VSCodeApi.g.cs','out/rapid/settings.js','out/rapid/services/rapidsense.js','out/extension.js') {
                $hash = (Get-FileHash $asset).Hash
                Write-Host "$side $asset SHA256 $hash"
                if ($side -eq 'control') {
                    $original[$asset] = $hash
                } else {
                    $different = $asset -in 'out/rapid/services/rapidsense.js','out/extension.js'
                    if (($hash -ne $original[$asset]) -ne $different) { throw "Unexpected hash comparison on $asset" }
                }
            }
            git diff --exit-code HEAD -- package.json package-lock.json
            node "$PSScriptRoot/Test-HiddenStatus.cjs" $side
            & $env:NODE12 "$PSScriptRoot/Test-HiddenStatus.cjs" $side
        } finally { Pop-Location }
        git diff --exit-code $revision -- $file
    } finally { Pop-Location }
}
"Windows comparison on $source passed. Both runtimes reproduced the hidden status failure before $fix. Both visibility settings passed after the fix." |
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY
