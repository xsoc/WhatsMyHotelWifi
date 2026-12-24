#!/usr/bin/env bash
# Behavioural tests for wifi.sh.
#
# Entry-point tests use the WIFI_TEST=1 data-only hooks built into
# wifi.sh: no Wi-Fi hardware is touched and no network is ever joined or left.
# The hooks only feed fake scan results and decide which fake SSIDs "accept"
# the password, so the script's own logic (ordering, sweep, history, the TUI
# key handling, sanitising) is exercised end to end.
#
# Portable to bash 3.2 (the /bin/bash that ships with macOS) and Linux.

set -u

here="$(cd "$(dirname "$0")" && pwd)"
WIFI="$here/../wifi.sh"
BASH_BIN="${BASH_BIN:-/bin/bash}"

work="$(mktemp -d "${TMPDIR:-/tmp}/wifi-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

pass=0
fail=0
out="$work/out"

# A three-network scan, intentionally NOT pre-sorted, so we also prove that
# load_scan does the strongest-first ordering itself.
scan="$work/scan.tsv"
printf '%s\t%s\t%s\n' \
  50 '-75 dBm' CCC \
  90 '-55 dBm' AAA \
  70 '-65 dBm' BBB > "$scan"

# run <name> <expected-exit> [ENV=VALUE ...] -- [wifi.sh args ...]
# Each ENV=VALUE is one argument, so values may contain newlines. The base
# environment below is always applied first; later overrides win.
LAST_OUT=""
run() {
  name="$1"; want="$2"; shift 2
  overrides=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do overrides+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  base=(
    WIFI_TEST=1
    WIFI_FAKE_IFACES=wlan-test0
    "WIFI_FAKE_SCAN=$scan"
    "WIFI_HISTORY_DIR=$work/hist"
    WIFI_FORCE_COLOR=1
  )
  rm -rf "$work/hist"
  env "${base[@]}" "${overrides[@]}" "$BASH_BIN" "$WIFI" "$@" </dev/null >"$out" 2>&1
  got=$?
  LAST_OUT="$(cat "$out")"
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1)); printf 'ok   %-26s (exit %s)\n' "$name" "$got"
  else
    fail=$((fail + 1)); printf 'FAIL %-26s (exit %s, wanted %s)\n' "$name" "$got" "$want"
    printf '%s\n' "$LAST_OUT" | sed 's/^/       | /'
  fi
}

