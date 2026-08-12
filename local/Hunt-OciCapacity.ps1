<#
.SYNOPSIS
    Rucni, jednoprolazni test lova na Oracle Cloud Always Free A1 kapacitet.

.DESCRIPTION
    Prodje jednom kroz svih 6 kombinacija (3 AD x {4 OCPU/24 GB, 1 OCPU/6 GB})
    zovuci 'oci compute instance launch' direktno, pa izadje.

    OVO NIJE ZAKAZAN LOVAC. Stalni lov radi GitHub Actions workflow. Dva
    paralelna lovca samo udvostrucuju API rate i rizikuju 429 - a bas to je
    greska zbog koje smo napustili Resource Manager pristup. Ovu skriptu
    koristi za rucnu proveru: da li kredencijali rade, da li su parametri
    ispravni, i sta Oracle tacno vraca.

.PARAMETER DryRun
    Ispise sta bi pozvao i stane. Nista ne kreira.

.EXAMPLE
    .\Hunt-OciCapacity.ps1 -DryRun
    .\Hunt-OciCapacity.ps1
#>
[CmdletBinding()]
param(
    [switch] $DryRun,
    [string] $Tenancy,
    [string] $OciProfile = 'DEFAULT',

    # Provereno protiv naloga 2026-08-12; isto sto koristi i workflow.
    [string] $SubnetId  = 'ocid1.subnet.oc1.eu-frankfurt-1.aaaaaaaazeomp4p3zauioqtu27dvmbzah3tyaa3k3fqpy5oqzfqxmig24xla',
    [string] $ImageId   = 'ocid1.image.oc1.eu-frankfurt-1.aaaaaaaal4itgbo25fulz7jbwyjdk2qc775l4npiqraf44ac62pf4iqfddsa',
    [string] $SshKey    = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ3AoTDNMmZUOQm5rTMCS4Vmyr2w9n6cjwAi258QBoYy calibraq-oci',
    [string] $AdPrefix  = 'lVVh:EU-FRANKFURT-1-AD-',
    [string] $Name      = 'calibraq',
    [int]    $BootGb    = 100
)

$ErrorActionPreference = 'Stop'

# Pandan 'set +e' u workflow-u: neuspeo 'oci launch' je ovde NORMALNO stanje,
# ne greska. Ako je ovo $true (moze se ukljuciti u PS 7.3+ ili u profilu),
# prvi non-zero izlaz native komande digao bi izuzetak i prekinuo krug.
$PSNativeCommandUseErrorActionPreference = $false

$env:SUPPRESS_LABEL_WARNING = 'True'

$oci = (Get-Command oci -ErrorAction SilentlyContinue).Source
if (-not $oci) {
    Write-Host "GRESKA: 'oci' CLI nije na PATH-u.  winget install Oracle.OCI-CLI" -ForegroundColor Red
    exit 2
}

# --- tenancy iz ~/.oci/config ---------------------------------------------

if (-not $Tenancy) {
    $cfgPath = Join-Path $HOME '.oci\config'
    if (-not (Test-Path $cfgPath)) {
        Write-Host "GRESKA: nema ~/.oci/config, a -Tenancy nije prosledjen.  oci setup config" -ForegroundColor Red
        exit 2
    }
    $inProfile = $false
    foreach ($line in Get-Content $cfgPath) {
        $t = $line.Trim()
        if ($t -match '^\[(.+)\]$')      { $inProfile = ($Matches[1] -eq $OciProfile); continue }
        if ($inProfile -and $t -match '^tenancy\s*=\s*(\S+)') { $Tenancy = $Matches[1]; break }
    }
    if (-not $Tenancy) { Write-Host "GRESKA: nema 'tenancy' u profilu [$OciProfile]." -ForegroundColor Red; exit 2 }
}

# --- guard: instanca vec postoji? -----------------------------------------

# PAZI: za praznu listu OCI CLI vrati exit 0 i POTPUNO prazan izlaz, ne
# '{"data":[]}'. Zato se prazan izlaz ovde tretira kao "nema instanci".
$raw = (& $oci compute instance list --compartment-id $Tenancy --all --output json 2>$null) -join "`n"
if ($LASTEXITCODE -ne 0) { Write-Host "GRESKA: ne mogu da izlistam instance." -ForegroundColor Red; exit 1 }

