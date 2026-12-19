# WhatsMyHotelWifi

For when a hotel gives you the Wi-Fi password but not the network name.

The script scans for visible networks and tries your password against each SSID,
strongest signal first, until one accepts it.

## Usage

```bash
./wifi.sh 'the-password'
```

It exits 0 after joining a network and non-zero if none accepts the password.
Scanning takes about 20 seconds or more before the first attempt.

## Requirements

- macOS (uses `networksetup` and CoreWLAN)
- Swift, included with Xcode or the Command Line Tools (`xcode-select --install`)
