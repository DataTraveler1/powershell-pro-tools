$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host/PowerShellProTools.Host.csproj'
$publishedName = 'PowerShellProTools.Host'
$family = @(
    'Microsoft.PowerShell.SDK', 'System.Management.Automation', 'Microsoft.Management.Infrastructure.CimCmdlets',
    'Microsoft.PowerShell.Commands.Diagnostics', 'Microsoft.PowerShell.Commands.Management',
    'Microsoft.PowerShell.Commands.Utility', 'Microsoft.PowerShell.ConsoleHost', 'Microsoft.PowerShell.CoreCLR.Eventing',
    'Microsoft.PowerShell.Security', 'Microsoft.WSMan.Management', 'Microsoft.WSMan.Runtime'
)

# PoshToolsServer disconnects the data pipe after each response. The log pipe stays open throughout.
function Invoke-HostRequest([string]$PipeName, [string]$Method, [string]$Path, [int]$Id) {
    $client = [IO.Pipes.NamedPipeClientStream]::new('.', $PipeName, [IO.Pipes.PipeDirection]::InOut)
    try {
        $client.Connect(10000)
        $utf8 = [Text.Encoding]::UTF8
        $message = 'exit'
        if ($Method -ne 'exit') {
            $json = @{ Method = $Method; Args = @($Path); Id = $Id } | ConvertTo-Json -Compress
            $message = [Convert]::ToBase64String($utf8.GetBytes($json))
        }
        $bytes = $utf8.GetBytes($message + [char]10)
        $client.Write($bytes, 0, $bytes.Length)
        $client.Flush()
        if ($Method -eq 'exit') { return }
        $reader = [IO.StreamReader]::new($client)
        try {
            $read = $reader.ReadToEndAsync()
            if (!$read.Wait(45000)) { throw "Request $Id ($Method) timed out" }
            $response = $utf8.GetString([Convert]::FromBase64String($read.Result)) | ConvertFrom-Json
            if ($response.Error -or $null -eq $response.Data) {
                throw "Request $Id ($Method) did not return data. $($response.Error)"
            }
            return $response.Data
        } finally { $reader.Dispose() }
    } finally { $client.Dispose() }
}

function Test-PublishedAssembly([Diagnostics.Process]$Process, [string]$Directory, [string]$Name, [string]$Sdk) {
    $Process.Refresh()
    $live = @($Process.Modules | Where-Object ModuleName -eq "$Name.dll")
    if ($live.Count -ne 1) { throw "Expected one loaded $Name.dll, found $($live.Count)" }
    $file = $live[0].FileName
    $relative = [IO.Path]::GetRelativePath($Directory, $file)
    $identity = [Reflection.AssemblyName]::GetAssemblyName($file)
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($file).ProductVersion
    Write-Host "Loaded $relative $($identity.FullName), product $version"
    if ($relative.StartsWith('..') -or [IO.Path]::IsPathRooted($relative) -or $identity.Name -ne $Name -or
        $version -notmatch ('^' + [regex]::Escape($Sdk) + '\b')) {
        throw "Expected published $Name from SDK $Sdk, found $file ($version)"
    }
}

