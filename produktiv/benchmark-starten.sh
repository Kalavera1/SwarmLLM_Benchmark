#!/usr/bin/env bash
# Benchmark auf der Produktivmaschine: ein eigener, abgeschotteter Docker-Stack
# nur für diesen Lauf, der am Ende wieder vollständig verschwindet.
#
# Ablauf:
#   1. Vorprüfung: Werkzeuge, Docker, Profil gepinnt, freie GPUs, freier RAM,
#      Plattenplatz, keine Reste früherer Läufe. Schlägt etwas fehl, startet nichts.
#   2. Eigener Stack: ein Docker-Netz, ein Volume für die Gewichte, ein vLLM-Container
#      und ein Container für die Testsuite. Alles trägt das Label swarmllm.lauf=<id>;
#      nichts anderes auf der Maschine wird angefasst. Keine Ports nach außen,
#      API-Key nur für diesen Lauf.
#   3. Testsuite laufen lassen und laufend berichten: Server-Phasen, vLLM-Log beim
#      Start, danach regelmäßig ein Puls mit GPU-Last, RAM und Cache-Treffern.
#   4. Aufräumen – auch bei Fehler, Strg+C, Zeitüberschreitung oder abgerissener
#      SSH-Verbindung: Container, Netz, Volume und das Image, falls dieser Lauf es
#      geladen hat.
# Übrig bleibt nur der Log-Ordner produktiv/logs/<lauf-id>-<profil>/.
#
# Aufruf (im Repo-Ordner, auf der Maschine mit den GPUs; über SSH in tmux):
#   produktiv/benchmark-starten.sh <profil> [Optionen]
#   produktiv/benchmark-starten.sh <profil> --trocken   nur prüfen, nichts starten
#   produktiv/benchmark-starten.sh --aufraeumen         Reste abgebrochener Läufe entfernen
#   produktiv/benchmark-starten.sh --hilfe              alle Optionen
# Ausführlich: produktiv/README.md
#
# Bewusst ohne "set -e": Jeder Schritt prüft sein Ergebnis selbst und bricht mit
# einer klaren Meldung ab. Das Aufräumen hängt am EXIT-Trap und läuft immer.
set -uo pipefail

# ---------------------------------------------------------------------------
# Hilfe: alle Optionen mit Standardwerten
# ---------------------------------------------------------------------------
hilfe() {
  cat <<'TEXT'
Aufruf: produktiv/benchmark-starten.sh <profil> [Optionen]

Was gemessen wird
  --bloecke "a b"          Blöcke der Testsuite, Leerzeichen oder Komma (Standard: alle)
  --stufe schnell|voll     Stufe der Testsuite (Standard: schnell)
  --variante NAME          Name für die Ergebnisse, z. B. produktiv-test
  --ohne-kv-offload        KV-Offloading aus (Variante ohne-kv-offload)
  --vergleich-kv-offload   zwei Läufe: erst wie im Profil, dann ohne Offloading
  --weiter                 bei "alle" auch nach fehlgeschlagenem Wächter weitermachen

Wo und womit
  --gpus 0,1               diese GPUs (Nummern wie in nvidia-smi); Standard: die ersten freien
  --modell-cache VOLUME    Gewichte in diesem Docker-Volume ablegen und behalten
  --image-behalten         vLLM-Image nach dem Lauf nicht löschen
  --cpus N                 CPU-Kerne für vLLM begrenzen (Standard: keine Grenze)

Grenzen und Schutz
  --max-stunden N          Abbruch und Aufräumen nach N Stunden (Standard: 12)
  --start-timeout-min N    Server muss nach N Minuten bereit sein, inkl. Download (Standard: 180)
  --ram-reserve-gb N       so viel freier RAM bleibt für den Produktivbetrieb (Standard: 16)
  --ram-min-gb N           RAM-Bedarf statt HOST_RAM_MIN_GB aus dem Profil

Bedienung
  --log-ordner DIR         Basisordner für die Logs (Standard: produktiv/logs)
  --trocken                nur prüfen und den Plan zeigen, nichts starten
  --ja                     ohne Rückfrage starten (nötig ohne Terminal, z. B. mit nohup)
  --aufraeumen             Reste abgebrochener Läufe entfernen (Container, Netze, Volumes)
  --hilfe                  diese Hilfe

Rückgabewerte: 0 fertig, 1 Vorprüfung oder Abbruch, 2 Aufruf falsch, 3 Server startet nicht,
4 Testsuite meldet Fehler, 5 maximale Laufzeit erreicht, 129/130/143 Verbindung weg/Strg+C/TERM
TEXT
}

# ---------------------------------------------------------------------------
# Standardwerte. TAKT (Abfrage beim Start), PULS (Bericht während der Messung)
# und die GPU-Belegungsgrenze lassen sich per Umgebung ändern – für die
# Selbsttests und für Maschinen mit Monitor an einer Karte.
# ---------------------------------------------------------------------------
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFIL=""
BLOECKE=(alle)
STUFE=schnell
VARIANTE=""
OHNE_KV=0
VERGLEICH=0
WEITER=0
GPU_WAHL=""
MODELL_CACHE=""
IMAGE_BEHALTEN=0
CPUS=""
MAX_STUNDEN=12
START_MIN=180
RAM_RESERVE_GB=16
RAM_MIN_GB=""
LOG_BASIS="$REPO/produktiv/logs"
TROCKEN=0
JA=0
AUFRAEUMEN=0
TAKT="${PRODUKTIV_TAKT_S:-10}"
PULS="${PRODUKTIV_PULS_S:-60}"
GPU_BELEGT_MAX_MIB="${GPU_BELEGT_MAX_MIB:-2048}"
SPERRE="${XDG_RUNTIME_DIR:-/tmp}/swarmllm-produktiv.lock"
LABEL=swarmllm.lauf
# Puffer für das vLLM-Image bei der Platzprüfung: großzügige Annahme, nicht gemessen
IMAGE_PUFFER_GB=40

# ---------------------------------------------------------------------------
# Zustand des Laufs (für Aufräumen und Bericht). Alles vorbelegt, damit der
# EXIT-Trap auch nach einem frühen Abbruch sauber durchläuft.
# ---------------------------------------------------------------------------
LAUF_ID=""
PREFIX=""
NETZ=""
VOLUME=""
SERVER=""
LOG_ORDNER=""
ERGEBNIS_ORDNER=""
VLLM_LOG=""
STATUS_ZIEL=""
ANGEFANGEN=0
SERVER_LAEUFT=0
IMAGE_GEZOGEN=0
AUFGERAEUMT=0
BENCH_FEHLER=0
GEZEIGT=0
KIND=""
LOGGER_PID=""
PULS_PID=""
WAECHTER_PID=""
LAUF_BEGINN=$SECONDS
START_UTC=""
GPU_UUIDS=""
GPU_INDIZES=""
GPU_NAME=""
TREIBER=""
RAM_LIMIT_GB=0
DOCKER_ROOT=""
FEHLER=0
LAUF_KV=()
LAUF_VARIANTE=()

