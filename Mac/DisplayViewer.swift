import Cocoa
import AVFoundation
import CoreMedia

struct DisplayViewerStats: Equatable {
    var fps: Double = 0
    var bitrateMbps: Double = 0
    var frames: UInt64 = 0
    var dropped: UInt64 = 0
    var status = "Off"
}

// MARK: - Receiving (UDP -> H.264 samples)

/// Receives the video datagrams and turns them into samples the system can decode. No window, no decoding.
/// Everything runs on one serial queue; the callbacks are called on it too.
final class VideoReceiver {
    var onSample: ((CMSampleBuffer) -> Void)?
    /// The picture cannot continue without a keyframe (start, or a lost frame). At most every 0.3 s.
    var onNeedKeyframe: (() -> Void)?
    var onStats: ((DisplayViewerStats) -> Void)?

    private let queue = DispatchQueue(label: "mackeybridge.video", qos: .userInteractive)
    private var source: DispatchSourceRead?
    private var token = Data()
    private var reassembler = FrameReassembler()
    private var gate = FrameGate()
    private var sps = Data(), pps = Data()
    private var format: CMVideoFormatDescription?
    private var stats = DisplayViewerStats()
    private var windowStart = 0.0
    private var windowFrames = 0, windowBytes = 0
    private var lastKeyframeRequest = -1.0
    private var buffer = [UInt8](repeating: 0, count: 65536)

