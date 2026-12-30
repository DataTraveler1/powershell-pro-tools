param([ValidateSet('locked','fresh')][string]$Mode)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows -or $env:GITHUB_ACTIONS -ne 'true') { throw 'Windows fork only' }
git diff --exit-code $env:PRODUCT_SHA HEAD -- . ':!.github/'
$env:REPORTS=Join-Path $env:RUNNER_TEMP 'reports'
$null=New-Item -ItemType Directory $env:REPORTS
$vsix=Get-Item -LiteralPath "$env:RUNNER_TEMP/shipped/powershellprotools-2026.2.1.vsix"
$vsixHash=(Get-FileHash -LiteralPath $vsix).Hash
if ($vsixHash -cne '9D8213FD738D4DF61669833B7DEB6388400A018836589400E791C33D6149B733') { throw 'Unexpected package' }
$ship=Join-Path $env:RUNNER_TEMP 'unpacked'
[IO.Compression.ZipFile]::ExtractToDirectory($vsix.FullName,$ship)
$payload="$ship/extension/out/extension.js"
$scriptHash=(Get-FileHash -LiteralPath $payload).Hash
$manifest=Get-Content -LiteralPath "$ship/extension/package.json" -Raw|ConvertFrom-Json -AsHashtable
if ($scriptHash -cne '144648B6CC67E4CFEEF784E6B04D14E4EFB8A3C9EAE8124B5F33F49E9B6F3E3C' -or
    $manifest.dependencies.parse5 -ne '3.0.3' -or $manifest.dependencies.Contains('domutils') -or
    ($manifest.publisher+'.'+$manifest.name) -ne 'ironmansoftware.powershellprotools') {throw 'Unexpected shipped code'}
$shippedFiles=@(Get-ChildItem -LiteralPath $ship -Recurse -File)
if($shippedFiles.Count -ne 109 -or $shippedFiles.FullName -match '[\\/](domutils|cheerio|css-select)[\\/]'){throw 'Unexpected packaged dependency'}
$baseline=Join-Path $env:RUNNER_TEMP 'original'
git worktree add --detach $baseline $env:BASE_SHA
$reference=Join-Path $env:REPORTS 'conversion.json'
$summary=[ordered]@{product=$env:PRODUCT_SHA;validation=$env:GITHUB_SHA;vsix=$vsixHash;shipped=$scriptHash;mode=$Mode;node=(node --version);npm=(npm --version);image=$env:ImageVersion}
$failures=@()
foreach($stage in 'baseline',$Mode){
    $repo=if($stage -eq 'baseline'){$baseline}else{$env:GITHUB_WORKSPACE}
    Push-Location "$repo/vscode/powershellprotools"
    try {
        if($Mode -eq 'locked'){
            npm ci --no-audit --no-fund
            git diff --exit-code -- package-lock.json
        }else{
            # Recreate the regular packaging task's fresh resolution in a clean runner.
            Move-Item -LiteralPath 'package-lock.json' -Destination "$env:RUNNER_TEMP/$stage-committed.json"
            npm install --no-audit --no-fund
        }
        git diff --exit-code -- package.json
        npm ls --all
        npm ls --omit=dev --all
        npm run compile
        node --check out/extension.js
        $hash=(Get-FileHash out/extension.js).Hash
        npm run bundle -- --metafile=out/inputs.json
        if((Get-FileHash out/extension.js).Hash -ne $hash) {throw 'Measured bundle changed'}
        Copy-Item -LiteralPath package-lock.json -Destination "$env:REPORTS/$stage-lock.json"
        node "$PSScriptRoot/check-graph.cjs" $stage
        $row=[ordered]@{bundle=$hash;lock=(Get-FileHash package-lock.json).Hash;counts=@{}}
        foreach ($scope in 'all','production'){
            $options=if($scope -eq 'production'){@('--omit=dev')}else{@()}
            try {
                $PSNativeCommandUseErrorActionPreference=$false
                $audit=npm audit --json @options |ConvertFrom-Json -AsHashtable
                $exit=$LASTEXITCODE
            } finally { $PSNativeCommandUseErrorActionPreference=$true }
            $counts=$audit.metadata.vulnerabilities
            if($null -eq $counts.total -or $exit -notin 0,1){throw 'Audit unavailable'}
            $row.counts[$scope]=$counts
            Write-Host "$stage $scope audit $($counts|ConvertTo-Json -Compress)"
            if($stage -ne 'baseline' -and ($counts.total -or $exit)){ $failures+="$stage $scope findings" }
        }
        $summary[$stage]=$row
        $summary|ConvertTo-Json -Depth 10|Set-Content "$env:REPORTS/summary.json"
        if($stage -ne 'baseline' -and $hash -ne $scriptHash){$failures+="Shipping bundle differs: $hash"}
        $html=if($stage -eq 'baseline'){'baseline'}else{'locked'}
        foreach($runtime in 'node',$env:NODE12){
            & $runtime "$PSScriptRoot/test-html.cjs"
            & $runtime "$PSScriptRoot/test-html-edge.js" $html $reference
        }
    } finally {Pop-Location}
}
$env:TEST_BUNDLE=$payload
foreach($runtime in 'node',$env:NODE12){
    & $runtime "$PSScriptRoot/test-html.cjs"
    & $runtime "$PSScriptRoot/test-html-edge.js" packaged-candidate $reference
}
$summary|ConvertTo-Json -Depth 10
if($failures.Count){ throw ($failures -join ', ') }
