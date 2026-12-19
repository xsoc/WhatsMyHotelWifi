#!/usr/bin/env bash
set -u

if [ $# -lt 1 ]; then
  echo "usage: wifi.sh <wifi-password>"
  exit 2
fi
PW="$1"

DEV="$(networksetup -listallhardwareports | awk '/Wi-Fi|AirPort/{getline; print $2; exit}')"
[ -z "$DEV" ] && DEV="en0"
echo "using interface: $DEV"

ssids=""
# Check for developer tools first: without them, /usr/bin/swift opens an install dialog.
if xcode-select -p >/dev/null 2>&1 && xcrun --find swift >/dev/null 2>&1; then
ssids="$(/usr/bin/swift - <<'SWIFT'
import CoreWLAN
import Foundation
guard let i = CWWiFiClient.shared().interface() else { exit(1) }
var best = [String: Int]()  // SSID -> strongest RSSI seen on any BSSID or band
for _ in 0..<20 {
  if let nets = try? i.scanForNetworks(withName: nil) {
    for n in nets {
      if let s = n.ssid, !s.isEmpty {
        let rssi = n.rssiValue == 0 ? Int.min : n.rssiValue  // 0 means no reading
        best[s] = max(best[s] ?? Int.min, rssi)
      }
    }
  }
  Thread.sleep(forTimeInterval: 1.0)
}
// strongest first, ties by name
for (s, _) in best.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }) { print(s) }
SWIFT
)"
fi

# Fallback with built-in tools only, for when Swift is missing or lists nothing.
if [ -z "$ssids" ]; then
echo "no results from Swift, scanning with system_profiler"
# The first output line is a status word, the rest are SSIDs.
report="$(PROFILE="$(system_profiler -json SPAirPortDataType 2>/dev/null)" osascript -l JavaScript 2>/dev/null <<'JS'
function run() {
  var env = $.NSProcessInfo.processInfo.environment
  var root = JSON.parse(ObjC.unwrap(env.objectForKey("PROFILE")))
  var best = new Map()  // SSID -> strongest signal in dBm
  var hidden = 0, signals = 0
  root.SPAirPortDataType[0].spairport_airport_interfaces.forEach(function (i) {
    var nets = (i.spairport_airport_other_local_wireless_networks || []).slice()
    if (i.spairport_current_network_information) nets.push(i.spairport_current_network_information)
    nets.forEach(function (n) {
      var name = n._name
      if (!name || /[\r\n]/.test(name)) return
      if (name === "<redacted>") { hidden++; return }
      var rssi = parseInt(n.spairport_signal_noise, 10)  // "-50 dBm / -90 dBm"
      if (rssi) signals++
      else rssi = -Infinity
      if (!best.has(name) || rssi > best.get(name)) best.set(name, rssi)
    })
  })
  if (!best.size) return hidden ? "redacted" : "none"
  var names = Array.from(best.keys())
  if (signals) names.sort(function (a, b) {
    if (best.get(a) !== best.get(b)) return best.get(b) - best.get(a)
    return a < b ? -1 : 1
  })
  return [signals ? "sorted" : "unsorted"].concat(names).join("\n")
}
JS
)"
case "${report%%$'\n'*}" in
  sorted) ;;
  unsorted) echo "no signal strength available: networks are tried unsorted" ;;
  none) ;;
  redacted)
    echo "macOS hid the network names (<redacted>), so there is nothing to try." >&2
    echo "Allow Location Services for your terminal app (System Settings > Privacy & Security)," >&2
    echo "or install Swift with: xcode-select --install" >&2
    exit 1 ;;
  *) echo "could not read the Wi-Fi scan from system_profiler" >&2; exit 1 ;;
esac
ssids="$(printf '%s\n' "$report" | sed 1d)"
fi

count=$(printf '%s\n' "$ssids" | grep -c .)
echo "found $count networks"

while IFS= read -r ssid; do
  [ -z "$ssid" ] && continue
  echo "trying: $ssid"
  out="$(networksetup -setairportnetwork "$DEV" "$ssid" "$PW" 2>&1)"
  [ -z "$out" ] && { echo "JOINED: $ssid"; exit 0; }
done <<< "$ssids"
echo "No SSID accepted the password."
exit 1