if (-not [string]::IsNullOrWhiteSpace($raw)) {
    # '$_ -and' nije suvisno: PowerShell propusta $null kroz pipeline kao JEDAN
    # objekat, pa bi bez toga prazan rezultat ispao kao "postoji 1 instanca".
    $live = @(($raw | ConvertFrom-Json).data | Where-Object { $_ -and $_.'lifecycle-state' -ne 'TERMINATED' })
    if ($live.Count -gt 0) {
        Write-Host "Instanca vec postoji - nema sta da se lovi:" -ForegroundColor Green
        $live | ForEach-Object { "  $($_.'display-name') [$($_.'lifecycle-state')]  $($_.shape)" }
        exit 0
    }
}

# --- jedan krug ------------------------------------------------------------

# Velike prvo: guard iznad staje cim BILO KOJA instanca postoji, pa mala
# instanca koja prva prodje efektivno zakljucava lov na 1 OCPU.
$kombinacije = @(
    @{ ad = 1; ocpu = 4; mem = 24 }, @{ ad = 2; ocpu = 4; mem = 24 }, @{ ad = 3; ocpu = 4; mem = 24 }
    @{ ad = 1; ocpu = 1; mem = 6  }, @{ ad = 2; ocpu = 1; mem = 6  }, @{ ad = 3; ocpu = 1; mem = 6  }
)

Write-Host "Jedan krug kroz $($kombinacije.Count) kombinacija u eu-frankfurt-1.`n"

foreach ($k in $kombinacije) {
    $oznaka = "AD-$($k.ad) $($k.ocpu)ocpu/$($k.mem)gb"

    $cliArgs = @(
        '--no-retry', 'compute', 'instance', 'launch'
        '--availability-domain',    "$AdPrefix$($k.ad)"
        '--compartment-id',         $Tenancy
        '--display-name',           $Name
        '--shape',                  'VM.Standard.A1.Flex'
        '--shape-config',           ('{{"ocpus":{0},"memoryInGBs":{1}}}' -f $k.ocpu, $k.mem)
        '--image-id',               $ImageId
        '--subnet-id',              $SubnetId
        '--assign-public-ip',       'true'
        '--boot-volume-size-in-gbs', "$BootGb"
        '--metadata',               ('{{"ssh_authorized_keys":"{0}"}}' -f $SshKey)
        '--output',                 'json'
    )

    if ($DryRun) { "  $oznaka  ->  oci $($cliArgs -join ' ')"; continue }

    $sw  = [Diagnostics.Stopwatch]::StartNew()
    $out = (& $oci @cliArgs 2>&1) -join "`n"
    $rc  = $LASTEXITCODE
    $sw.Stop()
    $sec = [int]$sw.Elapsed.TotalSeconds

    if ($rc -eq 0) {
        $d = ($out | ConvertFrom-Json).data
        Write-Host "`nUSPELO! $oznaka" -ForegroundColor Green
        "  ime   : $($d.'display-name')"
        "  stanje: $($d.'lifecycle-state')"
        "  ocid  : $($d.id)"
        Write-Host "`nUgasi GitHub lovca:" -ForegroundColor Yellow
        "  gh workflow disable 'OCI A1 capacity hunt' -R zzurka/oci-hunter"
        exit 0
    }

    # Nikad ne gutaj razlog - zbog toga je 429 dugo izgledao kao nedostatak kapaciteta.
    switch -Regex ($out) {
        'Out of host capacity' { "  {0,-20} nema kapaciteta            ({1} s)" -f $oznaka, $sec }
        'TooManyRequests|429'  { Write-Host ("  {0,-20} RATE LIMIT (429)           ({1} s)" -f $oznaka, $sec) -ForegroundColor Yellow }
        'LimitExceeded'        { Write-Host ("  {0,-20} LimitExceeded - kvota puna ({1} s)" -f $oznaka, $sec) -ForegroundColor Yellow }
        default {
            Write-Host ("  {0,-20} NEOCEKIVANA GRESKA         ({1} s)" -f $oznaka, $sec) -ForegroundColor Red
            ($out -split "`n" | Select-String -Pattern '"(code|message)"' | Select-Object -First 2) |
                ForEach-Object { "      $($_.Line.Trim())" }
        }
    }
}

Write-Host "`nKrug zavrsen - nema kapaciteta. Stalni lov radi GitHub workflow."
exit 0