ok()   { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

echo "wifi.sh behavioural tests"
echo "========================="

# --- exit-code contract -----------------------------------------------------
run "join succeeds"        0  "WIFI_FAKE_GOOD=AAA"                  -- --no-ui pw
run "no network accepts"   1  "WIFI_FAKE_GOOD=__none__"             -- --no-ui pw
run "-f one-shot join"     0  "WIFI_FAKE_GOOD=$(printf 'BBB\nCCC')" -- -f pw
run "no password given"    2  "WIFI_FAKE_GOOD=AAA"                  -- --no-ui
run "--list-interfaces"    0  "WIFI_FAKE_GOOD=AAA"                  -- --list-interfaces
run "--help"               0  "WIFI_FAKE_GOOD=AAA"                  -- --help

# --- interactive TUI (driven by scripted keys, no real terminal) ------------
run "TUI quit"             0  "WIFI_FAKE_GOOD=$(printf 'AAA\nCCC')" "WIFI_TEST_KEYS=QUIT"            -- pw
run "TUI navigate + join"  0  "WIFI_FAKE_GOOD=$(printf 'AAA\nCCC')" "WIFI_TEST_KEYS=DOWN ENTER QUIT" -- pw
run "TUI all fail"         1  "WIFI_FAKE_GOOD=__none__"             "WIFI_TEST_KEYS=QUIT"            -- pw

# --- redacted SSIDs (no Location permission) --------------------------------
run "redacted scan"        1  "WIFI_FAKE_SCAN=" "WIFI_FAKE_REDACTED=1" "WIFI_FAKE_GOOD=__none__" "WIFI_TEST_KEYS=QUIT" -- pw

private_file() {
  [ "$(LC_ALL=C ls -ld "$1" | cut -c1-10)" = "-rw-------" ]
}

# Exercise real parsers in a subshell with fake commands and a two-round clock.
# Extract only the functions so no startup, interface or join code can run.
(
  umask 022
  sed -n '/^scan_macos_sysprofile()/,/^run_scanner()/p; /^run_scanner()/,/^}/ { /^run_scanner()/!p; }' "$WIFI" > "$work/backends.sh"
  source "$work/backends.sh"
  mv() { private_file "$1" && command mv "$@"; }
  SCAN_ROUNDS=2
  round=0
  date() { echo "$round"; }
  sleep() { round=$((round + 1)); }
  nmcli() {
    [ "$1" = -t ] || return 0
    if [ "$round" = 0 ]; then
      printf '30:AAA\n70:BBB\n'
    else
      printf '90:AAA\n50:CCC\n'
    fi
  }
  iw() {
    printf 'BSS a\n signal: -85\n SSID: AAA\nBSS b\n signal: -65\n SSID: BBB\n'
    printf 'BSS c\n signal: -55\n SSID: AAA\nBSS d\n signal: -75\n SSID: CCC\n'
  }
  scan_linux_nmcli fake "$work/nmcli"
  umask 022
  scan_linux_iw fake "$work/iw"
)
for backend in nmcli iw; do
  rows="$(cut -f1,3 "$work/$backend" | tr '\t' ' ')"
  if [ "$rows" = $'30 AAA\n70 BBB\n90 AAA\n50 CCC' ] && [ ! -e "$work/$backend.tmp" ]; then
    ok "$backend publishes all raw observations"
  else
    bad "$backend snapshot was '$rows'"
  fi
done
run "strongest per SSID" 1 "WIFI_FAKE_SCAN=$work/nmcli" "WIFI_FAKE_GOOD=__none__" -- --no-ui pw
if [ "$(grep '^trying:' "$out")" = $'trying: AAA (90%)\ntrying: BBB (70%)\ntrying: CCC (50%)' ]; then
  ok "one row per SSID in descending strength across rounds"
else
  bad "unexpected list: $LAST_OUT"
fi

# Partial producer output must never be published, even if awk exits zero.
(
  source "$work/backends.sh"
  umask 022
  SCAN_ROUNDS=2
  round=0
  date() { echo "$round"; }
  sleep() { round=$((round + 1)); }
  nmcli() {
    [ "$1" = -t ] || return 0
    if [ "$round" = 0 ]; then printf '70:BBB\n'; return 0; fi
    printf '90:partial\n'
    return 1
  }
  iw() { printf 'BSS a\n signal: -55\n SSID: partial\n'; return 1; }
  printf '70\t70%%\tBBB\n' > "$work/expected"
  cp "$work/expected" "$work/bad-iw"
  scan_linux_iw fake "$work/bad-iw" && exit 1
  cmp "$work/expected" "$work/bad-iw" || exit 1
  scan_linux_nmcli fake "$work/bad-nmcli" && exit 1
  cmp "$work/expected" "$work/bad-nmcli" || exit 1
  # The other half of the pipeline can fail after writing, too.
  iw() { echo 'BSS a'; }
  awk() { cat; return 1; }
  scan_linux_iw fake "$work/bad-iw" && exit 1
  cmp "$work/expected" "$work/bad-iw"
) && ok "failed producers and filters preserve complete snapshots" || bad "partial scan published"

(
  source "$work/backends.sh"
  # Exercise the shell writer without running system_profiler or JXA.
  system_profiler() { echo '{}'; }
  osascript() { cat >/dev/null; printf 'signal\n90\t-55 dBm\tAAA\n'; }
  umask 022
  mv() { private_file "$1" && command mv "$@"; }
  scan_macos_sysprofile fake "$work/profile" || exit 1
  private_file "$work/profile" || exit 1
  umask 022
  TMPDIR="$work"
  sed -n '/^TMPDIR_BASE=/,/^SCANFILE=/p' "$WIFI" > "$work/scratch.sh"
  source "$work/scratch.sh" || exit 1
  [ "$(LC_ALL=C ls -ld "$SCAN_DIR" | cut -c1-10)" = "drwx------" ] || exit 1
  WIFI_TEST=1 WIFI_FAKE_SCAN="$scan" WIFI_FAKE_MSG=test WIFI_FAKE_REDACTED=test \
    run_scanner fake "$SCANFILE" || exit 1
  for file in "$SCANFILE" "$SCANFILE.msg" "$SCANFILE.redacted" "$work/nmcli" "$work/iw"; do
    private_file "$file" || exit 1
  done
) && ok "private scan files with umask 022" || bad "scan file permissions"

run "no insecure scratch fallback" 1 "TMPDIR=$work/absent" "WIFI_FAKE_GOOD=AAA" -- --no-ui pw

if [[ "$LAST_OUT" == *"could not create private scan directory"* ]]; then
  ok "scratch creation fails closed"
else
  bad "missing private scratch error"
fi

# --- ordering: strongest signal first, from an unsorted scan ----------------
run "strongest-first order" 0 "NO_COLOR=" "WIFI_FAKE_GOOD=AAA" "WIFI_TEST_KEYS=QUIT" -- pw
# Check the selected row without ANSI resets inside the meter, and a dim baseline.
if [[ "$LAST_OUT" == *"▂▃▅▆▁ AAA"* && "$LAST_OUT" == *$'▂▃▅\e[2m▁▁\e[0m BBB'* ]]; then
  ok "signal meters render on selected and unselected rows"
else
  bad "missing or incorrectly styled signal meter"
fi
order="$(printf '%s\n' "$LAST_OUT" \
  | sed $'s/\x1b\\[[0-9;?]*[A-Za-z]//g' \
  | grep -oE 'AAA|BBB|CCC' | awk '!seen[$0]++' | paste -sd, -)"
if [ "$order" = "AAA,BBB,CCC" ]; then
  ok "list order is AAA,BBB,CCC"
else
  bad "list order was '$order', wanted AAA,BBB,CCC"
fi

# --- security: a hostile SSID name cannot inject terminal escapes -----------
# The SSID carries real ESC and BEL bytes; safe_text must replace every
# control byte with '?', so the name renders as the printable string below.
evilscan="$work/evil.tsv"
printf '%s\t%s\t%b\n' 80 '-60 dBm' 'Evil\033[31mX\033[0m\007End' > "$evilscan"
run "SSID escapes sanitised" 1 "WIFI_FAKE_SCAN=$evilscan" "WIFI_FAKE_GOOD=__none__" "WIFI_TEST_KEYS=QUIT" -- pw
if printf '%s' "$LAST_OUT" | grep -qF 'Evil?[31mX?[0m?End'; then
  ok "hostile SSID rendered inert (control bytes -> ?)"
else
  bad "hostile SSID was not sanitised as expected"
fi

# --- Linux join: a leading-dash SSID reaches nmcli intact ------------------
# nmcli parses global options before the object word. Check the guard keeps
# a leading-dash SSID as one positional argument to the connect subcommand.
mkdir -p "$work/bin"
cat > "$work/bin/nmcli" <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "$work/nmcli.args"
EOF
chmod +x "$work/bin/nmcli"
cat > "$work/nmcli.want" <<'EOF'
--
dev
wifi
connect
-Free-WiFi
password
pass word
ifname
wlan0
EOF
if (
  WIFI_TEST=0
  OS=Linux
  PATH="$work/bin:$PATH"
  sed -n '/^NMCLI_AWK_CLEAN=/p; /^nmcli_ssid_is_option() {/,/^}/p; /^nmcli_bssids_for_ssid() {/,/^}/p; /^join_network() {/,/^}/p' "$WIFI" > "$work/join.sh"
  source "$work/join.sh"
  join_network wlan0 '-Free-WiFi' 'pass word'
) && cmp -s "$work/nmcli.args" "$work/nmcli.want"; then
  ok "leading-dash SSID is one nmcli argument after --"
else
  bad "nmcli join arguments: $(tr '\n' '|' < "$work/nmcli.args" 2>/dev/null)"
fi

# Only exact prefixes of nmcli's --ask/--show-secrets global options (with
# one or two dashes) are swallowed; other dash-leading names stay positional.
if (
  source "$work/join.sh"
  bad_names=0
  for opt in ask show-secrets; do
    i=1
    while [ "$i" -le "${#opt}" ]; do
      p="${opt:0:i}"
      nmcli_ssid_is_option "-$p" || bad_names=1
      nmcli_ssid_is_option "--$p" || bad_names=1
      i=$((i + 1))
    done
  done
  for s in -Free-WiFi -Free-WiFi2 --help -help help - -- -askx -show-secretsx -Show ---ask; do
    nmcli_ssid_is_option "$s" && bad_names=1
  done
  exit "$bad_names"
); then
  ok "nmcli option-like SSID detection"
else
  bad "nmcli option-like SSID detection"
fi

# For those names, join by BSSID from the current nmcli list instead.
mkdir -p "$work/bin2"
cat > "$work/bin2/nmcli" <<'EOF'
#!/bin/sh
if [ "$1" = "-t" ]; then
  printf '%s\n' "$@" > "$NMCLI_LIST_ARGS"
  printf '%s\n' 'AA\:BB\:CC\:DD\:EE\:FF:-a' '11\:22\:33\:44\:55\:66:-Free-WiFi' '22\:33\:44\:55\:66\:77:-a'
  exit 0
fi
printf '%s\n' "$5" >> "$NMCLI_ARGS"
case "$5" in
  22:33:44:55:66:77) exit 0 ;;
  *) exit 1 ;;
