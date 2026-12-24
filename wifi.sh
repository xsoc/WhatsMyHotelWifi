#!/usr/bin/env bash
# WhatsMyHotelWifi -- find and join the Wi-Fi when you have the password but
# not the network name. Interactive terminal UI by default.
set -u

PROG=${0##*/}

# ---------------------------------------------------------------------------
# options
# ---------------------------------------------------------------------------
PW=""
IFACE=""
WANT_UI=auto          # auto | yes | no
UI_EXPLICIT=0         # 1 once --ui/--no-ui is given
TRY_MODE=all          # all | first
SCAN_SECS=20          # -t value: max seconds to scan (the ceiling)
T_EXPLICIT=0          # 1 once -t is given
SCAN_ROUNDS=20        # seconds the scanner actually loops (set per phase)
SCAN_FLOOR=18         # scan at least this long before an early (plateau) stop
SCAN_STABLE=10        # after the floor, stop once no new SSID for this long
DO_LIST_IFACES=0

# macOS CoreWLAN (and the Linux backends) only refresh the radio scan every
# ~10 s, so repeated scans surface new networks in bursts, not one by one. We
# scan for at least SCAN_FLOOR seconds (a couple of those refresh cycles, so you
# actually see the list grow), then stop once the count has been quiet for
# SCAN_STABLE, or at the ceiling (a crowded place keeps finding more up to it).

usage() {
  cat <<EOF
usage: $PROG [options] [wifi-password]

Scan for Wi-Fi networks and try a known password against them, strongest
signal first -- for when you have the password but not the network name.

With no password on the command line you are prompted for one (not echoed).

By default it opens an interactive list: networks appear as they are found,
each is tried and marked with a tick or cross, then the cursor rests on the
strongest network that accepted the password. Move with the arrow keys and
press Enter to (re)join another -- handy when many nearby networks share one
password (e.g. one per hotel room) and the first success is not your room.

options:
  -f, --first             just join the strongest network that accepts the
                          password, without trying the rest (non-interactive
                          unless --ui is also given); -1 is an alias
  -t, --timeout N         cap scanning at N seconds; it stops early once no new
                          networks appear (default 20; the list view scans up to
                          30 unless -t is given, since macOS reveals networks in
                          ~10s steps)
  -i, --interface IFACE   use a specific Wi-Fi interface
      --no-ui             non-interactive: scan, try strongest-first, print
      --ui                force the interactive list
      --preserve-history  do not roll over old history entries this run
      --list-interfaces   list detected Wi-Fi interfaces and exit
  -h, --help              show this help

interactive keys:
  up/down (or k/j)  move        enter   join the selected network
  t                 try selected        a   try all remaining
  s / esc           stop the sweep      r   rescan
  q                 quit

History of networks you have joined is kept locally only (never transmitted)
and marks familiar networks with a star. Entries older than ${WIFI_HISTORY_DAYS:-7}
days are rolled over automatically (override with WIFI_HISTORY_DAYS, keep this
run with --preserve-history). Set WIFI_HISTORY_DIR to relocate it, or
WIFI_NO_HISTORY=1 to disable it.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -i|--interface) shift; IFACE="${1:-}" ;;
    -f|-1|--first) TRY_MODE=first ;;
    -t|--timeout|--scan-secs) shift; SCAN_SECS="${1:-20}"; T_EXPLICIT=1 ;;
    --no-ui) WANT_UI=no; UI_EXPLICIT=1 ;;
    --ui) WANT_UI=yes; UI_EXPLICIT=1 ;;
    --preserve-history) WIFI_HISTORY_PRESERVE=1 ;;
    --list-interfaces) DO_LIST_IFACES=1 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "$PROG: unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done
[ $# -gt 0 ] && PW="$1"

case "$SCAN_SECS" in ''|*[!0-9]*) SCAN_SECS=20 ;; esac
[ "$SCAN_SECS" -lt 1 ] && SCAN_SECS=1

# --first means "just connect me": run non-interactively unless the UI was
# explicitly requested, matching the simple one-shot behaviour people expect.
if [ "$TRY_MODE" = first ] && [ "$UI_EXPLICIT" = 0 ]; then
  WANT_UI=no
fi

OS="$(uname 2>/dev/null || echo unknown)"

# ---------------------------------------------------------------------------
# history (local only)
# ---------------------------------------------------------------------------
if [ -n "${WIFI_HISTORY_DIR:-}" ]; then
  HIST_DIR="$WIFI_HISTORY_DIR"
elif [ "$OS" = Darwin ]; then
  HIST_DIR="$HOME/Library/Application Support/whatsmyhotelwifi"
else
  HIST_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/whatsmyhotelwifi"
fi
HIST="$HIST_DIR/history.tsv"

# how long join history is kept before it is rolled over (days)
HIST_DAYS="${WIFI_HISTORY_DAYS:-7}"
case "$HIST_DAYS" in ''|*[!0-9]*) HIST_DAYS=7 ;; esac

# Drop history entries older than HIST_DAYS (unless preservation is requested).
# If nothing remains within the window the file is removed entirely.
prune_history() {
  [ -n "${WIFI_NO_HISTORY:-}" ] && return 0
  [ -n "${WIFI_HISTORY_PRESERVE:-}" ] && return 0
  [ -f "$HIST" ] || return 0
  local now cutoff tmp
  now="$(date +%s)"
  cutoff=$(( now - HIST_DAYS * 86400 ))
  tmp="$HIST.prune.$$"
  awk -F'\t' -v c="$cutoff" '$1 ~ /^[0-9]+$/ && $1+0 >= c' "$HIST" > "$tmp" 2>/dev/null \
    || { rm -f "$tmp" 2>/dev/null; return 0; }
  if [ -s "$tmp" ]; then
    mv "$tmp" "$HIST" 2>/dev/null && chmod 600 "$HIST" 2>/dev/null
  else
    rm -f "$tmp" "$HIST" 2>/dev/null
  fi
  return 0
}

