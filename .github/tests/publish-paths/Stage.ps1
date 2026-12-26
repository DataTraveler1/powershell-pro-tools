param([Parameter(Mandatory)][string]$Transfers)
$ErrorActionPreference = 'Stop'
$null = New-Item -ItemType Directory -Path $Transfers
function Save-Transfer([string]$Source) {
    $file = Get-Item -LiteralPath $Source
    $to = Join-Path $Transfers $file.Name
    if ($file.PSIsContainer -or !$file.Length -or (Test-Path -LiteralPath $to)) { throw "Invalid staged source $Source" }
    Copy-Item -LiteralPath $file.FullName -Destination $to
    Write-Host "Local copy $($file.Name) $($file.Length) bytes"
}

# Mirror the product block below, replacing each remote transfer with a local copy.
$VersionFile = '.\WinFormDesigner\version.txt'
$Version = (Get-Content -LiteralPath $VersionFile -Raw -ErrorAction Stop).Trim()
if (-not $Version) { throw "Missing designer version in $VersionFile" }
$Item = (Get-Item -LiteralPath .\WinFormDesigner\bin\Release\WinFormDesigner.exe -ErrorAction Stop).FullName
$VersionedZip = ".\WinFormDesigner.$Version.zip"

Save-Transfer $VersionFile
Save-Transfer $Item

Compress-Archive -LiteralPath $Item -DestinationPath .\WinFormDesigner.zip
Compress-Archive -LiteralPath $Item -DestinationPath $VersionedZip
Save-Transfer $VersionedZip
Save-Transfer .\WinFormDesigner.zip

$VersionedItem = (Rename-Item -LiteralPath $Item -NewName "WinFormDesigner.$Version.exe" -PassThru).FullName
Save-Transfer $VersionedItem

"executable=$VersionedItem" >> $env:GITHUB_OUTPUT
"archive=$VersionedZip" >> $env:GITHUB_OUTPUT