esac
exit 0
EOF
chmod +x "$work/bin2/nmcli"
cat > "$work/nmcli.bssid.want" <<'EOF'
AA:BB:CC:DD:EE:FF
22:33:44:55:66:77
EOF
cat > "$work/nmcli.list.want" <<'EOF'
-t
-e
yes
-f
BSSID,SSID
dev
wifi
list
ifname
wlan0
EOF
if (
  WIFI_TEST=0
  OS=Linux
  PATH="$work/bin2:$PATH"
  NMCLI_ARGS="$work/nmcli.args2"
  NMCLI_LIST_ARGS="$work/nmcli.list2"
  export NMCLI_ARGS NMCLI_LIST_ARGS
  source "$work/join.sh"
  join_network wlan0 '-a' 'pass word'
) && cmp -s "$work/nmcli.args2" "$work/nmcli.bssid.want" && cmp -s "$work/nmcli.list2" "$work/nmcli.list.want"; then
  ok "option-like SSID retries BSSIDs from nmcli list"
else
  bad "BSSID fallback failed: attempts=$(tr '\n' '|' < "$work/nmcli.args2" 2>/dev/null) list=$(tr '\n' '|' < "$work/nmcli.list2" 2>/dev/null)"
fi

# An empty/absent BSSID list must fail cleanly without calling connect.
mkdir -p "$work/bin3"
cat > "$work/bin3/nmcli" <<'EOF'
#!/bin/sh
if [ "$1" = "-t" ]; then exit 0; fi
printf '%s\n' "$@" > "$NMCLI_ARGS"
exit 1
EOF
chmod +x "$work/bin3/nmcli"
if (
  WIFI_TEST=0
  OS=Linux
  PATH="$work/bin3:$PATH"
  NMCLI_ARGS="$work/nmcli.args3"
  export NMCLI_ARGS
  source "$work/join.sh"
  join_network wlan0 '--show-secrets' 'pass word'
); then
  bad "empty BSSID list should fail"