NOW_TS="$(date +%s)"

# In-memory history: parallel arrays with the latest timestamp per SSID. Loaded
# once so history_mark (called for every visible row on every redraw) needs no
# file read or subprocess.
HNAME=(); HTS=()
load_history() {
  HNAME=(); HTS=()
  [ -n "${WIFI_NO_HISTORY:-}" ] && return 0
  [ -f "$HIST" ] || return 0
  local ts name j found
  while IFS="$(printf '\t')" read -r ts name; do
    case "$ts" in ''|*[!0-9]*) continue ;; esac
    [ -n "$name" ] || continue
    j=0; found=-1
    while [ "$j" -lt "${#HNAME[@]}" ]; do
      if [ "${HNAME[$j]}" = "$name" ]; then found="$j"; break; fi
      j=$((j+1))
    done
    if [ "$found" -ge 0 ]; then
      [ "$ts" -gt "${HTS[$found]}" ] && HTS[found]="$ts"
    else
      HNAME+=("$name"); HTS+=("$ts")
    fi
  done < "$HIST"
  return 0
}

history_add() {   # $1 ssid
  [ -n "${WIFI_NO_HISTORY:-}" ] && return 0
  mkdir -p "$HIST_DIR" 2>/dev/null && chmod 700 "$HIST_DIR" 2>/dev/null
  printf '%s\t%s\n' "$NOW_TS" "$1" >> "$HIST" 2>/dev/null
  chmod 600 "$HIST" 2>/dev/null
  load_history   # refresh the in-memory copy so the star shows immediately
  return 0
}
# sets HMARK (star or empty) and HAGE (human age or empty) from memory
history_mark() {  # $1 ssid
  HMARK=""; HAGE=""
  local j=0 d
  while [ "$j" -lt "${#HNAME[@]}" ]; do
    if [ "${HNAME[$j]}" = "$1" ]; then
      HMARK="*"
      d=$(( (NOW_TS - ${HTS[$j]}) / 86400 ))
      if [ "$d" -le 0 ]; then HAGE="today"; else HAGE="${d}d"; fi
      return 0
    fi
    j=$((j+1))
  done
  return 0
}

prune_history   # roll over stale history before we read or write it
load_history    # read what remains into memory once

# ---------------------------------------------------------------------------
# interfaces
# ---------------------------------------------------------------------------
list_ifaces() {
  if [ "${WIFI_TEST:-0}" = 1 ] && [ -n "${WIFI_FAKE_IFACES+x}" ]; then
    printf '%s\n' "$WIFI_FAKE_IFACES"
  elif [ "$OS" = Darwin ]; then
    networksetup -listallhardwareports 2>/dev/null \
      | awk '/Wi-Fi|AirPort/{getline; if ($2 != "") print $2}'
  elif command -v nmcli >/dev/null 2>&1; then
    nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2=="wifi"{print $1}'
  elif command -v iw >/dev/null 2>&1; then
    iw dev 2>/dev/null | awk '/Interface/{print $2}'
  fi
}

default_iface() {
  local f
  f="$(list_ifaces | head -1)"
  if [ -z "$f" ]; then
    [ "$OS" = Darwin ] && f="en0" || f="wlan0"
  fi
  printf '%s' "$f"
}

# ---------------------------------------------------------------------------
# scanning -- a backend WRITES "quality<TAB>raw<TAB>ssid" lines to a file,
# refreshing it as it goes. load_scan orders and deduplicates each snapshot.
# quality is 0..100 (higher better); -1 means unknown. ssid has no tab/newline.
# Backends run in the scanner subprocess, so the private umask stays local.
# A backend may create "$outfile.redacted" to signal hidden names, or
# "$outfile.msg" with a one-line note to show the user.
# ---------------------------------------------------------------------------
SWIFT_OK=0
if [ "$OS" = Darwin ] && xcode-select -p >/dev/null 2>&1 && xcrun --find swift >/dev/null 2>&1; then
  SWIFT_OK=1
fi

scan_macos_swift() {  # $1 iface (CoreWLAN uses system default) $2 outfile
  umask 077
  /usr/bin/swift - "$2" "$SCAN_ROUNDS" <<'SWIFT' 2>/dev/null
import CoreWLAN
import Foundation
let out = CommandLine.arguments[1]
let rounds = Int(CommandLine.arguments[2]) ?? 20
guard let iface = CWWiFiClient.shared().interface() else { exit(1) }
var best = [String: Int]()   // ssid -> strongest rssi (dBm); 0 means unknown
func clean(_ s: String) -> String {
  return s.replacingOccurrences(of: "\t", with: " ")
          .replacingOccurrences(of: "\n", with: " ")
          .replacingOccurrences(of: "\r", with: " ")
}
func flush() {
  var rows = [String]()
  for (s, r) in best {
    let q = (r == 0) ? -1 : max(0, min(100, 2 * (r + 100)))
    rows.append("\(q)\t\(r == 0 ? "?" : "\(r) dBm")\t\(s)")
  }
  let body = rows.joined(separator: "\n")
  let tmp = out + ".tmp"
  let data = Data((body + (body.isEmpty ? "" : "\n")).utf8)
  do {
    try data.write(to: URL(fileURLWithPath: tmp), options: .withoutOverwriting)
    guard rename(tmp, out) == 0 else { exit(1) }
  } catch { exit(1) }
}
for _ in 0..<rounds {
  if let nets = try? iface.scanForNetworks(withName: nil) {
    for n in nets {
      guard let raw = n.ssid else { continue }
      let s = clean(raw)
      if s.isEmpty { continue }
      let r = n.rssiValue
      if let prev = best[s] {
        if r != 0 && (prev == 0 || r > prev) { best[s] = r }
      } else {
        best[s] = r
      }
    }
  }
  flush()
  Thread.sleep(forTimeInterval: 1.0)
}
flush()
SWIFT
}

