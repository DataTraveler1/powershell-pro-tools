$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$mode = 'original'
$package = @(Get-ChildItem "$env:PACKAGE_ROOT/vscode/powershellprotools/kit/*.vsix" -File)
if ($package.Count -ne 1) { throw 'One VSIX expected' }
$shipped = Join-Path $env:RUNNER_TEMP 'shipped'
[IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,$shipped)
$reports = (New-Item -ItemType Directory "$env:RUNNER_TEMP/tool-reports").FullName
$bundle = "$shipped/extension/out/extension.js"
$modules = "$shipped/extension/Modules"
$assembly = "$modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll"
$cmdlets = "$modules/PowerShellProTools/PowerShellProTools.psd1"
$metadata = [ordered]@{source=$env:PRODUCT; harness=$env:GITHUB_SHA; tree=$env:TREE; files=@{}}
foreach ($file in $package[0].FullName,$bundle,$assembly,$cmdlets) {
    $metadata.files[[IO.Path]::GetFileName($file)] = (Get-FileHash -LiteralPath $file).Hash
}
$metadata | ConvertTo-Json -Depth 4 | Set-Content "$reports/inputs.json"
Import-Module $assembly -Force
Import-Module $cmdlets -Force
if ([PowerShellToolsPro.PoshToolsServer].Assembly.Location -ne (Resolve-Path $assembly).Path) { throw 'Wrong server' }
if ((Get-Command Merge-Script).ImplementingType.Assembly.Location -ne (Resolve-Path "$modules/PowerShellProTools/PowerShellToolsPro.Cmdlets.dll").Path) { throw 'Wrong cmdlet' }
$env:TEMP = $env:TMP = (New-Item -ItemType Directory "$env:RUNNER_TEMP/tool-temp").FullName
$pipe = 'tool' + [guid]::NewGuid().ToString('N')
[PowerShellToolsPro.PoshToolsServer]::StartAsync($pipe)
$logger = [IO.Pipes.NamedPipeClientStream]::new('.',($pipe + '_log'),[IO.Pipes.PipeDirection]::In)
try {
    $logger.Connect(20000)
    foreach ($node in 'node',$env:NODE12) {
        $version = & $node --version
        $dir = (New-Item -ItemType Directory "$env:RUNNER_TEMP/tool checks $version").FullName
        & $node "$PSScriptRoot/command.cjs" $bundle $pipe $dir "$reports/$version.json" $mode
    }
} finally { $logger.Dispose() }
