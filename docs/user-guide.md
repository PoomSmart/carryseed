<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Carryseed user guide

Carryseed runs the user space of an unmodified iOS firmware (iOS 27.2.1, iPhone 14) on an
Apple Silicon Mac, in its own Linux virtual machine, with no CPU emulation. It is a fork of
[iDroid](https://github.com/tiann/iDroid). This guide covers setting it up and using it. Building
from source for development is in [building.md](building.md).

## What you need

- An Apple silicon Mac with macOS 27 or newer.
- About 40 GB of free disk space and an internet connection for first setup.

## Set up

Open **Carryseed.app**. The app includes Linux and the helpers for networking,
sound and app installation. Docker and Xcode are only needed to build it yourself.
To build your own copy, follow the [Mac build guide](vm.md).

Click **Start iOS** in the window. Carryseed starts Linux, downloads about 11 GB of firmware from Apple, prepares
iOS and boots the iPhone. An interrupted download can resume. The first boot
migrates the system apps and takes several minutes. The window switches to
the phone screen automatically. Later starts reuse the prepared system.

## Use it

| On the Mac | On the iPhone |
| --- | --- |
| Click, drag | Tap, swipe |
| Option-drag, or Device > Two-Finger Drag | Pinch and rotate |
| Swipe on a Magic Mouse or trackpad | Drag a finger from the pointer: pan a map, scroll a list, turn a page |
| Option-swipe on a Magic Mouse or trackpad, or pinch on a trackpad | Pinch about the pointer (up zooms in) |
| A mouse's scroll wheel | Scroll |
| Typing | The keyboard, including Command-C/V/A |
| Shift-Command-H | Home |
| Command-L | Side button: lock, and turn the screen off |
| Click on a screen that is off | Wake it, as the side button does |
| Command-Up / Command-Down | Volume (the level shows at the left edge) |
| Command-O | Install an app |
| Command-comma | Settings (battery level and charging) |

The toolbar has the same commands. iOS starts at its Lock Screen: swipe up from the bottom to
open it (there is no passcode). The volume is iOS's own: the buttons and Control Center set the
level of the sound you hear. iOS takes the Mac's time zone from the Mac app.

## Location

iOS has no GPS here; the Mac app gives it a position. Choose it in Settings > Device > Location
(or Device > Location):

- **This Mac's Location** (the default): macOS asks once whether Carryseed may use your
  location. If you decline, allow it later in System Settings > Privacy & Security > Location
  Services.
- **Custom**: choose a place on Apple's map (Choose on Map…: click the map, drag the pin, or
  search for a place), or type a latitude and longitude.
- **None**: iOS gets no position.

Each iOS app still asks for permission the first time, as on a phone.

## Compass

A Mac has no motion sensors, so iOS sees a phone lying face up and still. Its top points
the way Settings > Device > Heading says (degrees from magnetic north). Compass and the
apps that use the heading follow the slider as you move it.

## Camera

Choose **Settings > Device > Camera** in Carryseed. Both iOS lenses share one
1280 × 720 source for preview and photos. Videos cannot be recorded yet (they are
saved empty).

- **This Mac's Camera** uses the default camera while iOS has a stream open.
  Allow access when macOS asks. You can change this later in System Settings >
  Privacy & Security > Camera.
- **Video File…** lets you choose a movie. It loops at its original speed and
  is cropped to fill the frame. Carryseed remembers the path, so keep the file in place.
- **None** sends no frames. This is the default when the Mac has no camera,
  and the Mac camera option is then disabled.

## Install an app

Carryseed installs unencrypted `.ipa` files: apps you build yourself or open-source apps. Apps
downloaded from the App Store are encrypted and do not run: Carryseed says so when you add one,
before installing anything.

- Drop one or more `.ipa` files onto the window, or choose Device > Install App… (Command-O), or
  open the files with Carryseed from Finder. Several install one after another; the window shows
  which one is installing ("2 of 3") and lists any that failed, with the reason.
- Installing an app that is already installed updates it and keeps its data.

The new icon appears on the Home Screen when installation finishes. The **Apps** menu lists the
apps you installed: open one, or uninstall it (the app and its data are removed). `guest/hello` is a minimal
sample app (`scripts/build-hello.sh` builds `build/hello/CarryseedHello.ipa`).

## Packages and tweaks (Sileo)

Settings > Packages has two switches, both off by default. Each asks before it turns on, and a
change applies when iOS restarts (the tab offers Restart iOS).

- **Sileo** installs the [Sileo](https://getsileo.app/) package manager and the rootless
  [Procursus](https://github.com/ProcursusTeam/Procursus) packages in `/var/jb`. The first start with it on downloads
  the Procursus bootstrap and Sileo (about 24 MB) from their projects; each file is checked against a
  fixed SHA-256. Sileo starts with the Procursus, Chariz and Havoc repositories; add others in
  Sileo's Sources. Sileo installs, upgrades and removes packages as on a phone, and its Reboot
  Device restarts SpringBoard and the apps, not Linux.
- **Tweaks** loads the tweaks you install (with ElleKit, from its repository `https://ellekit.space/`)
  into SpringBoard and the apps. Tweaks are other people's code: if SpringBoard crashes twice in a
  minute with them, iOS goes on without tweaks until it restarts, and Carryseed says which tweak it
  suspects. Remove or update that tweak in Sileo, then restart iOS.

Turning a switch off keeps what is installed: Sileo's packages stay in `/var/jb`, and turning it
on again finds them as you left them (a package you removed stays removed). Nothing here unlocks
anything: Carryseed's kernel is its own, so there is no jailbreak, and no feature hides tweaks from
apps that look for them.

## Stop, restart, start over

Quit Carryseed to shut down Linux. Open it again to resume using your iOS data.
Settings > General shows the CPU and memory allocation and the space used by
`~/Library/Application Support/Carryseed/data.img`. This sparse disk grows as
needed up to 64 GiB. Resource changes apply at the next start.

**Reset iOS… permanently deletes all apps, files and settings on the built-in
disk.** After confirmation, Carryseed stops Linux, removes the disk and starts
setup again. Back up anything you need first.

## What works

iOS draws with Metal on your Mac's GPU, and the screen goes straight into the window
([details](mac-gpu.md)). Most system apps open and work, Maps included; Weather opens but shows
no forecasts. There is no Apple Account sign-in, so the App Store, iCloud and
FaceTime do not connect. The full list is in [KNOWN-ISSUES.md](../KNOWN-ISSUES.md#carryseed-on-the-mac).

## If something goes wrong

If Linux stops unexpectedly, choose **Show Log** to inspect
`~/Library/Logs/Carryseed/vm.log` and **Restart** to try again. The previous
run is saved as `vm.previous.log`. Check free space and internet access if
setup stalls. If the app says it is incomplete, download it again. The GPU side writes
`~/Library/Logs/Carryseed/gpu-host.log`.

Report problems at <https://github.com/everettjf/carryseed/issues> with relevant
log lines after removing any private information.
