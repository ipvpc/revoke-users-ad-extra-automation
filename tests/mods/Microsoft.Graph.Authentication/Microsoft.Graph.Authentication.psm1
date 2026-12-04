function Connect-MgGraph { param($TenantId,$ClientId,$CertificateThumbprint,$Certificate,[switch]$NoWelcome) }
function Disconnect-MgGraph {}
function Invoke-MgGraphRequest { param($Method,$Uri,$OutputType)
  $global:Calls += $Uri
  if ($Uri -match 'directoryAudits') { return [pscustomobject]@{ value=$global:Audit } }
  if ($Uri -match '/users/delta\?') { return [pscustomobject]@{ value=$global:Baseline; '@odata.deltaLink'='https://graph/delta?token=1' } }
  if ($Uri -match 'token=1') { return [pscustomobject]@{ value=@($global:Round2[0]); '@odata.nextLink'='https://graph/delta?page=2' } }
  if ($Uri -match 'page=2') { return [pscustomobject]@{ value=@($global:Round2 | select -Skip 1); '@odata.deltaLink'='https://graph/delta?token=2' } }
  if ($Uri -match '/users/([^?]+)\?') { return $global:Full[$matches[1]] }
}