elif [ -e "$work/nmcli.args3" ]; then
  bad "empty BSSID list still attempted connect"
else
  ok "empty BSSID list fails without connect"
fi

# --- history rollover -------------------------------------------------------
day=86400
now="$(date +%s)"
mk_hist() {
  mkdir -p "$work/hist"
  {
    printf '%s\t%s\n' "$((now - 2 * day))"  "Recent"
    printf '%s\t%s\n' "$((now - 40 * day))" "Ancient"
    printf 'garbage line\n'
  } > "$work/hist/history.tsv"
}
hist_run() {  # extra wifi.sh args in "$@"
  env WIFI_TEST=1 WIFI_FAKE_IFACES=wlan-test0 "WIFI_FAKE_SCAN=$scan" \
      "WIFI_HISTORY_DIR=$work/hist" WIFI_FAKE_GOOD=__none__ WIFI_TEST_KEYS=QUIT \
      "$BASH_BIN" "$WIFI" "$@" pw </dev/null >/dev/null 2>&1
}
hfile="$work/hist/history.tsv"

mk_hist; hist_run
if grep -q 'Recent' "$hfile" 2>/dev/null \
   && ! grep -q 'Ancient' "$hfile" 2>/dev/null \
   && ! grep -q 'garbage' "$hfile" 2>/dev/null; then
  ok "history rollover drops >7d and malformed, keeps recent"
