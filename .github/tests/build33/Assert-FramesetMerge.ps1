param([string]$Base, [string]$Before, [string]$After)
$all31 = '30565e79586b73ea629fe466136026fb6365d416'
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$command = 'vscode/powershellprotools/src/commands/convertToUdElement.ts'
$fix = '09c759c83221a56aaf1eddd6f201504d6f03adc5'
if ((git show -s --format=%P $fix) -cne $Base) { throw 'Unexpected #224 parent' }
if ((git show -s --format=%P $all31) -cne "$Before $fix") { throw 'Unexpected 31-PR merge parents' }
git diff --exit-code $Base $fix -- . ":!$command"
git diff --exit-code $Before $all31 -- . ":!$command"
git diff --exit-code $Base $Before -- $command
git diff --exit-code $fix $all31 -- $command
if ((git diff --numstat $Before $all31) -cne "4`t1`t$command") { throw 'Check HTML conversion patch' }
Write-Host "Verified the exact frameset change in $all31"
$lint = 'cd860d1f7be628f223a952b94433f844d5ec856b'
$cache = 'a7877d165d145e832951101784ead718ecbbd1fc'
$all33 = '50cb9b243beb62a6f46c9c254233919fc210e09c'
$all32 = '06c0f96bb08c815202ebc0d7a149ef42dc180f9e'
if ((git show -s --format=%P $lint) -cne $Base -or (git show -s --format=%P $cache) -cne $Base) { throw 'Check #225 or #226 parent' }
if ((git show -s --format=%P $all32) -cne "$all31 $lint") { throw 'Check #225 merge' }
if ((git show -s --format=%P $all33) -cne "$all32 $cache") { throw 'Check #226 merge' }
$original = git diff $Base $lint | git patch-id --stable
$applied = git diff $all31 $all32 | git patch-id --stable
if (!$original -or $applied -cne $original) { throw 'Developer checks differ from #225' }
$file = 'vscode/powershellprotools/src/treeView/moduleTreeView.ts'
git diff --exit-code $Base $cache -- . ":!$file"
git diff --exit-code $all32 $all33 -- . ":!$file"
git diff --exit-code $Base $all32 -- $file
git diff --exit-code $cache $all33 -- $file
git diff --exit-code 37189476f1bee6b613a2087dd4d75c48cb4c375b $all32 --
git diff --exit-code 876b36bc7306d1a1b7e2ade3bc7e54d02eb37f94 $all33 --
Write-Host "Verified #225 and #226 and both focused VS Code trees through $all33"

