<#
.SYNOPSIS
    Registers Sync-EntraDisabledToAD.ps1 as a scheduled task running every N minutes under a gMSA.
.EXAMPLE
    .\Install-ScheduledTask.ps1 -GmsaAccount 'CONTOSO\svc-entrasync$' -TenantId <tid> -ClientId <appid> `
        -CertificateThumbprint <thumb> -IntervalMinutes 5 -ExtraArguments '-ResetPassword -StampDescription'
#>
param(
    [Parameter(Mandatory)] [string] $GmsaAccount,
    [Parameter(Mandatory)] [string] $TenantId,
    [Parameter(Mandatory)] [string] $ClientId,
    [Parameter(Mandatory)] [string] $CertificateThumbprint,
    [int]    $IntervalMinutes = 5,
    [string] $ScriptPath = "$env:ProgramFiles\EntraAdDisableSync\Sync-EntraDisabledToAD.ps1",
    [string] $ExtraArguments = '',
    [string] $TaskName = 'EntraAdDisableSync'
)
$taskArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" " +
        "-TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint $ExtraArguments"
$pwsh = (Get-Command pwsh.exe -ErrorAction Stop).Source
$action    = New-ScheduledTaskAction -Execute $pwsh -Argument $taskArgs
$trigger   = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
                -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$principal = New-ScheduledTaskPrincipal -UserId $GmsaAccount -LogonType Password -RunLevel Limited
$settings  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -StartWhenAvailable
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force
