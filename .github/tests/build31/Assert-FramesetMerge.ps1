param([string]$Base, [string]$Before, [string]$After)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$command = 'vscode/powershellprotools/src/commands/convertToUdElement.ts'
$fix = '09c759c83221a56aaf1eddd6f201504d6f03adc5'
if ((git show -s --format=%P $fix) -cne $Base) { throw 'Unexpected #224 parent' }
if ((git show -s --format=%P $After) -cne "$Before $fix") { throw 'Unexpected 31-PR merge parents' }
git diff --exit-code $Base $fix -- . ":!$command"
git diff --exit-code $Before $After -- . ":!$command"
git diff --exit-code $Base $Before -- $command
git diff --exit-code $fix $After -- $command
if ((git diff --numstat $Before $After) -cne "4`t1`t$command") { throw 'Check HTML conversion patch' }
Write-Host "Verified the exact frameset change in $After"