scan_macos_sysprofile() {  # $1 iface $2 outfile  (one-shot)
  umask 077
  local profile report status
  profile="$(system_profiler -json SPAirPortDataType 2>/dev/null)" || profile=""
  report="$(PROFILE="$profile" \
    osascript -l JavaScript 2>/dev/null <<'JS'
function run() {
  var env = $.NSProcessInfo.processInfo.environment
  var raw = ObjC.unwrap(env.objectForKey("PROFILE"))
  var root; try { root = JSON.parse(raw) } catch (e) { return "error" }
  var lines = [], hidden = 0, signals = 0
  function clean(s){ return String(s).replace(/[\t\r\n]/g, " ") }
  ;(root.SPAirPortDataType || []).forEach(function (blk) {
    ;(blk.spairport_airport_interfaces || []).forEach(function (i) {
      var nets = (i.spairport_airport_other_local_wireless_networks || []).slice()
      if (i.spairport_current_network_information) nets.push(i.spairport_current_network_information)
      nets.forEach(function (n) {
        var name = n._name
        if (!name) return
        if (name === "<redacted>") { hidden++; return }
        name = clean(name)
        if (name === "") return
        var rssi = parseInt(n.spairport_signal_noise, 10)   // "-50 dBm / -90 dBm"
        if (!(rssi < 0)) rssi = 0; else signals++
        var q = rssi < 0 ? Math.max(0, Math.min(100, 2 * (rssi + 100))) : -1
        lines.push(q + "\t" + (rssi < 0 ? rssi + " dBm" : "?") + "\t" + name)
      })
    })
  })
  if (!lines.length) return hidden ? "redacted" : "none"
  lines.unshift(signals ? "signal" : "unsorted")
  return lines.join("\n")
}
JS
)" || report=error
  status="${report%%$'\n'*}"
  case "$status" in
    redacted)
      : > "$2"
      printf 'macOS hid the network names (<redacted>). Grant Location access to your\nterminal (System Settings > Privacy & Security > Location Services), or install\nSwift with: xcode-select --install\n' > "$2.redacted"
      return 0 ;;
    none)       : > "$2"; return 0 ;;
    error|'')   printf 'could not read the Wi-Fi scan from system_profiler\n' > "$2.msg"; return 1 ;;
    unsorted)   printf 'no signal strength reported; order is approximate\n' > "$2.msg" ;;
    signal)     : ;;
  esac
  printf '%s\n' "$report" | sed 1d > "$2.tmp"
  if (( PIPESTATUS[0] || PIPESTATUS[1] )); then rm -f "$2.tmp"; return 1; fi
  mv "$2.tmp" "$2"
}

# Terse nmcli fields escape ':' and '\'; undo that and flatten control
# characters the same way for every parser that reads them.
NMCLI_AWK_CLEAN='function nmcli_clean(s) { gsub(/\\:/, ":", s); gsub(/\\\\/, "\\", s); gsub(/[\t\r\n]/, " ", s); return s }'

scan_linux_nmcli() {  # $1 iface $2 outfile  (loops for SCAN_ROUNDS seconds)
  umask 077
  local endt
  endt=$(( $(date +%s) + SCAN_ROUNDS ))
  : >> "$2" || return 1
  while [ "$(date +%s)" -lt "$endt" ]; do
    { nmcli dev wifi rescan ifname "$1" >/dev/null 2>&1 \
      || nmcli dev wifi rescan >/dev/null 2>&1; } || true
    # Keep earlier observations until this scan ends, publishing whole rounds.
    cat "$2" > "$2.tmp" || return 1
    nmcli -t -e yes -f SIGNAL,SSID dev wifi list ifname "$1" 2>/dev/null \
      | awk "$NMCLI_AWK_CLEAN"'{
          i = index($0, ":"); if (i == 0) next
          sig = substr($0, 1, i-1); ssid = substr($0, i+1)
          if (sig !~ /^[0-9]+$/) next
          ssid = nmcli_clean(ssid)
          if (ssid == "") next
          print sig "\t" sig "%\t" ssid
        }' >> "$2.tmp"
    if (( PIPESTATUS[0] || PIPESTATUS[1] )); then rm -f "$2.tmp"; return 1; fi
    mv "$2.tmp" "$2" || return 1
    sleep 1
  done
  if [ ! -s "$2" ]; then
    printf 'no networks seen via nmcli on %s\n' "$1" > "$2.msg"
  fi
}

scan_linux_iw() {  # $1 iface $2 outfile  (one-shot; often needs root)
  umask 077
  iw dev "$1" scan 2>/dev/null | awk '
    /^BSS / { if (ssid != "") emit(); sig = ""; ssid = "" }
    /signal:/ { sig = $2 }
    /SSID:/ { line = $0; sub(/^[[:space:]]*SSID:[[:space:]]?/, "", line); ssid = line }
    END { if (ssid != "") emit() }
    function emit(  q, r) {
      gsub(/[\t\r\n]/, " ", ssid)
      if (ssid == "") return
      r = sig + 0
      if (r < 0) { q = int(2 * (r + 100)); if (q < 0) q = 0; if (q > 100) q = 100 }
      else { q = -1 }
      print q "\t" (r < 0 ? r " dBm" : "?") "\t" ssid
    }' > "$2.tmp"
  if (( PIPESTATUS[0] || PIPESTATUS[1] )); then rm -f "$2.tmp"; return 1; fi
  mv "$2.tmp" "$2" || return 1
  if [ ! -s "$2" ]; then
    printf 'no networks via iw (try running as root, or install nmcli)\n' > "$2.msg"
  fi
}

