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
foreach ($kind in 'control','upstream','guarded','designer','candidate') {
    Push-Location "$env:RUNNER_TEMP/$kind"
    try {
        Write-Host "Direct Release designer build for $kind at $(git rev-parse HEAD)"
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
        $reader = [IO.StreamReader]::new($asm.GetManifestResourceStream('costura.metadata'))
        $metadata = $reader.ReadToEnd()
        $reader.Dispose()
        $libHash = (Get-FileHash $lib -Algorithm SHA1).Hash
        $libName = 'costura.ims.formdesigner.dll.compressed'
        if ($resources[$libName] -ne (Get-FileHash $lib).Hash) { throw 'Embedded library mismatch' }
        $rows = @($metadata -split '\r?\n' | Where-Object { $_ })
        if (!$rows.Count) { throw 'No metadata entries' }
        foreach ($row in $rows) {
            Write-Host "$kind metadata $row"
            $fields = $row.Split('|')
            if ($fields.Length -ne 6) { throw 'Unknown Costura record format' }
            $stream = $asm.GetManifestResourceStream($fields[0])
            if ($fields[0] -like '*.compressed') { $stream = [IO.Compression.DeflateStream]::new($stream,[IO.Compression.CompressionMode]::Decompress) }
            $memory = [IO.MemoryStream]::new()
            $stream.CopyTo($memory)
            $stream.Dispose()
            $memory.Position = 0
            $digest = (Get-FileHash -InputStream $memory -Algorithm SHA1).Hash
            if ($digest -cne $fields[4] -or $memory.Length -ne [long]$fields[5]) { throw "Metadata size/checksum discrepancy $row" }
            $memory.Dispose()
            if ($fields[0] -eq $libName -and $fields[4] -cne $libHash) { throw 'Wrong library checksum' }
        }
        if (!$metadata.Contains($libHash)) { throw 'Missing designer library metadata' }
        $manifest = $metadata.Replace($libHash,'<verified IMS.FormDesigner checksum>')
        Write-Host "$kind verified $($rows.Count) sizes and checksums. IMS.FormDesigner SHA1 $libHash"
        if ($kind -eq 'designer') {
            # The new save transaction changes the embedded library's size as well as its hash.
            $pattern = '(?m)(^costura\.ims\.formdesigner\.dll\.compressed\|[^\r\n]*\|)\d+(?=\r?$)'
            if (($controlManifest -creplace $pattern,'${1}<verified size>') -cne ($manifest -creplace $pattern,'${1}<verified size>')) {
                throw 'Designer-only control changed other Costura metadata'
            }
            if (Compare-Object $expected.refs $refs) { throw 'Unexpected new executable references' }
            if (Compare-Object $expected.resources.Keys $resources.Keys) { throw 'Unexpected resources' }
            foreach ($key in $resources.Keys) {
                if ($key -notin $libName,'costura.metadata' -and $resources[$key] -cne $expected.resources[$key]) { throw "Different embedded resource $key" }
            }
            if (!(Compare-Object $expected.methods $methods) -or !(Compare-Object $expected.libMethods $libMethods)) {
                throw 'Expected save changes in both assemblies'
            }
            Write-Host 'The isolated save transaction changes both sets of method bodies. Verified unchanged external resources.'
        }
        if ($kind -in 'control','designer') { $controlManifest = $manifest; $referenceKind = $kind }
        elseif ($manifest -cne $controlManifest) { throw 'Costura metadata has differences beyond the verified checksum of IMS.FormDesigner' }
        if (!$methods.Count -or !$libMethods.Count -or !$refs.Count -or !$resources.Count) { throw 'Empty snapshot' }
        Write-Host "$kind exe $((Get-FileHash $exe).Hash) $($asm.ManifestModule.ModuleVersionId) $($methods.Count) methods, library $((Get-FileHash $lib).Hash) $($libMethods.Count) methods, $($refs.Count) references"
        if ($kind -in 'control','designer') {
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
            } elseif ($name -eq 'costura.metadata' -and $manifest -ceq $controlManifest) {
                Write-Host 'Costura metadata differs only in the verified checksum of the rebuilt IMS.FormDesigner library'
            } else { throw "Changed embedded resource $name" }
        }
        $message = "$kind matched $referenceKind for $($refs.Count) assembly references, $($methods.Count) executable methods, $($libMethods.Count) library methods and external resource contents. All $($rows.Count) Costura sizes and digests verified."
        Write-Host $message
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $message
    } finally { Pop-Location }
}