function Test-PublishedHost([string]$Label, [string]$Sdk, [string]$WinHttp) {
    $checkout = Join-Path $env:RUNNER_TEMP $Label
    $work = (New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP "published-$Label-$([guid]::NewGuid().ToString('N'))")).FullName
    $publish = Join-Path $work 'bin'
    Push-Location $checkout
    try {
        Write-Host "$Label SDK $Sdk at $(git rev-parse HEAD)"
        dotnet --version | Out-Host
        dotnet restore $project --locked-mode --verbosity quiet | Out-Host
        dotnet publish $project -p:SkipPowerShellProToolsPostBuild=true --no-restore -c Release --no-self-contained -o $publish --verbosity quiet | Out-Host
        git diff --exit-code -- '*/packages.lock.json' | Out-Host
        $assets = (Get-Content PowerShellProTools.Host/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable).targets['net6.0']
        $deps = Get-Content "$publish/$publishedName.deps.json" -Raw | ConvertFrom-Json -AsHashtable
        $runtime = Get-Content "$publish/$publishedName.runtimeconfig.json" -Raw | ConvertFrom-Json
        if ($runtime.runtimeOptions.tfm -ne 'net6.0') { throw 'Unexpected published target framework' }
        if (!$assets['Newtonsoft.Json/13.0.1'] -or !$deps.libraries['Newtonsoft.Json/13.0.1']) {
            throw "Unexpected Json.NET version in $Label publish"
        }
        $yamlFiles = @(Get-ChildItem -LiteralPath $publish -Recurse -File -Filter 'YamlDotNet.dll')
        Write-Host "$Label published YamlDotNet DLL count $($yamlFiles.Count)"
        if ($Label -eq 'control') {
            if (!$assets['YamlDotNet/9.1.0']) { throw 'Missing original YamlDotNet resolution' }
        } elseif ($yamlFiles.Count -or ($assets.Keys -match '^YamlDotNet/') -or ($deps.libraries.Keys -match '^YamlDotNet/')) {
            throw 'YamlDotNet survived in the integrated host or its restore graph'
        }
        foreach ($id in ($family + 'System.Net.Http.WinHttpHandler')) {
            $version = if ($id -eq 'System.Net.Http.WinHttpHandler') { $WinHttp } else { $Sdk }
            $key = "$id/$version"
            if (!$assets.Contains($key) -or !$deps.libraries.Contains($key)) { throw "Missing $key in resolved or published graph" }
            Write-Host "Confirmed $key in net6.0 assets and published deps"
        }
        $modules = @(Get-ChildItem $publish -Recurse -File -Filter '*.psd1' |
            Where-Object FullName -Match '[\\/]win[\\/].*[\\/]Modules[\\/]' |
            ForEach-Object { [IO.Path]::GetRelativePath($publish, $_.FullName) } | Sort-Object)
        if (!($modules -match 'Microsoft.PowerShell.Utility\.psd1$')) { throw 'Missing bundled Windows Utility module manifest' }
        $modules | ForEach-Object { Write-Host "Windows module $_" }
    } finally { Pop-Location }

    # A dot-sourced child distinguishes a successful bundle from a plain copy.
    $pipe = 'host' + [guid]::NewGuid().ToString('N')
    $root = Join-Path $work "$pipe.ps1"
    $outDir = Join-Path $work 'bundle output'
    $destination = Join-Path $outDir "$pipe.ps1"
    $config = Join-Path $work 'bundle.psd1'
    $child = "Write-Output 'published-child'"
    $last = "Write-Output 'published-root'"
    $source = '. .\child.ps1' + [Environment]::NewLine + $last
    [IO.File]::WriteAllText($root, $source)
    [IO.File]::WriteAllText((Join-Path $work 'child.ps1'), $child)
    $psd = @(
        '@{'
        "Root = '$($root.Replace("'","''"))'"
        "OutputPath = '$($outDir.Replace("'","''"))'"
        'Bundle = @{ Enabled = $true }'
        'Package = @{ Enabled = $false }'
        '}'
    )
    Set-Content -LiteralPath $config -Value $psd -Encoding utf8
    $exe = Join-Path $publish "$publishedName.exe"
    $usage = (& $exe --help) -join ' '
    $option = [regex]::Match($usage, '--pipe-?name', 'IgnoreCase').Value
    if (!$option) { throw 'Missing host pipe option' }
    $stdout = Join-Path $work 'stdout.log'
    $stderr = Join-Path $work 'stderr.log'
    $process = Start-Process -FilePath $exe -ArgumentList $option,$pipe -WorkingDirectory $publish -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $log = [IO.Pipes.NamedPipeClientStream]::new('.', ($pipe + '_log'), [IO.Pipes.PipeDirection]::In)
    try {
        $log.Connect(15000)
        $drain = $log.CopyToAsync([IO.Stream]::Null)
        $ast = Invoke-HostRequest $pipe ParseAst $root 1
        if ($ast.AstType -ne 'ScriptBlockAst' -or $ast.AstContent -cne $source -or
            $ast.StartOffset -ne 0 -or $ast.EndOffset -ne $source.Length) { throw 'AST mismatch' }
        Write-Host "$Label AST and offsets passed"
        $bad = Invoke-HostRequest $pipe Package (Join-Path $work 'missing.psd1') 2 | ConvertFrom-Json
        if ($bad.Success -isnot [bool] -or $bad.Success -or $bad.OutputFileName -or (Test-Path $outDir)) {
            throw 'Missing configuration did not fail cleanly'
        }
        Write-Host "$Label rejected the missing configuration"
        $good = Invoke-HostRequest $pipe Package $config 3 | ConvertFrom-Json
        if ($good.Success -isnot [bool] -or !$good.Success -or $good.OutputFileName -ne $destination) {
            throw "Bundle failed or returned an unexpected path: $($good | ConvertTo-Json -Compress)"
        }
        $bundle = [IO.File]::ReadAllText($destination).Replace([Environment]::NewLine, [string][char]10)
        $expected = $child + [char]10 + $last
        if ($bundle -cne $expected) { throw 'Bundle did not inline the child and retain the parent command' }
        $bundleHash = (Get-FileHash $destination -Algorithm SHA256).Hash
        Write-Host "$Label recovered and produced the two-command bundle, SHA256 $bundleHash"
        Test-PublishedAssembly $process $publish System.Management.Automation $Sdk
        Test-PublishedAssembly $process $publish Microsoft.PowerShell.Commands.Utility $Sdk
        Invoke-HostRequest $pipe exit '' 4
        if (!$process.WaitForExit(10000) -or $process.ExitCode -ne 0) { throw 'Published host failed to stop normally' }
        Write-Host "$Label clean shutdown"
        return [ordered]@{
            Modules = $modules
            Ast = @($ast.AstType, $ast.AstContent, $ast.StartOffset, $ast.EndOffset)
            MissingConfig = $bad.Success
            Bundle = $bundle
            BundleHash = $bundleHash
            Success = $good.Success
            Exit = $process.ExitCode
        } | ConvertTo-Json -Depth 4 -Compress
    } finally {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $log.Dispose()
        $process.Dispose()
        Get-Content -LiteralPath $stdout,$stderr | ForEach-Object { Write-Host "$Label host: $_" }
    }
}

Write-Host "Using inherited PSModulePath ($(@($env:PSModulePath -split ';').Count) entries)."
$results = @{}
foreach ($label in 'control', 'candidate') {
    try {
        $results[$label] = if ($label -eq 'control') {
            Test-PublishedHost $label '7.2.2' '6.0.0'
        } else {
            Test-PublishedHost $label '7.2.3' '6.0.1'
        }
    } catch {
        Write-Warning "$label failed: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
    }
}
if ($results.control -isnot [string] -or $results.candidate -isnot [string]) { throw 'At least one published host failed verification' }
if ($results.control -cne $results.candidate) { throw 'Normalized published-host outputs differ' }
Write-Host 'Published modules, AST, negative response, bundle contents and shutdown match across SDK versions.'
