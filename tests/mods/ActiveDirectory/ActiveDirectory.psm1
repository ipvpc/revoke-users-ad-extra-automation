$global:AD = @(
 [pscustomobject]@{SamAccountName='alice';UserPrincipalName='alice@contoso.com';objectSid='S-1-5-21-1-1001';objectGUID=[guid]'11111111-1111-1111-1111-111111111111';employeeID='E1';Enabled=$true;MemberOf=@();DistinguishedName='CN=alice,OU=Staff,DC=contoso,DC=com';Description=''}
 [pscustomobject]@{SamAccountName='bob';UserPrincipalName='bob@contoso.com';objectSid='S-1-5-21-1-1002';objectGUID=[guid]'22222222-2222-2222-2222-222222222222';employeeID='E2';Enabled=$true;MemberOf=@();DistinguishedName='CN=bob,OU=Staff,DC=contoso,DC=com';Description=''}
 [pscustomobject]@{SamAccountName='breakglass';UserPrincipalName='bg@contoso.com';objectSid='S-1-5-21-1-1003';objectGUID=[guid]'33333333-3333-3333-3333-333333333333';employeeID='E3';Enabled=$true;MemberOf=@('CN=NoAutoDisable,DC=contoso,DC=com');DistinguishedName='CN=bg,OU=Staff,DC=contoso,DC=com';Description=''}
)
function Get-ADUser { param($Filter,$LDAPFilter,$Properties,$Server,$Identity)
  if ($Filter -match "^(\w+) -eq '(.*)'$") { $a=$matches[1]; $v=$matches[2] -replace "''","'"; return $global:AD | ? { "$($_.$a)" -eq $v } }
  if ($LDAPFilter) { return $null } }
function Get-ADGroup { param($Identity,$Server) [pscustomobject]@{DistinguishedName="CN=$Identity,DC=contoso,DC=com"} }
function Disable-ADAccount { param($Identity,$Server) $Identity.Enabled=$false; $global:Actions += "disable:$($Identity.SamAccountName)" }
function Set-ADAccountPassword { param($Identity,[switch]$Reset,$NewPassword,$Server) $global:Actions += "pwreset:$($Identity.SamAccountName)" }
function Set-ADUser { param($Identity,$Description,$Server) $Identity.Description=$Description }
