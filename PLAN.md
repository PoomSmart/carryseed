# Carryseed：在 Apple Silicon macOS 上运行 iOS 用户态的落地方案

本文所有路径均相对本仓库根目录。`build/` 与 `work/` 不入库：构建产物在本机生成，固件由容器下载到数据卷。

当前状态（2026-12-13）：Phase 1 已完成（第 3、4、7 节），iOS 在 Mac 上以 CPU 渲染运行，有原生窗口、触控、键盘、声音和电池设置。接下来的工作见第 8 节。

## 0. 项目信息

### 0.1 名称与定位

- **名称**：Carryseed（2026-12-13 由 Pipsill 改名；GitHub 仓库 `carryseed`，应用内写作 Carryseed）。carry + seed，随身带的种子：同一份 iOS 像一粒种子，带到哪台电脑上都能种下。0.1.0 以 Pipsill 的名字发布。
- **定位**：基于 iDroid 的衍生项目，沿用其 `ikernel`、`fwprep` 与 Docker 路线，把 iOS 用户态带到桌面电脑上。
- **目标平台**：先做 Apple Silicon Mac，之后是 ARM 版 Windows 和 ARM 版 Linux（2026-12-13 定）。三者都要求 ARM 处理器：x86 电脑需要 CPU 模拟，不在本项目范围内。
- **对外表述**：名字用 Carryseed，来源写作 "based on iDroid"。不把 iDroid 用作本项目的名字。

名称查重（2026-12-13）：网页搜索无同名产品、公司或商标；GitHub 无同名仓库、用户或组织（只有一个 2023 年的个人仓库 `CarrySeeds`）；npm、PyPI 无同名包；`carryseed.com`、`.org`、`.io`、`.dev`、`.app` 无注册记录。未在 USPTO 与中国商标网正式检索，域名与 GitHub 组织尚未注册。

### 0.2 仓库形态：带上游历史，独立发展

在本仓库（带上游完整历史的 fork，`github.com/everettjf/carryseed`）里开发，今后独立发展（2026-12-13 定）。

- **协议上没有区别**：只要使用 `ikernel`、`fwprep` 的代码，Carryseed 就是 iDroid 的衍生作品，无论仓库怎么组织都要整体以 GPL-3.0-or-later 发布。
- **必须改内核**：Phase 1 已经改了 `kernel/`（`aio`、`net_dgram_write`）、`tools/fwprep`（`drawing`）和 `docker/`（电池）；Mac 上用 GPU 还要换宿主层（5.3）。这些改动与上游代码分不开。
- **历史即署名**：完整的提交记录保留了原作者信息。
- **与上游的关系**：短期内不向上游提 PR。上游的修复按需挑着合并，不追求保持同步；分歧变大后合并成本会上升，这是接受的代价。

工程约定：

- 新功能优先放新目录（如 `tools/mac-panel`），改上游已有文件时保持改动集中，便于以后挑上游的修复。
- 每个提交仍带 `Signed-off-by`（`git commit -s`），沿用仓库既有约定。

### 0.3 协议与合规

依据仓库内的 `LICENSE`、[CONTRIBUTING.md](CONTRIBUTING.md)、[TRADEMARKS.md](TRADEMARKS.md)。以下是对这些文件的理解，不是法律意见。

| 要求 | 做法 |
| --- | --- |
| 整体 GPL-3.0-or-later | 保留 `LICENSE`；每个新源文件第一行写 `SPDX-License-Identifier: GPL-3.0-or-later` |
| 保留原有版权与许可声明 | 不删改已有文件头；`gpu/patches/`、`gpu/bundle/compat/` 与 `tools/fwprep/aea/` 保持各自的许可 |
| 标明修改 | README 写明基于 iDroid、改了什么及日期；提交历史作为补充 |
| 发布二进制时提供源码 | 发布 App 或镜像时，同时公开对应版本的完整源码 |
| 不含 Apple 的东西 | 不提交固件、从固件提取或反汇编的任何内容、密钥与证书；不拷贝 Apple 的开源代码，只阅读后净室重写 |
| 商标条款 | 改动过的版本不得使用 iDroid 的名字和图标，也不得使用包名 `dev.idroid.panel` |

公开发布前要完成的改名：

- README、网站与文档中作为项目名出现的 iDroid。
- 若发布 Android 应用：应用名、包名、图标和启动画面，位置见 [TRADEMARKS.md](TRADEMARKS.md) 的表格。只发布 Mac 端时不涉及。

只在本地使用时，以上改名都不是必须的。

## 1. 架构选型

### 1.1 为什么不把 `ikernel` 移植成原生 macOS 进程

`ikernel` 是静态 arm64 Linux 二进制。移植为 macOS 用户态进程有三个硬阻塞：

1. **虚拟地址空间冲突**：guest 需要的地址区间和 commpage 地址，在 macOS 进程里已被宿主自己的 shared cache、主程序和真 commpage 占用。
2. **代码签名与 W^X**：不关 SIP/AMFI 时，`fwprep` 改写过的 shared cache 不能以可执行方式文件映射；改用匿名 JIT 内存则各 daemon 无法共享物理页。
3. **`svc #0x80` 同号**：macOS 没有 `seccomp`，这条指令本身就是宿主的系统调用，漏拦一条就直接穿透到宿主 XNU。

### 1.2 `ikernel` 必须跑在 Linux 里吗

原理上不必须：`ikernel` 的本质是拦住 iOS 程序的系统调用并代替 XNU 应答。但现有代码的拦截方式和宿主层是照着 Linux 写的：

- **拦截**：用 `seccomp` 捕获 guest 的 `svc #0x80`。
- **进程模型**：每个 iOS 进程是一个 Linux 进程（`fork`），共享状态放在一块共享内存里。
- **内核接口**：`memfd`、`pidfd`、`/proc`，以及控制 PAC 密钥的 `prctl`。
- **地址空间**：guest 占用固定的地址区间和 commpage 地址。

因此在 macOS 上只有两条路：把 Linux 带上（VM，本方案 Phase 1），或者换掉拦截方式和宿主层（Hypervisor.framework，见 5.3）。

### 1.3 选定方案：arm64 Linux VM + 仓库现有 Docker 路线

仓库已官方支持在 Apple Silicon Mac 的 Docker VM 里运行（[Dockerfile](Dockerfile)、[docker-compose.yml](docker-compose.yml)、[docker/entrypoint.sh](docker/entrypoint.sh)，README "Running in Docker"）。本方案直接以它为底座：