run_scanner() {  # $1 iface $2 outfile  -- picks a backend, writes the file
  umask 077
  rm -f "$2" "$2.redacted" "$2.msg" "$2.tmp" 2>/dev/null
  : > "$2"
  # Test hook (data only, no code): supply a canned scan file and sentinels.
  if [ "${WIFI_TEST:-0}" = 1 ]; then
    [ -n "${WIFI_FAKE_SCAN:-}" ] && cat "$WIFI_FAKE_SCAN" > "$2" 2>/dev/null
    [ -n "${WIFI_FAKE_REDACTED:-}" ] && printf '%s\n' "$WIFI_FAKE_REDACTED" > "$2.redacted"
    [ -n "${WIFI_FAKE_MSG:-}" ] && printf '%s\n' "$WIFI_FAKE_MSG" > "$2.msg"
    return 0
  fi
  if [ "$OS" = Darwin ]; then
    if [ "$SWIFT_OK" = 1 ]; then
      scan_macos_swift "$1" "$2"
      [ -s "$2" ] && return 0
    fi
    scan_macos_sysprofile "$1" "$2"
  elif command -v nmcli >/dev/null 2>&1; then
    scan_linux_nmcli "$1" "$2"
  elif command -v iw >/dev/null 2>&1; then
    scan_linux_iw "$1" "$2"
  else
    printf 'no supported scanner found (need nmcli or iw on Linux)\n' > "$2.msg"
  fi
}

# ---------------------------------------------------------------------------
# joining -- returns 0 on success
# ---------------------------------------------------------------------------
# nmcli's global argument matching (nmc_arg_is_option) consumes any argument
# matching --ask or --show-secrets after one or two leading dashes, even after
# the command words, so such an SSID cannot reach connect positionally; for
# those names join by BSSID instead (issue #1).
nmcli_ssid_is_option() {  # $1 ssid
  local t
  case "$1" in
    -*) ;;
    *) return 1 ;;
  esac
  t="${1#-}"
  case "$t" in
    -*) t="${t#-}" ;;
  esac
  [ -n "$t" ] || return 1
  case "$t" in
    a|as|ask) return 0 ;;
    s|sh|sho|show|show-|show-s|show-se|show-sec|show-secr|show-secre|show-secret|show-secrets) return 0 ;;
  esac
  return 1
}

nmcli_bssids_for_ssid() {  # $1 iface $2 ssid -> prints matching BSSIDs
  nmcli -t -e yes -f BSSID,SSID dev wifi list ifname "$1" 2>/dev/null \
    | awk -v want="$2" "$NMCLI_AWK_CLEAN"'
    {
      line = nmcli_clean($0)
      if (length(line) < 19 || substr(line, 18, 1) != ":") next
      bssid = substr(line, 1, 17)
      if (bssid !~ /^[0-9A-Fa-f][0-9A-Fa-f](:[0-9A-Fa-f][0-9A-Fa-f]){5}$/) next
      if (substr(line, 19) == want) print bssid
    }'
}

join_network() {  # $1 iface $2 ssid $3 pw
  # Test hook (data only, no code): $2 "succeeds" if listed in WIFI_FAKE_GOOD.
  if [ "${WIFI_TEST:-0}" = 1 ]; then
    printf '%s\n' "${WIFI_FAKE_GOOD:-}" | grep -qxF -- "$2"
    return $?
  fi
  if [ "$OS" = Darwin ]; then
    local out
    out="$(networksetup -setairportnetwork "$1" "$2" "$3" 2>&1)"
    [ -z "$out" ]
    return $?
  elif command -v nmcli >/dev/null 2>&1; then
    # End global option parsing before the object word. The SSID is the first
    # positional after `connect`; a `--` there would be taken as the SSID.
    if nmcli_ssid_is_option "$2"; then
      local bssids bssid
      bssids="$(nmcli_bssids_for_ssid "$1" "$2")"
      while IFS= read -r bssid; do
        [ -n "$bssid" ] || continue
        if nmcli -- dev wifi connect "$bssid" password "$3" ifname "$1" >/dev/null 2>&1; then
          return 0
        fi
      done <<EOF
$bssids
EOF
      return 1
    fi
    nmcli -- dev wifi connect "$2" password "$3" ifname "$1" >/dev/null 2>&1
    return $?
  else
    return 1
  fi
}

# ---------------------------------------------------------------------------
# model: parallel arrays, index-aligned
#   NAMES[] QUAL[] RAW[] STAT[]   STAT: 0 untried 1 ok 2 fail 3 trying
# persistent status keyed by name (survives rescans): SNAME[] SVAL[]
# ---------------------------------------------------------------------------
NAMES=(); QUAL=(); RAW=(); STAT=()
SNAME=(); SVAL=()

stat_of() {  # $1 name -> echoes stored status or 0
  local j=0 n=${#SNAME[@]}
  while [ "$j" -lt "$n" ]; do
    if [ "${SNAME[$j]}" = "$1" ]; then printf '%s' "${SVAL[$j]}"; return; fi
    j=$((j+1))
  done
  printf '0'
}
set_stat() {  # $1 name $2 val
  local j=0 n=${#SNAME[@]}
  while [ "$j" -lt "$n" ]; do
    if [ "${SNAME[$j]}" = "$1" ]; then SVAL[j]="$2"; return; fi
    j=$((j+1))
  done
  SNAME+=("$1"); SVAL+=("$2")
}

# Replace control characters with '?'. SSIDs are attacker-controllable, so a
# network named with terminal escape sequences could otherwise corrupt or spoof
# the display when the list is drawn. Pure bash (sets SAFE), as it runs while
# the list is rebuilt. Fail closed: a sanitised name won't join a real network
# that genuinely contains control bytes, but such a name is hostile or corrupt.
SAFE=""
safe_text() {  # $1 -> sets SAFE to a display-safe copy
  local s="$1" out="" c i=0 n=${#1}
  while [ "$i" -lt "$n" ]; do
    c="${s:$i:1}"
    case "$c" in
      [[:cntrl:]]) out="$out?" ;;
      *) out="$out$c" ;;
    esac
    i=$((i+1))
  done
  SAFE="$out"
}

SCAN_MSG=""
REDACTED=0
load_scan() {  # $1 scanfile  -> rebuild NAMES/QUAL/RAW/STAT from file
  NAMES=(); QUAL=(); RAW=(); STAT=()
  SCAN_MSG=""; REDACTED=0
  [ -f "$1.redacted" ] && { REDACTED=1; SCAN_MSG="$(cat "$1.redacted" 2>/dev/null)"; }
  [ -f "$1.msg" ] && SCAN_MSG="$(cat "$1.msg" 2>/dev/null)"
  [ -f "$1" ] || return 0
  # Sort strongest-first and dedupe by SSID here, so the ordering is guaranteed
  # by the script rather than left to whichever scan backend produced the file.
  local tabc q raw ssid
  tabc="$(printf '\t')"
  while IFS="$tabc" read -r q raw ssid; do
    [ -n "${ssid:-}" ] || continue
    case "$q" in ''|*[!0-9-]*) q=-1 ;; esac
    safe_text "$ssid"; ssid="$SAFE"   # neutralise control bytes before use
    NAMES+=("$ssid"); QUAL+=("$q"); RAW+=("$raw"); STAT+=("$(stat_of "$ssid")")
  done < <(sort -t "$tabc" -k1,1nr -k3 "$1" 2>/dev/null | awk -F "$tabc" '!seen[$3]++')
}

