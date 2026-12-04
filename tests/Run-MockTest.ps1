$env:PSModulePath = "$PSScriptRoot/mods$([IO.Path]::PathSeparator)$env:PSModulePath"
$global:Actions=@(); $global:Calls=@()
$global:Baseline=@([pscustomobject]@{id='a';accountEnabled=$true},[pscustomobject]@{id='x';accountEnabled=$false})
$global:Round2=@(
 [pscustomobject]@{id='a';accountEnabled=$false},              # alice disabled -> SID match
 [pscustomobject]@{id='b';accountEnabled=$false},              # bob disabled -> UPN fallback
 [pscustomobject]@{id='g';accountEnabled=$false},              # break-glass excluded
 [pscustomobject]@{id='c';displayName='renamed'},              # unrelated change
 [pscustomobject]@{id='d';'@removed'=@{reason='changed'}},     # deleted
 [pscustomobject]@{id='n';accountEnabled=$false})              # no AD match
$global:Full=@{
 a=[pscustomobject]@{id='a';userPrincipalName='alice@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier='S-1-5-21-1-1001';onPremisesImmutableId=$null;onPremisesUserPrincipalName=$null;employeeId=$null}
 b=[pscustomobject]@{id='b';userPrincipalName='bob@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier=$null;onPremisesImmutableId=$null;onPremisesUserPrincipalName=$null;employeeId=$null}
 g=[pscustomobject]@{id='g';userPrincipalName='bg@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier=$null;onPremisesImmutableId=[Convert]::ToBase64String(([guid]'33333333-3333-3333-3333-333333333333').ToByteArray());onPremisesUserPrincipalName=$null;employeeId=$null}
 n=[pscustomobject]@{id='n';userPrincipalName='ghost@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier=$null;onPremisesImmutableId=$null;onPremisesUserPrincipalName=$null;employeeId=$null}
}
$common=@{TenantId='t';ClientId='c';CertificateThumbprint='x';StatePath="$PSScriptRoot/.state/delta.txt";LogPath="$PSScriptRoot/.logs";ExcludeGroup='NoAutoDisable'}
Remove-Item "$PSScriptRoot/.state","$PSScriptRoot/.logs" -Recurse -ErrorAction Ignore
"--- run 1 (baseline)"; & $PSScriptRoot/../Sync-EntraDisabledToAD.ps1 @common
"actions: $($global:Actions -join ', ')"; "state: $(Get-Content $common.StatePath)"
"--- run 2 (WhatIf)"; & $PSScriptRoot/../Sync-EntraDisabledToAD.ps1 @common -WhatIf
"actions: $($global:Actions -join ', ')"; "state: $(Get-Content $common.StatePath)"
"--- run 3 (real)"; & $PSScriptRoot/../Sync-EntraDisabledToAD.ps1 @common -ResetPassword -StampDescription
"actions: $($global:Actions -join ', ')"; "state: $(Get-Content $common.StatePath)"
"alice desc: $(($global:AD|?{$_.SamAccountName -eq 'alice'}).Description)"
