# WhatsMyHotelWifi

For when a hotel (or cafe, or airport) gives you the Wi-Fi password but not
the network name — or gives one password that works on dozens of look-alike
networks, one per room, and you can't tell which is yours.

It scans the air, lists every network it can see with signal strength
(strongest first), tries your password against each, and marks each one with
a tick or a cross. It then drops you on the strongest network that accepted
the password so you can connect — or move the cursor and pick a different one.

```
 WhatsMyHotelWifi   iface:en0  ready
 connected: HotelRoom-19  --  pick another and press enter if this isn't it
   st  signal     bars  SSID
>  v  -52 dBm    ####- HotelRoom-19 *(today)
   v  -58 dBm    ####- HotelRoom-09
   v  -61 dBm    ####- HotelRoom-13
   x  -75 dBm    ##--- CoffeeBar Free
   ...
```

## Usage

```bash
./wifi.sh 'the-password'
```

An interactive list opens by default (when run in a terminal). Networks appear
as they are found; each is tried and marked; the cursor lands on the strongest
one that worked.

### Keys

| key              | action                              |
| ---------------- | ----------------------------------- |
| up / down (k/j)  | move the cursor                     |
| enter            | join the selected network           |
| t                | try the selected network            |
| a                | try all networks not yet tried      |
| s / esc          | stop the current sweep              |
| r                | rescan                              |
| q                | quit                                |

### Options

```
-i, --interface IFACE   use a specific Wi-Fi interface
-1, --first             stop the first sweep at the first network that works
    --scan-secs N        seconds to scan before trying (default 20)
    --no-ui              non-interactive: scan, try strongest-first, print
    --list-interfaces    list detected Wi-Fi interfaces and exit
-h, --help               show this help
```

Without a terminal (in a pipe or a script), or with `--no-ui`, it runs
non-interactively: scan, try each network strongest-first, print the results,
and exit 0 if one was joined or non-zero if none accepted the password.

## Many networks, one password

Adjacent venues often reuse a generic password, and a single hotel may
broadcast a separate network per room. The sweep will show a tick against
every network that accepted the password — possibly dozens. The strongest
one is usually the access point closest to you (your own room), which is why
the cursor starts there. Networks you have joined before are marked with a
`*` and how long ago, so you can recognise the right one on a return visit.

## Requirements

- **macOS**: works with only built-in tools (`networksetup`, `system_profiler`,
  `osascript`). Installing Swift (via Xcode or the Command Line Tools,
  `xcode-select --install`) enables a faster live scan via CoreWLAN.
- **Linux**: needs NetworkManager's `nmcli` to scan and join. `iw` is used as a
  scan-only fallback where `nmcli` is absent (joining then needs `nmcli`).

Choose the interface with `-i`; if several Wi-Fi interfaces are present and
none is given, you are asked which to use.

## Notes

- macOS may hide network names (showing `<redacted>`) from tools without
  Location permission. If that happens the tool says so; grant Location access
  to your terminal, or install Swift, which is not subject to it.
- A local history of networks you have joined is kept only on your machine (it
  is never transmitted) to mark familiar networks. Set `WIFI_HISTORY_DIR` to
  move it, or `WIFI_NO_HISTORY=1` to turn it off.
