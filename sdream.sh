#!/bin/bash

# SDREAM - by B3LZ3BU - rymstudio 2025/2026 - v1.6.0
# Sito: https://www.rymstudio.it/sdream  -  Sorgenti: https://github.com/b3lz3bu/SDream
# Gestisce file immagine Dreamcast per GDEMU da riga di comando (GDMenu).
#
# Struttura della SD prodotta (compatibile con GD MENU Card Manager):
#   GDEMU.ini
#   01/            GDMenu (disc.gdi + tracce; LIST.INI dentro track01.iso)
#   02/ 03/ ...    un gioco per cartella: disc.<ext> + tracce, info.txt, name.txt

set -Eeuo pipefail

VERSION="1.6.0"

# ── Percorsi ─────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
_REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
_REAL_HOME="$(getent passwd "$_REAL_USER" 2>/dev/null | cut -d: -f6 || true)"
[[ -z "$_REAL_HOME" ]] && _REAL_HOME="$HOME"
CONFIG_DIR="${SDREAM_CONFIG_DIR:-$_REAL_HOME/.gdemu_mini}"
CONFIG_FILE="$CONFIG_DIR/config.conf"
GAMES_LIST_FILE="$CONFIG_DIR/games_list.txt"

SD_PATH=""
MENU_ENGINE="gdmenu"

# Formati riconosciuti, in ordine di preferenza
IMAGE_EXTS=(gdi cdi mds ccd iso chd)
# Archivi compressi che possono contenere giochi
ARCHIVE_EXTS=(zip 7z rar)

# Cartella di lavoro sul disco del PC (conversioni CHD, estrazione archivi).
# Non si usa /tmp perché spesso è in RAM e un GDI estratto pesa più di 1 GB.
WORK_BASE="${SDREAM_WORK_DIR:-${XDG_CACHE_HOME:-$_REAL_HOME/.cache}/sdream}"
WORK_DIR=""

# ── Colori (disattivati se l'output non è un terminale) ─────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi

# ── Messaggi ed errori ───────────────────────────────────────────────────────
# Gli errori previsti escono con codice 3 (messaggio già stampato).
# Qualsiasi altra uscita non-zero è un errore imprevisto: viene segnalato
# con la riga che l'ha causato, invece di terminare in silenzio.
EXIT_DIE=3
_LAST_ERR=""

die()  { echo -e "${RED}Errore: $*${NC}" >&2; exit "$EXIT_DIE"; }
warn() { echo -e "${YELLOW}$*${NC}" >&2; }
msg()  { echo -e "${CYAN}$*${NC}"; }
ok()   { echo -e "${GREEN}$*${NC}"; }

TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sdream.XXXXXX")"

on_exit() {
    local rc=$?
    rm -rf "$TEMP_DIR"
    [[ -n "$WORK_DIR" ]] && rm -rf "$WORK_DIR"
    # Se lanciato con sudo, restituisce la config all'utente reale
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && -d "$CONFIG_DIR" ]]; then
        chown -R "$SUDO_USER": "$CONFIG_DIR" 2>/dev/null || true
    fi
    if (( rc != 0 && rc != EXIT_DIE && rc != 130 )); then
        echo -e "${RED}Errore imprevisto (codice $rc) — ${_LAST_ERR:-causa sconosciuta}${NC}" >&2
        echo -e "${YELLOW}Se il problema persiste, segnala questo messaggio.${NC}" >&2
    fi
}
trap on_exit EXIT
trap '_LAST_ERR="riga $LINENO: ${BASH_COMMAND%%$'"'"'\n'"'"'*}"' ERR
trap 'echo; warn "Interrotto. Le copie incomplete verranno ripulite al prossimo avvio."; exit 130' INT TERM

mkdir -p "$CONFIG_DIR"

# ── Configurazione ───────────────────────────────────────────────────────────
load_config() {
    [[ -f "$CONFIG_FILE" ]] || return 0
    local v
    v=$(sed -n 's/^SD_PATH="\(.*\)"[[:space:]]*$/\1/p' "$CONFIG_FILE" | tail -n 1)
    [[ -n "$v" ]] && SD_PATH="$v"
    v=$(sed -n 's/^MENU_ENGINE="\(.*\)"[[:space:]]*$/\1/p' "$CONFIG_FILE" | tail -n 1)
    [[ "$v" == "gdmenu" || "$v" == "openmenu" ]] && MENU_ENGINE="$v"
    return 0
}

save_config() {
    {
        echo "# SDREAM - Configurazione"
        echo "SD_PATH=\"$SD_PATH\""
        echo "MENU_ENGINE=\"$MENU_ENGINE\""
        echo "# Salvata il $(date)"
    } > "$CONFIG_FILE"
}

load_config

# ── Utility generiche ────────────────────────────────────────────────────────
format_size() {
    local size="$1" unit=0
    local units=("B" "KB" "MB" "GB" "TB")
    while (( size >= 1024 && unit < 4 )); do
        size=$(( size / 1024 )); unit=$(( unit + 1 ))
    done
    echo "$size ${units[$unit]}"
}

