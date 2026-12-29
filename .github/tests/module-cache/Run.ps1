param([Parameter(Mandatory)][ValidateSet('original','candidate')][string]$Mode)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
node "$PSScriptRoot/build.cjs"
foreach ($runtime in 'node', $env:NODE12) {
    & $runtime "$PSScriptRoot/probe.cjs" $Mode
}
