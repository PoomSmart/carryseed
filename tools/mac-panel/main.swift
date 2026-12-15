// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreLocation
import Darwin
import IOKit.hidsystem
import QuartzCore
import UniformTypeIdentifiers

// Little-endian wire values from kernel/hostlink.h.
private let frameMagic: UInt32 = 0x42464449   // IDFB
private let powerMagic: UInt32 = 0x57504449   // IDPW
private let sensorMagic: UInt32 = 0x52534449  // IDSR
private let touchMagic: UInt32 = 0x43544449   // IDTC
private let wheelMagic: UInt32 = 0x52434449   // IDCR
private let keyMagic: UInt32 = 0x594b4449     // IDKY
private let audioMagic: UInt32 = 0x55414449   // IDAU
private let volumeMagic: UInt32 = 0x4C564449  // IDVL

func connectLoopback(_ port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard fd >= 0 else { return nil }

    var enabled: Int32 = 1
    let optionSize = socklen_t(MemoryLayout<Int32>.size)
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, optionSize) == 0 else {
        close(fd)
        return nil
    }
    _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, optionSize)

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard result == 0 else {
        close(fd)
        return nil
    }
    return fd
}

func readExactly(_ fd: Int32, into bytes: UnsafeMutableRawPointer, count: Int) -> Bool {
    var offset = 0
    while offset < count {
        let received = recv(fd, bytes + offset, count - offset, 0)
        if received < 0 && errno == EINTR { continue }
        guard received > 0 else { return false }
        offset += received
    }
    return true
}

private struct Header {
    let magic: UInt32
    let first: UInt32
    let second: UInt32
    let third: UInt32

    static func read(from fd: Int32) -> Header? {
        var words: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
        guard withUnsafeMutableBytes(of: &words, {
            readExactly(fd, into: $0.baseAddress!, count: $0.count)
        }) else { return nil }
        return Header(magic: UInt32(littleEndian: words.0), first: UInt32(littleEndian: words.1),
                      second: UInt32(littleEndian: words.2), third: UInt32(littleEndian: words.3))
    }
}

func appendLE<T: FixedWidthInteger>(_ word: T, to packet: inout Data) {
    var little = word.littleEndian
    withUnsafeBytes(of: &little) { packet.append(contentsOf: $0) }
}

func inputRecord(_ magic: UInt32, _ a: UInt32, _ b: UInt32,
                 _ c: UInt32, _ d: UInt32) -> Data {
    var packet = Data(capacity: 20)
    for word in [magic, a, b, c, d] { appendLE(word, to: &packet) }
    return packet
}

// In the GPU mode gpu-host draws the screen into a Core Animation layer of its own; the window
// shows that layer through a CALayerHost (QuartzCore's, by the context's ID), with no copy, while
// it has the guest's picture ('IDLV' 1). Otherwise the panel link's image shows. The link is
// gpu/host/display_out_mac.mm's: 16-byte packets of four little-endian words.
private final class HostDisplay: @unchecked Sendable {
    /// Called on the main thread: the context to show (0: none) and its size, and whether it is live.
    var changed: ((UInt32, CGSize, Bool) -> Void)?
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var showing = false

    func start() {
        Thread.detachNewThread { [self] in
            Thread.current.name = "mac-panel.host-display"
            while true {
                guard let path = HostDisplaySocket.shared.path, let socket = connectUnix(path) else {
                    Thread.sleep(forTimeInterval: 0.5)
                    continue
                }
                lock.lock()
                fd = socket
                let show = showing
                lock.unlock()
                send(socket, show)
                var context: UInt32 = 0
                var size = CGSize.zero
                var words = [UInt32](repeating: 0, count: 4)
                while read(socket, &words) {
                    switch words[0] {
                    case 0x49444358:  // 'IDCX'
                        context = words[1]
                        size = CGSize(width: Int(words[2]), height: Int(words[3]))
                        post(context, size, false)
                    case 0x49444c56:  // 'IDLV'
                        post(context, size, words[1] != 0)
                    default: break
                    }
                }
                lock.lock()
                fd = -1
                lock.unlock()
                close(socket)
                post(0, .zero, false)
            }
        }
    }

    /// Whether the window is on screen: gpu-host draws only then.
    func setShowing(_ value: Bool) {
        lock.lock()
        showing = value
        let socket = fd
        lock.unlock()
        if socket >= 0 { send(socket, value) }
    }

    private func send(_ socket: Int32, _ value: Bool) {
        var words: [UInt32] = [0x49445348, value ? 1 : 0, 0, 0]  // 'IDSH'
        _ = words.withUnsafeMutableBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) }
    }

    private func read(_ socket: Int32, _ words: inout [UInt32]) -> Bool {
        words.withUnsafeMutableBytes { buffer in
            var got = 0
            while got < buffer.count {
                let n = recv(socket, buffer.baseAddress! + got, buffer.count - got, 0)
                if n <= 0 { return false }
                got += n
            }
            return true
        }
    }

    private func post(_ context: UInt32, _ size: CGSize, _ live: Bool) {
        DispatchQueue.main.async { self.changed?(context, size, live) }
    }
}

private final class PanelLink {
    struct Snapshot {
        var session: UInt64?
        var image: CGImage?
        var powered = true
        var refreshHz: UInt32 = 0
    }

    // Assigned once before the first setVisible(true).
    var port: UInt16 = 0
    let motion = MotionSensors()
    private let queue = DispatchQueue(label: "mac-panel.display", qos: .userInitiated)
    private let lock = NSLock()
    private var visible = false
    private var visibilityEpoch: UInt64 = 0
    private var sessionCounter: UInt64 = 0
    private var socket: Int32?
    private var snapshot = Snapshot()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    func setVisible(_ value: Bool) {
        lock.lock()
        guard visible != value else {
            lock.unlock()
            return
        }
        visible = value
        visibilityEpoch &+= 1
        let epoch = visibilityEpoch
        if !value {
            // The reader owns close(). shutdown() wakes it without risking reuse of its fd.
            if let socket { shutdown(socket, SHUT_RDWR) }
            snapshot = Snapshot()
        }
        lock.unlock()
        if value { queue.async { self.run(epoch: epoch) } }
    }

    func takeSnapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let current = snapshot
        snapshot.image = nil
        return current
    }

    func send(_ packet: Data, session: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard snapshot.session == session, let socket else { return false }
        let complete = packet.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let sent = Darwin.send(socket, bytes.baseAddress! + offset, bytes.count - offset,
                                       MSG_DONTWAIT)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
        if !complete {
            // Closing a stalled stream also releases any touches owned by this connection.
            shutdown(socket, SHUT_RDWR)
            snapshot = Snapshot()
        }
        return complete
    }

    private func run(epoch: UInt64) {
        lock.lock()
        let active = visible && visibilityEpoch == epoch
        lock.unlock()
        guard active else { return }

        if let fd = connectLoopback(port) {
            lock.lock()
            if visible && visibilityEpoch == epoch {
                sessionCounter &+= 1
                let session = sessionCounter
                socket = fd
                snapshot = Snapshot(session: session)
                lock.unlock()

                readPanel(fd, session: session)
                motion.off()

                lock.lock()
                socket = nil
                snapshot = Snapshot()
            }
            lock.unlock()
            close(fd)
        }

        queue.asyncAfter(deadline: .now() + 1) { self.run(epoch: epoch) }
    }

    private func readPanel(_ fd: Int32, session: UInt64) {
        var firstFrame = true
        while let header = Header.read(from: fd) {
            switch header.magic {
            case frameMagic:
                guard let image = readImage(fd, width: Int(header.first), height: Int(header.second))
                else { return }
                lock.lock()
                if snapshot.session == session { snapshot.image = image }
                lock.unlock()
                if firstFrame {
                    fputs("Panel 127.0.0.1:\(port) received \(image.width)x\(image.height) (frame \(header.third))\n",
                          stderr)
                    firstFrame = false
                }
            case powerMagic:
                lock.lock()
                if snapshot.session == session {
                    snapshot.powered = header.first != 0
                    snapshot.refreshHz = header.second
                }
                lock.unlock()
            case sensorMagic:
                motion.rate(sensor: header.first, intervalUs: header.second) { [weak self] packet in
                    _ = self?.send(packet, session: session)
                }
            default:
                return
            }
        }
    }

    private func readImage(_ fd: Int32, width: Int, height: Int) -> CGImage? {
        guard (1...16_384).contains(width), (1...16_384).contains(height),
              width * height <= 32 * 1024 * 1024 else { return nil }
        let rowBytes = width * 4
        let byteCount = rowBytes * height
        let pixels = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        guard readExactly(fd, into: pixels, count: byteCount),
              let provider = CGDataProvider(dataInfo: nil, data: pixels, size: byteCount,
                                            releaseData: { _, data, _ in
                                                UnsafeMutableRawPointer(mutating: data).deallocate()
                                            }) else {
            pixels.deallocate()
            return nil
        }
        // The panel is opaque. Skip the alpha byte while using the wire order R, G, B, A.
        let bitmap = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue))
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: rowBytes, space: colorSpace, bitmapInfo: bitmap,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// TCP has no chunk boundaries. Assemble 10 ms of whole PCM frames per queue slot.
private final class AudioBuffer {
    let samplesPerChunk: Int
    private let channels: Int
    private let chunkFrames: Int
    private let capacity = 10
    private let startThreshold = 7
    private let slots: UnsafeMutablePointer<Int16>
    private let current: UnsafeMutablePointer<Int16>
    private let lock = NSLock()
    private var head = 0
    private var count = 0
    private var primed = false
    private var offset: Int

    init(rate: Int, channels: Int) {
        self.channels = channels
        chunkFrames = rate / 100
        offset = chunkFrames
        samplesPerChunk = chunkFrames * channels
        slots = .allocate(capacity: samplesPerChunk * capacity)
        current = .allocate(capacity: samplesPerChunk)
    }

    deinit {
        slots.deallocate()
        current.deallocate()
    }

    func enqueue(_ samples: UnsafePointer<Int16>) {
        lock.lock()
        if count == capacity {
            head = (head + 1) % capacity
            count -= 1
        }
        let tail = (head + count) % capacity
        memcpy(slots + tail * samplesPerChunk, samples, samplesPerChunk * MemoryLayout<Int16>.stride)
        count += 1
        lock.unlock()
    }

    func render(frames: Int, into buffers: UnsafeMutablePointer<AudioBufferList>) -> Bool {
        let output = UnsafeMutableAudioBufferListPointer(buffers)
        for buffer in output {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }

        var written = 0
        while written < frames {
            if offset == chunkFrames {
                guard lock.try() else { break }
                if count >= startThreshold { primed = true }
                let available = primed && count > 0
                if available {
                    memcpy(current, slots + head * samplesPerChunk,
                           samplesPerChunk * MemoryLayout<Int16>.stride)
                    head = (head + 1) % capacity
                    count -= 1
                    offset = 0
                } else {
                    primed = false
                }
                lock.unlock()
                if !available { break }
            }

            let length = min(frames - written, chunkFrames - offset)
            for channel in 0..<channels {
                guard let data = output[channel].mData?.assumingMemoryBound(to: Float.self) else {
                    continue
                }
                for index in 0..<length {
                    let sample = Int16(littleEndian: current[(offset + index) * channels + channel])
                    data[written + index] = Float(sample) / 32768
                }
            }
            written += length
            offset += length
        }
        return written == 0
    }
}

private final class AudioLink: @unchecked Sendable {
    private let port: UInt16
    private let volumePort: UInt16
    private let queue = DispatchQueue(label: "mac-panel.audio", qos: .userInitiated)
    private let volumeQueue = DispatchQueue(label: "mac-panel.volume", qos: .userInitiated)
    // iOS's volume (0..1) and the engine playing now, which it sets the level of.
    private let lock = NSLock()
    private var volume: Float = 1
    private var engine: AVAudioEngine?
    // Each change of iOS's volume after the first record of a connection (which says what it is).
    var changed: (@Sendable (Float) -> Void)?

    init(port: UInt16, volumePort: UInt16) {
        self.port = port
        self.volumePort = volumePort
    }

    func start() {
        queue.async { self.run() }
        volumeQueue.async { self.followVolume() }
    }

    // ikernel's volume link: 8-byte records, u32 'IDVL' and f32 0..1, the latest one first and
    // one each time iOS's volume changes (its buttons, Control Center). iOS's speaker sends its
    // sound at full scale, as a phone's does to its amplifier; the level is applied here.
    private func followVolume() {
        if let fd = connectLoopback(volumePort) {
            var record = [UInt8](repeating: 0, count: 8)
            var first = true
            while readExactly(fd, into: &record, count: 8) {
                let magic = UInt32(record[0]) | UInt32(record[1]) << 8 | UInt32(record[2]) << 16 | UInt32(record[3]) << 24
                let bits = UInt32(record[4]) | UInt32(record[5]) << 8 | UInt32(record[6]) << 16 | UInt32(record[7]) << 24
                let level = Float(bitPattern: bits)
                guard magic == volumeMagic, level.isFinite else { break }
                let clamped = min(max(level, 0), 1)
                setVolume(clamped)
                if !first { changed?(clamped) }
                first = false
            }
            close(fd)
        }
        volumeQueue.asyncAfter(deadline: .now() + 1) { self.followVolume() }
    }

