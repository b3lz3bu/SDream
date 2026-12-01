##### SDream V 1.6.0 by rymstudio

SDream è uno script bash che vi permette di creare e gestire archivi di giochi/ROM per Sega Dreamcast da utilizzare su GDEMU attraverso una memoria di archiviazione SD.

**Cosa è GDEMU?** GDEMU è una periferica hardware che va a sostituire in toto la lente di lettura dei dischi del Dreamcast: i vostri GD-Rom potranno essere utilizzati come immagini direttamente archiviate su una memoria esterna di tipo SD.

![gdemu](gdemu.png)

Questa periferica è facilmente acquistabile sui principali shop online di elettronica, il costo è tutto sommato contenuto, l'installazione è semplicissima e non richiede saldature di alcun genere — tutto si fa collegando il flat cable e fissando la scheda con supporti in plastica a pressione.

**Come funziona GDEMU?** Una volta installato sul Dreamcast, GDEMU inganna la console facendole credere di essere un lettore CD/GDI e avvia il software necessario per la gestione della memoria SD e delle immagini di gioco caricate su di essa. Molto comodo per non usurare con il continuo utilizzo i vostri GD-Rom originali: potrete giocare le vostre copie di backup senza il fastidio di inserire, aprire, chiudere il coperchio ogni volta.

**A che serve SDream?** SDream è uno strumento per inizializzare, popolare e gestire le cartelle con le vostre ROM all'interno della SD da utilizzare su GDEMU. Non basta copiare i giochi sulla scheda di memoria: GDEMU richiede una precisa organizzazione dei file e questo strumento si occupa di tutto in automatico.

Esistono alcuni tool per Windows ma non ho trovato nulla di davvero funzionante in ambiente Linux. Analizzato il funzionamento del tool GD-SDMaker per Windows ho immaginato di poterlo realizzare in maniera analoga anche su Linux. Non sono uno sviluppatore e mi sono arrangiato con la bash: questo ha portato a dei compromessi, ma il risultato funziona.

![sdream_v15_scr001](sdream_v15_scr001.png)

---

**Novità della versione 1.6.0**

- **CHD supportati**: i giochi in formato `.chd` vengono convertiti automaticamente in GDI durante l'importazione (serve `chdman`, pacchetto `mame-tools`).
- **Archivi compressi**: puoi aggiungere direttamente file `.zip`, `.7z` e `.rar`. SDream li estrae in una cartella temporanea sul PC, importa i giochi che contengono (anche più dischi nello stesso archivio) e poi cancella i file estratti. Gli archivi che non contengono giochi Dreamcast vengono ignorati senza essere estratti.
- **Nuovo comando `sort`**: riordina i giochi in ordine alfabetico; i giochi su più dischi restano in sequenza (disco 1, disco 2…).
- **Nuovo comando `remove-all`**: svuota la SD da tutti i giochi, con richiesta di conferma; il menu resta installato.
- **Nuovo comando `search`**: cerca un gioco per titolo, senza badare a maiuscole e punteggiatura.

**Novità della versione 1.5.1** (rispetto alla 1.3)

- **Niente più `sudo`**: tutti i comandi, compresi `init` e `menu`, funzionano come utente normale.
- **Menu più fedele**: il file `LIST.INI` ha lo stesso formato di GD MENU Card Manager e riporta versione, data, regione e numero di disco reali di ogni gioco (i giochi su più dischi compaiono come "2/4" e non più come "1/1").
- **Titoli ufficiali**: il nome mostrato nel menu viene letto dall'IP.BIN del gioco, anche nei CDI con tracce audio. I nomi file come `Nome Gioco (USA)[RDC]` diventano `NOME GIOCO`. I titoli impostati a mano con `rename` non vengono mai toccati.
- **Import più affidabile**: corretti i formati CCD e MDS (prima non partivano su GDEMU), i GDI con spazi nei nomi delle tracce e le cartelle con tracce `.iso`. `add-folder` cerca anche nelle sottocartelle e non crea doppioni se rilanciato.
- **Interruzioni sicure**: se una copia si interrompe (Ctrl+C, SD piena, cavo staccato) non restano giochi a metà nel menu; i residui vengono ripuliti al comando successivo.
- **SD danneggiata**: se la SD diventa di sola lettura, SDream si ferma e spiega come ripararla con `fsck.fat`.
- **Nuovi comandi**: `eject` (smonta la SD in sicurezza), `status`, `read-ipbin`, `set-vga`, `version`.
- **`reorder` e `numbered` istantanei**: le cartelle vengono rinominate invece di essere copiate.
- **Formato CHD**: non è letto direttamente da GDEMU; nella 1.5.1 veniva segnalato e saltato, dalla 1.6.0 viene convertito automaticamente in GDI.

