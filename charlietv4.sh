#!/usr/bin/env bash

FIFO=/tmp/charlietv3-cmd
IPC=/tmp/charlietv3-ipc

# Absolute path of the folder we run from. Lineup paths (./TV/...), master3.sh
# and mpv's scripts are all relative to it, see drive_reconnected below.
START_DIR="$PWD"
RECYCLE_BIN="$START_DIR/Recycling Bin"   # where DEL sends files

# Standalone: use the tools bundled on the drive (bin/: ffprobe, ffmpeg,
# python3 with Vosk; mpv is ./mpv.AppImage) before anything installed here.
export PATH="$START_DIR/bin:$PATH"

total=25

ANCHOR_HOUR="${ANCHOR_HOUR:-10}"
ANCHOR_MIN="${ANCHOR_MIN:-0}"

CHARLIETV_LAYOUT="qwerty"
FRESH=0
args=()
for arg in "$@"; do
  case "$arg" in
    --dvorak) CHARLIETV_LAYOUT="dvorak" ;;
    --fresh)  FRESH=1 ;;
    *)        args+=("$arg") ;;
  esac
done
set -- "${args[@]}"
export CHARLIETV_LAYOUT

# === Setup ===
# Only one CharlieTV at a time. A second copy used to delete the running one's
# command FIFO and IPC socket on startup (and the FIFO again on exit), which
# silently broke channel changes (LEFT/RIGHT, save, delete...) in the first
# one while mpv's own keys (seek, pause) kept working.
exec 9>"/tmp/charlietv3.lock"
if ! flock -n 9; then
  echo "CharlieTV is already running."
  exit 1
fi

# (Re)create the command FIFO and keep it open for both ends so reads never
# get EOF.
open_fifo() {
  exec 3<&- 2>/dev/null
  rm -f "$FIFO"
  mkfifo "$FIFO"
  exec 3<>"$FIFO"
}
rm -f "$IPC"
open_fifo

