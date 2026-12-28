$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
git worktree add --quiet --detach "$env:RUNNER_TEMP/designer-source" $env:PRODUCT
Set-Location "$env:RUNNER_TEMP/designer-source"
if ((git rev-parse HEAD) -cne $env:PRODUCT) {throw 'Incorrect source'}
foreach ($project in 'FormDesigner','WinFormDesigner') {
    nuget restore "./$project/packages.config" -PackagesDirectory ./packages -NonInteractive -Verbosity quiet
}
# Keep save, event and file logic intact. Substitute only the modal dialog on the runner.
foreach ($path in 'FormDesigner/frmMain.cs','WinFormDesigner/WinFormDesigner.cs') {
    $source = (Get-Content -LiteralPath $path -Raw).Replace('MessageBox.Show(', 'FixtureDialog.Show(')
    $source += @'

internal static class FixtureDialog
{
    public static System.Windows.Forms.DialogResult Show(string message, params object[] args)
    {
        System.AppDomain.CurrentDomain.SetData("LastPrompt",message);
        System.Console.WriteLine(message);
        return System.Windows.Forms.DialogResult.No;
    }
}
'@
    Set-Content -LiteralPath $path -Value $source -Encoding utf8BOM
}
git diff --stat
msbuild WinFormDesigner/WinFormDesigner.csproj -p:Configuration=Release -p:Platform=AnyCPU -p:DisableFody=true -verbosity:minimal
& powershell.exe -NoProfile -NonInteractive -STA -File "$PSScriptRoot/DesignerChecks.ps1"