**Aggiornare da una versione precedente**

Le SD preparate con le versioni precedenti si usano senza ricominciare da capo:

1. sostituisci lo script con quello nuovo;
2. lancia una volta `./sdream.sh menu` (senza `sudo`): legge l'IP.BIN dei giochi, sistema i titoli e rigenera il menu. La prima volta può richiedere qualche minuto, poi è istantaneo;
3. controlla il risultato con `./sdream.sh list`.

Il file `GDEMU.ini` creato dalle versioni precedenti conteneva opzioni non riconosciute da GDEMU: viene sostituito automaticamente al prossimo `init`. Un `GDEMU.ini` scritto da voi non viene invece toccato.

---

**Installazione e compatibilità**

SDream è sviluppato su piattaforma Debian-like, testato su Linux Mint, Ubuntu, Pop-OS e Debian. Dalla versione 1.5 **nessun comando richiede più `sudo`**: il menu viene rigenerato senza montare l'ISO.

Per funzionare SDream ha bisogno di alcuni strumenti e file esterni:

- **`genisoimage`** — fornisce `genisoimage` (creazione della ISO del menu) e `isoinfo` (lettura della ISO esistente). Installazione: `sudo apt install genisoimage`
- **`python3`** — usato per leggere i metadati (titolo, regione, VGA) dall'IP.BIN dei giochi. È già presente in tutte le distribuzioni moderne.
- **`mame-tools`** (facoltativo) — fornisce `chdman`, necessario solo per importare giochi in formato CHD. Installazione: `sudo apt install mame-tools`
- **`p7zip-full`** (facoltativo) — necessario solo per importare giochi da archivi `.zip`, `.7z` e `.rar`. Installazione: `sudo apt install p7zip-full`
- **`gdmenu.tar.gz`** — contiene i file di boot del menu GDMenu (cartella `01`). Va messo nella stessa cartella dello script, nella cartella da cui lanci il comando oppure in `~/.gdemu_mini/`:

  ```bash
  wget https://www.rymstudio.it/sdream/gdmenu.tar.gz
  ```

Per comodità, di seguito uno script che automatizza l'installazione e il recupero di tutti i file necessari:

```bash
#!/bin/bash
mkdir sdream && cd sdream
wget https://www.rymstudio.it/sdream/gdmenu.tar.gz
wget https://www.rymstudio.it/sdream/sdream.tar.gz
sudo apt install genisoimage python3 mame-tools p7zip-full -y
tar -xzvf sdream.tar.gz && rm sdream.tar.gz
chmod +x sdream.sh
echo "Installazione completata!"
```

---

**Flusso di lavoro tipico**

```bash
# 1. Imposta il percorso della SD Card (formattata FAT32)
./sdream.sh set-sd /media/utente/nome_sd

# 2. Inizializza la SD con GDMenu
./sdream.sh init

# 3. Aggiungi i giochi da una cartella sorgente (il menu si aggiorna da solo)
./sdream.sh add-folder /home/utente/miei_giochi_dreamcast

# 4. Verifica il risultato
./sdream.sh list
```

Prima di estrarre la SD usa sempre:

```bash
./sdream.sh eject
```

Estrarre la SD senza smontarla può danneggiare il filesystem FAT (vedi "SD in sola lettura" più sotto).

---

**Riferimento comandi**

**`set-sd <percorso>`** — imposta il percorso di mount della SD (salvato in `~/.gdemu_mini/config.conf`). Avvisa se la SD non è FAT32.

**`init`** — installa GDMenu nella cartella `01`, crea `GDEMU.ini` (se non esiste già) e genera il menu. Se in `01` c'era un gioco, viene spostato nel primo numero libero.

**`scan` / `list`** — scansiona la SD e mostra numero cartella, titolo, dimensione e formato di ogni gioco, più lo spazio libero.

**`eject`** — sincronizza e smonta la SD in sicurezza, pronta per essere estratta.

**`status`** — mostra SD impostata, spazio libero, filesystem, presenza di `gdmenu.tar.gz` e delle dipendenze.

**`add <file>`** — aggiunge un singolo gioco nel primo numero libero. Accetta anche file `.chd` e archivi `.zip`, `.7z`, `.rar`. Titolo, regione, flag VGA e numero disco vengono letti dall'IP.BIN del gioco; se non è leggibile si usa il nome del file (es. `Nome Gioco (USA) [!].cdi` → `Nome Gioco`, regione USA).

**`add-folder <cartella>`** — cerca ricorsivamente tutte le immagini nella cartella (file sciolti, una sottocartella per gioco, o misti), compresi CHD e archivi compressi, e le importa. Le tracce dei `.gdi` (anche se si chiamano `track03.iso`) non vengono scambiate per giochi, e i giochi già presenti sulla SD vengono saltati: puoi rilanciare il comando senza creare doppioni. Al termine mostra l'elenco degli eventuali giochi non importati.