else
  bad "history rollover: $(tr '\n' '|' < "$hfile" 2>/dev/null)"
fi

mk_hist; hist_run --preserve-history
if grep -q 'Ancient' "$hfile" 2>/dev/null; then
  ok "--preserve-history keeps old entries"
else
  bad "--preserve-history dropped old entries"
fi

# --- regression guard: the live scan must not block on key input -----------
# On macOS bash 3.2, `read -n1` ignores the tty's VMIN/VTIME, so a non-blocking
# read built only from `stty min 0` blocks until a keypress and freezes the
# live scan at "0 networks". poll_key must therefore use read's own -t timeout.
pk="$(awk '/^poll_key\(\) \{/,/^\}/' "$WIFI")"
if printf '%s' "$pk" | grep -Eq 'read[^|]*-t ' ; then
  ok "poll_key uses a read timeout (no blocking live scan)"
else
  bad "poll_key has no read timeout -- the live scan will hang on bash 3.2"
fi

# The platform's bash must actually honour a whole-second read timeout, which
# is the primitive the fix relies on. Verified over a pty when python3 exists.
if command -v python3 >/dev/null 2>&1; then
  if python3 "$here/read_timeout_probe.py" "$BASH_BIN"; then
    ok "read -rsn1 -t 1 times out without input (primitive works here)"
  else
    bad "read -rsn1 -t 1 did not time out -- poll_key would block"
  fi
else
  note "read-timeout pty probe skipped (python3 not found)"
fi

# --- regression guard: the scanner's backend must be reaped, not orphaned ----
# Killing only the shell subshell leaves the swift/nmcli backend running for the
# rest of the scan window. start_scan therefore makes the scanner its own
# process-group leader and stop_scan kills the whole group (negative PID).
if awk '/^start_scan\(\) \{/,/^\}/' "$WIFI" | grep -q 'set -m' \
   && awk '/^stop_scan\(\) \{/,/^\}/' "$WIFI" | grep -q 'kill -TERM "-\$SCAN_PID"'; then
  ok "scanner runs in its own process group and is reaped as a group"
else
  bad "stop_scan may orphan the scan backend (no process-group kill)"
fi

# --- regression guard: the live scan keeps going until discovery settles ------
if awk '/^phase_scan\(\) \{/,/^\}/' "$WIFI" | grep -q 'SCAN_STABLE'; then
  ok "live scan uses a plateau (keeps finding networks past the first scan)"
else
  bad "phase_scan has no plateau -- only the first scan's networks will show"
fi

echo
echo "-------------------------"
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
