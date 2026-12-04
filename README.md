# Entra ID → on-prem AD disable sync

When a Microsoft Entra ID user is disabled, this automation disables the matching on-premises Active Directory account. It can also reset that account's password twice, following Microsoft's [revoke access in a hybrid environment](https://learn.microsoft.com/entra/identity/users/users-revoke-access#revoke-access-for-a-user-in-the-hybrid-environment) guidance.

It runs every few minutes as a scheduled task on a domain-joined Windows server.

---

## Contents
1. [How it works](#how-it-works)
2. [Before you start](#before-you-start)
3. [Installation](#installation)
   - [Step 1 – Prepare the server](#step-1--prepare-the-server)
   - [Step 2 – Create the certificate](#step-2--create-the-certificate)
   - [Step 3 – Create the Entra app registration](#step-3--create-the-entra-app-registration)
   - [Step 4 – Create the gMSA service account](#step-4--create-the-gmsa-service-account)
   - [Step 5 – Delegate AD permissions](#step-5--delegate-ad-permissions)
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
1. The script calls Microsoft Graph `GET /v1.0/users/delta` and saves the returned `@odata.deltaLink` to a state file. Each later run asks Graph only for users that changed since the previous run.
2. For each changed user with `accountEnabled = false`, it reads the user again to confirm they are still disabled.
3. It finds the matching AD user by these attributes, in this order:
   1. `onPremisesSecurityIdentifier` → `objectSid`
   2. `onPremisesImmutableId` → `objectGUID` or `ms-DS-ConsistencyGuid`
   3. `employeeId` → `employeeID` (used only if exactly one AD user matches)
   4. `onPremisesUserPrincipalName` / `userPrincipalName` → `userPrincipalName`
4. It skips users that are already disabled in AD, outside the OUs set in `-IncludeSearchBase`, or direct members of an `-ExcludeGroup` group.
5. It runs `Disable-ADAccount`. Optional extras:
   - `-ResetPassword` resets the password twice to random values.
   - `-StampDescription` writes an audit note to the account's description.
6. The state file only moves forward when every account succeeded, so failed accounts are retried on the next run.
7. If one run would disable more than `-MaxDisablesPerRun` accounts (default 25), it stops without changing anything.

**The first run records a baseline only and disables nothing**, unless you pass `-ProcessExistingDisabled`.

### Important: which users this applies to
If a user is **synced from AD by Entra Connect or Cloud Sync**, AD is the source of authority. Entra ID won't let you disable that user (Graph rejects the change), so disable them in AD and let the change sync up. This automation is for:
- cloud-managed users (cloud-only accounts, or users whose Source of Authority was moved to the cloud) that still have a linked AD account
- separate cloud and AD accounts for the same person, matched by `employeeId` or UPN

---

## Before you start

| You need | Notes |
|---|---|
| Domain-joined Windows Server 2016 or later | This is where the task runs. It needs to reach a domain controller. |
| Domain Admin, or rights to create a gMSA and delegate OU permissions | Steps 4–5 |
| Entra role: **Application Administrator** or **Cloud Application Administrator**, plus **Privileged Role Administrator** or **Global Administrator** for admin consent | Step 3 |
| Outbound HTTPS from the server to `login.microsoftonline.com` and `graph.microsoft.com` | Allow these through your proxy/firewall |
| A test user that exists in both Entra ID and AD | Step 7 |

In the examples below, replace these values with your own:

| Placeholder | Example |
|---|---|
| `CONTOSO` / `contoso.com` | your AD domain |
| `SYNCSRV01` | the server that runs the task |
| `svc-entrasync` | gMSA name |
| `OU=Staff,DC=contoso,DC=com` | OU(s) containing the users to manage |
| `<TenantId>` / `<ClientId>` / `<Thumbprint>` | values you collect in steps 2–3 |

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
The script signs in to Graph with a certificate instead of a password. Create the certificate in the **machine** store so the gMSA can use it:

```powershell
$cert = New-SelfSignedCertificate -Subject 'CN=EntraAdDisableSync' `
    -CertStoreLocation Cert:\LocalMachine\My `
    -KeyExportPolicy NonExportable -KeySpec Signature -KeyLength 2048 `
    -Provider 'Microsoft Software Key Storage Provider' `
    -NotAfter (Get-Date).AddYears(2)

$cert.Thumbprint                                   # <Thumbprint> - write this down
Export-Certificate -Cert $cert -FilePath C:\Temp\EntraAdDisableSync.cer   # public key only, for step 3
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
4. Go to **API permissions → Add a permission → Microsoft Graph → Application permissions**, select **User.Read.All**, and click **Add permissions**.
5. Click **Grant admin consent for <tenant>**. The status should change to a green check mark.

The app can only **read** users. It can't change anything in Entra ID.

### Step 4 – Create the gMSA service account
A group Managed Service Account (gMSA) has a password that AD rotates automatically. Run this on a machine with the AD module, as a Domain Admin:

```powershell
# One-time per forest: skip if a KDS root key already exists (Get-KdsRootKey)
Add-KdsRootKey -EffectiveTime ((Get-Date).AddHours(-10))   # takes effect immediately in a lab; in production omit -EffectiveTime and wait 10h

New-ADServiceAccount -Name svc-entrasync `
    -DNSHostName svc-entrasync.contoso.com `
    -PrincipalsAllowedToRetrieveManagedPassword 'SYNCSRV01$'
```

Then on **SYNCSRV01**:

```powershell
# A server added to PrincipalsAllowed... may need a reboot (or klist purge -li 0x3e7) before this works
Install-ADServiceAccount -Identity svc-entrasync
Test-ADServiceAccount   -Identity svc-entrasync     # must return True
```

Give the gMSA the **Log on as a batch job** right on SYNCSRV01:
`secpol.msc` → **Local Policies → User Rights Assignment → Log on as a batch job** → add `CONTOSO\svc-entrasync$`.
If this right is set by Group Policy, add the gMSA there instead.

### Step 5 – Delegate AD permissions
Grant the gMSA only the rights it needs, on each OU you want it to manage. Run this as a Domain Admin:

```powershell
$ou   = 'OU=Staff,DC=contoso,DC=com'
$gmsa = 'CONTOSO\svc-entrasync$'

dsacls $ou /I:S /G "${gmsa}:RP;;user"                     # read user objects (normally already granted by Authenticated Users)
dsacls $ou /I:S /G "${gmsa}:WP;userAccountControl;user"   # disable account
dsacls $ou /I:S /G "${gmsa}:CA;Reset Password;user"       # only if using -ResetPassword
dsacls $ou /I:S /G "${gmsa}:WP;description;user"          # only if using -StampDescription
```

> **Admin accounts:** members of protected groups (Domain Admins and similar) get their permissions reset by AdminSDHolder, so the gMSA **can't** disable them. This is intentional. Handle those accounts manually.

### Step 6 – Copy the scripts and grant folder/key access
On SYNCSRV01, from the folder that contains this repo:

```powershell
$dest = "$env:ProgramFiles\EntraAdDisableSync"
New-Item $dest -ItemType Directory -Force | Out-Null
Copy-Item .\Sync-EntraDisabledToAD.ps1, .\Install-ScheduledTask.ps1 $dest
Get-ChildItem $dest | Unblock-File

# State/log folder: the gMSA needs Modify access
$data = "$env:ProgramData\EntraAdDisableSync"
New-Item $data -ItemType Directory -Force | Out-Null
icacls $data /grant 'CONTOSO\svc-entrasync$:(OI)(CI)M'

# Let the gMSA read the certificate private key
$cert = Get-Item "Cert:\LocalMachine\My\<Thumbprint>"
$key  = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
icacls "$env:ProgramData\Microsoft\Crypto\Keys\$($key.Key.UniqueName)" /grant 'CONTOSO\svc-entrasync$:R'
```

> GUI alternative for the key: `certlm.msc` → **Personal → Certificates** → right-click **EntraAdDisableSync** → **All Tasks → Manage Private Keys** → add `svc-entrasync$` with **Read**.

---

## Running it

### Step 7 – Manual test run
Run the test as **yourself** (elevated pwsh) and point it at a **test** state folder, so the real state folder stays clean for the gMSA.

```powershell
cd "$env:ProgramFiles\EntraAdDisableSync"
$p = @{
    TenantId              = '<TenantId>'
    ClientId              = '<ClientId>'
    CertificateThumbprint = '<Thumbprint>'
    StatePath             = 'C:\Temp\EntraAdDisableSync-test\deltaLink.txt'
    LogPath               = 'C:\Temp\EntraAdDisableSync-test\logs'
    IncludeSearchBase     = 'OU=Staff,DC=contoso,DC=com'
}

# a) Baseline: connects to Graph and AD, saves the state file, changes nothing
.\Sync-EntraDisabledToAD.ps1 @p
#    Expected: "Baseline complete (N currently disabled in Entra, not processed). Saving deltaLink."

# b) Disable your TEST user in the Entra admin center (Users → user → Edit properties → uncheck "Account enabled").
#    Wait 1-2 minutes, then run a dry run:
.\Sync-EntraDisabledToAD.ps1 @p -WhatIf
#    Expected: What if: Performing the operation "Disable (Entra user test@contoso.com disabled)" on target "CN=...".

# c) Run it for real
.\Sync-EntraDisabledToAD.ps1 @p -ResetPassword -StampDescription
#    Expected: [ACTION] Disabled AD account test ...

# d) Confirm in AD
Get-ADUser <testSamAccountName> -Properties Description | Select-Object Enabled, Description
```

Once this works, re-enable the test user in both Entra ID and AD, then delete `C:\Temp\EntraAdDisableSync-test`.

### Step 8 – Schedule it
Register the task to run every 5 minutes as the gMSA:

```powershell
cd "$env:ProgramFiles\EntraAdDisableSync"
.\Install-ScheduledTask.ps1 `
    -GmsaAccount 'CONTOSO\svc-entrasync$' `
    -TenantId '<TenantId>' -ClientId '<ClientId>' -CertificateThumbprint '<Thumbprint>' `
    -IntervalMinutes 5 `
    -ExtraArguments "-ResetPassword -StampDescription -IncludeSearchBase 'OU=Staff,DC=contoso,DC=com' -ExcludeGroup 'NoAutoDisable'"
```

- Leave out `-ResetPassword` and `-StampDescription` if you don't want them.
- `-ExcludeGroup` must name an existing AD group. Create one, for example `NoAutoDisable`, and add break-glass or service accounts to it.
- The task's first run as the gMSA creates the production baseline. The task disables accounts starting from the second run.

### Step 9 – Verify it is working
```powershell
Start-ScheduledTask -TaskName EntraAdDisableSync                       # run now instead of waiting
Get-ScheduledTaskInfo -TaskName EntraAdDisableSync | Select LastRunTime, LastTaskResult   # 0 = success
Get-Content "$env:ProgramData\EntraAdDisableSync\logs\$(Get-Date -f yyyyMMdd).log" -Tail 20
```

Then repeat step 7b with the test user and confirm the AD account is disabled within about 5–10 minutes.

---

## Parameters

| Parameter | Default | Description |
|---|---|---|
| `-TenantId` | *(required)* | Directory (tenant) ID |
| `-ClientId` | *(required)* | App registration client ID |
| `-CertificateThumbprint` | *(required)* | Certificate thumbprint. The script looks in `CurrentUser\My`, then `LocalMachine\My`. |
| `-StatePath` | `%ProgramData%\EntraAdDisableSync\deltaLink.txt` | Where the delta token is saved |
| `-LogPath` | `%ProgramData%\EntraAdDisableSync\logs` | Daily log files (`yyyyMMdd.log`) |
| `-IncludeSearchBase` | *(whole domain)* | Only act on users under these OU DNs |
| `-ExcludeGroup` | *(none)* | Never disable direct members of these AD groups |
| `-ResetPassword` | off | Reset the AD password twice to random values |
| `-StampDescription` | off | Write `Disabled <date> by EntraAdDisableSync` to the account's description |
| `-ProcessExistingDisabled` | off | On the first run, also process users who are **already** disabled in Entra ID |
| `-MaxDisablesPerRun` | 25 | Stop without acting if more than this many accounts would be disabled |
| `-Server` | *(auto)* | Use a specific domain controller |
| `-WhatIf` | | Show what would happen without changing anything or advancing the state file |

---

## Operations
- **Logs:** `%ProgramData%\EntraAdDisableSync\logs\yyyyMMdd.log`. Lines tagged `[ACTION]` are changes the script made.
- **Detection delay:** up to the task interval (5 min) plus about 1–5 minutes for Graph to show the change.
- **Re-enabling:** re-enabling a user in Entra ID does **not** re-enable them in AD. Re-enable AD accounts manually.
- **Re-baseline:** delete `%ProgramData%\EntraAdDisableSync\deltaLink.txt`. The next run creates a new baseline.
- **Certificate renewal:** before the certificate expires, create a new one (step 2), upload it to the app (step 3.3), grant key access (step 6), and re-run step 8 with the new thumbprint.
- **Change settings:** re-run `Install-ScheduledTask.ps1` with new values. It overwrites the existing task.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `LastTaskResult` is `0x1` with no log file | The gMSA can't write to `%ProgramData%\EntraAdDisableSync` (step 6), or lacks **Log on as a batch job** (step 4) |
| Task won't start: *"The user name or password is incorrect"* | `Test-ADServiceAccount svc-entrasync` must return `True` on the server (step 4) |
| `AADSTS700027` / `AADSTS700016` / certificate errors | Wrong thumbprint or client ID, the `.cer` wasn't uploaded to the app, or the gMSA can't read the private key (step 6) |
| `Authorization_RequestDenied` / `403` from Graph | `User.Read.All` is missing, or it's a **delegated** permission instead of **application**, or admin consent wasn't granted (step 3) |
| `No AD match for user@...` | The Entra user has no on-prem SID or immutableId, and its employeeId/UPN doesn't match an AD user. Set `employeeId` or align the UPNs. |
| `Access is denied` on `Disable-ADAccount` | Missing OU delegation (step 5), or the account is protected by AdminSDHolder |
| `Refusing to disable N accounts` | Safety limit reached. Check the Entra audit log for a bulk change. If it's expected, run once by hand with a higher `-MaxDisablesPerRun`. |
| `Delta token expired (410 Gone)` | The task was down for a long time. Delete `deltaLink.txt` to re-baseline, then review Entra users disabled during the outage by hand (or run once with `-ProcessExistingDisabled` after deleting the state file). |

---

## Uninstall
```powershell
Unregister-ScheduledTask -TaskName EntraAdDisableSync -Confirm:$false
Remove-Item "$env:ProgramFiles\EntraAdDisableSync", "$env:ProgramData\EntraAdDisableSync" -Recurse -Force
Remove-ADServiceAccount -Identity svc-entrasync      # optional
```
Also delete the `EntraAdDisableSync` app registration in Entra ID and remove its certificate from `LocalMachine\My`.

---

## Tests
These tests use mocked Graph and AD modules, so they need no tenant or domain. They run on any OS with PowerShell 7:

```powershell
pwsh ./tests/Run-MockTest.ps1
```

Expected last lines:
```
actions: disable:alice, pwreset:alice, pwreset:alice, disable:bob, pwreset:bob, pwreset:bob
state: https://graph/delta?token=2
```
