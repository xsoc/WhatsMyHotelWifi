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

With no password on the command line you are prompted for one (it is not
echoed), so the password need not appear in your shell history.

An interactive list opens by default (when run in a terminal). Networks appear
as they are found; each is tried and marked; the cursor lands on the strongest
one that worked.

For a quick one-shot connect without the list, `wifi.sh -f 'the-password'`
joins the strongest network that accepts the password and stops.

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
-f, --first             just join the strongest network that accepts the
                        password, without trying the rest (non-interactive
                        unless --ui is also given); -1 is an alias
-t, --timeout N         seconds to scan before trying (default 20)
-i, --interface IFACE   use a specific Wi-Fi interface
    --no-ui             non-interactive: scan, try strongest-first, print
    --ui                force the interactive list
    --preserve-history  do not roll over old history entries this run
    --list-interfaces   list detected Wi-Fi interfaces and exit
-h, --help              show this help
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

- Networks appear in the list a few at a time, not one by one. macOS (and the
  Linux scanners) only refresh the radio scan every ~10 seconds, so each refresh
  reveals another batch. A live timer and spinner in the header show it is still
  scanning between batches. The list view keeps scanning until the count stops
  growing for a while, then moves on — so in a crowded place (a hotel with many
  rooms on one password) you will see the list fill out over the first 20–40
  seconds.
  `-t N` caps the scan at N seconds; it still stops early once no new networks
  appear. `-f` skips all this and joins the strongest match straight away.
- macOS may hide network names (showing `<redacted>`) from tools without
  Location permission. If that happens the tool says so; grant Location access
  to your terminal, or install Swift, which is not subject to it.
- A local history of networks you have joined is kept only on your machine (it
  is never transmitted) to mark familiar networks. Entries older than 7 days are
  rolled over automatically; override the window with `WIFI_HISTORY_DAYS`, keep a
  single run's entries with `--preserve-history`, relocate the file with
  `WIFI_HISTORY_DIR`, or turn it off with `WIFI_NO_HISTORY=1`. The file is
  created `0600` in a `0700` directory.
- The password is handed to the system Wi-Fi tool (`networksetup` on macOS,
  `nmcli` on Linux), which takes it as a command argument, so it is briefly
  visible in that process's arguments on your own machine while joining. This is
  how those tools work; the password is never written to a file or transmitted
  by this script.

## Development

Run the checks with:

```sh
./check_all.sh
```

This runs `bash -n`, `shellcheck` (when installed), and the behavioural tests in
`tests/run.sh`. The tests drive the script through built-in `WIFI_TEST=1` hooks
that feed fake scan results, so they never touch Wi-Fi hardware or join a
network.

## License

Released into the public domain under the [Unlicense](LICENSE). Do whatever you
want with it.