    /// Returns the UDP port. Only datagrams that start with `token` are accepted.
    func start(token: Data) throws -> UInt16 {
        stop()
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw posixError() }
        var size: Int32 = 2 * 1024 * 1024  // a keyframe arrives as one burst
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard bound else {
            let e = posixError()
            close(fd)
            throw e
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.readAll(fd) }
        src.setCancelHandler { close(fd) }
        queue.sync {
            self.token = token
            reassembler = FrameReassembler()
            gate = FrameGate()
            sps = Data(); pps = Data(); format = nil
            stats = DisplayViewerStats(status: "Waiting for video…")
            windowStart = ProcessInfo.processInfo.systemUptime
            windowFrames = 0; windowBytes = 0
            source = src
        }
        src.resume()
        return UInt16(bigEndian: addr.sin_port)
    }

    /// After this returns no callback is called any more. Never call it from a callback.
    func stop() {
        queue.sync {
            source?.cancel()
            source = nil
        }
    }

    private func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    private func readAll(_ fd: Int32) {
        guard source != nil else { return }
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { return }
            handle(Data(buffer[0..<n]))
        }
    }

    private func handle(_ datagram: Data) {
        guard datagram.count > token.count, datagram.prefix(token.count) == token,
              let packet = DisplayVideoPacket.decode(Data(datagram.dropFirst(token.count))) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        windowBytes += datagram.count
        if let frame = reassembler.ingest(packet, now: now) {
            switch gate.check(id: frame.id, keyframe: frame.isKeyframe) {
            case .decode:
                if let s = makeSample(frame) {
                    stats.frames += 1
                    stats.status = "Streaming"
                    windowFrames += 1
                    onSample?(s)
                } else {
                    stats.dropped += 1
                }
            case .needKeyframe:
                stats.dropped += 1
                requestKeyframe(now: now)
            case .stale:
                stats.dropped += 1
            }
        }
        let dt = now - windowStart
        if dt >= 1 {
            stats.fps = Double(windowFrames) / dt
            stats.bitrateMbps = Double(windowBytes) * 8 / dt / 1_000_000
            windowStart = now
            windowFrames = 0; windowBytes = 0
            onStats?(stats)
        }
    }

    /// The decoder lost its state: skip everything up to the next keyframe.
    func restartAtKeyframe() {
        queue.async { [self] in
            gate = FrameGate()
            requestKeyframe(now: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func requestKeyframe(now: TimeInterval) {
        guard now - lastKeyframeRequest >= 0.3 else { return }
        lastKeyframeRequest = now
        onNeedKeyframe?()
    }

    // MARK: H.264

    private func makeSample(_ frame: FrameReassembler.Frame) -> CMSampleBuffer? {
        var avcc = Data(capacity: frame.data.count + 16)
        for nalu in annexBToNalUnits(frame.data) {
            switch nalu[nalu.startIndex] & 0x1F {
            case 7: if nalu != sps { sps = nalu; format = nil }
            case 8: if nalu != pps { pps = nalu; format = nil }
            case 1...5:
                withUnsafeBytes(of: UInt32(nalu.count).bigEndian) { avcc.append(contentsOf: $0) }
                avcc.append(nalu)
            default: break
            }
        }
        if format == nil { format = makeFormatDescription() }
        guard let format = format, !avcc.isEmpty else { return nil }
        return makeSampleBuffer(avcc, format: format, timestampUs: frame.timestampUs)
    }

    private func makeFormatDescription() -> CMVideoFormatDescription? {
        guard !sps.isEmpty, !pps.isEmpty else { return nil }
        return [UInt8](sps).withUnsafeBufferPointer { s in
            [UInt8](pps).withUnsafeBufferPointer { p in
                var fd: CMVideoFormatDescription?
                let st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: [s.baseAddress!, p.baseAddress!], parameterSetSizes: [s.count, p.count],
                    nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
                return st == noErr ? fd : nil
            }
        }
    }

    private func makeSampleBuffer(_ avcc: Data, format: CMVideoFormatDescription, timestampUs: UInt64) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr, let block = block else { return nil }
        let copied = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(timestampUs), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample = sample else { return nil }
        // Show every frame as soon as it is decoded: the PC clock means nothing here.
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [CFMutableDictionary],
           let first = list.first {
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

// MARK: - Window

private final class ViewerWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }  // Esc
}

/// The window that shows the Windows monitor. Main thread only.
final class DisplayViewer: NSObject, NSWindowDelegate {
    private let receiver = VideoReceiver()
    private var window: NSWindow?
    private let layer = AVSampleBufferDisplayLayer()
    private let label = NSTextField(labelWithString: "")
    private var session = 0  // samples of an earlier stream that are still queued for the main thread are ignored

    var onStats: ((DisplayViewerStats) -> Void)?
    var onNeedKeyframe: (() -> Void)?
    /// The user closed the window (not called by `stop`).
    var onClosed: (() -> Void)?

    /// Opens the window (or keeps the open one) and returns the UDP port to send the video to.
    func start(token: Data, fullscreen: Bool, title: String) throws -> UInt16 {
        session += 1
        let current = session
        receiver.stop()
        receiver.onSample = { [weak self] s in DispatchQueue.main.async { self?.show(s, current) } }
        receiver.onNeedKeyframe = { [weak self] in DispatchQueue.main.async { self?.onNeedKeyframe?() } }
        receiver.onStats = { [weak self] st in
            DispatchQueue.main.async { if let self = self, self.session == current { self.onStats?(st) } }
        }
        let port = try receiver.start(token: token)
        layer.flush()
        if window == nil { openWindow(fullscreen: fullscreen, title: title) }
        setStatus("Waiting for video…")
        return port
    }

    func stop() {
        session += 1
        receiver.stop()
        layer.flushAndRemoveImage()
        if let w = window {
            window = nil
            w.delegate = nil
            w.close()
        }
        onStats?(DisplayViewerStats())
    }

    private func setStatus(_ s: String) {
        label.stringValue = s
        label.isHidden = false
        onStats?(DisplayViewerStats(status: s))
    }

    private func show(_ sample: CMSampleBuffer, _ from: Int) {
        guard from == session else { return }
        if layer.status == .failed {
            layer.flush()
            receiver.restartAtKeyframe()
            return
        }
        layer.enqueue(sample)
        if !label.isHidden { label.isHidden = true }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        stop()
        onClosed?()
    }

    // An ordinary window in the macOS full-screen mode: it gets its own Space, so it can always be left with a
    // three-finger swipe, Esc or the menu bar, and never covers the rest of the Mac.
    private func openWindow(fullscreen: Bool, title: String) {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
        let w = ViewerWindow(contentRect: visible.insetBy(dx: visible.width * 0.1, dy: visible.height * 0.1),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = title
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.delegate = self

        let root = NSView()
        root.wantsLayer = true
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.frame = root.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        root.layer?.addSublayer(layer)
        label.textColor = .white
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                                     label.centerYAnchor.constraint(equalTo: root.centerYAnchor)])
        w.contentView = root
        window = w
        w.makeKeyAndOrderFront(nil)
        if fullscreen { w.toggleFullScreen(nil) }
    }
}
