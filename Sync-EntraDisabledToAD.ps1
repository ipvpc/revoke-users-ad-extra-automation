<#
.SYNOPSIS
    Detects Microsoft Entra ID user accounts that were disabled and disables the
    matching on-premises Active Directory account.

.DESCRIPTION
    Uses the Microsoft Graph users delta query to detect changes to accountEnabled
    since the last run (state is persisted as a deltaLink). For each Entra user that
    is now disabled, the matching AD user is located (by on-prem SID, then
    ImmutableId/objectGUID, then employeeId, then UPN) and:
      - disabled (Disable-ADAccount)
      - optionally has its password reset twice to random values, per
        https://learn.microsoft.com/entra/identity/users/users-revoke-access
      - optionally stamped with an audit description

    Designed to run every few minutes on a domain-joined server as a scheduled task
    (gMSA) or as an Azure Automation runbook on a Hybrid Runbook Worker.

    The first run (no state file) only builds a baseline and does not disable
    anything unless -ProcessExistingDisabled is specified.

.NOTES
    Requires: Microsoft.Graph.Authentication module, ActiveDirectory module (RSAT).
    Graph app registration: application permission User.Read.All (admin consented),
    certificate credential.
    AD rights: delegated "Disable account" / write userAccountControl (and
    "Reset password" if -ResetPassword) on the target OUs.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $TenantId,
    [Parameter(Mandatory)] [string] $ClientId,
    [Parameter(Mandatory)] [string] $CertificateThumbprint,

    [string]   $StatePath = "$env:ProgramData\EntraAdDisableSync\deltaLink.txt",
    [string]   $LogPath   = "$env:ProgramData\EntraAdDisableSync\logs",

    # Only act on AD users under these OUs (distinguished names). Empty = whole domain.
    [string[]] $IncludeSearchBase = @(),
    # AD users that are members (direct) of these groups are never disabled (break-glass, service accounts).
    [string[]] $ExcludeGroup = @(),

    [switch]   $ResetPassword,
    [switch]   $StampDescription,
    [switch]   $ProcessExistingDisabled,
    # Safety valve: abort if a single run would disable more than this many accounts.
    [int]      $MaxDisablesPerRun = 25,
    [string]   $Server
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

#region helpers
function Write-Log {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR','ACTION')][string]$Level = 'INFO')
    $line = '{0:u} [{1}] {2}' -f (Get-Date), $Level, $Message
    Write-Host $line
    if ($LogPath) {
        $file = Join-Path $LogPath ('{0:yyyyMMdd}.log' -f (Get-Date))
        Add-Content -Path $file -Value $line -WhatIf:$false
    }
}

function New-RandomPassword {
    param([int]$Length = 32)
    $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%^&*()-_=+[]{}'
    $bytes = [byte[]]::new($Length)
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $pw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
    # guarantee complexity
    'A' + 'z' + '7' + '!' + $pw
}

function ConvertFrom-ImmutableId {
    param([string]$ImmutableId)
    try { [guid]::new([Convert]::FromBase64String($ImmutableId)) } catch { $null }
}

function Get-AdParams {
    $p = @{}
    if ($Server) { $p.Server = $Server }
    $p
}

function Find-AdUser {
    param($EntraUser)
    $adp = Get-AdParams
    $props = @('Enabled','MemberOf','Description','DistinguishedName','UserPrincipalName','SamAccountName')

    if ($EntraUser.onPremisesSecurityIdentifier) {
        $u = Get-ADUser -Filter "objectSid -eq '$($EntraUser.onPremisesSecurityIdentifier)'" -Properties $props @adp
        if ($u) { return $u }
    }
    if ($EntraUser.onPremisesImmutableId) {
        $guid = ConvertFrom-ImmutableId $EntraUser.onPremisesImmutableId
        if ($guid) {
            # Covers both objectGUID and ms-DS-ConsistencyGuid source anchors
            $u = Get-ADUser -Filter "objectGUID -eq '$guid'" -Properties $props @adp
            if ($u) { return $u }
            $bytes = $guid.ToByteArray()
            $ldap = ($bytes | ForEach-Object { '\{0:x2}' -f $_ }) -join ''
            $u = Get-ADUser -LDAPFilter "(ms-DS-ConsistencyGuid=$ldap)" -Properties $props @adp
            if ($u) { return $u }
        }
    }
    if ($EntraUser.employeeId) {
        $emp = $EntraUser.employeeId -replace "'", "''"
        $u = @(Get-ADUser -Filter "employeeID -eq '$emp'" -Properties $props @adp)
        if ($u.Count -eq 1) { return $u[0] }
        if ($u.Count -gt 1) { Write-Log "Multiple AD users with employeeID '$emp' - skipping employeeId match" 'WARN' }
    }
    foreach ($upn in @($EntraUser.onPremisesUserPrincipalName, $EntraUser.userPrincipalName) | Where-Object { $_ }) {
        $v = $upn -replace "'", "''"
        $u = Get-ADUser -Filter "userPrincipalName -eq '$v'" -Properties $props @adp
        if ($u) { return $u }
    }
    $null
}

function Test-InScope {
    param($AdUser)
    if ($IncludeSearchBase.Count -gt 0) {
        $inOu = $IncludeSearchBase | Where-Object { $AdUser.DistinguishedName -like "*,$_" }
        if (-not $inOu) { return $false }
    }
    foreach ($g in $script:ExcludeGroupDns) {
        if ($AdUser.MemberOf -contains $g) { return $false }
    }
    $true
}
#endregion

