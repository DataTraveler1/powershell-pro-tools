param([switch]$VSCode)
$ErrorActionPreference = 'Stop'
function Test-JsonLibrary([string]$Path, [string]$Label) {
    $file = (Resolve-Path -LiteralPath $Path).Path
    $identity = [Reflection.AssemblyName]::GetAssemblyName($file)
    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($file)
    $version = [version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart)
    if ($identity.Name -ne 'Newtonsoft.Json' -or $version -lt [version]'13.0.1') { throw "Unexpected $Label version $version" }
    Write-Host "Verified $Label -> Json.NET $($info.FileVersion)"
}
if ($VSCode) {
    $files = @(Get-ChildItem vscode/powershellprotools/kit -Filter '*.vsix' -File)
    if ($files.Count -ne 1) { throw 'Missing VS Code package' }
} else {
    Test-JsonLibrary 'PowerShellToolsPro.Cmdlets/out/Newtonsoft.Json.dll' 'Packaged cmdlets'
    $files = @(Get-ChildItem bin/Release -Filter 'PowerShellTools.*.vsix' -File)
    if ($files.Count -ne 2) { throw "Expected two Visual Studio extensions. Found $($files.Count)." }
}
foreach ($file in $files) {
    $zip = [IO.Compression.ZipFile]::OpenRead($file.FullName)
    try {
        $libs = @($zip.Entries | Where-Object { $_.Name -eq 'Newtonsoft.Json.dll' })
        Write-Host "Inspecting $($file.Name) with $($libs.Count) Json.NET DLLs"
        if ($VSCode) {
            foreach ($entryName in 'PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll','PowerShellProTools/PowerShellToolsPro.Cmdlets.dll','PowerShellProTools/Newtonsoft.Json.dll') {
                if (!$zip.GetEntry("extension/Modules/$entryName")) { throw "Missing $entryName" }
            }
        }
        foreach ($entry in $libs) {
            $path = Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString() + '.dll')
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$path)
            Test-JsonLibrary $path "$($file.Name)/$($entry.FullName)"
        }
    } finally { $zip.Dispose() }
}
