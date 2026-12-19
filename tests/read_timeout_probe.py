#!/usr/bin/env python3
"""Probe that `read -rsn1 -t 1` times out without input, over a real pty.

This is the primitive wifi.sh's poll_key relies on to keep the live scan
refreshing without blocking for a keypress. Exits 0 if the timed read returns
on its own within a couple of seconds (no input sent), 1 otherwise.
"""
import os
import pty
import select
import sys
import time

bash = sys.argv[1] if len(sys.argv) > 1 else "/bin/bash"

script = r"""
stty -echo -icanon min 1 time 0 2>/dev/null
if IFS= read -rsn1 -t 1 k 2>/dev/null; then echo PROBE_GOTKEY; else echo PROBE_TIMEOUT; fi
stty echo icanon 2>/dev/null
"""

pid, fd = pty.fork()
if pid == 0:
    os.execv(bash, [bash, "-c", script])

buf = b""
deadline = time.time() + 4  # generous; a working timeout fires at ~1s
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.2)
    if r:
        try:
            data = os.read(fd, 1024)
        except OSError:
            break
        if not data:
            break
        buf += data
        if b"PROBE_TIMEOUT" in buf or b"PROBE_GOTKEY" in buf:
            break
try:
    os.close(fd)
except OSError:
    pass

# We sent no input, so a correct timeout prints PROBE_TIMEOUT. If the read
# blocked, neither token appears before the deadline.
sys.exit(0 if b"PROBE_TIMEOUT" in buf else 1)
