// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Virtualization

private func systemError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

// The service's TCP ports in the VM (panel, audio, web, volume, camera) reach the app as local
// TCP ports on 127.0.0.1. Each connection uses VZ vsock or a QEMU host forward.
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

final class PortBridge: @unchecked Sendable {
    let guestPort: UInt32
    private(set) var port: UInt16 = 0
    private let listener: Int32
    private let lock = NSLock()
    @MainActor var forward: UInt16?
    private var _device: VZVirtioSocketDevice?
    @MainActor var device: VZVirtioSocketDevice? {
        get { lock.withLock { _device } }
        set { lock.withLock { _device = newValue } }
    }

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
                if let forward {
                    DispatchQueue.global().async {
                        guard let guest = connectLoopback(forward) else { close(client); return }
                        Self.relay(client, guest)
                    }
                    return
                }
                guard let device else { close(client); return }
                device.connect(toPort: guestPort) { result in
                    guard case .success(let connection) = result else { close(client); return }
                    let guest = dup(connection.fileDescriptor)
                    connection.close()
                    guard guest >= 0 else { close(client); return }
                    Self.relay(client, guest)
                }
            }
        }
    }
}

@MainActor
final class GuestVM: NSObject, @MainActor VZVirtualMachineDelegate {
    static let shared = GuestVM()
    private let files = FileManager.default
    private let resources = Bundle.main.resourceURL?.appendingPathComponent("vm")
    let disk = URL.applicationSupportDirectory.appendingPathComponent("Carryseed/data.img")
    let log = URL.homeDirectory.appendingPathComponent("Library/Logs/Carryseed/vm.log")
    let forcedExternal = ProcessInfo.processInfo.environment["CARRYSEED_EXTERNAL_SERVICE"] == "1"
    var bundled: Bool {
        guard let resources else { return false }
        return ["Image", "rootfs.img"].allSatisfy {
            files.fileExists(atPath: resources.appendingPathComponent($0).path)
        }
    }
    lazy var enabled = bundled && !forcedExternal && !UserDefaults.standard.bool(forKey: "externalService")
    private let gpuBin = Bundle.main.resourceURL?.appendingPathComponent("gpu/bin")
    var gpuAvailable: Bool {
        guard let gpuBin else { return false }
        return ["gpu-host", "qemu-system-aarch64"].allSatisfy {
            files.isExecutableFile(atPath: gpuBin.appendingPathComponent($0).path)
        }
    }
    private var gpu: GPUBoot?
    private var machine: VZVirtualMachine?
    private var bridges = [PortBridge]()
    private var diskLock: FileHandle?
    private var stopping: ((Bool) -> Void)?
    var changed: (() -> Void)?
    private(set) var state = "Pending"
    private(set) var failure: String?
    var running: Bool {
        guard stopping == nil && failure == nil else { return false }
        return gpu != nil ? state == "Running" : machine?.state == .running
    }
    var ports: [UInt16] { bridges.map(\.port) }
    var active: Bool { machine != nil || gpu != nil }
    static let mib: UInt64 = 1 << 20
    static let cpuRange = VZVirtualMachineConfiguration.minimumAllowedCPUCount...VZVirtualMachineConfiguration.maximumAllowedCPUCount
    static let memoryRange: ClosedRange<Int> = {
        let lower = Int((VZVirtualMachineConfiguration.minimumAllowedMemorySize + mib - 1) / mib)
        let upper = Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / mib)
        return min(upper, max(4096, lower))...upper
    }()
    static var defaultCPU: Int { min(max(2, ProcessInfo.processInfo.activeProcessorCount - 2), 8) }
    static var defaultMemory: Int { min(8192, max(4096, Int(ProcessInfo.processInfo.physicalMemory / mib / 2))) }
    private(set) var cpu = 0
    private(set) var memory = 0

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

    private func configuration() throws -> VZVirtualMachineConfiguration {
        guard let resources else { throw CocoaError(.fileNoSuchFile) }
        let config = VZVirtualMachineConfiguration()
        let boot = VZLinuxBootLoader(kernelURL: resources.appendingPathComponent("Image"))
        boot.commandLine = "console=hvc0 root=/dev/vda ro rootfstype=ext4 init=/sbin/carryseed-init quiet"
        config.bootLoader = boot
        config.platform = VZGenericPlatformConfiguration()
        config.cpuCount = cpu
        config.memorySize = UInt64(memory) * Self.mib
        let root = try VZDiskImageStorageDeviceAttachment(url: resources.appendingPathComponent("rootfs.img"), readOnly: true)
        let data = try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: false,
                                                         cachingMode: .automatic, synchronizationMode: .full)
        config.storageDevices = [root, data].map { VZVirtioBlockDeviceConfiguration(attachment: $0) }
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [network]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        try rotateLog()
        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = try VZFileSerialPortAttachment(url: log, append: false)
        config.serialPorts = [console]
        try config.validate()
        return config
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
        guard enabled, !active else { return }
        cpu = Self.setting("vmCPU", Self.defaultCPU, Self.cpuRange)
        memory = Self.setting("vmMemory", Self.defaultMemory, Self.memoryRange)
        report("Starting")
        do {
            try prepareDisk(reset: reset)
            if gpuAvailable, UserDefaults.standard.bool(forKey: "vmGPU"), let gpuBin, let resources {
                try rotateLog()
                try prepareBridges()
                let boot = GPUBoot()
                gpu = boot
                memory = (memory + 1023) / 1024 * 1024
                Task {
                    let reason = await boot.run(bin: gpuBin, resources: resources, disk: disk, log: log,
                                                cpu: cpu, memory: memory, bridges: bridges) { report("Running") }
                    gpu = nil
                    let callback = stopping
                    stopping = nil
                    if let reason { report("Failed", reason) } else { report("Stopped") }
                    callback?(true)
                }
                return
            }
            let vm = VZVirtualMachine(configuration: try configuration())
            machine = vm
            vm.delegate = self
            vm.start { [self] result in
                guard machine === vm else { return }
                switch result {
                case .failure(let error): finished(vm, error.localizedDescription)
                case .success:
                    if stopping != nil { requestShutdown(vm); return }
                    do {
                        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
                            throw CocoaError(.featureUnsupported)
                        }
                        try prepareBridges()
                        for bridge in bridges { bridge.device = device }
                        report("Running")
                    } catch {
                        stop { [self] _ in report("Failed", error.localizedDescription) }
                    }
                }
            }
        } catch { report("Failed", error.localizedDescription) }
    }

    func stop(_ completion: @escaping (Bool) -> Void) {
        if let gpu {
            stopping = completion
            gpu.stopRequested = true
            report("Stopping")
            return
        }
        guard let vm = machine else { completion(true); return }
        // Quit supersedes a pending reset.
        let pending = stopping != nil
        stopping = completion
        guard !pending else { return }
        report("Stopping")
        bridges.forEach { $0.device = nil }
        if vm.canRequestStop { requestShutdown(vm) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak vm] in
            guard let self, let vm, self.machine === vm, self.stopping != nil else { return }
            if vm.state == .stopped || vm.state == .error { self.finished(vm, nil); return }
            vm.stop { error in
                guard self.machine === vm else { return }
                if let error, vm.state != .stopped && vm.state != .error {
                    let callback = self.stopping
                    self.stopping = nil
                    self.report("Failed", error.localizedDescription)
                    callback?(false)
                } else { self.finished(vm, nil) }
            }
        }
    }

    private func requestShutdown(_ vm: VZVirtualMachine) {
        try? vm.requestStop()
        (vm.socketDevices.first as? VZVirtioSocketDevice)?.connect(toPort: 27044) { _ in }
    }

    private func finished(_ vm: VZVirtualMachine, _ reason: String?) {
        guard machine === vm else { return }
        bridges.forEach { $0.device = nil }
        machine = nil
        let callback = stopping
        stopping = nil
        if callback == nil { report("Failed", reason ?? "Linux shut down unexpectedly.") }
        else { report("Stopped"); DispatchQueue.main.async { callback?(true) } }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) { finished(virtualMachine, nil) }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        finished(virtualMachine, error.localizedDescription)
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