    private func setVolume(_ level: Float) {
        lock.lock()
        volume = level
        let engine = self.engine
        lock.unlock()
        engine?.mainMixerNode.outputVolume = level
    }

    private func run() {
        if let fd = connectLoopback(port) {
            play(fd)
            close(fd)
        }
        queue.asyncAfter(deadline: .now() + 1) { self.run() }
    }

    private func play(_ fd: Int32) {
        // The guest speaker exports signed 16-bit interleaved PCM.
        guard let header = Header.read(from: fd), header.magic == audioMagic, header.third == 16,
              (8_000...192_000).contains(header.first), (1...2).contains(header.second),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(header.first),
                                         channels: AVAudioChannelCount(header.second)) else { return }

        let buffer = AudioBuffer(rate: Int(header.first), channels: Int(header.second))
        let engine = AVAudioEngine()
        // Says once that the output device's own render thread pulled sound, not silence:
        // from there it is the Mac's mixer and speaker.
        final class Once: @unchecked Sendable { var said = false }
        let once = Once()
        let source = AVAudioSourceNode(format: format) { silence, _, frames, output in
            let quiet = buffer.render(frames: Int(frames), into: output)
            silence.pointee = ObjCBool(quiet)
            if !quiet, !once.said, UnsafeMutableAudioBufferListPointer(output).contains(where: { b in
                guard let data = b.mData else { return false }
                let bytes = UnsafeRawBufferPointer(start: data, count: Int(b.mDataByteSize))
                return bytes.contains { $0 != 0 }
            }) {
                once.said = true
                DispatchQueue.global().async {
                    fputs("Audio output: the output device is pulling sound (\(frames) frames a cycle)\n", stderr)
                }
            }
            return noErr
        }
        engine.attach(source)
        do {
            #if compiler(>=6.4)
            if #available(macOS 27.0, *) {
                try engine.connectNode(source, to: engine.mainMixerNode, format: format)
            } else {
                engine.connect(source, to: engine.mainMixerNode, format: format)
            }
            #else
            engine.connect(source, to: engine.mainMixerNode, format: format)
            #endif
            try engine.start()
        } catch {
            fputs("Audio output could not start: \(error)\n", stderr)
            return
        }
        lock.lock()
        self.engine = engine
        engine.mainMixerNode.outputVolume = volume
        lock.unlock()
        defer {
            lock.lock()
            self.engine = nil
            lock.unlock()
            engine.stop()
        }

        let samples = UnsafeMutablePointer<Int16>.allocate(capacity: buffer.samplesPerChunk)
        defer { samples.deallocate() }
        let count = buffer.samplesPerChunk * MemoryLayout<Int16>.stride
        var heard = false
        while readExactly(fd, into: samples, count: count) {
            buffer.enqueue(samples)
            if !heard, (0..<buffer.samplesPerChunk).contains(where: { samples[$0] != 0 }) {
                fputs("Audio 127.0.0.1:\(port) playing \(header.first) Hz, \(header.second) channels\n", stderr)
                heard = true
            }
        }
    }
}

@MainActor
// AppKit can skip responder keyUp delivery while Command is held.
private final class PanelWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp, event.modifierFlags.contains(.command),
           let panel = firstResponder as? PanelView {
            panel.keyUp(with: event)
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
private func appIcon(size: CGFloat = 96) -> NSImageView {
    let icon = NSImageView(image: NSApp.applicationIconImage)
    icon.imageScaling = .scaleProportionallyUpOrDown
    icon.setAccessibilityLabel("Carryseed")
    icon.widthAnchor.constraint(equalToConstant: size).isActive = true
    icon.heightAnchor.constraint(equalToConstant: size).isActive = true
    return icon
}

@MainActor
private func column(_ views: [NSView], spacing: CGFloat = 12) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = spacing
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
}

// Status overlays leave the entire display available for touch and scroll events.
// iOS's volume as its buttons or Control Center change it, beside the volume buttons. iOS's
// own indicator is drawn with effects the CPU renderer does not have, so it does not show.
private final class VolumeIndicator: NSView {
    private let fill = CALayer()
    private let track = CALayer()
    private let icon = NSImageView()
    private var hideWork: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.82).cgColor
        layer?.cornerRadius = 17
        layer?.cornerCurve = .continuous
        track.backgroundColor = NSColor(white: 1, alpha: 0.22).cgColor
        track.cornerRadius = 4
        fill.backgroundColor = NSColor.white.cgColor
        fill.cornerRadius = 4
        layer?.addSublayer(track)
        track.addSublayer(fill)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .white
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 34),
            heightAnchor.constraint(equalToConstant: 150),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ level: Float) {
        let symbol = level == 0 ? "speaker.slash.fill" : level < 0.34 ? "speaker.wave.1.fill"
            : level < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Volume")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        setAccessibilityValue("\(Int((level * 100).rounded())) %")
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        let bar = CGRect(x: 13, y: 34, width: 8, height: bounds.height - 46)
        track.frame = bar
        fill.frame = CGRect(x: 0, y: 0, width: bar.width, height: bar.height * CGFloat(level))
        CATransaction.commit()
        isHidden = false
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; animator().alphaValue = 1 }
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self.animator().alphaValue = 0 },
                                                completionHandler: { [weak self] in
                                                    if self?.alphaValue == 0 { self?.isHidden = true }
                                                })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }
}

private final class Banner: NSView {
    let label = NSTextField(wrappingLabelWithString: "")

    init(_ text: String = "", fillsPanel: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.94).cgColor
        layer?.cornerRadius = 10
        label.textColor = .white
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.maximumNumberOfLines = 5
        label.stringValue = text
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        if !fillsPanel {
            heightAnchor.constraint(equalTo: label.heightAnchor, constant: 14).isActive = true
        }
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class SetupView: NSView {
    private struct Status: Decodable {
        let stage: String
        let firstRun: Bool?
        let done: Int64?
        let total: Int64?
    }

    private struct Device {
        let name: String
        let symbol: String
        var subtitle: String?
    }

    private let devices = [
        Device(name: "iPhone", symbol: "iphone", subtitle: "iPhone 14 · iOS 27.2.1"),
        Device(name: "iPhone Duo", symbol: "rectangle.split.2x1"),
        Device(name: "iPad", symbol: "ipad"),
        Device(name: "Apple Watch", symbol: "applewatch"),
    ]
    private enum State: Equatable {
        case ready, starting, setup(Int), unresponsive
    }
    private var start: (() -> Void)?

    private let progress = NSProgressIndicator()
    private let amount = NSTextField(labelWithString: "")
    private var state: State?
    private var polling: Task<Void, Never>?
    private var content: NSStackView?
    /// Where the ready page's top lies, from this view's top: every later page puts its seed and
    /// name there too, so they stay put as Start iOS turns the page into the progress.
    private var headerTop: CGFloat?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        progress.isIndeterminate = false
        progress.controlSize = .small
        progress.maxValue = 1
        progress.setAccessibilityLabel("Firmware download")
        amount.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        amount.textColor = .secondaryLabelColor
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }

    override func layout() {
        super.layout()
        if state == .ready, let content { headerTop = bounds.height - content.frame.maxY }
    }

    // The page before iOS is started: the devices and a Start iOS button. Carryseed does not
    // start the VM by itself; pressing it turns the page into the setup's progress.
    func showReady(_ start: @escaping () -> Void) {
        self.start = start
        polling?.cancel()
        polling = nil
        isHidden = false
        render(.ready)
    }

    @objc private func pressedStart() { start?() }

    func show(_ visible: Bool) {
        let hidden = !visible
        guard isHidden != hidden || (visible && state == .ready) else { return }
        isHidden = hidden
        polling?.cancel()
        polling = nil
        guard visible else {
            content?.removeFromSuperview()
            content = nil
            state = nil
            return
        }

        // Until Linux answers it is not known whether this is the first start: the page says
        // only that iOS is starting, and shows the setup's steps once it is (or Linux failed).
        render(GuestVM.shared.failure == nil ? .starting : .setup(-1))
        guard let url = webPanelURL?.appendingPathComponent("api/setup") else { return }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
        polling = Task { [weak self] in
            let clock = ContinuousClock()
            var lastSuccess = clock.now
            while !Task.isCancelled && self != nil {
                let next = clock.now + .seconds(1)
                let result = try? await URLSession.shared.data(for: request)
                guard !Task.isCancelled else { return }
                if let (data, response) = result, (response as? HTTPURLResponse)?.statusCode == 200,
                   let status = try? JSONDecoder().decode(Status.self, from: data) {
                    lastSuccess = clock.now
                    self?.update(status)
                } else if clock.now - lastSuccess > .seconds(45) {
                    self?.render(.unresponsive)
                } else if GuestVM.shared.failure != nil {
                    self?.render(.setup(-1))
                }
                try? await clock.sleep(until: next)
            }
        }
    }

    private func update(_ status: Status) {
        let step = ["download", "prepare", "boot"].firstIndex(of: status.stage) ?? 2
        guard step < 2 || status.firstRun == true else {
            render(.starting)
            return
        }
        render(.setup(step))
        guard step == 0 else { return }
        if let total = status.total, total > 0, let done = status.done {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .decimal
            progress.doubleValue = Double(done) / Double(total)
            amount.stringValue = "\(formatter.string(fromByteCount: done)) of \(formatter.string(fromByteCount: total))"
        } else {
            progress.doubleValue = 0
            amount.stringValue = "Checking firmware…"
        }
    }

