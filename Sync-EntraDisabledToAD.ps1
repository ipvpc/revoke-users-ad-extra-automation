<#
.SYNOPSIS
    Disables the matching on-premises AD account when an Entra ID account is disabled,
    or when a security tool (e.g. Google SecOps SOAR) tries to disable it.

.DESCRIPTION
    Two detection sources (-Source):

    AuditLog (recommended for AD -> Entra synced users)
        Polls the Entra audit log (auditLogs/directoryAudits) for user-management actions
        initiated by the app(s) in -InitiatorApp (your SOAR's app registration). Both
        successful and FAILED attempts count - with one-way AD sync, Entra rejects disabling
        a synced user, but the attempt is still logged. Enable actions are ignored.

    Delta
        Uses the Graph users delta query to detect users whose accountEnabled changed to
        false. Only fires for users that CAN be disabled in Entra (cloud-managed users).

    For each target, the matching AD user is located (on-prem SID, ImmutableId/objectGUID,
    employeeId, UPN) and disabled. Optionally: password reset twice (per
    https://learn.microsoft.com/entra/identity/users/users-revoke-access), an audit note
    in description, and an Entra Connect delta sync so Entra reflects the disable quickly.

    The first run records a baseline and changes nothing unless -ProcessExistingDisabled
    (Delta) or -InitialLookbackMinutes (AuditLog) is used.

.NOTES
    Modules : Microsoft.Graph.Authentication, ActiveDirectory (RSAT)
    Graph   : application permissions User.Read.All (+ AuditLog.Read.All for -Source AuditLog)
    AD      : delegated disable (write userAccountControl), optional Reset Password / write description
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $TenantId,
    [Parameter(Mandatory)] [string] $ClientId,
    [Parameter(Mandatory)] [string] $CertificateThumbprint,

    [ValidateSet('AuditLog','Delta')] [string] $Source = 'AuditLog',

    # AuditLog: app IDs (GUID) or display names of the app(s) whose actions should trigger an AD disable.
    [string[]] $InitiatorApp = @(),
    # AuditLog: audit activities that count as a disable attempt.
    [string[]] $TriggerActivity = @('Disable account', 'Update user'),
    # AuditLog: on the first run, also process events from this many minutes back.
    [int]      $InitialLookbackMinutes = 0,
    # AuditLog: re-read this window each run, because audit events can arrive late.
    [int]      $OverlapMinutes = 30,

    [string]   $StatePath,
    [string]   $LogPath = "$env:ProgramData\EntraAdDisableSync\logs",

    [string[]] $IncludeSearchBase = @(),
    [string[]] $ExcludeGroup = @(),

    [switch]   $ResetPassword,
    [switch]   $StampDescription,
    [switch]   $ProcessExistingDisabled,
    [int]      $MaxDisablesPerRun = 25,
    [string]   $Server,

    # Run Start-ADSyncSyncCycle -PolicyType Delta after disabling. Leave -SyncServer empty if this host runs Entra Connect.
    [switch]   $TriggerDeltaSync,
    [string]   $SyncServer
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $StatePath) {
    $file = if ($Source -eq 'AuditLog') { 'auditState.json' } else { 'deltaLink.txt' }
    $StatePath = Join-Path "$env:ProgramData\EntraAdDisableSync" $file
}
if ($Source -eq 'AuditLog' -and $InitiatorApp.Count -eq 0) {
    throw '-Source AuditLog requires -InitiatorApp (app ID or display name of the SOAR app registration).'
}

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

function Get-Prop { param($Object, [string]$Name) if ($Object -and $Object.PSObject.Properties[$Name]) { $Object.$Name } }

function Invoke-GraphPaged {
    param([string]$Uri)
    $items = [System.Collections.Generic.List[object]]::new()
    $last = $null
    do {
        $resp = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        foreach ($i in @(Get-Prop $resp 'value')) { if ($null -ne $i) { $items.Add($i) } }
        $Uri  = Get-Prop $resp '@odata.nextLink'
        $last = $resp
    } while ($Uri)
    [pscustomobject]@{ Items = $items; DeltaLink = (Get-Prop $last '@odata.deltaLink') }
}

$userSelect = 'id,displayName,userPrincipalName,accountEnabled,onPremisesSyncEnabled,onPremisesSecurityIdentifier,onPremisesImmutableId,onPremisesUserPrincipalName,employeeId'
function Get-EntraUser {
    param([string]$Id)
    try { Invoke-MgGraphRequest -Method GET -OutputType PSObject -Uri "https://graph.microsoft.com/v1.0/users/$Id`?`$select=$userSelect" }
    catch { Write-Log "Could not read Entra user $Id : $($_.Exception.Message)" 'WARN'; $null }
}

function Find-AdUser {
    param($EntraUser)
    $adp = Get-AdParams
    $props = @('Enabled','MemberOf','Description','DistinguishedName','UserPrincipalName','SamAccountName')

    if ($sid = Get-Prop $EntraUser 'onPremisesSecurityIdentifier') {
        $u = Get-ADUser -Filter "objectSid -eq '$sid'" -Properties $props @adp
        if ($u) { return $u }
    }
    if ($imm = Get-Prop $EntraUser 'onPremisesImmutableId') {
        $guid = ConvertFrom-ImmutableId $imm
        if ($guid) {
            $u = Get-ADUser -Filter "objectGUID -eq '$guid'" -Properties $props @adp
            if ($u) { return $u }
            $ldap = ($guid.ToByteArray() | ForEach-Object { '\{0:x2}' -f $_ }) -join ''
            $u = Get-ADUser -LDAPFilter "(ms-DS-ConsistencyGuid=$ldap)" -Properties $props @adp
            if ($u) { return $u }
        }
    }
    if ($empId = Get-Prop $EntraUser 'employeeId') {
        $emp = $empId -replace "'", "''"
        $u = @(Get-ADUser -Filter "employeeID -eq '$emp'" -Properties $props @adp)
        if ($u.Count -eq 1) { return $u[0] }
        if ($u.Count -gt 1) { Write-Log "Multiple AD users with employeeID '$emp' - skipping employeeId match" 'WARN' }
    }
    foreach ($upn in @((Get-Prop $EntraUser 'onPremisesUserPrincipalName'), (Get-Prop $EntraUser 'userPrincipalName')) | Where-Object { $_ }) {
        $v = $upn -replace "'", "''"
        $u = Get-ADUser -Filter "userPrincipalName -eq '$v'" -Properties $props @adp
        if ($u) { return $u }
    }
    $null
}

function Test-InScope {
    param($AdUser)
    if ($IncludeSearchBase.Count -gt 0) {
        if (-not ($IncludeSearchBase | Where-Object { $AdUser.DistinguishedName -like "*,$_" })) { return $false }
    }
    foreach ($g in $script:ExcludeGroupDns) { if ($AdUser.MemberOf -contains $g) { return $false } }
    $true
}

function Test-AuditTrigger {
    # Decide whether one audit event is a disable attempt by the SOAR app.
    param($Event)
    $app = Get-Prop (Get-Prop $Event 'initiatedBy') 'app'
    if (-not $app) { return $false }
    $appMatch = $InitiatorApp | Where-Object { $_ -eq (Get-Prop $app 'appId') -or $_ -eq (Get-Prop $app 'displayName') }
    if (-not $appMatch) { return $false }
    if ($TriggerActivity -notcontains $Event.activityDisplayName) { return $false }

    $user = @($Event.targetResources | Where-Object { (Get-Prop $_ 'type') -eq 'User' }) | Select-Object -First 1
    if (-not $user) { return $false }

    $mods = @(Get-Prop $user 'modifiedProperties')
    $acct = $mods | Where-Object { (Get-Prop $_ 'displayName') -eq 'AccountEnabled' } | Select-Object -First 1
    if ($acct -and "$(Get-Prop $acct 'newValue')" -match 'true') { return $false }   # enable action

    # A successful generic "Update user" only counts when it touched AccountEnabled or revoked sessions.
    if ($Event.activityDisplayName -eq 'Update user' -and $Event.result -eq 'success') {
        $names = $mods | ForEach-Object { Get-Prop $_ 'displayName' }
        if (-not ($names | Where-Object { $_ -in 'AccountEnabled', 'StsRefreshTokensValidFrom' })) { return $false }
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

# Look in both CurrentUser and LocalMachine stores so a machine certificate works for a service account.
$cert = Get-ChildItem "Cert:\CurrentUser\My\$CertificateThumbprint", "Cert:\LocalMachine\My\$CertificateThumbprint" -ErrorAction SilentlyContinue |
    Select-Object -First 1
if ($cert) {
    Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -Certificate $cert -NoWelcome
} else {
    Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome
}
#endregion

#region detect
$isBaseline = -not (Test-Path $StatePath)
$targets    = @()          # Entra user objects to act on
$newState   = $null        # written only if everything succeeds

if ($Source -eq 'Delta') {
    $uri = if ($isBaseline) {
        Write-Log 'No state file found - performing baseline delta sync.'
        "https://graph.microsoft.com/v1.0/users/delta?`$select=$userSelect"
    } else { (Get-Content -Path $StatePath -Raw).Trim() }

    try { $r = Invoke-GraphPaged $uri }
    catch {
        if (-not $isBaseline -and "$_" -match '410|Gone|syncStateNotFound|resyncRequired') {
            Write-Log 'Delta token expired (410 Gone). Delete the state file to re-baseline.' 'ERROR'
        }
        throw
    }
    Write-Log ("Delta returned {0} changed user object(s)." -f $r.Items.Count)
    $newState = $r.DeltaLink

    # Delta returns only changed properties; accountEnabled appears when it changed (or on baseline).
    $disabled = @($r.Items | Where-Object {
        -not $_.PSObject.Properties['@removed'] -and $_.PSObject.Properties['accountEnabled'] -and $_.accountEnabled -eq $false
    })
    if ($isBaseline -and -not $ProcessExistingDisabled) {
        Write-Log ("Baseline complete ({0} currently disabled in Entra, not processed). Saving state." -f $disabled.Count)
        Set-Content -Path $StatePath -Value $newState -WhatIf:$false
        Disconnect-MgGraph | Out-Null
        return
    }
    $targets = @(foreach ($d in $disabled) { Get-EntraUser $d.id }) | Where-Object { $_ -and $_.accountEnabled -eq $false }
}
else {
    $now = (Get-Date).ToUniversalTime()
    if ($isBaseline) {
        $state = [pscustomobject]@{ lastTime = $now.AddMinutes(-$InitialLookbackMinutes).ToString('o'); seen = @() }
        if ($InitialLookbackMinutes -le 0) {
            Write-Log 'No state file found - baseline recorded, starting from now.'
            Set-Content -Path $StatePath -Value ($state | ConvertTo-Json) -WhatIf:$false
            Disconnect-MgGraph | Out-Null
            return
        }
    } else {
        $state = Get-Content -Path $StatePath -Raw | ConvertFrom-Json
    }
    $since = ([datetime]::Parse($state.lastTime, $null, 'RoundtripKind')).AddMinutes(-$OverlapMinutes).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $seen  = [System.Collections.Generic.HashSet[string]]::new([string[]]@($state.seen))

    $filter = "activityDateTime ge $since and category eq 'UserManagement'"
    $r = Invoke-GraphPaged ("https://graph.microsoft.com/v1.0/auditLogs/directoryAudits?`$filter=" + [uri]::EscapeDataString($filter))
    $fresh = @($r.Items | Where-Object { -not $seen.Contains($_.id) })
    $hits  = @($fresh | Where-Object { Test-AuditTrigger $_ })
    Write-Log ("Audit log: {0} new event(s) since {1}, {2} disable attempt(s) by {3}." -f $fresh.Count, $since, $hits.Count, ($InitiatorApp -join ', '))

    foreach ($h in $hits) {
        $u = @($h.targetResources | Where-Object { $_.type -eq 'User' })[0]
        Write-Log ("Trigger: '{0}' ({1}) on {2} at {3}" -f $h.activityDisplayName, $h.result, (Get-Prop $u 'userPrincipalName'), $h.activityDateTime)
    }
    $ids = @($hits | ForEach-Object { @($_.targetResources | Where-Object { $_.type -eq 'User' })[0].id } | Select-Object -Unique)
    $targets = @(foreach ($id in $ids) { Get-EntraUser $id }) | Where-Object { $_ }

    # Keep IDs seen inside the overlap window so late re-reads are not processed twice.
    $cutoff = $now.AddMinutes(-2 * $OverlapMinutes - 60)
    $keep = @($r.Items | Where-Object { ([datetime]$_.activityDateTime).ToUniversalTime() -ge $cutoff } | ForEach-Object { $_.id })
    $newState = [pscustomobject]@{ lastTime = $now.ToString('o'); seen = @($keep) } | ConvertTo-Json
}
$targets = @($targets)
#endregion

#region evaluate
$plan = @(foreach ($t in $targets) {
    $ad = Find-AdUser $t
    if (-not $ad)                { Write-Log "No AD match for $($t.userPrincipalName) ($($t.id))" 'WARN'; continue }
    if (-not $ad.Enabled)        { Write-Log "AD account $($ad.SamAccountName) already disabled"; continue }
    if (-not (Test-InScope $ad)) { Write-Log "AD account $($ad.SamAccountName) out of scope / excluded - skipping" 'WARN'; continue }
    [pscustomobject]@{ Entra = $t; AD = $ad }
})

if ($plan.Count -gt $MaxDisablesPerRun) {
    Write-Log ("Refusing to disable {0} accounts (MaxDisablesPerRun={1}). State NOT advanced." -f $plan.Count, $MaxDisablesPerRun) 'ERROR'
    throw 'Safety threshold exceeded.'
}
#endregion

#region act
$failures = 0
$disabledCount = 0
foreach ($p in $plan) {
    $sam = $p.AD.SamAccountName
    $upn = $p.Entra.userPrincipalName
    try {
        if ($PSCmdlet.ShouldProcess($p.AD.DistinguishedName, "Disable (Entra user $upn, source $Source)")) {
            $adp = Get-AdParams
            Disable-ADAccount -Identity $p.AD @adp
            $disabledCount++
            Write-Log "Disabled AD account $sam (Entra: $upn, $($p.Entra.id))" 'ACTION'

            if ($ResetPassword) {
                1..2 | ForEach-Object {
                    $sec = ConvertTo-SecureString -AsPlainText (New-RandomPassword) -Force
                    Set-ADAccountPassword -Identity $p.AD -Reset -NewPassword $sec @adp
                }
                Write-Log "Reset password twice for $sam" 'ACTION'
            }
            if ($StampDescription) {
                Set-ADUser -Identity $p.AD -Description ('Disabled {0:u} by EntraAdDisableSync ({1})' -f (Get-Date), $Source) @adp
            }
        }
    } catch {
        $failures++
        Write-Log "Failed to process $sam ($upn): $($_.Exception.Message)" 'ERROR'
    }
}

if ($TriggerDeltaSync -and $disabledCount -gt 0) {
    try {
        $sync = { Import-Module ADSync; Start-ADSyncSyncCycle -PolicyType Delta | Out-Null }
        if ($SyncServer) { Invoke-Command -ComputerName $SyncServer -ScriptBlock $sync } else { & $sync }
        Write-Log "Triggered Entra Connect delta sync$(if ($SyncServer) { " on $SyncServer" })" 'ACTION'
    } catch {
        Write-Log "Delta sync trigger failed (accounts are still disabled in AD; next scheduled sync will apply): $($_.Exception.Message)" 'WARN'
    }
}
#endregion

# Only advance the state if everything succeeded, so failed users are retried next run.
if ($failures -eq 0 -and -not $WhatIfPreference) {
    Set-Content -Path $StatePath -Value $newState
} elseif ($failures -gt 0) {
    Write-Log "$failures failure(s); state not advanced - changes will be retried next run." 'WARN'
}
Disconnect-MgGraph | Out-Null
if ($failures -gt 0) { throw "$failures account(s) failed." }
