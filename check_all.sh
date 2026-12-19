#!/usr/bin/env bash
# Run every check for this repo: syntax, lint (if available), and the
# behavioural tests. No Wi-Fi hardware is touched; no network is joined.
#
#   ./check_all.sh
#
# Exits non-zero if any gate fails. shellcheck is used when installed and
# skipped (with a note) when not, so the script still runs on a bare machine.

set -u
cd "$(dirname "$0")" || exit 2

rc=0
step() { printf '\n== %s ==\n' "$1"; }

step "bash -n (syntax)"
if bash -n wifi.sh; then echo "ok"; else echo "FAILED"; rc=1; fi

step "shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S style wifi.sh; then echo "ok"; else echo "FAILED"; rc=1; fi
else
  echo "skipped (shellcheck not installed)"
fi

step "behavioural tests"
if bash tests/run.sh; then echo "ok"; else echo "FAILED"; rc=1; fi

printf '\n'
if [ "$rc" -eq 0 ]; then echo "ALL CHECKS PASSED"; else echo "CHECKS FAILED"; fi
exit "$rc"
