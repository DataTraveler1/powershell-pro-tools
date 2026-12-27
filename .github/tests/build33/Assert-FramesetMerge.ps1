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
$all32 = '06c0f96bb08c815202ebc0d7a149ef42dc180f9e'
if ((git show -s --format=%P $lint) -cne $Base -or (git show -s --format=%P $cache) -cne $Base) { throw 'Check #225 or #226 parent' }
if ((git show -s --format=%P $all32) -cne "$all31 $lint") { throw 'Check #225 merge' }
if ((git show -s --format=%P $After) -cne "$all32 $cache") { throw 'Check #226 merge' }
$original = git diff $Base $lint | git patch-id --stable
$applied = git diff $all31 $all32 | git patch-id --stable
if (!$original -or $applied -cne $original) { throw 'Developer checks differ from #225' }
$file = 'vscode/powershellprotools/src/treeView/moduleTreeView.ts'
git diff --exit-code $Base $cache -- . ":!$file"
git diff --exit-code $all32 $After -- . ":!$file"
git diff --exit-code $Base $all32 -- $file
git diff --exit-code $cache $After -- $file
git diff --exit-code 37189476f1bee6b613a2087dd4d75c48cb4c375b $all32 --
git diff --exit-code 876b36bc7306d1a1b7e2ade3bc7e54d02eb37f94 $After --
Write-Host "Verified #225 and #226 and both focused VS Code trees through $After"