    // One page that changes in place. Every state has the same head: the seed, the name and a
    // line under it. Before iOS is started the line says what Carryseed is, and the devices
    // and the Start iOS button follow. Once started the devices give way to the one chosen, on
    // the line, and the button to the progress: "Starting iOS…", and the setup's steps where
    // this is the first start (or Linux failed).
    private func render(_ newState: State) {
        guard state != newState else { return }
        state = newState
        if newState != .ready { SeedView.plant() }  // Start iOS: the seed sprouts
        content?.removeFromSuperview()
        let seed = SeedView(size: 128)
        let stack = column([seed], spacing: 16)
        content = stack
        addSubview(stack)
        let preferred = stack.widthAnchor.constraint(equalTo: widthAnchor, constant: -40)
        preferred.priority = .defaultHigh
        let place = newState != .ready && headerTop != nil
            ? stack.topAnchor.constraint(equalTo: topAnchor, constant: headerTop!)
            : stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            place,
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            preferred,
        ])

        func add(_ view: NSView) {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                   color: NSColor = .labelColor) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: size, weight: weight)
            label.textColor = color
            label.alignment = .center
            return label
        }

        let name = label("Carryseed", size: 30, weight: .bold)
        add(name)
        let line = label(newState == .ready ? "iOS on your Mac" : devices[0].subtitle ?? "", size: 15,
                         color: .secondaryLabelColor)
        add(line)
        stack.setCustomSpacing(18, after: seed)
        stack.setCustomSpacing(6, after: name)
        stack.setCustomSpacing(44, after: line)

        switch newState {
        case .ready:
            let devices = deviceGrid(tall: true)
            add(devices)
            stack.setCustomSpacing(28, after: devices)
            let button = NSButton(title: "Start iOS", target: self, action: #selector(pressedStart))
            button.bezelStyle = .push
            button.controlSize = .extraLarge
            button.bezelColor = .controlAccentColor
            button.font = .systemFont(ofSize: 15, weight: .semibold)
            button.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.keyEquivalent = "\r"
            add(button)
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            stack.setCustomSpacing(16, after: button)
            add(label("The first start downloads about 11 GB of iOS firmware from Apple and takes a while. "
                      + "Later starts take seconds.", size: 12, color: .secondaryLabelColor))
        case .starting:
            let row = NSStackView(views: [spinner(), label("Starting iOS…", size: 15, weight: .semibold)])
            row.spacing = 8
            stack.addArrangedSubview(row)
        case .setup, .unresponsive:
            let step: Int
            if case .setup(let current) = newState { step = current } else { step = -1 }
            let error = newState == .unresponsive ? "Linux hasn’t answered for 45 seconds. Carryseed will keep trying."
                : GuestVM.shared.failure
            let heading = NSStackView(views: [
                error == nil ? spinner() : symbol("exclamationmark.triangle.fill", size: 15, color: .systemOrange),
                label(error == nil ? "Setting up iOS…" : "Linux unavailable", size: 15, weight: .semibold),
            ])
            heading.spacing = 8
            stack.addArrangedSubview(heading)
            let steps = column([], spacing: 10)
            steps.alignment = .leading
            add(steps)
            let vm = GuestVM.shared
            let labels = ["Start Linux", "Download iOS firmware from Apple", "Prepare iOS", "First boot"]
            for (offset, text) in labels.enumerated() {
                let index = offset - 1
                let failed = index == -1 && error != nil
                let done = step > index
                let icon = symbol(done ? "checkmark.circle.fill" : "circle", size: 15,
                                  color: done ? .systemGreen : .tertiaryLabelColor)
                icon.setAccessibilityLabel(done ? "Completed" : "Pending")
                let mark: NSView = failed ? symbol("xmark.circle.fill", size: 15, color: .systemRed)
                    : step == index ? spinner() : icon
                if failed { mark.setAccessibilityLabel("Failed") }
                mark.widthAnchor.constraint(equalToConstant: 16).isActive = true
                let text = NSTextField(wrappingLabelWithString: text)
                text.font = .systemFont(ofSize: 13, weight: step == index ? .semibold : .regular)
                text.textColor = step < index ? .secondaryLabelColor : .labelColor
                let row = NSStackView(views: [mark, text])
                row.spacing = 8
                steps.addArrangedSubview(row)
                row.widthAnchor.constraint(lessThanOrEqualTo: steps.widthAnchor).isActive = true
                if index == 0 && step == 0 {
                    let details = column([progress, amount], spacing: 4)
                    details.alignment = .leading
                    details.edgeInsets.left = 24
                    steps.addArrangedSubview(details)
                    details.widthAnchor.constraint(equalTo: steps.widthAnchor).isActive = true
                    progress.widthAnchor.constraint(equalTo: details.widthAnchor, constant: -24).isActive = true
                }
            }
            if let error {
                add(label(error, size: 12, color: .secondaryLabelColor))
                stack.addArrangedSubview(NSStackView(views: [
                    NSButton(title: "Restart", target: vm, action: #selector(GuestVM.restart)),
                    NSButton(title: "Show Log", target: vm, action: #selector(GuestVM.showLog)),
                ]))
                return
            }
            add(label("The first start downloads about 11 GB and takes a while. Later starts take seconds.",
                      size: 12, color: .secondaryLabelColor))
        }
    }

    private func deviceGrid(tall: Bool = false) -> NSView {
        let heading = NSTextField(labelWithString: "Device")
        heading.font = .systemFont(ofSize: tall ? 15 : 13, weight: .semibold)
        let grid = column([heading], spacing: tall ? 12 : 8)
        grid.alignment = .leading
        for index in stride(from: 0, to: devices.count, by: 2) {
            let row = NSStackView(views: devices[index...].prefix(2).map { card($0, tall: tall) })
            row.distribution = .fillEqually
            row.spacing = tall ? 12 : 8
            grid.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        }
        return grid
    }

    private func spinner() -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.sizeToFit()
        indicator.setAccessibilityLabel("In progress")
        indicator.startAnimation(nil)
        return indicator
    }

    private func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        view.symbolConfiguration = .init(pointSize: size, weight: .regular)
        view.contentTintColor = color
        return view
    }

    private func card(_ device: Device, tall: Bool = false) -> NSView {
        let selected = device.subtitle != nil
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = tall ? 14 : 10
        box.borderWidth = selected ? 2 : 1
        box.borderColor = selected ? .controlAccentColor : .separatorColor
        box.fillColor = selected ? .controlAccentColor.withAlphaComponent(0.08) : .controlBackgroundColor
        box.toolTip = device.subtitle.map { "Selected device · \($0)" }
            ?? "\(device.name) support is coming soon."
        let image = symbol(device.symbol, size: tall ? 28 : 22, color: selected ? .controlAccentColor : .secondaryLabelColor)
        image.heightAnchor.constraint(equalToConstant: tall ? 36 : 28).isActive = true
        let name = NSTextField(labelWithString: device.name)
        name.font = .systemFont(ofSize: tall ? 14 : 12, weight: .semibold)
        name.textColor = selected ? .labelColor : .secondaryLabelColor
        let detail = NSTextField(labelWithString: device.subtitle ?? "  Coming soon  ")
        detail.font = .systemFont(ofSize: tall ? 11 : 10, weight: .medium)
        detail.textColor = .secondaryLabelColor
        if !selected {
            detail.drawsBackground = true
            detail.backgroundColor = .quaternaryLabelColor
            detail.wantsLayer = true
            detail.layer?.cornerRadius = 7
            detail.layer?.masksToBounds = true
        }
        let body = column([image, name, detail], spacing: tall ? 6 : 4)
        box.contentViewMargins = .zero
        box.titlePosition = .noTitle
        box.contentView?.addSubview(body)
        body.centerXAnchor.constraint(equalTo: box.centerXAnchor).isActive = true
        body.centerYAnchor.constraint(equalTo: box.centerYAnchor).isActive = true
        box.heightAnchor.constraint(equalToConstant: tall ? 116 : 86).isActive = true
        if selected {
            let check = symbol("checkmark.circle.fill", size: 13, color: .controlAccentColor)
            check.setAccessibilityLabel("Selected")
            check.translatesAutoresizingMaskIntoConstraints = false
            box.contentView?.addSubview(check)
            check.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: tall ? -9 : -7).isActive = true
            check.topAnchor.constraint(equalTo: box.topAnchor, constant: tall ? 9 : 7).isActive = true
        }
        return box
    }
}

private final class PanelView: NSView {
    var wake: (() -> Bool)?  // true: the click woke a screen that was off, and is spent
    private struct Gesture {
        let session: UInt64
        let pinch: Bool
        var point: CGPoint
        var second: CGPoint? = nil  // a second finger of its own, in place of the mirrored one
    }

    private let link: PanelLink
    private let screenLayer = CALayer()
    private var gesture: Gesture?
    var session: UInt64? {
        willSet { releaseKeys() }
        didSet {
            // A broken socket cannot carry the ups. Retry before accepting new input.
            if session != nil { releaseKeys() }
        }
    }
    var panelSize: CGSize = .zero
    let installStatus = Banner()
    let confirmation = Banner()
    let hud = Banner()
    let volume = VolumeIndicator()
    private let dropTarget = Banner("Drop to install", fillsPanel: true)
    private let setup = SetupView()
    var dropIPAs: (([URL]) -> Bool)?

    // Every dragged item must be an .ipa file; they install one after another.
    private func droppedFiles(_ sender: NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let ipas = urls.filter {
            $0.pathExtension.lowercased() == "ipa"
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        return ipas.count == urls.count ? ipas : []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !droppedFiles(sender).isEmpty else { return [] }
        dropTarget.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropTarget.isHidden = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropTarget.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropTarget.isHidden = true
        let files = droppedFiles(sender)
        return !files.isEmpty && dropIPAs?(files) == true
    }

    init(link: PanelLink) {
        self.link = link
        super.init(frame: .zero)
        setAccessibilityLabel("iOS display")
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.055, alpha: 1).cgColor
        layer?.addSublayer(screenLayer)
        screenLayer.contentsGravity = .resizeAspect
        screenLayer.cornerCurve = .continuous
        screenLayer.masksToBounds = true
        registerForDraggedTypes([.fileURL])
        addSubview(setup)
        hud.label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        dropTarget.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        dropTarget.layer?.borderColor = NSColor.controlAccentColor.cgColor
        dropTarget.layer?.borderWidth = 3
        dropTarget.layer?.cornerRadius = 22
        dropTarget.label.font = .systemFont(ofSize: 20, weight: .semibold)
        addSubview(volume)
        NSLayoutConstraint.activate([
            volume.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            // Beside the volume buttons, about a third of the way down the phone's side.
            NSLayoutConstraint(item: volume, attribute: .centerY, relatedBy: .equal, toItem: self,
                               attribute: .bottom, multiplier: 0.36, constant: 0),
        ])
        for banner in [hud, installStatus, confirmation, dropTarget] {
            addSubview(banner)
            banner.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
            banner.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24).isActive = true
        }
        NSLayoutConstraint.activate([
            setup.leadingAnchor.constraint(equalTo: leadingAnchor),
            setup.trailingAnchor.constraint(equalTo: trailingAnchor),
            setup.topAnchor.constraint(equalTo: topAnchor),
            setup.bottomAnchor.constraint(equalTo: bottomAnchor),
            hud.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            installStatus.topAnchor.constraint(equalTo: topAnchor, constant: 48),
            installStatus.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            confirmation.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -32),
            dropTarget.widthAnchor.constraint(equalTo: widthAnchor, constant: -24),
            dropTarget.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            dropTarget.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }

    func showSetup(_ visible: Bool) {
        if !visible && !setup.isHidden { window?.makeFirstResponder(self) }
        setup.show(visible)
    }

