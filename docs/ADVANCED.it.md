🇮🇹 **Italiano** | 🇬🇧 [English](ADVANCED.md)

# Guida avanzata

Riferimento operativo e personalizzazioni per chi ha già una snapMULTI funzionante. Per l'installazione da zero vedi [INSTALL.it.md](INSTALL.it.md); per la pipeline tecnica che gira tra flash e riavvio vedi [INSTALL-FLOW.it.md](INSTALL-FLOW.it.md); per i fallimenti vedi [TROUBLESHOOTING.it.md](TROUBLESHOOTING.it.md).

Indice:

- [Multi-room — aggiungere altoparlanti](#multi-room--aggiungere-altoparlanti)
- [Libreria musicale in rete (NFS / SMB)](#libreria-musicale-in-rete)
- [Configurazione personalizzata — file `.env`](#configurazione-personalizzata--file-env)
  - [Modificare le impostazioni su un Pi read-only](#modificare-le-impostazioni-su-un-pi-read-only)
  - [Disattivare Tidal Connect](#disattivare-tidal-connect)
  - [Tidal su un server non ARM](#tidal-su-un-server-non-arm)
- [Filesystem read-only](#filesystem-read-only)
- [Deploy senza `prepare-sd`](#deploy-senza-prepare-sd)
- [MPD da riga di comando](#mpd-da-riga-di-comando)
- [Cambiare sorgente via JSON-RPC](#cambiare-sorgente-via-json-rpc)
- [Unit systemd](#unit-systemd)
- [Strategia di aggiornamento](#strategia-di-aggiornamento)
- [Profili risorse](#profili-risorse)
- [Regole firewall](#regole-firewall)
- [Network QoS](#network-qos)

## Multi-room — aggiungere altoparlanti

Per ogni altoparlante aggiuntivo:

1. Flasha una nuova SD con Raspberry Pi Imager
   - Imposta un **hostname unico** (es. `cucina`, `camera`, `giardino`)
   - Stesso user/password del server è comodo ma non obbligatorio
2. Reinserisci → esegui `prepare-sd.sh` → scegli **1) Audio Player**
3. Boot → il Pi speaker scopre il server via mDNS

Il nuovo speaker compare in Snapweb (`http://<server>.local:1780`) entro ~30 secondi dal boot. Raggruppalo con le stanze esistenti via drag-and-drop nella web UI.

> **Linux box come speaker:** qualsiasi macchina Linux sulla LAN può fare da snapclient — `sudo apt install snapclient`, poi `systemctl edit snapclient` e imposta `--host=<server>.local`. Nessun reflash necessario.

## Libreria musicale in rete

Se la tua libreria è su un NAS (Synology, QNAP, server Linux generico, condivisione Windows), il Menu 3 di `prepare-sd.sh` chiede il path della share durante l'installazione. Scegli il protocollo che corrisponde al tuo NAS:

| Protocollo | Quando | Note |
|------------|--------|------|
| NFS | NAS Linux / Synology / QNAP, allow-list per IP | `prepare-sd.sh` scrive una coppia `.mount`/`.automount` systemd; nessuna password |
| SMB / CIFS | Condivisione Windows, Synology / QNAP con username + password | `prepare-sd.sh` scrive temporaneamente le credenziali in `install.conf` sulla partizione FAT32. Al primo boot, `firstboot.sh` le copia in `/etc/snapmulti-smb-credentials` con permessi root-only e poi le rimuove da `install.conf` |
| USB | Disco collegato al Pi | La prima partizione USB con un filesystem viene auto-rilevata al primo boot (`mount-music.sh` scandisce `/dev/sd?1`/`/dev/sd?`) e montata in `/media/usb-music` tramite automount systemd basato sull'UUID — nessuna scelta nel menu |
| Locale | Una cartella sul Pi stesso | `MUSIC_PATH` in `/opt/snapmulti/.env` (default `/media/music`; MPD la vede come `/music`). Usata dalla scelta "I'll set it up later" (Configurare dopo) — copia lì i file, oppure punta `MUSIC_PATH` al tuo disco ([come cambiare le impostazioni](#modificare-le-impostazioni-su-un-pi-read-only)) |

Naming dei path: le share NAS con **spazi** vengono rifiutate all'installazione (Synology di default `Music Share` → rinomina sul NAS in `Music_Share`). Vedi [TROUBLESHOOTING.it.md](TROUBLESHOOTING.it.md) se il mount fallisce silenziosamente dopo l'installazione.

> **Rescan MPD su librerie grandi.** Una prima scansione di 10 k+ brani via NFS può richiedere ore. Esegui `scripts/backup-from-sd.sh` sulla vecchia SD prima di riflashare — estrae `mpd.db` così la nuova installazione carica il database in cache in pochi secondi invece di riscandire (vedi [Strategia di aggiornamento](#strategia-di-aggiornamento)).

### `MPD_START_PERIOD` — librerie grandi e finestra healthcheck dell'install <a id="mpd_start_period"></a>

L'install al primo boot aspetta `max(MPD_START_PERIOD, 180s) + 120s` che MPD apra la porta 6600. `deploy.sh` imposta `MPD_START_PERIOD` solo in base alla sorgente musicale (300 s per NFS / SMB, 30 s altrimenti) e ignora qualsiasi valore in `install.conf`. Una prima scansione a freddo di una libreria di rete molto grande (> ~10 k tracce) può sforare questa finestra: l'install viene allora marcato fallito e la modalità read-only non viene mai attivata, anche se i container salgono più tardi da soli. Sintomo, verifiche e recupero (alzare `MPD_START_PERIOD` in `.env`, cancellare il marker di fallimento, rilanciare `firstboot.sh`) sono in [TROUBLESHOOTING.it.md — Install marcato fallito ma i container girano](TROUBLESHOOTING.it.md#install-marcato-fallito-ma-i-container-girano).

## Configurazione personalizzata — file `.env`

| Path | Cosa controlla |
|------|----------------|
| `/opt/snapmulti/.env` | Server: hostname, sorgente musica, limiti risorse container, override opzionali nomi AirPlay / Spotify / Tidal |
| `/opt/snapclient/.env` | Client: override sound card, latenza, profilo display, hostname del server (per fallback IP statico) |

> **Su un Pi read-only le modifiche si perdono al riavvio successivo.** La modalità read-only è attiva di default dopo un'installazione con `prepare-sd`: tutto il filesystem root, `/opt` compresa, gira in RAM. Solo la directory di lavoro di myMPD, il `server.json` di snapserver e il database di MPD vengono salvati sulla partizione boot e ripristinati al boot ([dettagli](#filesystem-read-only)) — `.env` no. Usa la procedura qui sotto per ogni modifica che vuoi conservare. Anche un reflash scrive un `.env` nuovo, quindi i valori personalizzati vanno riapplicati dopo ogni reflash.

### Modificare le impostazioni su un Pi read-only

1. Disattiva la modalità read-only e riavvia:

   ```bash
   sudo ro-mode disable && sudo reboot
   ```

2. Rientra e fai la modifica:

   ```bash
   sudo nano /opt/snapmulti/.env        # Audio Player: /opt/snapclient/.env
   ```

   Su un Audio Player Pi Zero 2 W non c'è Docker: le sue impostazioni sono la riga `SNAPCLIENT_OPTS` in `/etc/default/snapclient` (per esempio `--soundcard`).

3. Applicala. Usa `up -d`, non `restart` — `restart` non rilegge `.env`. Per un limite di memoria (`*_MEM_LIMIT`) usa `up -d --force-recreate`, che ricrea sempre i container con il nuovo limite:

   ```bash
   cd /opt/snapmulti && sudo docker compose up -d     # Audio Player: cd /opt/snapclient
   ```

   Pi Zero 2 W: `sudo systemctl restart snapclient`.

4. Riattiva la modalità read-only e riavvia:

   ```bash
   sudo ro-mode enable && sudo reboot
   ```

`ro-mode status` mostra lo stato attuale. Se hai disattivato la modalità read-only nel menu avanzato di `prepare-sd`, salta i passi 1 e 4. Se dopo il passo 4 un container si riavvia in loop, vedi [Risoluzione problemi](TROUBLESHOOTING.it.md#loop-di-riavvio-dopo-read-only).

Nomi dei dispositivi per sorgente, per esempio (passo 2):

```bash
AIRPLAY_NAME="Soggiorno AirPlay"
SPOTIFY_NAME="Soggiorno Spotify"
TIDAL_NAME="Soggiorno Tidal"
```

Riferimento inline completo: [`config/snapserver.conf`](../config/snapserver.conf) è la schema autoritativa dei parametri di snapserver.

### Disattivare Tidal Connect

Tidal Connect è attivo di default sulle installazioni Raspberry Pi (ARM). Esegue un binario upstream proprietario e non mantenuto — vedi la [nota sicurezza](USAGE.it.md#nota-sicurezza-tidal-connect). Per disattivarlo, segui [Modificare le impostazioni su un Pi read-only](#modificare-le-impostazioni-su-un-pi-read-only) e nei passi 2–3:

1. In `/opt/snapmulti/.env`, imposta `TIDAL_ENABLED=false` e rimuovi `tidal` dalla riga `COMPOSE_PROFILES=` (lasciala vuota se `tidal` era l'unica voce). Toglierlo solo da `COMPOSE_PROFILES` non basta: `deploy.sh` lo rimette la prossima volta che gira, a meno che non sia impostato `TIDAL_ENABLED=false`.
2. Ferma il container in esecuzione e applica:

   ```bash
   cd /opt/snapmulti
   sudo docker compose rm -sf tidal-connect
   sudo docker compose up -d
   ```

Un reflash riattiva Tidal Connect; ripeti questi passi dopo.

### Tidal su un server non ARM

Il binario di Tidal Connect esiste solo per ARM, quindi un server x86_64 non può eseguire `tidal-connect`. Può farlo al suo posto un Raspberry Pi in LAN, che lo inoltra: il Pi compare nell'app Tidal e il server lo riproduce come la sua normale sorgente **Tidal**, con i metadati del brano.

Serve un Pi 3/4/5 con Raspberry Pi OS **a 64 bit** e Docker (va bene un Audio Player esistente). Invia PCM grezzo 44,1 kHz/16 bit (~1,4 Mbit/s) al server sulla porta TCP 4954 e i metadati sulla 4955.

1. **Server** — segui [Modificare le impostazioni su un Pi read-only](#modificare-le-impostazioni-su-un-pi-read-only) e nei passi 2–3 aggiungi `tidal-relay` a `COMPOSE_PROFILES` in `/opt/snapmulti/.env` (es. `COMPOSE_PROFILES=tidal-relay`), poi `cd /opt/snapmulti && sudo docker compose up -d`. Il relay accetta connessioni solo da indirizzi della LAN; per accettare soltanto il satellite imposta anche `TIDAL_RELAY_ALLOW=<IP del satellite>`.
2. **Pi satellite** — su un nuovo player, scegli **Audio Player** in `prepare-sd` e scrivi il nome host o l'IP del server alla domanda **Tidal satellite**. Il primo avvio installa i due container in `/opt/tidal-satellite`, con l'image set del player (il server deve avere la stessa release), e fa fallire l'installazione se non sono healthy.

   Su un player esistente, con la modalità read-only disattivata (`sudo ro-mode disable && sudo reboot` se è un dispositivo snapMULTI), scarica i file della release e avvia i due container:

   ```bash
   sudo git clone https://github.com/lollonet/snapMULTI.git /opt/tidal-satellite
   cd /opt/tidal-satellite/contrib/tidal-satellite
   sudo cp .env.example .env
   sudo nano .env        # TIDAL_RELAY_SERVER=<IP del server>, IMAGE_TAG = l'IMAGE_TAG del server
   sudo docker compose up -d
   ```

   Poi riattiva la modalità read-only (`sudo ro-mode enable && sudo reboot`). I container ripartono da soli a ogni avvio.
3. Nell'app Tidal, trasmetti a `<hostname del satellite> Tidal` (o `TIDAL_NAME`). In Snapweb, metti le stanze sullo stream **Tidal**.

**Verifica:** `docker logs tidal-relay` sul satellite mostra `audio: connected to <server>:4954`; sul server, `docker logs tidal-relay` mostra `audio sender connected`. Finché il server non è raggiungibile il satellite scarta l'audio (l'app Tidal continua a riprodurre nel silenzio) e ritenta la connessione ogni 2–5 s; un server che sparisce senza chiudere la connessione (corrente staccata, cavo scollegato) viene rilevato in circa 2 s.

Non far girare `tidal-connect` sul server e un satellite contemporaneamente: scriverebbero entrambi sullo stesso stream `Tidal`.

## Filesystem read-only

Dopo che l'installazione si completa, il rootfs viene montato in sola lettura via overlayroot + fuse-overlayfs. Le modifiche a `/etc`, `/opt`, ecc. sopravvivono fino al riavvio, poi vengono cancellate. Per maintenance usa l'helper `ro-mode` (installato in `/usr/local/bin/ro-mode` su ogni dispositivo installato con la modalità read-only attiva, quella di default):

```bash
sudo ro-mode disable && sudo reboot   # scrivibile dal prossimo boot
# fai le modifiche (modifiche a .env, apt install, file di config)
sudo ro-mode enable && sudo reboot    # di nuovo read-only
ro-mode status                        # controlla lo stato attuale
```

Versione passo-passo per le modifiche a `.env`: [Modificare le impostazioni su un Pi read-only](#modificare-le-impostazioni-su-un-pi-read-only).

> **Eccezioni — stato che sopravvive alla pulizia overlayroot:** `snapmulti-state-backup.path` vigila i cambiamenti dello stato myMPD (`/opt/snapmulti/mympd/workdir/state` — la sottodirectory che cambia spesso, in cui myMPD scrive quando l'utente tocca playlist / impostazioni / script). Quando la `.path` unit si attiva, lo script di backup copia l'INTERA directory di lavoro myMPD su `/boot/firmware/snapmulti-backup/` — state + config + smartpls + scripts + pics — non solo la sottodirectory `state/` da cui è stata innescata, così le playlist intelligenti, i temi e gli script personalizzati dall'utente sopravvivono a un reflash. `snapmulti-state-backup.timer` è la rete di sicurezza: gira ogni 5 min e cattura `server.json` di snapserver (l'attivazione event-driven su quel file non è praticabile — snapserver lo riscrive ogni ~3 s per rinfrescare gli heartbeat `lastSeen` dei client). `backup-snapmulti-state.sh` si interrompe su uguaglianza canonica (ordinamento chiavi + rimozione `lastSeen` + sha256) così i tick a vuoto costano zero scritture sulla FAT32. `snapmulti-backup.timer` salva separatamente MPD `mpd.db` al boot e con cadenza giornaliera; non scrive se il database non è cambiato e non sostituisce mai un backup buono con una copia danneggiata. Ad ogni boot, `restore-snapmulti-state` (collegato come `ExecStartPre` di `snapmulti-server.service`) ricopia il backup dello stato e `mpd.db` in `/opt/snapmulti/` prima che i container partano, così dopo un riavvio resta l'ultima libreria scansionata invece di quella del giorno dell'installazione. Un backup di `mpd.db` danneggiato viene saltato e MPD riscansiona. L'approccio bind-mount di `snapmulti-data-persistence.service` di v0.7.9 è stato rimosso in v0.7.9.1 (vedi #527) — era un no-op su overlayroot in modalità tmpfs.

`/boot/firmware/cmdline.txt` è gestito da `scripts/common/cmdline-manager.sh` (aggiunge e rimuove `overlayroot=tmpfs`, i flag del memory cgroup e altri token). Non riscriverlo né riordinarlo a mano. Per aggiungere un flag del kernel usa lo stesso helper, come mostrato per [`ipv6.disable=1`](#ipv6-attivato-per-default).

## Deploy senza `prepare-sd`

Usato per installare su un host Linux esistente (non via flash). Richiede Docker + Docker Compose + git.

```bash
git clone https://github.com/lollonet/snapMULTI.git
cd snapMULTI
sudo bash scripts/deploy.sh        # interattivo: rileva hardware, scrive .env, fa pull delle immagini
```

Su un Raspberry Pi il cui kernel gira senza il cgroup della memoria, `deploy.sh` (e il `setup.sh` del client) lo attiva in `cmdline.txt` e si ferma: riavvia, poi rilancialo. I container creati senza ignorerebbero i loro limiti di memoria. Le SD preparate con `prepare-sd` partono già con il cgroup attivo.

Per controllo manuale completo:

```bash
cp .env.example .env
nano .env                          # come minimo: PUID/PGID, MUSIC_PATH, MUSIC_SOURCE
sudo docker compose up -d
```

Riflasha con l'ultima release per prendere il manifest di release e qualsiasi cambio di set di immagini. Le release di soli script riusano il set di immagini esistente; le release che cambiano container pubblicano un nuovo set di immagini fissato tramite CI.

## MPD da riga di comando

```bash
sudo apt install mpc
mpc -h <server> play | pause | next | volume 50 | status
mpc -h <server> add "Artista/Album"
mpc -h <server> update                # rescan libreria — vedi note sopra per NFS
```

## Cambiare sorgente via JSON-RPC

```bash
# elenca gli stream
curl -s http://<server>:1780/jsonrpc -d \
  '{"id":1,"jsonrpc":"2.0","method":"Server.GetStatus"}' | jq '.result.server.streams[].id'

# cambia la sorgente di un gruppo a Spotify
curl -s http://<server>:1780/jsonrpc -d \
  '{"id":1,"jsonrpc":"2.0","method":"Group.SetStream","params":{"id":"<GROUP_ID>","stream_id":"Spotify"}}'
```

Schema completo: [Snapcast JSON-RPC v2.0.0](https://github.com/badaix/snapcast/blob/master/doc/json_rpc_api/v2_0_0.md).

## Unit systemd

Dopo l'installazione, systemd controlla il ciclo di vita dei container (ADR-005). Docker `restart: unless-stopped` gestisce i crash, systemd gestisce il boot. L'inventario autorevole delle unit (server / client / tutte) sta in [USAGE.it.md](USAGE.it.md#unit-systemd) — ispeziona qualunque unit con `systemctl cat <unit>`. I file di unit sono installati da `firstboot.sh`.

## Strategia di aggiornamento

snapMULTI si aggiorna riflashando la SD ([DEC-003](decisions/DEC-003-reflash-only-updates.md)) — il root read-only rende impraticabile applicare patch in-place. Per sapere se esiste una release più recente apri la pagina `/status`: quando c'è mostra `Update available: <attuale> -> <ultima> (reflash to apply)` (la stessa riga compare nell'output di `device-smoke.sh`).

### Aggiornare con un reflash

Segui i passi in quest'ordine — il passo 1 va fatto **prima** che Imager sovrascriva la vecchia scheda.

1. **Salva lo stato del server dalla vecchia SD** (solo Music Server / Server + Player; un Audio Player non ha niente da salvare). Spegni il Pi (`sudo poweroff`), inserisci la sua SD nel laptop, scarica ed estrai la nuova release e da quella cartella esegui:

   ```bash
   ./scripts/backup-from-sd.sh                    # rileva la SD da solo
   ./scripts/backup-from-sd.sh /Volumes/bootfs    # oppure indica il path della partizione boot
   ```

   Copia tre cose dalla cartella `snapmulti-backup/` della SD nella cartella della release: il database MPD (`mpd.db`, così una libreria grande non viene riscandita), la directory di lavoro di myMPD (playlist, impostazioni, playlist intelligenti) e il `server.json` di snapserver (gruppi di altoparlanti, nomi, volumi). `prepare-sd` li mette sulla nuova scheda al passo 3. `mpd.db` viene riusato solo per librerie NFS / SMB; le librerie USB e locali vengono riscandite.

   **Windows** (non esiste una versione PowerShell di questo script): apri la partizione boot della SD in Esplora file e copia dalla sua cartella `snapmulti-backup\` nella cartella estratta della release, mantenendo gli stessi sotto-percorsi — `mpd\data\mpd.db`, l'intera cartella `mympd\workdir\` e `data\server.json` (quelli che esistono).

2. **Flasha** la scheda con Raspberry Pi Imager e reinserisci le impostazioni di Imager — hostname, username / password, WiFi, SSH. Mantieni lo stesso hostname così altoparlanti e app trovano il dispositivo con lo stesso nome.
3. **Esegui `prepare-sd`** dalla cartella della nuova release e rispondi di nuovo ai menu (ruolo, uscita audio, sorgente musicale e dati del NAS, opzioni avanzate). Nient'altro passa dalla vecchia installazione.
4. **Avvia** e aspetta i soliti ~15-20 min su Pi 4/5.
5. **Riapplica eventuali valori personalizzati di `.env`** (nomi dei dispositivi, disattivazione Tidal, disattivazione toni al boot, …) — la nuova installazione scrive un `.env` nuovo. Vedi [Modificare le impostazioni su un Pi read-only](#modificare-le-impostazioni-su-un-pi-read-only).
6. **Verifica il risultato**: `/status` tutto verde, oppure esegui il test di salute sul dispositivo — `sudo bash /opt/snapmulti/scripts/device-smoke.sh --server` (`--both` per Server + Player); su un Audio Player: `sudo bash /opt/snapclient/scripts/device-smoke.sh --client`. È lo stesso release gate (ADR-005) che `fleet-smoke.sh` esegue su più device. Descrizione completa in [TROUBLESHOOTING.it.md — Prima cosa da fare](TROUBLESHOOTING.it.md#prima-cosa-da-fare--esegui-il-test-di-salute).

### In-place (avanzato, non supportato)

Con la modalità read-only disattivata ([come](#filesystem-read-only)): `cd /opt/snapmulti && sudo docker compose pull && sudo docker compose up -d`. Questo riscarica solo il tag immagine già fissato in `.env` (`IMAGE_TAG`); non aggiorna script, file di config né unit systemd. La deriva di config tra versioni è un tuo problema da risolvere.

## Strategia release e set di immagini fissato

> Razionale architetturale: [ADR-006](adr/ADR-006.release-identity-script-only-patches.md).

snapMULTI separa due concetti di versione, così una release di soli script (CHANGELOG, docs, fix nell'installer) non costringe a ricostruire e ripubblicare le immagini Docker:

- **`SNAPMULTI_RELEASE`** — il tag git della release (es. `v0.8.3`). Quello che `gh release view` mostra.
- **`SNAPMULTI_IMAGE_SET`** — il tag Docker delle immagini a cui la release si aggancia (es. `0.7.7`). Quello che `docker compose pull` scarica.

La maggior parte delle release incrementa entrambi. Una release di soli script incrementa `SNAPMULTI_RELEASE` e mantiene `SNAPMULTI_IMAGE_SET` all'ultimo valore pubblicato. La fonte di verità è `release-manifest.json` alla radice del repo, copiato sulla SD da `prepare-sd.sh`.

### Catena di precedenza

Da v0.7.8.10 (consolidamento SSOT), `install.conf` non porta più l'identità della release — `release-manifest.json` sulla SD è l'unica fonte. `IMAGE_TAG` resta in `install.conf` come unico override operatore legittimo.

- **`SNAPMULTI_RELEASE`** = `manifest snapmulti_release` > `""`
- **`SNAPMULTI_IMAGE_SET`** = `manifest image_set` > `""`
- **`IMAGE_TAG`** (tag Docker effettivamente caricato) = `install.conf IMAGE_TAG` (override operatore — `dev`, un tag specifico) > `manifest image_set` > `latest`

Implementata una sola volta in `scripts/common/release-manifest.sh::derive_image_tag()` e consumata da `firstboot.sh`, `deploy.sh`, e dal `setup.sh` del client.

### Tabella di compatibilità

| install.conf | manifest | `IMAGE_TAG` risultante |
|--------------|----------|------------------------|
| solo `IMAGE_TAG=0.7.4` | — | `0.7.4` (SD legacy da v0.7.4) |
| solo `IMAGE_TAG=latest` | — | `latest` (default legacy) |
| vuoto | assente | `latest` |
| vuoto | `image_set=0.7.7` | `0.7.7` |
| `IMAGE_TAG=dev` | `image_set=0.7.7` | `dev` (override operatore vince) |

Riprodotta in `tests/test_firstboot_image_tag_derivation.sh`.

### Tagliare una release di soli script

1. Modifica `release-manifest.json`:
   - Incrementa `snapmulti_release` al nuovo tag (es. `v0.7.8`)
   - Mantieni `image_set` all'ultimo valore pubblicato (es. `0.7.7`)
   - Imposta `requires_image_rebuild` a `false`
2. Aggiorna `CHANGELOG.md` `[Unreleased]` → nuovo header di versione.
3. Apri una PR, supera la CI e il [controllo di rilascio su dispositivo reale](adr/ADR-005.reflash-systemd-robustness.md#release-gate), integra la PR e crea il tag sul commit verificato (`git tag v0.7.8 && git push origin v0.7.8`).
4. Il gate di `build-push.yml` legge il manifest, vede `requires_image_rebuild=false`, verifica che tutte e 5 le immagini di produzione esistano su Docker Hub al tag `:0.7.7`, e **salta la matrice di build**. Dopo il successo del gate, pubblica la GitHub Release per quel tag con le note di rilascio: questo workflow non la crea automaticamente. Gli utenti eseguono il reflash dalla release per ricevere gli script aggiornati, riutilizzando lo stesso set di immagini.

### Tagliare una release che cambia i container

1. Modifica `release-manifest.json`:
   - Incrementa `snapmulti_release` al nuovo tag (es. `v0.8.0`)
   - Incrementa `image_set` a corrispondere (es. `0.8.0`)
   - Imposta `requires_image_rebuild` a `true`
2. Aggiorna `CHANGELOG.md`, apri PR, fai merge, fai tag.
3. Il gate vede `requires_image_rebuild=true` e fa girare la matrice completa, pubblicando le immagini `:0.8.0` su Docker Hub.

### Override d'emergenza — `force_rebuild`

Se il set di immagini pubblicato su Docker Hub è mancante o corrotto (CVE di sicurezza in un'immagine base, cancellazione accidentale di un tag, incidente su GitHub Container Registry), lancia `build-push.yml` a mano con `force_rebuild=true`:

```text
GitHub → Actions → Build and Push Images → Run workflow
  force_rebuild: ☑ true
```

Il gate bypassa sia `requires_image_rebuild=false` sia il check di esistenza su Docker Hub; la matrice gira e ripubblica l'`image_set` che il manifest dichiara (NON il tag appena tagliato). Lancialo dal tag della release per ricostruire esattamente il codice rilasciato; un lancio da un branch pubblica `<image_set>` più `:manual`, mai `:latest`.

### Ispezionare l'identità della release live

Dopo deploy / reflash:

- Riga info del test di salute: `device-smoke.sh` → sezione `System` → `Release v0.8.3 (images 0.7.7)`
- Pacchetto diagnostico: `scripts/diagnostic.sh` produce `meta.txt` con `snapmulti_release=...` e `snapmulti_image_set=...`; il pacchetto include anche il `release-manifest.json` (scrubbato) dalla partizione di boot.
- `.env` del server: `grep ^SNAPMULTI_ /opt/snapmulti/.env`
- `.env` del client: `grep ^SNAPMULTI_ /opt/snapclient/.env`

## Profili risorse

`deploy.sh` (server) e `setup.sh` (client) rilevano automaticamente l'hardware e applicano uno dei tre profili — **minimal**, **standard** o **performance**. I limiti possono essere sovrascritti in `.env` ([come](#modificare-le-impostazioni-su-un-pi-read-only)).

### Selezione del profilo

Il profilo segue la RAM installata, non il nome della scheda:

| Profilo | Hardware tipico |
|---------|-----------------|
| minimal | Pi 3, Pi Zero 2 W, Pi 4 / Pi 5 1 GB |
| standard | Pi 4 / Pi 5 2 GB |
| performance | Pi 4 / Pi 5 da 4 GB in su |

Altri host: sotto 2 GB minimal; performance da 8 GB sul server, da 4 GB su un player; standard nel mezzo. Rilanciare `deploy.sh` riscrive il blocco del profilo in `.env` quando i valori differiscono (ogni modifica è registrata nel log): una modifica dentro quel blocco viene annullata, un override messo dopo il blocco prevale.

### Limiti memoria server

| Servizio | minimal | standard | performance |
|----------|---------|----------|-------------|
| snapserver | 128M | 192M | 256M |
| shairport-sync | 48M | 64M | 96M |
| librespot | 96M | 256M | 256M |
| mpd | 128M | 384M | 384M |
| mympd | 32M | 64M | 256M |
| metadata | 96M | 128M | 128M |
| tidal-connect | 64M | 96M | 128M |
| **Totale** | **592M** | **1.184M** | **1.504M** |

### Limiti memoria client

| Servizio | minimal | standard | performance |
|----------|---------|----------|-------------|
| snapclient | 64M | 64M | 96M |
| audio-visualizer | 128M | 128M | 192M |
| fb-display | 192M | 256M | 384M |
| **Totale** | **384M** | **448M** | **672M** |

Il footprint di fb-display scala con la risoluzione — 4K è notevolmente più pesante del 1080p. I client headless (senza display) eseguono solo `snapclient` e restano leggeri.

### Matrice compatibilità hardware

Si assume ~200 MB di overhead SO + Docker: % RAM = limiti ÷ (RAM − 200 MB). Le percentuali rappresentano i *limiti massimi*, non l'utilizzo effettivo.

**Solo server** (tutti i servizi, incluso Tidal su ARM):

| Hardware | RAM | Profilo | Limiti | % RAM | Stato |
|----------|-----|---------|--------|-------|-------|
| Pi Zero 2 W | 512M | minimal | 592M | 190% | **Non supportato** |
| Pi 3 1 GB | 1024M | minimal | 592M | 72% | Stretto — funziona, niente margine per picchi |
| Pi 4 / Pi 5 2 GB | 2048M | standard | 1.184M | 64% | OK |
| Pi 4 / Pi 5 4 GB | 4096M | performance | 1.504M | 39% | OK |
| Pi 4 / Pi 5 8 GB | 8192M | performance | 1.504M | 19% | OK |

**Client con display:**

| Hardware | RAM | Profilo | Limiti | % RAM | Stato |
|----------|-----|---------|--------|-------|-------|
| Pi Zero 2 W | 512M | minimal | 384M | 123% | **Non supportato** |
| Pi 3 1 GB | 1024M | minimal | 384M | 47% | OK |
| Pi 4 / Pi 5 2 GB | 2048M | standard | 448M | 24% | OK |
| Pi 4 / Pi 5 4 GB+ | 4096M+ | performance | 672M | ≤ 17% | OK |

**Client headless** (solo snapclient):

| Hardware | RAM | Profilo | Limiti | Stato |
|----------|-----|---------|--------|-------|
| Pi Zero 2 W | 512M | minimal | 64M | OK |
| Pi 3 1 GB | 1024M | minimal | 64M | OK |
| Qualsiasi 2 GB+ | 2 GB+ | standard+ | 64–96M | OK |

**Modalità entrambi** (server + client con display sullo stesso Pi):

| Hardware | RAM | Profilo | Server | Client | Totale | % RAM | Stato |
|----------|-----|---------|--------|--------|--------|-------|-------|
| Pi Zero 2 W | 512M | minimal | 592M | 384M | 976M | 313% | **Non supportato** |
| Pi 3 1 GB | 1024M | minimal | 592M | 384M | 976M | 118% | **Non supportato** |
| Pi 4 / Pi 5 2 GB | 2048M | standard | 1.184M | 448M | 1.632M | 88% | Stretto — funziona, margine limitato |
| Pi 4 / Pi 5 4 GB+ | 4096M+ | performance | 1.504M | 672M | 2.176M | ≤ 56% | OK |

**Modalità entrambi** (server + client headless sullo stesso Pi):

| Hardware | RAM | Profilo | Server | Client | Totale | % RAM | Stato |
|----------|-----|---------|--------|--------|--------|-------|-------|
| Pi Zero 2 W | 512M | minimal | 592M | 64M | 656M | 210% | **Non supportato** |
| Pi 3 1 GB | 1024M | minimal | 592M | 64M | 656M | 80% | Stretto — funziona, margine limitato |
| Pi 4 / Pi 5 2 GB | 2048M | standard | 1.184M | 64M | 1.248M | 68% | OK |
| Pi 4 / Pi 5 4 GB+ | 4096M+ | performance | 1.504M | 96M | 1.600M | ≤ 41% | OK |

> I servizi raramente raggiungono i loro limiti simultaneamente — i limiti esistono per impedire ai processi fuori controllo di esaurire le risorse del sistema, quindi un tetto sopra ~80% della RAM è un caso peggiore, non l'utilizzo atteso.

## Regole firewall

Se l'host usa `ufw` o equivalente, apri queste porte sul **server** (direzione e scopo di ogni porta sono definiti in [USAGE.it.md — Porte](USAGE.it.md#porte)):

```bash
# Snapcast core
sudo ufw allow 1704/tcp   # Streaming audio
sudo ufw allow 1705/tcp   # Controllo JSON-RPC
sudo ufw allow 1780/tcp   # API HTTP + Snapweb UI

# Sorgenti audio
sudo ufw allow 4953/tcp   # Ingresso audio TCP (ffmpeg / Android streaming)
sudo ufw allow 5000/tcp   # AirPlay (shairport-sync RTSP)
sudo ufw allow 5858/tcp   # Copertine AirPlay (meta_shairport in snapserver)
sudo ufw allow 2019/tcp   # Tidal Connect discovery (solo ARM)
# sudo ufw allow 4954:4955/tcp   # Relay del satellite Tidal (solo con il profilo tidal-relay)
# Spotify Connect usa una porta TCP casuale per il discovery zeroconf —
# consenti il range effimero o usa connection tracking:
# sudo ufw allow proto tcp from 192.168.0.0/16 to any port 30000:65535

# Libreria musicale
sudo ufw allow 6600/tcp   # Protocollo MPD
sudo ufw allow 8000/tcp   # Stream HTTP MPD
sudo ufw allow 8180/tcp   # Interfaccia web myMPD

# Metadata
sudo ufw allow 8082/tcp   # Servizio metadata (WebSocket)
sudo ufw allow 8083/tcp   # Servizio metadata (HTTP / copertine)

# Discovery
sudo ufw allow 5353/udp   # mDNS (Avahi / Bonjour)
```

Tabella completa delle porte (con direzione e scopo): [USAGE.it.md — Porte](USAGE.it.md#porte).

## IPv6 attivato per default

snapMULTI abilita IPv6 a livello kernel per default (ADR-008 supersede l'ADR-007 originale che lo disabilitava). Le race originali dual-stack mDNS sono chiuse dalle difese software (Avahi `use-ipv6=no`, pin IPv4 SRV di snapclient via `discover-server.sh`, filtro IPv4 di fb-display in zeroconf, `boot-tune.sh` single-publish su host dual-iface), quindi il kill-switch a kernel era ridondante. Il binary proprietario di Tidal Connect richiede `socket(AF_INET6)` per il suo WebSocket listen — lasciare IPv6 attivo significa che funziona out-of-box.

Operatori con un motivo concreto per disabilitare IPv6 a kernel (rete legacy, router advertisement bacati, ecc.) possono rientrare nel comportamento ADR-007 impostando `DISABLE_IPV6=true` prima di preparare la SD:

```bash
DISABLE_IPV6=true ./scripts/prepare-sd.sh /Volumes/bootfs
```

```powershell
$env:DISABLE_IPV6='true'; .\scripts\prepare-sd.ps1 -Boot E:\
```

Per disabilitare IPv6 su un device già installato senza reflash, aggiungi il token con lo stesso helper usato da `prepare-sd` (`cmdline.txt` deve restare su una sola riga; ci pensa l'helper). La partizione boot è fuori dall'overlay read-only, quindi non serve il toggle `ro-mode`:

```bash
sudo mount -o remount,rw /boot/firmware
sudo bash -c '. /opt/snapmulti/scripts/common/cmdline-manager.sh && cmdline_add_token ipv6.disable=1'
# Audio Player: usa /opt/snapclient/scripts/common/cmdline-manager.sh
sudo mount -o remount,ro /boot/firmware
sudo reboot
```

Per annullare, esegui gli stessi comandi con `cmdline_remove_token ipv6.disable=1`. Vedi ADR-008 per la motivazione completa (e ADR-007 per il contesto storico che supersede).

## Network QoS

Su un'installazione server, `deploy.sh` dà all'audio Snapcast la priorità sul traffico bulk dell'interfaccia della route di default, quando il kernel ha il modulo `sch_cake`:

```bash
# Cosa esegue deploy.sh (riapplicato a ogni interface up da
# /etc/NetworkManager/dispatcher.d/50-cake-qos)
tc qdisc replace dev <iface> root cake diffserv4
iptables -t mangle -A OUTPUT -p tcp --sport 1704 -j DSCP --set-dscp-class EF
iptables -t mangle -A OUTPUT -p tcp --sport 1705 -j DSCP --set-dscp-class EF
```

CAKE gira senza limite di banda; `diffserv4` mette i pacchetti Snapcast marcati EF di streaming (1704) e controllo (1705) nella sua classe a priorità più alta. Non esiste un interruttore in `.env` per disattivarlo. Su una LAN domestica tranquilla l'effetto non si nota; sotto trasferimenti paralleli pesanti è la differenza fra audio senza glitch e dropout. `device-smoke.sh` verifica sia il qdisc CAKE sia la marcatura DSCP nella sua sezione QoS.

## 4K @ 60Hz HDMI su display client Pi 4

Pi 4 ha di default un clock GPU conservativo che si ferma a 4K @ 30Hz. Quando il Pi client pilota una TV/monitor 4K, il kernel logga:

```
vc4-drm gpu: [drm] The core clock cannot reach frequencies high enough to support 4k @ 60Hz.
vc4-drm gpu: [drm] Please change your config.txt file to add hdmi_enable_4kp60.
```

Il container `fb-display` di snapMULTI funziona a qualsiasi modalità HDMI — il frame rate non influisce sul contenuto renderizzato. Ma la TV 4K mostra un segnale degradato 1080p @ 60Hz o 4K @ 30Hz finché non abiliti il boost del clock GPU.

### Fix (niente dance overlayroot — `/boot/firmware` è FAT32, fuori da overlayroot)

```bash
ssh <client-host>
sudo mount -o remount,rw /boot/firmware
sudo sh -c 'echo "hdmi_enable_4kp60=1" >> /boot/firmware/config.txt'
sudo mount -o remount,ro /boot/firmware
sudo reboot
```

Dopo il reboot:
- Warning `vc4-drm` spariti da `journalctl -p warning`
- Framebuffer riporta `3840x2160`
- Temperatura SoC sale di ~1-2 °C a regime (dentro la finestra termica del Pi 4)

Validato su snapdigi (Pi 4 2GB + TV LG 50" 4K) il 2026-05-21.

## Topologia split server+client — `EXTERNAL_HOST`

Quando il server snapMULTI gira su un host e i client su host diversi (es. server su NAS, player in ogni stanza), `metadata-service` deve annunciare un indirizzo raggiungibile dall'esterno così i client possono scaricare le copertine via HTTP `:8083`.

Dalla v0.7.8.1 il servizio rileva automaticamente l'IP LAN dell'host tramite la tabella di routing del kernel — nessuna configurazione necessaria per la maggior parte degli installi. Il log di startup mostra il valore risolto:

```
INFO  External host: 192.168.1.10
```

Sovrascrivi solo quando l'autodetect sceglie l'interfaccia sbagliata (host multi-homed, route VPN, configurazioni container insolite). Imposta `EXTERNAL_HOST=<lan-ip>` in `/opt/snapmulti/.env` e riavvia `metadata`. Un warning di startup parte solo se sia l'autodetect SIA il tuo valore esplicito risolvono a loopback — è il caso in cui i client remoti davvero non possono raggiungere gli URL delle copertine.
