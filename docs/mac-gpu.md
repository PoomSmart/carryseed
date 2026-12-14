<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# A Metal device for iOS on the Mac

On the Mac, iOS runs in a Linux VM (Virtualization.framework) and gets no GPU:
`MTLCreateSystemDefaultDevice()` returns nil. That one gap is why the Camera shows no picture
(`FigCapturePreviewSinkPipeline` asks `+[FigMetalContext metalDevice]` first and builds nothing
without one; Photo mode then aborts with "Output can't be nil"), why Maps' map is grey, and why
Games, Measure and Apple Vision Pro do not start.

**Status (0.1.6):** option A below is in. `scripts/build-gpu-linux.sh` builds the host for
Linux into `build/gpu-linux`; the runtime image has lavapipe (Mesa 25.0 from Debian 12's
backports); `docker/entrypoint.sh` starts the host and boots with `--gpu-only cameracaptured`.
`metaltri` passes on it, and the Camera shows its preview and takes photos. The host holds about
1.4 GiB once cameracaptured has compiled its kernels, and does next to no work while the preview
runs.

## What exists

On Android, iOS's Metal loads reims-vgpu's guest driver (`reims-graphics.bundle`); ikernel carries
its accelerator calls over `--gpu SOCKET` (`kernel/gpu_link.h`) to `gpu-host`, which runs them on
Vulkan through metal2vulkan. The link needs **shared memory** between ikernel and the host: the
region's file comes over `SCM_RIGHTS` and both map it (the control ring, the blocks). Showing
frames from the host (`kPresent`) and surfaces in place (`kSurfaceRam`) are optional: a host that
answers `kIOReturnUnsupported` has ikernel show the surface's pages itself, as today.

`gpu-host.cpp` itself is plain POSIX; only `display_out.hpp` (AHardwareBuffer, AImageReader) is
Android's. reims-vgpu is a Linux program first (the Android port is a mechanical step,
`android-as-linux.py`), and it runs on lavapipe, Mesa's CPU Vulkan driver (reims-ctl pins VMs to
it; its accuracy ledger measures it).

## Options