# Check each later merge against the isolated change and the preceding product.
$merges = @(
    @{Number=227; Head='b6f0594c2046c2b3b822db7c66b4abe117f97512'; Product='b2b408ddc77e4b8e32de0162044b74926adfe2ed'}
    @{Number=228; Head='cdbde0f12e19b6c4bdc55b15b3a3902987cfaeef'; Product='3c7b23b819bb7e30f6152f4b5291d9fc4befd898'}
    @{Number=229; Head='17de5660851400ff6a4b7d8bfa2fb40cec60724d'; Product='a379f5cb9994ad6cdd0928c4163d237ee66538e9'}
    @{Number=230; Head='a5a6dce524bd899956afcfb3a90a4f7841ca8f43'; Product='17a78aefc8f6e99ec7c93c507b7c26ec85f48791'}
    @{Number=231; Head='5ca3bcd64bee91f10592fabeae32414e6788e694'; Product='cb184179371ea9d60dafd63c28871a69f32aae9a'}
)
$prior = $all33
foreach ($step in $merges) {
    $fix = $step.Head
    $product = $step.Product
    if ((git show -s --format=%P $fix) -cne $Base) { throw "Check parent of #$($step.Number)" }
    if ((git show -s --format=%P $product) -cne "$prior $fix") { throw "Wrong merge of #$($step.Number)" }
    $paths = @(git diff --name-only $Base $fix)
    if (!$paths.Count -or (Compare-Object $paths @(git diff --name-only $prior $product))) { throw 'Unexpected merge paths' }
    git diff --exit-code $Base $prior -- @paths
    git diff --exit-code $fix $product -- @paths
    Write-Host "Verified #$($step.Number) at $product ($($paths.Count) paths)"
    $prior = $product
}
if ($prior -cne 'cb184179371ea9d60dafd63c28871a69f32aae9a') { throw 'Unexpected 38-PR integration' }
$changes = @(
    @{ sha='1cd053909ba83496befa6dc6ccb92854c3fe9b5d'; name='A1'; paths=@('vscode/powershellprotools/package-lock.json','vscode/powershellprotools/package.json') }
    @{ sha='0cb52a941cdd66cfe58353541fd55c7c5aad80db'; name='A5'; paths=@('vscode/powershellprotools/package-lock.json','vscode/powershellprotools/package.json',$command) }
    @{ sha='03d65e0b178ea5d9ba685545620d3c7c4bfb87b1'; name='B2'; paths=@('PowerShellToolsPro.MsBuild/PowerShellToolsPro.MsBuild.csproj','PowerShellToolsPro.MsBuild/packages.lock.json','PowerShellTools/packages.lock.json','PowerShellTools.2022/packages.lock.json','PowerShellTools.Test/packages.lock.json') }
    @{ sha='2183ac14095c2ba8c59220c5d47f75ac06cf2470'; name='TSLint dependency'; paths=@('vscode/powershellprotools/package-lock.json') }
    @{ sha='e24b9c553c3ad94dd520cbf55f9b37cc80429b78'; name='A5 lint'; paths=@($command) }
)
foreach ($change in $changes) {
    if ((git show -s --format=%P $change.sha) -cne $prior) { throw "Unexpected parent for $($change.name)" }
    if (Compare-Object $change.paths @(git diff --name-only $prior $change.sha) -CaseSensitive) { throw "Unexpected paths for $($change.name)" }
    Write-Host "Verified $($change.name) at $($change.sha)"
    $prior = $change.sha
}
if ($prior -cne 'e24b9c553c3ad94dd520cbf55f9b37cc80429b78') { throw 'Unexpected dependency head' }
if ($After -cne 'eea2f7f2973d16608f38e1c6abbef3ecc89dfbfb' -or (git rev-parse "$After^{tree}") -cne 'baab76fcfac47e13da2a3c90c4e4c0b1eda6ff27') { throw 'Unexpected product revision' }
$previous = '1bcf50c1c3dc4fc63b604495dc0d895e76dfb09c'
if ((git rev-parse "$previous^{tree}") -cne '5db642cf585bedeb61248a061a710e0a381924eb') { throw 'Unexpected previous candidate' }
git merge-base --is-ancestor $previous $After
$changes = @(
    'HostInjection/Models/Job.cs', 'HostInjection/PoshToolsServer.Session.cs', 'HostInjection/PoshToolsServer.cs',
    'PowerShellToolsPro.Packager/Compiler.cs', 'vscode/powershellprotools/src/commands/jobs.ts',
    'vscode/powershellprotools/src/services/powershellservice.ts', 'vscode/powershellprotools/src/types.ts'
)
if (Compare-Object $changes @(git diff --name-only $previous $After) -CaseSensitive) { throw 'Unexpected changes since the previous dependency checks' }
git merge-base --is-ancestor 58d69f7203e5f48de0b06413a0a2b3d1ce5fbee5 $After
git diff --exit-code f219fb22107a6fdd7a8dd4c769bcca9ab47cb60a $After -- .github ThirdParty
git diff --exit-code $After HEAD -- . ':!.github/'
$After = 'f219fb22107a6fdd7a8dd4c769bcca9ab47cb60a'
if ($After -cne 'f219fb22107a6fdd7a8dd4c769bcca9ab47cb60a' -or (git rev-parse "$After^{tree}") -cne '02dad077795777e532fbc68a5644ac074e81ec68') { throw 'Unexpected integrated revision' }
$integrated = $After
$After = git rev-parse "$integrated~3"
if ((git rev-parse "$integrated^") -ne '2d2912b618eb11893574e35844fb5383d77e9b0b' -or (git rev-parse "$integrated~2") -ne '424cc57d4b369688a13d99ae5f549ee49e72e7a3') { throw 'Unexpected parent chain' }
git diff --exit-code 424cc57d4b369688a13d99ae5f549ee49e72e7a3 $integrated -- . ':!HostInjection/Refactoring/RenameSymbol.cs' ':!HostInjection/WorkspaceAnalysisService.cs' ':!PowerShellToolsPro.Packager/Hosts/ModuleDirectory.cs'
git diff --exit-code 8970fe4ae81b4680e0a91104ddc5e0eecf52baa4 $integrated -- PowerShellToolsPro.Packager/Hosts/ModuleDirectory.cs
git diff --exit-code 0bd1ec1baf80c8c794f3570e49e4e2c82e042f0e $integrated -- HostInjection/WorkspaceAnalysisService.cs
git diff --exit-code 36f53f247dd760551dac66a54d4e5f05f52e4abe $integrated -- HostInjection/Refactoring/RenameSymbol.cs
git diff --exit-code $After $integrated -- .github ThirdParty
if (@(git diff --name-only $After $integrated).Count -ne 30) { throw 'Unexpected integrated paths' }
Write-Host "Verified 30 integrated paths against the reviewed tree at $integrated"
if ($After -cne '3ca52c1e05b87138cdfaa7b6036c57fda9abf56d' -or (git rev-parse "$After^{tree}") -cne '5580ffc5dbc585d36b6f5853e90205ff1cd6223f') {
    throw 'Unexpected guarded source'
}
$dotnet = 'dd156597c6f0948bd7f32271ca1a8e4ba6f4d13e'
$guard = 'f006ea44e6d080da6df9e62a814cf8263d0b66ff'
foreach ($ancestor in $prior, $dotnet, $guard) {
    git merge-base --is-ancestor $ancestor $After
}
$sdkFiles = @(git diff --name-only cb184179371ea9d60dafd63c28871a69f32aae9a $dotnet)
$toolFiles = @('HostInjection/FormGeneratorService.cs', 'vscode/powershellprotools/src/commands/generateTool.ts', 'vscode/powershellprotools/src/services/powershellservice.ts')
if ($sdkFiles.Count -ne 4 -or (Compare-Object ($sdkFiles + $toolFiles) @(git diff --name-only $prior $After) -CaseSensitive)) { throw 'Unexpected guarded delta' }
git diff --exit-code $dotnet $After -- @sdkFiles
git diff --exit-code $guard $After -- @toolFiles
Write-Host "Verified dependency, SDK and guarded command inputs for $After"