- **构建**：镜像内用 gcc 原生编 `ikernel`、用 Go 编 `fwprep`，不需要 NDK。
- **固件**：入口脚本自动下载所需 IPSW 成员，或使用放进数据卷的本地 IPSW，然后跑 `fwprep install`。
- **存储**：rootfs 位于 named volume（VM 内 ext4），不经过 virtiofs，大小写、链接和 socket 语义都正确。
- **前后端解耦**：面板链路 `27042`、音频链路 `27043` 是 TCP，compose 已映射到宿主 `127.0.0.1`；另有 `8080` 网页交互面板。

在这个底座上，Phase 1 实际新增的是：macOS 原生客户端 `mac-panel`、三处内核与固件准备的修复（见第 7 节 M1、M2）、容器里的电池上报。GPU 加速仍是待调研项（Phase 2，见第 5 节）。

```text
┌──────────────────────────────────────────────────────────────────────┐
│ macOS 宿主 (Apple Silicon)                                            │
│   浏览器  http://127.0.0.1:8080      网页面板（已有）                   │
│   tools/panel.py                     截屏/触控/按键冒烟（已有）          │
│   tools/mac-panel（新增）             AppKit 窗口 + 音频播放 + 设置       │
│        ├── 127.0.0.1:27042  面板链路（kernel/hostlink.h）              │
│        ├── 127.0.0.1:27043  音频链路                                   │
│        └── 127.0.0.1:8080   /api/battery（电池设置）                   │
├──────────────────────────────────────────────────────────────────────┤
│ Docker VM (arm64 Linux, Virtualization.framework)                     │
│   容器 idroid：entrypoint.sh → fwprep install → ikernel /sbin/launchd  │
│   卷 idroid-data:/data   firmware/ 与 root/（VM 内 ext4）              │
└──────────────────────────────────────────────────────────────────────┘
```

---

## 2. 前置条件

| 项 | 本机现状（2026-12-13） | 新环境要做的 |
| --- | --- | --- |
| 容器运行时 | OrbStack，VM 12 核 / 15.7 GiB | 安装 OrbStack、Colima 或 Docker Desktop 之一；给 VM 至少 8 GB 内存（建议 12 GB）、6 核、约 40 GB 磁盘（保留固件时更多） |
| 固件 | 已在数据卷里 | `iPhone14,7` 与 `Watch7,1` 首次启动自动下载（约 11 GB，可续传）；也可把 `*.ipsw` 放进数据卷的 `firmware/` |
| Guest 组件 | 已构建在 `build/guest-*` | 需要 Xcode 与 iOS SDK，在 macOS 上构建（见 Step 3） |
| 内核能力 | 内核 7.2.12，VM 不暴露 PAuth，`fwprep` 已自动走 `-nopauth` | Docker VM 内核需 5.13+；PAuth 是否暴露由 `fwprep` 读 `AT_HWCAP` 自动适配，无需手动加 `-nopauth` |

设备选择：先用默认的 `iPhone14,7` 打通，它是仓库的主要目标且固件可自动下载。`iPad14,1` 属实验性，`docker/fetch-firmware.py` 不带它的下载条目，需要自备 IPSW，放到打通之后再试。

---

## 3. Phase 1：CPU 渲染闭环

### Step 1：构建镜像并首启

```sh
docker compose up --build
```

- compose 已设置 `seccomp=unconfined`、`IDROID_PANEL_BIND=0.0.0.0`（否则面板只绑容器内回环，端口映射不通）和三个端口映射。
- 首次启动依次是：下载固件、`fwprep install`、首启迁移 49 个系统 App（数分钟）。之后的启动不到一分钟。
- 额外的 `ikernel` 参数经 `IDROID_ARGS` 传入，例如排障时用 `--log trap,missing --only SpringBoard`。

**PAuth 分支**：若 VM 不暴露 PAuth，`fwprep` 自动走 `-nopauth` 重写，功能不变、启动略慢。只有启动失败时才需要跑 `spikes/p0probe.c` 排查。

### Step 2：冒烟验证

```sh
tools/panel.py shot boot.png
```

```sh
tools/panel.py swipe 0.5 0.98 0.5 0.3 shot home.png
```

再用浏览器打开 `http://127.0.0.1:8080`，确认网页面板能看到画面并响应点击。

### Step 3：Guest 组件（联网、声音、IPA 安装）

在 macOS 上构建：

```sh
scripts/build-dns.sh
```

```sh
scripts/build-audio.sh
```

```sh
scripts/build-installer.sh
```

然后取消 [docker-compose.yml](docker-compose.yml) 里三行可选挂载的注释并重启容器。入口脚本会把它们拷进 root 并执行 `fwprep job -root` 刷新 launchd 的 job 缓存（本固件的 `launchd` 只读该缓存）。

- **DNS**：Network.framework 的解析桥。网卡与默认路由由 `kernel/bsd_if.cpp` 从 Linux 的 `getifaddrs()` 取得。
- **Audio**：系统混音经 `/dev/idroid-audio` 输出到 `27043`。
- **Installer**：安装未加密的 `.ipa`，可选。

验收：Safari 能打开网页；`tools/panel.py listen` 能收到 PCM。

### Step 4：macOS 原生客户端 `tools/mac-panel`

网页面板走 MJPEG 且没有声音，适合验证；`mac-panel` 提供低延迟画面、正确的滑动惯性和音频。已完成，用法见 [tools/mac-panel/README.md](tools/mac-panel/README.md)。

实现形式：单文件 Swift（AppKit + AVAudioEngine），零第三方依赖，`tools/mac-panel/build.sh` 用 `swiftc` 编译成 `Carryseed.app`（`dev.carryseed.panel`）。

**协议**（以 [kernel/hostlink.h](kernel/hostlink.h) 为准，全部小端）：

服务端到客户端，16 字节头：

| Magic | 头部字段 | 后续 | 处理 |
| --- | --- | --- | --- |
| `IDFB` | `u32 w, u32 h, u32 seq` | `w*h*4` 字节 RGBA | 更新图层 |
| `IDPW` | `u32 on, u32 refresh_hz, u32 0` | 无 | `on=0` 黑屏；刷新率用于驱动窗口刷新 |
| `IDSR` | `u32 sensor, u32 us, u32 0` | 无 | 桌面端忽略 |

客户端到服务端，每条 20 字节：

| Magic | 字段 | 用途 |
| --- | --- | --- |
| `IDTM` | `u64 monotonic_ns, u64 0` | `mac-panel` 不发送：`ikernel` 拿它和自己的 `CLOCK_MONOTONIC` 比（`mach_time_of()`，`kernel/iokit.cpp`），那是 VM 的时钟，不是 Mac 的；不发时按到达时间算 |
| `IDTC` | `u32 finger, u32 phase(0/1/2/3), f32 x, f32 y` | 归一化 0..1 触控，原点左上 |
| `IDKY` | `u32 page, u32 usage, u32 down, u32 0` | Home / 电源 / 音量键，以及硬件键盘（HID 第 7 页） |
| `IDPT` | `u32 buttons, u32 flags, f32 x, f32 y` | 指针事件，iPad 上可用 |
| `IDCR` | `f32 dy, f32 dx, u32 0, u32 0` | 滚轮 / 表冠 |
| `IDNP` | `u32 1`，其余为 0 | 不接收 GPU 宿主自己显示的帧（仅 Phase 2 用） |