#region init
foreach ($d in @((Split-Path $StatePath -Parent), $LogPath)) {
    if ($d -and -not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
Import-Module ActiveDirectory -ErrorAction Stop
Import-Module Microsoft.Graph.Authentication -ErrorAction Stop

$script:ExcludeGroupDns = @(foreach ($g in $ExcludeGroup) { (Get-ADGroup -Identity $g @(Get-AdParams)).DistinguishedName })

# Look in both CurrentUser and LocalMachine stores so a machine certificate works for a gMSA.
$cert = Get-ChildItem "Cert:\CurrentUser\My\$CertificateThumbprint", "Cert:\LocalMachine\My\$CertificateThumbprint" -ErrorAction SilentlyContinue |
    Select-Object -First 1
if ($cert) {
    Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -Certificate $cert -NoWelcome
} else {
    Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome
}
#endregion

#region delta query
$select = 'id,displayName,userPrincipalName,accountEnabled,onPremisesSyncEnabled,onPremisesSecurityIdentifier,onPremisesImmutableId,onPremisesUserPrincipalName,employeeId'
$isBaseline = -not (Test-Path $StatePath)
$uri = if ($isBaseline) {
    Write-Log 'No state file found - performing baseline delta sync.'
    "https://graph.microsoft.com/v1.0/users/delta?`$select=$select"
} else {
    (Get-Content -Path $StatePath -Raw).Trim()
}

$changed = [System.Collections.Generic.List[object]]::new()
$deltaLink = $null
try {
    do {
        $resp = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject
        foreach ($u in $resp.value) { $changed.Add($u) }
        $uri = if ($resp.PSObject.Properties['@odata.nextLink']) { $resp.'@odata.nextLink' } else { $null }
        if ($resp.PSObject.Properties['@odata.deltaLink']) { $deltaLink = $resp.'@odata.deltaLink' }
    } while ($uri)
} catch {
    if (-not $isBaseline -and "$_" -match '410|Gone|syncStateNotFound|resyncRequired') {
        Write-Log 'Delta token expired (410 Gone). Delete the state file to re-baseline.' 'ERROR'
    }
    throw
}
Write-Log ("Delta returned {0} changed user object(s)." -f $changed.Count)
#endregion

#region evaluate
# Delta returns only changed properties; accountEnabled is present only when it changed (or on baseline).
$disabled = @($changed | Where-Object {
    -not $_.PSObject.Properties['@removed'] -and
    $_.PSObject.Properties['accountEnabled'] -and $_.accountEnabled -eq $false
})

if ($isBaseline -and -not $ProcessExistingDisabled) {
    Write-Log ("Baseline complete ({0} currently disabled in Entra, not processed). Saving deltaLink." -f $disabled.Count)
    Set-Content -Path $StatePath -Value $deltaLink
    Disconnect-MgGraph | Out-Null
    return
}

# Delta may return partial objects; fetch full identity attributes for each disabled user.
$targets = foreach ($d in $disabled) {
    Invoke-MgGraphRequest -Method GET -OutputType PSObject `
        -Uri "https://graph.microsoft.com/v1.0/users/$($d.id)?`$select=$select"
}
$targets = @($targets | Where-Object { $_.accountEnabled -eq $false })   # re-check current state

$plan = foreach ($t in $targets) {
    $ad = Find-AdUser $t
    if (-not $ad)            { Write-Log "No AD match for $($t.userPrincipalName) ($($t.id))" 'WARN'; continue }
    if (-not $ad.Enabled)    { Write-Log "AD account $($ad.SamAccountName) already disabled"; continue }
    if (-not (Test-InScope $ad)) { Write-Log "AD account $($ad.SamAccountName) out of scope / excluded - skipping" 'WARN'; continue }
    [pscustomobject]@{ Entra = $t; AD = $ad }
}
$plan = @($plan)

if ($plan.Count -gt $MaxDisablesPerRun) {
    Write-Log ("Refusing to disable {0} accounts (MaxDisablesPerRun={1}). State NOT advanced." -f $plan.Count, $MaxDisablesPerRun) 'ERROR'
    throw 'Safety threshold exceeded.'
}
#endregion

#region act
$failures = 0
foreach ($p in $plan) {
    $sam = $p.AD.SamAccountName
    $upn = $p.Entra.userPrincipalName
    try {
        if ($PSCmdlet.ShouldProcess($p.AD.DistinguishedName, "Disable (Entra user $upn disabled)")) {
            $adp = Get-AdParams
            Disable-ADAccount -Identity $p.AD @adp
            Write-Log "Disabled AD account $sam (Entra: $upn, $($p.Entra.id))" 'ACTION'

            if ($ResetPassword) {
                1..2 | ForEach-Object {
                    $sec = ConvertTo-SecureString -AsPlainText (New-RandomPassword) -Force
                    Set-ADAccountPassword -Identity $p.AD -Reset -NewPassword $sec @adp
                }
                Write-Log "Reset password twice for $sam" 'ACTION'
            }
            if ($StampDescription) {
                $desc = 'Disabled {0:u} by EntraAdDisableSync (Entra account disabled)' -f (Get-Date)
                Set-ADUser -Identity $p.AD -Description $desc @adp
            }
        }
    } catch {
        $failures++
        Write-Log "Failed to process $sam ($upn): $($_.Exception.Message)" 'ERROR'
    }
}
#endregion

# Only advance the state if everything succeeded, so failed users are retried next run.
if ($failures -eq 0 -and -not $WhatIfPreference) {
    Set-Content -Path $StatePath -Value $deltaLink
} elseif ($failures -gt 0) {
    Write-Log "$failures failure(s); state not advanced - changes will be retried next run." 'WARN'
}
Disconnect-MgGraph | Out-Null
if ($failures -gt 0) { throw "$failures account(s) failed." }
