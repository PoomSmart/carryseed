#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")"
repo=$(cd ../.. && pwd)
gpu="$repo/build/mac-panel/Carryseed.app/Contents/Resources/gpu"
dist="$repo/work/src/reims-vgpu/target/dist-vulkan"
rm -rf "$gpu"
if ! command -v brew >/dev/null || [ ! -x "$dist/bin/gpu-host" ] ||
    [ ! -x "$dist/bin/reims-vgpu-compile" ] || [ ! -f "$dist/lib/libreims_vgpu.dylib" ]; then
    echo "Skipping Mac GPU: need Homebrew and gpu-host, reims-vgpu-compile and libreims_vgpu in $dist" >&2
    exit 0
fi
# The VM: libkrun with our patch, and krun-vm (spikes/mac-gpu/build-libkrun.sh).
krun_vm="$repo/build/krun-vm"
krun="$repo/work/src/libkrun/target/release/libkrun.dylib"
# The guest's network (gvisor-tap-vsock's gvproxy, Apache-2.0), where it is built:
#   (cd work/src/gvisor-tap-vsock && go build -o ../../../build/gvproxy ./cmd/gvproxy)
gvproxy="$repo/build/gvproxy"
loader="$(brew --prefix vulkan-loader)/lib/libvulkan.1.dylib"
driver="$(brew --prefix mesa)/lib/libvulkan_kosmickrisp.dylib"
for file in "$krun_vm" "$krun" "$loader" "$driver"; do
    if [ ! -f "$file" ]; then echo "Skipping Mac GPU: missing $file" >&2; exit 0; fi
done
mkdir -p "$gpu/bin" "$gpu/lib"
python3 - "$gpu" "$dist" "$krun_vm" "$krun" "$loader" "$driver" "$gvproxy" <<'PY'
from pathlib import Path
import re, shutil, subprocess, sys

gpu, dist, krun_vm, krun, loader, driver, gvproxy = map(Path, sys.argv[1:])
ours = (dist, krun_vm.parent, krun.parent)
sources = {}
projects = {}

def bundle(src, directory):
    dst = gpu / directory / src.name
    if dst in sources:
        if sources[dst] != src.resolve():
            sys.exit(f"Conflicting dependencies: {src} and {sources[dst]}")
        return
    sources[dst] = src.resolve()
    if not any(o in src.parents for o in ours):
        keg = next(p for p in src.resolve().parents if (p / ".brew").is_dir())
        projects.setdefault(keg, []).append(src.name)
    shutil.copyfile(src, dst)
    dst.chmod(0o755)
    def otool(flag):
        return subprocess.check_output(["otool", flag, dst], text=True)

    edits = []
    deps = otool("-L").splitlines()[1:]
    if directory == "lib":
        edits += ["-id", "@rpath/" + src.name]
        deps = deps[1:]  # LC_ID_DYLIB
    for line in deps:
        name = line.strip().split(" (compatibility")[0]
        if name.startswith(("/System/", "/usr/lib/")):
            continue
        dep = Path(name)
        if name.startswith("@rpath/"):
            dep = next(p / dep.name for p in (src.parent, dist / "lib") if (p / dep.name).exists())
        elif name.startswith("@loader_path/"):
            dep = src.parent / name.split("/", 1)[1]
        bundle(dep, "lib")
        if name != "@rpath/" + dep.name:
            edits += ["-change", name, "@rpath/" + dep.name]

    rpath = "@executable_path/../lib" if directory == "bin" else "@loader_path"
    paths = re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset", otool("-l"))
    for path in paths:
        if path != rpath:
            edits += ["-delete_rpath", path]
    if rpath not in paths:
        edits += ["-add_rpath", rpath]
    if edits:
        subprocess.run(["install_name_tool", *edits, dst], check=True)

for binary in (krun_vm, dist / "bin/gpu-host", dist / "bin/reims-vgpu-compile"):
    bundle(binary, "bin")
if gvproxy.is_file():
    bundle(gvproxy, "bin")
for library in (dist / "lib/libreims_vgpu.dylib", krun, loader, driver):
    bundle(library, "lib")

# Use the installed keg's formula, not the current Homebrew catalog.
with (gpu / "LICENSES.txt").open("w") as out:
    for project in ("reims-vgpu", "metal2vulkan", "libkrun") + (("gvisor-tap-vsock",) if gvproxy.is_file() else ()):
        print("==", project, file=out)
        print((Path("../../work/src") / project / "LICENSE").read_text(), file=out)
    for text in sorted(Path("../../work/src/reims-vgpu/LICENSES").glob("*.txt")):
        print(text.name, text.read_text(), sep="\n", file=out)
    for keg, names in sorted(projects.items()):
        formula = next((keg / ".brew").glob("*.rb")).read_text()
        license = re.search(r"^  license (.*(?:\n    .*|\n  \])*)", formula, re.M)[1]
        url = re.search(r'^  url "([^"]+)"', formula, re.M)[1]
        print(f"== {keg.parent.name} {keg.name} ({', '.join(sorted(names))})", file=out)
        print(license, url, sep="\n", file=out)
        for notice in sorted(keg.iterdir()):
            if notice.is_file() and notice.name.upper().startswith(("COPYING", "LICENSE", "NOTICE")):
                print(notice.read_text(errors="replace"), file=out)
PY

# Only Developer ID signatures have the team ID required for runtime library validation.
set -- --force --sign "${GPU_SIGN_IDENTITY:--}"
if [ -n "${GPU_SIGN_IDENTITY:-}" ]; then set -- "$@" --options runtime --timestamp; fi
for file in "$gpu"/lib/* "$gpu"/bin/*; do
    if [ "${file##*/}" = krun-vm ]; then
        codesign "$@" --entitlements hypervisor.entitlements "$file"
    else
        codesign "$@" "$file"
    fi
done