音频（`27043`）：16 字节头 `IDAU, u32 rate, u32 channels, u32 bits`，随后是交错 PCM。服务端对跟不上的客户端丢整个 IO 周期，所以客户端要有小的抖动缓冲。

**设计要点**：

- CPU 路径上限 30 FPS（`kMaxFps`）。iPhone 帧约 11.9 MB（1170×2532×4），实测吞吐见第 4 节；窗口不可见或最小化时断开面板连接（`CARRYSEED_KEEP_CONNECTED=1` 可关闭这一行为）。
- 首启迁移期间不要连接面板，进度条每帧都会走链路并拖慢迁移。
- 设备按键：标题栏右侧有一个 Device 菜单按钮（Home、电源、音量、捏合开关、安装 App、设置），菜单栏的 Device 菜单里也有；快捷键 `Cmd+H` Home、`Cmd+L` 电源、`Cmd+↑/↓` 音量。
- 触控：左键拖动为单指触控；滚轮发 `IDCR`；按住 Option 拖动，或打开 Device > Two-Finger Drag（标题栏也有开关），为双指捏合。
- 键盘：其余按键作为硬件键盘转发给 iOS。
- 两个端口都以 1 秒间隔自动重连，等待期间窗口显示状态。
- 设置窗口（`Cmd+,`）：电池电量和是否充电，见下；底部是网站、问题反馈和上游 iDroid 的链接，Help 菜单里也有。

**电池**：`ikernel` 的 `--battery-socket` 接收 40 字节的 `IDBT` 记录。容器里由 `docker/web-panel.py` 上报，状态存在数据卷的 `battery.json`，默认 100%、充电中，初值可用环境变量 `IDROID_BATTERY_PERCENT`、`IDROID_BATTERY_CHARGING` 设定。运行中经 `GET/POST http://127.0.0.1:8080/api/battery` 读写，网页面板和 `mac-panel` 的设置窗口都走这个接口。只在网页面板启用时有效。

---

## 4. 性能预期

下表是按代码和架构做的推断；实测数字在表后。

| 方面 | 相对 Android 手机 | 原因 |
| --- | --- | --- |
| CPU 密集（启动、首启迁移、`fwprep install`、App 冷启动） | 更快 | M 系列单核和多核都强于手机 SoC；VM 内 arm64 指令原生执行，没有翻译；没有手机的温控降频 |
| 系统调用密集 | 机制相同，不会更省 | 每个 `svc #0x80` 仍经 `seccomp` 陷入再由 `ikernel` 应答 |
| 缺页与 `mmap` 密集 | 略有额外成本 | VM 多一层嵌套页表 |
| 图形（动画、游戏、Watch 表盘） | 更差 | 只有 CPU 渲染；面板链路上限 30 FPS（`kMaxFps`）；每帧整幅 RGBA 走 TCP；依赖 Metal 的内容无法运行 |

**实测**（2026-12-13，OrbStack 2 上的 Docker，VM 12 核 / 15.7 GiB，内核 7.2.12，iPhone14,7 画面 1170×2532，CPU 渲染）：

| 项目 | 结果 | 测法 |
| --- | --- | --- |
| 启动到主屏幕（Data 卷已迁移过） | 7–9 秒（两次：9.1、6.6） | 从 `docker-compose up -d` 起计时，到面板链路送出第一幅主屏幕画面；面板端口在 2–3 秒时已可连接 |
| 首次启动（全新 Data 卷，含 49 个系统 App 迁移） | 约 2 分钟 | 同上，只测过一次 |
| 空闲占用 | CPU 约 2%，内存 1.7 GiB，约 1700 个线程 | 主屏幕静置 20 秒后 `docker stats` |
| 界面帧率 | 滑动时 29–30 FPS，即 `kMaxFps` 上限 | 设置列表上下滑动 4 秒收到 98 帧（其中约 2.4 秒在动），`mac-panel` 标题栏读数 29 |
| 滑动时 CPU | 约 3.8 个核 | 同一次滑动期间容器 cgroup 的 `cpu.stat` |
| 面板链路吞吐 | 滑动时 330–355 MB/s，没有丢帧迹象 | 每帧 11.85 MB 未压缩 RGBA；在 macOS 侧经 OrbStack 端口转发读 `27142` |
| `net_dgram_write` 的额外开销 | 每次 `write` 多一次 `getsockopt`，约 0.2 微秒 | 容器内对非套接字 fd 连续调用一百万次取平均；与一次 `seccomp` 陷入相比可忽略 |

iPhone 一帧实际是 11.85 MB（1170×2532×4），不是先前估的 4.5 MB；30 FPS 时链路要承受约 355 MB/s，本机回环转发够用。

结论：Phase 1 的 Mac 是一台"CPU 很快、没有 GPU"的设备。日常界面应当可用，图形要超过手机取决于第 5 节。

---

## 5. Phase 2：GPU 加速（待调研，未立项）

### 5.1 Mac 的 GPU 很强，为什么用不上

问题不在 GPU 本身，而在 iOS 的绘图指令送不到它那里：

- **iOS 在 VM 里，GPU 在 VM 外**：`ikernel` 需要 Linux，所以整个 iOS 用户态都在 VM 内；Mac 的 GPU 由 macOS 管理。
- **VM 内没有可用的 GPU**：Virtualization.framework 给 Linux guest 的图形设备不提供 Vulkan，而仓库现有路线（Metal 转 Vulkan，[gpu/README.md](gpu/README.md)）要求本机有 Vulkan。
- **现有 GPU 链路假设同一个内核**：`ikernel` 与 `gpu-host` 经 Unix socket 通信，`gpu-host` 用 `SCM_RIGHTS` 传文件描述符，`ikernel` 再把宿主授予的 region 以 `MAP_SHARED` 映射进 guest 进程（`kernel/gpu.cpp`）。vsock 和 TCP 既传不了文件描述符，也共享不了页，所以把 `--gpu` 扩展成网络地址并不能跨 VM 边界工作。

潜力其实比手机大：iOS 应用发出的本来就是 Metal 指令，Mac 的 GPU 原生支持 Metal，不需要像 Android 那样翻译成 Vulkan。

