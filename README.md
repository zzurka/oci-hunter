# OCI hunter

Lovi slobodan **Oracle Cloud Always Free Ampere A1** kapacitet (`VM.Standard.A1.Flex`)
u `eu-frankfurt-1`. Prolazi u petlji kroz 6 kombinacija — 3 availability domain-a ×
{4 OCPU / 24 GB, 1 OCPU / 6 GB} — dok jedna ne prođe.

Jedan aktivni lovac: **GitHub Actions**. Lokalna PowerShell skripta je ručni alat za
proveru, ne zakazan zadatak — dva paralelna lovca samo udvostručuju API rate.

## Zašto direktan LaunchInstance, a ne Resource Manager

Ranija verzija je pokušavala Apply na `calibraq-*` Resource Manager stack-ovima.
Mereno na pokretanju #147 (2026-08-11, 3 puna kruga, 18 pokušaja):

| ishod | broj | udeo |
|---|---|---|
| stigao do `LaunchInstance` → `Out of host capacity` | 4 | 22 % |
| **429 `TooManyRequests`, nikad ne stigao do Compute API-ja** | **14** | **78 %** |

Resource Manager ima strog per-tenant limit na `create_job`: pusti rafal od ~3 job-a,
pa zaključa na ~15 min. Uz to je OCI CLI na svakom prigušenom pozivu interno ponavljao
**97 s** pre nego što odustane. Efektivno: 8,6 stvarnih pokušaja na sat, uz 78 %
izgubljenog vremena.

Direktan `oci compute instance launch` nema taj sloj — jedan API poziv, `Out of host
capacity` se vrati za ~12 s, bez Terraform init/plan/apply ciklusa. Uz `--no-retry`
nema ni onih 97 s.

> **Posledica:** instanca nastaje **van** Resource Manager state-a. Stari `calibraq-*`
> stack-ovi je više ne opisuju i ne mogu njome da upravljaju.

Druga lekcija ugrađena u kod: greške se **nikad ne gutaju**. Prethodna verzija je slala
stderr u `/dev/null`, pa je 429 izgledao identično kao nedostatak kapaciteta. Sada svaki
ishod ima svoju poruku, a neočekivane greške ispisuju `code` i `message`.

## Zašto petlja unutar job-a, a ne gušći cron

GitHub `schedule` event je best-effort i pod opterećenjem se odbacuje. Mereno na 30
uzastopnih pokretanja (10–11.08.2026, 27,5 h):

```
cron '*/10'  ->  očekivano 165 pokretanja
stvarno      ->  30  (18 %),  prosečan razmak 55 min,  najgori 2 h 02 min
```

`startedAt == createdAt` u svim slučajevima — nije red čekanja, GitHub prosto ne okida.
Zato cron služi samo da **restartuje petlju** kad prethodno pokretanje istekne; ritam
pravi `while` unutar job-a.

## GitHub Actions

Potrebni repo secrets:

```
OCI_CLI_USER  OCI_CLI_TENANCY  OCI_CLI_FINGERPRINT  OCI_CLI_KEY_CONTENT  OCI_CLI_REGION
```

Parametri instance su `env:` na vrhu workflow-a (subnet, image, SSH ključ, AD prefiks,
boot volume) — ništa od toga nije tajna. Ritam se podešava sa `HUNT_MINUTES`,
`TRY_PAUSE_SECONDS`, `PASS_PAUSE_SECONDS`.

Kada instanca bude uhvaćena, job **namerno završi sa `exit 1`** — GitHub podrazumevano
šalje mejl samo za neuspešne workflow-e. Zeleno = i dalje nema kapaciteta; crveno = ili
je uspelo, ili je nešto pravo puklo (pogledaj log).

> GitHub gasi scheduled workflow-e posle 60 dana bez aktivnosti u repou.

## Lokalna provera (Windows)

Jednokratni setup:

```powershell
winget install Oracle.OCI-CLI
oci setup config
```

Na pitanje *„generate a new API Signing RSA key pair?"* odgovori **`n`** i pokaži na
postojeći `~/.oci/oci_api_key.pem` — nov ključ bi tražio upload u konzolu.

```powershell
.\local\Hunt-OciCapacity.ps1 -DryRun   # ispise pozive, nista ne kreira
.\local\Hunt-OciCapacity.ps1           # jedan krug kroz 6 kombinacija, pa izlaz
```

Skripta ispisuje i koliko je sekundi trajao svaki pokušaj — korisno za prepoznavanje
throttlinga (12 s = pravi odgovor o kapacitetu, ~97 s = CLI je ponavljao).

## Kada uspe

1. Ugasi lovca:
   ```bash
   gh workflow disable 'OCI A1 capacity hunt' -R zzurka/oci-hunter
   ```
2. SSH: `ssh -i ~/.ssh/oci_calibraq ubuntu@<PUBLIC_IP>`