count() { printf '%s' "${#NAMES[@]}"; }

best_success_index() {  # strongest QUAL among STAT==1; -1 if none (sorted => first)
  local i=0 n=${#NAMES[@]} best=-1 bq=-1000000
  while [ "$i" -lt "$n" ]; do
    if [ "${STAT[$i]}" = 1 ] && [ "${QUAL[$i]}" -gt "$bq" ]; then bq="${QUAL[$i]}"; best="$i"; fi
    i=$((i+1))
  done
  printf '%s' "$best"
}

# ---------------------------------------------------------------------------
# rendering
# ---------------------------------------------------------------------------
if [ -n "${WIFI_FORCE_COLOR:-}" ] && [ -z "${NO_COLOR:-}" ]; then
  C_RST=$'\e[0m'; C_DIM=$'\e[2m'; C_INV=$'\e[7m'; C_BLD=$'\e[1m'
  C_GRN=$'\e[32m'; C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_CYN=$'\e[36m'
elif [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RST=$'\e[0m'; C_DIM=$'\e[2m'; C_INV=$'\e[7m'; C_BLD=$'\e[1m'
  C_GRN=$'\e[32m'; C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_CYN=$'\e[36m'
else
  C_RST=; C_DIM=; C_INV=; C_BLD=; C_GRN=; C_RED=; C_YEL=; C_CYN=
fi

term_size() {  # sets TROWS TCOLS
  local sz
  sz="$(stty size 2>/dev/null)"
  TROWS="${sz%% *}"; TCOLS="${sz##* }"
  case "$TROWS" in ''|*[!0-9]*) TROWS=24 ;; esac
  case "$TCOLS" in ''|*[!0-9]*) TCOLS=80 ;; esac
  [ "$TROWS" -lt 6 ] && TROWS=24
  [ "$TCOLS" -lt 24 ] && TCOLS=80
}

bars() {  # $1 quality [$2 plain] -> 5-cell signal meter, rising like a phone's
  # Lit cells climb in height; unlit cells are a low baseline, dimmed when
  # colours are on. Pass "plain" for a copy with no colour codes (cursor row).
  local q="$1" plain="${2:-}" lvl i out="" dim="$C_DIM" rst="$C_RST"
  local -a cell=("▂" "▃" "▅" "▆" "█")
  [ "$plain" = plain ] && { dim=""; rst=""; }
  case "$q" in ''|*[!0-9-]*) q=-1 ;; esac
  if [ "$q" -lt 0 ]; then printf '%s' "${dim}·····${rst}"; return; fi
  lvl=$(( q * 5 / 100 )); [ "$lvl" -gt 5 ] && lvl=5
  i=0
  while [ "$i" -lt "$lvl" ]; do out="$out${cell[$i]}"; i=$((i+1)); done
  if [ "$i" -lt 5 ]; then
    out="$out$dim"
    while [ "$i" -lt 5 ]; do out="${out}▁"; i=$((i+1)); done
    out="$out$rst"
  fi
  printf '%s' "$out"
}

PHASE_LABEL=""
STATUS_LINE=""
CURSOR=0
TOP=0