**`remove <numero>`** — rimuove il gioco indicato (senza conferma) e aggiorna il menu. Accetta `4` oppure `04`.

**`remove-all`** — cancella **tutti** i giochi dalla SD. Mostra quanti giochi e quanto spazio verranno liberati e chiede di scrivere `CANCELLA` per confermare. Il menu (cartella `01`) e `GDEMU.ini` restano, quindi la SD è subito pronta per nuovi giochi.

**`rename <numero> "Nome"`** — cambia il titolo mostrato nel menu.

**`search <testo>`** — cerca i giochi il cui titolo contiene il testo indicato (es. `./sdream.sh search nome`) e ne mostra il numero di cartella.

**`sort`** — rinumera i giochi in ordine alfabetico di titolo, così compaiono in ordine anche nel menu. Usa solo rinomine, quindi è istantaneo.

**`reorder`** — rinumera le cartelle da `02` senza buchi. Usa solo rinomine, quindi è istantaneo anche con SD piene.

**`numbered`** — converte cartelle con un nome (es. `Nome Gioco/`) in cartelle numerate, in coda a quelle esistenti, usando il nome come titolo.

**`menu`** — rigenera `LIST.INI` dentro `01/track01.iso`. Normalmente non serve: lo fanno già tutti i comandi che modificano la SD.

**`fix-titles`** — ripara i titoli mancanti o generici (`disc`, `Game 05`…) leggendo l'IP.BIN o il nome del file originale.

**`read-ipbin <numero>`** — rilegge i metadati dall'IP.BIN e sovrascrive il titolo con quello ufficiale.

**`set-vga <numero> <0|1>`** — forza il flag VGA (1) o TV/CRT (0) per un gioco.

---

**Formati supportati**

| Formato | Estensione | Cosa viene copiato sulla SD |
|---------|-----------|------|
| GD-Rom Image | `.gdi` | `disc.gdi` + `track01.bin`, `track02.raw`… (nomi delle tracce normalizzati, anche se nel .gdi originale contengono spazi) |
| DiscJuggler | `.cdi` | `disc.cdi` |
| CloneCD | `.ccd` | `disc.ccd` + `disc.img` (+ `disc.sub`) |
| Media Descriptor | `.mds` | `disc.mds` + `disc.mdf` |
| ISO 9660 | `.iso` | `disc.iso` |
| MAME CHD | `.chd` | convertito in GDI: `disc.gdi` + tracce |
| Archivi | `.zip` `.7z` `.rar` | il gioco contenuto, nel suo formato |

GDEMU non legge direttamente i **CHD**: SDream li converte in GDI con `chdman` nella cartella `~/.cache/sdream` e copia sulla SD il risultato, quindi sul PC serve spazio libero pari alla dimensione del gioco estratto. Vale solo per i CHD di GD-ROM, che sono la quasi totalità dei giochi Dreamcast; i rari CHD di CD vanno convertiti in CDI con altri strumenti.

---

**SD in sola lettura / filesystem danneggiato**

Se la SD viene estratta senza smontarla, il filesystem FAT può danneggiarsi. Linux se ne accorge durante una scrittura e rimonta la SD in sola lettura: SDream si ferma e mostra come ripararla. In sintesi (sostituisci `/dev/sdX1` con il dispositivo indicato da `./sdream.sh status`):

```bash
udisksctl unmount -b /dev/sdX1
sudo fsck.fat -n /dev/sdX1      # solo controllo
sudo fsck.fat -a -w /dev/sdX1   # riparazione
```

Poi reinserisci la SD e rilancia `./sdream.sh menu`.

---

**Robustezza**

- Ogni gioco viene copiato in una cartella nascosta e reso visibile solo a copia completata: se interrompi (Ctrl+C, SD piena, cavo staccato) non restano giochi a metà nel menu. I residui vengono ripuliti automaticamente al comando successivo.
- La nuova `track01.iso` viene generata in una cartella temporanea e sostituita solo se la creazione è riuscita.
- Prima di ogni copia viene controllato lo spazio libero sulla SD.

---

Ho realizzato questo script a livello amatoriale. Non sono uno sviluppatore e non posso garantire per potenziali danni o perdite di file per l'uso di questo script. L'ho sviluppato su Linux Mint e ho verificato il funzionamento su Ubuntu, Debian, Mint e Pop-OS.

Spero possiate trovare utile questo piccolo contributo. Fate di queste righe di "codice" quello che volete, ma ricordatevi del contributo iniziale. Qualsiasi miglioramento è benvenuto.

con amore

#### B3LZ3BU
