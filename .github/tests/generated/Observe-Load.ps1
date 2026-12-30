$ErrorActionPreference = 'Stop'
[IO.File]::WriteAllText($env:PPT_MARKER, "$($PSVersionTable.PSVersion)|$([Environment]::Version)")
$lines = [System.Collections.Generic.List[string]]::new()
foreach ($n in 'Microsoft.PowerShell.Utility','Microsoft.PowerShell.Management') {
    try {
        $m = Import-Module $n -PassThru -Force -ErrorAction Stop
        $lines.Add("module|$n|$($m.Version)|$($m.Path)")
        if ($n -eq 'Microsoft.PowerShell.Utility') {
            $probe = ConvertTo-Json @{Probe=17} -Compress
            if ($probe -notmatch '17') { throw 'unexpected JSON' }
        } elseif (!(Test-Path -LiteralPath $env:PPT_MARKER)) { throw 'missing marker' }
        $lines.Add("ok|$n")
    } catch { $lines.Add("error|$n|$($_.Exception.Message)") }
}
foreach ($assembly in [AppDomain]::CurrentDomain.GetAssemblies()) {
    if (!$assembly.IsDynamic) {
        $path = $assembly.Location
        $fileVersion = if ($path) { [Diagnostics.FileVersionInfo]::GetVersionInfo($path).FileVersion }
        $lines.Add("assembly|$($assembly.GetName().Name)|$($assembly.GetName().Version)|$fileVersion|$path")
    }
}
[IO.File]::WriteAllLines($env:PPT_LOADS,$lines)

# Capture ordinary imports first. Testing explicit resolution separately avoids
# conflating assembly availability with use by the two sample commands.
$bound = [System.Collections.Generic.List[string]]::new()
foreach ($dependency in 'System.Net.Http.WinHttpHandler','System.Security.Cryptography.Pkcs','System.Security.Cryptography.Xml') {
    try {
        $assembly = [Reflection.Assembly]::Load([Reflection.AssemblyName]::new($dependency))
        $path = $assembly.Location
        $fileVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($path).FileVersion
        $bound.Add("bound|$dependency|$($assembly.GetName().Version)|$fileVersion|$path")
    } catch {
        $bound.Add("error|$dependency|$($_.Exception.Message)")
    }
}
[IO.File]::WriteAllLines($env:PPT_EXPLICIT,$bound)
