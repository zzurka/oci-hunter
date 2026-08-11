# OCI hunter

Lovi slobodan **Oracle Cloud Always Free Ampere A1** kapacitet (`VM.Standard.A1.Flex`)
u `eu-frankfurt-1` tako što u petlji pokreće Apply na `calibraq-*` Resource Manager
stack-ovima dok jedan ne prođe. Stack-ovi pokrivaju AD-1/2/3 × {4 OCPU/24 GB, 1 OCPU/6 GB}.

Dva nezavisna lovca rade paralelno:

| | Gde | Ritam | Nezgodno |
|---|---|---|---|
| **GitHub Actions** | `.github/workflows/oci-capacity-hunt.yml` | petlja od 50 min unutar job-a | cron okida neuredno |
| **Task Scheduler** | `local/Hunt-OciCapacity.ps1` | na svakih 5 min, pouzdano | radi samo dok si prijavljen |

Oba pre svakog kruga provere da instanca već ne postoji, pa nema rizika da se
naprave dve i probije kvota od 4 OCPU / 24 GB.

## Zašto petlja unutar job-a, a ne gušći cron

GitHub `schedule` event je best-effort i pod opterećenjem se odbacuje. Mereno na
30 uzastopnih pokretanja ovog repoa (10–11.08.2026, 27,5 h):

```
cron '*/10'  ->  očekivano 165 pokretanja
stvarno      ->  30  (18 %),  prosečan razmak 55 min,  najgori 2 h 02 min
```

`startedAt == createdAt` u svim slučajevima — dakle nije red čekanja, GitHub prosto
ne okida. Nema cron stringa koji to popravlja, pa cron ovde služi samo da **restartuje
petlju** kad prethodno pokretanje istekne. Ritam pravi `while` unutar job-a.

Ranija verzija je uz to probala **jedan** stack po pokretanju
(`GITHUB_RUN_NUMBER % COUNT`), pa je uz 6 stack-ova svaka AD/shape kombinacija
dolazila na red jednom u ~5,5 h. Sada svaki krug prolazi kroz sve stack-ove.

## GitHub Actions

Potrebni repo secrets:

```
OCI_CLI_USER  OCI_CLI_TENANCY  OCI_CLI_FINGERPRINT  OCI_CLI_KEY_CONTENT  OCI_CLI_REGION
```

Podešavanja su `env:` na vrhu workflow-a (`HUNT_MINUTES`, `JOB_WAIT_SECONDS`,
`PASS_PAUSE_SECONDS`, `STACK_PREFIX`).

Kada instanca bude uhvaćena, job **namerno završi sa `exit 1`** — GitHub podrazumevano
šalje mejl samo za neuspešne workflow-e, pa je to najlakše obaveštenje. Zeleno = i dalje
nema kapaciteta; crveno = ili je uspelo, ili je nešto pravo puklo (pogledaj log).

> GitHub gasi scheduled workflow-e posle 60 dana bez aktivnosti u repou.

## Lokalni lovac (Windows)

Jednokratni setup:

```powershell
winget install Oracle.OCI-CLI
oci setup config
```

`oci setup config` pravi `~/.oci/config`; koristi **iste** vrednosti kao GitHub secrets
i pokaži ga na postojeći ključ `~/.oci/oci_api_key.pem`. Provera:

```powershell
oci iam region list --output table
```

Registracija zadatka (PowerShell kao Administrator):

```powershell
cd local
.\Register-Task.ps1
```

Log ide u `%LOCALAPPDATA%\oci-hunter\hunt.log`. Kada instanca bude kreirana, na Desktopu
se pojavi `UHVACENO.txt` i mašina pisne tri puta.

## Kada uspe

1. Ugasi oba lovca:
   ```powershell
   Disable-ScheduledTask -TaskName 'OCI A1 capacity hunt'
   gh workflow disable 'OCI A1 capacity hunt' -R zzurka/oci-hunter
   ```
2. SSH: `ssh -i ~/.ssh/oci_calibraq ubuntu@<PUBLIC_IP>`
