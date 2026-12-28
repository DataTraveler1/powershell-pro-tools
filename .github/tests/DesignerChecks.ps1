# Run in a Windows PowerShell STA process on the CI runner. The test never opens a window.
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
$flags = [Reflection.BindingFlags]'Instance,NonPublic'
function Read-PrivateField($target,$field) { $target.GetType().GetField($field,$flags).GetValue($target) }
$assembly = [Reflection.Assembly]::LoadFrom((Resolve-Path './WinFormDesigner/bin/Release/WinFormDesigner.exe').Path)
$fixed = $env:DESIGNER_FIXED -eq 'yes'
$report = foreach ($mode in 'button','keyboard') {
    $root = (New-Item -ItemType Directory "$env:RUNNER_TEMP/fixture-$mode").FullName
    $code = Join-Path $root 'Sample.ps1'
    $designer = Join-Path $root 'Sample.designer.ps1'
    $resources = Join-Path $root 'Sample.resources.ps1'
    [IO.File]::WriteAllText($code,'$Form1.ShowDialog()')
    $window = [WinFormDesigner.frmWinFormDesigner]::new($code,$designer)
    try {
        $inner = Read-PrivateField $window 'mainForm'
        $hostObject = Read-PrivateField $inner 'host'
        if (!$hostObject -or !$hostObject.RootComponent) {throw 'Could not initialize designer'}
        $button = Read-PrivateField $window 'btnSave'
        $hostObject.RootComponent.Text = 'Retry me'
        $inner.GetType().GetMethod('SetDirty',$flags).Invoke($inner,$null)
        if (!(Read-PrivateField $window 'dirty') -or !$button.Enabled) {throw 'Initial dirty state missing'}
        $first = [IO.File]::ReadAllText($designer)
        [IO.File]::WriteAllText($resources,'@{}')
        $lock = [IO.File]::Open($resources,'Open','Read','Read')
        try {
            [AppDomain]::CurrentDomain.SetData('LastPrompt','')
            if ($mode -eq 'button') {
                $button.PerformClick()
            } else {
                $keys = [Windows.Forms.Keys]::Control -bor [Windows.Forms.Keys]::S
                $handled = $window.GetType().GetMethod('ProcessCmdKey',$flags).Invoke($window, @([Windows.Forms.Message]::new(),$keys))
                if (!$handled) { throw 'Expected Ctrl+S' }
            }
            $message = [AppDomain]::CurrentDomain.GetData('LastPrompt')
            $data = [ordered]@{input=$mode; source=$env:PRODUCT; error=$message;
                dirty=(Read-PrivateField $window 'dirty'); unsaved=(Read-PrivateField $inner 'unsaved');
                retry=$button.Enabled; title=$window.Text;
                scriptsPreserved=([IO.File]::ReadAllText($designer) -ceq $first -and [IO.File]::ReadAllText($code) -ceq '$Form1.ShowDialog()');
                resourcesPreserved=([IO.File]::ReadAllText($resources) -ceq '@{}') }
            $closing = [Windows.Forms.FormClosingEventArgs]::new([Windows.Forms.CloseReason]::UserClosing,$false)
            $window.GetType().GetMethod('OnFormClosing',$flags).Invoke($window,@($closing.PSObject.BaseObject))
            $data.closeCancelled = $closing.Cancel
            Write-Host ($data | ConvertTo-Json -Compress)
            if ($message -notmatch 'Failed to save' -or !$data.resourcesPreserved) {throw "Expected controlled failure $message"}
            foreach ($item in 'dirty','unsaved','retry','scriptsPreserved','closeCancelled') {
                if ($data[$item] -ne $fixed) {throw "Wrong $item result"}
            }
        } finally { $lock.Dispose() }
        if ($fixed) {
            $button.PerformClick()
            $data.saved = !(Read-PrivateField $window 'dirty') -and !$button.Enabled -and !(Read-PrivateField $inner 'unsaved')
            if (!$data.saved -or [IO.File]::ReadAllText($designer) -notmatch 'Retry me') {throw 'Retry failed'}
            $second = [WinFormDesigner.frmWinFormDesigner]::new($code,$designer)
            try {
                $reopened = Read-PrivateField (Read-PrivateField $second 'mainForm') 'host'
                $data.reopened = $reopened.RootComponent.Text -eq 'Retry me'
                if (!$data.reopened) {throw 'Saved change lost on reopening'}
            } finally { $second.Dispose() }
        }
        [pscustomobject]$data
    } finally { $window.Dispose() }
}
$report | ConvertTo-Json | Tee-Object "$env:RUNNER_TEMP/designer.json"
