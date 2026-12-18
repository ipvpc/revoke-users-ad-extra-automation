# Entra ID → on-prem AD disable sync

When a security tool (for example Optiv's Google SecOps SOAR auto-response) disables, or tries to disable, a Microsoft Entra ID user, this automation disables the matching on-premises Active Directory account. It can also reset that account's password twice, following Microsoft's [revoke access in a hybrid environment](https://learn.microsoft.com/entra/identity/users/users-revoke-access#revoke-access-for-a-user-in-the-hybrid-environment) guidance, and start an Entra Connect delta sync so Entra shows the user as disabled within minutes.

It runs every few minutes as a scheduled task on a domain-joined Windows server.

---

## Contents
1. [How it works](#how-it-works)
2. [Before you start](#before-you-start)
3. [Installation](#installation)
   - [Step 1 – Prepare the server](#step-1--prepare-the-server)
   - [Step 2 – Create the certificate](#step-2--create-the-certificate)
   - [Step 3 – Create the Entra app registration](#step-3--create-the-entra-app-registration)
   - [Step 3b – Find the SOAR's app ID](#step-3b--find-the-soars-app-id)
   - [Step 4 – Create the svc-EntraADDisable service account](#step-4--create-the-svc-entraaddisable-service-account)
   - [Step 5 – Delegate AD permissions](#step-5--delegate-ad-permissions)
   - [Step 5b – (Optional) Allow svc-EntraADDisable to start a delta sync](#step-5b--optional-allow-svc-entraaddisable-to-start-a-delta-sync)
   - [Step 6 – Copy the scripts and grant folder/key access](#step-6--copy-the-scripts-and-grant-folderkey-access)
4. [Running it](#running-it)
   - [Step 7 – Manual test run](#step-7--manual-test-run)
   - [Step 8 – Schedule it](#step-8--schedule-it)
   - [Step 9 – Verify it is working](#step-9--verify-it-is-working)
5. [Parameters](#parameters)
6. [Operations](#operations)
7. [Troubleshooting](#troubleshooting)
8. [Uninstall](#uninstall)
9. [Tests](#tests)

---

## How it works

### Why the audit log is used
With **one-way AD → Entra sync** (Entra Connect), AD is the source of authority for synced users. When the SOAR tells Entra to disable a synced user, **Entra rejects the change**, so the user stays enabled everywhere. The attempt is still written to the Entra **audit log**, with the SOAR's app registration as the initiator. This automation watches the audit log for those attempts and disables the user where it actually counts: in AD.

### Detection sources (`-Source`)
| Source | Triggers on | Use for |
|---|---|---|
| `AuditLog` *(default)* | Audit events started by the app(s) in `-InitiatorApp`, **successful or failed**: `Disable account`, plus `Update user` events that set `AccountEnabled` to false or revoke sessions (`StsRefreshTokensValidFrom`). Enable actions are ignored. | Synced users acted on by the SOAR. **This is the one to use for this environment.** |
| `Delta` | Any user whose `accountEnabled` changed to `false` (Graph users delta query) | Cloud-only users that someone actually disabled in Entra |

### Each run
1. **AuditLog:** reads `auditLogs/directoryAudits` (category `UserManagement`) from the last run time, re-reading a 30-minute overlap because audit events can arrive late. Event IDs that were already processed are skipped.
   **Delta:** reads `users/delta` from the saved `deltaLink`.
2. Finds the matching AD user by these attributes, in this order:
   1. `onPremisesSecurityIdentifier` → `objectSid` (synced users always have this)
   2. `onPremisesImmutableId` → `objectGUID` or `ms-DS-ConsistencyGuid`
   3. `employeeId` → `employeeID` (used only if exactly one AD user matches)
   4. `onPremisesUserPrincipalName` / `userPrincipalName` → `userPrincipalName`
3. Skips users already disabled in AD, outside the OUs set in `-IncludeSearchBase`, or direct members of an `-ExcludeGroup` group.
4. Runs `Disable-ADAccount`. Optional extras:
   - `-ResetPassword` resets the password twice to random values.
   - `-StampDescription` writes an audit note to the account's description.
   - `-TriggerDeltaSync` runs `Start-ADSyncSyncCycle -PolicyType Delta` on the Entra Connect server.
5. The state file only moves forward when every account succeeded, so failed accounts are retried on the next run.
6. If one run would disable more than `-MaxDisablesPerRun` accounts (default 25), it stops without changing anything.

**The first run records a baseline only and disables nothing**, unless you pass `-InitialLookbackMinutes` (AuditLog) or `-ProcessExistingDisabled` (Delta).

---

## Before you start

| You need | Notes |
|---|---|
| Domain-joined Windows Server 2016 or later | This is where the task runs. It needs to reach a domain controller. |
| Domain Admin, or rights to delegate OU permissions | Steps 4–5 |
| The password you set for `svc-EntraADDisable` | Steps 4 and 8 |
| Entra role: **Application Administrator** or **Cloud Application Administrator**, plus **Privileged Role Administrator** or **Global Administrator** for admin consent | Step 3 |
| Outbound HTTPS from the server to `login.microsoftonline.com` and `graph.microsoft.com` | Allow these through your proxy/firewall |
| A test user that exists in both Entra ID and AD | Step 7 |
| The SOAR's app registration (client) ID, or Optiv's help running a test | Steps 3b and 7 |
| *(optional, for `-TriggerDeltaSync`)* Admin access to the Entra Connect server | Step 5b |

In the examples below, replace these values with your own:

| Placeholder | Example |
|---|---|
| `CONTOSO` / `contoso.com` | your AD domain |
| `SYNCSRV01` | the server that runs the task |
| `svc-EntraADDisable` | dedicated domain service account that runs the task (created in step 4) |
| `OU=Staff,DC=contoso,DC=com` | OU(s) containing the users to manage |
| `<TenantId>` / `<ClientId>` / `<Thumbprint>` | values you collect in steps 2–3 |
| `<SoarAppId>` | the SOAR app registration's Application (client) ID (step 3b) |
| `AADCONNECT01` | your Entra Connect server |

---

## Installation

### Step 1 – Prepare the server
Run these in an **elevated** PowerShell window on `SYNCSRV01`:

```powershell
# PowerShell 7
winget install --id Microsoft.PowerShell --source winget
# (no winget? download the MSI from https://aka.ms/powershell-release?tag=stable)

# Active Directory module (RSAT)
Install-WindowsFeature RSAT-AD-PowerShell
# On Windows 10/11 instead:  Add-WindowsCapability -Online -Name Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0
```

Close the window and open an **elevated PowerShell 7** (`pwsh`) window. Use it for every remaining step.

```powershell
Install-Module Microsoft.Graph.Authentication -Scope AllUsers -Force
Import-Module ActiveDirectory, Microsoft.Graph.Authentication   # should return no errors
```

### Step 2 – Create the certificate
The script signs in to Graph with a certificate instead of a password. Create the certificate in the **machine** store so `svc-EntraADDisable` can use it:

```powershell
$cert = New-SelfSignedCertificate -Subject 'CN=EntraAdDisableSync' `
    -CertStoreLocation Cert:\LocalMachine\My `
    -KeyExportPolicy NonExportable `
    -KeyLength 2048 `
    -Provider 'Microsoft Software Key Storage Provider' `
    -NotAfter (Get-Date).AddYears(2)

$cert.Thumbprint

New-Item -ItemType Directory -Path C:\Temp -Force | Out-Null
Export-Certificate -Cert $cert -FilePath C:\Temp\EntraAdDisableSync.cer
# public key only, for step 3
```

> If your organisation has an internal CA, you can use a CA-issued certificate instead. It must be in `LocalMachine\My` and have a private key.

### Step 3 – Create the Entra app registration
1. Open the [Microsoft Entra admin center](https://entra.microsoft.com) and go to **Entra ID → App registrations → New registration**.
   - Name: `EntraAdDisableSync`
   - Supported account types: *Accounts in this organizational directory only*
   - Click **Register**.
2. On the **Overview** page, copy:
   - **Application (client) ID** → `<ClientId>`
   - **Directory (tenant) ID** → `<TenantId>`
3. Go to **Certificates & secrets → Certificates → Upload certificate** and upload `C:\Temp\EntraAdDisableSync.cer`.
4. Go to **API permissions → Add a permission → Microsoft Graph → Application permissions**, select **User.Read.All** and **AuditLog.Read.All**, and click **Add permissions**.
5. Click **Grant admin consent for <tenant>**. Both permissions should show a green check mark.

The app can only **read** users and audit logs. It can't change anything in Entra ID.

### Step 3b – Find the SOAR's app ID
The script needs to know which app's actions should count. Pick one of these methods:

- **Ask Optiv** for the Application (client) ID of the app registration their Google SecOps Microsoft Entra / Azure AD integration uses.
- **Find it in the audit log:** in the Entra admin center go to **Monitoring & health → Audit logs**, filter by **Activity = Disable account**, and open a recent event the SOAR created. **Initiated by (actor) → App ID** is your `<SoarAppId>`.
- **Find it with PowerShell** (as an admin):
  ```powershell
Get-MgAuditLogDirectoryAudit -Filter "activityDisplayName eq 'Disable account' and initiatedBy/app/displayName eq 'Google SecOps'" -Top 50 |
  Select ActivityDateTime, Result, @{n='App';e={$_.InitiatedBy.App.DisplayName}}, @{n='AppId';e={$_.InitiatedBy.App.AppId}},
         @{n='Target';e={$_.TargetResources[0].UserPrincipalName}} | Format-Table -Auto

  ```

You can pass more than one app to `-InitiatorApp`, using IDs or display names. IDs are safer because display names can be changed.

### Step 4 – Create the svc-EntraADDisable service account
The task runs as a dedicated domain account, `CONTOSO\svc-EntraADDisable`, used for nothing else. Run this as a Domain Admin, or as someone allowed to create users in the target OU:

```powershell
Add-Type -AssemblyName System.Web
$pw = [System.Web.Security.Membership]::GeneratePassword(32, 6)
New-ADUser -Name 'svc-EntraADDisable' -SamAccountName 'svc-EntraADDisable' `
  -UserPrincipalName 'svc-EntraADDisable@contoso.com' `
  -Path 'OU=Service Accounts,DC=contoso,DC=com' `
  -Description 'Disables AD users after Google SecOps Entra response - task EntraAdDisableSync on SYNCSRV01' `
  -AccountPassword (ConvertTo-SecureString $pw -AsPlainText -Force) `
  -Enabled $true -PasswordNeverExpires $true -CannotChangePassword $true `
  -LogonWorkstations 'SYNCSRV01' -KerberosEncryptionType AES128,AES256
$pw   # save this in your password vault now; you need it in step 8
```

- Put it in an OU that Entra Connect **doesn't** sync, so the account never appears in Entra ID.
- Don't add it to any group. Step 5 grants exactly the rights it needs.
- `-LogonWorkstations` limits where the account can log on. If you move the task to another server, update it: `Set-ADUser svc-EntraADDisable -LogonWorkstations 'NEWSERVER'`.
- `-PasswordNeverExpires` stops the task from breaking when the password expires. If your policy requires rotation, use a fine-grained password policy instead, and **re-run step 8 after each rotation**. Windows stores the password with the task; a wrong or expired password stops the task with `0x8007052E` (*logon failure*).

**Logon rights on SYNCSRV01:** in `secpol.msc` (or a GPO that applies to the server), go to **Local Policies → User Rights Assignment** and:
- add `CONTOSO\svc-EntraADDisable` to **Log on as a batch job**;
- add it to **Deny log on locally** and **Deny log on through Remote Desktop Services**.

If these rights are set by Group Policy, change them there instead.

### Step 5 – Delegate AD permissions
Grant `svc-EntraADDisable` only the rights it needs, on each OU you want it to manage. Run this as a Domain Admin:

```powershell
$ou   = 'OU=Staff,DC=contoso,DC=com'
$acct = 'CONTOSO\svc-EntraADDisable'

dsacls $ou /I:S /G "${acct}:RP;;user"                     # read user objects (normally already granted by Authenticated Users)
dsacls $ou /I:S /G "${acct}:WP;userAccountControl;user"   # disable account
dsacls $ou /I:S /G "${acct}:CA;Reset Password;user"       # only if using -ResetPassword
dsacls $ou /I:S /G "${acct}:WP;description;user"          # only if using -StampDescription
```

> **Admin accounts:** members of protected groups (Domain Admins and similar) get their permissions reset by AdminSDHolder, so `svc-EntraADDisable` **can't** disable them. This is intentional. Handle those accounts manually.

### Step 5b – (Optional) Allow svc-EntraADDisable to start a delta sync
Do this only if you plan to use `-TriggerDeltaSync`. Without it, Entra picks up the AD disable on the next scheduled sync (30 min by default). On **AADCONNECT01**:

```powershell
Add-LocalGroupMember -Group ADSyncOperators -Member 'CONTOSO\svc-EntraADDisable'
Add-LocalGroupMember -Group 'Remote Management Users' -Member 'CONTOSO\svc-EntraADDisable'   # only if the task runs on a different server
```
Then pass `-TriggerDeltaSync -SyncServer AADCONNECT01`. If the task runs on the Entra Connect server itself, leave out `-SyncServer`.

### Step 6 – Copy the scripts and grant folder/key access
On SYNCSRV01, from the folder that contains this repo:

```powershell
$dest = "$env:ProgramFiles\EntraAdDisableSync"
New-Item $dest -ItemType Directory -Force | Out-Null
Copy-Item .\Sync-EntraDisabledToAD.ps1, .\Install-ScheduledTask.ps1 $dest
Get-ChildItem $dest | Unblock-File

# State/log folder: svc-EntraADDisable needs Modify access
$data = "$env:ProgramData\EntraAdDisableSync"
New-Item $data -ItemType Directory -Force | Out-Null
icacls $data /grant 'CONTOSO\svc-EntraADDisable:(OI)(CI)M'

# Let svc-EntraADDisable read the certificate private key
$cert = Get-Item "Cert:\LocalMachine\My\<Thumbprint>"
$key  = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
icacls "$env:ProgramData\Microsoft\Crypto\Keys\$($key.Key.UniqueName)" /grant 'CONTOSO\svc-EntraADDisable:R'
```

> GUI alternative for the key: `certlm.msc` → **Personal → Certificates** → right-click **EntraAdDisableSync** → **All Tasks → Manage Private Keys** → add `CONTOSO\svc-EntraADDisable` with **Read**.

---

## Running it

### Step 7 – Manual test run
Run the test as **yourself** (elevated pwsh) and point it at a **test** state folder, so the real state folder stays clean for `svc-EntraADDisable`.

```powershell
cd "$env:ProgramFiles\EntraAdDisableSync"
$p = @{
    TenantId              = '<TenantId>'
    ClientId              = '<ClientId>'
    CertificateThumbprint = '<Thumbprint>'
    InitiatorApp          = '<SoarAppId>'
    StatePath             = 'C:\Temp\EntraAdDisableSync-test\auditState.json'
    LogPath               = 'C:\Temp\EntraAdDisableSync-test\logs'
    IncludeSearchBase     = 'OU=Staff,DC=contoso,DC=com'
}

# a) Look back over the last 7 days in dry-run mode. This shows what the script would have done for recent SOAR actions, without changing anything.
.\Sync-EntraDisabledToAD.ps1 @p -InitialLookbackMinutes 10080 -WhatIf
#    Expected: "Audit log: N new event(s) ... M disable attempt(s) by <SoarAppId>"
#              then "Trigger: 'Disable account' (failure) on user@..." and "What if: ... Disable ..." lines.
#    If M is 0 but you know the SOAR acted, check -InitiatorApp (step 3b).

# b) Start a clean baseline from now
Remove-Item C:\Temp\EntraAdDisableSync-test -Recurse -Force
.\Sync-EntraDisabledToAD.ps1 @p
#    Expected: "No state file found - baseline recorded, starting from now."

# c) Ask Optiv to run the SOAR "disable account" action on your TEST user.
#    Wait about 5 minutes for the audit event to appear, then run for real:
.\Sync-EntraDisabledToAD.ps1 @p -ResetPassword -StampDescription
#    Expected: Trigger: 'Disable account' (failure) on test@contoso.com ...
#              [ACTION] Disabled AD account test ...

# d) Confirm in AD
Get-ADUser <testSamAccountName> -Properties Description | Select-Object Enabled, Description
```

Once this works, re-enable the test user in AD, then delete `C:\Temp\EntraAdDisableSync-test`.

### Step 8 – Schedule it
Register the task to run every 5 minutes as `svc-EntraADDisable`. You'll be prompted for its password:

```powershell
cd "$env:ProgramFiles\EntraAdDisableSync"
.\Install-ScheduledTask.ps1 `
    -ServiceAccount 'CONTOSO\svc-EntraADDisable' `
    -TenantId '<TenantId>' -ClientId '<ClientId>' -CertificateThumbprint '<Thumbprint>' `
    -IntervalMinutes 5 `
    -ExtraArguments "-InitiatorApp '<SoarAppId>' -ResetPassword -StampDescription -IncludeSearchBase 'OU=Staff,DC=contoso,DC=com' -ExcludeGroup 'NoAutoDisable' -TriggerDeltaSync -SyncServer AADCONNECT01"
```

- Leave out `-ResetPassword`, `-StampDescription` or `-TriggerDeltaSync -SyncServer ...` if you don't want them.
- `-ExcludeGroup` must name an existing AD group. Create one, for example `NoAutoDisable`, and add break-glass or service accounts to it.
- **Re-run this command whenever the `svc-EntraADDisable` password changes.**
- The task's first run as `svc-EntraADDisable` creates the production baseline. The task disables accounts starting from the second run.

### Step 9 – Verify it is working
```powershell
Start-ScheduledTask -TaskName EntraAdDisableSync                       # run now instead of waiting
Get-ScheduledTaskInfo -TaskName EntraAdDisableSync | Select LastRunTime, LastTaskResult   # 0 = success
Get-Content "$env:ProgramData\EntraAdDisableSync\logs\$(Get-Date -f yyyyMMdd).log" -Tail 20
```

Then repeat step 7c with the test user and confirm the AD account is disabled within about 10–15 minutes.

---

## Parameters

| Parameter | Default | Description |
|---|---|---|
| `-TenantId` | *(required)* | Directory (tenant) ID |
| `-ClientId` | *(required)* | App registration client ID |
| `-CertificateThumbprint` | *(required)* | Certificate thumbprint. The script looks in `CurrentUser\My`, then `LocalMachine\My`. |
| `-Source` | `AuditLog` | `AuditLog` (SOAR actions, including failed ones on synced users) or `Delta` (users actually disabled in Entra) |
| `-InitiatorApp` | *(required for AuditLog)* | App ID(s) or display name(s) of the SOAR app registration |
| `-TriggerActivity` | `Disable account`, `Update user` | Audit activities that count as a disable attempt |
| `-InitialLookbackMinutes` | 0 | AuditLog first run: also process events from this many minutes back |
| `-OverlapMinutes` | 30 | AuditLog: window re-read on each run to catch late audit events |
| `-TriggerDeltaSync` | off | Run an Entra Connect delta sync after disabling accounts |
| `-SyncServer` | *(local)* | Entra Connect server to run the delta sync on |
| `-StatePath` | `%ProgramData%\EntraAdDisableSync\auditState.json` (AuditLog) or `deltaLink.txt` (Delta) | State file |
| `-LogPath` | `%ProgramData%\EntraAdDisableSync\logs` | Daily log files (`yyyyMMdd.log`) |
| `-IncludeSearchBase` | *(whole domain)* | Only act on users under these OU DNs |
| `-ExcludeGroup` | *(none)* | Never disable direct members of these AD groups |
| `-ResetPassword` | off | Reset the AD password twice to random values |
| `-StampDescription` | off | Write `Disabled <date> by EntraAdDisableSync` to the account's description |
| `-ProcessExistingDisabled` | off | Delta first run: also process users who are **already** disabled in Entra ID |
| `-MaxDisablesPerRun` | 25 | Stop without acting if more than this many accounts would be disabled |
| `-Server` | *(auto)* | Use a specific domain controller |
| `-WhatIf` | | Show what would happen without changing anything or advancing the state file |

---

## Operations
- **Logs:** `%ProgramData%\EntraAdDisableSync\logs\yyyyMMdd.log`. Lines tagged `[ACTION]` are changes the script made.
- **Detection delay:** up to the task interval (5 min) plus the audit log delay (usually a few minutes, but Microsoft doesn't guarantee it). With `-TriggerDeltaSync`, Entra shows the disable within a couple of minutes after that.
- **Re-baseline / skip old events:** delete the state file. The next run starts from now.
- **Re-enabling:** a SOAR "enable" action, or re-enabling a user in Entra ID, does **not** re-enable them in AD. Re-enable AD accounts manually after the incident is closed.
- **Certificate renewal:** before the certificate expires, create a new one (step 2), upload it to the app (step 3.3), grant key access (step 6), and re-run step 8 with the new thumbprint.
- **Change settings:** re-run `Install-ScheduledTask.ps1` with new values. It overwrites the existing task.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `LastTaskResult` is `0x1` with no log file | `svc-EntraADDisable` can't write to `%ProgramData%\EntraAdDisableSync` (step 6), or lacks **Log on as a batch job** (step 4) |
| Task won't start: *"The user name or password is incorrect"* / `0x8007052E` | The `svc-EntraADDisable` password changed or expired, or the account is locked. Re-run step 8 with the current password. |
| `AADSTS700027` / `AADSTS700016` / certificate errors | Wrong thumbprint or client ID, the `.cer` wasn't uploaded to the app, or `svc-EntraADDisable` can't read the private key (step 6) |
| `Authorization_RequestDenied` / `403` from Graph | `User.Read.All` or `AuditLog.Read.All` is missing, or it's a **delegated** permission instead of **application**, or admin consent wasn't granted (step 3). Reading audit logs also needs an Entra ID P1/P2 license in the tenant. |
| `0 disable attempt(s)` even though the SOAR acted | `-InitiatorApp` doesn't match the event's **Initiated by → App ID** (step 3b), or the SOAR uses a different activity. Add it with `-TriggerActivity`. |
| `Delta sync trigger failed` | `svc-EntraADDisable` isn't in `ADSyncOperators` or can't use PowerShell remoting on the sync server (step 5b). The account is still disabled in AD. |
| `No AD match for user@...` | The Entra user has no on-prem SID or immutableId, and its employeeId/UPN doesn't match an AD user. Set `employeeId` or align the UPNs. |
| `Access is denied` on `Disable-ADAccount` | Missing OU delegation (step 5), or the account is protected by AdminSDHolder |
| `Refusing to disable N accounts` | Safety limit reached. Check the Entra audit log for a bulk change. If it's expected, run once by hand with a higher `-MaxDisablesPerRun`. |
| `Delta token expired (410 Gone)` (Delta mode) | The task was down for a long time. Delete `deltaLink.txt` to re-baseline, and review users disabled during the outage by hand. |
| Task was down for a while (AuditLog mode) | Nothing to do. The next run reads everything since the last successful run. Audit logs are kept for 30 days with P1/P2. |

---

## Uninstall
```powershell
Unregister-ScheduledTask -TaskName EntraAdDisableSync -Confirm:$false
Remove-Item "$env:ProgramFiles\EntraAdDisableSync", "$env:ProgramData\EntraAdDisableSync" -Recurse -Force
```
Then remove the step 5 delegations and the batch-logon right from `svc-EntraADDisable`, and delete the `EntraAdDisableSync` app registration in Entra ID and remove its certificate from `LocalMachine\My`.

---

## Tests
These tests use mocked Graph and AD modules, so they need no tenant or domain. They run on any OS with PowerShell 7:

```powershell
pwsh ./tests/Run-MockTest.ps1
```

They cover baseline runs, WhatIf, SID and UPN matching, the exclusion group, users with no AD match, paging, failed SOAR disable attempts, and ignoring enable actions, other apps and unrelated updates. They also check that events aren't processed twice and that session revocations trigger a disable. The last line should be `All tests passed`.
