<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Packages and tweaks (Sileo)

Since 0.4, Carryseed can run the [Sileo](https://getsileo.app/) package manager with rootless
[Procursus](https://github.com/ProcursusTeam/Procursus) packages, and load tweaks into SpringBoard
and apps with [ElleKit](https://ellekit.space/). It is what a jailbroken iPhone offers, without a
jailbreak: Carryseed's kernel is its own, so there is nothing to break. Since 0.5 there are two
kinds to choose from, rootless and [RootHide](https://github.com/roothide/Bootstrap), and both are
off until you turn one on.

![Packages and tweaks: turn on Sileo, Carryseed downloads the Procursus bootstrap and Sileo and checks them, unpacks them into /var/jb, and with Tweaks on ElleKit loads tweaks into SpringBoard and the apps](../site/static/diagrams/packages.svg)

## Choose a kind

Open **Settings** (Command-comma) in Carryseed and choose **Packages**. The **Packages** menu has
three choices, **Off** by default:

| Choice | What it does |
| --- | --- |
| **Rootless** | Installs Sileo and the Procursus packages in `/var/jb` (apt, dpkg, a shell and the usual tools). **Tweaks** loads the tweaks you install into SpringBoard and every app. |
| **RootHide** | Installs RootHide's Sileo and Procursus packages in a hidden folder with a random name. Tweaks load only into the apps you pick with **Choose Apps…**; the others run as if no packages were there. |

Each asks before it turns on. A change applies when iOS restarts: the tab offers **Restart iOS**.

The two kinds cannot share one iOS: their package databases are separate, and a package built for
one does not work in the other. Once one is installed, the other is greyed out until you remove the
packages (choose **Off**, then **Remove Packages…**, below).

## Set up Sileo

1. In **Settings > Packages**, choose **Rootless** or **RootHide** and confirm, then choose
   **Restart iOS**.
2. On that start, Carryseed downloads the Procursus bootstrap and Sileo (about 24 MB) from their
   projects (for RootHide, from RootHide's) and checks each file against a fixed SHA-256. Nothing of theirs ships inside the
   app. The download happens once; if it is interrupted, the next start goes on with it.
3. Sileo appears on the Home Screen. It starts with the Procursus, Chariz and Havoc
   repositories (for RootHide, RootHide's own repository instead of Procursus's); add others in
   Sileo's **Sources**.
4. Install, upgrade and remove packages as on a phone. Sileo's **Reboot Device** restarts
   SpringBoard and the apps, not Linux.

The number next to a source in Sileo is how many of its packages are installed, so 0 is normal for
a source you have not used yet.

To get a shell, install a terminal app such as NewTerm from a source that offers it. Its shell has
the Procursus tools in its `PATH` (`apt`, `dpkg`, `zsh`, the core utilities).

## Use tweaks

With rootless:

1. Turn on **Tweaks** in **Settings > Packages** and confirm, then restart iOS.
2. In Sileo, add the ElleKit repository `https://ellekit.space/` and install **ElleKit**.
3. Install the tweaks you want, and restart SpringBoard: Sileo offers it after installing when
   a package asks for it; otherwise choose **Device > Restart SpringBoard** in Carryseed (since 0.5.4).

Tweaks are loaded into SpringBoard and into apps: the built-in apps, the apps you install and those
under `/var/jb/Applications`. They are not loaded into system daemons.

With RootHide:

1. In Sileo, search for **ElleKit** (from the RootHide repository, already added) and install it.
   Install tweaks built for RootHide (`iphoneos-arm64e`); rootless ones do not install.
2. While iOS runs, click **Choose Apps…** in **Settings > Packages** and tick the apps tweaks may
   go into. **Home Screen** is SpringBoard. An app picks up a change the next time it opens;
   the Home Screen after **Device > Restart SpringBoard** or when iOS restarts.

An app you did not pick runs without ElleKit or any tweak. This is for stability and to keep
tweaks out of apps they were not meant for; it does not hide the packages from apps that look for
them.

### Safe mode

![Loading tweaks, and safe mode](../site/static/diagrams/tweaks.svg)

Tweaks are other people's code, and a broken one can crash SpringBoard. If SpringBoard crashes twice
with tweaks loaded, Carryseed starts it without tweaks until iOS restarts, and shows which tweak it
suspects. Remove or update that tweak in Sileo, then restart iOS to load tweaks again. ElleKit's own
safe mode works too.

## Turn it off

Choosing **Off** keeps what is installed: the packages stay where they are, and turning the same
kind on again finds them as you left them (a package you removed stays removed). With packages off,
iOS starts as it would without them.

### Remove the packages

To delete them for good (since 0.4.1; RootHide's since 0.5), choose **Off**, then click **Remove
Packages…** on the same tab and confirm. The next start of iOS:

- deletes `/var/jb` (for RootHide, its hidden folder and the second folder that holds its `/var`):
  every package and tweak, Sileo and its sources, and the dpkg database, along with the downloaded
  bootstrap and Sileo;
- takes the apps the packages brought (Sileo, a terminal) off the Home Screen, with their data.

Your own apps, their data and iOS's settings stay. Settings files that tweaks wrote into iOS's
preferences (`/var/mobile/Library/Preferences`) stay too: they are not in any package's file list,
so Carryseed cannot tell them apart, and without the tweaks they do nothing. The removal cannot be
undone; turning packages on again, of either kind, starts from a fresh download. The list of apps
picked for RootHide's tweaks stays, for the next time. Until iOS restarts, **Keep Packages**
takes the choice back. If a removal is cut short (the Mac sleeps or loses power), the next start
finishes it.

To erase all of iOS's data instead, use **Reset iOS…** in Settings.

## How it works

![Packages and tweaks: the pieces, from the Mac app to iOS](../site/static/diagrams/packages-stack.svg)

- **Downloads, not bundles.** The first start with Sileo on runs `fwprep jb`: it downloads the
  Procursus rootless bootstrap and Sileo to the data disk, checks the pinned SHA-256s, and unpacks
  them once into `/var/jb` (`/private/var/jb` on iOS's data volume). Later starts only refresh the
  few files Carryseed manages.
- **Stand-ins that survive upgrades.** Some tools ask for things only a real iPhone has, such as
  `uicache`, `sbreload`, `launchctl` and `ldrestart`. Carryseed puts its own versions in their
  place, which ask the iOS installer daemon (`idroid-installd`) to do the job. They are registered
  as dpkg diversions, so a package upgrade installs the package's copy beside them instead of over
  them.
- **RootHide's folder.** RootHide keeps everything in
  `/var/containers/Bundle/Application/.jbroot-<random>`, and its programs find their libraries
  through `.jbroot` links in their own folders. `fwprep jb -roothide` unpacks the bootstrap there,
  with its `/var` in `/var/mobile/Containers/Shared/AppGroup/` under the same name as on an
  iPhone. Packages installed later bring no `.jbroot` links of their own, so `ikernel` answers a
  missing one inside that folder as a link to it. Sileo is registered from a copy in an app
  container whose `.jbroot` points back to the folder.
- **Where tweaks find files.** Rootless tweaks ask `libroot` for the bootstrap path. Carryseed
  installs `/var/jb/usr/lib/libroot.dylib`, which answers `/var/jb` (and leaves `/var/mobile`
  alone). There is no jailbreakd to ask, and `/var/jb` is a directory, so the library is
  Carryseed's. It is a dpkg diversion, like the stand-ins above.
- **What the kernel adds.** `ikernel` runs `#!` scripts (dpkg's maintainer scripts), tells
  `installd` who is calling (`LOCAL_PEERPID`), gives `/var/jb/var/mobile` to the mobile user, puts
  `/var/jb` in the `PATH` and reports the switches as `kern.idroid.packages`.
- **How tweaks get in.** With rootless and Tweaks on, when SpringBoard or an app starts, `ikernel` adds
  ElleKit's injector to its `DYLD_INSERT_LIBRARIES`, if ElleKit and at least one tweak are
  installed. A program that sets `DYLD_INSERT_LIBRARIES` itself does not turn this on. `ikernel`
  counts SpringBoard's crashes with tweaks loaded and, after the second, starts it without them
  (safe mode), noting the suspected tweak for the Mac app. With RootHide, `ikernel` adds RootHide
  ElleKit's injector only for a program inside an app whose bundle identifier is in
  `/var/idroid/tweak-apps.txt`, the list **Choose Apps…** writes (an app extension goes with its
  app).
- **The network.** apt looks up SRV records before downloading. Carryseed's DNS helper in iOS
  passes such questions to the Mac's DNS servers, so they get real answers.

Rootless follows iDroid's design ([tiann/iDroid#2113](https://github.com/tiann/iDroid/pull/2113));
RootHide follows RootHide's [Bootstrap](https://github.com/roothide/Bootstrap) layout, without its
jailbreak parts.

## Limits

- Rootless and RootHide packages are supported, one kind at a time. Rootful packages are not.
- Carryseed has no feature to hide tweaks or the packages from apps that look for them.
- The default sources are open ones. Add any others yourself.
- iOS is not a phone here: tweaks that need hardware Carryseed does not have (cellular, Face ID,
  the Secure Enclave) do not work.
