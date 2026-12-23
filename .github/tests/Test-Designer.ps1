$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$names = 'System.Net.Http', 'System.Text.RegularExpressions'
$baseline = @{}
foreach ($kind in 'control','candidate') {
    Push-Location "$env:RUNNER_TEMP/$kind"
    try {
        $pins = if ($kind -eq 'control') { '4.3.0','4.3.0' } else { '4.3.4','4.3.1' }
        foreach ($p in 'FormDesigner','WinFormDesigner') {
            nuget restore "$p/packages.config" -PackagesDirectory packages -NonInteractive -Verbosity quiet
        }
        $xml = [xml](Get-Content WinFormDesigner/WinFormDesigner.csproj -Raw)
        $manifest = [xml](Get-Content WinFormDesigner/packages.config -Raw)
        $refs = @{}
        for ($i=0; $i -lt $names.Count; $i++) {
            $name = $names[$i]
            $pin = $pins[$i]
            if ($manifest.SelectSingleNode("//*[@id='$name']").version -ne $pin) { throw "$kind $name package" }
            $ref = $xml.SelectSingleNode("//*[starts-with(@Include,'$name,')]")
            $file = (Resolve-Path (Join-Path 'WinFormDesigner' $ref.HintPath)).Path
            $identity = [Reflection.AssemblyName]::GetAssemblyName($file)
            Write-Host "$kind hint $file $($identity.FullName)"
            if ($file -notlike "*\packages\$name.$pin\*" -or $identity.FullName -ne ([Reflection.AssemblyName]::new($ref.Include)).FullName) { throw "$name hint mismatch" }
            $refs[$name] = $file
        }
        dotnet restore PowerShellTools.sln -v quiet
        nuget restore PowerShellTools.sln -NonInteractive -Verbosity quiet
        $version = (Get-Content WinFormDesigner/version.txt -Raw).Trim()
        msbuild PowerShellTools.sln -t:rebuild -p:Configuration=Release -p:Platform=x64 "-p:Version=$version" -verbosity:minimal "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot\Observe.targets" "-flp:logfile=build.log;verbosity=normal" | Out-Host
        $binding = @(Select-String -Path build.log -Pattern 'warning MSB(3243|3245|3270|3277|3836)' | ForEach-Object { $_.Line -replace [regex]::Escape($PWD.Path),'' } | Sort-Object -Unique)
        Write-Host "$kind binding warnings $($binding.Count)"
        $exe = (Resolve-Path WinFormDesigner/bin/Release/WinFormDesigner.exe).Path
        $config = [xml](Get-Content "$exe.config" -Raw)
        $asm = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
        $resources = @($asm.GetManifestResourceNames() | Where-Object { $_ -like 'costura.*' } | Sort-Object)
        Write-Host "$kind exe SHA256 $((Get-FileHash $exe).Hash) $($asm.FullName) $($asm.EntryPoint) Costura $($resources.Count)"
        if (!$resources.Count -or !$asm.EntryPoint) { throw 'Unexpected output' }
        $selected = @(Get-Content 'resolved.txt' | Sort-Object -Unique)
        Write-Host "$kind MSBuild selected $($selected -match 'System.Net.Http|System.Text.RegularExpressions')"
        foreach ($name in $names) {
            $resolved = @($selected | Where-Object { $_ -like "*\$name.dll" })
            if ($resolved.Count -ne 1) { throw "$kind $name references $resolved" }
            $id = [Reflection.AssemblyName]::GetAssemblyName($resolved[0])
            $origin = if ($resolved[0] -eq $refs[$name]) { 'hint' } else { $resolved[0] -replace [regex]::Escape($PWD.Path),'' }
            $redirect = $config.SelectSingleNode("//*[local-name()='dependentAssembly' and *[@name='$name']]/*[local-name()='bindingRedirect']")
            Write-Host "$kind $name selected $origin $($id.FullName) redirect $($redirect.newVersion)"
            if ($redirect -and [version]$redirect.newVersion -ne $id.Version) { throw "Unexpected redirect for $name" }
            if ($kind -eq 'control') { $baseline[$name] = $origin }
            elseif ($origin -ne 'hint' -and $origin -ne $baseline[$name]) { throw "Unexpected fallback $name" }
            $embedded = $resources | Where-Object { $_ -like "costura.$name.dll*" }
            if ($embedded) {
                $s = $asm.GetManifestResourceStream($embedded)
                if ($embedded -like '*.compressed') { $s = [IO.Compression.DeflateStream]::new($s, [IO.Compression.CompressionMode]::Decompress) }
                $hash = (Get-FileHash -InputStream $s).Hash
                $s.Dispose()
                Write-Host "$kind embedded $embedded $hash"
                if ($hash -ne (Get-FileHash $resolved[0]).Hash) { throw "Embedded $name differs from MSBuild input" }
            } else { Write-Host "$kind $name not embedded" }
        }
        $process = Start-Process -FilePath $exe -ArgumentList '--help' -WindowStyle Hidden -PassThru
        if (!$process.WaitForExit(15000) -or $process.ExitCode -ne 0) { throw "$kind --help failed" }
        Write-Host "$kind noninteractive --help passed"
        if ($kind -eq 'control') {
            $baseline.resources = $resources
            $baseline.warnings = $binding
        } else {
            if (Compare-Object $baseline.resources $resources) { throw 'Costura list changed' }
            if (Compare-Object $baseline.warnings $binding | Where-Object SideIndicator -eq '=>') { throw 'New binding warnings' }
            Write-Host 'Resource lists match and no new binding warnings'
        }
    } finally { Pop-Location }
}