| | How | Real GPU | Effort | Verdict |
| --- | --- | --- | --- | --- |
| A | Inside the VM: reims-vgpu + metal2vulkan for `aarch64-unknown-linux-gnu`, on **lavapipe**; `gpu-host` built for Linux with no display output | no (CPU) | small: days | **first step** |
| B | `gpu-host` on the Mac (reims-vgpu on Mesa's KosmicKrisp or MoltenVK), ikernel reaching it over vsock | yes | large | needs a VMM whose guest RAM the Mac can map (Virtualization.framework's cannot): the spike below works on QEMU+HVF |
| C | Change the VMM: Hypervisor.framework with virtio-gpu (Venus, Vulkan to the Mac's Metal), as libkrun/krunkit do; then A's stack on the VM's real Vulkan | yes | very large (a new VMM under the app) | later |

Virtualization.framework's graphics device for Linux guests is a 2D scanout; it has no 3D or
Vulkan path, so a real GPU in the VM means C (or a Mac-side host with shared memory, which only a
VMM of our own gives, i.e. C again).

## A in detail

1. Build reims-vgpu's host library and `reims-vgpu-compile` for `aarch64-unknown-linux-gnu`
   (`scripts/build-gpu.sh lib` with a Linux target, in the Docker builder).
2. Build `gpu-host` for Linux with `display_out.hpp` replaced by a stub: `kPresent` and
   `kSurfaceRam` answer `kIOReturnUnsupported`.
3. Add `mesa-vulkan-drivers` (lavapipe) to the runtime image; check metal2vulkan's floor accepts
   it (it does on x86-64 per reims-vgpu's docs; check on arm64).
4. Start `gpu-host` in `docker/entrypoint.sh` / `vm/init`, put the bundle in the root, boot with
   `--gpu`.

**Cost of the CPU.** Everything Metal draws then rasterizes on lavapipe. The window server and
apps already draw on Core Animation's own CPU renderer, which is likely faster than Metal on
lavapipe, so keep them there and give the device only to the processes that need it. ikernel has
`--gpu-not NAME` (deny); this needs the converse, `--gpu-only NAME` (allow), so that
`cameracaptured` (and Camera, Maps, …) get the device and backboardd keeps the CPU path. Watch
`cameracaptured`'s start: it compiles some 470 video pipelines (`scripts/boot-gpu.sh`), which on
lavapipe means LLVM compiles at boot.

**First milestone:** `tests/guest` `metaltri` passes in Docker on lavapipe
(`scripts/test-gpu.sh /usr/local/bin/metaltri`). **Second:** the Camera's preview shows the movie
from Settings > Device > Camera, with `--gpu-only cameracaptured`. Measure the frame rate before
deciding which apps get the device by default.

## The spike: gpu-host on the Mac, the region in guest RAM (branch `spike/mac-gpu`)

B's blocker is shared memory, and a VMM that lets go of it removes it: the guest's RAM is
memory the VMM maps, so the Mac can map it too. The spike first checked that end to end with
QEMU+HVF, then moved to **libkrun** with a small patch of ours (below, "On libkrun"), which the
app now uses.

**How (QEMU, `spikes/mac-gpu/qemu.sh`).** The guest has two NUMA nodes: node 0 is plain RAM, node 1 a small file the Mac maps
too (`memory-backend-file,share=on`; Homebrew's QEMU has no ivshmem on macOS), 3 GiB holding two
1 GiB huge pages (`hugepagesz=1G hugepages=0:0,1:2`). Backing *all* guest RAM with a file on APFS
stalled the UI for seconds (`kernel lock … held > 5 s` in kevent); with only the GPU node a file,
the stalls are gone. With `--gpu tcp:HOST:PORT`, ikernel makes the GPU region out of one huge
page (`memfd_create(MFD_HUGETLB | MFD_HUGE_1GB)`), reads its physical address from
`/proc/self/pagemap` and sends it in `kHello` (`region_phys`); every client maps the whole page at
its window (a huge page cannot be split into grants). The second page is the surface RAM
(`surface_phys`): each process maps it whole once (`gpu::surface_window`) and every IOSurface lies
at its offset there, so surfaces are drawn in place as on Android; a dropped surface is zeroed
instead of punched out. `gpu-host --tcp PORT --guest-ram FILE --guest-ram-base ADDR` (node 1's
guest-physical base) maps both pages from the file, creates the device over the first
(reims-vgpu's `region_base`/`region_length`) and gives it the second as its memory map; on the
Mac's 16 KiB pages it takes `PAGES_16K`, which the surfaces' pages need. Nothing crosses as a
descriptor; calls go as before, framed over TCP (gpu-host listens on loopback only). The host is
native: reims-vgpu built by its own `cargo xtask dist`, Vulkan on Mesa 26.3 **KosmicKrisp**
(Homebrew `mesa`, `vulkan-loader`), on the Apple GPU. MoltenVK misses metal2vulkan's floor.

**Measured (Apple M6):**

| Check | Result |
| --- | --- |
| Shared RAM, both ways (`/dev/mem` window; 100 000 handshakes; 4 MiB checksum) | coherent |
| Atomics: 5 M `fetch_add` from each side on one word of the huge page | 10 000 000, exact |
| `metaltri` over the link | `RgfxMetalDevice "Apple M6"`, 0 wrong pixels, compute right |
| Every process on the GPU (Android's `--guest-env` set: `CA_DISABLE_PRECOMPILED_PIPELINES=1`, …) | Lock Screen, Home Screen, widgets, wallpaper, apps drawn on the Mac's GPU |
| 2 s drags on the Home Screen | 165–190 frames each, no `held > 5 s` |
| Camera, frames from a movie (`camsrc.py` or the app's movie source) | live preview ~34 fps, the host near 0% CPU |
| Taking a photo | saved to DCIM and shown in Photos (needs the surface RAM: without it `IOSurface` textures in place are refused and the capture never completes) |

**On libkrun.** libkrun (Apache-2.0, Hypervisor.framework, `stable-1.19.x`) has a custom kernel
(`krun_set_kernel`), read-only disks (`krun_add_disk2`) and vsock ports joined to host Unix
sockets (`krun_add_vsock_port2`), but no way to give or reach the guest's RAM. Our patch
(`spikes/mac-gpu/libkrun/0001`, `krun_set_ram_fd`) backs the RAM with a caller's shared memory
object. `krun-vm` (`spikes/mac-gpu/krun-vm.c`, built with libkrun by
`spikes/mac-gpu/build-libkrun.sh`) makes that object with `shm_open` (anonymous: never on disk,
so none of the APFS stalls), starts `gpu-host --unix SOCK --guest-ram /dev/fd/N
--guest-ram-base 0x80000000` over it, and boots with `hugepagesz=1G hugepages=2
carryseed.gpu=vsock:2:5555`. All of RAM being shared, the huge pages lie in it wherever the
kernel puts them: no NUMA node. ikernel dials `vsock:2:5555`, which libkrun joins to gpu-host's
socket (the same stream and pages as `tcp:`); the service's ports and 27044 (shutdown) are
Unix sockets beside it, reached as Virtualization.framework's vsock is, through the guest's
vsock relay. The process that runs libkrun must ignore SIGPIPE: a write to a socket the Mac side
closed otherwise ends the VM. The network is gvproxy's NAT (gvisor-tap-vsock, Apache-2.0, as
podman uses on macOS): with `CARRYSEED_GVPROXY=PATH`, `krun-vm` starts `gvproxy -listen-vfkit
unixgram://SOCK -ssh-port -1` and adds a virtio-net device over it (`krun_add_net_unixgram`,
`NET_FLAG_VFKIT`); the guest's DHCP gets 192.168.127.2. Without it `vm/init` runs with no
network device.

| Check (libkrun, Apple M6) | Result |
| --- | --- |
| Launch to Home Screen | ~25 s, surfaces in place |
| 2 s drags | 144–150 frames each, no `held > 5 s` |
| Camera from a movie, a photo | preview, photo saved and shown |
| Network (gvproxy) | DHCP lease 192.168.127.2 from 192.168.127.1; iOS reaches Apple's servers (QUIC on 443) |
| Shutdown (27044) | guest powers off, `krun-vm` exits 0, gpu-host and gvproxy end |

**In the app.** Settings → General → "Use the Mac's GPU (experimental)" (`vmGPU`) runs `krun-vm`
from the app bundle (`GuestVM.swift`'s `GPUBoot`): `tools/mac-panel/bundle-gpu.sh` copies in
`krun-vm` (signed with `hypervisor.entitlements`), `libkrun.dylib`, gpu-host and their Homebrew
libraries (~53 MB), the service's ports go through the same loopback bridges to `krun-vm`'s
sockets, the console to `vm.log`, gpu-host to `gpu-host.log`, shutdown through 27044 then
SIGTERM. `vm/init` reads `carryseed.gpu=` from the kernel command line and the entrypoint gives
every process the device. The QEMU layout stays in `spikes/mac-gpu/qemu.sh` (it reaches the
host by `tcp:` and QEMU's user network).

**What it took beyond the link.** KosmicKrisp has no fragment shader interlock and no
`VK_EXT_rasterization_order_attachment_access`, so the device now answers raster order groups
from what the translator enabled (patch `reims-vgpu/0025`); with precompiled pipelines off, as on
Android, backboardd stops asking for `inplace_copy_lph`. Format 546 (`RGB10_420_2P_PACKED`) maps
to the refused-pass YCbCr form (`metal2vulkan/0043`). ikernel's own descriptors must sit in the
private range (`fileport::kPrivate`): a low one is a guest's to take.

**The screen in the window.** gpu-host on the Mac draws each present into a `CAMetalLayer` of
its own (reims-vgpu's `rvg_macos_set_metal_layer`, patch `reims-vgpu/0026`, which draws into a
layer the host gives with no application or run loop of the library's) inside a Core Animation
context (`gpu/host/display_out_mac.mm`). The app learns the context's ID over `display.sock` and
shows it through a `CALayerHost` over the panel's image: the window server composites the GPU's
frames, with no copy back through the VM, no 30 fps panel cap and no 14 MB frames over vsock.
gpu-host tells the app whether the layer has the guest's picture (`IDLV`; else the panel's image
shows), the app tells gpu-host whether its window is on screen (`IDSH`; else presents fall back
to the panel link). `CAContext`/`CALayerHost` are private QuartzCore classes, the pattern
Chromium's GPU process uses. Checked: page swipes drawn in the window from the layer while the
panel link carried 2 frames.

**Each process's own blocks.** The region and the surface RAM are 1 GiB huge pages, which cannot
be split into grants, so every process first mapped both whole. ikernel now maps them through
`/dev/mem` by guest-physical address: each block the host grants, unmapped on free, and each
surface on its own, as over Unix. The VM's kernel is built without `CONFIG_STRICT_DEVMEM` for
that; only root (ikernel) opens `/dev/mem`. ikernel logs which way it maps.

**Videos through the Mac's encoder.** iOS's VideoToolbox, finding
`AppleVideoToolboxParavirtualizationDriver`, sends its codecs' `vtpv` messages to the host as a
macOS guest's does. ikernel answers the service (`kernel/vt.cpp`, after reims-vgpu's guest kext:
selectors 0–4, the shared data queue and its notification port, routes by session UUID, lends and
`rels`): a message's bytes sit in a block of the surface RAM, the surfaces it lends are in the
surface RAM already, and gpu-host posts it as `VT_MESSAGE` and answers its `VT_STATUS`
(gpu_link's `kVtSend`); the host's messages (`VT_MESSAGE` events and the VT ring) go to every
process's listener (`kVtListen`), which routes them. gpu-host takes `VT_MESSAGES`/`VT_RING` on the
Mac only, where the surfaces are in place. Every process but `cameracaptured` is told
`kern.hv_vmm_present` 1 (told so, `cameracaptured` waits for a paravirtual scaler nobody offers
and never captures). Checked: at boot the processes that list codecs get the host's (`encs`,
`decs`), thumbnails and video play decode on the host, and a Camera recording encoded on the Mac
(each frame lent, `Eemt` samples back, `rels` for each lend) played in Photos, twice.

**Open:**

- Camera: a few compute kernels are still refused (`StyleEngine::Apply`, …), as on lavapipe.
- A movie under `~/Desktop`, `~/Documents` or `~/Downloads` needs the app's folder permission:
  macOS asks once, and until it is answered the read waits and the preview stays black.
- Recording is not reliable yet: `cameracaptured` does not always choose the Mac's encoder. In 2
  of 5 recordings it did and the movie played; in the others it took iOS's software H.264 encoder
  (`H264SW.videocodec`), which faults in `cameracaptured` or `videocodecd` (a null read) or
  leaves a movie Photos cannot play. That fault is older than the paravirtual codecs: on the
  commit before them, 3 recordings of 3 in the GPU mode faulted at the same two addresses and
  none was saved (10 faults, `cameracaptured` restarted each time). A later recording in the
  same `cameracaptured` did not open a session on the host at all. Why it chooses, and why the
  software encoder faults here, are the next things to find.
- The wallpaper shows white bands and lines in the GPU mode (as before this work).
- gpu-host trusts the VM to name its own RAM (loopback TCP or the VM's own socket).
- The GPU mode is 2 GiB more memory (the huge pages) and ~53 MB more app (`Resources/gpu`);
  libkrun (Apache-2.0), Mesa (MIT) and their libraries' licenses are listed in the bundle's
  `LICENSES.txt`.
- **The VMM.** libkrun with our patch carries it now (`spikes/mac-gpu/libkrun/0001`, on
  `stable-1.19.x`). The same feature ported to libkrun's `main` (2.0, a builder API) is ready to
  send upstream: `spikes/mac-gpu/libkrun/main/0001`, `VmmBuilder::guest_ram_fd`; it builds, its
  tests and clippy pass and its C header is the generated one, but no VM has booted on `main` yet
  and it has not been sent. A VMM of our own stays the fallback.

## Sources

- reims-vgpu's README, `docs/video/bugs.md` (lavapipe pinning), `docs/accuracy-ledger.md`
- [Mesa: Virtio-GPU Venus](https://docs.mesa3d.org/drivers/venus)
- [Apple: Virtualization](https://developer.apple.com/documentation/virtualization)