// One owner per boot. A restart may reuse the bridges and disk only once both children exit.
@MainActor
private final class GPUBoot {
    private let host = Process()
    private let qemu = Process()
    private let events = AsyncStream<String?>.makeStream()
    var stopRequested = false {
        didSet { events.continuation.yield(nil) }
    }

    private func launch(_ process: Process, _ executable: URL, _ args: [String], log: URL) throws {
        let output = try FileHandle.createLog(log)
        process.executableURL = executable
        process.arguments = args
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        let continuation = events.continuation
        process.terminationHandler = { child in
            continuation.yield("\(executable.lastPathComponent) exited unexpectedly (\(child.terminationStatus)). See \(log.path).")
        }
        try process.run()
    }

    func run(bin: URL, resources: URL, disk: URL, log: URL, cpu: Int, memory: Int,
             bridges: [PortBridge], ready: () -> Void) async -> String? {
        guard !stopRequested else { return nil }
        let support = disk.deletingLastPathComponent()
        let home = support.appendingPathComponent("gpu")
        let ram = support.appendingPathComponent("gpu.bin")
        let logs = log.deletingLastPathComponent()
        let hostLog = logs.appendingPathComponent("gpu-host.log")
        // Keep the path below sockaddr_un's limit even with a long per-user TMPDIR.
        var template = Array("/tmp/carryseed.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { return systemError().localizedDescription }
        let temp = URL(fileURLWithPath: String(cString: template))
        let qmp = temp.appendingPathComponent("qmp").path
        defer {
            events.continuation.finish()
            try? FileManager.default.removeItem(at: temp)
            try? FileManager.default.removeItem(at: ram)
        }
        var failure: String?
        var forwards = [UInt32: UInt16]()
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            if unlink(ram.path) != 0 && errno != ENOENT { throw systemError() }
            let fd = open(ram.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw systemError() }
            defer { close(fd) }
            guard ftruncate(fd, 3072 << 20) == 0 else { throw systemError() }
            let base = "0x" + String(0x40000000 + (memory << 20), radix: 16)
            let (listener, port) = try loopbackListener()
            close(listener)
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["TMPDIR"] = home.path
            host.environment = env
            try launch(host, bin.appendingPathComponent("gpu-host"),
                       ["--tcp", String(port), "--guest-ram", ram.path, "--guest-ram-base", base], log: hostLog)
            let deadline = ContinuousClock.now + .seconds(10)
            while host.isRunning && !stopRequested {
                if try Data(contentsOf: hostLog).range(of: Data("listening on".utf8)) != nil { break }
                if ContinuousClock.now >= deadline {
                    throw NSError(domain: "Carryseed", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "gpu-host did not start within 10 seconds. See \(hostLog.path)."])
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            if host.isRunning && !stopRequested {
                forwards = try reservePorts(bridges.map(\.guestPort) + [27044])
                let args = arguments(resources: resources, disk: disk, log: log, ram: ram,
                                     cpu: cpu, memory: memory, port: port, forwards: forwards, qmp: qmp)
                try launch(qemu, bin.appendingPathComponent("qemu-system-aarch64"), args,
                           log: logs.appendingPathComponent("qemu.log"))
                for bridge in bridges { bridge.forward = forwards[bridge.guestPort] }
                ready()
            }
            // First event wins, including a stop during gpu-host startup.
            for await reason in events.stream { failure = reason; break }
        } catch { failure = error.localizedDescription }

        bridges.forEach { $0.forward = nil }
        if qemu.isRunning {
            if let port = forwards[27044] {
                await Task.detached { if let fd = connectLoopback(port) { close(fd) } }.value
            }
            await wait(qemu, seconds: 15)
            if qemu.isRunning {
                await Task.detached { Self.quit(qmp) }.value
                await wait(qemu, seconds: 1)
            }
        }
        for child in [qemu, host] where child.isRunning {
            child.terminate()
            await wait(child, seconds: 2)
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
                while child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }
        return failure
    }

    // Reserve all ports together so none can be selected twice. Release just before launch.
    private func reservePorts(_ ports: [UInt32]) throws -> [UInt32: UInt16] {
        var reservations = [Int32]()
        defer { reservations.forEach { close($0) } }
        var forwards = [UInt32: UInt16]()
        for guest in ports {
            let (socket, local) = try loopbackListener()
            reservations.append(socket)
            forwards[guest] = local
        }
        return forwards
    }

    private func arguments(resources: URL, disk: URL, log: URL, ram: URL, cpu: Int, memory: Int,
                           port: UInt16, forwards: [UInt32: UInt16], qmp: String) -> [String] {
        var network = "user,id=n0"
        for (guest, local) in forwards.sorted(by: { $0.key < $1.key }) {
            network += ",hostfwd=tcp:127.0.0.1:\(local)-:\(guest)"
        }
        func escaped(_ url: URL) -> String { url.path.replacingOccurrences(of: ",", with: ",,") }
        return [
            "-machine", "virt,highmem=on", "-accel", "hvf", "-cpu", "host", "-smp", String(cpu),
            "-m", String(memory + 3072),
            "-object", "memory-backend-ram,id=m0,size=\(memory)M",
            "-object", "memory-backend-file,id=m1,mem-path=\(escaped(ram)),size=3072M,share=on",
            "-numa", "node,nodeid=0,cpus=0-\(cpu - 1),memdev=m0", "-numa", "node,nodeid=1,memdev=m1",
            "-kernel", resources.appendingPathComponent("Image").path,
            "-append", "console=ttyAMA0 root=/dev/vda ro rootfstype=ext4 init=/sbin/carryseed-init quiet " +
                "hugepagesz=1G hugepages=0:0,1:2 carryseed.gpu=tcp:10.0.2.2:\(port)",
            "-drive", "if=none,id=root,file=\(escaped(resources))/rootfs.img,format=raw,readonly=on",
            "-device", "virtio-blk-pci,drive=root",
            "-drive", "if=none,id=data,file=\(escaped(disk)),format=raw,cache=writeback",
            "-device", "virtio-blk-pci,drive=data",
            "-netdev", network, "-device", "virtio-net-pci,netdev=n0,romfile=",
            "-display", "none", "-serial", "file:\(log.path)", "-monitor", "none",
            "-qmp", "unix:\(qmp),server=on,wait=off",
        ]
    }

    private func wait(_ child: Process, seconds: Int) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while child.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    nonisolated private static func quit(_ path: String) {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { return }
        let commands = "{\"execute\":\"qmp_capabilities\"}\r\n{\"execute\":\"quit\"}\r\n"
        try? FileHandle(fileDescriptor: fd).write(contentsOf: Data(commands.utf8))
    }
}

private extension FileHandle {
    static func createLog(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