    // Before iOS is started: the setup page, with its Start iOS button.
    func showStart(_ start: @escaping () -> Void) { setup.showReady(start) }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = panelSize == .zero ? bounds : AVMakeRect(aspectRatio: panelSize, insideRect: bounds)
        screenLayer.frame = rect
        screenLayer.cornerRadius = min(rect.width, rect.height) * 0.12
        placeHostLayer()
        CATransaction.commit()
    }

    // gpu-host's layer (HostDisplay), over the panel's image while it has the guest's picture.
    private var hostLayer: CALayer?
    private var hostSize = CGSize.zero

    func showHost(context: UInt32, size: CGSize, live: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if context == 0 {
            hostLayer?.removeFromSuperlayer()
            hostLayer = nil
        } else {
            if hostLayer == nil || (hostLayer?.value(forKey: "contextId") as? UInt32) != context,
               let type = NSClassFromString("CALayerHost") as? CALayer.Type {
                hostLayer?.removeFromSuperlayer()
                let layer = type.init()
                layer.setValue(context, forKey: "contextId")
                layer.anchorPoint = .zero
                screenLayer.addSublayer(layer)
                hostLayer = layer
            }
            hostSize = size
            hostLayer?.isHidden = !live
            placeHostLayer()
        }
        CATransaction.commit()
    }

    private func placeHostLayer() {
        guard let hostLayer, hostSize.width > 0, hostSize.height > 0 else { return }
        // The remote layer is hostSize points (a pixel a point): scaled to the screen's rect.
        let scale = screenLayer.bounds.width / hostSize.width
        hostLayer.bounds = CGRect(origin: .zero, size: hostSize)
        hostLayer.position = .zero
        hostLayer.transform = CATransform3DMakeScale(scale, scale, 1)
    }

    func display(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        screenLayer.contents = image
        CATransaction.commit()
    }

    // HIToolbox Events.h virtual keys to USB HID Keyboard/Keypad page (0x07).
    private static let usages: [Int: UInt32] = [
        kVK_ANSI_A: 0x04, kVK_ANSI_B: 0x05, kVK_ANSI_C: 0x06, kVK_ANSI_D: 0x07,
        kVK_ANSI_E: 0x08, kVK_ANSI_F: 0x09, kVK_ANSI_G: 0x0a, kVK_ANSI_H: 0x0b,
        kVK_ANSI_I: 0x0c, kVK_ANSI_J: 0x0d, kVK_ANSI_K: 0x0e, kVK_ANSI_L: 0x0f,
        kVK_ANSI_M: 0x10, kVK_ANSI_N: 0x11, kVK_ANSI_O: 0x12, kVK_ANSI_P: 0x13,
        kVK_ANSI_Q: 0x14, kVK_ANSI_R: 0x15, kVK_ANSI_S: 0x16, kVK_ANSI_T: 0x17,
        kVK_ANSI_U: 0x18, kVK_ANSI_V: 0x19, kVK_ANSI_W: 0x1a, kVK_ANSI_X: 0x1b,
        kVK_ANSI_Y: 0x1c, kVK_ANSI_Z: 0x1d,
        kVK_ANSI_1: 0x1e, kVK_ANSI_2: 0x1f, kVK_ANSI_3: 0x20, kVK_ANSI_4: 0x21,
        kVK_ANSI_5: 0x22, kVK_ANSI_6: 0x23, kVK_ANSI_7: 0x24, kVK_ANSI_8: 0x25,
        kVK_ANSI_9: 0x26, kVK_ANSI_0: 0x27,
        kVK_Return: 0x28, kVK_Escape: 0x29, kVK_Delete: 0x2a, kVK_Tab: 0x2b,
        kVK_Space: 0x2c, kVK_ANSI_Minus: 0x2d, kVK_ANSI_Equal: 0x2e,
        kVK_ANSI_LeftBracket: 0x2f, kVK_ANSI_RightBracket: 0x30, kVK_ANSI_Backslash: 0x31,
        kVK_ANSI_Semicolon: 0x33, kVK_ANSI_Quote: 0x34, kVK_ANSI_Grave: 0x35,
        kVK_ANSI_Comma: 0x36, kVK_ANSI_Period: 0x37, kVK_ANSI_Slash: 0x38,
        kVK_CapsLock: 0x39,
        kVK_F1: 0x3a, kVK_F2: 0x3b, kVK_F3: 0x3c, kVK_F4: 0x3d,
        kVK_F5: 0x3e, kVK_F6: 0x3f, kVK_F7: 0x40, kVK_F8: 0x41,
        kVK_F9: 0x42, kVK_F10: 0x43, kVK_F11: 0x44, kVK_F12: 0x45,
        kVK_Home: 0x4a, kVK_PageUp: 0x4b, kVK_ForwardDelete: 0x4c,
        kVK_End: 0x4d, kVK_PageDown: 0x4e, kVK_RightArrow: 0x4f,
        kVK_LeftArrow: 0x50, kVK_DownArrow: 0x51, kVK_UpArrow: 0x52,
        kVK_Control: 0xe0, kVK_Shift: 0xe1, kVK_Option: 0xe2, kVK_Command: 0xe3,
        kVK_RightControl: 0xe4, kVK_RightShift: 0xe5, kVK_RightOption: 0xe6,
        kVK_RightCommand: 0xe7
    ]

    // Device-independent flags merge the two sides of each modifier.
    private static let modifierMasks: [Int: Int32] = [
        kVK_Control: NX_DEVICELCTLKEYMASK, kVK_RightControl: NX_DEVICERCTLKEYMASK,
        kVK_Shift: NX_DEVICELSHIFTKEYMASK, kVK_RightShift: NX_DEVICERSHIFTKEYMASK,
        kVK_Option: NX_DEVICELALTKEYMASK, kVK_RightOption: NX_DEVICERALTKEYMASK,
        kVK_Command: NX_DEVICELCMDKEYMASK, kVK_RightCommand: NX_DEVICERCMDKEYMASK
    ]
    private var heldKeys = Set<Int>()
    private var pendingCommands = Set<Int>()

    override var acceptsFirstResponder: Bool { true }

    private func setKey(_ code: Int, down: Bool) {
        guard let session, let usage = Self.usages[code], heldKeys.contains(code) != down else { return }
        if link.send(inputRecord(keyMagic, 7, usage, down ? 1 : 0, 0), session: session) {
            if down { heldKeys.insert(code) } else { heldKeys.remove(code) }
        }
    }

    func releaseKeys() {
        pendingCommands.removeAll()
        for code in heldKeys { setKey(code, down: false) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
        guard setup.isHidden, Self.usages[Int(event.keyCode)] != nil else { return false }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.modifierFlags.contains(.command) {
            for code in [kVK_Command, kVK_RightCommand] {
                if modifierDown(code, event) { setKey(code, down: true) }
            }
            pendingCommands.removeAll()
        }
        setKey(Int(event.keyCode), down: true)
    }

    override func keyUp(with event: NSEvent) {
        setKey(Int(event.keyCode), down: false)
    }

    @objc func menuAction(_ notification: Notification) {
        pendingCommands.removeAll()
    }

    private func modifierDown(_ code: Int, _ event: NSEvent) -> Bool {
        guard let mask = Self.modifierMasks[code] else { return false }
        return event.modifierFlags.rawValue & UInt(mask) != 0
    }

    override func flagsChanged(with event: NSEvent) {
        let code = Int(event.keyCode)
        if code == kVK_CapsLock {
            // macOS reports each toggle, while the guest expects a complete press.
            setKey(code, down: true)
            setKey(code, down: false)
            return
        }
        guard session != nil, Self.modifierMasks[code] != nil else { return }
        let down = modifierDown(code, event)
        if code == kVK_Command || code == kVK_RightCommand {
            // Defer Command until a guest key follows so menu actions stay local.
            if down {
                pendingCommands.insert(code)
                return
            }
            // A standalone Command tap was consumed by neither a menu nor a guest chord.
            if pendingCommands.remove(code) != nil { setKey(code, down: true) }
        }
        setKey(code, down: down)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Device > Two-Finger Drag: every drag is a pinch, as one that starts with Option held.
    var pinchDrags = false

    override func mouseDown(with event: NSEvent) {
        // A click on a screen that is off wakes it, as the side button does.
        if wake?() == true { return }
        guard swipe == nil, let session, let point = position(event, clamp: false) else { return }
        // Option as the event has it, or as this window's own key events left it.
        let pinch = pinchDrags || event.modifierFlags.contains(.option)
            || heldKeys.contains(kVK_Option) || heldKeys.contains(kVK_RightOption)
        let gesture = Gesture(session: session, pinch: pinch, point: point)
        if sendTouch(gesture, phase: 0) { self.gesture = gesture }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var gesture, let point = position(event, clamp: true) else { return }
        gesture.point = point
        self.gesture = sendTouch(gesture, phase: 1) ? gesture : nil
    }

    override func mouseUp(with event: NSEvent) {
        guard var gesture else { return }
        self.gesture = nil
        gesture.point = position(event, clamp: true) ?? gesture.point
        _ = sendTouch(gesture, phase: 2)
    }

    func cancelTouch() {
        if let swipe {
            self.swipe = nil
            _ = sendTouch(swipe, phase: 3)
        }
        guard let gesture else { return }
        self.gesture = nil
        _ = sendTouch(gesture, phase: 3)
    }

    // Home on a phone without a Home button: a quarter-second swipe up from the bottom edge,
    // as docker/web-panel.py's "Home Swipe". Not while the mouse holds a touch of its own.
    func homeSwipe() {
        guard gesture == nil, let session else { return }
        let steps = 15
        var gesture = Gesture(session: session, pinch: false, point: CGPoint(x: 0.5, y: 0.99))
        guard sendTouch(gesture, phase: 0) else { return }
        for step in 1...steps {
            let y = 0.99 - 0.59 * CGFloat(step) / CGFloat(steps)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250 * step / steps)) {
                guard self.session == session else { return }
                gesture.point.y = y
                _ = self.sendTouch(gesture, phase: step == steps ? 2 : 1)
            }
        }
    }

    // A swipe on a Magic Mouse or a trackpad is a finger dragged from the pointer, as on the
    // phone's glass: an iPhone app takes no scroll wheel, so Maps pans and lists scroll. The
    // fling after the lift is iOS's own, from the drag's speed, so the Mac's momentum is not
    // sent. With Option held the swipe is a pinch about the pointer instead (up spreads the
    // fingers): a Magic Mouse has no pinch of its own. A wheel's notches stay a wheel.
    private var swipe: Gesture?
    private var swipeOrigin = CGPoint.zero
    private var swipeSpread: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        guard let session else { return }
        if !event.hasPreciseScrollingDeltas || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            _ = link.send(inputRecord(wheelMagic, Float(event.scrollingDeltaY).bitPattern,
                                      Float(event.scrollingDeltaX).bitPattern, 0, 0), session: session)
            return
        }
        guard event.momentumPhase.isEmpty, gesture == nil else { return }
        if event.phase.contains(.began) {
            guard swipe == nil, let point = position(event, clamp: false) else { return }
            let pinch = event.modifierFlags.contains(.option) || heldKeys.contains(kVK_Option)
                || heldKeys.contains(kVK_RightOption)
            swipeOrigin = point
            swipeSpread = 0.08
            var touch = Gesture(session: session, pinch: pinch, point: point)
            if pinch { placePinch(&touch, about: point, spread: swipeSpread) }
            guard sendTouch(touch, phase: 0) else { return }
            swipe = touch
        }
        guard var touch = swipe, touch.session == session else { return }
        let rect = AVMakeRect(aspectRatio: panelSize, insideRect: bounds)
        guard rect.width > 0, rect.height > 0 else { return }
        // The deltas follow the Mac's scroll direction setting, so the content moves as it
        // would in a Mac app.
        let dx = event.scrollingDeltaX / rect.width, dy = event.scrollingDeltaY / rect.height
        if touch.pinch {
            // The fingers' own direction, whatever the scroll direction setting: up spreads them.
            let fingersDown = event.isDirectionInvertedFromDevice ? dy : -dy
            swipeSpread = min(0.45, max(0.02, swipeSpread - fingersDown))
            placePinch(&touch, about: swipeOrigin, spread: swipeSpread)
        } else {
            touch.point = CGPoint(x: min(1, max(0, touch.point.x + dx)), y: min(1, max(0, touch.point.y + dy)))
        }
        let ended = event.phase.contains(.ended), cancelled = event.phase.contains(.cancelled)
        let phase: UInt32 = cancelled ? 3 : ended ? 2 : 1
        if sendTouch(touch, phase: phase), phase == 1 { swipe = touch } else { swipe = nil }
    }

    // A trackpad's pinch: two fingers about the pointer, apart as the pinch scales.
    override func magnify(with event: NSEvent) {
        guard let session, gesture == nil else { return }
        if event.phase.contains(.began) {
            guard swipe == nil, let point = position(event, clamp: false) else { return }
            swipeOrigin = point
            swipeSpread = 0.1
            var touch = Gesture(session: session, pinch: true, point: point)
            placePinch(&touch, about: point, spread: swipeSpread)
            guard sendTouch(touch, phase: 0) else { return }
            swipe = touch
        }
        guard var touch = swipe, touch.pinch, touch.session == session else { return }
        swipeSpread = min(0.45, max(0.02, swipeSpread * (1 + event.magnification)))
        placePinch(&touch, about: swipeOrigin, spread: swipeSpread)
        let phase: UInt32 = event.phase.contains(.cancelled) ? 3 : event.phase.contains(.ended) ? 2 : 1
        if sendTouch(touch, phase: phase), phase == 1 { swipe = touch } else { swipe = nil }
    }

    private func placePinch(_ touch: inout Gesture, about center: CGPoint, spread: CGFloat) {
        let half = spread / 2
        touch.point = CGPoint(x: min(1, max(0, center.x - half)), y: min(1, max(0, center.y - half)))
        touch.second = CGPoint(x: min(1, max(0, center.x + half)), y: min(1, max(0, center.y + half)))
    }

    private func position(_ event: NSEvent, clamp: Bool) -> CGPoint? {
        guard panelSize.width > 0, panelSize.height > 0 else { return nil }
        let rect = AVMakeRect(aspectRatio: panelSize, insideRect: bounds)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        if !clamp && !rect.contains(point) { return nil }
        return CGPoint(x: min(1, max(0, (point.x - rect.minX) / rect.width)),
                       y: min(1, max(0, (rect.maxY - point.y) / rect.height)))
    }

    private func sendTouch(_ gesture: Gesture, phase: UInt32) -> Bool {
        // No 'IDTM' before a touch: ikernel reads that time against its own CLOCK_MONOTONIC
        // (mach_time_of(), kernel/iokit.cpp), which is the Linux VM's, not this Mac's. Without
        // one a touch happened when it arrived, and each is sent as its event comes.
        var packet = Data(capacity: gesture.pinch ? 40 : 20)
        func appendContact(_ finger: UInt32, x: CGFloat, y: CGFloat) {
            packet.append(inputRecord(touchMagic, finger, phase, Float(x).bitPattern, Float(y).bitPattern))
        }
        appendContact(1, x: gesture.point.x, y: gesture.point.y)
        if let second = gesture.second {
            appendContact(2, x: second.x, y: second.y)
        } else if gesture.pinch {
            appendContact(2, x: 1 - gesture.point.x, y: 1 - gesture.point.y)
        }
        return link.send(packet, session: gesture.session)
    }
}

@MainActor
private var webPanelURL: URL? {
    let guest = GuestVM.shared
    guard guest.running, guest.ports.count == 5 else { return nil }
    return URL(string: "http://127.0.0.1:\(guest.ports[2])")
}

// The project's pages, in Settings and the Help menu.
private let projectLinks: [(String, String)] = [
    ("Website", "https://carryseed.com/"),
    ("Report an Issue", "https://github.com/everettjf/carryseed/issues"),
    ("Telegram", "https://t.me/carryseed"),
    ("Discord", "https://discord.gg/qBrwsf8aF3"),
    ("iDroid (upstream)", "https://github.com/tiann/iDroid"),
]

private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
private let credits = "Based on iDroid. Thanks to its authors."

// GET /api/packages (docker/web-panel.py): what iOS was started with.
private struct PackagesState: Decodable {
    let sileo: Bool
    let tweaks: Bool
    let error: String?
    let safeMode: String?
}

@MainActor
private final class SettingsTabs: NSTabViewController {
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let size = tabViewItem?.viewController?.preferredContentSize else { return }
        preferredContentSize = size
        if isViewLoaded { view.window?.setContentSize(size) }
    }
}

@MainActor
private final class Settings: NSObject {
    private struct Reading: Decodable {
        let percent: Int
        let charging: Bool
        let connected: Bool
    }