### 5.2 路线 A：保留 Linux VM，让内存过 VM 边界

| 做法 | 优点 | 问题 |
| --- | --- | --- |
| region 改为跨 VM 拷贝 | 实现最简单，`ikernel` 主体不动 | 每帧多一次拷贝，失去零拷贝；性能待测 |
| VM 内沿用现有 Vulkan 路线（virtio-gpu Venus） | 复用现有 `gpu-host` 与 `metal2vulkan` | Virtualization.framework 不提供，要换 hypervisor；Metal 到 Vulkan 再到 Metal，多一层翻译 |
| 宿主与 VM 之间的共享内存设备 | 最接近现有设计 | 依赖 hypervisor 能力，待查 |

除第二种外，都还需要 5.4 的 macOS GPU 宿主。

### 5.3 路线 B：去掉 Linux，改用 Hypervisor.framework

让 `ikernel` 成为 macOS 进程，iOS 的代码跑在一个不带操作系统的裸 VM 里，`svc` 一执行就陷入回 `ikernel`。

**好处**

- 1.1 的三个阻塞都消失：guest 有自己独立的地址空间；guest 内存对 macOS 只是数据，不受代码签名约束；`svc` 不会碰到宿主内核。
- VM 边界不存在了：`ikernel` 和 GPU 宿主都是普通 macOS 进程，可以照常共享内存，`ikernel` 再把这块内存直接映射进 guest。现有链路"授予一块内存、guest 映射它"的设计可以保留，画面也能零拷贝交给窗口。
- guest 可以用 16K 页，和 iOS 一致。
- 不再需要 Docker、VM 镜像和端口转发，面板与音频可以直接做进原生 App。

**代价**

- 重写 `ikernel` 的整个宿主层：陷入方式、进程与线程模型、缺页与内存管理、文件系统语义（macOS 默认卷大小写不敏感）。
- BSD 与 Mach 的应答逻辑可以保留，但这仍是一次大移植，工作量远大于路线 A 的任何一项。
- 之后要同时维护 Linux 与 macOS 两套宿主层。

**未验证**

- 每次系统调用的陷入开销相比 `seccomp` 是快还是慢。
- PAC 密钥在这种 VM 里的行为。
- "每个 iOS 进程一个宿主进程"的模型如何对应到 Hypervisor.framework 的 VM 与 vCPU。

**注意**：用了 Hypervisor.framework 并不等于自动有 GPU。它只去掉了共享内存这个最硬的阻塞，5.4 的两项仍然要做；而且前提是移植本身已经完成。

### 5.4 两条路线都要解决的事

- **macOS 上的 GPU 宿主**：仓库里的 `gpu-host` 面向 Android，后端是 Metal 转 Vulkan，显示走 Android 的缓冲区。

  **已调研**（2026-12-13，`reims-vgpu` 固定提交 `abc5591f`，只读源码，未编译运行）：
  - **能作为普通 macOS 进程运行**：它的宿主库（C ABI `reims_vgpu.h`）不依赖任何 hypervisor，上游的测试就是在同一个进程里模拟 guest 驱动。
  - **但 Mac 上的后端是 Vulkan**：经 Mesa 的 KosmicKrisp 再到 Metal（MoltenVK 不满足要求），没有直接的 Metal 后端。
  - **跨 VM 边界没有现成的传输**：上游假设宿主能直接访问 guest 内存；Mac 上的 region 是私有匿名映射，不像 Linux 那样有可传递的 memfd。
  - **可复用的部分**：本仓库的 `gpu/host/gpu-host.cpp` 已经是一个不依赖 QEMU 的宿主（代替 guest 内核扩展处理提交、门铃和完成）。要换的是 Android 专属的显示链路，以及从 `/proc/self/fd` 找 memfd 的做法。

  结论：先接上这个宿主库，Carryseed 要写的是内存同步和 Mac 窗口显示这一层；直接的 Metal 后端作为以后的优化。最小验证分三步，每步都能单独判断值不值得继续：
  1. 在 Mac 上跑上游的 `peer_tests`，确认 KosmicKrisp 能建设备、能算。
  2. 做一个拷贝版的跨 VM 宿主，单客户端、串行提交，跑 `tests/guest/metaltri.m`。
  3. 跑 `tests/guest/metalsurf.m`，接上 Mac 窗口，测每帧传输量、同步往返和延迟。

  最大的未知是双向内存一致性，比如 ring 计数器、完成状态轮询和 CPU 回读。
- **iOS 的 Metal 内容能否直接交给 Mac 的 Metal**：guest 发出的是为 iOS 编译的着色器和指令。预计大体兼容，但像素格式与特性集的差异需要实测。

### 5.5 调研顺序与取舍

1. ~~读 `reims-vgpu` 源码，回答 5.4 的第一项~~（已完成，结论见 5.4）。
2. 做一个拷贝版 region 的原型（路线 A 第一种），测出帧率和延迟，得到"最省事方案"的上限。
3. 做一个 Hypervisor.framework 的最小原型：在裸 VM 里跑一个只发几个系统调用的 arm64 程序，测陷入开销和 PAC 行为。
4. 依据以上数据在路线 A 与 B 之间选择。

取舍：只想尽快看到 iOS 在 Mac 上运行，Linux VM 加 CPU 渲染最快；目标是让 Mac 的 GPU 充分发挥，路线 B 最彻底但最贵。在调研完成前，`Watch7,1` 的表盘和重度 3D 应用不在范围内。

---

## 6. 排障速查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| 首启很慢 | 新 Data 卷迁移 49 个系统 App | 正常；期间不要连接面板客户端 |
| 启动慢或某进程无响应 | daemon 死锁或反复崩溃 | 查日志里的 watchdog（10/60/240/300 秒）；对卡住的宿主 PID 发 `kill -30` 导出 guest 线程栈 |
| 看不到 guest 日志 | 默认不转发 guest `stderr` 与 `os_log` | `IDROID_ARGS="--log trap --only 进程名 --guest-env OS_ACTIVITY_DT_MODE=1"` |
| 宿主连不上 `27042` | 面板只绑了容器内回环 | 确认 `IDROID_PANEL_BIND=0.0.0.0`（compose 已设） |
| `tools/panel.py` 截到的是别的系统 | 宿主的 `27042`/`27043` 已被 `adb forward` 占用，容器的端口映射没有生效也不报错 | 在仓库根目录的 `.env`（不入库）里设 `IDROID_PANEL_HOST_PORT`、`IDROID_AUDIO_HOST_PORT` 换宿主端口，客户端用 `IDROID_PANEL_PORT`、`IDROID_AUDIO_PORT` 指过去 |
| SpringBoard 偶发重启（CPU 渲染） | Core Animation 异步图层路径的时序问题 | `IDROID_ARGS="--guest-env CA_DISABLE_ASYNCHRONOUS=1"`，Android App 同样这么做 |
| iPad 每 100 秒重启 SpringBoard | 缺背光驱动 | 用 `IDROID_DEVICE=iPad14,1` 让 `fwprep install` 生成 iPad 自己的 registry，不要套用手机设备树 |