# ---------------------------------------------------------------------------
# Ausgabe: jede Zeile mit Uhrzeit. ja/nein/hinweis für die Prüfpunkte;
# nein zählt Fehler, damit die Vorprüfung alles meldet und erst dann abbricht.
# ---------------------------------------------------------------------------
info() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
abschnitt() { printf '\n[%s] ===== %s =====\n' "$(date +%H:%M:%S)" "$*"; }
ja() { info "  [ok]     $*"; }
hinweis() { info "  [hinweis] $*"; }
nein() {
  info "  [FEHLER] $*"
  FEHLER=$((FEHLER + 1))
}
abbruch() {
  local code=$1
  shift
  nein "$*"
  exit "$code"
}
dauer() {
  if (($1 >= 3600)); then printf '%d h %02d min' $(($1 / 3600)) $((($1 % 3600) / 60)); else printf '%d min %02d s' $(($1 / 60)) $(($1 % 60)); fi
}
kv_text() { if [[ -z "$1" || "$1" =~ ^0+([.]0+)?$ ]]; then echo aus; else echo "$1 GiB"; fi; }

# ---------------------------------------------------------------------------
# Warten, ohne Signale zu blockieren: Bash führt einen Trap erst aus, wenn der
# Befehl im Vordergrund fertig ist. Lange Befehle (Pull, Testsuite) und Pausen
# laufen deshalb im Hintergrund, das Skript wartet mit "wait" – so greift
# Strg+C sofort. 9>&- schließt die Sperre für Kindprozesse (siehe sperren);
# >/dev/null bei sleep, damit ein übrig gebliebenes sleep die Log-Pipe nicht offen hält.
# ---------------------------------------------------------------------------
warte_auf() {
  "$@" 9>&- &
  KIND=$!
  local rc=0
  wait "$KIND" || rc=$?
  KIND=""
  return "$rc"
}
schlafen() {
  sleep "$1" >/dev/null 2>&1 9>&- &
  wait $! 2>/dev/null
}

# ---------------------------------------------------------------------------
# Optionen lesen und prüfen. Werte werden streng geprüft, weil sie in
# Docker-Namen und Befehle eingehen.
# ---------------------------------------------------------------------------
braucht_wert() {
  if [[ $# -lt 2 || -z "$2" ]]; then
    echo "Option $1 braucht einen Wert (siehe --hilfe)." >&2
    exit 2
  fi
}
ist_zahl() { [[ "$1" =~ ^[0-9]+$ ]]; }

BLOECKE_TEXT=""
while (($#)); do
  case "$1" in
    --bloecke) braucht_wert "$@"; BLOECKE_TEXT=$2; shift ;;
    --stufe) braucht_wert "$@"; STUFE=$2; shift ;;
    --variante) braucht_wert "$@"; VARIANTE=$2; shift ;;
    --ohne-kv-offload) OHNE_KV=1 ;;
    --vergleich-kv-offload) VERGLEICH=1 ;;
    --weiter) WEITER=1 ;;
    --gpus) braucht_wert "$@"; GPU_WAHL=$2; shift ;;
    --modell-cache) braucht_wert "$@"; MODELL_CACHE=$2; shift ;;
    --image-behalten) IMAGE_BEHALTEN=1 ;;
    --cpus) braucht_wert "$@"; CPUS=$2; shift ;;
    --max-stunden) braucht_wert "$@"; MAX_STUNDEN=$2; shift ;;
    --start-timeout-min) braucht_wert "$@"; START_MIN=$2; shift ;;
    --ram-reserve-gb) braucht_wert "$@"; RAM_RESERVE_GB=$2; shift ;;
    --ram-min-gb) braucht_wert "$@"; RAM_MIN_GB=$2; shift ;;
    --log-ordner) braucht_wert "$@"; LOG_BASIS=$2; shift ;;
    --trocken) TROCKEN=1 ;;
    --ja) JA=1 ;;
    --aufraeumen) AUFRAEUMEN=1 ;;
    --hilfe | -h) hilfe; exit 0 ;;
    -*) echo "Unbekannte Option: $1 (siehe --hilfe)" >&2; exit 2 ;;
    *)
      if [[ -n "$PROFIL" ]]; then
        echo "Nur ein Profil angeben (schon: $PROFIL, dazu: $1)." >&2
        exit 2
      fi
      PROFIL=$1
      ;;
  esac
  shift
done