draw() {
  term_size
  local list_rows header=4 footer=2
  list_rows=$(( TROWS - header - footer ))
  [ "$list_rows" -lt 1 ] && list_rows=1
  local n; n="$(count)"

  if [ "$CURSOR" -ge "$n" ]; then CURSOR=$(( n > 0 ? n-1 : 0 )); fi
  [ "$CURSOR" -lt 0 ] && CURSOR=0
  if [ "$CURSOR" -lt "$TOP" ]; then TOP="$CURSOR"; fi
  if [ "$CURSOR" -ge $(( TOP + list_rows )) ]; then TOP=$(( CURSOR - list_rows + 1 )); fi
  [ "$TOP" -lt 0 ] && TOP=0

  local buf=""
  buf="${buf}"$'\e[H'
  buf="${buf}${C_BLD}${C_CYN} WhatsMyHotelWifi ${C_RST}  ${C_DIM}iface:${C_RST}${IFACE}  ${PHASE_LABEL}"$'\e[K\n'
  buf="${buf} ${STATUS_LINE}"$'\e[K\n'
  if [ "$TOP" -gt 0 ]; then
    buf="${buf} ${C_DIM}   ^ more above (${TOP})${C_RST}"$'\e[K\n'
  else
    buf="${buf} ${C_DIM}  st  signal     bars  SSID${C_RST}"$'\e[K\n'
  fi

  local i="$TOP" shown=0
  while [ "$i" -lt "$n" ] && [ "$shown" -lt "$list_rows" ]; do
    local st="${STAT[$i]}" q="${QUAL[$i]}" raw="${RAW[$i]}" name="${NAMES[$i]}"
    local glyph bar sig
    bar="$(bars "$q")"
    sig="$raw"
    history_mark "$name"
    local tail=""
    [ -n "$HMARK" ] && tail=" ${C_YEL}${HMARK}${C_RST}${C_DIM}(${HAGE})${C_RST}"

    case "$st" in
      1) glyph="${C_GRN}✓${C_RST}" ;;
      2) glyph="${C_RED}✗${C_RST}" ;;
      3) glyph="${C_YEL}…${C_RST}" ;;
      *) glyph=" " ;;
    esac

    # truncate name to fit
    local maxname=$(( TCOLS - 24 ))
    [ "$maxname" -lt 8 ] && maxname=8
    local shortname="$name"
    if [ "${#shortname}" -gt "$maxname" ]; then shortname="${shortname:0:$maxname}"; fi

    if [ "$i" = "$CURSOR" ]; then
      # '>' caret makes the cursor visible even with colors off; inverse adds
      # emphasis when colors are on. Plain glyph avoids nested color codes.
      local pg row
      case "$st" in 1) pg="✓" ;; 2) pg="✗" ;; 3) pg="…" ;; *) pg=" " ;; esac
      row="$(printf '> %s  %-10s %-5s %s' "$pg" "$sig" "$(bars "$q" plain)" "$shortname")"
      buf="${buf}${C_INV}${row}${tail}${C_RST}"$'\e[K\n'
    else
      local row
      row="$(printf '  %b  %-10s %-5s %s' "$glyph" "$sig" "$bar" "$shortname")"
      buf="${buf}${row}${tail}"$'\e[K\n'
    fi
    i=$((i+1)); shown=$((shown+1))
  done
  # pad remaining list area
  while [ "$shown" -lt "$list_rows" ]; do
    buf="${buf}"$'\e[K\n'; shown=$((shown+1))
  done

  if [ $(( TOP + list_rows )) -lt "$n" ]; then
    buf="${buf} ${C_DIM}   v more below (${n})${C_RST}"$'\e[K\n'
  else
    buf="${buf} ${C_DIM}${n} network(s)${C_RST}"$'\e[K\n'
  fi
  buf="${buf} ${C_DIM}up/down move  enter join  t try  a try-all  r rescan  s stop  q quit${C_RST}"$'\e[K'
  buf="${buf}"$'\e[J'
  printf '%s' "$buf"
}

# ---------------------------------------------------------------------------
# terminal raw mode + key input
# ---------------------------------------------------------------------------
STTY_SAVE=""
TUI_ON=0
tui_setup() {
  [ -t 0 ] && STTY_SAVE="$(stty -g 2>/dev/null)"
  stty -echo -icanon min 1 time 0 2>/dev/null || true
  printf '\e[?1049h\e[?25l\e[H\e[2J'
  TUI_ON=1
}
tui_restore() {
  [ "$TUI_ON" = 1 ] || return 0
  printf '\e[?25h\e[?1049l'
  [ -n "$STTY_SAVE" ] && stty "$STTY_SAVE" 2>/dev/null || stty echo icanon 2>/dev/null || true
  TUI_ON=0
}

KEY=""
_decode() {  # $1 first byte; may read more for escape sequences
  local k="$1" rest=""
  case "$k" in
    $'\e')
      # Same reason as poll_key: read's own timeout, not VMIN/VTIME. An arrow
      # key's remaining bytes are already buffered so this returns at once; a
      # lone Esc falls through after the 1s timeout instead of hanging.
      IFS= read -rsn2 -t 1 rest 2>/dev/null
      case "$rest" in
        '[A'|'OA') KEY=UP ;; '[B'|'OB') KEY=DOWN ;;
        '[C'|'OC') KEY=RIGHT ;; '[D'|'OD') KEY=LEFT ;;
        *) KEY=ESC ;;
      esac ;;
    $'\r'|$'\n') KEY=ENTER ;;
    q|Q) KEY=QUIT ;;
    r|R) KEY=RESCAN ;;
    t|T) KEY=TRY ;;
    a|A) KEY=TRYALL ;;
    s|S) KEY=STOP ;;
    k) KEY=UP ;;
    j) KEY=DOWN ;;
    '') KEY=ENTER ;;
    *) KEY=OTHER ;;
  esac
}

TESTING=0
[ "${WIFI_TEST:-0}" = 1 ] && [ -n "${WIFI_TEST_KEYS:-}" ] && TESTING=1

next_key() {  # blocking; sets KEY
  if [ "$TESTING" = 1 ]; then
    KEY="${WIFI_TEST_KEYS%% *}"
    case "$WIFI_TEST_KEYS" in *" "*) WIFI_TEST_KEYS="${WIFI_TEST_KEYS#* }" ;; *) WIFI_TEST_KEYS="" ;; esac
    [ -n "$KEY" ] || KEY=QUIT
    return 0
  fi
  local k
  stty min 1 time 0 2>/dev/null || true
  IFS= read -rsn1 k 2>/dev/null
  _decode "$k"
}

