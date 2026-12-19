# WhatsMyHotelWifi

For when a hotel gives you the Wi-Fi password but not the network name.

The script scans for visible networks and tries your password against each SSID,
strongest signal first, until one accepts it.

## Usage

```bash
./wifi.sh 'the-password'
```

It exits 0 after joining a network and non-zero if none accepts the password.
With Swift, scanning takes 20 seconds or more before the first attempt.

## Requirements

- macOS. Only built-in tools are needed (`networksetup`, `system_profiler`, `osascript`).
- Recommended: Swift, included with Xcode or the Command Line Tools
  (`xcode-select --install`), for scanning with CoreWLAN.

## Scanning without Swift

If Swift is missing or lists no networks, the script reads `system_profiler SPAirPortDataType`
instead. Networks are still tried strongest first. If no signal strength is reported, the
script says the order is unsorted.

macOS may hide network names (`<redacted>`) from apps without Location permission.
The script then says so and stops. Allowing Location Services for your terminal app may
not be enough on every macOS version; installing Swift is the other option.
