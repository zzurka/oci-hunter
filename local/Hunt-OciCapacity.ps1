<#
.SYNOPSIS
    Lokalni lovac na Oracle Cloud Always Free A1 kapacitet.

.DESCRIPTION
    Radi isti posao kao GitHub Actions workflow, ali sa lokalne masine preko
    Windows Task Schedulera. Razlog za oba: GitHub odbaci ~80% okidanja gustog
    cron-a, dok Task Scheduler okida pouzdano.

    Jedno pokretanje = jedan krug kroz sve calibraq-* stack-ove, pa izlaz.
    Zakazi ga na svakih 5 minuta (vidi Register-Task.ps1).

    Kada instanca bude kreirana, skripta:
      - napravi UHVACENO.txt na Desktopu,
      - pisne 3 puta,
      - vrati exit code 0 i vise nista ne pokusava (guard na pocetku svakog
        pokretanja vidi da instanca postoji).

.PARAMETER StackPrefix
    Prefiks imena Resource Manager stack-ova. Podrazumevano 'calibraq'.

.PARAMETER Tenancy
    Tenancy OCID. Ako se izostavi, cita se iz ~/.oci/config profila.

.PARAMETER JobWaitSeconds
    Koliko sekundi cekamo ishod jednog apply job-a. Capacity greska stigne za
    ~12s; ako job dotle nije zavrsio, ostavljamo ga i idemo na sledeci stack.

.EXAMPLE
    .\Hunt-OciCapacity.ps1
    .\Hunt-OciCapacity.ps1 -StackPrefix calibraq -JobWaitSeconds 60
#>
[CmdletBinding()]
param(
    [string] $StackPrefix    = 'calibraq',
    [string] $Tenancy,
    # Namerno nije '$OciProfile' - to je PowerShell automatska promenljiva.
    [string] $OciProfile     = 'DEFAULT',
    [int]    $JobWaitSeconds = 90,
    [string] $LogPath        = "$env:LOCALAPPDATA\oci-hunter\hunt.log"
)

$ErrorActionPreference = 'Stop'

# Guta 'append an extra line with OCI_API_KEY' upozorenje na svakom pozivu.
$env:SUPPRESS_LABEL_WARNING = 'True'

# --- log -------------------------------------------------------------------

$logDir = Split-Path -Parent $LogPath
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

function Write-Log {
    param([string] $Message)
    $line = "[{0:yyyy-MM-dd HH:mm:ss}] {1}" -f (Get-Date), $Message
    Write-Host $line
    Add-Content -Path $LogPath -Value $line
}

# --- oci cli ---------------------------------------------------------------

$oci = (Get-Command oci -ErrorAction SilentlyContinue).Source
if (-not $oci) {
    Write-Log "GRESKA: 'oci' CLI nije na PATH-u. Instalacija: https://docs.oracle.com/iaas/Content/API/SDKDocs/cliinstall.htm"
    exit 2
}