PLAYER_PID=""
VOICE_PID=""
cleanup() {
  declare -F mpv_send >/dev/null && mpv_send quit
  [[ -n "$PLAYER_PID" ]] && kill_tree "$PLAYER_PID"
  [[ -n "$VOICE_PID" ]] && kill_tree "$VOICE_PID"   # with its ffmpeg, which holds the mic
  rm -f /tmp/charlietv3-voice
  rm -f "$FIFO"
  stty sane 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

kill_tree() {
  local c
  for c in $(pgrep -P "$1"); do kill_tree "$c"; done
  kill -9 "$1" 2>/dev/null
}

# Boot screen: open mpv right away, idle on a black window that says
# "Connecting to CharlieTV..." (channel_osd3.lua), so the lineup is built and
# the first channel loaded behind it. start_player picks this player up.
rm -f /tmp/charlietv3-seek
bash master3.sh 9>&- &   # 9>&-: don't let mpv hold the lock
PLAYER_PID=$!
BOOT_PLAYER=1

if [ $# -eq 0 ]; then
  TVROOT="./TV"; MOVIEROOT="./Movies"; NEWROOT="./New"
  w_tv=55
  w_movies=30
  w_new=15
else
  TVROOT="$1"; MOVIEROOT="$1"; NEWROOT="$1"
  w_tv=100
  w_movies=0
  w_new=0
fi

re='.*\.(mp4|mkv|avi|mov|wmv|flv|webm|mpg|mpeg|m4v|3gp|ts|vob|ogv)$'

read -r n_movies n_tv n_new < <(
  awk -v total="$total" -v m="$w_movies" -v t="$w_tv" -v s="$w_new" '
    BEGIN{
      sum=m+t+s
      t1=total*m/sum; n1=int(t1); f1=t1-n1
      t2=total*t/sum; n2=int(t2); f2=t2-n2
      t3=total*s/sum; n3=int(t3); f3=t3-n3
      rem=total-(n1+n2+n3)
      while(rem-->0){
        if(f1>=f2 && f1>=f3){ n1++; f1=-1 }
        else if(f2>=f1 && f2>=f3){ n2++; f2=-1 }
        else { n3++; f3=-1 }
      }
      printf "%d %d %d", n1, n2, n3
    }'
)

days_since_epoch=$(( $(date +%s) / 86400 ))

# Lineup is saved here (off the drive) so a crash/rerun resumes the same channels.
# Deleted on a clean quit; ignored if it's from another day or other arguments,
# or discarded with --fresh (e.g. when it keeps resuming onto a broken file).
STATE=/tmp/charlietv3-state
STATE_KEY="$*"
idx=0
LINEUP=()

(( FRESH )) && rm -f "$STATE"

if [[ -r "$STATE" ]]; then
  mapfile -d '' saved < "$STATE"
  if [[ "${saved[0]}" == "$days_since_epoch" && "${saved[1]}" == "$STATE_KEY" && "${#saved[@]}" -gt 3 ]]; then
    idx="${saved[2]}"
    LINEUP=("${saved[@]:3}")
    echo "Resuming previous CharlieTV lineup (start a new one with --fresh)"
  fi
fi

save_state() {
  printf '%s\0' "$days_since_epoch" "$STATE_KEY" "$idx" "${LINEUP[@]}" > "$STATE" 2>/dev/null
}

if [ "${#LINEUP[@]}" -eq 0 ]; then

_spinner() {
  local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0
  while true; do
    printf "\r  %s  Booting up CharlieTV!!!!! Checking what's on..." "${frames[$((i % 10))]}"
    sleep 0.1; (( i++ )) || true
  done
}
_spinner & SPINNER_PID=$!

mapfile -d '' LINEUP < <(
  {
    (( n_movies > 0 )) && \
      find "$MOVIEROOT" -type f -regextype posix-extended -iregex "$re" -print0 \
      | shuf -z -n "$n_movies" 2>/dev/null || true

    (( n_tv > 0 )) && {
      mapfile -d '' shows < <(
        find "$TVROOT" -type f -regextype posix-extended -iregex "$re" -printf '%P\0' \
        | awk -v RS='\0' -v ORS='\0' -F/ '{print $1}' \
        | sort -zu | shuf -z -n "$n_tv"
      )
      for show in "${shows[@]}"; do
        mapfile -d '' episodes < <(
          find "$TVROOT/$show" -type f -regextype posix-extended -iregex "$re" -print0 | sort -z
        )
        num_episodes=${#episodes[@]}
        (( num_episodes > 0 )) && printf '%s\0' "${episodes[$(( days_since_epoch % num_episodes ))]}"
      done
    } || true

    (( n_new > 0 )) && \
      find "$NEWROOT" -type f -regextype posix-extended -iregex "$re" -print0 \
      | shuf -z -n "$n_new" 2>/dev/null || true
  } | shuf -z 2>/dev/null
)

kill "$SPINNER_PID" 2>/dev/null; wait "$SPINNER_PID" 2>/dev/null || true
printf "\r\033[K"

fi

if [ "${#LINEUP[@]}" -eq 0 ]; then echo "No playable files found."; exit 1; fi
(( idx < ${#LINEUP[@]} )) || idx=0
save_state
echo "CharlieTV initiated — ${#LINEUP[@]} channels"

# === Time offset helpers ===
duration_seconds() {
  timeout 4 ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$1" 2>/dev/null \
    | awk '{printf("%d\n",$1+0.5)}'
}
offset_since_even_hour() {
  local h m s anchor_h
  h=$(date +%H); m=$(date +%M); s=$(date +%S)
  anchor_h=$((10#$h / 2 * 2))
  echo $(( (10#$h - anchor_h)*3600 + 10#$m*60 + 10#$s ))
}
# Seconds since the most recent ANCHOR_HOUR:ANCHOR_MIN.
offset_since_anchor() {
  local now anchor
  now=$(date +%s)
  anchor=$(date -d "today $ANCHOR_HOUR:$ANCHOR_MIN" +%s)
  (( anchor > now )) && anchor=$(( anchor - 86400 ))
  echo $(( now - anchor ))
}

# Next video after $1 in its folder (same order as nextfile.lua), wrapping.
next_in_dir() {
  local f="$1" files i
  mapfile -d '' files < <(
    find "$(dirname -- "$f")" -maxdepth 1 -type f -regextype posix-extended -iregex "$re" -print0 2>/dev/null | sort -zV
  )
  for i in "${!files[@]}"; do
    [[ "${files[$i]}" == "$f" ]] && { echo "${files[$(( (i + 1) % ${#files[@]} ))]}"; return; }
  done
  echo "$f"
}

# Work out what a channel is showing right now, like a TV schedule: from the
# anchor, each file airs in back-to-back slots of its length rounded up to the
# half hour, so everything starts on :00/:30 and keeps advancing while you're
# on another channel. If this airing already ended inside its slot, it's the
# next file in the folder, as if it started when this one finished.
# Sets SCHED_FILE, SCHED_START, SCHED_DUR.
schedule() {
  local f="$1" dur slot pos nf ndur
  dur="$(duration_seconds "$f")"
  SCHED_FILE="$f"; SCHED_DUR="$dur"
  if [[ -z "$dur" || "$dur" -le 0 ]]; then SCHED_START="$(offset_since_even_hour)"; return; fi
  slot=$(( (dur + 1799) / 1800 * 1800 ))
  pos=$(( $(offset_since_anchor) % slot ))
  if (( pos < dur )); then SCHED_START=$pos; return; fi
  nf="$(next_in_dir "$f")"; ndur="$(duration_seconds "$nf")"
  pos=$(( pos - dur ))
  [[ -n "$ndur" && "$ndur" -gt 0 ]] && pos=$(( pos % ndur ))
  SCHED_FILE="$nf"; SCHED_DUR="$ndur"; SCHED_START=$pos
}

# === IPC: send a JSON command to mpv ===
mpv_send() {
  python3 -c "
import socket, json, sys
sock = socket.socket(socket.AF_UNIX)
sock.settimeout(2)
try:
    sock.connect(sys.argv[1])
    cmd = []
    for a in sys.argv[2:]:
        try: cmd.append(int(a))
        except ValueError: cmd.append(a)
    sock.sendall(json.dumps({'command': cmd}).encode() + b'\n')
finally:
    sock.close()
" "$IPC" "$@" 2>/dev/null
}

# Query mpv properties; prints one JSON value per line (null if unavailable).
# Fails if mpv doesn't answer within 3s — i.e. it's hung.
mpv_get() {
  python3 -c "
import socket, json, sys
sock = socket.socket(socket.AF_UNIX)
sock.settimeout(3)
props = sys.argv[2:]
try:
    sock.connect(sys.argv[1])
    for i, p in enumerate(props):
        sock.sendall(json.dumps({'command': ['get_property', p], 'request_id': i + 1}).encode() + b'\n')
    got, buf = {}, b''
    while len(got) < len(props):
        chunk = sock.recv(4096)
        if not chunk: sys.exit(1)
        buf += chunk
        while b'\n' in buf:
            line, buf = buf.split(b'\n', 1)
            m = json.loads(line)
            if m.get('request_id'): got[m['request_id']] = m.get('data')
    for i in range(len(props)): print(json.dumps(got[i + 1]))
except Exception:
    sys.exit(1)
finally:
    sock.close()
" "$IPC" "$@" 2>/dev/null
}

# Load a new file into the running mpv instance.
# Seek position is written to a file before loadfile is sent, so Lua can
# read it in file-loaded with no IPC ordering dependency.
play_channel() {
  local f="$1" channel="$2" forced_start="${3:-}"
  local dur start s h m r rh rm duration_str remaining_str osd

  if [[ -n "$forced_start" ]]; then
    dur="$(duration_seconds "$f")"; start="$forced_start"
  else
    schedule "$f"; f="$SCHED_FILE"; dur="$SCHED_DUR"; start="$SCHED_START"
  fi
  echo "-> [$channel] $(basename "$f")"

  s=$start; h=$((s/3600)); m=$(((s%3600)/60))
  (( h )) && duration_str="${h}h${m}min" || duration_str="${m}min"
  if [[ -n "$dur" && "$dur" -gt "$start" ]]; then
    r=$(( dur - start )); rh=$((r/3600)); rm=$(((r%3600)/60))
    (( rh )) && remaining_str="${rh}h${rm}min" || remaining_str="${rm}min"
  else
    remaining_str="unknown"
  fi
  began_epoch=$(( $(date +%s) - start ))
  began_min=$(date -d "@$began_epoch" +"%M")
  if [[ "$began_min" == "00" ]]; then
    began_time=$(date -d "@$began_epoch" +"%-I%p")
  else
    began_time=$(date -d "@$began_epoch" +"%-I:%M%p")
  fi
  osd="Began ${duration_str} ago (${began_time}), ${remaining_str} remaining"

  echo "$start" > /tmp/charlietv3-seek
  mpv_send set_property osd-playing-msg "$osd"
  mpv_send set_property brightness -100
  mpv_send script-message charlietv-channel "$channel"
  mpv_send loadfile "$f" replace
}

# Switch to LINEUP[idx].
tune() {
  save_state
  play_channel "${LINEUP[$idx]}" "$((idx+1))/${#LINEUP[@]}" "$@"
}

# If the USB drive drops out for a moment, udisks removes its mount folder and
# the kernel brings the drive back as a new device, remounted at the same path.
# Running processes (this script and mpv) keep their working directory on the
# dead old mount, where every read fails with an I/O error, so relative paths
# (./TV/..., master3.sh) break: channel changes stop working, and restarting
# mpv fails. These helpers detect that and wait the drive out.

# Succeeds if the drive is mounted and readable at START_DIR.
drive_present() {
  [[ -r "$START_DIR/master3.sh" ]] && ls -f "$START_DIR" >/dev/null 2>&1
}

# Succeeds if our working directory is the live mount at START_DIR (not the
# dead mount left behind by a disconnect).
cwd_ok() {
  ls -f . >/dev/null 2>&1 &&
    [[ "$(stat -c %d:%i . 2>/dev/null)" == "$(stat -c %d:%i "$START_DIR" 2>/dev/null)" ]]
}

# Succeeds once the drive is back but we're still on the dead mount.
drive_reconnected() {
  drive_present && ! cwd_ok
}

# Wait (up to 60s) for the drive, then cd onto the live mount.
wait_for_drive() {
  local i
  for ((i = 0; i < 120; i++)); do
    if drive_present; then
      cd "$START_DIR" && return 0
    fi
    (( i == 0 )) && echo "!! drive not available — waiting for it to come back"
    sleep 0.5
  done
  return 1
}

# (Re)launch mpv on the current channel, waiting for the drive if needed.
# The first call reuses the boot-screen player opened at startup. Returns 2 if
# that player was closed during boot.
start_player() {
  if (( BOOT_PLAYER )); then
    BOOT_PLAYER=0
    kill -0 "$PLAYER_PID" 2>/dev/null || return 2
  else
    [[ -n "$PLAYER_PID" ]] && { kill_tree "$PLAYER_PID"; PLAYER_PID=""; }
    wait_for_drive || return 1
    rm -f "$IPC" /tmp/charlietv3-seek
    bash master3.sh 9>&- &   # 9>&-: don't let mpv hold the lock
    PLAYER_PID=$!
  fi
  for i in $(seq 1 100); do
    [[ -S "$IPC" ]] && break
    sleep 0.1
  done
  [[ -S "$IPC" ]] || return 1
  HUNG=0; STALLED=0; LAST_POS=""
  tune
}

# Watchdog: mpv sometimes freezes switching files at the end of an episode
# (picture stuck, "mpv stopped responding"). Succeeds if it looks frozen —
# not answering IPC, or playing (not paused/buffering) with time-pos stuck.
HUNG=0; STALLED=0; LAST_POS=""
player_frozen() {
  local out pos idle
  if ! out="$(mpv_get time-pos core-idle)"; then
    (( ++HUNG >= 3 )); return
  fi
  HUNG=0
  { read -r pos; read -r idle; } <<< "$out"
  if [[ "$idle" == false && "$pos" != null && "$pos" == "$LAST_POS" ]]; then
    (( ++STALLED >= 5 )) && return 0
  else
    STALLED=0
  fi
  LAST_POS="$pos"
  return 1
}

start_player; rc=$?
(( rc == 2 )) && { rm -f "$STATE"; exit 0; }   # window closed during boot
(( rc == 0 )) || { echo "mpv failed to start"; exit 1; }
while IFS= read -r -t 0.1 _ <&3; do :; done   # drop keys pressed during boot

# Voice control: saying "next" / "back" into the USB mic changes channel
# (voice/voice_control.py writes next/prev into the FIFO). Runs on the
# bundled Python (bin/), which has the speech recognizer installed.
if [[ -x "$START_DIR/bin/python/bin/python3.12" ]]; then
  "$START_DIR/bin/python3" "$START_DIR/voice/voice_control.py" 3>&- 9>&- &
  VOICE_PID=$!
else
  echo "voice: off — bundled Python missing or not executable (bin/python/bin/python3.12)"
fi

# Ignore a repeat save/delete arriving this soon (microseconds) after the last
# one finished, so a double-sent or held key doesn't save/delete the next
# channel too.
DESTRUCTIVE_COOLDOWN=2000000
last_destructive=0
destructive_too_soon() {
  (( ${EPOCHREALTIME/./} - last_destructive < DESTRUCTIVE_COOLDOWN )) &&
    { echo "(ignoring repeated $1)"; return 0; }
  return 1
}

# === Main loop ===
while true; do
  # Self-heal if the FIFO or IPC socket disappeared from under us.
  if [[ ! -p "$FIFO" ]]; then
    echo "!! command FIFO went missing — recreating it"
    open_fifo
  fi
  if [[ ! -S "$IPC" ]] && kill -0 "$PLAYER_PID" 2>/dev/null; then
    echo "!! mpv IPC socket went missing — restarting player"
    start_player || { echo "mpv failed to restart"; exit 1; }
    continue
  fi
  if drive_reconnected; then
    echo "!! drive reconnected — restarting player"
    while IFS= read -r -t 0.1 _ <&3; do :; done   # drop keys pressed while it was out
    start_player || { echo "mpv failed to restart"; exit 1; }
    continue
  fi
  if IFS= read -r -t 2 cmd <&3; then
    case "$cmd" in
      next|prev)
        [[ "$cmd" == next ]] && step=1 || step=-1
        idx=$(( (idx + step + ${#LINEUP[@]}) % ${#LINEUP[@]} ))
        tune
        ;;
      quit)
        rm -f "$STATE"
        exit 0
        ;;
      delete)
        destructive_too_soon delete && continue
        f="${LINEUP[$idx]}"
        # Not deleted for good: moved to the Recycling Bin folder for review,
        # keeping its path (Recycling Bin/TV/Show/...). Same-named files are
        # kept side by side (name.~1~) rather than overwritten.
        if [[ "$f" == /* ]]; then bin_dest="$RECYCLE_BIN/$(basename -- "$f")"
        else bin_dest="$RECYCLE_BIN/${f#./}"; fi
        if mkdir -p -- "$(dirname -- "$bin_dest")" && mv --backup=numbered -- "$f" "$bin_dest"; then
          echo "Recycled: $(basename -- "$f")"
        else
          echo "Recycle failed: $f" >&2
        fi
        LINEUP=("${LINEUP[@]:0:$idx}" "${LINEUP[@]:$((idx+1))}")
        [[ "${#LINEUP[@]}" -eq 0 ]] && { rm -f "$STATE"; exit 0; }
        idx=$(( idx % ${#LINEUP[@]} ))
        tune
        last_destructive=${EPOCHREALTIME/./}
        ;;
      save)
        destructive_too_soon save && continue
        f="${LINEUP[$idx]}"
        [[ "$(realpath "$f" 2>/dev/null)" == *"/New/"* ]] || continue
        echo "Saving $(basename "$f")"; mv -- "$f" "$MOVIEROOT/"
        LINEUP=("${LINEUP[@]:0:$idx}" "${LINEUP[@]:$((idx+1))}")
        [[ "${#LINEUP[@]}" -eq 0 ]] && { rm -f "$STATE"; exit 0; }
        idx=$(( idx % ${#LINEUP[@]} ))
        tune
        last_destructive=${EPOCHREALTIME/./}
        ;;
      random)
        f="${LINEUP[$idx]}"
        dir="$(dirname -- "$f")"
        mapfile -d '' candidates < <(
          find "$dir" -maxdepth 1 -type f -regextype posix-extended -iregex "$re" -print0 2>/dev/null
        )
        if [[ "${#candidates[@]}" -gt 1 ]]; then
          others=()
          for c in "${candidates[@]}"; do
            [[ "$c" == "$f" ]] || others+=("$c")
          done
          candidates=("${others[@]}")
        fi
        if [[ "${#candidates[@]}" -gt 0 ]]; then
          LINEUP[$idx]="${candidates[$RANDOM % ${#candidates[@]}]}"
          tune 0
        fi
        ;;
    esac
  else
    # Timeout — mpv window gone means quit, unless the drive went away under
    # it (mpv itself runs from the drive), in which case bring it back.
    if ! kill -0 "$PLAYER_PID" 2>/dev/null; then
      cwd_ok && { rm -f "$STATE"; exit 0; }
      echo "!! mpv died while the drive was away — restarting player"
      start_player || { echo "mpv failed to restart"; exit 1; }
      continue
    fi
    if player_frozen; then
      echo "!! mpv froze — restarting player"
      start_player || { echo "mpv failed to restart"; exit 1; }
    fi
  fi
done