    private let tabs = SettingsTabs()
    private lazy var window = NSWindow(contentViewController: tabs)
    let connection = NSTextField(labelWithString: "")
    let pinch = NSButton(checkboxWithTitle: "Two-Finger Drag", target: nil, action: nil)
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let level = NSTextField(labelWithString: "—")
    private let charging = NSButton(checkboxWithTitle: "Charging", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private var busy = false

    private let motion: MotionSensors
    private let heading = NSSlider(value: 0, minValue: 0, maxValue: 359, target: nil, action: nil)
    private let degrees = NSTextField(labelWithString: "")
    private let location: LocationSync
    private let camera = NSPopUpButton(frame: .zero, pullsDown: false)
    private let place = NSPopUpButton(frame: .zero, pullsDown: false)
    private let latitude = NSTextField(string: "")
    private let longitude = NSTextField(string: "")
    private let placeStatus = NSTextField(wrappingLabelWithString: "")
    private let customRow: NSStackView
    private let mapButton = NSButton(title: "Choose on Map…", target: nil, action: nil)

    private let vm = GuestVM.shared
    private let vmStatus = NSTextField(labelWithString: "")
    private let host = NSTextField(labelWithString: "")
    private let diskSize = NSTextField(labelWithString: "")
    private let reset = NSButton(title: "Reset iOS…", target: nil, action: nil)

    private let sileo = NSButton(checkboxWithTitle: "Sileo", target: nil, action: nil)
    private let tweaks = NSButton(checkboxWithTitle: "Tweaks", target: nil, action: nil)
    private let packagesStatus = NSTextField(wrappingLabelWithString: "")
    private let restartForPackages = NSButton(title: "Restart iOS", target: nil, action: nil)

    init(location: LocationSync, motion: MotionSensors) {
        self.motion = motion
        self.location = location
        customRow = NSStackView(views: [latitude, longitude])
        super.init()
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = .crossfade
        let path = NSTextField(wrappingLabelWithString: (vm.disk.path as NSString).abbreviatingWithTildeInPath)
        path.isSelectable = true
        path.widthAnchor.constraint(equalToConstant: 295).isActive = true
        reset.target = self
        reset.action = #selector(resetIOS)
        let reveal = NSButton(title: "Show in Finder", target: self, action: #selector(showDisk))
        let rows: [[NSView]] = [
            [NSTextField(labelWithString: "Status:"), connection],
            [NSTextField(labelWithString: "Panel host:"), host],
            [NSTextField(labelWithString: "Linux:"), vmStatus],
            [NSTextField(labelWithString: "CPUs:"), resource("vmCPU", GuestVM.defaultCPU, GuestVM.cpuRange)],
            [NSTextField(labelWithString: "Memory (MiB):"), resource("vmMemory", GuestVM.defaultMemory, GuestVM.memoryRange)],
            [NSGridCell.emptyContentView, NSTextField(labelWithString: "Changes apply on the next start.")],
            [NSTextField(labelWithString: "Data disk:"), path],
            [NSGridCell.emptyContentView, diskSize],
            [NSGridCell.emptyContentView, NSStackView(views: [reveal, reset])],
        ]
        addTab("General", symbol: "gearshape", content: grid(rows), height: 360)

        slider.isContinuous = false
        slider.target = self
        slider.action = #selector(changeLevel)
        slider.toolTip = "Set the iOS battery level"
        slider.setAccessibilityLabel("Battery level")
        slider.widthAnchor.constraint(equalToConstant: 210).isActive = true
        charging.target = self
        charging.action = #selector(changeCharging)
        charging.toolTip = "Connect iOS to external power"
        pinch.toolTip = "Mirror every drag around the center of the screen"
        level.alignment = .right
        level.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        level.widthAnchor.constraint(equalToConstant: 48).isActive = true
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.widthAnchor.constraint(equalToConstant: 270).isActive = true
        let row = NSStackView(views: [slider, level])
        row.alignment = .centerY
        heading.integerValue = UserDefaults.standard.integer(forKey: MotionSensors.headingKey)
        heading.isContinuous = true
        heading.target = self
        heading.action = #selector(changeHeading)
        heading.setAccessibilityLabel("Magnetic heading")
        heading.widthAnchor.constraint(equalToConstant: 210).isActive = true
        degrees.stringValue = "\(heading.integerValue)°"
        degrees.alignment = .right
        degrees.font = level.font
        degrees.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let headingRow = NSStackView(views: [heading, degrees])
        headingRow.alignment = .centerY
        camera.autoenablesItems = false
        camera.addItems(withTitles: ["This Mac's Camera", "Video File…", "None"])
        camera.target = self
        camera.action = #selector(changeCamera)
        let device = grid([
            [NSTextField(labelWithString: "Battery:"), row],
            [NSGridCell.emptyContentView, charging],
            [NSGridCell.emptyContentView, status],
            [NSTextField(labelWithString: "Input:"), pinch],
            [NSTextField(labelWithString: "Heading:"), headingRow],
            [NSTextField(labelWithString: "Camera:"), camera],
            [NSTextField(labelWithString: "Location:"), place],
            [NSGridCell.emptyContentView, customRow],
            [NSGridCell.emptyContentView, mapButton],
            [NSGridCell.emptyContentView, placeStatus],
        ])
        addTab("Device", symbol: "iphone", content: device, height: 446)
        mapButton.target = self
        mapButton.action = #selector(openMap)
        mapButton.image = NSImage(systemSymbolName: "map", accessibilityDescription: nil)
        mapButton.imagePosition = .imageLeading
        mapButton.toolTip = "Pick the place on Apple's map"

        place.addItems(withTitles: ["None", "This Mac's Location", "Custom"])
        place.target = self
        place.action = #selector(changePlace)
        place.toolTip = "Where iOS's apps find themselves"
        for (field, name) in [(latitude, "Latitude"), (longitude, "Longitude")] {
            field.placeholderString = name
            field.setAccessibilityLabel(name)
            field.widthAnchor.constraint(equalToConstant: 120).isActive = true
            field.target = self
            field.action = #selector(changeCustom)
            (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        }
        placeStatus.textColor = .secondaryLabelColor
        placeStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        placeStatus.widthAnchor.constraint(equalToConstant: 270).isActive = true
        refreshLocation()

        sileo.target = self
        sileo.action = #selector(changeSileo)
        sileo.toolTip = "The Sileo package manager and the Procursus packages, in /var/jb"
        tweaks.target = self
        tweaks.action = #selector(changeTweaks)
        tweaks.toolTip = "Load the installed tweaks into SpringBoard and apps"
        restartForPackages.target = self
        restartForPackages.action = #selector(restartPackages)
        let notes = [
            "Sileo installs packages for rootless iOS from the Procursus, Chariz and Havoc repositories. The first start with it on downloads the Procursus bootstrap and Sileo (about 24 MB) from their projects.",
            "Tweaks are other people's code, loaded into SpringBoard and apps. If SpringBoard keeps crashing with them, iOS starts without them until the next restart.",
            "Turning either off keeps the installed packages. Changes apply when iOS restarts.",
        ].map { text -> NSTextField in
            let note = NSTextField(wrappingLabelWithString: text)
            note.textColor = .secondaryLabelColor
            note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            note.widthAnchor.constraint(equalToConstant: 300).isActive = true
            return note
        }
        packagesStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        packagesStatus.widthAnchor.constraint(equalToConstant: 300).isActive = true
        addTab("Packages", symbol: "shippingbox", content: grid([
            [NSTextField(labelWithString: "Packages:"), sileo],
            [NSGridCell.emptyContentView, notes[0]],
            [NSTextField(labelWithString: "Injection:"), tweaks],
            [NSGridCell.emptyContentView, notes[1]],
            [NSGridCell.emptyContentView, notes[2]],
            [NSGridCell.emptyContentView, packagesStatus],
            [NSGridCell.emptyContentView, restartForPackages],
        ]), height: 400)
        refreshPackages()

        let name = NSTextField(labelWithString: "Carryseed")
        name.font = .systemFont(ofSize: 22, weight: .bold)
        let version = NSTextField(labelWithString: appVersion.map { "Version \($0)" } ?? "")
        version.textColor = .secondaryLabelColor
        let links = projectLinks.map { title, url in
            let button = NSButton(title: title, target: self, action: #selector(openLink(_:)))
            button.isBordered = false
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: 13),
            ])
            button.toolTip = url
            button.setAccessibilityLabel(title)
            return button
        }
        let about = column([appIcon(), name, version, NSTextField(labelWithString: credits),
                            NSStackView(views: Array(links.prefix(2))),
                            NSStackView(views: Array(links.dropFirst(2)))], spacing: 8)
        addTab("About", symbol: "info.circle", content: about, height: 290)
        tabs.selectedTabViewItemIndex = 0
        tabs.preferredContentSize = tabs.tabViewItems[0].viewController?.preferredContentSize ?? .zero
        window.styleMask = [.titled, .closable]
        window.setContentSize(tabs.preferredContentSize)
        window.title = "Carryseed Settings"
        window.isReleasedWhenClosed = false
        window.center()
    }

    private func grid(_ rows: [[NSView]]) -> NSGridView {
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.yPlacement = .center
        return grid
    }

    private func addTab(_ title: String, symbol: String, content: NSView, height: CGFloat) {
        let controller = NSViewController()
        let size = CGSize(width: 420, height: height)
        controller.view = NSView(frame: CGRect(origin: .zero, size: size))
        controller.preferredContentSize = size
        controller.view.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: controller.view.centerXAnchor),
            content.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 20),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: controller.view.leadingAnchor, constant: 20),
        ])
        controller.title = title  // the window shows the selected tab's name, as System Settings does
        let item = NSTabViewItem(viewController: controller)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        tabs.addTabViewItem(item)
    }

    private func resource(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) -> NSTextField {
        let field = NSTextField(string: String(GuestVM.setting(key, fallback, range)))
        field.identifier = .init(key)
        field.widthAnchor.constraint(equalToConstant: 90).isActive = true
        field.target = self
        field.action = #selector(changeResource)
        (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        return field
    }

    @objc private func changeResource(_ sender: NSTextField) {
        guard let key = sender.identifier?.rawValue else { return }
        let cpu = key == "vmCPU"
        UserDefaults.standard.set(sender.integerValue, forKey: key)
        let value = GuestVM.setting(key, cpu ? GuestVM.defaultCPU : GuestVM.defaultMemory,
                                    cpu ? GuestVM.cpuRange : GuestVM.memoryRange)
        sender.integerValue = value
    }

    @objc private func showDisk() {
        NSWorkspace.shared.activateFileViewerSelecting([vm.disk])
    }

    @objc private func resetIOS() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Permanently delete all iOS data?"
        alert.informativeText = "Carryseed will stop Linux, delete data.img including all apps, files and settings, then restart and download iOS again. This cannot be undone."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete All iOS Data").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        vm.stop { [vm] stopped in if stopped { vm.start(reset: true) } }
    }

    private func refreshCamera() {
        camera.item(at: 0)?.isEnabled = CameraLink.available
        let source = CameraLink.source
        camera.selectItem(at: CameraLink.Source.allCases.firstIndex(of: source)!)
        camera.toolTip = source == .video ? UserDefaults.standard.string(forKey: "CameraVideoPath") : nil
    }

    @objc private func changeCamera() {
        defer { refreshCamera() }
        let source = CameraLink.Source.allCases[camera.indexOfSelectedItem]
        var movie: URL?
        if source == .video {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.movie]
            panel.prompt = "Choose"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            movie = url
        }
        CameraLink.shared.choose(source, movie: movie)
    }

    func refreshLocation() {
        let modes: [LocationSync.Mode] = [.none, .mac, .custom]
        place.selectItem(at: modes.firstIndex(of: location.mode) ?? 1)
        let custom = location.mode == .custom
        customRow.isHidden = !custom
        if let c = location.custom, latitude.currentEditor() == nil, longitude.currentEditor() == nil {
            latitude.stringValue = String(format: "%.6f", c.latitude)
            longitude.stringValue = String(format: "%.6f", c.longitude)
        }
        placeStatus.stringValue = location.summary
    }

    @objc private func changePlace(_ sender: NSPopUpButton) {
        let modes: [LocationSync.Mode] = [.none, .mac, .custom]
        let mode = modes[max(0, min(2, sender.indexOfSelectedItem))]
        if mode == .custom, location.custom == nil {
            // No place yet: pick one on the map (the choice stays as it was until then).
            refreshLocation()
            MapPicker.open(location)
            return
        }
        location.use(mode)
    }

    @objc private func openMap() {
        MapPicker.open(location)
    }

    @objc private func changeCustom(_ sender: NSTextField) {
        guard let lat = Double(latitude.stringValue.trimmingCharacters(in: .whitespaces)),
              let lon = Double(longitude.stringValue.trimmingCharacters(in: .whitespaces)) else { return }
        let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        guard CLLocationCoordinate2DIsValid(coordinate) else {
            placeStatus.stringValue = "Latitude is -90 to 90, longitude -180 to 180."
            return
        }
        location.use(.custom, coordinate: coordinate)
    }

    func refreshVM() {
        host.stringValue = vm.ports.first.map { "127.0.0.1:\($0)" } ?? "—"
        vmStatus.stringValue = "\(vm.state) · \(vm.cpu) CPUs · \(vm.memory) MiB"
        var info = stat()
        let exists = stat(vm.disk.path, &info) == 0
        diskSize.stringValue = exists ? ByteCountFormatter.string(fromByteCount: info.st_blocks * 512,
                                                                   countStyle: .file) + " on disk" : "Not created"
        reset.isEnabled = exists && vm.state != "Stopping"
    }

    // What the switches say, and what iOS was started with (GET /api/packages).
    func refreshPackages() {
        let defaults = UserDefaults.standard
        sileo.state = defaults.bool(forKey: GuestVM.sileoKey) ? .on : .off
        tweaks.state = sileo.state == .on && defaults.bool(forKey: GuestVM.tweaksKey) ? .on : .off
        tweaks.isEnabled = sileo.state == .on
        restartForPackages.isHidden = true
        packagesStatus.textColor = .secondaryLabelColor
        packagesStatus.stringValue = ""
        guard let base = webPanelURL else { return }
        let request = URLRequest(url: base.appendingPathComponent("api/packages"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        Task {
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let state = try? JSONDecoder().decode(PackagesState.self, from: data) else { return }
            let wanted = (sileo.state == .on, tweaks.state == .on)
            if let error = state.error {
                packagesStatus.textColor = .systemRed
                packagesStatus.stringValue = "Sileo could not be set up: \(error)"
            } else if state.safeMode != nil {
                packagesStatus.textColor = .systemOrange
                packagesStatus.stringValue = "Safe mode: SpringBoard is running without tweaks."
            } else if (state.sileo, state.tweaks) != wanted {
                packagesStatus.stringValue = "iOS is running with the previous choice; restart iOS to apply this one."
                restartForPackages.isHidden = false
            } else if state.sileo {
                packagesStatus.stringValue = state.tweaks ? "Sileo is on, with tweaks." : "Sileo is on."
            }
        }
    }

    @objc private func changeSileo() {
        if sileo.state == .on {
            let alert = NSAlert()
            alert.messageText = "Turn on Sileo?"
            alert.informativeText = "The next start of iOS downloads the Procursus bootstrap and Sileo from their projects and installs them in /var/jb. Packages from Sileo's repositories are not Carryseed's and run with the rights their installers give them."
            alert.addButton(withTitle: "Turn On")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { sileo.state = .off; return }
        }
        UserDefaults.standard.set(sileo.state == .on, forKey: GuestVM.sileoKey)
        if sileo.state == .off { UserDefaults.standard.set(false, forKey: GuestVM.tweaksKey) }
        refreshPackages()
        offerRestart()
    }

    @objc private func changeTweaks() {
        if tweaks.state == .on {
            let alert = NSAlert()
            alert.messageText = "Load tweaks into SpringBoard and apps?"
            alert.informativeText = "Tweaks change how iOS and its apps behave, and a broken one can crash them. If SpringBoard crashes twice in a minute, iOS goes on without tweaks until it restarts, and Carryseed says which one it suspects."
            alert.addButton(withTitle: "Load Tweaks")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { tweaks.state = .off; return }
        }
        UserDefaults.standard.set(tweaks.state == .on, forKey: GuestVM.tweaksKey)
        refreshPackages()
        offerRestart()
    }

    private func offerRestart() {
        if vm.active { restartForPackages.isHidden = false }
    }

    @objc private func restartPackages() {
        restartForPackages.isHidden = true
        vm.restart()
    }

    func show() {
        refreshCamera()
        refreshVM()
        refreshPackages()
        window.makeKeyAndOrderFront(nil)
        request()
    }

    @objc private func openLink(_ sender: NSButton) {
        if let url = URL(string: sender.toolTip ?? "") { NSWorkspace.shared.open(url) }
    }

    @objc private func changeHeading() {
        let value = Int(heading.doubleValue.rounded())
        degrees.stringValue = "\(value)°"
        UserDefaults.standard.set(value, forKey: MotionSensors.headingKey)
        motion.setAttitude(heading: value)
    }

    @objc private func changeLevel() {
        let percent = Int(slider.doubleValue.rounded())
        level.stringValue = "\(percent)%"
        request(["percent": percent])
    }

    @objc private func changeCharging() {
        request(["charging": charging.state == .on])
    }

    private func request(_ changes: [String: Any]? = nil) {
        guard !busy else { return }
        slider.isEnabled = false
        charging.isEnabled = false
        guard let base = webPanelURL else {
            status.stringValue = "Battery controls are available once Linux starts."
            return
        }
        let host = base.absoluteString
        var request = URLRequest(url: base.appendingPathComponent("api/battery"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        if let changes {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: changes)
        }
        busy = true
        status.stringValue = changes == nil ? "Connecting to \(host)…" : "Saving…"
        Task {
            defer { busy = false }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let reading = try? JSONDecoder().decode(Reading.self, from: data) else {
                    status.stringValue = "Web panel at \(host) could not process the battery request."
                    return
                }
                slider.integerValue = reading.percent
                level.stringValue = "\(reading.percent)%"
                charging.state = reading.charging ? .on : .off
                slider.isEnabled = true
                charging.isEnabled = true
                status.stringValue = reading.connected ? "Connected to \(host)"
                    : "Connected to \(host) — waiting for the guest battery link."
            } catch {
                status.stringValue = "Web panel not reachable. Battery control needs the web panel at \(host)."
            }
        }
    }
}

// Tells the container the Mac's time zone (POST /api/timezone), so iOS's clock is the Mac's:
// at launch, again when the Mac's zone changes, and every 10 s until the web panel answers
// (the container may start after the app). The container keeps it for the next boot.
// Looks for a newer release on GitHub: at launch (at most once a day, quietly) and from the
// app menu's Check for Updates… (always, with an answer either way). A newer version offers its
// release page; Homebrew users update with `brew upgrade --cask carryseed`.
@MainActor
private final class UpdateChecker {
    private struct Release: Decodable {
        let tagName: String
        let htmlURL: String
        let draft: Bool
        let prerelease: Bool
        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name", htmlURL = "html_url", draft, prerelease
        }
    }

    private let latestURL = URL(string: "https://api.github.com/repos/everettjf/carryseed/releases/latest")!
    private let lastCheckKey = "UpdateLastCheck"
    private let skippedKey = "UpdateSkippedVersion"
    private var checking = false

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Numeric comparison of dotted versions, ignoring a leading "v": 0.10.0 > 0.9.1.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let trimmed = v.hasPrefix("v") ? String(v.dropFirst()) : v
            return trimmed.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    func checkAtLaunch() {
        let defaults = UserDefaults.standard
        if let last = defaults.object(forKey: lastCheckKey) as? Date, Date().timeIntervalSince(last) < 86_400 {
            return
        }
        check(userInitiated: false)
    }

    func check(userInitiated: Bool) {
        guard !checking else { return }
        checking = true
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Carryseed/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let release = (response as? HTTPURLResponse)?.statusCode == 200
                ? data.flatMap { try? JSONDecoder().decode(Release.self, from: $0) } : nil
            DispatchQueue.main.async { self.finish(release, userInitiated: userInitiated) }
        }.resume()
    }

    private func finish(_ release: Release?, userInitiated: Bool) {
        checking = false
        let defaults = UserDefaults.standard
        guard let release, !release.draft, !release.prerelease else {
            if userInitiated { inform("Couldn’t check for updates",
                                      "GitHub could not be reached. Try again later.") }
            return
        }
        defaults.set(Date(), forKey: lastCheckKey)
        let version = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        let current = Self.currentVersion
        guard Self.isNewer(version, than: current) else {
            if userInitiated { inform("Carryseed is up to date",
                                      "Version \(current) is the newest version available.") }
            return
        }
        if !userInitiated, defaults.string(forKey: skippedKey) == version { return }

        let alert = NSAlert()
        alert.messageText = "Carryseed \(version) is available"
        alert.informativeText = "You have version \(current). Download the new version from its release page, "
            + "or if you installed with Homebrew, run:\n\nbrew upgrade --cask carryseed"
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Later")
        if !userInitiated { alert.addButton(withTitle: "Skip This Version") }
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let url = URL(string: release.htmlURL) { NSWorkspace.shared.open(url) }
        case .alertThirdButtonReturn:
            defaults.set(version, forKey: skippedKey)
        default:
            break
        }
    }

    private func inform(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.icon = NSApp.applicationIconImage
        alert.runModal()
    }
}