poll_key() {  # wait up to ~1s for a key; sets KEY (""=none). rc 0 if a key read.
  KEY=""
  [ "$TESTING" = 1 ] && return 1
  local k
  # bash's `read -n` does not honour the tty's VMIN/VTIME, so the old
  # `stty min 0 time 0` non-blocking trick blocked until a keypress (notably on
  # macOS bash 3.2), which froze the live scan at "0 networks". Use read's own
  # timeout instead; bash 3.2 allows only whole seconds, which doubles as the
  # ~1 Hz refresh interval for the scan list.
  if IFS= read -rsn1 -t 1 k 2>/dev/null && [ -n "$k" ]; then
    _decode "$k"; return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# phases
# ---------------------------------------------------------------------------
SCANFILE=""
SCAN_PID=""
LAST_JOINED=""

start_scan() {
  # Enable job control just long enough that the scanner becomes its own
  # process-group leader; that lets stop_scan reap the backend (swift/nmcli/iw)
  # too, not just the shell subshell that launched it.
  set -m 2>/dev/null
  run_scanner "$IFACE" "$SCANFILE" &
  SCAN_PID=$!
  set +m 2>/dev/null
}

stop_scan() {  # stop the background scanner and its whole process group
  [ -n "${SCAN_PID:-}" ] || return 0
  kill -TERM "-$SCAN_PID" 2>/dev/null || kill "$SCAN_PID" 2>/dev/null
  wait "$SCAN_PID" 2>/dev/null
  SCAN_PID=""
}

phase_scan() {
  PHASE_LABEL="${C_YEL}scanning...${C_RST}"
  STATUS_LINE="looking for networks -- press any key to start trying what's found"
  # The list view is thorough: scan until discovery settles, up to a generous
  # ceiling (crowded hotels keep revealing rooms for a while). -t overrides it.
  if [ "$T_EXPLICIT" = 1 ]; then SCAN_ROUNDS="$SCAN_SECS"; else SCAN_ROUNDS=30; fi
  start_scan
  if [ "$TESTING" = 1 ]; then
    wait "$SCAN_PID" 2>/dev/null
    load_scan "$SCANFILE"
    draw
    return 0
  fi
  local start now c best=-1 last_change el tick=0 sc spin='|/-'$'\\'
  start="$(date +%s)"; last_change="$start"
  while kill -0 "$SCAN_PID" 2>/dev/null; do
    load_scan "$SCANFILE"
    c="$(count)"
    now="$(date +%s)"
    [ "$c" -gt "$best" ] && { best="$c"; last_change="$now"; }
    el=$((now - start)); tick=$((tick + 1)); sc="${spin:$((tick % 4)):1}"
    # The spinner + elapsed seconds change every redraw, so it's clearly live
    # even while the list sits still between the radio's ~10 s refreshes.
    STATUS_LINE="scanning ${el}s ${sc}  found ${c} (more appear every few seconds) -- any key to try, q quit"
    draw
    # Scan at least the floor, then stop once discovery is quiet, or at the ceiling.
    [ "$el" -ge "$SCAN_FLOOR" ] && [ "$c" -gt 0 ] && [ $((now - last_change)) -ge "$SCAN_STABLE" ] && break
    [ "$el" -ge "$SCAN_ROUNDS" ] && break
    if poll_key; then
      case "$KEY" in
        QUIT) stop_scan; return 1 ;;
        *) break ;;
      esac
    fi
  done
  stop_scan
  load_scan "$SCANFILE"
  draw
  return 0
}

try_one() {  # $1 index -- join, update status, record history
  local i="$1"
  local name="${NAMES[$i]}"
  STAT[i]=3; set_stat "$name" 3
  PHASE_LABEL="${C_YEL}trying...${C_RST}"
  STATUS_LINE="trying: $name"
  draw
  if join_network "$IFACE" "$name" "$PW"; then
    STAT[i]=1; set_stat "$name" 1
    LAST_JOINED="$name"
    history_add "$name"
    return 0
  else
    STAT[i]=2; set_stat "$name" 2
    return 1
  fi
}

phase_sweep() {  # try networks strongest-first
  local n i=0 ok=0
  n="$(count)"
  PHASE_LABEL="${C_YEL}trying each network...${C_RST}"
  while [ "$i" -lt "$n" ]; do
    CURSOR="$i"
    if [ "${STAT[$i]}" = 0 ]; then
      if try_one "$i"; then
        ok=$((ok+1))
        [ "$TRY_MODE" = first ] && break
      fi
    fi
    if poll_key; then
      case "$KEY" in STOP|QUIT|ESC) break ;; esac
    fi
    i=$((i+1))
  done
  return 0
}

phase_browse() {
  local bi
  bi="$(best_success_index)"
  if [ "$bi" -ge 0 ]; then
    CURSOR="$bi"
    # The sweep leaves you on the last (weakest) network it joined; reconnect to
    # the strongest one that worked so you end up on the best signal -- usually
    # your own room rather than a far one that happens to share the password.
    if [ "${NAMES[$bi]}" != "$LAST_JOINED" ]; then try_one "$bi"; fi
  else
    CURSOR=0
  fi
  while :; do
    PHASE_LABEL="${C_GRN}ready${C_RST}"
    local n; n="$(count)"
    if [ -n "$LAST_JOINED" ]; then
      STATUS_LINE="connected: ${LAST_JOINED}  --  pick another and press enter if this isn't it"
    else
      STATUS_LINE="nothing joined yet -- select a network and press enter to try it"
    fi
    draw
    next_key
    case "$KEY" in
      UP)    [ "$CURSOR" -gt 0 ] && CURSOR=$((CURSOR-1)) ;;
      DOWN)  [ "$CURSOR" -lt $((n-1)) ] && CURSOR=$((CURSOR+1)) ;;
      ENTER|TRY) [ "$n" -gt 0 ] && try_one "$CURSOR" ;;
      TRYALL)
        local j=0
        while [ "$j" -lt "$n" ]; do
          [ "${STAT[$j]}" = 0 ] && { CURSOR="$j"; try_one "$j"; }
          if poll_key; then case "$KEY" in STOP|QUIT|ESC) break ;; esac; fi
          j=$((j+1))
        done ;;
      RESCAN) return 2 ;;
      QUIT|ESC) return 0 ;;
      *) : ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# non-interactive mode
