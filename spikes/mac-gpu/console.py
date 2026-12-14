# SPDX-License-Identifier: GPL-3.0-or-later
# Runs one command at the QEMU guest's serial console: console.py SOCKET SECONDS COMMAND
import socket,sys,time
s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(1)
s.send(b"\n"); time.sleep(0.5)
try:
    while s.recv(65536): pass
except Exception: pass
s.send(sys.argv[3].encode()+b"\n"); time.sleep(float(sys.argv[2])); out=b""
try:
    while True:
        d=s.recv(65536)
        if not d: break
        out+=d
except Exception: pass
print(out.decode(errors="replace"))