@MainActor
private final class TimeZoneSync {
    private var sent: String?
    private var retry: Timer?

    func start() {
        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.send() }
        }
        send()
    }

    func resend() {
        sent = nil
        send()
    }

    private func send() {
        retry?.invalidate()
        retry = nil
        NSTimeZone.resetSystemTimeZone()
        let zone = TimeZone.current.identifier
        guard zone != sent, let base = webPanelURL else { return }
        var request = URLRequest(url: base.appendingPathComponent("api/timezone"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["zone": zone])
        Task {
            let status = (try? await URLSession.shared.data(for: request))
                .flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
            if status == 200 {
                sent = zone
            } else if status == 400 {
                FileHandle.standardError.write(Data("time zone \(zone): not in iOS's zone data\n".utf8))
                sent = zone
            } else {
                retry = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { _ in
                    MainActor.assumeIsolated { self.send() }
                }
            }
        }
    }
}

// Gives iOS a position (POST /api/location): this Mac's, from Core Location (macOS asks the
// user once), a fixed one the user types, or none. iOS has no GPS here; the container hands
// the position to locationd as a simulated location and gives it again after each boot.
// Sent when it moves 20 m or more, when the choice changes, and every 10 s until the web panel
// answers (the container may start after the app).
@MainActor
final class LocationSync: NSObject, CLLocationManagerDelegate {
    enum Mode: String { case mac, custom, none }

    private let defaults = UserDefaults.standard
    private let manager = CLLocationManager()
    private var sent: [String: Any]?
    private var latest: CLLocation?
    private var retry: Timer?
    private var started = false
    var changed: (() -> Void)?

    private(set) var mode: Mode {
        get { Mode(rawValue: defaults.string(forKey: "LocationMode") ?? "") ?? .mac }
        set { defaults.set(newValue.rawValue, forKey: "LocationMode") }
    }

    var custom: CLLocationCoordinate2D? {
        let pair = (defaults.array(forKey: "LocationCustom") ?? []).compactMap {
            ($0 as? NSNumber)?.doubleValue ?? ($0 as? String).flatMap(Double.init)
        }
        guard pair.count == 2 else { return nil }
        let coordinate = CLLocationCoordinate2D(latitude: pair[0], longitude: pair[1])
        return CLLocationCoordinate2DIsValid(coordinate) ? coordinate : nil
    }

    var macCoordinate: CLLocationCoordinate2D? { latest?.coordinate }

    var denied: Bool {
        let status = manager.authorizationStatus
        return status == .denied || status == .restricted
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 20
    }

    func start() {
        started = true
        apply()
    }

    func resend() {
        sent = nil
        send()
    }

    func use(_ newMode: Mode, coordinate: CLLocationCoordinate2D? = nil) {
        if let coordinate { defaults.set([coordinate.latitude, coordinate.longitude], forKey: "LocationCustom") }
        mode = newMode
        apply()
    }

    private func apply() {
        guard started else { return }
        if mode == .mac {
            manager.requestWhenInUseAuthorization()
            manager.startUpdatingLocation()
        } else {
            manager.stopUpdatingLocation()
        }
        send()
        changed?()
    }

    private var body: [String: Any]? {
        switch mode {
        case .none:
            return ["off": true]
        case .custom:
            guard let c = custom else { return ["off": true] }
            return ["latitude": c.latitude, "longitude": c.longitude, "accuracy": 5.0]
        case .mac:
            guard let l = latest, l.horizontalAccuracy > 0 else { return nil }
            return ["latitude": l.coordinate.latitude, "longitude": l.coordinate.longitude,
                    "accuracy": min(l.horizontalAccuracy, 99_999)]
        }
    }

    private func same(_ a: [String: Any]?, _ b: [String: Any]) -> Bool {
        guard let a else { return false }
        if (a["off"] as? Bool) == true || (b["off"] as? Bool) == true {
            return (a["off"] as? Bool) == (b["off"] as? Bool)
        }
        let la = CLLocation(latitude: a["latitude"] as? Double ?? 0, longitude: a["longitude"] as? Double ?? 0)
        let lb = CLLocation(latitude: b["latitude"] as? Double ?? 0, longitude: b["longitude"] as? Double ?? 0)
        return la.distance(from: lb) < 20
    }

