# Only the editor and documents in this disposable profile are observed.
param([ValidateSet('capture','before','confirmed','rebound','fresh','after','replacement')][string]$Step)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$directory = [IO.Path]::GetFullPath((Join-Path $env:RUNNER_TEMP 'observed-True/project'))
function Read-FixtureDocument($Document) {
    if ($null -eq $Document) { return 'missing' }
    try {
        $path = $Document.fileName
        if (!$path) { return 'unavailable' }
        foreach ($tag in 'alpha','beta') {
            if ($path -eq (Join-Path $directory "$tag.txt")) {
                if ($Document.getText() -ceq "fixture-$tag") { return $tag }
                return 'marker-mismatch'
            }
        }
        return 'unexpected-document'
    } catch {
        if ($_.Exception.Message -match 'Unknown VS Code API object handle') {return 'stale'}
        return 'read-rejected'
    }
}
function Read-FixtureEditor($Editor) {
    if ($null -eq $Editor) { return 'missing' }
    try { return Read-FixtureDocument $Editor.document }
    catch { return 'read-rejected' }
}
$result = [ordered]@{ step=$Step; pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString() }
try {
    if ($Step -eq 'capture') {
        $global:ProbeAlphaEditor = $global:vscode.window.activeTextEditor
        $global:ProbeAlphaDocument = $global:ProbeAlphaEditor.document
    }
    if ($Step -in 'before','fresh','replacement') {
        $global:ProbeBetaEditor = $global:vscode.window.activeTextEditor
        $global:ProbeBetaDocument = $global:ProbeBetaEditor.document
    }
    $result.alphaHeld = ($null -ne $global:ProbeAlphaEditor -and $null -ne $global:ProbeAlphaDocument)
    $result.doc = Read-FixtureDocument $global:ProbeAlphaDocument
    $result.editor = Read-FixtureEditor $global:ProbeAlphaEditor
    if ($Step -in 'before','confirmed','fresh','after','replacement') {
        $result.currentDoc = Read-FixtureDocument $global:ProbeBetaDocument
        $result.currentEditor = Read-FixtureEditor $global:ProbeBetaEditor
    }
} catch { $result.failure=$_.Exception.GetBaseException().GetType().Name }
[IO.File]::WriteAllText((Join-Path $PSScriptRoot "$Step.json"),($result | ConvertTo-Json -Compress))
