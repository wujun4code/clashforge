"""Emit only legacy guest check IDs/status; caller's bash pipefail retains exit."""
import re
import sys

ansi = re.compile(rb'\x1b\[[0-9;]*m')
check = re.compile(rb'\b(PASS|WARN|FAIL)\s+\[((?:PR|SL|SN|SV|TUN)-[0-9]{2}[a-z]?)\]')
for line in sys.stdin.buffer:
    match = check.search(ansi.sub(b'', line))
    if match:
        print(*(s.decode('ascii') for s in match.groups()), flush=True)