    private func send() {
        retry?.invalidate()
        retry = nil
        guard let body, !same(sent, body), let base = webPanelURL else { return }
        var request = URLRequest(url: base.appendingPathComponent("api/location"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        Task {
            let status = (try? await URLSession.shared.data(for: request))
                .flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
            if status == 200 || status == 400 {
                sent = body
            } else {
                retry = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { _ in
                    MainActor.assumeIsolated { self.send() }
                }
            }
        }
    }

    // One line for Settings: what iOS is given now.
    var summary: String {
        switch mode {
        case .none:
            return "iOS gets no position."
        case .custom:
            guard let c = custom else { return "Enter a latitude and longitude." }
            return String(format: "iOS is at %.5f, %.5f.", c.latitude, c.longitude)
        case .mac:
            if denied { return "Not allowed: turn on Carryseed in System Settings > Privacy & Security > Location Services." }
            if !CLLocationManager.locationServicesEnabled() { return "Location Services are off on this Mac." }
            guard let l = latest else { return "Waiting for this Mac's location…" }
            return String(format: "iOS is at %.5f, %.5f (±%.0f m), this Mac's location.",
                          l.coordinate.latitude, l.coordinate.longitude, l.horizontalAccuracy)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        MainActor.assumeIsolated {
            latest = last
            if mode == .mac { send() }
            changed?()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            if mode == .mac, started { manager.startUpdatingLocation() }
            changed?()
        }
    }
}

@MainActor
private final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    private let timeZone = TimeZoneSync()
    private let location = LocationSync()
    private var locationItems: [LocationSync.Mode: NSMenuItem] = [:]
    private let updates = UpdateChecker()
    private let panel: PanelLink
    private let vm = GuestVM.shared
    private var audio: AudioLink?
    private let view: PanelView
    private let window: NSWindow
    private var timer: Timer?
    private var refreshHz: UInt32 = 0
    private var latestImage: CGImage?
    private var visible = false
    private var wasDark = false
    private var presented = 0
    private var fps = 0
    private var fpsStart = ProcessInfo.processInfo.systemUptime
    private var buttonsDown: [Int: UInt64] = [:]
    private var queuedPresses: [Int: Int] = [:]
    private var installing = false
    private var installQueue: [URL] = []
    private var installBatch = 0  // how many the current run of installs has taken, for "2 of 3"
    private var installFailures: [String] = []
    private let appsMenu = NSMenu(title: "Apps")
    private var installedApps: [InstalledApp] = []
    private var hideStatus: Task<Void, Never>?
    private var hideConfirmation: Task<Void, Never>?
    private var connection = "Paused"
    private var showHUD = false
    private var pinchItem: NSMenuItem?
    private var settings: Settings?
    private var safeModeWatch: Task<Void, Never>?
    private let hostDisplay = HostDisplay()
    private var started = false
    // `1`: start iOS at launch, as before 0.2.6, for scripts that drive the app.
    private let autoStart = ProcessInfo.processInfo.environment["CARRYSEED_AUTOSTART"] == "1"
    private let keepConnected = ["CARRYSEED_KEEP_CONNECTED", "PIPSILL_KEEP_CONNECTED"]  // the latter: the name before 0.2
        .contains { ProcessInfo.processInfo.environment[$0] == "1" }

    override init() {
        let panel = PanelLink()
        self.panel = panel
        view = PanelView(link: panel)
        hostDisplay.changed = { [weak view] context, size, live in
            view?.showHost(context: context, size: size, live: live)
        }
        hostDisplay.start()
        let initialSize = CGSize(width: 320, height: 320 * 2532.0 / 1170)
        window = PanelWindow(contentRect: CGRect(origin: .zero, size: initialSize),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        view.dropIPAs = { [weak self] files in
            self?.install(files)
            return self != nil
        }
        window.contentView = view
        window.delegate = self
        window.title = "Carryseed"
        window.collectionBehavior.insert(.fullScreenPrimary)
        // A phone-shaped window is narrow: the title gives its room to the device buttons.
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        let toolbar = NSToolbar(identifier: "Device")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.sizeMode = .small
        window.toolbar = toolbar
        window.contentAspectRatio = initialSize
        window.contentMinSize = CGSize(width: 300, height: 300 * initialSize.height / initialSize.width)
        if !window.setFrameUsingName("CarryseedMain") {
            resizeWindow(width: 390)
            window.center()
        }
        window.setFrameAutosaveName("CarryseedMain")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        view.wake = { [weak self] in
            guard let self, self.wasDark, self.view.session != nil else { return false }
            self.press(0x30)
            return true
        }
        updateVisibility()
        scheduleDisplay(hz: 0)
        vm.changed = { [weak self] in self?.vmChanged() }
        if autoStart { startVM() } else if !started { view.showStart { [weak self] in self?.startVM() } }
        updates.checkAtLaunch()
    }

    // iOS starts when asked: the Start iOS button, or an app to install.
    private func startVM() {
        guard !started else { return }
        started = true
        vm.start()
        present()
    }

    private func connect(panelPort: UInt16, audioPort: UInt16, volumePort: UInt16, cameraPort: UInt16) {
        if audio == nil {
            panel.port = panelPort
            audio = AudioLink(port: audioPort, volumePort: volumePort)
            audio?.changed = { [weak self] level in
                DispatchQueue.main.async { self?.view.volume.show(level) }
            }
            audio?.start()
            CameraLink.shared.start(port: cameraPort)
            timeZone.start()
            location.start()
        } else {
            timeZone.resend()
            location.resend()
        }
        panel.setVisible(visible)
    }

    private func vmChanged() {
        if vm.active && !started { started = true }  // started some other way, as by Reset iOS
        view.showSetup(false)
        if vm.running, vm.ports.count == 5 {
            connect(panelPort: vm.ports[0], audioPort: vm.ports[1], volumePort: vm.ports[3],
                    cameraPort: vm.ports[4])
        } else {
            panel.setVisible(false)
        }
        settings?.refreshVM()
        settings?.refreshPackages()
        watchSafeMode()
        present()
    }

    // With tweaks on, a notice when ikernel has started SpringBoard without them (safe mode,
    // /private/var/idroid/safe-mode.txt), once a start of iOS.
    private func watchSafeMode() {
        guard vm.running, GuestVM.packages == "sileo,tweaks" else {
            safeModeWatch?.cancel()
            safeModeWatch = nil
            return
        }
        guard safeModeWatch == nil else { return }
        safeModeWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let base = webPanelURL else { continue }
                let request = URLRequest(url: base.appendingPathComponent("api/packages"),
                                         cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
                guard let (data, _) = try? await URLSession.shared.data(for: request),
                      let state = try? JSONDecoder().decode(PackagesState.self, from: data),
                      let report = state.safeMode, !Task.isCancelled else { continue }
                self?.showSafeMode(report)
                return
            }
        }
    }

    private func showSafeMode(_ report: String) {
        var fields: [String: String] = [:]
        for line in report.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        let culprit = fields["culprit"].flatMap { $0 == "unknown" ? nil : $0 }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "SpringBoard is running without tweaks"
        var text = "SpringBoard crashed \(fields["crashes"] ?? "2") times with tweaks loaded, so iOS went on without them."
        if let culprit {
            text += fields["exact"] == "1" ? " The crash was in \(culprit)." : " The likeliest cause is \(culprit)."
        }
        text += " Remove or update the tweak in Sileo, then restart iOS to load tweaks again."
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Restart iOS")
        // A sheet, not a modal alert: it comes while iOS runs, and a modal one would hold up the
        // main thread and with it the links to the VM until it is closed.
        alert.beginSheetModal(for: window) { [vm] response in
            if response == .alertSecondButtonReturn { vm.restart() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard vm.active else { return .terminateNow }
        view.releaseKeys()
        vm.stop { stopped in sender.reply(toApplicationShouldTerminate: stopped) }
        return .terminateLater
    }

    @objc private func checkForUpdates() { updates.check(userInitiated: true) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }
    func windowDidBecomeKey(_ notification: Notification) { window.makeFirstResponder(view) }
    func windowDidResignKey(_ notification: Notification) {
        view.releaseKeys()
        view.cancelTouch()
    }

    func applicationWillTerminate(_ notification: Notification) { view.releaseKeys() }

    func windowWillClose(_ notification: Notification) {
        view.cancelTouch()
        view.releaseKeys()
        panel.setVisible(false)
        timer?.invalidate()
    }

    private func updateVisibility() {
        // CARRYSEED_KEEP_CONNECTED=1: stay on the panel link while covered by other windows too
        // (for a screen recorder, or a tool that drives the window in the background).
        let value = window.isVisible && !window.isMiniaturized
            && (keepConnected || window.occlusionState.contains(.visible))
        guard value != visible else { return }
        if !value {
            view.releaseKeys()
            view.cancelTouch()
        }
        visible = value
        panel.setVisible(value && audio != nil && vm.running)
        hostDisplay.setShowing(value)
        present()
    }

    private func scheduleDisplay(hz: UInt32) {
        refreshHz = hz
        timer?.invalidate()
        let rate = hz == 0 ? 60 : min(hz, 240)
        let timer = Timer(timeInterval: 1 / Double(rate), target: self,
                          selector: #selector(present), userInfo: nil, repeats: true)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func present() {
        let snapshot = panel.takeSnapshot()
        let now = ProcessInfo.processInfo.systemUptime
        if view.session != snapshot.session {
            view.cancelTouch()
            view.session = snapshot.session
            latestImage = nil
            presented = 0
            fps = 0
            fpsStart = now
            view.display(nil)
        }

        if let image = snapshot.image {
            let size = CGSize(width: image.width, height: image.height)
            if size != view.panelSize {
                view.panelSize = size
                view.needsLayout = true
                window.contentAspectRatio = size
                window.contentMinSize = CGSize(width: 300, height: 300 * size.height / size.width)
                resizeWindow(width: view.bounds.width)
            }
            latestImage = image
        }

        if !snapshot.powered && !wasDark {
            view.display(nil)
        } else if snapshot.powered, let latestImage, snapshot.image != nil || wasDark {
            view.display(latestImage)
            presented += 1
        }
        wasDark = !snapshot.powered

        if now - fpsStart >= 1 {
            fps = Int((Double(presented) / (now - fpsStart)).rounded())
            presented = 0
            fpsStart = now
        }
        let state = !started ? "Not started" : !visible ? "Paused" : snapshot.session == nil ? "Waiting for the Carryseed service…"
            : latestImage == nil ? "Starting iOS…" : "Connected"
        if connection != state {
            connection = state
            settings?.connection.stringValue = state
        }
        if started { view.showSetup(latestImage == nil && visible) }  // before: the page with Start iOS
        if showHUD, let image = latestImage {
            let text = "\(image.width) × \(image.height)   \(fps) fps"
            if view.hud.label.stringValue != text { view.hud.label.stringValue = text }
        }
        let hideHUD = !showHUD || latestImage == nil || wasDark
        if view.hud.isHidden != hideHUD { view.hud.isHidden = hideHUD }
        if snapshot.refreshHz != refreshHz { scheduleDisplay(hz: snapshot.refreshHz) }
    }

    private func resizeWindow(width: CGFloat) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let screen = window.screen ?? NSScreen.main
        let available = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 800)
        let ratio = window.contentAspectRatio
        let chrome = window.frameRect(forContentRect: .zero).height
        let limit = (available.height - chrome) * ratio.width / ratio.height
        let w = max(window.contentMinSize.width, min(width, limit, available.width))
        let size = CGSize(width: w, height: w * ratio.height / ratio.width)
        window.setContentSize(size)
        window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: true)
    }

    @objc private func zoomDisplay(_ sender: NSMenuItem) {
        let actual = view.panelSize == .zero ? 390 : view.panelSize.width / 3
        resizeWindow(width: sender.tag == 0 ? actual : view.bounds.width * (sender.tag > 0 ? 1.1 : 1/1.1))
    }

    @objc private func toggleHUD(_ sender: NSMenuItem) {
        showHUD.toggle()
        sender.state = showHUD ? .on : .off
    }

    private func confirm(_ message: String) {
        hideConfirmation?.cancel()
        view.confirmation.label.stringValue = message
        view.confirmation.isHidden = false
        hideConfirmation = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { view.confirmation.isHidden = true }
        }
    }

    @objc private func screenshot() {
        guard let image = latestImage, !wasDark else {
            confirm("No frame available")
            return
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss.SSS"
        let name = "Carryseed Screenshot \(date.string(from: Date())).png"
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    let desktop = try FileManager.default.url(for: .desktopDirectory, in: .userDomainMask,
                                                              appropriateFor: nil, create: false)
                    guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                    else { throw CocoaError(.fileWriteUnknown) }
                    try png.write(to: desktop.appendingPathComponent(name), options: .withoutOverwriting)
                }.value
                confirm("Screenshot saved to Desktop")
            } catch {
                confirm("Couldn’t save screenshot. \(error.localizedDescription)")
            }
        }
    }

    private struct InstallJob: Decodable {
        let entry: String
        let app: String
    }

    private struct Receipt: Decodable {
        let state: String
        let detail: String?
        let done: Bool?
    }

    @objc private func chooseApp() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [UTType(filenameExtension: "ipa")!]
        picker.allowsMultipleSelection = true
        picker.message = "Choose unencrypted .ipa files to install in iOS"
        // Its own window: a sheet on the narrow phone-shaped window would not fit.
        picker.begin { [weak self] response in
            if response == .OK {
                self?.install(picker.urls.filter { $0.pathExtension.lowercased() == "ipa" })
            }
        }
    }

    // Finder's Open With, a double-click once the .ipa type is ours, or `open -a Carryseed X.ipa`.
    func application(_ application: NSApplication, open urls: [URL]) {
        install(urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "ipa" })
    }

    private func showInstall(_ message: String) {
        guard view.installStatus.isHidden || view.installStatus.label.stringValue != message else { return }
        fputs("Install: \(message)\n", stderr)
        view.installStatus.label.stringValue = message
        view.installStatus.isHidden = false
    }

    // Files join a queue and install one at a time, in order; a failure does not stop the rest.
    private func install(_ files: [URL]) {
        let new = files.filter { file in !installQueue.contains(file) }
        guard !new.isEmpty else { return }
        installQueue += new
        guard !installing else {
            showInstall(installStatusText ?? "Queued \(new.count) more")
            return
        }
        installing = true
        installBatch = 0
        installFailures = []
        hideStatus?.cancel()
        Task {
            while !installQueue.isEmpty {
                let file = installQueue.removeFirst()
                installBatch += 1
                if let failure = await installOne(file) { installFailures.append(failure) }
            }
            if installBatch > 1 {
                showInstall(installFailures.isEmpty
                    ? "Installed \(installBatch) apps"
                    : "\(installBatch - installFailures.count) of \(installBatch) installed. Failed: "
                        + installFailures.joined(separator: "; "))
            }
            installing = false
            await refreshInstalledApps()
            hideStatus = Task {
                try? await Task.sleep(nanoseconds: installFailures.isEmpty ? 8_000_000_000 : 20_000_000_000)
                if !Task.isCancelled { view.installStatus.isHidden = true }
            }
        }
    }

    // "(2 of 3)" while more than one install is in this run.
    private var installCount: String {
        let total = installBatch + installQueue.count
        return total > 1 ? " (\(installBatch) of \(total))" : ""
    }

    private var installStatusText: String? {
        view.installStatus.isHidden ? nil : view.installStatus.label.stringValue
    }

    // Installs one file; returns nil when it installed, else a short reason naming the file.
    private func installOne(_ file: URL) async -> String? {
        let name = file.deletingPathExtension().lastPathComponent
        func fail(_ message: String) -> String {
            showInstall(message + installCount)
            return "\(name): \(message)"
        }
        // Finder can deliver a document before applicationDidFinishLaunching.
        startVM()
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        showInstall("Waiting for Linux…")
        while vm.failure == nil && ProcessInfo.processInfo.systemUptime < deadline {
            if let base = webPanelURL {
                let probe = URLRequest(url: base.appendingPathComponent("api/setup"),
                                       cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
                if let (_, response) = try? await URLSession.shared.data(for: probe),
                   (response as? HTTPURLResponse)?.statusCode == 200 { break }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard let base = webPanelURL else { return fail("Linux is unavailable.") }
        let url = base.appendingPathComponent("api/install")
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        showInstall("Uploading \(file.lastPathComponent)…" + installCount)
        do {
            let decoder = JSONDecoder()
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                let problem = try? decoder.decode([String: String].self, from: data)
                return fail(problem?["error"] ?? "Upload rejected by \(base.absoluteString)")
            }
            let job = try decoder.decode(InstallJob.self, from: data)
            let poll = URLRequest(url: url.appendingPathComponent(job.entry),
                                  cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            repeat {
                let (data, response) = try await URLSession.shared.data(for: poll)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    return fail("Cannot read installation status for \(job.app)")
                }
                let result = try decoder.decode(Receipt.self, from: data)
                let detail = result.detail ?? ""
                let message = "\(job.app): \(result.state)" + (detail.isEmpty ? "" : " — " + detail)
                if result.done == true {
                    guard result.state == "installed" else { return fail(message) }
                    showInstall(message + installCount)
                    return nil
                }
                showInstall(message + installCount)
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } while ProcessInfo.processInfo.systemUptime < deadline
            return fail("Timed out waiting for \(job.app) (\(job.entry))")
        } catch {
            return fail("Web panel \(base.absoluteString): \(error.localizedDescription)")
        }
    }

    // ---- The apps installed in iOS (the Apps menu) ----

    private struct InstalledApp: Decodable {
        let bundle: String
        let name: String
        let version: String
    }

    private struct AppList: Decodable { let apps: [InstalledApp] }

    // Built from the last list the web panel gave; each opening asks for a fresh one.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === appsMenu else { return }
        menu.removeAllItems()
        menu.addItem(withTitle: "Install App…", action: #selector(chooseApp), keyEquivalent: "").target = self
        menu.addItem(.separator())
        if installedApps.isEmpty {
            menu.addItem(withTitle: webPanelURL == nil ? "iOS Is Not Running" : "No Apps Installed",
                         action: nil, keyEquivalent: "").isEnabled = false
        }
        for app in installedApps {
            let title = app.version.isEmpty ? app.name : "\(app.name) \(app.version)"
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let actions = NSMenu(title: app.name)
            for (title, action) in [("Open", #selector(openInstalledApp(_:))),
                                    ("Uninstall…", #selector(uninstallApp(_:)))] {
                let entry = actions.addItem(withTitle: title, action: action, keyEquivalent: "")
                entry.target = self
                entry.representedObject = app.bundle
            }
            item.submenu = actions
        }
        Task { await refreshInstalledApps() }
    }

    @discardableResult
    private func refreshInstalledApps() async -> [InstalledApp]? {
        guard let base = webPanelURL else {
            installedApps = []
            return nil
        }
        let request = URLRequest(url: base.appendingPathComponent("api/apps"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode(AppList.self, from: data) else { return nil }
        installedApps = list.apps
        return list.apps
    }

    private func postGuest(_ path: String, bundle: String) async -> Bool {
        guard let base = webPanelURL else { return false }
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["bundle": bundle])
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    @objc private func openInstalledApp(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? String else { return }
        Task { _ = await postGuest("api/open", bundle: bundle) }
    }

    @objc private func uninstallApp(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? String,
              let app = installedApps.first(where: { $0.bundle == bundle }) else { return }
        let alert = NSAlert()
        alert.messageText = "Uninstall “\(app.name)”?"
        alert.informativeText = "The app and its data are removed from iOS."
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { await self.uninstall(app) }
        }
    }

    // installd removes it in the background; it is gone once the list no longer has it.
    private func uninstall(_ app: InstalledApp) async {
        hideStatus?.cancel()
        showInstall("Uninstalling \(app.name)…")
        var gone = false
        if await postGuest("api/uninstall", bundle: app.bundle) {
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            while !gone && ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if let apps = await refreshInstalledApps() { gone = !apps.contains { $0.bundle == app.bundle } }
            }
        }
        showInstall(gone ? "\(app.name) uninstalled" : "Could not uninstall \(app.name)")
        hideStatus = Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !Task.isCancelled { view.installStatus.isHidden = true }
        }
    }

    @objc private func showSettings() {
        if settings == nil {
            let preferences = Settings(location: location, motion: panel.motion)
            preferences.connection.stringValue = connection
            preferences.pinch.target = self
            preferences.pinch.action = #selector(togglePinchDrags(_:))
            preferences.pinch.state = view.pinchDrags ? .on : .off
            settings = preferences
        }
        settings?.show()
    }

    @objc private func showAbout() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "Carryseed",
            .applicationIcon: NSApp.applicationIconImage as Any,
            .credits: NSAttributedString(string: credits, attributes: [.foregroundColor: NSColor.labelColor]),
        ]
        if let appVersion { options[.applicationVersion] = appVersion }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    private struct Command {
        let title: String
        let symbol: String
        let key: String
        let action: Selector
        let tag: Int
        var id: NSToolbarItem.Identifier { .init(symbol) }
    }

    private lazy var commands = [
        Command(title: "Home", symbol: "house", key: "H", action: #selector(pressButton(_:)), tag: 0x40),
        Command(title: "Lock", symbol: "lock", key: "l", action: #selector(pressButton(_:)), tag: 0x30),
        Command(title: "Volume Down", symbol: "speaker.minus", key: "\u{f701}", action: #selector(pressButton(_:)), tag: 0xea),
        Command(title: "Volume Up", symbol: "speaker.plus", key: "\u{f700}", action: #selector(pressButton(_:)), tag: 0xe9),
        Command(title: "Screenshot", symbol: "camera", key: "s", action: #selector(screenshot), tag: 0),
        Command(title: "Install App…", symbol: "square.and.arrow.down", key: "o", action: #selector(chooseApp), tag: 0),
    ]

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace] + commands.map(\.id)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let command = commands.first(where: { $0.id == id }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = command.title
        item.paletteLabel = command.title
        item.toolTip = command.title
        item.image = NSImage(systemSymbolName: command.symbol, accessibilityDescription: command.title)
        item.target = self
        item.action = command.action
        item.tag = command.tag
        return item
    }

    private func installMenus() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            bar.addItem(item)
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            return submenu
        }
        let app = menu("Carryseed")
        app.addItem(withTitle: "About Carryseed", action: #selector(showAbout), keyEquivalent: "").target = self
        app.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Carryseed", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
                    keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Carryseed", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let device = menu("Device")
        for command in commands {
            let item = device.addItem(withTitle: command.title, action: command.action, keyEquivalent: command.key)
            item.target = self
            item.tag = command.tag
            item.image = NSImage(systemSymbolName: command.symbol, accessibilityDescription: command.title)
        }
        device.addItem(.separator())
        pinchItem = device.addItem(withTitle: "Two-Finger Drag", action: #selector(togglePinchDrags(_:)),
                                   keyEquivalent: "")
        pinchItem?.target = self
        device.addItem(.separator())
        let place = NSMenu(title: "Location")
        for (title, mode) in [("None", LocationSync.Mode.none), ("This Mac's Location", .mac),
                              ("Custom Location…", .custom)] {
            let item = place.addItem(withTitle: title, action: #selector(chooseLocation(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            locationItems[mode] = item
        }
        let placeItem = device.addItem(withTitle: "Location", action: nil, keyEquivalent: "")
        placeItem.image = NSImage(systemSymbolName: "location", accessibilityDescription: "Location")
        placeItem.submenu = place
        location.changed = { [weak self] in
            self?.showLocationChoice()
            self?.settings?.refreshLocation()
        }
        showLocationChoice()

        appsMenu.delegate = self
        let appsItem = NSMenuItem()
        appsItem.submenu = appsMenu
        bar.addItem(appsItem)

        let display = menu("View")
        for (title, key, tag) in [("Actual Size", "0", 0), ("Zoom In", "+", 1), ("Zoom Out", "-", -1)] {
            let item = display.addItem(withTitle: title, action: #selector(zoomDisplay(_:)), keyEquivalent: key)
            item.target = self
            item.tag = tag
        }
        display.addItem(.separator())
        display.addItem(withTitle: "Show Performance HUD", action: #selector(toggleHUD(_:)), keyEquivalent: "").target = self
        display.addItem(.separator())
        let full = display.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)),
                                   keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        full.target = window

        let windows = menu("Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windows.addItem(.separator())
        windows.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windows

        let help = menu("Help")
        for (title, url) in projectLinks {
            let item = help.addItem(withTitle: title == "Website" ? "Carryseed Website" : title,
                                    action: #selector(openLink(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
        }
        NSApp.helpMenu = help
        NSApp.mainMenu = bar
        // AppKit can dispatch a key equivalent before it reaches the panel responder.
        NotificationCenter.default.addObserver(view, selector: #selector(PanelView.menuAction(_:)),
                                               name: NSMenu.willSendActionNotification, object: nil)
    }

    private func showLocationChoice() {
        for (mode, item) in locationItems { item.state = mode == location.mode ? .on : .off }
        if let c = location.custom {
            locationItems[.custom]?.title = String(format: "Custom Location (%.4f, %.4f)…", c.latitude, c.longitude)
        }
    }

    @objc private func chooseLocation(_ sender: NSMenuItem) {
        guard let mode = (sender.representedObject as? String).flatMap(LocationSync.Mode.init) else { return }
        switch mode {
        case .custom:
            MapPicker.open(location)
        case .mac:
            location.use(.mac)
            if location.denied {
                let alert = NSAlert()
                alert.messageText = "Carryseed can't use this Mac's location"
                alert.informativeText = "Allow Carryseed in System Settings > Privacy & Security > Location Services, "
                    + "or choose a custom location."
                alert.icon = NSApp.applicationIconImage
                alert.runModal()
            }
        case .none:
            location.use(.none)
        }
    }

    @objc private func togglePinchDrags(_ sender: Any) {
        view.pinchDrags.toggle()
        let state: NSControl.StateValue = view.pinchDrags ? .on : .off
        pinchItem?.state = state
        settings?.pinch.state = state
    }

    @objc private func openLink(_ sender: NSMenuItem) {
        if let url = URL(string: sender.representedObject as? String ?? "") { NSWorkspace.shared.open(url) }
    }

    @objc private func pressButton(_ sender: Any) {
        press((sender as? NSMenuItem)?.tag ?? (sender as? NSToolbarItem)?.tag ?? 0)
    }

    private func press(_ tag: Int) {
        if tag == 0x40 {
            view.homeSwipe()
            return
        }
        guard let session = view.session else { return }
        // A press while the last one is still down (each is held 80 ms) goes after it, so
        // quick clicks on the volume buttons each count. At most a few wait.
        if buttonsDown[tag] == session {
            queuedPresses[tag] = min((queuedPresses[tag] ?? 0) + 1, 8)
            return
        }
        let usage = UInt32(tag)
        guard panel.send(inputRecord(keyMagic, 0x0c, usage, 1, 0), session: session) else { return }
        buttonsDown[tag] = session
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) {
            guard self.buttonsDown[tag] == session else { return }
            self.buttonsDown[tag] = nil
            _ = self.panel.send(inputRecord(keyMagic, 0x0c, usage, 0, 0), session: session)
            guard let queued = self.queuedPresses[tag], queued > 0 else { return }
            self.queuedPresses[tag] = queued - 1
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) {
                guard self.view.session == session else { self.queuedPresses[tag] = nil; return }
                self.press(tag)
            }
        }
    }
}

@MainActor
private func runApplication() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = Application()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}

MainActor.assumeIsolated { runApplication() }
