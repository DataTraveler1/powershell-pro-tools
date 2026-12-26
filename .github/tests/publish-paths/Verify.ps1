param(
    [Parameter(Mandatory)][string]$Transfers,
    [Parameter(Mandatory)][string]$ExpectedVersion,
    [Parameter(Mandatory)][string]$Hash,
    [string]$Download
)
$ErrorActionPreference = 'Stop'
$exe = 'WinFormDesigner.exe'
$release = "WinFormDesigner.$ExpectedVersion.exe"
$zips = @('WinFormDesigner.zip', "WinFormDesigner.$ExpectedVersion.zip")
$names = @('version.txt',$exe,$release) + $zips
$actual = @(Get-ChildItem -LiteralPath $Transfers -Force | ForEach-Object Name)
if (Compare-Object $names $actual -CaseSensitive) { throw "Check staged names $actual" }
if ((Get-FileHash -LiteralPath "$Transfers/version.txt").Hash -cne (Get-FileHash -LiteralPath 'WinFormDesigner/version.txt').Hash) { throw 'Version file changed' }
if ((Get-Content -LiteralPath "$Transfers/version.txt" -Raw).Trim() -cne $ExpectedVersion) { throw 'Wrong version uploaded' }
foreach ($name in $exe,$release) {
    if ((Get-FileHash -LiteralPath "$Transfers/$name").Hash -cne $Hash) { throw "Wrong binary $name" }
}
foreach ($zip in $zips) {
    $archive = [IO.Compression.ZipFile]::OpenRead("$Transfers/$zip")
    try {
        if ($archive.Entries.Count -ne 1 -or $archive.Entries[0].FullName -cne $exe) { throw "Unexpected layout in $zip" }
        $stream = $archive.Entries[0].Open()
        try {
            if ((Get-FileHash -InputStream $stream).Hash -cne $Hash) { throw "Wrong executable in $zip" }
        } finally { $stream.Dispose() }
    } finally { $archive.Dispose() }
}
Write-Host "Five local transfers verified for $ExpectedVersion. Both ZIPs contain only $exe. SHA256 $Hash"
if ($Download) {
    $expected = @("WinFormDesigner/bin/Release/$release") + $zips
    $received = @(Get-ChildItem -LiteralPath $Download -Recurse -File -Force | ForEach-Object {
        [IO.Path]::GetRelativePath($Download, $_.FullName).Replace('\','/')
    })
    if (Compare-Object $expected $received -CaseSensitive) { throw "Check designer artifact layout $received" }
    foreach ($file in $expected) {
        $name = Split-Path -Leaf $file
        if ((Get-FileHash -LiteralPath "$Download/$file").Hash -cne (Get-FileHash -LiteralPath "$Transfers/$name").Hash) {
            throw "Artifact mismatch $file"
        }
        Write-Host "Verified download $file"
    }
    "Verified all five local transfers, both ZIP contents and all three designer artifact entries for $ExpectedVersion." >> $env:GITHUB_STEP_SUMMARY
}
