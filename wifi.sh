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
