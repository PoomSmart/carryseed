// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

private func systemError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

// The service's TCP ports in the VM (panel, audio, web, volume, camera) reach the app as local
// TCP ports on 127.0.0.1. Each connection opens a vsock connection to the same port in the guest,
// which krun-vm offers as a Unix socket for each port. In the guest vm/vsock-relay connects it on
// to the service.
// Each direction copies on its own thread so screen traffic never holds up touches and keys.
private func blocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
}

private func copy(from source: Int32, to destination: Int32) {
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    outer: while true {
        let n = read(source, &buffer, buffer.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        var offset = 0
        while offset < n {
            let w = buffer.withUnsafeBytes { write(destination, $0.baseAddress! + offset, n - offset) }
            if w < 0 && errno == EINTR { continue }
            if w <= 0 { break outer }
            offset += w
        }
    }
    shutdown(destination, SHUT_WR)
    shutdown(source, SHUT_RD)
}

private func loopbackListener() throws -> (Int32, UInt16) {
    let listener = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard listener >= 0 else { throw systemError() }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, length) == 0 && listen(listener, 16) == 0 &&
                getsockname(listener, $0, &length) == 0
        }
    }
    guard bound else { let error = systemError(); close(listener); throw error }
    return (listener, UInt16(bigEndian: address.sin_port))
}

// The socket gpu-host shows the screen through (gpu/host/display_out_mac.mm), while the VM runs;
// nil otherwise.
final class HostDisplaySocket: @unchecked Sendable {
    static let shared = HostDisplaySocket()
    private let lock = NSLock()
    private var value: String?
    var path: String? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

func connectUnix(_ path: String) -> Int32? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
    }
    if !connected { close(fd); return nil }
    return fd
}

final class PortBridge: @unchecked Sendable {
    let guestPort: UInt32
    private(set) var port: UInt16 = 0
    private let listener: Int32
    @MainActor var forward: String?  // the VM's socket for this port

    init(guestPort: UInt32) throws {
        self.guestPort = guestPort
        (listener, port) = try loopbackListener()
        Thread.detachNewThread { [self] in accepting() }
    }

    private static func relay(_ client: Int32, _ guest: Int32) {
        blocking(guest)
        blocking(client)
        var one: Int32 = 1
        _ = setsockopt(guest, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let done = DispatchGroup()
        for (source, destination) in [(client, guest), (guest, client)] {
            done.enter()
            Thread.detachNewThread { copy(from: source, to: destination); done.leave() }
        }
        done.notify(queue: .global()) { close(client); close(guest) }
    }

    private func accepting() {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; return }
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.main.async { [self] in
                guard let forward else { close(client); return }
                DispatchQueue.global().async {
                    guard let guest = connectUnix(forward) else { close(client); return }
                    Self.relay(client, guest)
                }
            }
        }
    }
}

@MainActor
final class GuestVM: NSObject {
    static let shared = GuestVM()
    private let files = FileManager.default
    private let resources = Bundle.main.resourceURL?.appendingPathComponent("vm")
    // CARRYSEED_DATA_DIR: another folder for the data disk and the GPU caches, for tests that
    // must not touch the user's iOS.
    let disk = (ProcessInfo.processInfo.environment["CARRYSEED_DATA_DIR"].map { URL(fileURLWithPath: $0) }
        ?? URL.applicationSupportDirectory.appendingPathComponent("Carryseed")).appendingPathComponent("data.img")
    let log = URL.homeDirectory.appendingPathComponent("Library/Logs/Carryseed/vm.log")
    private let gpuBin = Bundle.main.resourceURL?.appendingPathComponent("gpu/bin")
    // Linux (vm/) and the VM with the Mac's GPU (gpu/, bundle-gpu.sh) are both in the bundle.
    private var complete: Bool {
        guard let resources, let gpuBin else { return false }
        let lib = gpuBin.deletingLastPathComponent().appendingPathComponent("lib/libkrun.dylib")
        return ["Image", "rootfs.img"].allSatisfy {
            files.fileExists(atPath: resources.appendingPathComponent($0).path)
        } && files.fileExists(atPath: lib.path) && ["gpu-host", "krun-vm", "gvproxy"].allSatisfy {
            files.isExecutableFile(atPath: gpuBin.appendingPathComponent($0).path)
        }
    }
    private var gpu: GPUBoot?
    private var bridges = [PortBridge]()
    private var diskLock: FileHandle?
    private var stopping: ((Bool) -> Void)?
    var changed: (() -> Void)?
    private(set) var state = "Pending"
    private(set) var failure: String?
    var running: Bool {
        guard stopping == nil && failure == nil else { return false }
        return gpu != nil && state == "Running"
    }
    var ports: [UInt16] { bridges.map(\.port) }
    var active: Bool { gpu != nil }
    static let mib: UInt64 = 1 << 20
    static let cpuRange = 1...ProcessInfo.processInfo.activeProcessorCount
    // In GiB steps (start()); the GPU's 2 GiB come on top.
    static let memoryRange: ClosedRange<Int> = {
        let total = Int(ProcessInfo.processInfo.physicalMemory / mib)
        return 4096...max(4096, (total - 4096) / 1024 * 1024)
    }()
    static var defaultCPU: Int { min(max(2, ProcessInfo.processInfo.activeProcessorCount - 2), 8) }
    static var defaultMemory: Int { min(8192, max(4096, Int(ProcessInfo.processInfo.physicalMemory / mib / 2))) }
    private(set) var cpu = 0
    private(set) var memory = 0

