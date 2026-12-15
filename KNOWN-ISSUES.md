# Known issues

## Carryseed on the Mac

Carryseed draws iOS with Metal on the Mac's GPU (since 0.2.1 the only way; there is no CPU
renderer any more). Since 0.3.0 iOS's Metal calls run on the Mac's Metal directly; before, they
were translated to Vulkan and back to Metal (metal2vulkan and KosmicKrisp). Since 0.3.1 that is
the only path: the Vulkan one and its libraries are gone from the app. Every app below was opened
again on 0.3.1: all 49 open, none crashes, and none takes the Home Screen down (before 0.2.9,
opening Contacts restarted iOS).

**Works** (opens to its normal first screen; what needs an account, a SIM or hardware says so):
App Store (browsing; no Apple Account), Books, Calculator, Calendar, Camera (photos from the Mac's camera or a movie; see below),
Clock, Compass (heading from Settings > Device), Contacts, FaceTime (asks for an Apple Account), Feedback, Files, Find My (asks to
sign in), Fitness, Freeform, Games (opens; its service needs an account), Health, Home, Journal, Magnifier (no camera), Mail (add an account),
Maps, Messages, Music, News, Notes, Passwords, Phone, Photos, Podcasts, Preview, Reminders, Remote (needs
Wi-Fi), Safari, Settings, Shortcuts, Stocks, Tips, Translate, TV, Voice Memos, Wallet, Watch,
Weather (no forecasts; see below), iTunes Store.

**Partly**: Field Test (no SIM); Continuity and Xcode Previews (they serve a Mac or Xcode and show an
empty screen on their own).

**Weather shows no forecasts.** It opens and draws its sky, but the app and its widget say
"Weather Unavailable": every request to Apple's weather service is signed with FairPlay ("Mescal"),
which needs the phone's own hardware, and Carryseed does not imitate it. (Before 0.2.2, opening it
restarted the Home Screen: iOS's display server could not build its screen blend into a wide-color
two-plane surface.)

Measure and Apple Vision Pro open; Measure has no camera depth to measure with.

