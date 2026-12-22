import Cocoa
import AVFoundation
import VideoToolbox
import CoreMedia
import Network

final class DisplayViewer: NSObject {
    struct Stats {
        var fps: Double = 0
        var bitrateMbps: Double = 0
        var decodeMs: Double = 0
        var frames: UInt64 = 0
        var dropped: UInt64 = 0
        var lastFrameAt: TimeInterval = 0
        var status: String = "Off"
    }

    private let lock = NSLock()
    private var listener: NWListener?
    private var connection: NWConnection?
    private var reassembler = FrameReassembler()
    private var formatDesc: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var window: NSWindow?
    private var displayLayer = AVSampleBufferDisplayLayer()
    private var overlayLabel = NSTextField(labelWithString: "")
    private var expectedToken: Data = Data()
    private var localPort: UInt16 = 0
    private var _stats = Stats()
    private var fpsWindowStart = ProcessInfo.processInfo.systemUptime
    private var fpsFrames = 0
    private var bytesWindow = 0
    var onStats: ((Stats) -> Void)?

    var stats: Stats { lock.lock(); defer { lock.unlock() }; return _stats }

    func start(token: Data, fullscreen: Bool, title: String) throws -> UInt16 {
        stop()
        expectedToken = token
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: .any)
        listener = l
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { [weak self] st in
            if case .failed(let err) = st { self?.setStatus("UDP error: \(err)") }
        }
        l.start(queue: .global(qos: .userInteractive))
        // wait briefly for port
        let deadline = Date().addingTimeInterval(0.5)
        while l.port == nil && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        guard let port = l.port?.rawValue else { throw NSError(domain: "MacKeyBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to bind UDP port"]) }
        localPort = port
        DispatchQueue.main.async { [self] in
            self.showWindow(fullscreen: fullscreen, title: title)
            self.setStatus("Waiting for video…")
        }
        return port
    }

    func stop() {
        lock.lock()
        listener?.cancel(); listener = nil
        connection?.cancel(); connection = nil
        reassembler.reset(); formatDesc = nil; sps = nil; pps = nil
        _stats = Stats(); _stats.status = "Off"
        let snap = _stats
        lock.unlock()
        DispatchQueue.main.async {
            self.displayLayer.flushAndRemoveImage()
            self.window?.orderOut(nil)
            self.window = nil
            self.onStats?(snap)
        }
    }

    func setStatus(_ s: String) {
        lock.lock(); _stats.status = s; let snap = _stats; lock.unlock()
        DispatchQueue.main.async {
            self.overlayLabel.stringValue = s
            self.overlayLabel.isHidden = s == "Streaming" || s.isEmpty
            self.onStats?(snap)
        }
    }

    func updateOverlay(_ text: String) {
        DispatchQueue.main.async {
            self.overlayLabel.stringValue = text
            self.overlayLabel.isHidden = false
        }
    }

    private func accept(_ conn: NWConnection) {
        lock.lock()
        connection?.cancel()
        connection = conn
        lock.unlock()
        conn.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.setStatus("Receiving video…") }
        }
        conn.start(queue: .global(qos: .userInteractive))
        receive(from: conn)
    }

    private func receive(from conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty { self.handle(datagram: data) }
            if error == nil { self.receive(from: conn) }
        }
    }

    private func handle(datagram: Data) {
        // first byte is token length when token is used, else raw packet
        let packetData: Data
        lock.lock(); let token = expectedToken; lock.unlock()
        if !token.isEmpty {
            guard datagram.count > 1 else { return }
            let tlen = Int(datagram[0])
            guard datagram.count >= 1 + tlen + DisplayVideoPacket.headerSize else { return }
            let got = Data(datagram[1..<(1+tlen)])
            guard got == token else { return }
            packetData = Data(datagram[(1+tlen)...])
        } else {
            packetData = datagram
        }
        guard let packet = DisplayVideoPacket.decode(packetData) else { return }
        lock.lock(); bytesWindow += packetData.count; lock.unlock()
        guard let (accessUnit, isKey, ts) = reassembler.ingest(packet) else { return }
        decode(accessUnit: accessUnit, isKeyframe: isKey, timestampUs: ts)
    }

    private func decode(accessUnit: Data, isKeyframe: Bool, timestampUs: UInt64) {
        let t0 = ProcessInfo.processInfo.systemUptime
        let nalus = annexBToNalUnits(accessUnit)
        guard !nalus.isEmpty else { return }
        var hasSlice = false
        for nalu in nalus {
            guard let type = naluType(nalu) else { continue }
            if type == 7 { lock.lock(); sps = nalu; lock.unlock() }
            else if type == 8 { lock.lock(); pps = nalu; lock.unlock() }
            else if type == 5 || type == 1 { hasSlice = true }
        }
        lock.lock()
        if formatDesc == nil, let sps = sps, let pps = pps {
            formatDesc = makeFormatDescription(sps: sps, pps: pps)
        }
        let fd = formatDesc
        lock.unlock()
        guard hasSlice, let fd = fd else {
            if isKeyframe { setStatus("Waiting for decoder config…") }
            return
        }
        guard let sample = makeSampleBuffer(from: nalus.filter { [5,1].contains(naluType($0) ?? 0) }, format: fd, timestampUs: timestampUs) else {
            bumpDropped(); return
        }
        DispatchQueue.main.async {
            if self.displayLayer.status == .failed {
                self.displayLayer.flush()
                self.setStatus("Decoder reset…")
            }
            if self.displayLayer.isReadyForMoreMediaData {
                self.displayLayer.enqueue(sample)
                self.noteFrame(decodeMs: (ProcessInfo.processInfo.systemUptime - t0) * 1000)
            } else {
                self.bumpDropped()
            }
        }
    }

    private func noteFrame(decodeMs: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        _stats.frames += 1
        _stats.decodeMs = decodeMs
        _stats.lastFrameAt = now
        _stats.status = "Streaming"
        fpsFrames += 1
        let dt = now - fpsWindowStart
        if dt >= 1.0 {
            _stats.fps = Double(fpsFrames) / dt
            _stats.bitrateMbps = Double(bytesWindow) * 8.0 / dt / 1_000_000.0
            fpsFrames = 0
            bytesWindow = 0
            fpsWindowStart = now
        }
        let snap = _stats
        lock.unlock()
        DispatchQueue.main.async {
            self.overlayLabel.isHidden = true
            self.onStats?(snap)
        }
    }

    private func bumpDropped() {
        lock.lock(); _stats.dropped += 1; let snap = _stats; lock.unlock()
        DispatchQueue.main.async { self.onStats?(snap) }
    }

    private func showWindow(fullscreen: Bool, title: String) {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let frame = fullscreen ? screen.frame : screen.frame.insetBy(dx: screen.frame.width * 0.1, dy: screen.frame.height * 0.1)
        let w = NSWindow(contentRect: frame, styleMask: fullscreen ? [.borderless] : [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false, screen: screen)
        w.title = title
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.level = fullscreen ? .screenSaver : .normal
        w.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces]
        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.frame = root.bounds
        displayLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        root.layer?.addSublayer(displayLayer)
        overlayLabel.stringValue = "Waiting for video…"
        overlayLabel.textColor = .white
        overlayLabel.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .medium)
        overlayLabel.backgroundColor = NSColor.black.withAlphaComponent(0.45)
        overlayLabel.drawsBackground = true
        overlayLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(overlayLabel)
        NSLayoutConstraint.activate([
            overlayLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            overlayLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
        ])
        w.contentView = root
        window = w
        if fullscreen {
            w.setFrame(screen.frame, display: true)
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            w.center()
            w.makeKeyAndOrderFront(nil)
        }
        displayLayer.requestMediaDataWhenReady(on: .main) {}
    }

    // MARK: - H.264 helpers

    private func naluType(_ nalu: Data) -> UInt8? { nalu.first.map { $0 & 0x1F } }

    private func annexBToNalUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var zeros = 0
        var starts: [Int] = []
        for i in 0..<bytes.count {
            if bytes[i] == 0 { zeros += 1; continue }
            if bytes[i] == 1 && zeros >= 2 {
                let sc = zeros >= 3 ? 4 : 3
                starts.append(i + 1 - sc)
            }
            zeros = 0
        }
        var out: [Data] = []
        for (idx, start) in starts.enumerated() {
            let sc = (start + 3 < bytes.count && bytes[start] == 0 && bytes[start+1] == 0 && bytes[start+2] == 0 && bytes[start+3] == 1) ? 4 : 3
            let payloadStart = start + sc
            let end = idx + 1 < starts.count ? starts[idx + 1] : bytes.count
            if payloadStart < end { out.append(Data(bytes[payloadStart..<end])) }
        }
        return out
    }

    private func makeFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        return sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                let pointers = [spsRaw.bindMemory(to: UInt8.self).baseAddress!, ppsRaw.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                var fd: CMVideoFormatDescription?
                let st = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                              parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                              nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
                return st == noErr ? fd : nil
            }
        }
    }

    private func makeSampleBuffer(from nalus: [Data], format: CMVideoFormatDescription, timestampUs: UInt64) -> CMSampleBuffer? {
        guard !nalus.isEmpty else { return nil }
        var avcc = Data()
        for n in nalus {
            var len = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(n)
        }
        var block: CMBlockBuffer?
        var st = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                    dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        guard st == kCMBlockBufferNoErr, let block = block else { return nil }
        st = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard st == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(timestampUs), timescale: 1_000_000), decodeTimeStamp: .invalid)
        var size = avcc.count
        st = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                       sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                       sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard st == noErr, let sample = sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [CFMutableDictionary],
           !attachments.isEmpty {
            CFDictionarySetValue(attachments[0],
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