---

## 7. 里程碑

- [x] **M1 首启**（2026-12-13，OrbStack，内核 7.2.12，VM 不暴露 PAuth）：`docker compose up --build` 完成固件准备并启动到主屏幕；`tools/panel.py shot` 拿到截图，网页面板可交互。首启卡在 `tzinit`，修复见 `kernel/bsd_net.cpp` 的 `net_dgram_write`。
- [x] **M2 组件**（2026-12-13）：三个 guest 组件已构建，经 `docker-compose.override.yml`（不入库）挂载，`idroid-dns`、`idroid-installd` 在运行。
  - 联网：Safari 能建立到 443 端口的连接并收到响应。
  - 声音：已验证。在"设置 > 声音与触感 > 铃声"里点铃声，`tools/panel.py listen` 8 秒内录到 6.5 秒非静音 PCM（48 kHz、双声道、16 位，峰值 25300）。此前录不到是因为音频链路同一时间只服务一个客户端，开着的 `mac-panel` 占着它。
  - `mediaplaybackd` 空转：已修复。原因是 `aio_write` 等调用未实现，返回 `ENOSYS` 后被不停重试；`kernel/bsd_aio.cpp` 同步实现了 `aio_*` 与 `lio_listio`，修复后该进程不再占 CPU。`tests/abi/aio.c` 已录制 XNU 记录，`ikernel` 在容器里的回答与之一致。
  - Safari 网页内容：已修复，apple.com 的文字和图片正常显示。原因是没有 GPU 宿主时，WebKit 的 GPU 进程经 CoreGraphics 往 IOSurface（`&w3r`，由 `kernel/iosurface.cpp` 当作线性 `w30r` 提供）里画的内容是空的（导出表面内存确认全为 0）。把全局偏好 `WebKitDebugAcceleratedDrawingEnabled` 设为 `false` 后 WebKit 改用位图后备存储。`fwprep drawing -root DIR -accelerated=false` 负责写入，`docker/entrypoint.sh` 每次启动前调用。Android 端的 CPU 渲染路径没有改，见 `KNOWN-ISSUES.md`。
- [x] **M3 原生客户端**（2026-12-13）：`tools/mac-panel` 逐项实测通过：点击、拖动滚动列表、滚轮、Home（`Cmd+H` / Device 菜单）、音量键（出现音量条）、铃声经 Mac 扬声器播放链路（客户端收到非静音 PCM 并开始播放）、硬件键盘输入（字母、数字、符号、Shift、退格、回车，在 Safari 地址栏验证）。说明：
  - 电源键（`Cmd+L`）：按键链路正常。默认准备的数据卷里 `fwprep` 写了 SpringBoard 的 `SBDontLockEver`（上游的有意设计，见 `tools/fwprep/data.go`），所以按下不锁屏、不熄屏，只用于唤醒。临时去掉该设置后实测：按下 0.23 秒内面板报告熄灭，唤醒后是锁屏界面。要保留锁屏用 `fwprep data -lockscreen`。
  - 捏合：在 Safari 的 apple.com 上实测，`mac-panel` 的双指拖动把放大的页面缩回原大小。两个入口都测过：Device > Two-Finger Drag 菜单开关，以及向窗口发送 Option 按下事件后的普通拖动。
  - 声音：点铃声后 `mac-panel` 先后打印 `Audio … playing 48000 Hz, 2 channels` 和 `Audio output: the output device is pulling sound`，即 Mac 默认输出设备（Mac mini Speakers）的渲染线程取到了非静音采样。扬声器实际出声已由人耳确认（2026-12-13）。
- [x] **M4 实测**（2026-12-13）：第 4 节已补上启动时间、界面帧率、面板链路吞吐和 `net_dgram_write` 开销的实测数字。
- [x] **M4 之后的补充**（2026-12-13）：`mac-panel` 标题栏的设备按键与捏合开关；电池电量可设（容器上报、`/api/battery`、网页面板控件、`mac-panel` 设置窗口），实测状态栏图标随设置变化。
- [ ] **M5 GPU 调研**：按 5.5 的顺序完成三项调研，在路线 A 与 B 之间给出选择，或明确结论为不可行。第一项（读 `reims-vgpu` 源码）提前到现在做，见第 8 节。

发布相关的事项归入第 8 节的 0.1.0。

---

## 8. 版本路线图

M1–M4 完成后的方向（2026-12-13 定）。

**版本号**：第一个公开发布版是 **0.1.0**。在此之前是内部版本 0.0.x：0.0.1 是 M1–M4 的成果，0.0.2、0.0.3、0.0.4 各对应下面一个目标，三个都完成后发 0.1.0。0.2.x 改为用 Mac 的 GPU（2026-12-14 调整，见下）。之后的版本（2026-12-14 定，12-15 调整）：装 App 的改进并入 0.2.x，按 patch 版本陆续发布；0.3 Metal 直连，0.4 插件加载（roothide 方式）；包管理再往后。0.3 工作量最大，在分支上与 0.2.x 并行推进。

顺序：

1. 0.0.2 系统 App。先摸底，GPU 调研的第一项（读 `reims-vgpu` 源码，回答 5.4 第一项）并行做，它决定有多少项能真正解决。
2. 0.0.3 安装 IPA。
3. 0.0.4 墙纸与视觉。
4. 0.1.0 发布。

### 0.0.1 Mac 上的第一次完整运行（已完成）

M1–M4 的成果：Mac 上以 CPU 渲染运行，原生窗口、触控、键盘、声音、电池设置。

### 0.0.2 系统自带 App 全部可用

目标：49 个系统 App 逐个能打开、主要功能能用。

