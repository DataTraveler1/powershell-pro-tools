param([string]$Path,[string]$Ide)
$ErrorActionPreference = 'Stop'
$quality = Join-Path $Ide 'PublicAssemblies\Microsoft.VisualStudio.QualityTools.UnitTestFramework.dll'
if (Test-Path $quality) { [Reflection.Assembly]::LoadFrom($quality) | Out-Null }
$asm = [Reflection.Assembly]::LoadFrom($Path)
Write-Host "Loaded $($asm.FullName)"
Write-Host "Legacy references $($asm.GetReferencedAssemblies().FullName -match 'Automation|QualityTools')"
$type = $asm.GetType('PowerShellTools.Test.BreakpointValidation.BreakpointValidationUnitTests',$true)
$tests = @($type.GetMethods() | Where-Object { $_.CustomAttributes.AttributeType.Name -contains 'TestMethodAttribute' })
$passed = 0
foreach ($method in $tests) {
    try {
        $method.Invoke([Activator]::CreateInstance($type),@()) | Out-Null
        Write-Host "Passed $($method.Name)"
        $passed++
    } catch { Write-Warning "Failed $($method.Name) $($_.Exception.GetBaseException().Message)" }
}
Write-Host "Windows PowerShell reflection runner executed $($tests.Count) passed $passed failed $($tests.Count-$passed)"
if ($tests.Count -ne 16 -or $passed -ne $tests.Count) { throw 'Expected 16 passing breakpoint tests' }
