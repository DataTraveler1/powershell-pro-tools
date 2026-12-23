$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
function Read-DesignerIL([string]$path) {
    $s = [IO.File]::OpenRead($path)
    $pe = [Reflection.PortableExecutable.PEReader]::new($s)
    try {
        $meta = [Reflection.Metadata.PEReaderExtensions]::GetMetadataReader($pe)
        foreach ($handle in $meta.MethodDefinitions) {
            $method = $meta.GetMethodDefinition($handle)
            if (!$method.RelativeVirtualAddress) { continue }
            $body = [Reflection.Metadata.PEReaderExtensions]::GetMethodBody($pe,$method.RelativeVirtualAddress)
            $bytes = $body.GetILBytes()
            $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
            "$($meta.GetString($method.Name)) $hash"
        }
    } finally { $pe.Dispose(); $s.Dispose() }
}
foreach ($kind in 'control','candidate') {
    Push-Location "$env:RUNNER_TEMP/$kind"
    try {
        foreach ($project in 'FormDesigner','WinFormDesigner') {
            nuget restore "$project/packages.config" -PackagesDirectory packages -NonInteractive -Verbosity quiet
        }
        msbuild WinFormDesigner/WinFormDesigner.csproj -p:Configuration=Release -v:minimal
        $exe = (Resolve-Path WinFormDesigner/bin/Release/WinFormDesigner.exe).Path
        $lib = (Resolve-Path FormDesigner/bin/Release/IMS.FormDesigner.dll).Path
        $asm = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
        $refs = $asm.GetReferencedAssemblies().FullName | Sort-Object
        $methods = @(Read-DesignerIL $exe)
        $libMethods = @(Read-DesignerIL $lib)
        $resources = @{}
        foreach ($name in $asm.GetManifestResourceNames()) {
            $s = $asm.GetManifestResourceStream($name)
            if ($name -like '*.compressed') { $s = [IO.Compression.DeflateStream]::new($s,[IO.Compression.CompressionMode]::Decompress) }
            $resources[$name] = (Get-FileHash -InputStream $s).Hash
            $s.Dispose()
            Write-Host "$kind resource $name $($resources[$name])"
        }
        if (!$methods.Count -or !$libMethods.Count -or !$refs.Count -or !$resources.Count) { throw 'Empty snapshot' }
        Write-Host "$kind exe $((Get-FileHash $exe).Hash) $($asm.ManifestModule.ModuleVersionId) $($methods.Count) methods, library $((Get-FileHash $lib).Hash) $($libMethods.Count) methods, $($refs.Count) references"
        if ($kind -eq 'control') {
            $expected = @{ resources=$resources; methods=$methods; libMethods=$libMethods; refs=$refs }
            continue
        }
        if (Compare-Object $expected.refs $refs) { throw 'Assembly references changed' }
        if (Compare-Object $expected.resources.Keys $resources.Keys) { throw 'Resource list changed' }
        if (Compare-Object $expected.methods $methods -CaseSensitive) { throw 'Designer executable IL changed' }
        if (Compare-Object $expected.libMethods $libMethods -CaseSensitive) { throw 'FormDesigner IL changed' }
        foreach ($name in $resources.Keys) {
            if ($resources[$name] -eq $expected.resources[$name]) { continue }
            if ($name -like 'costura.ims.formdesigner.dll*' -and $resources[$name] -eq (Get-FileHash $lib).Hash) {
                Write-Host 'Embedded library bytes differ and match the corresponding build of IMS.FormDesigner with identical IL'
            } else { throw "Changed embedded resource $name" }
        }
        Write-Host 'Direct release builds have matching assembly references, executable and library method bodies and external resource contents'
    } finally { Pop-Location }
}