- [x] 摸底：`scripts/app-audit.py` 经 `/dev/idroid-open-app` 逐个打开 49 个 App、截图、查崩溃，自动关掉定位弹窗。结果见 [KNOWN-ISSUES.md](KNOWN-ISSUES.md) 的 "Carryseed on the Mac"：41 能用、4 部分、4 需要 Metal 打不开。
- [ ] 已知问题：电话等 App 的玻璃标签栏有黑色噪点（已修，见 0.0.4）；地图依赖 Metal；时区是 UTC（已修：mac-panel 把 Mac 的时区报给容器，见 tools/mac-panel/README.md）；默认不锁屏（`SBDontLockEver`，见 M3 说明）。
- [x] 已修：Journal（屏幕色域报 P3，只带 P3 图的 App 不再取不到图）；Passwords（`AppleCredentialManager` 服务，无密码设备可解锁）；Wallet（恢复 `passd`、`financed`，不再被看门狗杀掉）；Files 与预览（恢复 Spotlight 的 `searchd`，"最近项目"能显示）；`fileindexerd` 启动即断言，保持禁用。
- [x] 不修（需要 GPU，见 M5）：Apple Vision Pro、游戏、天气、测距仪；地图的地图区域。
- [ ] 余项：缺的系统调用和 IOKit 接口；WebKit 类内容（`fwprep drawing` 应已覆盖一批）；需要硬件的功能（相机、定位、蓝牙）逐项决定模拟还是标为不支持。
- 验收：表里每个 App 有明确状态，"能用"的比例作为版本指标。

### 0.0.3 安装 IPA

- [x] 打通最小路径（已验证：`guest/hello` 的示例 App 装上并能点）：`idroid-installd` 已在运行（M2），但还没装过任何 IPA；先装一个自己编译的示例 App。
- [x] 入口：`mac-panel` 拖入、菜单 Install App…、Finder 的"打开方式"；网页面板上传（`POST /api/install`）；`scripts/install-ipa.sh --docker`。
- [ ] 兼容性清单：从开源 App 和自己编译的 App 开始（0.1.0 后继续，不阻塞发布）。
- 边界：App Store 的 IPA 带 FairPlay 加密，不解密无法运行；解密工具和绕过手段不进仓库（0.3 节与 `AGENTS.md`）。本版本只面向未加密的 IPA。

### 0.0.4 墙纸与视觉完整性

- [x] 墙纸：默认海报 Mercury（celosia）没有 Metal 建不出渲染协调器；CPU 合成时 PosterBoard 改走固件自己的 CollectionsPoster 分支，显示设备默认墙纸。原记录：启动日志里墙纸和小组件的扩展进程被信号 9 杀掉，且它们申请的 `&8f0` 压缩表面被拒绝（`IOSurface create refused`，`0xe00002c7`）。与 Safari 空白页同类（没有 GPU 时压缩表面没人写），先确认是哪一个原因在起作用。
- [x] 毛玻璃：CPU 渲染器取不到背景，材质改画不透明底色，弹窗有底板（"降低透明度"试过，弹窗仍无底板且栏变红，弃用）。
- [x] 控制中心：CPU 下背景画成半透明黑，模块底板画成深灰（`_Glass.controlCenter` 与 `CCUIOverlayBackgroundView` 的补丁）。
- [x] 玻璃标签栏、Dock、搜索按钮：CPU 下 `_UIViewGlass` 等玻璃材质画成 `secondarySystemBackgroundColor`，标签栏的选中胶囊不再出现黑色噪点。
- [ ] 天气小组件（需要 Metal）、动画流畅度：留给 GPU（M5）。

### 0.1.0 第一个公开发布版

0.0.2–0.0.4 完成后发布。

- [x] README 写明来源与致谢、独立发展、只支持 macOS。
- [x] 完成 0.3 节其余的改名与合规项：介绍本项目的文档用 Carryseed，沿用的 iDroid 文档在开头注明。
- [x] 把开发分支合入 `main`，打标签 `v0.1.0`，在 GitHub 上建 Release，写明对应源码（2026-12-13 发布：https://github.com/everettjf/carryseed/releases/tag/v0.1.0）。
- [x] 一份面向使用者的上手说明（[docs/user-guide.md](docs/user-guide.md)）：装容器运行时、`docker compose up --build`、构建并打开 `mac-panel`。
- [ ] 注册 GitHub 组织与域名、商标检索：不阻塞 0.1.0。

### 0.2.x 用 Mac 的 GPU（当前）

2026-12-14 调整方向：只做 Mac、只走 GPU，一条路线。去掉 VZ 虚拟机、Docker 外部模式、lavapipe、QEMU 和 Android，也不再保留 CPU 渲染回退；要求 macOS 27 及以上（0.2.1）。架构见 [docs/mac-gpu.md](docs/mac-gpu.md) 与 README 的架构图。