# Poziva oci i vraca rasparsiran JSON, ili $null ako je poziv pukao.
# Namerno preko --output json + ConvertFrom-Json umesto --query/--raw-output:
# --query trazi navodnike unutar navodnika, sto PowerShell nepredvidivo prosledjuje.
function Invoke-Oci {
    param([string[]] $OciArgs)
    $raw = (& $oci @OciArgs --output json 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { return $null }
    # PAZI: za praznu listu OCI CLI vrati exit 0 i POTPUNO prazan izlaz, ne '{"data":[]}'.
    # Bez ove grane prazan rezultat bi se citao kao greska i lovac nikad ne bi krenuo.
    if ([string]::IsNullOrWhiteSpace($raw)) { return [pscustomobject]@{ data = @() } }
    try { return $raw | ConvertFrom-Json } catch { return $null }
}

# --- tenancy ---------------------------------------------------------------

if (-not $Tenancy) {
    $cfgPath = Join-Path $HOME '.oci\config'
    if (-not (Test-Path $cfgPath)) {
        Write-Log "GRESKA: nema ~/.oci/config, a -Tenancy nije prosledjen."
        exit 2
    }
    # Nadji 'tenancy=' unutar trazenog [profila].
    $inProfile = $false
    foreach ($line in Get-Content $cfgPath) {
        $t = $line.Trim()
        if ($t -match '^\[(.+)\]$')      { $inProfile = ($Matches[1] -eq $OciProfile); continue }
        if ($inProfile -and $t -match '^tenancy\s*=\s*(\S+)') { $Tenancy = $Matches[1]; break }
    }
    if (-not $Tenancy) {
        Write-Log "GRESKA: nije nadjen 'tenancy' u profilu [$OciProfile] fajla $cfgPath."
        exit 2
    }
}

# --- guard: instanca vec postoji? -----------------------------------------

$instances = Invoke-Oci @('compute', 'instance', 'list', '--compartment-id', $Tenancy, '--all')
if ($null -eq $instances) {
    Write-Log "Ne mogu da izlistam instance (mreza ili kredencijali). Prekidam ovo pokretanje."
    exit 1
}

# '$_ -and' nije suvisno: PowerShell propusta $null kroz pipeline kao JEDAN objekat,
# pa bi bez toga prazan rezultat ispao kao "postoji 1 instanca" i ugasio lov.
$live = @($instances.data | Where-Object { $_ -and $_.'lifecycle-state' -ne 'TERMINATED' })
if ($live.Count -gt 0) {
    $imena = ($live | ForEach-Object { "$($_.'display-name') [$($_.'lifecycle-state')]" }) -join ', '
    Write-Log "Instanca vec postoji ($imena) - nema sta da se lovi."
    exit 0
}

# --- stack-ovi -------------------------------------------------------------

$stacksResp = Invoke-Oci @('resource-manager', 'stack', 'list',
                           '--compartment-id', $Tenancy, '--lifecycle-state', 'ACTIVE', '--all')
if ($null -eq $stacksResp) {
    Write-Log "Ne mogu da izlistam stack-ove. Prekidam ovo pokretanje."
    exit 1
}

$stacks = @($stacksResp.data |
            Where-Object { $_ -and $_.'display-name' -like "$StackPrefix*" } |
            Sort-Object 'display-name')

if ($stacks.Count -eq 0) {
    Write-Log "GRESKA: nema ACTIVE stack-a sa prefiksom '$StackPrefix'."
    exit 2
}

# --- krug kroz sve stack-ove ----------------------------------------------

Write-Log "Krug kroz $($stacks.Count) stack-ova."

foreach ($stack in $stacks) {
    $name = $stack.'display-name'

    $job = Invoke-Oci @('resource-manager', 'job', 'create-apply-job',
                        '--stack-id', $stack.id, '--execution-plan-strategy', 'AUTO_APPROVED')
    if ($null -eq $job -or -not $job.data.id) {
        Write-Log "  ${name}: nije uspelo kreiranje apply job-a (preskacem)"
        continue
    }

    $state  = 'UNKNOWN'
    $waited = 0
    while ($waited -lt $JobWaitSeconds) {
        $j = Invoke-Oci @('resource-manager', 'job', 'get', '--job-id', $job.data.id)
        if ($null -ne $j) { $state = $j.data.'lifecycle-state' }
        if ($state -in @('SUCCEEDED', 'FAILED', 'CANCELED')) { break }
        Start-Sleep -Seconds 10
        $waited += 10
    }

    switch ($state) {
        'SUCCEEDED' {
            Write-Log "USPELO! Instanca je kreirana preko stack-a: $name"

            $marker = Join-Path ([Environment]::GetFolderPath('Desktop')) 'UHVACENO.txt'
            @(
                "Oracle Cloud A1 instanca je uhvacena!"
                ""
                "Stack : $name"
                "Vreme : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
                ""
                "SLEDECI KORAK:"
                "  1. Iskljuci GitHub Actions workflow 'OCI A1 capacity hunt'."
                "  2. Iskljuci Task Scheduler zadatak 'OCI A1 capacity hunt'."
                "     Disable-ScheduledTask -TaskName 'OCI A1 capacity hunt'"
                "  3. SSH: ssh -i `$HOME\.ssh\oci_calibraq ubuntu@<PUBLIC_IP>"
            ) | Set-Content -Path $marker -Encoding UTF8

            3 | ForEach-Object { [console]::beep(880, 400); Start-Sleep -Milliseconds 150 }
            Write-Log "Napisan marker: $marker"
            exit 0
        }
        'FAILED' {
            $logs   = Invoke-Oci @('resource-manager', 'job', 'get-job-logs', '--job-id', $job.data.id)
            $razlog = ($logs.data.message | Where-Object { $_ -match 'capacity|[Ee]rror' } | Select-Object -Last 1)
            if (-not $razlog) { $razlog = 'FAILED' }
            Write-Log "  ${name}: $($razlog.Trim())"
        }
        default {
            # Job jos radi - ne cekamo ga, sledece pokretanje ce svakako probati ponovo.
            Write-Log "  ${name}: jos u toku ($state), ne cekam"
        }
    }
}

Write-Log "Krug zavrsen, nema kapaciteta."
exit 0
