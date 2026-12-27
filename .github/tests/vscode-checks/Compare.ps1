$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$ext = 'vscode/powershellprotools'
if ((git rev-parse "$env:FIX^") -cne $env:BASE -or (git rev-parse "$env:COMBINED^") -cne $env:ALL31) {
    throw 'Unexpected product parent'
}
git diff --exit-code $env:FIX HEAD -- . ':!.github/tests/vscode-checks' ':!.github/workflows/vscode-test-command.yml'
$files = @('.vscode/launch.json','.vscode/tasks.json','package.json','src/test/index.ts') | ForEach-Object { "$ext/$_" }
$before = $env:BASE
$after = $env:FIX
if ($env:SOURCE -eq 'integrated') { $before = $env:ALL31; $after = $env:COMBINED }
if (Compare-Object $files @(git diff --name-only $before $after) -CaseSensitive) { throw 'Unexpected scope' }
git diff --exit-code $env:FIX $env:COMBINED -- "$ext/.vscode" "$ext/src/test"
$delta = git diff --unified=0 $before $after -- "$ext/package.json" | Where-Object { $_ -match '^[-+] ' }
$expected = git diff --unified=0 $env:BASE $env:FIX -- "$ext/package.json" | Where-Object { $_ -match '^[-+] ' }
if ($expected.Count -ne 7 -or (Compare-Object $expected $delta -CaseSensitive -SyncWindow 0)) { throw 'Different npm scripts' }

$digests = @{}
node --version
npm --version
foreach ($kind in 'control','fixed') {
    $revision = if ($kind -eq 'fixed') { $after } else { $before }
    $root = "$env:RUNNER_TEMP/ppt-$kind"
    git worktree add --quiet --detach $root $revision
    if ((git -C $root rev-parse HEAD) -cne $revision) { throw 'Wrong tree' }
    Push-Location "$root/$ext"
    try {
        if ($env:INSTALL -eq 'locked') { npm ci --no-audit --no-fund }
        elseif ($env:INSTALL -eq 'fresh') { npm install --package-lock=false --no-audit --no-fund }
        else { throw 'Unknown install kind' }
        if ($kind -eq 'control') {
            npm run compile
            $issues = node node_modules/tslint/bin/tslint -p tsconfig.json --format json | ConvertFrom-Json
        } else {
            $issues = npm.cmd --silent run lint -- --format json | ConvertFrom-Json
            $output = npm.cmd test 2>&1 | Out-String
            if ($output -notmatch 'Passed 6 module version comparisons\.' -or $output -notmatch 'tslint -p tsconfig.json' -or $output -notmatch 'esbuild ./src/test/index.ts') {
                Write-Host $output
                throw 'npm test failed to execute the expected commands'
            }
            Write-Host 'npm test compiled the extension, ran lint, bundled the tests and passed six comparisons'
        }
        $warnings = foreach ($item in $issues) {
            if ($item.ruleSeverity -cne 'WARNING') { throw 'Unexpected rule severity' }
            $path = $item.name.Replace('\','/') -replace '^.*/powershellprotools/',''
            "$path $($item.startPosition.position) $($item.ruleName) $($item.failure)"
        }
        if ($warnings.Count -lt 1) { throw 'No lint results' }
        Write-Host "$kind $revision reported $($warnings.Count) warnings across $(($issues.name | Sort-Object -Unique).Count) files"
        if ($kind -eq 'control') { $baseline = $warnings }
        elseif (Compare-Object $baseline $warnings -CaseSensitive) { throw 'Changed warnings' }

        foreach ($path in 'out/extension.js','src/generated/vscodeApiMetadata.ts','../../HostInjection/Generated/VSCodeApi.g.cs') {
            $hash = (Get-FileHash $path).Hash
            Write-Host "$kind $path SHA256 $hash"
            if ($kind -eq 'control') { $digests[$path] = $hash }
            elseif ($digests[$path] -cne $hash) { throw "Changed output $path" }
        }
        git diff --exit-code HEAD -- package.json package-lock.json
        if ($kind -eq 'fixed') {
            "TEST_ROOT=$((Get-Location).Path)" >> $env:GITHUB_ENV
            "BUNDLE_HASH=$($digests['out/extension.js'])" >> $env:GITHUB_ENV
        }
    } finally {
        Pop-Location
    }
}