**Apps you install** (unencrypted `.ipa`): Aidoku, Delta, UTM Remote and ScriptWidget open and
work (checked on 0.2.4). On 0.2.9 these open to their first screen: WeChat, QQ, Weibo,
Xiaohongshu, X, Reddit, Obsidian, Goodnotes, Runestone, One Markdown, Remoboard, the game
Foxwick and World Clock. Flutter apps work (Weibo and World Clock are built with it).
App extensions work: widgets from installed apps appear in the widget gallery and on the Home
Screen (Weibo's, for one), and an app shares its App Group container and keychain access group
with its extensions. They keep the entitlements of a signed `.ipa`; an unsigned one gets only
its own keychain access group, so it has no App Group. Before 0.2.9,
QQ crashed at launch (the strings iOS puts above a new process's stack were laid out unlike
XNU's), Goodnotes stopped at launch (`os_proc_available_memory()` failed), and a slow GPU
reply could freeze the web panel and every other link to iOS for minutes. OpenGL ES works since
0.2.3 (before it, an app that makes an `EAGLContext`, such as Delta, crashed at launch). Before
0.2.4, a web view could now and then stay black (seen in ScriptWidget's code editor): the process
drawing it had failed to reach the Mac's GPU.

Also known:

- Camera: preview and photos come from the Mac's camera or a movie (Settings > Device > Camera),
  one 1280 × 720 picture for the front and back cameras. Recordings are encoded by the Mac and
  play in Photos (since 0.3.1; before, the camera service often took iOS's software encoder,
  which crashed, and nothing was saved).
- No motion: iOS sees a phone held still, tilted up a little. Compass follows the heading set in
  Settings > Device.
- There is no GPS: iOS gets its position from the Mac app (this Mac's location, or one you
  type in Settings > Device), as a simulated location. It does not move unless the Mac does.
- No Apple Account sign-in: App Store purchases, iCloud, FaceTime and iMessage do not work.
- Encrypted App Store apps do not run; install unencrypted `.ipa` files. Since 0.2.9 Carryseed
  says so and does not install them.
- Sileo and tweaks (Settings > Packages, since 0.4): Sileo's repository list can show 0 packages
  for a repository whose packages are still listed and install. Upgrading `uikittools` replaces
  Carryseed's `uicache` with Procursus's until iOS restarts, so the icon of an app a package
  installs meanwhile may wait for the restart. NewTerm has not been checked; in iDroid#2113 it
  stopped with `Exec format error`.

The rest of this file is iDroid's, about its Android app.

Read this before reporting. Please don't open a new issue for what is listed here; if you have
something new about one, add it with your logs to the issue named.

## First boot stuck (v0.1)

On v0.1, a boot that stays on the Apple logo or "Starting iOS for the first time" has three known
causes, all fixed in [v0.2](https://github.com/tiann/iDroid/releases/tag/v0.2):

- on Adreno GPUs, backboardd aborted with `Metal failed to build render pipeline` (`luma_boost_lph`,
  which needs `VK_EXT_attachment_feedback_loop_layout`): #2;
- the first boot of a new system waited for a daemon v0.1 had removed: #43;
- iconservicesagent crashed, so the Home Screen had no icons: #6.

**Uninstall v0.1 first**, then install the latest release and let it download and prepare the
firmware again: a system v0.1 prepared does not get the fixes.

## Fixed in v0.5

Seen on v0.4 and fixed in [v0.5](https://github.com/tiann/iDroid/releases/tag/v0.5), which installs
over it and keeps the iOS system; these need no new issue:

- **Safari's page stays black or white, or freezes after its first frame**, while Safari's own bar
  still answers: `com.apple.WebKit.GPU` aborted on a `TwoPlaneBlend` pipeline the GPU host refused
  (#113, #294). #152 draws those blends in the shader.
- **The boot stays on the Apple logo**, every Control widget trapping: #342, fixed by #356.
- **The screen freezes a second after the Home Screen shows** on the Adreno 740, with the phone
  getting hot: #367, fixed by #396.
- **No sound from music, videos or ringtones**: #491.
- **An IPA whose `Info.plist` is an XML property list is refused** as having no bundle identifier:
  #208, fixed by #336.
- **Flutter apps open to a black screen**: #341.

The rest of what v0.5 fixed and brought (haptics, the motion sensors, Home from Android's Back) is
in [its notes](https://github.com/tiann/iDroid/releases/tag/v0.5).

Still open in v0.5 and on `main`:

- **iOS shows Wi-Fi off and no cellular service.** iOS reaches the Internet through Android's
  connection whatever these show (#96): try a page in Safari. iOS has no cellular modem; showing
  Android's Wi-Fi in iOS is #235.
- **No network in some apps, or in all of iOS**: #210.
- **Photos draws a photo black at full size** (its thumbnail draws): #193.
- **A large Unity game (星布谷地, `PetitPlanet`) opens, shows its notice and logs in, then cannot
  download its data.** Its download is libcurl's `getaddrinfo()`, which #210 breaks; the game's own
  `Player.log` says `error=No Internet Connection` for its first API call, and the JIGUANG SDK it
  ships repeats `DNS request failed`. Login itself works because it goes through Network.framework.
  While the game is up its UI runs at about 10 fps (the completion wait, #671), and `audiomxd`
  asserts `waveform is not loaded` when the game asks for its audio.
- **Android's navigation gestures get in the way of iOS's** swipe up from the bottom and its
  swipes down from the top: #87. For the Home Screen, v0.5 takes a Back gesture from the right
  edge of the screen, or the Back button. A swipe an iOS app takes from the right edge itself
  (Safari's forward) does not reach it for that.

## How long it takes

On the test phone (Adreno 840), preparing the firmware takes about two minutes after the download,
and the first boot reaches the Home Screen in about 40 seconds; later boots take under a minute. A
first boot still short of the Home Screen after several minutes is stuck, not loading: report it
with the logs.

## What a device needs

The first-run guide checks these; a device with a red item cannot run iDroid for now, and needs
no issue.

| Requirement | Notes |
| --- | --- |
| LSE atomics | Older cores such as Cortex-A73/A53 (the Snapdragon 685's) lack them and **will not be supported**: iOS has about a million of these instructions, and doing them in software would make it too slow (#17). |
| Linux 5.13 or later, or a 5.10 kernel with the PAC key-control prctl backported (e.g. Android 5.10 GKI). Linux 4.19+ where the processor has no PAuth | Only a system update from the maker can bring a newer kernel; an app cannot (#33). |
| 6 GB of memory for iOS, 8 GB recommended | The guide lets you continue with less. Support for 4 GB is experimental. Enable memory expansion if available. Android may stop iOS when memory runs low. |
| 50 GB of free storage | |

Processors without `paca`/`pacg` (such as the Dimensity 9500): #68 removed that requirement in
[v0.3](https://github.com/tiann/iDroid/releases/tag/v0.3) (#20).

## GPU

Android 10 uses CPU rendering. The GPU host and its Vulkan library need Android 11 or
later, independent of the Linux kernel version.

**Blank pages in Safari and other WebKit views.** CPU rendering needs
`WebKitDebugAcceleratedDrawingEnabled` set to boolean `false` in the guest's global
preferences. Docker sets it before boot. The Android app's CPU rendering path
(`Kernel.java` and `GuestFiles.java`) does not yet set it.

| GPU | State |
| --- | --- |
| Adreno | Mostly supported: the test phone has an Adreno 840, and the first-boot problem on the 750, 825, 829 and 830 is fixed in v0.2. The Adreno 740 (Snapdragon 8 Gen 2), whose Qualcomm driver is below the floor, draws through Mesa's Turnip, which the package carries ([docs/gpu/adreno-740-turnip.md](docs/gpu/adreno-740-turnip.md)). Some models fail the GPU check (the Snapdragon 7 Gen 4's, #61). |
| Mali | GPU rendering has been tested on Mali-G715 (Pixel 9a and Pixel 9 Pro XL), Mali-G2 Ultra NX (Dimensity 9600 Pro), Mali-G925-Immortalis (Xiaomi 15S Pro), and Mali-G615 MC6 (motorola edge 60 pro, driver r44p1; with the main-branch floor and camera patches the GPU draws and runs without `ERROR_DEVICE_LOST`, #28). Drivers without `VK_EXT_robustness2::nullDescriptor` use guarded texture accesses (#103, #541). `logicOp` and `dualSrcBlend` are optional too: a driver without them is above the floor where it meets the rest of it, and only a pipeline that asks for another logic operation, or whose fragment function declares a second colour output (`[[color(0), index(1)]]`), whether or not a blend reads it, is refused (#28). On Mali-G615 the missing `dualSrcBlend` refuses backboardd's `fixed_frag_lph_cph` pipeline, which restarts iOS when an app is killed from the guest's multitasking view (#472). |
| PowerVR | Supported on the C-Series (driver 26.1, tested on the Pixel 11 Pro XL) and the D-Series (DXT-48-1536 MC1, driver 26.1, tested on the Pixel 10 Pro, [docs/gpu/powervr.md](docs/gpu/powervr.md)): `shaderOutputViewportIndex` is optional (#21) and `BGRA8Unorm` storage goes through an RGBA8 view (#121). A screen opened for the first time can still stall while the driver compiles its pipelines; the pipeline cache (#22) spares the next time. Tracked in #16. |

One PowerVR D-Series limitation is known and accepted (#663): a shader that takes a derivative
(or an implicit texture LOD) of a color it fetched from the framebuffer can draw a wrong pixel
along a triangle's edge. Such a device reports `shaderTileImageReadFromHelperInvocation` false,
so the on-chip tile read (`VK_EXT_shader_tile_image`) returns Vulkan's *poison* in an edge's
helper lane, where the slower sampled path would read the correct texel. A plain
`[[color(n)]]` fetch that does not feed a derivative is unaffected; the fault needs that
narrow shader shape and a triangle edge in the same pixel.

That is the case when the guide's "Graphics" item says the GPU cannot draw for iOS. To ask for a
GPU, give its tracking issue a 👍 or write in
[Discussions](https://github.com/tiann/iDroid/discussions/categories/ideas), rather than opening
an issue.

## The signing key

The project's signing key stays private: any APK signed with it installs as an update over the
official app. Sign your own builds with your own key and package name
([TRADEMARKS.md](TRADEMARKS.md)); the official app's logs need no rebuild (#57).

## How to report

Long-press iDroid's icon → **Settings** → **Share logs**, after the problem and before opening the
app again (each boot overwrites the log), and attach the ZIP file to a
[bug report](https://github.com/tiann/iDroid/issues/new/choose). A report without logs is closed
after a week.
