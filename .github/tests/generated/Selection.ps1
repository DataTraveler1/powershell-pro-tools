param(
    [Parameter(Mandatory)][string]$Product,
    [Parameter(Mandatory)][string]$Report,
    [switch]$Candidate
)
$ErrorActionPreference = 'Stop'

# Compile the exact view model, substituting an empty project and an in-memory
# options pane. No Visual Studio instance or UI is created.
$src = Join-Path $Product 'PowerShellTools.Shared'
$model = Get-Content -LiteralPath "$src/Project/PropertyPages/AdvancedPropertyPageViewModel.cs" -Raw
$pane = Get-Content -LiteralPath "$src/Options/AdvancedOptionsPane.cs" -Raw
$properties = [regex]::Matches($pane,'(?m)^\s*public (string|bool) (\w+)\s*[\r\n]+[ \t]*\{') |
    ForEach-Object { 'public ' + $_.Groups[1].Value + ' ' + $_.Groups[2].Value + ' {get;set;}' }
$double = @"
namespace PowerShellToolsPro {
    public class IVisualStudio {
        public Project ActiveWindowProject { get; } = new Project();
    }
    public class Project {
        public ProjectFile[] Files { get; } = new ProjectFile[0];
        public string FullName { get; set; }
    }
    public class ProjectFile { public string FileName { get; set; } }
}
namespace PowerShellToolsPro.Options {
    public class AdvancedOptionsPane {
        public PowerShellToolsPro.IVisualStudio VisualStudio { get; set; }
        $($properties -join [Environment]::NewLine)
    }
}
"@
Add-Type -TypeDefinition ($model + [Environment]::NewLine + $double)
$hostModel = [PowerShellToolsPro.IVisualStudio]::new()
$settings = [PowerShellToolsPro.Options.AdvancedOptionsPane]::new()
$settings.VisualStudio = $hostModel
$settings.PowerShellVersion = 'Windows PowerShell'
$vm = [PowerShellTools.Shared.Project.PropertyPages.AdvancedPropertyPageViewModel]::new($hostModel)
$vm.SetProperties($settings)
if (!$vm.DotNetVersionEnabled) { throw 'Windows PowerShell must allow selecting the framework' }
$results = foreach ($ps in '7.4.7','7.5.0','7.6.7','7.6.11','7.7.1') {
    $expected = @{ '7.4.7'='net8.0'; '7.5.0'='net9.0'; '7.6.7'='net10.0'; '7.6.11'='net10.0'; '7.7.1'='net11.0' }[$ps]
    $vm.PowerShellVersion = $ps
    $selected = $vm.NetVersion -ceq $expected -and $settings.DotNetVersion -ceq $expected -and !$vm.DotNetVersionEnabled
    $available = $ps -cin $vm.PowerShellVersions -and $expected -cin $vm.NetVersions
    [pscustomobject]@{PowerShell=$ps; Expected=$expected; Listed=$available; Target=$vm.NetVersion; Selected=$selected}
}
$results | ConvertTo-Json | Set-Content -LiteralPath $Report
$results | Format-Table | Out-String | Write-Host
foreach ($row in $results) {
    if ($row.PowerShell -eq '7.7.1' -and !$Candidate) {
        if ($row.Listed -or $row.Selected -or $row.Target -ne 'net10.0') { throw 'Expected missing 7.7.1 mapping' }
    } elseif (!$row.Listed -or !$row.Selected) { throw "Version mapping failed for $($row.PowerShell)" }
}
$vm.PowerShellVersion = 'Windows PowerShell'
if (!$vm.DotNetVersionEnabled) { throw 'Windows PowerShell regression' }
Write-Host "Project view model switched to Windows PowerShell. Current target $($vm.NetVersion), saved $($settings.DotNetVersion)."
$vm.NetVersion = 'net472'
if ($vm.NetVersion -cne 'net472' -or $settings.DotNetVersion -cne 'net472') { throw 'Could not restore Windows PowerShell framework target' }
Write-Host "Windows PowerShell selected and saved $($settings.DotNetVersion) after explicit selection."