    // Settings > Packages: Sileo (the rootless packages under /var/jb), and tweaks injected
    // with it. Off by default; read at every start (docker/entrypoint.sh, krun-vm's
    // CARRYSEED_PACKAGES).
    nonisolated static let sileoKey = "packagesSileo"
    nonisolated static let tweaksKey = "packagesTweaks"
    nonisolated static var packages: String? {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: sileoKey) else { return nil }
        return defaults.bool(forKey: tweaksKey) ? "sileo,tweaks" : "sileo"
    }

    static func setting(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) -> Int {
        let value = UserDefaults.standard.integer(forKey: key)
        return min(range.upperBound, max(range.lowerBound, value == 0 ? fallback : value))
    }

    private func report(_ status: String, _ error: String? = nil) {
        state = status
        failure = error
        changed?()
    }

    private func prepareDisk(reset: Bool) throws {
        let directory = disk.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        if diskLock == nil {
            let lock = open(directory.appendingPathComponent("vm.lock").path,
                            O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
            guard lock >= 0 else { throw systemError() }
            diskLock = FileHandle(fileDescriptor: lock, closeOnDealloc: true)
        }
        if reset && files.fileExists(atPath: disk.path) { try files.removeItem(at: disk) }
        let fd = open(disk.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        if fd < 0 && errno == EEXIST { return }
        guard fd >= 0 else { throw systemError() }
        defer { close(fd) }
        if ftruncate(fd, 64 << 30) != 0 {
            let error = systemError()
            try? files.removeItem(at: disk)
            throw error
        }
    }

    private func rotateLog() throws {
        let directory = log.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        if files.fileExists(atPath: log.path) {
            let previous = directory.appendingPathComponent("vm.previous.log")
            if files.fileExists(atPath: previous.path) { try files.removeItem(at: previous) }
            try files.moveItem(at: log, to: previous)
        }
    }

    private func prepareBridges() throws {
        if bridges.isEmpty {
            bridges = try [27042, 27043, 8080, 27045, 27046].map { try PortBridge(guestPort: $0) }
        }
    }

    func start(reset: Bool = false) {
        guard !active else { return }
        cpu = Self.setting("vmCPU", Self.defaultCPU, Self.cpuRange)
        memory = (Self.setting("vmMemory", Self.defaultMemory, Self.memoryRange) + 1023) / 1024 * 1024
        guard complete, let gpuBin, let resources else {
            report("Failed", "This copy of Carryseed is incomplete. Download it again from carryseed’s releases.")
            return
        }
        report("Starting")
        do {
            try prepareDisk(reset: reset)
            try rotateLog()
            try prepareBridges()
            let boot = GPUBoot()
            gpu = boot
            Task {
                let reason = await boot.run(bin: gpuBin, resources: resources, disk: disk, log: log,
                                            cpu: cpu, memory: memory, bridges: bridges) { report("Running") }
                gpu = nil
                let callback = stopping
                stopping = nil
                if let reason { report("Failed", reason) }
                else if callback == nil { report("Failed", "Linux shut down unexpectedly.") }
                else { report("Stopped") }
                callback?(true)
            }
        } catch { report("Failed", error.localizedDescription) }
    }

    func stop(_ completion: @escaping (Bool) -> Void) {
        guard let gpu else { completion(true); return }
        stopping = completion
        gpu.stopRequested = true
        report("Stopping")
    }

    @objc func restart() { stop { [self] stopped in if stopped { start() } } }
    @objc func showLog() {
        if !NSWorkspace.shared.open(log) {
            let alert = NSAlert()
            alert.messageText = "Could not open the Linux console log"
            alert.informativeText = log.path
            alert.runModal()
        }
    }
}

// One owner per boot. A restart may reuse the bridges and disk only once krun-vm exits.
@MainActor
private final class GPUBoot {
    private let vm = Process()
    private let exited = AsyncStream<String?>.makeStream()
    var stopRequested = false {
        didSet { exited.continuation.yield(nil) }
    }

    // krun-vm (spikes/mac-gpu/krun-vm.c): the guest's RAM in shared memory, gpu-host over it, and
    // libkrun's VM with every port a socket in `sockets`. gpu-host's output goes to its log.
    func run(bin: URL, resources: URL, disk: URL, log: URL, cpu: Int, memory: Int,
             bridges: [PortBridge], ready: () -> Void) async -> String? {
        guard !stopRequested else { return nil }
        let home = disk.deletingLastPathComponent().appendingPathComponent("gpu")
        let hostLog = log.deletingLastPathComponent().appendingPathComponent("gpu-host.log")
        // Keep the sockets' paths below sockaddr_un's limit even with a long per-user TMPDIR.
        var template = Array("/tmp/carryseed.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { return systemError().localizedDescription }
        let sockets = String(cString: template)
        defer { try? FileManager.default.removeItem(atPath: sockets) }
        var failure: String?
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["TMPDIR"] = home.path
            // The guest's network: gvproxy's NAT (bundle-gpu.sh).
            env["CARRYSEED_GVPROXY"] = bin.appendingPathComponent("gvproxy").path
            // The screen straight from gpu-host's layer into the window (main.swift's HostDisplay).
            env["CARRYSEED_DISPLAY"] = "\(sockets)/display.sock"
            env["CARRYSEED_MODE"] = "1170x2532"
            // (Set already: a test's choice, which leaves Settings' as they are.)
            if env["CARRYSEED_PACKAGES"] == nil { env["CARRYSEED_PACKAGES"] = GuestVM.packages }
            vm.environment = env
            vm.executableURL = bin.appendingPathComponent("krun-vm")
            // Two 1 GiB huge pages (the GPU region, the surface RAM) come out of the guest's RAM.
            vm.arguments = [
                bin.deletingLastPathComponent().appendingPathComponent("lib/libkrun.dylib").path,
                bin.appendingPathComponent("gpu-host").path,
                resources.appendingPathComponent("Image").path,
                resources.appendingPathComponent("rootfs.img").path,
                disk.path, sockets, String(cpu), String(memory + 2048), log.path,
            ]
            let output = try FileHandle.createLog(hostLog)
            vm.standardOutput = output
            vm.standardError = output
            vm.standardInput = FileHandle.nullDevice
            let continuation = exited.continuation
            vm.terminationHandler = { child in
                continuation.yield(child.terminationStatus == 0 ? nil :
                    "The VM exited unexpectedly (\(child.terminationStatus)). See \(hostLog.path).")
            }
            try vm.run()
            // krun-vm makes the port sockets once gpu-host listens, just before the VM starts.
            let panel = "\(sockets)/27042.sock"
            let deadline = ContinuousClock.now + .seconds(15)
            while vm.isRunning && !stopRequested && !FileManager.default.fileExists(atPath: panel) {
                if ContinuousClock.now >= deadline {
                    throw NSError(domain: "Carryseed", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "The VM did not start within 15 seconds. See \(hostLog.path)."])
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            if vm.isRunning && !stopRequested {
                for bridge in bridges { bridge.forward = "\(sockets)/\(bridge.guestPort).sock" }
                HostDisplaySocket.shared.path = "\(sockets)/display.sock"
                ready()
            }
            // The first event wins: the VM's exit, or a stop.
            for await reason in exited.stream { failure = reason; break }
        } catch { failure = error.localizedDescription }

        bridges.forEach { $0.forward = nil }
        HostDisplaySocket.shared.path = nil
        if vm.isRunning {
            // The guest's own shutdown (vm/init: port 27044; iOS shuts down as at its Power Off,
            // for up to 8 seconds, then Linux), then krun-vm's end.
            let shutdown = "\(sockets)/27044.sock"
            await Task.detached { if let fd = connectUnix(shutdown) { close(fd) } }.value
            await wait(seconds: 20)
            if vm.isRunning {
                vm.terminate()
                await wait(seconds: 3)
            }
            if vm.isRunning {
                kill(vm.processIdentifier, SIGKILL)
                while vm.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }
        exited.continuation.finish()
        return failure
    }

    private func wait(seconds: Int) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while vm.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

private extension FileHandle {
    static func createLog(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

