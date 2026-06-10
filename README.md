# ApacheProxy_Zucchetti

Installer non interattivo di un **reverse proxy Apache (AJP)** per esporre su HTTPS
le webapp Zucchetti (AGO / Presenze) servite dai Tomcat di backend.

- TLS tramite **Let's Encrypt** (certbot, rinnovo automatico con reload di Apache).
- Routing **dinamico** webapp → connettore AJP del Tomcat di backend.
- Pensato per LXC/VM Debian, eseguibile in modalità unattended via variabili d'ambiente.

## Uso

```bash
SERVER_NAME=ciancaleoni.poloinformatico.it \
LETSENCRYPT_EMAIL=info@poloinformatico.it \
BACKEND_AJP_HOST=172.30.0.63 \
WEBAPP_ROUTES="HRPORTAL:8009 PagheWEB:8009 HRCOM:8009 CU770WEB:8009 RISORSEUMANE:8009 AGO:8010 AGO_fui:8010" \
DEFAULT_APP=HRPORTAL \
UNATTENDED=1 \
bash install_apache_proxy.sh
```

## Variabili

| Variabile | Obbl. | Descrizione |
|---|---|---|
| `SERVER_NAME` | sì | Nome DNS pubblico (es. `cliente.poloinformatico.it`) |
| `LETSENCRYPT_EMAIL` | sì | Email per Let's Encrypt |
| `BACKEND_AJP_HOST` | sì | IP LAN del Tomcat di backend (default per le route) |
| `WEBAPP_ROUTES` | sì | `APP:porta` separati da spazio; forma estesa `APP:host:porta` per backend diversi. Le porte AJP dei Tomcat Zucchetti sono `8009` (tomcat_a), `8010` (tomcat_b), … |
| `DEFAULT_APP` | no | Webapp di default per il redirect di `/` |
| `AJP_SECRET` | no | Secret AJP se i Tomcat lo richiedono (default: nessuno; i Tomcat Zucchetti usano `secretRequired=false`) |
| `PROXY_TIMEOUT` | no | Timeout proxy in secondi (default 600) |
| `LIMIT_REQUEST_BODY` | no | Byte massimi per upload, `0` = illimitato |
| `TIMEZONE` | no | default `Europe/Rome` |
| `ENABLE_ROOT_SSH_PASSWORD` | no | `1` abilita login root/password (default 1) |

## Note

- **TLS**: il certificato è emesso da Let's Encrypt (HTTP-01 via webroot): la porta 80
  del nome pubblico deve essere raggiungibile da internet e il DNS deve puntare a
  questo host. Se l'host è in cloud dietro Caddy/OPNsense, la terminazione TLS è di
  Caddy.
- **AJP**: il proxy si collega ai connettori AJP dei Tomcat (`address=0.0.0.0`,
  `secretRequired=false`). Si consiglia di limitare via firewall le porte AJP al solo
  IP del proxy.
- **/etc/hosts (apps)**: sul server Tomcat il nome DNS pubblico deve risolvere all'IP
  LAN del proxy (evita il NAT-hairpin); questa voce è gestita dal Migration Tool.
