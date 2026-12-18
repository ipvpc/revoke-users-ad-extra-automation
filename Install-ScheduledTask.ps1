<#
.SYNOPSIS
    Registers Sync-EntraDisabledToAD.ps1 as a scheduled task that runs every N minutes
    under a domain service account (e.g. CONTOSO\svc-EntraADDisable).
.DESCRIPTION
    You are prompted for the service account password unless -Credential is given.
    Windows stores it with the task. Re-run this script whenever the account's
    password changes, or the task will fail to start.
    A gMSA (name ending in '$') is also supported and needs no password.
.EXAMPLE
    .\Install-ScheduledTask.ps1 -ServiceAccount 'CONTOSO\svc-EntraADDisable' -TenantId <tid> -ClientId <appid> `
        -CertificateThumbprint <thumb> -IntervalMinutes 5 -ExtraArguments "-InitiatorApp '<SoarAppId>' -ResetPassword"
#>
param(
    [Parameter(Mandatory)] [string] $ServiceAccount,
    [pscredential] $Credential,
    [Parameter(Mandatory)] [string] $TenantId,
    [Parameter(Mandatory)] [string] $ClientId,
    [Parameter(Mandatory)] [string] $CertificateThumbprint,
    [int]    $IntervalMinutes = 5,
    [string] $ScriptPath = "$env:ProgramFiles\EntraAdDisableSync\Sync-EntraDisabledToAD.ps1",
    [string] $ExtraArguments = '',
    [string] $TaskName = 'EntraAdDisableSync'
)
$ErrorActionPreference = 'Stop'

$taskArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" " +
        "-TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint $ExtraArguments"
$pwsh      = (Get-Command pwsh.exe -ErrorAction Stop).Source
$action    = New-ScheduledTaskAction -Execute $pwsh -Argument $taskArgs
$trigger   = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
                -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$settings  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -StartWhenAvailable

if ($ServiceAccount.EndsWith('$')) {
    $principal = New-ScheduledTaskPrincipal -UserId $ServiceAccount -LogonType Password -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force
} else {
    if (-not $Credential) { $Credential = Get-Credential -UserName $ServiceAccount -Message "Password for $ServiceAccount" }
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -RunLevel Limited `
        -User $Credential.UserName -Password $Credential.GetNetworkCredential().Password -Force
}
