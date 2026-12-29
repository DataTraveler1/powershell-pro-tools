# Only the editor and documents in this disposable profile are observed.
param([ValidateSet('capture','before','confirmed','rebound','fresh','after','rebound2','fresh2','after2','replacement')][string]$Step)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$directory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../project'))
function Read-FixtureDocument($Document) {
    if ($null -eq $Document) { return 'missing' }
    try {
        $path = $Document.fileName
        # PowerShell may hide CLR property getter exceptions. Use the explicit method too.
        if (!$path) { $null=$Document.GetApiProperty('fileName'); return 'unavailable' }
        foreach ($tag in 'alpha','beta') {
            if ($path -eq (Join-Path $directory "$tag.txt")) {
                if ($Document.getText() -ceq "fixture-$tag") { return $tag }
                return 'marker-mismatch'
            }
        }
        return 'unexpected-document'
    } catch {
        if ($_.Exception.GetBaseException().Message -match 'Stale VS Code API object handle') {return 'stale'}
        return 'read-rejected'
    }
}
function Read-FixtureEditor($Editor) {
    if ($null -eq $Editor) { return 'missing' }
    try {
        $doc=$Editor.document
        if (!$doc) { $null=$Editor.GetApiProperty('document'); return 'unavailable' }
        return Read-FixtureDocument $doc
    } catch {
        if ($_.Exception.GetBaseException().Message -match 'Stale VS Code API object handle') {return 'stale'}
        return 'read-rejected'
    }
}
function Test-FixturePosition($Document,$Position) {
    if (!$Document -or !$Position) { return 'missing' }
    try {
        if ($Document.offsetAt($Position) -eq 2) { return 'correct' }
        return 'wrong-offset'
    } catch {
        if ($_.Exception.GetBaseException().Message -match 'Stale VS Code API object handle') {return 'stale'}
        return 'read-rejected'
    }
}
$result = [ordered]@{ step=$Step; pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString() }
try {
    if ($Step -eq 'capture') {
        $global:ProbeAlphaEditor = $global:vscode.window.activeTextEditor
        $global:ProbeAlphaDocument = $global:ProbeAlphaEditor.document
        $global:ProbeAlphaPosition = $global:ProbeAlphaDocument.positionAt(2)
    }
    if ($Step -in 'rebound','rebound2') {
        $global:ProbePreviousEditor = $global:ProbeBetaEditor
        $global:ProbePreviousDocument = $global:ProbeBetaDocument
        $global:ProbePreviousPosition = $global:ProbeBetaPosition
    }
    if ($Step -in 'before','fresh','fresh2','replacement') {
        $global:ProbeBetaEditor = $global:vscode.window.activeTextEditor
        $global:ProbeBetaDocument = $global:ProbeBetaEditor.document
        $global:ProbeBetaPosition = $global:ProbeBetaDocument.positionAt(2)
    }
    $result.alphaHeld = ($null -ne $global:ProbeAlphaEditor -and $null -ne $global:ProbeAlphaDocument)
    $result.doc = Read-FixtureDocument $global:ProbeAlphaDocument
    $result.editor = Read-FixtureEditor $global:ProbeAlphaEditor
    if ($Step -in 'before','confirmed','fresh','after','fresh2','after2','replacement') {
        $result.currentDoc = Read-FixtureDocument $global:ProbeBetaDocument
        $result.currentEditor = Read-FixtureEditor $global:ProbeBetaEditor
        $result.currentArgument = Test-FixturePosition $global:ProbeBetaDocument $global:ProbeBetaPosition
        $result.oldArgument = Test-FixturePosition $global:ProbeBetaDocument $global:ProbeAlphaPosition
        if ($global:ProbePreviousPosition) {
            $result.previousArgument = Test-FixturePosition $global:ProbeBetaDocument $global:ProbePreviousPosition
        }
        $result.reused = $global:ProbeAlphaDocument.ApiHandle -eq $global:ProbeBetaDocument.ApiHandle
        $result.sameScope = $global:ProbeAlphaDocument.ApiHandleScope -ceq $global:ProbeBetaDocument.ApiHandleScope
        $result.scoped = [bool]$global:ProbeBetaDocument.ApiHandleScope
        $result.arrayValid = @($global:vscode.workspace.textDocuments | Where-Object {
            $_.ApiHandleScope -ceq $global:ProbeBetaDocument.ApiHandleScope -and $_.GetApiProperty('fileName') -eq $global:ProbeBetaDocument.fileName
        }).Count -eq 1
    }
    if ($global:ProbePreviousDocument) {
        $result.previousDoc = Read-FixtureDocument $global:ProbePreviousDocument
        $result.previousEditor = Read-FixtureEditor $global:ProbePreviousEditor
    }
} catch { $result.failure=$_.Exception.GetBaseException().GetType().Name }
[IO.File]::WriteAllText((Join-Path $PSScriptRoot "$Step.json"),($result | ConvertTo-Json -Compress))
