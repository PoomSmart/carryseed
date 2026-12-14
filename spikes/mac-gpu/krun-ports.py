# SPDX-License-Identifier: GPL-3.0-or-later
# The libkrun VM's ports (krun-vm.c's SOCKETS-DIR/PORT.sock) on 127.0.0.1, at PORT + 200 as
# qemu.sh forwards them, so that tools/panel.py and camsrc.py reach them unchanged:
#   python3 krun-ports.py SOCKETS-DIR
import os, socket, sys, threading

def pipe(a, b):
    try:
        while (d := a.recv(1 << 16)):
            b.sendall(d)
    except OSError:
        pass
    for s in (a, b):
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

def serve(port, path):
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", port + 200))
    listener.listen(8)
    while True:
        client, _ = listener.accept()
        guest = socket.socket(socket.AF_UNIX)
        try:
            guest.connect(path)
        except OSError:
            client.close()
            continue
        for a, b in ((client, guest), (guest, client)):
            threading.Thread(target=pipe, args=(a, b), daemon=True).start()

for port in (27042, 27043, 27044, 27045, 27046, 8080):
    threading.Thread(target=serve, args=(port, os.path.join(sys.argv[1], f"{port}.sock")),
                     daemon=True).start()
threading.Event().wait()