# ---------------------------------------------------------------------------
run_plain() {
  echo "using interface: $IFACE"
  echo "scanning..."
  SCAN_ROUNDS="$SCAN_SECS"
  start_scan
  if [ "${WIFI_TEST:-0}" = 1 ]; then
    wait "$SCAN_PID" 2>/dev/null
  else
    # -f only needs the strongest, which the first scan already has, so stop as
    # soon as anything is found; otherwise scan until discovery settles.
    local pstart pnow pc pbest=-1 plast
    pstart="$(date +%s)"; plast="$pstart"
    while kill -0 "$SCAN_PID" 2>/dev/null; do
      load_scan "$SCANFILE"; pc="$(count)"; pnow="$(date +%s)"
      [ "$pc" -gt "$pbest" ] && { pbest="$pc"; plast="$pnow"; }
      [ "$TRY_MODE" = first ] && [ "$pc" -gt 0 ] && break
      [ $((pnow - pstart)) -ge "$SCAN_FLOOR" ] && [ "$pc" -gt 0 ] && [ $((pnow - plast)) -ge "$SCAN_STABLE" ] && break
      [ $((pnow - pstart)) -ge "$SCAN_ROUNDS" ] && break
      sleep 1
    done
  fi
  stop_scan
  load_scan "$SCANFILE"
  if [ "$REDACTED" = 1 ]; then
    printf '%s\n' "$SCAN_MSG" >&2
    return 1
  fi
  [ -n "$SCAN_MSG" ] && printf '%s\n' "$SCAN_MSG"
  local n; n="$(count)"
  echo "found $n network(s)"
  local i=0 joined=""
  while [ "$i" -lt "$n" ]; do
    local name="${NAMES[$i]}"
    echo "trying: $name (${RAW[$i]})"
    if join_network "$IFACE" "$name" "$PW"; then
      echo "JOINED: $name"
      history_add "$name"
      joined="$name"
      [ "$TRY_MODE" = first ] && break
    fi
    i=$((i+1))
  done
  if [ -n "$joined" ]; then
    echo "connected to: $joined"
    return 0
  fi
  echo "No SSID accepted the password."
  return 1
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
if [ "$DO_LIST_IFACES" = 1 ]; then
  ifs="$(list_ifaces)"
  if [ -z "$ifs" ]; then echo "no Wi-Fi interfaces detected" >&2; exit 1; fi
  printf '%s\n' "$ifs"
  exit 0
fi

if [ -z "$PW" ]; then
  # Prompt (without echoing) when attached to a terminal; otherwise it's an error.
  if [ -t 0 ] && [ -t 1 ] && [ "$TESTING" != 1 ] && [ "${WIFI_TEST:-0}" != 1 ]; then
    printf 'Wi-Fi password: ' >&2
    IFS= read -rs PW 2>/dev/null || PW=""
    printf '\n' >&2
  fi
  if [ -z "$PW" ]; then
    echo "$PROG: a Wi-Fi password is required" >&2
    usage >&2
    exit 2
  fi
fi

# resolve interface (pick / prompt if several and none given)
if [ -z "$IFACE" ]; then
  ifs="$(list_ifaces)"
  nif="$(printf '%s\n' "$ifs" | grep -c .)"
  if [ "$nif" -le 1 ]; then
    IFACE="$(default_iface)"
  else
    # interactive picker when attached to a terminal, else first
    if [ -t 0 ] && [ -t 1 ] && [ "$WANT_UI" != no ] && [ "$TESTING" != 1 ] && [ "${WIFI_TEST:-0}" != 1 ]; then
      echo "multiple Wi-Fi interfaces:"
      ii=1
      while IFS= read -r one; do echo "  $ii) $one"; ii=$((ii+1)); done <<EOF
$ifs
EOF
      printf 'choose [1]: '
      read -r pick || pick=1
      [ -z "$pick" ] && pick=1
      IFACE="$(printf '%s\n' "$ifs" | sed -n "${pick}p")"
      [ -z "$IFACE" ] && IFACE="$(printf '%s\n' "$ifs" | head -1)"
    else
      IFACE="$(printf '%s\n' "$ifs" | head -1)"
    fi
  fi
fi

# scratch file for scan results
TMPDIR_BASE="${TMPDIR:-/tmp}"
SCAN_DIR="$(umask 077; mktemp -d "${TMPDIR_BASE%/}/wifi.XXXXXX" 2>/dev/null)" || {
  printf 'could not create private scan directory\n' >&2
  exit 1
}
SCANFILE="$SCAN_DIR/scan"
trap '
  tui_restore
  stop_scan
  rm -f "$SCANFILE" "$SCANFILE.tmp" "$SCANFILE.redacted" "$SCANFILE.msg"
  rmdir "$SCAN_DIR"
' EXIT
trap 'exit 130' INT TERM

# decide UI vs plain
use_ui=0
if [ "$WANT_UI" = yes ] || [ "$TESTING" = 1 ]; then
  use_ui=1
elif [ "$WANT_UI" = auto ] && [ -t 0 ] && [ -t 1 ]; then
  use_ui=1
fi

if [ "$use_ui" = 0 ]; then
  run_plain
  exit $?
fi

# interactive
tui_setup
while :; do
  if ! phase_scan; then break; fi
  if [ "$REDACTED" = 1 ]; then
    PHASE_LABEL="${C_RED}names hidden${C_RST}"
    STATUS_LINE="$(printf '%s' "$SCAN_MSG" | tr '\n' ' ')"
    draw
    [ "$TESTING" = 1 ] || next_key
    break
  fi
  if [ "$(count)" -eq 0 ]; then
    PHASE_LABEL="${C_RED}no networks${C_RST}"
    STATUS_LINE="nothing found. ${SCAN_MSG:-try moving closer, or press r to rescan, q to quit}"
    draw
    next_key
    case "$KEY" in RESCAN) continue ;; *) break ;; esac
  fi
  phase_sweep
  rc=0
  phase_browse || rc=$?
  if [ "$rc" = 2 ]; then
    # rescan: keep statuses (persisted by name), loop
    continue
  fi
  break
done
tui_restore

if [ -n "$LAST_JOINED" ]; then
  echo "connected to: $LAST_JOINED"
  exit 0
fi
echo "not connected."
exit 1