# Numero cartella: 2 cifre fino a 99, poi 3 cifre. Accetta "8", "08", "008".
format_folder_num() {
    local n=$(( 10#$1 ))
    if (( n < 100 )); then printf '%02d' "$n"; else printf '%03d' "$n"; fi
}

parse_num() {
    [[ "${1:-}" =~ ^[0-9]+$ ]] || die "Numero cartella non valido: '${1:-}'"
    format_folder_num "$1"
}

# Escape dei caratteri speciali di glob per find -iname (es. "Gioco [!].cdi")
glob_escape() { printf '%s' "$1" | sed 's/[][*?\\]/\\&/g'; }

file_size() { stat -c %s -- "$1"; }

sync_sd() {
    msg "Sincronizzazione della SD (attendere)..."
    sync -f "$SD_PATH" 2>/dev/null || sync
}

require_sd() {
    if [[ -z "$SD_PATH" || ! -d "$SD_PATH" ]]; then
        die "SD Card non impostata o non montata ('${SD_PATH:-}'). Usa: $0 set-sd <percorso>"
    fi
}

sd_device() { findmnt -no SOURCE -T "$SD_PATH" 2>/dev/null || true; }

sd_is_readonly() {
    findmnt -no OPTIONS -T "$SD_PATH" 2>/dev/null | tr ',' '\n' | grep -qx ro
}

# Chiamata quando una scrittura sulla SD fallisce: se il kernel ha messo la SD
# in sola lettura (filesystem FAT danneggiato) spiega come ripararla.
sd_fail() {
    if sd_is_readonly; then
        local dev
        dev=$(sd_device)
        echo "" >&2
        echo -e "${RED}${BOLD}La SD è in SOLA LETTURA: operazione interrotta.${NC}" >&2
        warn "Di solito Linux lo fa da solo quando trova errori nel filesystem FAT"
        warn "(tipicamente dopo che la SD è stata estratta senza smontarla)."
        warn "Per ripararla:"
        warn "  1. udisksctl unmount -b ${dev:-/dev/sdX1}"
        warn "  2. sudo fsck.fat -n ${dev:-/dev/sdX1}     (solo controllo, non modifica nulla)"
        warn "  3. sudo fsck.fat -a -w ${dev:-/dev/sdX1}  (riparazione)"
        warn "  4. Estrai e reinserisci la SD, poi rilancia: $0 menu"
        warn "In futuro usa '$0 eject' prima di estrarre la SD."
        exit "$EXIT_DIE"
    fi
    die "Scrittura sulla SD fallita${1:+ ($1)}. SD piena, rimossa o danneggiata?"
}

# Per i comandi che modificano la SD
require_sd_rw() {
    require_sd
    sd_is_readonly && sd_fail
    [[ -w "$SD_PATH" ]] || die "Non ho i permessi di scrittura su '$SD_PATH'."
}

require_tool() {
    command -v "$1" &>/dev/null || die "'$1' non trovato. Installa con: sudo apt install ${2:-$1}"
}

# Cerca un file di supporto (es. gdmenu.tar.gz) nella cartella dello script,
# nella directory corrente o nella cartella di configurazione.
find_asset() {
    local name="$1" dir
    for dir in "$SCRIPT_DIR" "$PWD" "$CONFIG_DIR"; do
        [[ -f "$dir/$name" ]] && { echo "$dir/$name"; return 0; }
    done
    return 1
}

# ── info.txt: lettura/scrittura sicura di campi "Chiave: valore" ────────────
info_get() {
    local f="$1/info.txt"
    [[ -f "$f" ]] || return 0
    K="$2" awk '
        BEGIN { k = tolower(ENVIRON["K"]) }
        { sub(/\r$/, "")
          i = index($0, ":")
          if (i > 0 && tolower(substr($0, 1, i - 1)) == k) {
              v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
              print v; exit } }' "$f"
}

info_set() {
    local f="$1/info.txt"
    if [[ ! -f "$f" ]]; then
        { : > "$f"; } 2>/dev/null || sd_fail "$f"
    fi
    K="$2" V="$3" awk '
        BEGIN { k = tolower(ENVIRON["K"]); done = 0 }
        { sub(/\r$/, "")
          i = index($0, ":")
          if (i > 0 && tolower(substr($0, 1, i - 1)) == k) {
              if (!done) { print ENVIRON["K"] ": " ENVIRON["V"]; done = 1 }
              next }
          print }
        END { if (!done) print ENVIRON["K"] ": " ENVIRON["V"] }' "$f" > "$f.tmp" 2>/dev/null \
        || { rm -f "$f.tmp" 2>/dev/null; sd_fail "$f"; }
    mv -f "$f.tmp" "$f" 2>/dev/null || sd_fail "$f"
}

write_name_txt() { printf '%s' "$2" > "$1/name.txt" 2>/dev/null || sd_fail "$1/name.txt"; }

# Titolo "di comodo" non valido (nomi generici prodotti da versioni precedenti)
is_generic_title() {
    local t="${1,,}"
    [[ -z "$t" || "$t" =~ ^disc(\.[a-z0-9]+)?$ || "$t" =~ ^game\ ?[0-9]*$ || "$t" =~ ^track[0-9]*$ ]]
}

# "Sonic Adventure (USA) [!].cdi" → "Sonic Adventure"
clean_title() {
    local t="$1"
    t="${t%.*}"
    t=$(printf '%s' "$t" | sed -e 's/([^)]*)//g' -e 's/\[[^]]*\]//g' -e 's/_/ /g' \
                               -e 's/[[:space:]]\+/ /g' -e 's/^[[:space:]._-]*//' -e 's/[[:space:]._-]*$//')
    printf '%s' "$t"
}

# Chiave di confronto: solo lettere e cifre minuscole
title_key() { printf '%s' "${1,,}" | tr -cd 'a-z0-9'; }

# Il titolo può essere sostituito da quello ufficiale dell'IP.BIN?
# Sì se è generico o se è stato ricavato dal nome del file (anche dalle
# versioni precedenti di SDream). Mai se impostato a mano con 'rename'.
is_replaceable_title() {
    local dir="$1" t="$2" src orig k
    is_generic_title "$t" && return 0
    src=$(info_get "$dir" TitleSource)
    [[ "$src" == "manuale" || "$src" == "ipbin" ]] && return 1
    [[ "$src" == "file" ]] && return 0
    orig=$(info_get "$dir" Original)
    [[ -n "$orig" ]] || return 1
    k=$(title_key "$t")
    [[ "$k" == "$(title_key "${orig%.*}")" || "$k" == "$(title_key "$(clean_title "$orig")")" ]]
}

region_from_name() {
    local n="${1,,}" r=""
    [[ "$n" =~ \((japan|jap|jpn|j)\) || "$n" =~ \(.*japan.*\) ]] && r+="J"
    [[ "$n" =~ \((usa|us|u|ntsc-u)\) || "$n" =~ \(.*usa.*\) ]] && r+="U"
    [[ "$n" =~ \((europe|eur|pal|e)\) || "$n" =~ \(.*europe.*\) ]] && r+="E"
    echo "${r:-JUE}"
}

# ── Elenco cartelle gioco sulla SD (solo nomi numerici, ordinati) ───────────
list_game_dirs() {
    find "$SD_PATH" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null \
        | awk '/^[0-9]+$/' | sort -n
}

# Immagine principale di una cartella (preferisce disc.*)
find_image_in_dir() {
    local dir="$1" ext f
    for ext in "${IMAGE_EXTS[@]}"; do
        f=$(find "$dir" -maxdepth 1 -type f -iname "disc.$ext" -print -quit 2>/dev/null)
        [[ -n "$f" ]] && { echo "$f"; return 0; }
    done
    for ext in "${IMAGE_EXTS[@]}"; do
        f=$(find "$dir" -maxdepth 1 -type f -iname "*.$ext" -print 2>/dev/null | sort | head -n 1)
        [[ -n "$f" ]] && { echo "$f"; return 0; }
    done
    return 1
}

get_next_number() {
    local max=1 d n
    while IFS= read -r d; do
        n=$(( 10#$d )); (( n > max )) && max=$n
    done < <(list_game_dirs)
    n=$(( max + 1 ))
    while [[ -e "$SD_PATH/$(format_folder_num "$n")" ]]; do n=$(( n + 1 )); done
    echo "$n"
}

# ── Parsing GDI ──────────────────────────────────────────────────────────────
# Stampa una riga per traccia: num|lba|tipo|settore|percorso_reale|offset|nome_originale
# Gestisce nomi tra virgolette con spazi e differenze maiuscole/minuscole.
gdi_tracks() {
    local gdi="$1" dir line
    dir=$(dirname "$gdi")
    local re='^[[:space:]]*([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+("[^"]*"|[^[:space:]]+)[[:space:]]+(-?[0-9]+)'
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ $re ]] || continue
        local name="${BASH_REMATCH[5]}" path
        name="${name#\"}"; name="${name%\"}"
        if [[ "$name" == /* ]]; then path="$name"; else path="$dir/$name"; fi
        if [[ ! -f "$path" ]]; then
            local alt
            alt=$(find "$dir" -maxdepth 1 -type f -iname "$(glob_escape "$(basename "$name")")" -print -quit 2>/dev/null)
            [[ -n "$alt" ]] && path="$alt"
        fi
        printf '%s|%s|%s|%s|%s|%s|%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" \
            "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "$path" "${BASH_REMATCH[6]}" "$name"
    done < <(tail -n +2 "$gdi")
}

# File companion con lo stesso nome base (es. Gioco.ccd → Gioco.img)
find_companion() {
    local src="$1" ext="$2" base f
    base=$(basename "${src%.*}")
    f=$(find "$(dirname "$src")" -maxdepth 1 -type f -iname "$(glob_escape "$base").$ext" -print -quit 2>/dev/null)
    [[ -n "$f" ]] && { echo "$f"; return 0; }
    return 1
}

# Tutti i file che compongono un'immagine sorgente (per dimensione/spazio)
source_files() {
    local src="$1" ext="${1##*.}" f
    echo "$src"
    case "${ext,,}" in
        gdi) gdi_tracks "$src" | cut -d'|' -f5 ;;
        ccd) for e in img sub; do find_companion "$src" "$e" || true; done ;;
        mds) find_companion "$src" mdf || true ;;
    esac
}

source_total_size() {
    local total=0 f
    while IFS= read -r f; do
        [[ -f "$f" ]] && total=$(( total + $(file_size "$f") ))
    done < <(source_files "$1")
    echo "$total"
}

# ── Lettura metadati IP.BIN ──────────────────────────────────────────────────
# File che contiene l'IP.BIN per una cartella gioco
ipbin_source() {
    local dir="$1" img ext
    img=$(find_image_in_dir "$dir") || return 1
    ext="${img##*.}"; ext="${ext,,}"
    case "$ext" in
        gdi)
            # Prima traccia dati nell'area high-density (LBA >= 45000)
            local num lba type sec path rest
            while IFS='|' read -r num lba type sec path rest; do
                if [[ "$type" == "4" ]] && (( lba >= 45000 )) && [[ -f "$path" ]]; then
                    echo "$path"; return 0
                fi
            done < <(gdi_tracks "$img")
            return 1 ;;
        ccd) find_companion "$img" img ;;
        mds) find_companion "$img" mdf ;;
        cdi|iso) echo "$img" ;;
        *) return 1 ;;
    esac
}

# Stampa KEY=valore (TITLE, REGION, VGA, VERSION, DATE, DISC, PRODUCT).
# Non stampa nulla se l'IP.BIN non viene trovato. Esce sempre con 0.
read_ipbin() {
    local src
    src=$(ipbin_source "$1") || return 0
    python3 -I - "$src" << 'PYEOF' || true
import re, sys

MAGIC = b'SEGA SEGAKATANA '
CHUNK = 4 * 1024 * 1024
NOTICE = 96 * 1024 * 1024     # nei CDI l'IP.BIN può trovarsi dopo centinaia di MB di audio

hdr = None
try:
    with open(sys.argv[1], 'rb') as f:
        pos, tail = 0, b''
        while True:
            if pos == NOTICE:
                print('    (IP.BIN dopo le tracce audio: lettura completa del file, attendere...)',
                      file=sys.stderr, flush=True)
            block = f.read(CHUNK)
            if not block:
                break
            data = tail + block
            i = data.find(MAGIC)
            if i >= 0:
                f.seek(pos - len(tail) + i)
                hdr = f.read(256)
                break
            tail = data[-32:]
            pos += len(block)
except OSError:
    sys.exit(0)

if not hdr or len(hdr) < 256:
    sys.exit(0)

def field(a, n):
    return hdr[a:a + n].decode('ascii', errors='replace').strip()

title = ''.join(c for c in field(0x80, 128) if c.isprintable()).strip()
area = field(0x30, 8).replace(' ', '')
region = ''.join(r for r in 'JUE' if r in area) or 'JUE'
try:
    vga = 1 if int(field(0x38, 8)[:7], 16) & 0x10 else 0
except ValueError:
    vga = 1
m = re.search(r'(\d+)/(\d+)', field(0x20, 16))
disc = f'{m.group(1)}/{m.group(2)}' if m else '1/1'

print(f'TITLE={title}')
print(f'REGION={region}')
print(f'VGA={vga}')
print(f'VERSION={field(0x4A, 6)}')
print(f'DATE={field(0x50, 8)}')
print(f'DISC={disc}')
print(f'PRODUCT={field(0x40, 10)}')
PYEOF
}

# Legge l'IP.BIN e salva i metadati in info.txt.
#   $2 = "force" sovrascrive anche il titolo; altrimenti solo se generico.
# Ritorna 0 se l'IP.BIN è stato letto.
apply_ipbin() {
    local dir="$1" mode="${2:-}" k v found=1
    local -A meta=()
    while IFS='=' read -r k v; do
        [[ -n "$k" ]] && meta["$k"]="$v" && found=0
    done < <(read_ipbin "$dir")

    if (( found == 0 )); then
        local cur
        cur=$(info_get "$dir" Title)
        if [[ -n "${meta[TITLE]:-}" ]] && { [[ "$mode" == "force" ]] || is_replaceable_title "$dir" "$cur"; }; then
            info_set "$dir" Title "${meta[TITLE]}"
            info_set "$dir" TitleSource "ipbin"
        fi
        info_set "$dir" Region  "${meta[REGION]:-JUE}"
        info_set "$dir" VGA     "${meta[VGA]:-1}"
        info_set "$dir" Version "${meta[VERSION]:-}"
        info_set "$dir" Date    "${meta[DATE]:-}"
        info_set "$dir" Disc    "${meta[DISC]:-1/1}"
        info_set "$dir" Product "${meta[PRODUCT]:-}"
        if [[ -n "${meta[PRODUCT]:-}" ]]; then
            printf '%s' "${meta[PRODUCT]}" > "$dir/serial.txt" 2>/dev/null || sd_fail "$dir/serial.txt"
        fi
        info_set "$dir" IPBin "read $(date +%Y-%m-%d)"
    else
        local orig cur
        orig=$(info_get "$dir" Original)
        if [[ -z "$(info_get "$dir" Region)" ]]; then
            info_set "$dir" Region "$(region_from_name "$orig")"
        fi
        # Titolo ricavato dal nome file: almeno ripulito da (USA), [!], [DCCM]...
        cur=$(info_get "$dir" Title)
        if [[ -n "$orig" ]] && ! is_generic_title "$cur" && is_replaceable_title "$dir" "$cur"; then
            local clean
            clean=$(clean_title "$orig")
            if ! is_generic_title "$clean"; then
                info_set "$dir" Title "$clean"
                info_set "$dir" TitleSource "file"
            fi
        fi
        info_set "$dir" IPBin "not found"
    fi
    return $found
}

# Garantisce che la cartella abbia metadati (letti una sola volta)
# "none" = scritto dalla prima 1.5, che cercava l'IP.BIN solo nei primi 96 MB:
# va ritentato. Le cartelle lette prima della 1.5.1 con titolo preso dal nome
# file vengono rilette una volta per prendere il titolo ufficiale.
ensure_metadata() {
    local dir="$1" ip
    ip=$(info_get "$dir" IPBin)
    if [[ -z "$ip" || "$ip" == "none" ]]; then
        apply_ipbin "$dir" || true
    elif [[ "$ip" == read* && -z "$(info_get "$dir" TitleSource)" ]] \
         && is_replaceable_title "$dir" "$(info_get "$dir" Title)"; then
        apply_ipbin "$dir" || true
    fi
    return 0
}

# Titolo da mostrare per una cartella (info.txt → name.txt → Original → Game NN)
game_title() {
    local dir="$1" t
    t=$(info_get "$dir" Title)
    if is_generic_title "$t" && [[ -f "$dir/name.txt" ]]; then
        t=$(head -n 1 "$dir/name.txt" | tr -d '\r\n')
    fi
    if is_generic_title "$t"; then
        t=$(clean_title "$(info_get "$dir" Original)")
    fi
    is_generic_title "$t" && t="Game $(basename "$dir")"
    printf '%s' "$t"
}

# Titolo valido per LIST.INI: ASCII stampabile, maiuscolo, max 32 caratteri
menu_title() {
    local t
    t=$(printf '%s' "$1" | iconv -f utf-8 -t ascii//TRANSLIT 2>/dev/null || printf '%s' "$1")
    t=$(printf '%s' "$t" | tr -cd "A-Za-z0-9 .,:!?&'()+_-" | tr '[:lower:]' '[:upper:]' \
        | sed -e 's/[[:space:]]\+/ /g' -e 's/^ //' -e 's/ $//')
    printf '%s' "${t:0:32}"
}

# ── Importazione di un'immagine in una cartella ─────────────────────────────
# Copia l'immagine con i nomi normalizzati richiesti da GDEMU:
#   GDI → disc.gdi + trackNN.ext (il .gdi viene riscritto)
#   CCD → disc.ccd + disc.img (+ disc.sub)
#   MDS → disc.mds + disc.mdf
#   CDI/ISO → disc.cdi / disc.iso
# NB: chiamata dentro un "if", quindi ogni errore va gestito esplicitamente.
copy_file() {
    echo "  → $(basename "$2")  ($(format_size "$(file_size "$1")"))"
    cp -- "$1" "$2"
}

import_gdi() {
    local gdi="$1" dest="$2" count n=0
    count=$(head -n 1 "$gdi" | tr -d '\r[:space:]')
    [[ "$count" =~ ^[0-9]+$ ]] || { warn "  File GDI non valido: $(basename "$gdi")"; return 1; }

    local out="$dest/disc.gdi"
    printf '%s\r\n' "$count" > "$out" || return 1

    local num lba type sec path off orig
    while IFS='|' read -r num lba type sec path off orig; do
        if [[ ! -f "$path" ]]; then
            warn "  Traccia mancante: $orig"
            return 1
        fi
        local ext="${orig##*.}" newname
        ext="${ext,,}"
        newname=$(printf 'track%02d.%s' "$(( 10#$num ))" "$ext")
        copy_file "$path" "$dest/$newname" || return 1
        printf '%s %s %s %s %s %s\r\n' "$num" "$lba" "$type" "$sec" "$newname" "$off" >> "$out" || return 1
        n=$(( n + 1 ))
    done < <(gdi_tracks "$gdi")

    if (( n != count )); then
        warn "  Il GDI dichiara $count tracce ma ne sono state trovate $n."
        return 1
    fi
}

import_image() {
    local src="$1" dest="$2" ext f
    ext="${src##*.}"; ext="${ext,,}"
    case "$ext" in
        gdi)
            import_gdi "$src" "$dest" ;;
        cdi|iso)
            copy_file "$src" "$dest/disc.$ext" ;;
        ccd)
            f=$(find_companion "$src" img) || { warn "  File .img associato non trovato."; return 1; }
            copy_file "$src" "$dest/disc.ccd" || return 1
            copy_file "$f" "$dest/disc.img" || return 1
            if f=$(find_companion "$src" sub); then copy_file "$f" "$dest/disc.sub" || return 1; fi ;;
        mds)
            f=$(find_companion "$src" mdf) || { warn "  File .mdf associato non trovato."; return 1; }
            copy_file "$src" "$dest/disc.mds" || return 1
            copy_file "$f" "$dest/disc.mdf" || return 1 ;;
        *)
            warn "  Formato non supportato: .$ext"; return 1 ;;
    esac
}

# Indice dei giochi già presenti (Original + dimensione) per evitare doppioni
declare -A DUP_INDEX=()
build_dup_index() {
    DUP_INDEX=()
    local d orig size
    while IFS= read -r d; do
        [[ "$d" == "01" ]] && continue
        orig=$(info_get "$SD_PATH/$d" Original)
        size=$(info_get "$SD_PATH/$d" Size)
        [[ -n "$orig" && -n "$size" ]] && DUP_INDEX["$orig|$size"]="$d"
    done < <(list_game_dirs)
    return 0
}

# Aggiunge un singolo gioco. Ritorna 0 = aggiunto, 1 = errore, 2 = saltato
# (già presente); add_archive ritorna anche 3 = archivio senza giochi
# Per le immagini ottenute da un CHD o da un archivio:
#   $2 = nome del file d'origine, $3 = sua dimensione (controllo doppioni,
#   già fatto dal chiamante), $4 = tipo d'origine (CHD, ZIP...), $5 = voce
#   dell'archivio
add_one() {
    local src="$1" orig="${2:-}" filename ext size
    filename=$(basename "$src")
    ext="${filename##*.}"; ext="${ext,,}"

    size=$(source_total_size "$src")
    local key_name="${orig:-$filename}" key_size="${3:-$size}"
    if [[ -z "$orig" && -n "${DUP_INDEX["$key_name|$key_size"]:-}" ]]; then
        warn "  Già presente nella cartella ${DUP_INDEX["$key_name|$key_size"]}, salto."
        return 2
    fi

    local avail
    avail=$(df -B1 --output=avail "$SD_PATH" | tail -n 1 | tr -d ' ')
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( size + 1048576 > avail )); then
        warn "  Spazio insufficiente sulla SD: servono $(format_size "$size"), liberi $(format_size "$avail")."
        return 1
    fi

    local num folder tmp
    num=$(get_next_number)
    folder=$(format_folder_num "$num")
    # Si copia in una cartella nascosta e la si rinomina solo a copia completata:
    # un'interruzione non lascia mai un gioco "a metà" visibile a GDEMU.
    tmp="$SD_PATH/.sdream_tmp_$folder"
    rm -rf -- "$tmp"
    mkdir -p -- "$tmp" || return 1

    if ! import_image "$src" "$tmp"; then
        rm -rf -- "$tmp" 2>/dev/null || true
        sd_is_readonly && sd_fail
        return 1
    fi

    {
        echo "Title: "
        echo "Original: $key_name"
        echo "Type: ${ext^^}"
        echo "Size: $key_size"
        [[ -n "${4:-}" ]] && echo "Source: $4"
        [[ -n "${5:-}" ]] && echo "Entry: $5"
        echo "Added: $(date '+%Y-%m-%d %H:%M')"
    } > "$tmp/info.txt"

    apply_ipbin "$tmp" || true    # senza IP.BIN la regione viene dal nome file
    local title
    title=$(info_get "$tmp" Title)
    if is_generic_title "$title"; then
        title=$(clean_title "$filename")
        # Nomi generici (es. "disc.gdi"): usa il file d'origine (CHD/archivio)
        # oppure il nome della cartella sorgente
        if is_generic_title "$title"; then
            if [[ -n "$orig" ]]; then title=$(clean_title "$orig")
            else title=$(clean_title "$(basename "$(dirname "$src")").x"); fi
        fi
        is_generic_title "$title" && title="Game $folder"
        info_set "$tmp" Title "$title"
        info_set "$tmp" TitleSource "file"
    fi
    write_name_txt "$tmp" "$title"

    mv -- "$tmp" "$SD_PATH/$folder" || { rm -rf -- "$tmp"; return 1; }
    DUP_INDEX["$key_name|$key_size"]="$folder"
    ok "  ✓ $folder: $title"
    return 0
}

# ── CHD e archivi compressi ──────────────────────────────────────────────────
make_work_dir() {
    [[ -n "$WORK_DIR" ]] && return 0
    mkdir -p -- "$WORK_BASE" || die "Impossibile creare la cartella di lavoro '$WORK_BASE'."
    # Residui di esecuzioni terminate in modo brusco (es. PC spento)
    find "$WORK_BASE" -mindepth 1 -maxdepth 1 -type d -name 'run.*' -mmin +720 \
        -exec rm -rf {} + 2>/dev/null || true
    WORK_DIR=$(mktemp -d "$WORK_BASE/run.XXXXXX")
}

# Spazio libero (byte) nella cartella di lavoro
work_free() { df -B1 --output=avail "$WORK_BASE" 2>/dev/null | tail -n 1 | tr -d ' '; }

# Converte un CHD di un GD-ROM in GDI dentro la cartella $2 (crea $2/disc.gdi)
convert_chd() {
    local src="$1" out="$2" name info need avail
    name=$(basename "$src")
    if ! command -v chdman &>/dev/null; then
        warn "  Per convertire i CHD serve chdman. Installalo con: sudo apt install mame-tools"
        return 1
    fi
    if ! info=$(chdman info -i "$src" 2>/dev/null); then
        warn "  File CHD non leggibile o danneggiato: $name"
        return 1
    fi
    if ! grep -q "CHGD" <<< "$info"; then
        warn "  '$name' non contiene un GD-ROM ma un CD: GDEMU non può usarlo convertito in GDI."
        warn "  Convertilo in CDI con un altro strumento e aggiungi il file .cdi."
        return 1
    fi
    need=$(awk -F: '/^Logical size/ { gsub(/[^0-9]/, "", $2); print $2; exit }' <<< "$info")
    avail=$(work_free)
    if [[ "$need" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] && (( need + 1048576 > avail )); then
        warn "  Spazio insufficiente sul PC per la conversione: servono $(format_size "$need") in '$WORK_BASE'."
        return 1
    fi
    msg "  Conversione CHD → GDI (può richiedere qualche minuto)..."
    if ! chdman extractcd -f -i "$src" -o "$out/disc.gdi" > "$out/chdman.log" 2>&1; then
        warn "  Conversione fallita:"
        tr '\r' '\n' < "$out/chdman.log" | grep -v '^[[:space:]]*$' | tail -n 3 | sed 's/^/    /' >&2
        return 1
    fi
    rm -f -- "$out/chdman.log"
    [[ -f "$out/disc.gdi" ]] || { warn "  Conversione fallita: GDI non creato."; return 1; }
}

# Programma per aprire un archivio (7z gestisce zip, 7z e quasi sempre rar)
archive_tool() {
    local ext="${1##*.}"; ext="${ext,,}"
    if [[ "$ext" == "rar" ]] && command -v unrar &>/dev/null; then echo unrar; return 0; fi
    command -v 7z &>/dev/null && { echo 7z; return 0; }
    [[ "$ext" == "zip" ]] && command -v unzip &>/dev/null && { echo unzip; return 0; }
    return 1
}

# Elenca il contenuto di un archivio: una riga "dimensione|percorso" per file
archive_list() {
    local src="$1" tool="$2"
    case "$tool" in
        7z)    7z l -ba -slt -- "$src" 2>/dev/null | awk '
                   /^Path = /       { p = substr($0, 8) }
                   /^Folder = \+/ || /^Attributes = D/ { p = "" }
                   /^Size = /       { s = substr($0, 8) }
                   /^$/             { if (p != "") print s "|" p; p = ""; s = 0 }
                   END              { if (p != "") print s "|" p }' ;;
        unrar) unrar lt -- "$src" 2>/dev/null | awk '
                   /^[[:space:]]*Name: /  { sub(/^[[:space:]]*Name: /, ""); p = $0 }
                   /^[[:space:]]*Type: /  { t = $2 }
                   /^[[:space:]]*Size: /  { if (t == "File") print $2 "|" p }' ;;
        unzip) unzip -Z1 -- "$src" 2>/dev/null | awk '!/\/$/ { print "0|" $0 }' ;;
    esac
}

archive_extract() {
    local src="$1" tool="$2" out="$3"
    case "$tool" in
        7z)    7z x -y -bd -o"$out" -- "$src" > /dev/null ;;
        unrar) unrar x -o+ -idq -- "$src" "$out/" > /dev/null ;;
        unzip) unzip -q -o -- "$src" -d "$out" ;;
    esac
}

# Immagini Dreamcast in una cartella (ricorsivo), separate da NUL.
# Esclude le tracce citate dai .gdi (es. track03.iso) e, se indicato, i file
# sotto il percorso $2 (la SD stessa). $3 = "archivi" include zip/7z/rar.
collect_images() {
    local dir="$1" exclude="${2:-}" with_archives="${3:-}" f
    local -a found=() pat=()
    local ext
    for ext in "${IMAGE_EXTS[@]}"; do pat+=(-o -iname "*.$ext"); done
    if [[ -n "$with_archives" ]]; then
        for ext in "${ARCHIVE_EXTS[@]}"; do pat+=(-o -iname "*.$ext"); done
    fi
    mapfile -d '' found < <(find "$dir" -type f \( "${pat[@]:1}" \) -print0 | sort -zV)

    local -A referenced=()
    local num lba type sec path rest
    for f in "${found[@]}"; do
        if [[ "${f,,}" == *.gdi ]]; then
            while IFS='|' read -r num lba type sec path rest; do
                [[ -f "$path" ]] && referenced["$(readlink -f "$path")"]=1
            done < <(gdi_tracks "$f")
        fi
    done
    for f in "${found[@]}"; do
        [[ -n "${referenced["$(readlink -f "$f")"]:-}" ]] && continue
        [[ -n "$exclude" && "$(readlink -f "$f")" == "$exclude"/* ]] && continue
        # Archivi RAR in più parti: si apre solo la prima
        [[ "${f,,}" =~ \.part0*([2-9]|[1-9][0-9]+)\.rar$ ]] && continue
        printf '%s\0' "$f"
    done
    return 0
}

# Importa un gioco contenuto in un CHD
add_chd() {
    local src="$1" name size w rc=0
    name=$(basename "$src"); size=$(file_size "$src")
    if [[ -n "${DUP_INDEX["$name|$size"]:-}" ]]; then
        warn "  Già presente nella cartella ${DUP_INDEX["$name|$size"]}, salto."
        return 2
    fi
    make_work_dir
    w=$(mktemp -d "$WORK_DIR/chd.XXXXXX")
    if convert_chd "$src" "$w"; then
        add_one "$w/disc.gdi" "$name" "$size" "CHD" || rc=$?
    else
        rc=1
    fi
    rm -rf -- "$w"
    return $rc
}

# Importa i giochi contenuti in un archivio zip/7z/rar
add_archive() {
    local src="$1" name size ext tool
    name=$(basename "$src"); size=$(file_size "$src")
    ext="${name##*.}"; ext="${ext^^}"
    if [[ -n "${DUP_INDEX["$name|$size"]:-}" ]]; then
        warn "  Già presente nella cartella ${DUP_INDEX["$name|$size"]}, salto."
        return 2
    fi
    if ! tool=$(archive_tool "$name"); then
        warn "  Per aprire gli archivi serve 7z. Installalo con: sudo apt install p7zip-full"
        return 1
    fi

    # Controllo del contenuto prima di estrarre: evita di scompattare archivi
    # che non c'entrano nulla con il Dreamcast
    local listing total
    listing=$(archive_list "$src" "$tool" || true)
    if ! grep -qiE '\.(gdi|cdi|iso|ccd|mds|chd)$' <<< "$listing"; then
        warn "  Nessuna immagine Dreamcast nell'archivio, ignorato."
        return 3
    fi
    total=$(awk -F'|' '{ s += $1 } END { printf "%.0f", s }' <<< "$listing")
    make_work_dir
    local avail
    avail=$(work_free)
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( total + 1048576 > avail )); then
        warn "  Spazio insufficiente sul PC per estrarre l'archivio: servono $(format_size "$total") in '$WORK_BASE'."
        return 1
    fi

    local w rc=0
    w=$(mktemp -d "$WORK_DIR/arc.XXXXXX")
    msg "  Estrazione dell'archivio ($(format_size "$total"))..."
    if ! archive_extract "$src" "$tool" "$w"; then
        warn "  Estrazione fallita (archivio danneggiato o protetto da password?)."
        rm -rf -- "$w"
        return 1
    fi

    local -a imgs=()
    mapfile -d '' imgs < <(collect_images "$w")
    if (( ${#imgs[@]} == 0 )); then
        warn "  Nessuna immagine Dreamcast utilizzabile nell'archivio."
        rm -rf -- "$w"
        return 1
    fi

    local f entry r added=0 failed=0
    for f in "${imgs[@]}"; do
        entry="${f#"$w"/}"
        (( ${#imgs[@]} > 1 )) && msg "  ↳ $entry"
        r=0
        if [[ "${f,,}" == *.chd ]]; then
            local cw
            cw=$(mktemp -d "$WORK_DIR/chd.XXXXXX")
            if convert_chd "$f" "$cw"; then
                add_one "$cw/disc.gdi" "$name" "$size" "$ext+CHD" "$entry" || r=$?
            else
                r=1
            fi
            rm -rf -- "$cw"
        else
            add_one "$f" "$name" "$size" "$ext" "$entry" || r=$?
        fi
        if (( r == 0 )); then added=$(( added + 1 )); else failed=$(( failed + 1 )); fi
    done
    rm -rf -- "$w"

    (( failed > 0 && added > 0 )) && warn "  Attenzione: $failed giochi dell'archivio non importati."
    (( added > 0 )) && return 0
    return 1
}

# Importa una sorgente qualsiasi: immagine, CHD o archivio
add_source() {
    local ext="${1##*.}"
    case "${ext,,}" in
        chd)        add_chd "$1" ;;
        zip|7z|rar) add_archive "$1" ;;
        *)          add_one "$1" ;;
    esac
}

# ── Recupero operazioni interrotte ───────────────────────────────────────────
recover_pending() {
    local p name target
    while IFS= read -r -d '' p; do
        name=$(basename "$p")
        case "$name" in
            .sdream_tmp_*)
                warn "Rimuovo copia incompleta di un'operazione interrotta: $name"
                rm -rf -- "$p" ;;
            .sdream_reorder_*)
                target="${name#.sdream_reorder_}"
                if [[ ! -e "$SD_PATH/$target" ]]; then
                    mv -- "$p" "$SD_PATH/$target"
                    warn "Ripristinata cartella $target da un riordino interrotto."
                else
                    warn "Attenzione: '$name' non ripristinabile ($target esiste già). Verifica a mano."
                fi ;;
        esac
    done < <(find "$SD_PATH" -mindepth 1 -maxdepth 1 -type d -name '.sdream_*' -print0 2>/dev/null)
    return 0
}

# ═════════════════════════════════════════════════════════════════════════════
#  COMANDI
# ═════════════════════════════════════════════════════════════════════════════

set_sd() {
    local path="${1%/}"
    [[ -d "$path" ]] || die "Il percorso '$path' non esiste o non è una directory."
    path=$(readlink -f "$path")
    SD_PATH="$path"
    save_config
    ok "SD Card impostata: $SD_PATH"
    local fs
    fs=$(findmnt -no FSTYPE -T "$SD_PATH" 2>/dev/null || true)
    if [[ -n "$fs" && "$fs" != "vfat" && "$fs" != "msdos" ]]; then
        warn "Attenzione: il filesystem è '$fs'. GDEMU richiede una SD formattata in FAT32."
    fi
    scan_sd
}

set_menu_engine() {
    local engine="${1:-}"
    [[ "$engine" == "gdmenu" || "$engine" == "openmenu" ]] || die "Engine non valido. Usa 'gdmenu' oppure 'openmenu'."
    MENU_ENGINE="$engine"
    save_config
    ok "Menu engine impostato a: $engine"
    [[ "$engine" == "openmenu" ]] && openmenu_warning
    return 0
}

openmenu_warning() {
    warn "ATTENZIONE: il supporto OpenMenu è sperimentale e NON ancora funzionante."
    warn "OpenMenu legge la lista giochi (OPENMENU.INI) dal proprio disco nella cartella 01,"
    warn "che SDream non è ancora in grado di rigenerare: i giochi non comparirebbero nel menu."
    warn "Per un uso reale torna a GDMenu con: $0 set-menu gdmenu"
}

scan_sd() {
    require_sd
    local quiet="${1:-}"
    [[ -z "$quiet" ]] && msg "Scansione della SD Card in corso..."

    local tmp_list="$TEMP_DIR/games_list"
    : > "$tmp_list"

    local d dir img type title size
    while IFS= read -r d; do
        dir="$SD_PATH/$d"
        img=$(find_image_in_dir "$dir") || continue
        type="${img##*.}"; type="${type^^}"
        if [[ "$d" == "01" ]]; then
            title="[MENU] $(head -n 1 "$dir/name.txt" 2>/dev/null | tr -d '\r\n' || true)"
        else
            title=$(game_title "$dir")
        fi
        size=$(du -sk "$dir" | awk '{print $1 * 1024}')
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$d" "$dir" "$title" "$type" \
            "$size" "$(format_size "$size")" "$img" >> "$tmp_list"
    done < <(list_game_dirs)

    cp "$tmp_list" "$GAMES_LIST_FILE"

    local pending
    pending=$(find "$SD_PATH" -mindepth 1 -maxdepth 1 -type d -name '.sdream_*' 2>/dev/null | wc -l)
    (( pending > 0 )) && warn "Trovate $pending cartelle di operazioni interrotte: verranno sistemate al prossimo 'add', 'reorder' o 'menu'."

    if [[ -z "$quiet" ]]; then
        local count
        count=$(awk -F'|' '$1 != "01"' "$GAMES_LIST_FILE" | wc -l)
        ok "Trovati $count giochi nella SD Card."
    fi
    return 0
}

list_games() {
    scan_sd quiet
    if [[ ! -s "$GAMES_LIST_FILE" ]]; then
        warn "Nessun gioco trovato sulla SD."
        return 0
    fi
    echo ""
    printf "${BOLD}${CYAN}%-5s %-42s %-10s %-6s${NC}\n" "#" "TITOLO" "DIM." "TIPO"
    printf '%0.s─' {1..67}; echo ""
    local number path title type size size_str file count=0
    while IFS='|' read -r number path title type size size_str file; do
        printf "%-5s %-42s %-10s %-6s\n" "$number" "${title:0:40}" "$size_str" "$type"
        [[ "$number" != "01" ]] && count=$(( count + 1 ))
    done < "$GAMES_LIST_FILE"
    echo ""
    ok "Totale: $count giochi"
    local free
    free=$(df -h --output=avail "$SD_PATH" 2>/dev/null | tail -n 1 | tr -d ' ' || true)
    [[ -n "$free" ]] && msg "Spazio libero sulla SD: $free"
    return 0
}

add_game() {
    require_sd_rw
    local file="$1"
    [[ -f "$file" ]] || die "File non trovato: '$file'"
    file=$(readlink -f "$file")
    recover_pending
    build_dup_index

    msg "Aggiunta di '$(basename "$file")'..."
    local rc=0
    add_source "$file" || rc=$?
    (( rc == 1 )) && die "Impossibile aggiungere il gioco."
    (( rc == 3 )) && die "L'archivio non contiene giochi Dreamcast."
    (( rc == 0 )) && update_menu
    sync_sd
    scan_sd quiet
    return 0
}

add_folder() {
    require_sd_rw
    local source_dir="${1%/}"
    [[ -d "$source_dir" ]] || die "Cartella sorgente non valida: '$source_dir'"
    source_dir=$(readlink -f "$source_dir")
    local sd_real
    sd_real=$(readlink -f "$SD_PATH")

    recover_pending
    msg "Analisi di '$source_dir'..."

    local -a units=()
    local f
    mapfile -d '' units < <(collect_images "$source_dir" "$sd_real" archivi)

    local total=${#units[@]}
    (( total == 0 )) && die "Nessuna immagine Dreamcast trovata in '$source_dir'."

    ok "Trovati $total file da importare (immagini, CHD o archivi)."
    echo ""
    build_dup_index

    local added=0 skipped=0 failed=0 ignored=0 i rc
    local -a failed_list=()
    for (( i = 0; i < total; i++ )); do
        f="${units[$i]}"
        msg "[$(( i + 1 ))/$total] ${f#"$source_dir"/}"
        rc=0
        add_source "$f" || rc=$?
        case $rc in
            0) added=$(( added + 1 )) ;;
            2) skipped=$(( skipped + 1 )) ;;
            3) ignored=$(( ignored + 1 )) ;;
            *) sd_is_readonly && sd_fail
               failed=$(( failed + 1 )); failed_list+=("${f#"$source_dir"/}") ;;
        esac
    done

    echo ""
    ok "Importati: $added"
    (( skipped > 0 )) && warn "Già presenti (saltati): $skipped"
    (( ignored > 0 )) && warn "Archivi senza giochi Dreamcast (ignorati): $ignored"
    if (( failed > 0 )); then
        warn "Non importati: $failed"
        for f in "${failed_list[@]}"; do warn "  - $f"; done
    fi
    (( added > 0 )) && update_menu
    sync_sd
    scan_sd quiet
    return 0
}

remove_game() {
    require_sd_rw
    local folder
    folder=$(parse_num "${1:-}")
    [[ "$folder" == "01" ]] && die "La cartella 01 contiene il menu e non può essere rimossa."
    local dir="$SD_PATH/$folder"
    [[ -d "$dir" ]] || die "Nessun gioco nella cartella $folder."

    local title
    title=$(game_title "$dir")
    warn "Rimozione: [$folder] $title"
    rm -rf -- "$dir"
    ok "Gioco rimosso."
    update_menu
    sync_sd
    scan_sd quiet
    msg "Suggerimento: usa '$0 reorder' per eliminare il buco nella numerazione."
}

# Cancella tutti i giochi dalla SD (cartelle 02, 03, ...). Il menu (01) e
# GDEMU.ini restano: la SD è subito pronta per nuovi 'add'.
# Chiede di digitare CANCELLA; con --yes non chiede (per uso negli script).
remove_all_games() {
    require_sd_rw
    local -a dirs=()
    mapfile -t dirs < <(list_game_dirs | awk '$0 != "01"')
    if (( ${#dirs[@]} == 0 )); then
        ok "Nessun gioco sulla SD."
        return 0
    fi

    local d total=0
    for d in "${dirs[@]}"; do
        total=$(( total + $(du -sk "$SD_PATH/$d" | awk '{print $1}') ))
    done
    echo ""
    warn "ATTENZIONE: verranno cancellati TUTTI i ${#dirs[@]} giochi della SD ($(format_size $(( total * 1024 ))))."
    warn "Il menu (cartella 01) e GDEMU.ini restano. L'operazione non si può annullare."

    if [[ "${1:-}" != "--yes" ]]; then
        [[ -t 0 ]] || die "Conferma impossibile senza terminale: usa '$0 remove-all --yes'."
        local answer=""
        read -r -p "Per confermare scrivi CANCELLA (in maiuscolo) e premi Invio: " answer || true
        if [[ "$answer" != "CANCELLA" ]]; then
            ok "Annullato: nessun gioco cancellato."
            return 0
        fi
    fi

    msg "Cancellazione in corso..."
    for d in "${dirs[@]}"; do
        rm -rf -- "${SD_PATH:?}/$d" 2>/dev/null || sd_fail "$SD_PATH/$d"
    done
    # Residui di operazioni interrotte
    find "$SD_PATH" -mindepth 1 -maxdepth 1 -type d -name '.sdream_*' -exec rm -rf {} + 2>/dev/null || true
    if (( ${#dirs[@]} == 1 )); then ok "Cancellato 1 gioco."; else ok "Cancellati ${#dirs[@]} giochi."; fi
    update_menu
    sync_sd
    scan_sd quiet
}

rename_game() {
    require_sd_rw
    local folder
    folder=$(parse_num "${1:-}")
    local new_title="${2:-}"
    [[ -n "$new_title" ]] || die "Uso: $0 rename <numero> \"Nuovo titolo\""
    [[ "$folder" == "01" ]] && die "La cartella 01 contiene il menu."
    local dir="$SD_PATH/$folder"
    [[ -d "$dir" ]] || die "Nessun gioco nella cartella $folder."

    local old
    old=$(game_title "$dir")
    info_set "$dir" Title "$new_title"
    info_set "$dir" TitleSource "manuale"
    write_name_txt "$dir" "$new_title"
    ok "Rinominato: '$old' → '$new_title'"
    update_menu
    sync_sd
}

# Rinumera le cartelle 02, 03, ... senza buchi. Usa solo rinomine (mv),
# quindi è istantaneo anche con centinaia di GB sulla SD.
reorder_games() {
    require_sd_rw
    recover_pending
    msg "Riordinamento delle cartelle..."

    local -a dirs=()
    mapfile -t dirs < <(list_game_dirs | awk '$0 != "01"')

    local i=2 d target moved=0
    for d in "${dirs[@]}"; do
        target=$(format_folder_num "$i")
        if [[ "$d" != "$target" ]]; then
            mv -- "$SD_PATH/$d" "$SD_PATH/.sdream_reorder_$target"
            echo "  $d → $target"
            moved=$(( moved + 1 ))
        fi
        i=$(( i + 1 ))
    done
    recover_pending 2>/dev/null   # seconda fase: .sdream_reorder_NN → NN

    if (( moved == 0 )); then
        ok "Numerazione già continua, nessuna modifica."
        return 0
    fi
    ok "Riordinamento completato ($moved cartelle)."
    update_menu
    sync_sd
    scan_sd quiet
}

# Rinumera i giochi in ordine alfabetico di titolo (02 = primo).
# A parità di titolo (giochi su più dischi) ordina per numero di disco.
# Come 'reorder' usa solo rinomine: istantaneo anche con SD piene.
sort_games() {
    require_sd_rw
    recover_pending
    msg "Ordinamento alfabetico dei giochi..."

    local -a dirs=()
    local d title disc
    while IFS= read -r d; do
        [[ "$d" == "01" ]] && continue
        title=$(menu_title "$(game_title "$SD_PATH/$d")")
        disc=$(info_get "$SD_PATH/$d" Disc); disc="${disc%%/*}"
        [[ "$disc" =~ ^[0-9]+$ ]] || disc=1
        printf '%s\t%05d\t%s\n' "$title" "$(( 10#$disc ))" "$d"
    done < <(list_game_dirs) > "$TEMP_DIR/sort_list"
    mapfile -t dirs < <(LC_ALL=C sort -t $'\t' -k1,1 -k2,2 -k3,3n "$TEMP_DIR/sort_list" | cut -f3)

    local i=2 target moved=0
    for d in "${dirs[@]}"; do
        target=$(format_folder_num "$i")
        if [[ "$d" != "$target" ]]; then
            mv -- "$SD_PATH/$d" "$SD_PATH/.sdream_reorder_$target"
            moved=$(( moved + 1 ))
        fi
        i=$(( i + 1 ))
    done
    recover_pending 2>/dev/null   # seconda fase: .sdream_reorder_NN → NN

    if (( moved == 0 )); then
        ok "I giochi sono già in ordine alfabetico."
        return 0
    fi
    ok "Ordinamento completato ($moved cartelle spostate)."
    update_menu
    sync_sd
    list_games
}

# Cerca un gioco per titolo (senza distinguere maiuscole e punteggiatura)
search_games() {
    local query="$*"
    [[ -n "$query" ]] || die "Uso: $0 search <testo da cercare>"
    scan_sd quiet
    local q qk number path title type size size_str file found=0
    q="${query,,}"; qk=$(title_key "$query")
    while IFS='|' read -r number path title type size size_str file; do
        [[ "$number" == "01" ]] && continue
        if [[ "${title,,}" == *"$q"* || ( -n "$qk" && "$(title_key "$title")" == *"$qk"* ) ]]; then
            if (( found == 0 )); then
                echo ""
                printf "${BOLD}${CYAN}%-5s %-42s %-10s %-6s${NC}\n" "#" "TITOLO" "DIM." "TIPO"
                printf '%0.s─' {1..67}; echo ""
            fi
            printf "%-5s %-42s %-10s %-6s\n" "$number" "${title:0:40}" "$size_str" "$type"
            found=$(( found + 1 ))
        fi
    done < "$GAMES_LIST_FILE"
    echo ""
    if (( found == 0 )); then
        warn "Nessun gioco trovato per '$query'."
    else
        ok "Trovati: $found"
    fi
    return 0
}

# Converte cartelle con nomi non numerici (es. "Sonic Adventure") in cartelle
# numerate in coda a quelle esistenti, preservando i titoli.
convert_to_numbered() {
    require_sd_rw
    recover_pending
    msg "Conversione delle cartelle non numeriche..."

    local -a dirs=()
    mapfile -d '' dirs < <(find "$SD_PATH" -mindepth 1 -maxdepth 1 -type d -print0 | sort -zV)

    local dir name num folder converted=0
    for dir in "${dirs[@]}"; do
        name=$(basename "$dir")
        [[ "$name" =~ ^[0-9]+$ ]] && continue
        [[ "$name" == .* || "$name" == "System Volume Information" || "$name" == 'RECYCLER' || "$name" == '$RECYCLE.BIN' ]] && continue
        if ! find_image_in_dir "$dir" > /dev/null; then
            warn "  '$name': nessuna immagine trovata, ignorata."
            continue
        fi
        num=$(get_next_number)
        folder=$(format_folder_num "$num")
        mv -- "$dir" "$SD_PATH/$folder"
        dir="$SD_PATH/$folder"
        if is_generic_title "$(info_get "$dir" Title)"; then
            info_set "$dir" Title "$(clean_title "$name.x")"
        fi
        [[ -f "$dir/name.txt" ]] || write_name_txt "$dir" "$(info_get "$dir" Title)"
        echo "  $name → $folder"
        converted=$(( converted + 1 ))
    done

    if (( converted == 0 )); then
        ok "Nessuna cartella da convertire."
        return 0
    fi
    ok "Convertite $converted cartelle."
    warn "Nota: i file immagine non sono stati rinominati; se un gioco non parte, rimuovilo e aggiungilo di nuovo con 'add'."
    update_menu
    sync_sd
    scan_sd quiet
}

fix_titles() {
    require_sd_rw
    msg "Verifica e riparazione dei titoli..."
    local d dir t fixed=0 okc=0
    while IFS= read -r d; do
        [[ "$d" == "01" ]] && continue
        dir="$SD_PATH/$d"
        find_image_in_dir "$dir" > /dev/null || continue
        local old
        old=$(info_get "$dir" Title)
        if is_replaceable_title "$dir" "$old" && [[ "$(info_get "$dir" IPBin)" != "not found" ]]; then
            apply_ipbin "$dir" || true
        fi
        t=$(info_get "$dir" Title)
        if is_generic_title "$t"; then
            t=$(game_title "$dir")
            info_set "$dir" Title "$t"
        fi
        if [[ "$t" == "$old" ]]; then
            [[ -f "$dir/name.txt" ]] || write_name_txt "$dir" "$t"
            okc=$(( okc + 1 ))
            continue
        fi
        write_name_txt "$dir" "$t"
        echo -e "  ${YELLOW}$d${NC}: ${old:-—} → ${GREEN}$t${NC}"
        fixed=$(( fixed + 1 ))
    done < <(list_game_dirs)
    echo ""
    ok "OK: $okc   Corretti: $fixed"
    (( fixed > 0 )) && update_menu
    return 0
}

# ── Menu ─────────────────────────────────────────────────────────────────────
update_menu() {
    if [[ "$MENU_ENGINE" == "openmenu" ]]; then
        openmenu_warning
        return 0
    fi
    update_gdmenu_list
}

# Rigenera LIST.INI dentro 01/track01.iso, come fa GD MENU Card Manager.
# Non serve più sudo: il contenuto dell'ISO viene estratto con isoinfo.
update_gdmenu_list() {
    require_sd_rw
    local iso="$SD_PATH/01/track01.iso"
    [[ -f "$iso" ]] || die "01/track01.iso non trovato: esegui prima '$0 init'."
    require_tool isoinfo genisoimage
    local mkiso=""
    command -v genisoimage &>/dev/null && mkiso="genisoimage"
    [[ -z "$mkiso" ]] && command -v mkisofs &>/dev/null && mkiso="mkisofs"
    [[ -n "$mkiso" ]] || die "genisoimage non trovato. Installa con: sudo apt install genisoimage"

    recover_pending
    msg "Aggiornamento del menu GDMenu..."

    local work="$TEMP_DIR/gdmenu_iso"
    rm -rf "$work"; mkdir -p "$work"

    # Estrae i file esistenti dell'ISO (tranne LIST.INI, che viene rigenerato)
    local p name
    while IFS= read -r p; do
        [[ "$p" == *';'* ]] || continue          # le directory non hanno ";1"
        name="${p#/}"; name="${name%;*}"
        [[ "$name" == */* || "${name^^}" == "LIST.INI" ]] && continue
        isoinfo -i "$iso" -x "$p" > "$work/${name^^}"
    done < <(isoinfo -i "$iso" -f 2>/dev/null)
    [[ -f "$work/GDEMUNFO.TXT" ]] || printf 'Generated using SDREAM v%s' "$VERSION" > "$work/GDEMUNFO.TXT"

    local ini="$work/LIST.INI" count=0
    {
        printf '[GDMENU]\r\n'
        printf '01.name=GDMENU\r\n01.disc=1/1\r\n01.vga=1\r\n01.region=JUE\r\n'
        printf '01.version=V0.6.0\r\n01.date=20160812\r\n\r\n'
    } > "$ini"

    local d dir title region vga version date disc
    while IFS= read -r d; do
        [[ "$d" == "01" ]] && continue
        dir="$SD_PATH/$d"
        find_image_in_dir "$dir" > /dev/null || { warn "  $d: nessuna immagine, esclusa dal menu."; continue; }
        [[ -f "$dir/info.txt" ]] || info_set "$dir" Original "$(basename "$(find_image_in_dir "$dir")")"
        ensure_metadata "$dir"

        local full
        full=$(game_title "$dir")
        if [[ "$(head -n 1 "$dir/name.txt" 2>/dev/null | tr -d '\r\n' || true)" != "$full" ]]; then
            write_name_txt "$dir" "$full"
        fi
        title=$(menu_title "$full")
        [[ -z "$title" ]] && title="GAME $d"
        region=$(info_get "$dir" Region);   [[ "$region" =~ ^[JUE]+$ ]] || region="JUE"
        vga=$(info_get "$dir" VGA);         [[ "$vga" == "0" || "$vga" == "1" ]] || vga=1
        version=$(info_get "$dir" Version); [[ -n "$version" ]] || version="V1.000"
        date=$(info_get "$dir" Date);       [[ "$date" =~ ^[0-9]{8}$ ]] || date="20000101"
        disc=$(info_get "$dir" Disc);       [[ "$disc" =~ ^[0-9]+/[0-9]+$ ]] || disc="1/1"

        printf '%s.name=%s\r\n%s.disc=%s\r\n%s.vga=%s\r\n%s.region=%s\r\n%s.version=%s\r\n%s.date=%s\r\n\r\n' \
            "$d" "$title" "$d" "$disc" "$d" "$vga" "$d" "$region" "$d" "$version" "$d" "$date" >> "$ini"
        echo "  → $d: $title  [$region]"
        count=$(( count + 1 ))
    done < <(list_game_dirs)

    local new_iso="$TEMP_DIR/track01.iso"
    if ! "$mkiso" -quiet -V GDMENU -input-charset default -o "$new_iso" "$work" 2> "$TEMP_DIR/iso_err"; then
        cat "$TEMP_DIR/iso_err" >&2
        die "Creazione della nuova track01.iso fallita: il menu sulla SD NON è stato modificato."
    fi
    local sectors=$(( $(file_size "$new_iso") / 2048 ))
    (( sectors > 300 )) && warn "Attenzione: track01.iso molto grande ($sectors settori), potrebbe non funzionare."

    # Sostituzione sicura: copia accanto e poi rinomina
    cp -- "$new_iso" "$iso.new" 2>/dev/null || { rm -f "$iso.new" 2>/dev/null; sd_fail "$iso"; }
    mv -f -- "$iso.new" "$iso" 2>/dev/null || sd_fail "$iso"
    ok "Menu GDMenu aggiornato: $count giochi."
}

# ── Installazione menu ───────────────────────────────────────────────────────
install_gdmenu() {
    local archive
    archive=$(find_asset gdmenu.tar.gz) || die "gdmenu.tar.gz non trovato.
  Mettilo in una di queste cartelle: $SCRIPT_DIR, $PWD oppure $CONFIG_DIR
  Scaricalo con: wget https://www.rymstudio.it/sdream/gdmenu.tar.gz"

    msg "Installazione di GDMenu da $archive..."
    local x="$TEMP_DIR/gdmenu_extract"
    mkdir -p "$x"
    tar -xzf "$archive" -C "$x" --no-same-owner || die "Estrazione di $archive fallita."
    [[ -f "$x/01/disc.gdi" && -f "$x/01/track01.iso" ]] || die "Archivio non valido: manca 01/disc.gdi o 01/track01.iso."

    mkdir -p "$SD_PATH/01"
    find "$SD_PATH/01" -mindepth 1 -delete
    cp -r -- "$x/01/." "$SD_PATH/01/"
    chmod -R u+w "$SD_PATH/01" 2>/dev/null || true
    ok "GDMenu installato nella cartella 01."
}

install_openmenu() {
    local archive=""
    archive=$(find_asset openmenu.zip || find_asset openmenu.tar.gz) || die "openmenu.zip / openmenu.tar.gz non trovato."
    msg "Installazione di OpenMenu da $archive..."
    local x="$TEMP_DIR/openmenu_extract" src
    mkdir -p "$x"
    if [[ "$archive" == *.zip ]]; then
        require_tool unzip
        unzip -q "$archive" -d "$x" || die "Estrazione fallita."
    else
        tar -xzf "$archive" -C "$x" --no-same-owner || die "Estrazione fallita."
    fi
    src=$(find "$x" -maxdepth 2 -type d -name 01 -print -quit)
    [[ -n "$src" ]] || src="$x"
    mkdir -p "$SD_PATH/01"
    find "$SD_PATH/01" -mindepth 1 -delete
    cp -r -- "$src/." "$SD_PATH/01/"
    ok "OpenMenu copiato nella cartella 01."
    openmenu_warning
}

# Se in 01 c'è un gioco (e non il menu), lo sposta per far posto al menu
free_slot_01() {
    local dir="$SD_PATH/01"
    [[ -d "$dir" ]] || return 0
    local name
    name=$(head -n 1 "$dir/name.txt" 2>/dev/null | tr -d '\r\n' || true)
    if [[ "${name^^}" == "GDMENU" || "${name^^}" == "OPENMENU" ]]; then return 0; fi
    if [[ -f "$dir/track01.iso" ]] && isoinfo -i "$dir/track01.iso" -f 2>/dev/null | grep -qi 'LIST.INI'; then
        return 0
    fi
    find_image_in_dir "$dir" > /dev/null || return 0
    local target
    target=$(format_folder_num "$(get_next_number)")
    warn "La cartella 01 contiene un gioco: lo sposto in $target."
    mv -- "$dir" "$SD_PATH/$target"
}

create_gdemu_ini() {
    local ini="$SD_PATH/GDEMU.ini"
    # Le versioni precedenti di SDream scrivevano chiavi non riconosciute da GDEMU
    if [[ -f "$ini" ]] && ! grep -q 'FastBootS' "$ini"; then
        msg "GDEMU.ini già presente, lo lascio invariato."
        return 0
    fi
    # reset_goto = 1 → premendo reset si torna al menu (slot 01)
    printf 'open_time = 150\r\ndetect_time = 50\r\nreset_goto = 1\r\n' > "$ini"
    ok "GDEMU.ini creato."
}

init_sd() {
    require_sd_rw
    msg "Inizializzazione della SD Card ($MENU_ENGINE)..."
    recover_pending
    free_slot_01
    if [[ "$MENU_ENGINE" == "openmenu" ]]; then install_openmenu; else install_gdmenu; fi
    create_gdemu_ini
    update_menu
    sync_sd
    ok "Inizializzazione completata!"
    scan_sd quiet
}

migrate_menu() {
    set_menu_engine "${1:-}"
    warn "Esegui ora '$0 init' per installare il nuovo menu nella cartella 01."
}

read_ipbin_cmd() {
    require_sd_rw
    local folder dir
    folder=$(parse_num "${1:-}")
    dir="$SD_PATH/$folder"
    [[ -d "$dir" ]] || die "Cartella non trovata: $dir"
    msg "Lettura IP.BIN da $folder..."
    local data
    data=$(read_ipbin "$dir")
    [[ -n "$data" ]] || die "IP.BIN non trovato o non leggibile in questa cartella."
    local k v
    while IFS='=' read -r k v; do
        printf "  ${CYAN}%-10s${NC} %s\n" "$k:" "$v"
    done <<< "$data"
    apply_ipbin "$dir" force || true
    write_name_txt "$dir" "$(info_get "$dir" Title)"
    ok "info.txt aggiornato con i dati IP.BIN."
    update_menu
    sync_sd
}

set_vga() {
    require_sd_rw
    local folder dir v="${2:-}"
    folder=$(parse_num "${1:-}")
    dir="$SD_PATH/$folder"
    [[ -d "$dir" ]] || die "Cartella non trovata: $dir"
    [[ "$v" == "0" || "$v" == "1" ]] || die "Il valore VGA deve essere 0 (TV/CRT) o 1 (VGA)."
    ensure_metadata "$dir"
    info_set "$dir" VGA "$v"
    ok "Cartella $folder impostata su: $([[ "$v" == "1" ]] && echo "VGA (480p)" || echo "TV/CRT (480i)")"
    update_menu
    sync_sd
}

# Smonta la SD in modo sicuro (evita la corruzione del filesystem FAT)
eject_sd() {
    require_sd
    local dev disk
    dev=$(sd_device)
    [[ -n "$dev" ]] || die "Impossibile determinare il dispositivo della SD."
    sync_sd
    require_tool udisksctl udisks2
    udisksctl unmount -b "$dev" > /dev/null || die "Smontaggio fallito: chiudi i programmi che usano la SD (file manager, terminali aperti in quella cartella) e riprova."
    disk=$(lsblk -no PKNAME "$dev" 2>/dev/null | head -n 1 || true)
    if [[ -n "$disk" ]]; then
        udisksctl power-off -b "/dev/$disk" > /dev/null 2>&1 || true
    fi
    ok "SD smontata: ora puoi estrarla in sicurezza."
}

show_status() {
    echo ""
    echo -e "${BOLD}${CYAN}  SDREAM v${VERSION} — Stato${NC}"
    echo -e "  ─────────────────────────────────────────"
    if [[ -n "$SD_PATH" && -d "$SD_PATH" ]]; then
        echo -e "  ${GREEN}SD Card:${NC}       $SD_PATH"
        echo -e "  ${GREEN}Spazio libero:${NC} $(df -h --output=avail "$SD_PATH" | tail -n 1 | tr -d ' ')"
        local fs
        fs=$(findmnt -no FSTYPE -T "$SD_PATH" 2>/dev/null || true)
        [[ -n "$fs" ]] && echo -e "  ${GREEN}Filesystem:${NC}    $fs ($(sd_device))"
        if sd_is_readonly; then
            echo -e "  ${RED}Stato:${NC}         SOLA LETTURA — probabile filesystem danneggiato, esegui fsck.fat"
        fi
    else
        echo -e "  ${YELLOW}SD Card:${NC}       non impostata o non montata (${SD_PATH:-—})"
    fi
    echo -e "  ${GREEN}Menu engine:${NC}   $MENU_ENGINE"
    local a
    if a=$(find_asset gdmenu.tar.gz); then
        echo -e "  ${GREEN}gdmenu.tar.gz:${NC} $a"
    else
        echo -e "  ${YELLOW}gdmenu.tar.gz:${NC} non trovato"
    fi
    if [[ -n "$SD_PATH" && -f "$SD_PATH/01/track01.iso" ]]; then
        echo -e "  ${GREEN}Cartella 01:${NC}   menu installato"
    elif [[ -n "$SD_PATH" && -d "$SD_PATH" ]]; then
        echo -e "  ${YELLOW}Cartella 01:${NC}   menu non installato (esegui 'init')"
    fi
    local t missing=""
    for t in isoinfo genisoimage python3; do command -v "$t" &>/dev/null || missing+=" $t"; done
    [[ -n "$missing" ]] && echo -e "  ${RED}Mancano:${NC}      $missing  (sudo apt install genisoimage python3)"
    if command -v chdman &>/dev/null; then
        echo -e "  ${GREEN}CHD:${NC}           supportati (chdman)"
    else
        echo -e "  ${YELLOW}CHD:${NC}           non supportati (sudo apt install mame-tools)"
    fi
    if command -v 7z &>/dev/null; then
        echo -e "  ${GREEN}Archivi:${NC}       zip, 7z, rar (7z)"
    elif command -v unzip &>/dev/null; then
        echo -e "  ${YELLOW}Archivi:${NC}       solo zip (sudo apt install p7zip-full per 7z e rar)"
    else
        echo -e "  ${YELLOW}Archivi:${NC}       non supportati (sudo apt install p7zip-full)"
    fi
    echo ""
}

show_help() {
    echo -e "${BOLD}${CYAN}  SDREAM v${VERSION}${NC} — Gestore immagini Dreamcast per GDEMU"
    echo -e "  by B3LZ3BU · rymstudio 2025-2026 https://www.rymstudio.it"
    echo ""
    echo -e "${BOLD}  Gestione SD Card:${NC}"
    printf "  ${GREEN}%-30s${NC} %s\n" "set-sd <percorso>"         "Imposta la directory della SD Card"
    printf "  ${GREEN}%-30s${NC} %s\n" "init"                      "Installa GDMenu nella cartella 01 e crea GDEMU.ini"
    printf "  ${GREEN}%-30s${NC} %s\n" "scan"                      "Scansiona la SD Card"
    printf "  ${GREEN}%-30s${NC} %s\n" "list"                      "Mostra la lista dei giochi"
    printf "  ${GREEN}%-30s${NC} %s\n" "status"                    "Mostra la configurazione corrente"
    printf "  ${GREEN}%-30s${NC} %s\n" "eject"                     "Smonta la SD in sicurezza prima di estrarla"
    echo ""
    echo -e "${BOLD}  Gestione giochi:${NC}"
    printf "  ${GREEN}%-30s${NC} %s\n" "add <file>"                "Aggiunge un gioco (.gdi .cdi .ccd .mds .iso .chd .zip .7z .rar)"
    printf "  ${GREEN}%-30s${NC} %s\n" "add-folder <cartella>"     "Aggiunge tutti i giochi di una cartella (anche sottocartelle)"
    printf "  ${GREEN}%-30s${NC} %s\n" "remove <numero>"           "Rimuove un gioco"
    printf "  ${GREEN}%-30s${NC} %s\n" "remove-all"                "Cancella TUTTI i giochi (chiede conferma)"
    printf "  ${GREEN}%-30s${NC} %s\n" "rename <numero> \"Nome\""  "Rinomina un gioco nel menu"
    printf "  ${GREEN}%-30s${NC} %s\n" "search <testo>"            "Cerca un gioco per titolo"
    printf "  ${GREEN}%-30s${NC} %s\n" "sort"                      "Ordina i giochi alfabeticamente"
    printf "  ${GREEN}%-30s${NC} %s\n" "reorder"                   "Rinumera le cartelle senza buchi"
    printf "  ${GREEN}%-30s${NC} %s\n" "numbered"                  "Converte cartelle con nome in cartelle numerate"
    printf "  ${GREEN}%-30s${NC} %s\n" "fix-titles"                "Ripara titoli mancanti o non validi"
    printf "  ${GREEN}%-30s${NC} %s\n" "read-ipbin <numero>"       "Rilegge titolo/regione/VGA dall'IP.BIN del gioco"
    printf "  ${GREEN}%-30s${NC} %s\n" "set-vga <numero> <0|1>"    "Imposta flag VGA (1) o TV/CRT (0)"
    printf "  ${GREEN}%-30s${NC} %s\n" "menu"                      "Rigenera il menu GDMenu"
    echo ""
    echo -e "${BOLD}  Esempi:${NC}"
    echo "    $0 set-sd /media/\$USER/DREAMCAST"
    echo "    $0 init"
    echo "    $0 add-folder ~/Giochi/Dreamcast"
    echo "    $0 rename 04 \"Street Fighter III 3rd Strike\""
    echo ""
    echo -e "${BOLD}  Note:${NC}"
    echo "    · Non serve più sudo per nessun comando"
    echo "    · La cartella 01 è riservata al menu"
    echo "    · gdmenu.tar.gz va messo accanto allo script, nella cartella corrente o in ~/.gdemu_mini"
    echo "    · Dipendenze: genisoimage (fornisce anche isoinfo), python3"
    echo "    · Facoltative: mame-tools (CHD), p7zip-full (archivi zip/7z/rar)"
    echo ""
}

# ── Dispatcher ───────────────────────────────────────────────────────────────
if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
    warn "Nota: da SDream 1.5 sudo non è più necessario."
fi

cmd="${1:-help}"
shift || true
case "$cmd" in
    set-sd)      [[ -n "${1:-}" ]] || die "Percorso non specificato."; set_sd "$1" ;;
    set-menu)    set_menu_engine "${1:-}" ;;
    migrate)     migrate_menu "${1:-}" ;;
    init)        init_sd ;;
    scan)        scan_sd ;;
    list)        list_games ;;
    status)      show_status ;;
    eject)       eject_sd ;;
    add)         [[ -n "${1:-}" ]] || die "File non specificato."; add_game "$1" ;;
    add-folder)  [[ -n "${1:-}" ]] || die "Cartella non specificata."; add_folder "$1" ;;
    remove)      remove_game "${1:-}" ;;
    remove-all)  remove_all_games "${1:-}" ;;
    rename)      rename_game "${1:-}" "${2:-}" ;;
    reorder)     reorder_games ;;
    sort)        sort_games ;;
    search|find) search_games "$@" ;;
    numbered)    convert_to_numbered ;;
    menu)        require_sd_rw; update_menu; sync_sd ;;
    fix-titles)  fix_titles ;;
    read-ipbin)  read_ipbin_cmd "${1:-}" ;;
    set-vga)     set_vga "${1:-}" "${2:-}" ;;
    help|--help|-h) show_help ;;
    version|--version|-v) echo "SDREAM v$VERSION" ;;
    *)           show_help; die "Comando sconosciuto: '$cmd'" ;;
esac
