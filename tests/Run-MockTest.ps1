# Runs Sync-EntraDisabledToAD.ps1 against mocked Graph and AD modules (no tenant/domain needed).
$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$PSScriptRoot/mods$([IO.Path]::PathSeparator)$env:PSModulePath"
$script = "$PSScriptRoot/../Sync-EntraDisabledToAD.ps1"
$fail = 0
function Assert($cond, $msg) { if ($cond) { "  PASS $msg" } else { "  FAIL $msg"; $script:fail++ } }
function Reset-Env { $global:Actions=@(); foreach ($u in $global:AD) { $u.Enabled = $true } }
Remove-Item "$PSScriptRoot/.state","$PSScriptRoot/.logs" -Recurse -ErrorAction Ignore
Import-Module ActiveDirectory, Microsoft.Graph.Authentication

$global:Full=@{
 a=[pscustomobject]@{id='a';userPrincipalName='alice@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier='S-1-5-21-1-1001';onPremisesImmutableId=$null;onPremisesUserPrincipalName=$null;employeeId=$null}
 b=[pscustomobject]@{id='b';userPrincipalName='bob@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier=$null;onPremisesImmutableId=$null;onPremisesUserPrincipalName=$null;employeeId=$null}
 g=[pscustomobject]@{id='g';userPrincipalName='bg@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier=$null;onPremisesImmutableId=[Convert]::ToBase64String(([guid]'33333333-3333-3333-3333-333333333333').ToByteArray());onPremisesUserPrincipalName=$null;employeeId=$null}
 n=[pscustomobject]@{id='n';userPrincipalName='ghost@contoso.com';accountEnabled=$false;onPremisesSecurityIdentifier=$null;onPremisesImmutableId=$null;onPremisesUserPrincipalName=$null;employeeId=$null}
}
$common=@{TenantId='t';ClientId='c';CertificateThumbprint='x';LogPath="$PSScriptRoot/.logs";ExcludeGroup='NoAutoDisable'}

"=== Delta mode"
$global:Baseline=@([pscustomobject]@{id='a';accountEnabled=$true},[pscustomobject]@{id='x';accountEnabled=$false})
$global:Round2=@(
 [pscustomobject]@{id='a';accountEnabled=$false},              # alice disabled -> SID match
 [pscustomobject]@{id='b';accountEnabled=$false},              # bob disabled -> UPN fallback
 [pscustomobject]@{id='g';accountEnabled=$false},              # break-glass excluded
 [pscustomobject]@{id='c';displayName='renamed'},              # unrelated change
 [pscustomobject]@{id='d';'@removed'=@{reason='changed'}},     # deleted
 [pscustomobject]@{id='n';accountEnabled=$false})              # no AD match
$d = $common + @{ Source='Delta'; StatePath="$PSScriptRoot/.state/delta.txt" }
Reset-Env
& $script @d | Out-Null
Assert ($global:Actions.Count -eq 0) 'baseline changes nothing'
Assert ((Get-Content $d.StatePath) -eq 'https://graph/delta?token=1') 'baseline saves deltaLink'
& $script @d -WhatIf | Out-Null
Assert ($global:Actions.Count -eq 0) 'WhatIf changes nothing'
Assert ((Get-Content $d.StatePath) -eq 'https://graph/delta?token=1') 'WhatIf does not advance state'
& $script @d -ResetPassword -StampDescription | Out-Null
Assert (($global:Actions -join ',') -eq 'disable:alice,pwreset:alice,pwreset:alice,disable:bob,pwreset:bob,pwreset:bob') 'disables alice (SID) + bob (UPN), skips excluded/unmatched'
Assert ((Get-Content $d.StatePath) -eq 'https://graph/delta?token=2') 'state advanced after paging'

"=== AuditLog mode"
function New-Audit($id, $activity, $result, $app, $userId, $upn, $mods = @()) {
  [pscustomobject]@{ id=$id; activityDisplayName=$activity; result=$result; category='UserManagement'
    activityDateTime=(Get-Date).ToUniversalTime().AddMinutes(-1).ToString('o')
    initiatedBy=[pscustomobject]@{ app=[pscustomobject]@{ appId=$app; displayName="App-$app" }; user=$null }
    targetResources=@([pscustomobject]@{ id=$userId; type='User'; userPrincipalName=$upn; modifiedProperties=$mods }) }
}
$soar = '11111111-aaaa-bbbb-cccc-000000000001'
$global:Audit=@(
 (New-Audit 'e1' 'Disable account' 'failure' $soar 'a' 'alice@contoso.com'),                                     # failed on synced user -> disable
 (New-Audit 'e2' 'Update user' 'success' $soar 'b' 'bob@contoso.com' @([pscustomobject]@{displayName='AccountEnabled';oldValue='[false]';newValue='[true]'})),  # enable -> ignore
 (New-Audit 'e3' 'Disable account' 'success' 'other-app' 'b' 'bob@contoso.com'),                                 # other app -> ignore
 (New-Audit 'e4' 'Update user' 'success' $soar 'b' 'bob@contoso.com' @([pscustomobject]@{displayName='DisplayName';oldValue='x';newValue='y'})),           # unrelated -> ignore
 (New-Audit 'e5' 'Disable account' 'failure' $soar 'g' 'bg@contoso.com'),                                        # excluded group
 (New-Audit 'e6' 'Disable account' 'failure' 'App-other' 'n' 'ghost@contoso.com'))                               # other app by name
$a = $common + @{ Source='AuditLog'; InitiatorApp=$soar; StatePath="$PSScriptRoot/.state/audit.json" }
Reset-Env
& $script @a | Out-Null
Assert ($global:Actions.Count -eq 0) 'baseline changes nothing'
Assert (Test-Path $a.StatePath) 'baseline saves state'
& $script @a | Out-Null
Assert (($global:Actions -join ',') -eq 'disable:alice') 'disables only alice (failed SOAR disable); ignores enable, other apps, unrelated updates, excluded'
$global:AD | Where-Object SamAccountName -eq 'alice' | ForEach-Object { $_.Enabled = $true }; $global:Actions=@()
& $script @a | Out-Null
Assert ($global:Actions.Count -eq 0) 'same events are not re-processed on the next run'
$global:Audit += New-Audit 'e7' 'Update user' 'success' $soar 'b' 'bob@contoso.com' @([pscustomobject]@{displayName='StsRefreshTokensValidFrom';oldValue='';newValue='now'})
& $script @a | Out-Null
Assert (($global:Actions -join ',') -eq 'disable:bob') 'session revocation by SOAR triggers disable'
$x = $common + @{ Source='AuditLog'; StatePath="$PSScriptRoot/.state/x.json" }
$err = $null; try { & $script @x } catch { $err = $_ }
Assert ($err -and "$err" -match 'InitiatorApp') 'AuditLog mode requires -InitiatorApp'

Remove-Item "$PSScriptRoot/.state","$PSScriptRoot/.logs" -Recurse -ErrorAction Ignore
if ($fail) { "$fail test(s) FAILED"; exit 1 } else { 'All tests passed' }