aufruf_pruefen() {
  local falsch=()
  if ((!AUFRAEUMEN)); then
    [[ "$PROFIL" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || falsch+=("Profil fehlt oder ungültig: '$PROFIL'")
  fi
  [[ "$STUFE" == schnell || "$STUFE" == voll ]] || falsch+=("--stufe muss schnell oder voll sein")
  [[ -z "$VARIANTE" || "$VARIANTE" =~ ^[a-z0-9][a-z0-9-]*$ ]] || falsch+=("--variante nur aus a-z, 0-9 und -")
  ((OHNE_KV && VERGLEICH)) && falsch+=("--ohne-kv-offload und --vergleich-kv-offload schließen sich aus")
  [[ -z "$GPU_WAHL" || "$GPU_WAHL" =~ ^[0-9]+(,[0-9]+)*$ ]] || falsch+=("--gpus z. B. 0,1")
  [[ -z "$MODELL_CACHE" || "$MODELL_CACHE" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]+$ ]] || falsch+=("--modell-cache ist kein gültiger Volume-Name")
  [[ -z "$CPUS" || "$CPUS" =~ ^[0-9]+([.][0-9]+)?$ ]] || falsch+=("--cpus muss eine Zahl sein")
  local name
  for name in MAX_STUNDEN START_MIN RAM_RESERVE_GB; do
    ist_zahl "${!name}" || falsch+=("$name muss eine ganze Zahl sein: '${!name}'")
  done
  [[ -z "$RAM_MIN_GB" ]] || ist_zahl "$RAM_MIN_GB" || falsch+=("--ram-min-gb muss eine ganze Zahl sein")
  if ist_zahl "$MAX_STUNDEN" && ((MAX_STUNDEN < 1)); then falsch+=("--max-stunden mindestens 1"); fi
  # Blöcke: Name = Datei in bench/bloecke/, damit ein Tippfehler nicht erst nach dem Modellstart auffällt
  if [[ -n "$BLOECKE_TEXT" ]]; then
    read -ra BLOECKE <<<"${BLOECKE_TEXT//,/ }"
  fi
  local block
  for block in "${BLOECKE[@]}"; do
    [[ "$block" == alle ]] && continue
    if [[ ! "$block" =~ ^[a-z0-9_]+$ || "$block" == __init__ || ! -f "$REPO/bench/bloecke/$block.py" ]]; then
      falsch+=("unbekannter Block: '$block'")
    fi
  done
  if ((${#falsch[@]})); then
    printf 'Aufruf falsch: %s\n' "${falsch[@]}" >&2
    echo "Hilfe: produktiv/benchmark-starten.sh --hilfe" >&2
    exit 2
  fi
}
aufruf_pruefen

# ---------------------------------------------------------------------------
# Sperre: nur ein Lauf gleichzeitig auf dieser Maschine. Die Sperre hängt an
# Dateideskriptor 9; Hintergrundprozesse bekommen ihn nicht (9>&-), damit sie
# die Sperre nach einem harten Abbruch nicht festhalten.
# ---------------------------------------------------------------------------
sperren() {
  mkdir -p "$(dirname "$SPERRE")"
  [[ -e "$SPERRE" ]] || : >"$SPERRE"
  if ! exec 9<"$SPERRE"; then
    echo "Sperrdatei $SPERRE nicht lesbar." >&2
    exit 1
  fi
  if ! flock -n 9; then
    echo "Ein anderer Benchmark-Lauf ist auf dieser Maschine aktiv (Sperre $SPERRE)." >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Modus --aufraeumen: entfernt alles mit dem Label swarmllm.lauf – Reste von
# Läufen, die hart beendet wurden (kill -9, Neustart). Images bleiben, weil sie
# auch anderweitig genutzt sein können; der Befehl zeigt sie nur an.
# ---------------------------------------------------------------------------
reste_entfernen() {
  sperren
  abschnitt "Reste früherer Läufe entfernen (Label $LABEL)"
  local container netze volumes
  mapfile -t container < <(docker ps -aq --filter "label=$LABEL")
  mapfile -t netze < <(docker network ls -q --filter "label=$LABEL")
  mapfile -t volumes < <(docker volume ls -q --filter "label=$LABEL")
  if ((${#container[@]})); then
    docker ps -a --filter "label=$LABEL" --format '  {{.Names}} ({{.Status}})'
    docker rm -f "${container[@]}" >/dev/null && ja "${#container[@]} Container entfernt"
  fi
  if ((${#netze[@]})); then
    docker network rm "${netze[@]}" >/dev/null && ja "${#netze[@]} Netz(e) entfernt"
  fi
  if ((${#volumes[@]})); then
    printf '  Volume %s\n' "${volumes[@]}"
    docker volume rm "${volumes[@]}" >/dev/null && ja "${#volumes[@]} Volume(s) entfernt"
  fi
  ((${#container[@]} + ${#netze[@]} + ${#volumes[@]})) || ja "Keine Reste gefunden"
  hinweis "Images werden nicht automatisch gelöscht. Vorhandene vLLM-Images:"
  docker images --digests --filter "reference=*/vllm-openai" --format '    {{.Repository}}@{{.Digest}}  {{.Size}}' 2>/dev/null || true
  hinweis "Bei Bedarf entfernen mit: docker rmi <repository>@<digest>"
}

if ((AUFRAEUMEN)); then
  reste_entfernen
  exit 0
fi

# ---------------------------------------------------------------------------
# Profil laden (dieselben Felder wie bei server/lokal-starten.sh) und
# Vorgabewerte setzen, damit "set -u" nicht über leere Felder stolpert.
# ---------------------------------------------------------------------------
PROFIL_DATEI="$REPO/profiles/$PROFIL/profile.env"
if [[ ! -f "$PROFIL_DATEI" ]]; then
  echo "Profil nicht gefunden: $PROFIL_DATEI" >&2
  exit 2
fi
# shellcheck disable=SC1090
source "$PROFIL_DATEI"
PROFIL_STATUS="${PROFIL_STATUS:-bereit}"
MODEL_ID="${MODEL_ID:-}"
MODEL_REVISION="${MODEL_REVISION:-}"
VLLM_IMAGE="${VLLM_IMAGE:-}"
SERVED_NAME="${SERVED_NAME:-}"
SERVE_ARGS="${SERVE_ARGS:-}"
SERVE_ENV="${SERVE_ENV:-}"
SPEC_CONFIG="${SPEC_CONFIG:-}"
KV_PROFIL="${KV_CPU_OFFLOAD_GB:-}"
ASYNC_SCHEDULING="${ASYNC_SCHEDULING:-1}"
P2P_PFLICHT="${P2P_PFLICHT:-1}"
GPU_ANZAHL="${GPU_ANZAHL:-2}"
DISK_GB="${DISK_GB:-0}"
HOST_RAM_MIN_GB="${HOST_RAM_MIN_GB:-0}"

# Zugangsdaten (Regel 2): nur HF_TOKEN aus benchmark.conf, kein blindes source.
# Den vLLM-Key erzeugt jeder Lauf selbst; er steht nirgends auf der Platte.
KONF="$REPO/benchmark.conf"
[[ -f "$KONF" ]] || KONF="$REPO/.env"
konf_wert() { grep -E "^$1=" "$KONF" 2>/dev/null | tail -1 | cut -d= -f2- | sed -e "s/^[\"']//" -e "s/[\"']$//"; }
HF_TOKEN="$(konf_wert HF_TOKEN)"

# Repo-Stand für Metadaten und lauf-info.txt; "+lokal-geaendert", wenn Dateien
# vom Commit abweichen (dann ist der Commit allein nicht nachvollziehbar)
BENCH_REPO_STAND=$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unbekannt)
if [[ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ]]; then BENCH_REPO_STAND+="+lokal-geaendert"; fi
BENCH_HARDWARE=""
export BENCH_REPO_STAND BENCH_HARDWARE

# Geplante Läufe: Offloading-Wert und Variante je Lauf
if ((VERGLEICH)); then
  LAUF_KV=("$KV_PROFIL" 0)
  LAUF_VARIANTE=("$VARIANTE" "ohne-kv-offload")
elif ((OHNE_KV)); then
  LAUF_KV=(0)
  LAUF_VARIANTE=("${VARIANTE:-ohne-kv-offload}")
else
  LAUF_KV=("$KV_PROFIL")
  LAUF_VARIANTE=("$VARIANTE")
fi

# ---------------------------------------------------------------------------
# Namen für diesen Lauf: Zeit plus Zufall, damit sich zwei Läufe nie in die
# Quere kommen. Alle Docker-Objekte beginnen mit swarmllm-<id>.
# ---------------------------------------------------------------------------
LAUF_ID="$(date +%Y%m%d-%H%M%S)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
PREFIX="swarmllm-$LAUF_ID"
NETZ="$PREFIX-netz"
SERVER="$PREFIX-vllm"
VOLUME="${MODELL_CACHE:-$PREFIX-modelle}"
START_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

sperren

# ---------------------------------------------------------------------------
# Log-Ordner und Mitschnitt: Ab hier geht jede Ausgabe (stdout und stderr,
# also 2>&1) gleichzeitig ins Terminal und nach lauf.log. tee -i ignoriert
# Strg+C, damit die Meldungen beim Aufräumen noch ankommen. Der Probelauf
# (--trocken) schreibt nur ins Terminal.
# ---------------------------------------------------------------------------
if ((!TROCKEN)); then
  mkdir -p "$LOG_BASIS" || {
    echo "Log-Ordner $LOG_BASIS lässt sich nicht anlegen." >&2
    exit 1
  }
  LOG_ORDNER="$(cd "$LOG_BASIS" && pwd)/$LAUF_ID-$PROFIL"
  ERGEBNIS_ORDNER="$LOG_ORDNER/ergebnisse"
  mkdir -p "$ERGEBNIS_ORDNER"
  TEE_OPTIONEN=(-i -a)
  # --output-error=warn: Verschwindet der Leser (z. B. "| less" beendet), schreibt
  # tee trotzdem weiter ins Log, statt das Skript mitzureißen (ältere tee ohne Option)
  if tee --output-error=warn </dev/null >/dev/null 2>&1; then TEE_OPTIONEN+=(--output-error=warn); fi
  # 9>&-: tee hält die Sperre nicht fest, falls das Skript hart beendet wird
  exec > >(exec 9>&-; trap '' INT TERM HUP; exec tee "${TEE_OPTIONEN[@]}" "$LOG_ORDNER/lauf.log") 2>&1
fi

# ---------------------------------------------------------------------------
# Server-Log nachreichen: zeigt neue Zeilen von vllm.log im Terminal (beim
# Start). Fortschrittsbalken (\r) werden zu eigenen Zeilen.
# ---------------------------------------------------------------------------
log_nachreichen() {
  [[ -n "$VLLM_LOG" && -f "$VLLM_LOG" ]] || return 0
  local n
  n=$(wc -l <"$VLLM_LOG")
  if ((n > GEZEIGT)); then
    sed -n "$((GEZEIGT + 1)),${n}p" "$VLLM_LOG" | tr '\r' '\n' | grep -v '^[[:space:]]*$' | sed 's/^/    vllm| /'
    GEZEIGT=$n
  fi
}

# ---------------------------------------------------------------------------
# Server entfernen: vLLM-Log vollständig sichern, Status-Dateien aus dem
# Container kopieren (host.json, start.json, topologie.txt), Container löschen.
# ---------------------------------------------------------------------------
server_entfernen() {
  ((SERVER_LAEUFT)) || return 0
  if [[ -n "$LOGGER_PID" ]]; then
    kill "$LOGGER_PID" 2>/dev/null
    wait "$LOGGER_PID" 2>/dev/null
    LOGGER_PID=""
  fi
  docker logs "$SERVER" >"$VLLM_LOG" 2>&1 || hinweis "vLLM-Log nicht vollständig lesbar"
  mkdir -p "$STATUS_ZIEL"
  docker cp "$SERVER:/tmp/status/." "$STATUS_ZIEL/" >/dev/null 2>&1 || hinweis "Status-Dateien nicht lesbar"
  docker rm -f "$SERVER" >/dev/null 2>&1
  SERVER_LAEUFT=0
  info "Server entfernt. Log: ${VLLM_LOG#"$LOG_ORDNER"/}, Status: ${STATUS_ZIEL#"$LOG_ORDNER"/}/"
}

# ---------------------------------------------------------------------------
# Eckdaten des Laufs (Regel 6) als lauf-info.txt im Log-Ordner. Die
# Testsuite speichert dieselben Angaben zusätzlich in jedem Ergebnis.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2317,SC2329  # aufgerufen aus dem EXIT-Trap
lauf_info_schreiben() {
  [[ -n "$LOG_ORDNER" && -d "$LOG_ORDNER" ]] || return 0
  {
    echo "# Benchmark-Lauf auf der Produktivmaschine (produktiv/benchmark-starten.sh)"
    echo "lauf_id=$LAUF_ID"
    echo "start_utc=$START_UTC"
    echo "ende_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "rueckgabewert=$1"
    echo "host=${HOSTNAME:-$(uname -n)}"
    echo "repo_stand=$BENCH_REPO_STAND"
    echo "profil=$PROFIL"
    echo "modell=$MODEL_ID@$MODEL_REVISION"
    echo "vllm_image=$VLLM_IMAGE"
    echo "serve_args=$SERVE_ARGS"
    echo "kv_cpu_offload_gb_profil=$KV_PROFIL"
    echo "async_scheduling=$ASYNC_SCHEDULING"
    echo "laeufe=$(for i in "${!LAUF_KV[@]}"; do printf '%s; ' "KV-Offloading $(kv_text "${LAUF_KV[$i]}"), Variante ${LAUF_VARIANTE[$i]:-keine}"; done)"
    echo "bloecke=${BLOECKE[*]}"
    echo "stufe=$STUFE"
    echo "gpus=$GPU_INDIZES ($GPU_NAME)"
    echo "gpu_uuids=$GPU_UUIDS"
    echo "treiber=$TREIBER"
    echo "ram_grenze_container_gb=$RAM_LIMIT_GB"
    echo "max_stunden=$MAX_STUNDEN"
  } >"$LOG_ORDNER/lauf-info.txt"
}

# ---------------------------------------------------------------------------
# Aufräumen (EXIT-Trap, läuft bei jedem Ende): Hintergrundprozesse beenden,
# Server sichern und löschen, dann alles mit dem Label dieses Laufs, das Netz,
# das Volume (außer --modell-cache) und das Image, falls dieser Lauf es geladen
# hat. Weitere Strg+C werden ignoriert, damit nichts halb liegen bleibt.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2317,SC2329  # aufgerufen als EXIT-Trap
aufraeumen() {
  local rc=$?
  trap '' INT TERM HUP USR1
  ((AUFGERAEUMT)) && return
  AUFGERAEUMT=1
  local pid
  for pid in "$WAECHTER_PID" "$PULS_PID" "$KIND"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null
  done
  if ((ANGEFANGEN)); then
    abschnitt "Aufräumen"
    server_entfernen
    local reste
    mapfile -t reste < <(docker ps -aq --filter "label=$LABEL=$LAUF_ID" 2>/dev/null)
    if ((${#reste[@]})); then
      docker rm -f "${reste[@]}" >/dev/null 2>&1 && ja "${#reste[@]} weitere(r) Container entfernt"
    fi
    if docker network inspect "$NETZ" >/dev/null 2>&1; then
      docker network rm "$NETZ" >/dev/null && ja "Netz $NETZ entfernt"
    fi
    if [[ -z "$MODELL_CACHE" ]] && docker volume inspect "$VOLUME" >/dev/null 2>&1; then
      docker volume rm "$VOLUME" >/dev/null && ja "Volume $VOLUME mit den Gewichten entfernt"
    fi
    [[ -n "$MODELL_CACHE" ]] && ja "Volume $MODELL_CACHE bleibt (--modell-cache)"
    if ((IMAGE_GEZOGEN && !IMAGE_BEHALTEN)); then
      if docker rmi "$VLLM_IMAGE" >/dev/null 2>&1; then
        ja "Image entfernt (von diesem Lauf geladen)"
      else
        hinweis "Image nicht entfernt (in Benutzung oder nicht vollständig geladen)"
      fi
    fi
    # Gegenprobe: Ist wirklich nichts mit dem Label dieses Laufs übrig?
    local uebrig
    uebrig="$(docker ps -aq --filter "label=$LABEL=$LAUF_ID" 2>/dev/null)$(docker network ls -q --filter "label=$LABEL=$LAUF_ID" 2>/dev/null)$(docker volume ls -q --filter "label=$LABEL=$LAUF_ID" 2>/dev/null)"
    if [[ -z "$uebrig" ]]; then
      ja "Nichts übrig außer dem Log-Ordner"
    else
      nein "Es ist noch etwas übrig – produktiv/benchmark-starten.sh --aufraeumen"
    fi
  fi
  ((rc == 0 && BENCH_FEHLER)) && rc=4
  lauf_info_schreiben "$rc"
  if [[ -n "$LOG_ORDNER" ]]; then
    abschnitt "Ende"
    case "$rc" in
      0) info "Ergebnis: fertig" ;;
      1) info "Ergebnis: nicht gestartet oder abgebrochen (siehe [FEHLER] oben)" ;;
      3) info "Ergebnis: Server ist nicht gestartet (siehe vllm*.log und status*/)" ;;
      4) info "Ergebnis: Testsuite meldet Fehler (siehe oben und ergebnisse/)" ;;
      5) info "Ergebnis: abgebrochen, maximale Laufzeit erreicht" ;;
      129) info "Ergebnis: abgebrochen, Terminal-Verbindung weg" ;;
      130) info "Ergebnis: abgebrochen mit Strg+C" ;;
      143) info "Ergebnis: abgebrochen (TERM)" ;;
      *) info "Ergebnis: abgebrochen (Rückgabewert $rc)" ;;
    esac
    info "Dauer: $(dauer $((SECONDS - LAUF_BEGINN)))"
    info "Log-Ordner: $LOG_ORDNER"
    (cd "$LOG_ORDNER" && find . -maxdepth 2 -mindepth 1 | sort | sed 's/^\.\//    /')
  fi
  exit "$rc"
}
trap aufraeumen EXIT
trap 'info "Strg+C – breche ab und räume auf"; exit 130' INT
trap 'info "TERM erhalten – breche ab und räume auf"; exit 143' TERM
trap 'info "Terminal-Verbindung weg – breche ab und räume auf"; exit 129' HUP
trap 'abbruch 5 "Maximale Laufzeit von $MAX_STUNDEN h erreicht – breche ab und räume auf"' USR1

# ---------------------------------------------------------------------------
# Vorprüfung: alles, was vor dem Start feststehen muss. Jeder Punkt meldet
# [ok] oder [FEHLER]; gestartet wird nur ohne Fehler.
# ---------------------------------------------------------------------------
trimmen() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

pruefe_werkzeuge_und_docker() {
  local fehlend=() befehl version
  for befehl in docker nvidia-smi flock awk sed grep df od tee find; do
    command -v "$befehl" >/dev/null 2>&1 || fehlend+=("$befehl")
  done
  if ((${#fehlend[@]})); then
    nein "Werkzeuge fehlen: ${fehlend[*]}"
    return 1
  fi
  ja "Werkzeuge vorhanden"
  if ! version=$(docker info --format '{{.ServerVersion}}' 2>&1); then
    nein "Docker nicht erreichbar: $version"
    hinweis "Benutzer in die Gruppe docker aufnehmen oder mit sudo starten"
    return 1
  fi
  ja "Docker $version"
  DOCKER_ROOT=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)
  if docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q nvidia; then
    ja "NVIDIA-Runtime in Docker eingetragen"
  else
    hinweis "NVIDIA-Runtime nicht in docker info – ob --gpus geht, zeigt der GPU-Test vor dem Start"
  fi
}

pruefe_profil() {
  [[ "$PROFIL_STATUS" == bereit ]] || nein "Profil ist '$PROFIL_STATUS' – siehe Kommentar in profiles/$PROFIL/profile.env"
  if [[ "$MODEL_REVISION" =~ ^[0-9a-f]{40}$ && "$VLLM_IMAGE" == *@sha256:* ]]; then
    ja "Profil $PROFIL gepinnt: $MODEL_ID@${MODEL_REVISION:0:12}"
  else
    nein "Profil nicht gepinnt (Regel 4): python3 profiles/pin.py $PROFIL"
  fi
  [[ -n "$MODEL_ID" && -n "$SERVED_NAME" ]] || nein "MODEL_ID oder SERVED_NAME fehlt im Profil"
  if ! ist_zahl "$GPU_ANZAHL" || ((GPU_ANZAHL < 1)); then nein "GPU_ANZAHL im Profil ungültig: '$GPU_ANZAHL'"; fi
  if ((VERGLEICH)) && [[ -z "$KV_PROFIL" || "$KV_PROFIL" =~ ^0+([.]0+)?$ ]]; then
    nein "--vergleich-kv-offload: Profil hat kein KV-Offloading (KV_CPU_OFFLOAD_GB leer)"
  fi
  if ((OHNE_KV)) && [[ -z "$KV_PROFIL" ]]; then
    hinweis "Profil hat ohnehin kein KV-Offloading"
  fi
  if [[ -n "$HF_TOKEN" ]]; then
    ja "HF_TOKEN aus benchmark.conf gelesen"
  else
    hinweis "Kein HF_TOKEN in benchmark.conf – geschützte Modelle lassen sich dann nicht laden"
  fi
}

# GPUs: belegt ist eine Karte mit Rechenprozessen oder mehr als GPU_BELEGT_MAX_MIB
# belegtem Speicher. Gewählt werden die mit --gpus genannten oder die ersten freien.
pruefe_gpus() {
  local zeilen apps
  if ! zeilen=$(nvidia-smi --query-gpu=index,uuid,name,memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits 2>&1); then
    nein "nvidia-smi meldet: $zeilen"
    return 1
  fi
  apps=$(nvidia-smi --query-compute-apps=gpu_uuid,pid,process_name,used_memory --format=csv,noheader 2>/dev/null || true)
  TREIBER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)
  local -A uuid_von=() name_von=() frei=()
  local idx uuid name belegt gesamt last prozesse zustand
  info "  GPUs auf dieser Maschine (Treiber ${TREIBER:-?}):"
  while IFS=',' read -r idx uuid name belegt gesamt last; do
    idx=$(trimmen "$idx")
    uuid=$(trimmen "$uuid")
    name=$(trimmen "$name")
    belegt=$(trimmen "$belegt")
    gesamt=$(trimmen "$gesamt")
    last=$(trimmen "$last")
    [[ -n "$idx" ]] || continue
    prozesse=$(grep -c -- "$uuid" <<<"$apps")
    zustand=frei
    if ((prozesse > 0)) || { ist_zahl "$belegt" && ((belegt > GPU_BELEGT_MAX_MIB)); }; then
      zustand="BELEGT ($prozesse Prozess(e))"
    else
      frei[$idx]=1
    fi
    uuid_von[$idx]=$uuid
    name_von[$idx]=$name
    info "    GPU $idx  $name  ${belegt}/${gesamt} MiB  Last ${last}%  $zustand"
  done <<<"$zeilen"

  local wahl=()
  if [[ -n "$GPU_WAHL" ]]; then
    IFS=',' read -ra wahl <<<"$GPU_WAHL"
    for idx in "${wahl[@]}"; do
      if [[ -z "${uuid_von[$idx]:-}" ]]; then
        nein "GPU $idx gibt es nicht"
      elif [[ -z "${frei[$idx]:-}" ]]; then
        nein "GPU $idx ist belegt – Produktivdienst erst anhalten oder andere GPUs wählen"
      fi
    done
  else
    for idx in $(printf '%s\n' "${!frei[@]}" | sort -n); do
      ((${#wahl[@]} < GPU_ANZAHL)) && wahl+=("$idx")
    done
  fi
  if ((${#wahl[@]} != GPU_ANZAHL)); then
    nein "Profil braucht $GPU_ANZAHL freie GPU(s), verfügbar bzw. gewählt: ${#wahl[@]}"
    hinweis "Belegt = Rechenprozesse oder mehr als $GPU_BELEGT_MAX_MIB MiB Speicher (Grenze: GPU_BELEGT_MAX_MIB)"
    return 1
  fi
  local uuids=()
  for idx in "${wahl[@]}"; do uuids+=("${uuid_von[$idx]}"); done
  GPU_INDIZES=$(IFS=,; echo "${wahl[*]}")
  GPU_UUIDS=$(IFS=,; echo "${uuids[*]}")
  GPU_NAME=${name_von[${wahl[0]}]}
  ja "Für den Lauf: GPU $GPU_INDIZES ($GPU_NAME)"
}

# RAM: Bedarf laut Profil plus Reserve für den Produktivbetrieb muss frei sein.
# Der vLLM-Container bekommt als harte Grenze "frei minus Reserve" – reicht das
# nicht, beendet der Kernel vLLM, nicht die Produktivdienste.
pruefe_ram() {
  local frei_kb frei_gb bedarf
  frei_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
  frei_gb=$((frei_kb / 1024 / 1024))
  bedarf=${RAM_MIN_GB:-$HOST_RAM_MIN_GB}
  RAM_LIMIT_GB=$((frei_gb - RAM_RESERVE_GB))
  if ((RAM_LIMIT_GB >= bedarf && RAM_LIMIT_GB >= 1)); then
    ja "RAM: $frei_gb GB frei, Bedarf $bedarf GB + $RAM_RESERVE_GB GB Reserve; Grenze für vLLM: $RAM_LIMIT_GB GB"
  else
    nein "RAM: $frei_gb GB frei, nötig $bedarf GB (Profil) + $RAM_RESERVE_GB GB Reserve"
    hinweis "Weniger Bedarf: --ohne-kv-offload, oder bewusst --ram-min-gb N / --ram-reserve-gb N"
  fi
}

# Platte: Gewichte (DISK_GB laut Profil) und Image im Docker-Ordner
pruefe_platte() {
  local bedarf=0 frei_gb
  if [[ -z "$MODELL_CACHE" ]] || ! docker volume inspect "$MODELL_CACHE" >/dev/null 2>&1; then
    bedarf=$((bedarf + DISK_GB))
  fi
  docker image inspect "$VLLM_IMAGE" >/dev/null 2>&1 || bedarf=$((bedarf + IMAGE_PUFFER_GB))
  frei_gb=$(df -Pk "${DOCKER_ROOT:-/var/lib/docker}" 2>/dev/null | awk 'NR == 2 {print int($4 / 1048576)}')
  if [[ -z "$frei_gb" ]]; then
    hinweis "Freien Platz in ${DOCKER_ROOT:-?} nicht lesbar – Bedarf etwa $bedarf GB"
  elif ((frei_gb >= bedarf)); then
    ja "Platte: $frei_gb GB frei in $DOCKER_ROOT, Bedarf etwa $bedarf GB"
  else
    nein "Platte: $frei_gb GB frei in $DOCKER_ROOT, Bedarf etwa $bedarf GB"
  fi
}

pruefe_reste() {
  local reste
  reste="$(docker ps -a --filter "label=$LABEL" --format '{{.Names}} ' 2>/dev/null)$(docker network ls --filter "label=$LABEL" --format '{{.Name}} ' 2>/dev/null)$(docker volume ls --filter "label=$LABEL" --format '{{.Name}} ' 2>/dev/null)"
  if [[ -z "$reste" ]]; then
    ja "Keine Reste früherer Läufe"
  else
    nein "Reste früherer Läufe: $reste– zuerst: produktiv/benchmark-starten.sh --aufraeumen"
  fi
}

vorpruefung() {
  abschnitt "Vorprüfung"
  if pruefe_werkzeuge_und_docker; then
    pruefe_profil
    pruefe_gpus
    pruefe_ram
    pruefe_platte
    pruefe_reste
  fi
  ja "Maximale Laufzeit: $MAX_STUNDEN h, danach Abbruch und Aufräumen"
  if ((FEHLER)); then
    abbruch 1 "Vorprüfung: $FEHLER Fehler – nichts gestartet"
  fi
}

# ---------------------------------------------------------------------------
# Plan anzeigen und bestätigen lassen. Ohne Terminal (nohup, Cron) nur mit --ja.
# ---------------------------------------------------------------------------
plan_zeigen() {
  abschnitt "Plan"
  info "  Profil:      $PROFIL ($MODEL_ID@${MODEL_REVISION:0:12})"
  info "  Image:       $VLLM_IMAGE"
  info "  GPUs:        $GPU_INDIZES ($GPU_NAME)"
  local weiter=""
  ((WEITER)) && weiter=", --weiter"
  info "  Testsuite:   ${BLOECKE[*]}, Stufe $STUFE$weiter"
  local i
  for i in "${!LAUF_KV[@]}"; do
    info "  Lauf $((i + 1)):      KV-Offloading $(kv_text "${LAUF_KV[$i]}"), Variante ${LAUF_VARIANTE[$i]:-keine}"
  done
  if [[ -n "$MODELL_CACHE" ]]; then
    info "  Gewichte:    Volume $MODELL_CACHE (bleibt)"
  else
    info "  Gewichte:    Volume $VOLUME (wird am Ende gelöscht)"
  fi
  info "  Stack:       Netz $NETZ, Container $SERVER, keine Ports nach außen"
  info "  Grenzen:     vLLM höchstens $RAM_LIMIT_GB GB RAM${CPUS:+, $CPUS CPUs}; Start höchstens $START_MIN min; Lauf höchstens $MAX_STUNDEN h"
  info "  Log-Ordner:  ${LOG_ORDNER:-(Probelauf: keiner)}"
}

bestaetigen() {
  ((JA)) && return 0
  if [[ -t 0 ]]; then
    local antwort=""
    read -r -p "Lauf starten? [j/N] " antwort
    if [[ ! "$antwort" =~ ^[jJyY]$ ]]; then
      info "Nicht gestartet."
      exit 0
    fi
  else
    abbruch 1 "Kein Terminal für die Rückfrage – mit --ja starten"
  fi
}

# ---------------------------------------------------------------------------
# Wächter: beendet den Lauf nach MAX_STUNDEN (Signal USR1 an dieses Skript,
# das dann aufräumt). Regel 5: kein GPU-Lauf ohne Auto-Stopp.
# Schläft in 30-s-Schritten und gibt auf, sobald das Skript nicht mehr läuft
# (z. B. kill -9) – so trifft das Signal nie einen fremden Prozess.
# ---------------------------------------------------------------------------
waechter_starten() {
  (
    trap 'exit 0' TERM
    ende=$((SECONDS + MAX_STUNDEN * 3600))
    while ((SECONDS < ende)); do
      sleep 30 >/dev/null 2>&1 &
      wait $!
      kill -0 $$ 2>/dev/null || exit 0
    done
    kill -USR1 $$
  ) 9>&- &
  WAECHTER_PID=$!
}

# ---------------------------------------------------------------------------
# Image holen. Nur ein Image, das dieser Lauf geladen hat, wird am Ende gelöscht.
# ---------------------------------------------------------------------------
image_holen() {
  abschnitt "vLLM-Image"
  if docker image inspect "$VLLM_IMAGE" >/dev/null 2>&1; then
    ja "Schon vorhanden, bleibt nach dem Lauf"
    return 0
  fi
  IMAGE_GEZOGEN=1
  info "Lade $VLLM_IMAGE ..."
  warte_auf docker pull "$VLLM_IMAGE" || abbruch 3 "Image ließ sich nicht laden"
  if ((IMAGE_BEHALTEN)); then ja "Geladen, bleibt (--image-behalten)"; else ja "Geladen, wird am Ende wieder gelöscht"; fi
}

# ---------------------------------------------------------------------------
# GPU-Test: Sieht ein Container mit genau diesen GPUs die Karten? Prüft das
# NVIDIA Container Toolkit, bevor der große Download beginnt.
# ---------------------------------------------------------------------------
gpu_test() {
  abschnitt "GPU-Zugriff im Container"
  local ausgabe anzahl
  if ! ausgabe=$(docker run --rm --name "$PREFIX-gputest" --label "$LABEL=$LAUF_ID" --network none \
    --gpus "\"device=$GPU_UUIDS\"" --entrypoint nvidia-smi "$VLLM_IMAGE" -L 2>&1); then
    printf '%s\n' "$ausgabe" | sed 's/^/    /'
    abbruch 3 "GPUs im Container nicht nutzbar – NVIDIA Container Toolkit installiert?"
  fi
  printf '%s\n' "$ausgabe" | sed 's/^/    /'
  anzahl=$(grep -c '^GPU ' <<<"$ausgabe")
  ((anzahl == GPU_ANZAHL)) || abbruch 3 "Im Container $anzahl statt $GPU_ANZAHL GPU(s) sichtbar"
  ja "Im Container sichtbar: $anzahl GPU(s)"
}

# ---------------------------------------------------------------------------
# Stack anlegen: eigenes Netz (nur Server und Testsuite darin, keine Ports nach
# außen), Volume für die Gewichte und ein API-Key nur für diesen Lauf. Der Key
# geht per Umgebung an Docker ("-e NAME" ohne Wert) – so steht er weder in der
# Prozessliste noch im Log.
# ---------------------------------------------------------------------------
stack_anlegen() {
  abschnitt "Eigener Stack $PREFIX"
  docker network create --label "$LABEL=$LAUF_ID" "$NETZ" >/dev/null || abbruch 1 "Netz $NETZ ließ sich nicht anlegen"
  ja "Netz $NETZ"
  if [[ -n "$MODELL_CACHE" ]]; then
    if ! docker volume inspect "$MODELL_CACHE" >/dev/null 2>&1; then
      docker volume create --label swarmllm.modell-cache=1 "$MODELL_CACHE" >/dev/null || abbruch 1 "Volume $MODELL_CACHE ließ sich nicht anlegen"
    fi
    ja "Volume $MODELL_CACHE für die Gewichte (bleibt)"
  else
    docker volume create --label "$LABEL=$LAUF_ID" "$VOLUME" >/dev/null || abbruch 1 "Volume $VOLUME ließ sich nicht anlegen"
    ja "Volume $VOLUME für die Gewichte (wird am Ende gelöscht)"
  fi
  VLLM_API_KEY=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
  export VLLM_API_KEY HF_TOKEN MODEL_ID MODEL_REVISION SERVED_NAME SERVE_ARGS SERVE_ENV SPEC_CONFIG ASYNC_SCHEDULING P2P_PFLICHT
  ja "API-Key nur für diesen Lauf erzeugt (steht in keinem Log)"
  # Für die Metadaten der Testsuite: die tatsächliche Hardware
  BENCH_HARDWARE="${GPU_ANZAHL}x $GPU_NAME (Treiber $TREIBER) auf ${HOSTNAME:-$(uname -n)}, Produktivmaschine"
}

# ---------------------------------------------------------------------------
# Server starten: dasselbe Startskript wie auf allen anderen Wegen
# (server/start-im-container.sh), aber ohne --ipc host und ohne Ports. Schutz
# für den Produktivbetrieb: harte RAM-Grenze ohne Swap und oom-score-adj 1000 –
# wird es eng, trifft es zuerst diesen Container.
# ---------------------------------------------------------------------------
server_starten() {
  local kv=$1 variante=$2
  local suffix=${variante:+-$variante}
  abschnitt "Server starten${variante:+ (Variante $variante)}, KV-Offloading $(kv_text "$kv")"
  export KV_CPU_OFFLOAD_GB=$kv
  VLLM_LOG="$LOG_ORDNER/vllm$suffix.log"
  STATUS_ZIEL="$LOG_ORDNER/status$suffix"
  GEZEIGT=0
  : >"$VLLM_LOG"
  local extra=()
  [[ -n "$CPUS" ]] && extra+=(--cpus "$CPUS")
  if ! docker run -d --name "$SERVER" --label "$LABEL=$LAUF_ID" --label swarmllm.rolle=vllm \
    --network "$NETZ" --gpus "\"device=$GPU_UUIDS\"" \
    --shm-size 32g --ulimit memlock=-1 \
    --memory "${RAM_LIMIT_GB}g" --memory-swap "${RAM_LIMIT_GB}g" --oom-score-adj 1000 "${extra[@]}" \
    -v "$VOLUME:/modelle" -v "$REPO/server/start-im-container.sh:/start.sh:ro" \
    -e VLLM_API_KEY -e HF_TOKEN -e MODEL_ID -e MODEL_REVISION -e SERVED_NAME \
    -e SERVE_ARGS -e SERVE_ENV -e SPEC_CONFIG -e KV_CPU_OFFLOAD_GB -e ASYNC_SCHEDULING -e P2P_PFLICHT \
    -e HF_HUB_DISABLE_PROGRESS_BARS=1 \
    --entrypoint /bin/bash "$VLLM_IMAGE" /start.sh >/dev/null; then
    abbruch 3 "vLLM-Container ließ sich nicht starten"
  fi
  SERVER_LAEUFT=1
  docker logs -f "$SERVER" >>"$VLLM_LOG" 2>&1 </dev/null 9>&- &
  LOGGER_PID=$!
  ja "Container $SERVER läuft"
}

# ---------------------------------------------------------------------------
# Warten, bis der Server bereit ist: Phase aus der Status-Datei im Container
# (start, hostcheck, download, laden, bereit, fehler) und das vLLM-Log laufend
# zeigen. Fehler, Timeout oder beendeter Container = Abbruch.
# ---------------------------------------------------------------------------
warten_bis_bereit() {
  local beginn=$SECONDS letzte="" roh phase detail laeuft
  while :; do
    log_nachreichen
    laeuft=$(docker inspect -f '{{.State.Running}}' "$SERVER" 2>/dev/null)
    if [[ "$laeuft" != true ]]; then
      log_nachreichen
      abbruch 3 "vLLM-Container läuft nicht mehr (Speichergrenze? siehe ${VLLM_LOG#"$LOG_ORDNER"/})"
    fi
    roh=$(docker exec "$SERVER" cat /tmp/status/status.json 2>/dev/null)
    phase=$(sed -n 's/.*"phase": *"\([a-z]*\)".*/\1/p' <<<"$roh")
    detail=$(sed -n 's/.*"detail": *"\(.*\)", *"zeit".*/\1/p' <<<"$roh")
    detail=$(printf '%b' "$detail")
    if [[ -n "$phase" && "$phase|$detail" != "$letzte" ]]; then
      info "Server-Phase: $phase${detail:+ – $detail}"
      letzte="$phase|$detail"
    fi
    case "$phase" in
      bereit)
        log_nachreichen
        ja "Server bereit nach $(dauer $((SECONDS - beginn)))"
        return 0
        ;;
      fehler)
        log_nachreichen
        abbruch 3 "Server meldet Fehler: $detail"
        ;;
    esac
    if ((SECONDS - beginn > START_MIN * 60)); then
      abbruch 3 "Server nach $START_MIN min nicht bereit (--start-timeout-min)"
    fi
    schlafen "$TAKT"
  done
}

# ---------------------------------------------------------------------------
# Puls während der Messung: alle PULS Sekunden GPU-Last und -Speicher, RAM des
# Containers und die letzte Statistikzeile von vLLM (Durchsatz, KV-Cache,
# Trefferquoten – auch die des Offloadings).
# ---------------------------------------------------------------------------
puls_zeile() {
  local gpu speicher vllm
  gpu=$(nvidia-smi --query-gpu=index,utilization.gpu,memory.used,temperature.gpu,power.draw \
    --format=csv,noheader,nounits 2>/dev/null | awk -F', *' -v liste=",$GPU_INDIZES," \
    'index(liste, "," $1 ",") {printf "GPU%s %s%% %d GiB %sC %dW  ", $1, $2, $3 / 1024, $4, $5}')
  speicher=$(docker stats --no-stream --format '{{.MemUsage}}, CPU {{.CPUPerc}}' "$SERVER" 2>/dev/null)
  vllm=$(grep -a 'throughput' "$VLLM_LOG" 2>/dev/null | tail -1 | sed 's/^.*\(Avg prompt\)/\1/' | cut -c1-400)
  info "[puls] $(dauer $((SECONDS - LAUF_BEGINN))) | ${gpu}| vLLM-Container: ${speicher:-?}"
  [[ -n "$vllm" ]] && info "[puls] $vllm"
  return 0
}
puls_starten() {
  (
    trap 'exit 0' TERM
    while :; do
      sleep "$PULS" >/dev/null 2>&1 &
      wait $!
      kill -0 $$ 2>/dev/null || exit 0
      puls_zeile
    done
  ) 9>&- &
  PULS_PID=$!
}
puls_stoppen() {
  [[ -n "$PULS_PID" ]] || return 0
  kill "$PULS_PID" 2>/dev/null
  wait "$PULS_PID" 2>/dev/null
  PULS_PID=""
}

# ---------------------------------------------------------------------------
# Testsuite in einem eigenen Container aus demselben Image (Python ist dort
# vorhanden; die Suite braucht nur die Standardbibliothek). Repo nur lesend,
# Ergebnisse in den Log-Ordner, als eigener Benutzer statt root. Die Pod-Datei
# von RunPod wird ausgeblendet, damit keine Cloud-Angaben in die Metadaten geraten.
# ---------------------------------------------------------------------------
# Nur über warte_auf aufrufen: Dort läuft die Funktion in einer Hintergrund-
# Subshell, und exec ersetzt diese durch docker. So trifft das Aufräumen (kill)
# den docker-Prozess selbst und nicht nur die Subshell darüber.
# shellcheck disable=SC2317,SC2329  # aufgerufen über warte_auf
bench_container() {
  local name=$1 netz=$2
  shift 2
  exec docker run --rm --name "$PREFIX-$name" --label "$LABEL=$LAUF_ID" --label swarmllm.rolle=bench \
    --network "$netz" --user "$(id -u):$(id -g)" --oom-score-adj 1000 \
    -v "$REPO:/repo:ro" -v "$ERGEBNIS_ORDNER:/ergebnisse" -w /repo \
    -e HOME=/tmp -e PYTHONUNBUFFERED=1 -e PYTHONDONTWRITEBYTECODE=1 \
    -e BENCH_ERGEBNIS_ORDNER=/ergebnisse -e BENCH_POD_DATEI=/dev/null -e BENCH_KOSTEN_PRO_STUNDE=0 \
    -e VLLM_API_KEY -e BENCH_REPO_STAND -e BENCH_HARDWARE \
    --entrypoint python3 "$VLLM_IMAGE" -m bench "$@"
}

bench_laufen() {
  local variante=$1
  local argumente=(run "${BLOECKE[@]}" --profil "$PROFIL" --stufe "$STUFE" --ziel "http://$SERVER:8000/v1")
  [[ -n "$variante" ]] && argumente+=(--variante "$variante")
  ((WEITER)) && argumente+=(--weiter)
  abschnitt "Testsuite${variante:+ (Variante $variante)}: ${BLOECKE[*]}, Stufe $STUFE"
  info "Puls alle $PULS s; vLLM-Log live: tail -f ${VLLM_LOG}"
  puls_starten
  local rc=0
  warte_auf bench_container bench "$NETZ" "${argumente[@]}" || rc=$?
  puls_stoppen
  if ((rc)); then
    BENCH_FEHLER=1
    nein "Testsuite endete mit Rückgabewert $rc"
  else
    ja "Testsuite fertig"
  fi
}

# ---------------------------------------------------------------------------
# Hauptablauf
# ---------------------------------------------------------------------------
abschnitt "SwarmLLM-Benchmark auf der Produktivmaschine – Lauf $LAUF_ID"
info "Profil $PROFIL, Repo $REPO"
vorpruefung
plan_zeigen
if ((TROCKEN)); then
  info "Probelauf (--trocken): Prüfung bestanden, nichts gestartet."
  exit 0
fi
bestaetigen

ANGEFANGEN=1
waechter_starten
image_holen
gpu_test
stack_anlegen
for i in "${!LAUF_KV[@]}"; do
  server_starten "${LAUF_KV[$i]}" "${LAUF_VARIANTE[$i]}"
  warten_bis_bereit
  bench_laufen "${LAUF_VARIANTE[$i]}"
  server_entfernen
done
abschnitt "Auswertung"
warte_auf bench_container auswertung none auswertung --speichern || hinweis "Auswertung fehlgeschlagen"
exit 0
