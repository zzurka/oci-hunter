<#
.SYNOPSIS
    Registruje Hunt-OciCapacity.ps1 kao Windows Task Scheduler zadatak.

.DESCRIPTION
    Pravi zadatak koji se pokrece na svakih -EveryMinutes minuta, neprekidno,
    bez prozora. Radi i kad korisnik nije prijavljen samo ako se zadatak
    registruje sa lozinkom - ovde je namerno S4U (bez lozinke), pa radi kad
    god si prijavljen. To je dovoljno za lov na kapacitet.

    Pokreni iz PowerShell-a kao Administrator.

.PARAMETER EveryMinutes
    Razmak izmedju pokretanja. Podrazumevano 5.

.EXAMPLE
    .\Register-Task.ps1
    .\Register-Task.ps1 -EveryMinutes 3

.EXAMPLE
    # provera i gasenje
    Get-ScheduledTask     -TaskName 'OCI A1 capacity hunt'
    Get-ScheduledTaskInfo -TaskName 'OCI A1 capacity hunt'
    Disable-ScheduledTask -TaskName 'OCI A1 capacity hunt'
#>
[CmdletBinding()]
param(
    [int]    $EveryMinutes = 5,
    [string] $TaskName     = 'OCI A1 capacity hunt'
)

$ErrorActionPreference = 'Stop'

$script = Join-Path $PSScriptRoot 'Hunt-OciCapacity.ps1'
if (-not (Test-Path $script)) { throw "Nije nadjen $script" }

$pwsh = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwsh) { $pwsh = (Get-Command powershell).Source }

$action = New-ScheduledTaskAction -Execute $pwsh `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""

# Startuje 1 min od sada, pa se ponavlja zauvek.
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes $EveryMinutes)

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 20)

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -LogonType S4U -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal `
    -Description 'Pokusava Apply na calibraq-* OCI Resource Manager stack-ovima dok Ampere A1 kapacitet ne postane slobodan.' `
    -Force | Out-Null

Write-Host "Registrovan zadatak '$TaskName' - na svakih $EveryMinutes min."
Write-Host "Log: $env:LOCALAPPDATA\oci-hunter\hunt.log"
Write-Host ""
Write-Host "Gasenje kad instanca bude uhvacena:"
Write-Host "  Disable-ScheduledTask -TaskName '$TaskName'"
