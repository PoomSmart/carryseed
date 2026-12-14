# SPDX-License-Identifier: GPL-3.0-or-later
# Test frame source for the camera link (tools/mac-panel/CameraLink.swift's wire format):
# a movie, decoded by ffmpeg to 1280x720 NV12 at 30 fps, turned like the Mac app turns frames.
import socket, struct, subprocess, sys, time
port, movie = int(sys.argv[1]), sys.argv[2]; W, H = 1280, 720; N = W * H * 3 // 2
def frames():
    p = subprocess.Popen(["ffmpeg", "-loglevel", "error", "-stream_loop", "-1", "-re", "-i", movie,
                          "-vf", "transpose=2,scale=1280:720", "-r", "30", "-pix_fmt", "nv12",
                          "-f", "rawvideo", "-"], stdout=subprocess.PIPE)
    try:
        while True:
            b = p.stdout.read(N)
            if len(b) < N: return
            yield b
    finally:
        p.kill()
while True:
    try:
        s = socket.create_connection(("127.0.0.1", port)); mode = s.recv(1)
        if not mode: raise OSError("closed")
        print("camera opened, mode", mode[0], flush=True)
        s.sendall(struct.pack("<4I", W, H, W, H))
        for f in frames():
            s.sendall(b"\0" + struct.pack("<q", time.monotonic_ns()) + f)
    except OSError:
        time.sleep(1)