- [x] 一个 libkrun 虚拟机（`krun-vm`，基于 Hypervisor.framework），客体内存是共享内存，`gpu-host` 也映射它；网络走 gvproxy（0.2.0）。
- [x] Metal：客体的 Metal 驱动经 `ikernel` 的 `RgfxAccelerator`、vsock 交给 Mac 上的 `gpu-host`（`reims-vgpu` + `metal2vulkan`），在 KosmicKrisp（Mesa 的 Vulkan on Metal）上跑在 Mac 的 GPU 上；屏幕直接画进 App 窗口（0.2.0）。
- [x] 视频编解码走 Mac 的 VideoToolbox（半虚拟化编解码器）（0.2.0）。
- [x] OpenGL ES：固件自带的 OpenGL ES on Metal 渲染器（0.2.3）。
- [x] 进程连 GPU 主机慢时重试，不再丢掉 GPU（ScriptWidget 编辑器发黑）（0.2.4）。
- [x] 墙纸白条：IOSurface 的 bulk attachments 跨进程保留，非预乘图层不再被当成预乘混合（移植上游 [tiann/iDroid#1605](https://github.com/tiann/iDroid/pull/1605)）（0.2.5）。
- [ ] 余项见 [KNOWN-ISSUES.md](KNOWN-ISSUES.md)：相机录制不稳、天气预报（FairPlay 签名，不做）、运动与定位等硬件。
- [x] 数据盘安全：App 结束时虚拟机随之关机，同一块数据盘不会被两个虚拟机同时使用（0.2.7）；每次启动先检查并修复数据盘（0.2.8）。
- [x] 用 GPU 把 49 个系统 App 重新逐个检查一遍：49 个都能打开、无崩溃；修了打开通讯录时 iOS 重启（两平面 XR10 屏幕混合）（0.2.9）。

装 App 好用（原定 0.3，2026-12-15 并入 0.2.x，分几个 patch 版本发布）。IPA 安装在 0.0.3 已经打通（拖入窗口、Command-O、Finder 打开、网页上传），Aidoku、Delta、UTM Remote、ScriptWidget 能用；这里补齐兼容性、体验和管理：


- [x] 兼容性一（0.2.9）：微信 8.0.81 能打开（#1 的 `brk` 没再出现）；QQ（exec 字符串按 XNU 排布）、Goodnotes（`memorystatus_available_memory`）修好；微博、小红书、X、Reddit、Obsidian 等 11 个解密 App 能打开；GPU 回复慢时 vsock 不再卡死所有连接（libkrun 补丁）。
- [x] Flutter（0.2.10 检查）：微博、World Clock 能打开并画出界面，没有上游记录的黑屏（tiann/iDroid#341）。
- [x] 兼容性二（0.2.11）：App 扩展注册（PluginKit 的数据容器、小组件出现在小组件库并能放到主屏，如微博）、App Group 容器（微信写入 `group.com.tencent.xin`）、App 与扩展共用钥匙串访问组，都已验证；`guest/extprobe`（`scripts/build-extprobe.sh`）是带小组件的探针 App，可重复检查。更新或卸载时先结束 App 及其扩展的进程，不再继续跑旧版本。
- [x] 体验（0.2.9）：多个 IPA 排队安装、显示进度；上传前检查 FairPlay 加密（`LC_ENCRYPTION_INFO` 的 `cryptid`），直接说明"App Store 的加密包无法运行"，不再装完才崩；失败时给出具体原因。
- [x] 管理：Mac App 的菜单里列出已装的 App，能卸载（0.2.9）；覆盖安装即更新，数据容器保留（0.2.10 验证）。
- [x] 原子安装：安装失败时回滚，不留半装的 App（安装日志 `.install.plist`，上游 #759）；卸载时同时清掉 LaunchServices 里的记录（0.2.9）。
- [x] iOS 正常关机（0.2.10）：Mac App 退出时，`vm/init` 经 `idroid-installd` 调 `reboot3(RB_HALT)`，launchd 按 iOS 自己的流程停掉服务再 `reboot()`，约 7 秒；超过 8 秒才退回到 Linux 的 TERM/KILL。为此 ikernel 补了 `proc_terminate`（launchd 停服务用的调用，之前未实现，launchd 等不到服务退出）和 `EVFILT_SIGNAL`（libdispatch 的信号源）。
- 边界不变：只面向未加密的 IPA；解密工具和绕过手段不进仓库。

### 0.3 Metal 直连

方案、里程碑和风险见 [docs/metal-backend-plan.md](docs/metal-backend-plan.md)：在 reims-vgpu 里新写 `MetalPlatform`，直接调 Mac 的 Metal，取代 metal2vulkan 与 KosmicKrisp 的两次翻译；iOS、协议、ikernel 不变。

- [x] 可行性（2026-12-14）：协议传的就是 Metal 调用和 iOS 的 metallib；reims-vgpu 的核心对一个照着 Metal 定义的 `Platform` trait 泛型；iOS 编译的 metallib 在 macOS 的 Metal 上能直接加载并算对。
- [x] M0 基准数据（`tools/mac-gpu-bench.py`）、M1 compute 原型、M2 进主屏幕、M3 显示与性能、M4 补齐功能并逐个 App 对比（49 个系统 App 和 13 个装的 App 两个后端都能打开；相机、照片、地图、Safari 在 Mac App 里实测），0.3.0 发布（2026-12-15）。
- [x] 发布时 Metal 为默认，Vulkan 保留一个小版本作备用（`defaults write dev.carryseed.panel GPUBackend vulkan`）。
- [x] 之后连同 Mesa、KosmicKrisp、Vulkan loader 一起删掉（0.3.1：应用只带 Metal 后端）。
- [x] 录像：0.3.1 上 8 次录像都由 Mac 的编码器编码，照片里能播放。
- [x] iOS 锁屏时从 Mac 的菜单打开 App 不出现（0.3.1）：idroid-installd 改用 FrontBoard 的解锁选项打开，像手机上从外部打开 App 一样先解锁。
- [x] Safari 网页里播放视频几秒后 backboardd 自己 abort、主屏幕重启（0.3.1）：Core Animation 在 IOKit 里找到为 cameracaptured 放的设备缩放器（AppleM2ScalerCSCDriver），把缩放的视频帧交给它，打不开就 abort。ikernel 现在只让被告知是真机的程序（cameracaptured）看到它。
- 不走 Apple 的 ParavirtualizedGraphics：它要求客体里有 Apple 的半虚拟化 GPU 驱动，我们的 iOS 固件没有；从别的固件移植这个驱动、逆向两头的私有协议，都不符合 0.3 节的规则。

### 0.4 Sileo 包管理与插件注入（rootless，照 iDroid#2113）

2026-12-15 定：照上游 [tiann/iDroid#2113](https://github.com/tiann/iDroid/pull/2113)（#1381 的后续，未合并）的 rootless 方式做，包管理和插件注入都在 0.4，原定的 roothide 方式往后放。两个开关，都默认关闭：先开 Sileo（包管理），再单独开插件注入；安全启动时都跳过。关掉开关下次冷启动生效，已装的包和图标保留。

这里不需要越狱：内核是自己的，没有要攻破的东西；不搬真机越狱工具和漏洞利用。插件只在本环境内使用，不专门做对付 App 越狱检测（银行、游戏反作弊等）的功能。默认软件源只放开源源。

我们与 Android 的不同：数据盘是 VM 里的 ext4，以 root 运行，没有 SELinux，所以 #2113 里绕过 SELinux 硬链接限制的 `copy_jb_link` 不需要；Android 的 Java 部分换成 fwprep（Go）和 Mac App（Swift）。

- [x] 内核（照搬 #2113）：`#!` 脚本执行（dpkg 维护脚本需要）、`LOCAL_PEERPID`（installd 核实调用者）、`set_guest_mode` 的权限位修正、`/var/jb/var/mobile` 归 mobile、`kern.idroid.packages`、`--sileo` 与 `--tweaks`、开启时 PATH 加上 `/var/jb`。连同 #2113 的测试：`pathtest`、`pkgspawntest`、`socktest`、`xattrtest` 通过；guest 的 `installtxn` 通过，`bootfixes` 里 #2113 加的两项通过（`multi-spawn` 一项要 `/usr/local/bin/hello`，VM 的根里没有，与此无关）。
- [x] 另修：`utimes`/`futimes` 把 Darwin `timeval` 的 32 位 `tv_usec` 当 64 位读，填充里的垃圾让 Linux 报 EINVAL，dpkg 解包时 "error setting timestamps"。现按 32 位读，超范围的微秒按 XNU 进位；新 ABI 测试 `tests/abi/utimes.c`，ikernel 与 Mac 的 XNU 记录一致。
- [x] bootstrap：`fwprep jb`（Go，取代 #2113 的 `SileoBootstrap.java`，`jb_test.go`）。Procursus rootless bootstrap 1900 与 Sileo 2.5.1 在第一次开着开关启动时下载到数据盘（`/data/cache/packages`），按 #2113 固定 SHA-256，不随 App 分发；只在第一次解压（中断可续），之后只刷新我们管理的替身（uicache、sbreload、launchctl、ldrestart、reboot、giveMeRoot），用户删掉的包不恢复；补虚拟包（firmware、cy+os.ios 等，带空文件清单免得 dpkg 警告）。VM 镜像加了 `zstd`。
- [x] 托管替身用 dpkg 本地 diversion（`Library/dpkg/diversions`）：升级 uikittools 或 Sileo 自更新时，包里的 uicache、giveMeRoot 等装到 `.distrib`，不覆盖我们的替身（实测 dpkg 重装 uikittools 后 uicache 仍是替身）。Sileo 源列表里的数字是「已装几个」，不是总包数，Chariz、Havoc 显示 0 正常。
- [x] guest：`idroid-installd` 的 `/var/jb` 同步（`jb_sync.h`）、`pkg_spawn.h`、`idroid-pkgclient`，进 rootfs，entrypoint 每次启动复制到 `/usr/libexec`。
- [x] 插件注入：ikernel 给 SpringBoard 和 App 加 ElleKit / TweakInject 的 `DYLD_INSERT_LIBRARIES`（有插件 dylib 才加；`_SafeMode`、`.eksafemode` 时不加）；只对这些进程放宽 `csops` 报的签名状态。
- [x] 安全模式：注入的 SpringBoard 连续崩两次，第三次不注入；从崩溃栈找出插件（测试 dylib 被准确认出），Mac App 在主窗口弹出表单（sheet，不阻塞与 VM 的连接），可直接重启 iOS。
- [x] Mac App：Settings 新增 Packages 页，两个开关和确认框，默认关；开关经 krun-vm 的 `CARRYSEED_PACKAGES` → 内核命令行 `carryseed.packages=` → `vm/init` → entrypoint 给 ikernel 加参数，iOS 重启生效。`GET /api/packages` 报告实际状态、出错原因与安全模式。
- [x] 许可证：Sileo、Procursus 与各包都在用户打开开关时从上游下载，二进制不进仓库也不进 App；默认源只有 Procursus、Chariz、Havoc（与 #2113 相同）。
- [x] 验收（真正的 Carryseed.app，数据盘用 APFS 克隆）：Sileo 打开、Featured 加载；装 `tree`、`debianutils` 5.17→5.19 与 `uikittools` 升级、卸载 `tree`；加 ElleKit 源与 0xilis 源，装 ElleKit 1.2 与 Dotless，Sileo 的 Reboot Device 后主屏页点消失（SpringBoard 映射里有注入库），关掉注入冷启动后页点回来、映射里没有；故意崩溃的插件触发安全模式并点名；关掉 Sileo 冷启动，没有 `pkgd.sock`、dpkg status 的 SHA-256 不变、SpringBoard 不注入。
- [x] 回归（开关默认关）：49 个系统 App 都打开、无崩溃；Reddit、Runestone、Obsidian、X 四个 IPA 装上并打开。NewTerm 3 beta 能开 zsh（#2113 里的 `Exec format error` 这里没有）。
- [x] 另修：ikernel 加 `kern.ngroups`（16，与 XNU 一致，新 ABI 测试 `tests/abi/ngroups.c`）。Darwin 的 `sysconf(_SC_NGROUPS_MAX)` 读它，apt 降权到 `_apt` 前用它分配组列表，之前 sysctl 失败让 apt 崩溃（`std::bad_alloc`）；Sileo 传 `APT::Sandbox::User=root` 所以没碰到，命令行 apt 会。fwprep 写 `/var/jb/etc/zshenv`（没有包拥有它，用户改过的不动）：App 继承的 PATH 没有 `/var/jb`，zsh 首次设置脚本先于 zprofile 运行，找不到 `rm`。
- [x] DNS：`idroid-dns` 之前对 A 以外的问题一律答「没有记录」（存在的 SRV、TXT、MX 也查不到，不存在的名字也不报 NXDOMAIN）。现在 ikernel 加 `net.idroid.dnsquery`，把原样的查询发给 VM 的 DNS 服务器、原样带回回答；AAAA、SVCB、HTTPS 仍答空（guest 没有 IPv6 和 QUIC）。实测 jabber.org 的 SRV、google.com 的 TXT、gmail.com 的 MX 都能查到，不存在的名字回 NXDOMAIN，经 mDNSResponder 的 `DNSServiceQueryRecord` 也拿到真实 SRV。

### 之后（待定）：roothide 方式

原定 0.4（2026-12-14），12-15 改为 rootless 先做。roothide 的 jbroot 随机命名、只对开启插件的进程可见（ikernel 的路径解析可以直接做到），插件按 App 开启，没开启的 App 看到原厂系统。前提是确认 libkrun 里 arm64e 插件能加载（roothide 的包都是 arm64e）。

- [x] 验证原理（2026-12-13）：`ikernel` 已替 AMFI 回答 dyld"全部允许"，`--only Calculator --guest-env DYLD_INSERT_LIBRARIES=...` 把一个临时签名的测试库注入了系统计算器，构造函数成功执行。
- 许可证（2026-12-14 查）：libroothide、Bootstrap、Dopamine-roothide 是 MIT，roothide 的 ellekit 是 BSD 风格，都与 GPL-3.0 兼容；二进制不进仓库。

### 贯穿各版本

- **GPU（M5）**：地图、相机预览、游戏、部分墙纸和动画最终都卡在没有 Metal 上。与 0.0.2 并行调研，它决定 0.0.2 和 0.0.4 有多少项能真正解决。0.2.x 已经做到：Metal 和 OpenGL ES 跑在 Mac 的 GPU 上（见上）。
- **上游**：独立发展，短期不提 PR（0.2 节）。上游修了与本项目相关的问题时按需挑着合并。
- **命名**：项目名定为 Carryseed（2026-12-13 由 Pipsill 改名，0.1.0 仍叫 Pipsill），对外以"based on iDroid"说明来源。上游 `TRADEMARKS.md` 不允许改动过的版本使用 iDroid 的名字或相近的名字，因此不叫 iDroidMac。

### 之后的平台

先把 Mac 做好，再做 ARM 版 Windows 和 ARM 版 Linux（2026-12-13 定）。

- **ARM Linux**：`ikernel` 本来就是 Linux 程序，用 seccomp 拦截系统调用，可直接运行（`IDROID_TARGET=local` 已支持 arm64 Linux）；要补的是桌面窗口端（类似 `mac-panel` 的客户端）。
- **ARM Windows**：最直接是 WSL2（同样是 Linux 虚拟机，与 Mac 上的 Docker 同一思路）；不用虚拟机则需要 Windows Hypervisor Platform 自己陷入 `svc`（同 5.3）。暂无设备，有设备后开始。
- **x86 电脑**：需要 CPU 模拟，不在本项目范围内。
