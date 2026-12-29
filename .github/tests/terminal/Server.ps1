param([Parameter(Mandatory)][ipaddress]$Address)
$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne 'PPTW' -or !(Test-Path C:\Server.ps1)) { throw 'Private Windows container only' }

$secret = ConvertTo-SecureString ([Console]::ReadLine()) -AsPlainText -Force
$user = New-LocalUser -Name ProbeRemote -Password $secret
Add-LocalGroupMember 'Users' -Member $user
Add-LocalGroupMember 'Remote Management Users' -Member $user
$null = New-Item -Type Directory -Path C:\Markers
$acl = Get-Acl C:\Markers
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user.SID,'Modify','ContainerInherit,ObjectInherit','None','Allow'))
Set-Acl -Path C:\Markers -AclObject $acl
Write-Host 'Created non-admin fixture user'
Start-Service WinRM
$leaf = New-SelfSignedCertificate -Subject "CN=$Address" -Type SSLServerAuthentication -CertStoreLocation Cert:\LocalMachine\My -NotAfter (Get-Date).AddHours(1) -TextExtension @("2.5.29.17={text}IPAddress=$Address","2.5.29.19={critical}{text}CA=false")
$null = New-WSManInstance -ResourceURI winrm/config/Listener -SelectorSet @{Address='*';Transport='HTTPS'} -ValueSet @{Hostname=[string]$Address;CertificateThumbprint=$leaf.Thumbprint}
$null = Export-Certificate -Cert $leaf -FilePath C:\leaf.cer
Write-Host 'Installed short-lived server certificate and WinRM HTTPS listener in container'
$sddl = "O:NSG:BAD:P(A;;GA;;;BA)(A;;GA;;;$($user.SID.Value))"
$null = Register-PSSessionConfiguration -Name ProbeShell -SecurityDescriptorSddl $sddl -Force
Get-PSSessionConfiguration -Name ProbeShell | Format-List Name,Permission
Get-Item WSMan:\localhost\Service\RootSDDL | Select-Object Value
