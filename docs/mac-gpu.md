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

B's blocker is shared memory, and a VMM of our own removes it: the guest's RAM is memory the
VMM maps, so the Mac can map it too. The spike checks that end to end with QEMU+HVF standing in
for that VMM (`spikes/mac-gpu/`), before writing one.

**How.** The guest has two NUMA nodes: node 0 is plain RAM, node 1 a small file the Mac maps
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

**In the app.** Settings → General → "Use the Mac's GPU (QEMU, experimental)" (`vmGPU`) boots
the same layout from the app bundle (`GuestVM.swift`'s `GPUBoot`): gpu-host and QEMU with their
Homebrew libraries copied in by `tools/mac-panel/bundle-gpu.sh` (QEMU signed with
`qemu.entitlements` for the hypervisor), the service's ports as QEMU host forwards behind the
same loopback bridges, shutdown through port 27044 then QMP. `vm/init` reads `carryseed.gpu=`
from the kernel command line and the entrypoint gives every process the device.

**What it took beyond the link.** KosmicKrisp has no fragment shader interlock and no
`VK_EXT_rasterization_order_attachment_access`, so the device now answers raster order groups
from what the translator enabled (patch `reims-vgpu/0025`); with precompiled pipelines off, as on
Android, backboardd stops asking for `inplace_copy_lph`. Format 546 (`RGB10_420_2P_PACKED`) maps
to the refused-pass YCbCr form (`metal2vulkan/0043`). ikernel's own descriptors must sit in the
private range (`fileport::kPrivate`): a low one is a guest's to take.

**Open:**

- **Showing frames.** The panel reads the screen as today (about 60 fps, enough);
  `kPresent` to a Mac window (CAMetalLayer) does not exist yet.
- Camera: a few compute kernels are still refused (`StyleEngine::Apply`, …), as on lavapipe.
- A movie under `~/Desktop`, `~/Documents` or `~/Downloads` needs the app's folder permission:
  macOS asks once, and until it is answered the read waits and the preview stays black.
- Videos record and save but do not play, as in the VZ mode (`KNOWN-ISSUES.md`: no hardware
  video encoder). reims-vgpu's paravirtual VideoToolbox over the Mac's encoder would be the way.
- One huge page for all clients: no per-process isolation of the region; the TCP port has no
  authentication (loopback only). Both are spike shortcuts.
- The QEMU mode is 3 GiB more memory and ~100 MB more app (`Resources/gpu`); QEMU (GPL-2.0), Mesa (MIT) and their libraries' licenses are
  listed in the bundle's `LICENSES.txt`.
- **The VMM.** QEMU is only the stand-in. What the product needs from one: guest RAM, or a
  range of it, that another process (gpu-host) maps, at a guest-physical address the guest's
  huge pages come from; virtio block (one read-only), network with port forwards, a console, and
  a clean shutdown.
  - **libkrun** (Apache-2.0, Hypervisor.framework; read 2026-12-14 at `main`, its 2.0 builder
    API, not compatible with 1.x) has a custom kernel (`krun_payload_load_external`), read-only
    disks (`krun_block_device_set_read_only`), vsock port forwards and consoles, but no way to give
    or reach the guest's RAM (only `krun_vmm_builder_ram_mib`; it maps RAM itself in 2 MiB
    blocks), no NUMA, and no huge pages on macOS. It would need a patch of ours: guest RAM, or a
    second memory range, from a shared object whose descriptor goes to gpu-host.
  - **Our own VMM** on Hypervisor.framework owns that by construction (`hv_vm_map` of shared
    memory), at the cost of virtio block, net, console and vsock of our own.
  - Either way the RAM should be anonymous shared memory (`shm_open`/a Mach memory entry), not a
    file on APFS, which stalled the guest; with all of RAM shared the NUMA node is no longer
    needed, only a known range for the huge pages.
  Next step: patch libkrun for a shared RAM range and boot this rootfs with it.

## Sources

- reims-vgpu's README, `docs/video/bugs.md` (lavapipe pinning), `docs/accuracy-ledger.md`
- [Mesa: Virtio-GPU Venus](https://docs.mesa3d.org/drivers/venus)
- [Apple: Virtualization](https://developer.apple.com/documentation/virtualization)
