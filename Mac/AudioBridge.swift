import AVFoundation
import CoreAudio
import Foundation

struct AudioBridgeStats: Equatable {
    var sounding = false      // sound is arriving / being sent right now
    var kbps = 0
    var delayMs = 0           // reserve in the buffer (fromWindows)
    var lostMs = 0            // sound that never arrived (fromWindows)
    var pcReachable = false   // datagrams of the PC arrive
    var captured = false      // toWindows: macOS has given us something other than silence
}

private func audioError(_ what: String, _ status: OSStatus) -> NSError {
    NSError(domain: "MacKeyBridge", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(what) (error \(status))"])
}

// MARK: - UDP

/// The Mac's end of the sound stream. The PC always sends first (sound or a hello); we answer to the address the first
/// valid datagram came from, so the Windows firewall needs no extra rule. Everything runs on `queue`.
private final class AudioChannel {
    private let fd: Int32
    private let source: DispatchSourceRead
    private let token: Data
    private var peer: sockaddr_in?
    private(set) var bytes = 0
    private(set) var lastReceived = -100.0
    private var buffer = [UInt8](repeating: 0, count: 2048)
    let port: UInt16
    var onPacket: ((AudioPacket) -> Void)?

    init(token: Data, queue: DispatchQueue) throws {
        self.token = token
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var size: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(len)
        addr.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard bound else {
            let e = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            close(fd)
            throw e
        }
        self.fd = fd
        port = UInt16(bigEndian: addr.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAll() }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }

    private func readAll() {
        while true {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &len) }
            }
            if n <= 0 { return }
            guard let p = buffer.withUnsafeBytes({ AudioPacket.decode(UnsafeRawBufferPointer(rebasing: $0[0..<n]), token: token) })
            else { continue }
            peer = from
            lastReceived = ProcessInfo.processInfo.systemUptime
            bytes += n
            onPacket?(p)
        }
    }

    func send(_ p: AudioPacket) {
        guard var to = peer else { return }
        let d = p.encode(token: token)
        let n = d.withUnsafeBytes { raw in
            withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress!, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if n > 0 { bytes += n }
    }
}

// MARK: - Playing (PC -> Mac)

/// Plays the buffer on the default output and follows it when it changes. Main thread only.
private final class AudioPlayer {
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    var onError: ((String) -> Void)?

    func start(_ sound: AudioJitterBuffer) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(audioSampleRate), channels: AVAudioChannelCount(audioChannels))!
        let node = AVAudioSourceNode(format: format) { _, _, frames, list in
            let b = UnsafeMutableAudioBufferListPointer(list)
            guard b.count == 2, let l = b[0].mData, let r = b[1].mData else { return kAudio_ParamError }
            sound.pull(left: l.assumingMemoryBound(to: Float.self), right: r.assumingMemoryBound(to: Float.self), frames: Int(frames))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        // Headphones plugged in, another output chosen: the engine has stopped itself.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) {
            [weak self] _ in self?.restart(tries: 5)
        }
        try engine.start()
    }

    private func restart(tries: Int) {
        guard observer != nil, !engine.isRunning else { return }
        do {
            try engine.start()
        } catch {
            if tries == 0 {
                onError?("The Mac's sound output does not start: \(error.localizedDescription)")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.restart(tries: tries - 1) }
        }
    }

    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil
        engine.stop()
    }
}

// MARK: - Recording (Mac -> PC)

/// Everything the Mac plays, through a Core Audio process tap. `onSamples` is called on `queue`. If macOS has not
/// given the permission nothing fails: the tap just delivers silence.
@available(macOS 14.2, *)
private final class SystemAudioTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var output = ""
    private var rate = 0.0

    /// Another output was chosen, or it changed its sample rate (a Bluetooth headset does when its microphone is used).
    var outdated: Bool {
        var now = 0.0
        guard let uid = try? Self.defaultOutputUID(),
              (try? Self.read(device, kAudioDevicePropertyNominalSampleRate, &now, "")) != nil else { return true }
        return uid != output || now != rate
    }

    static func defaultOutputUID() throws -> String {
        var id = AudioObjectID(kAudioObjectUnknown)
        try read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &id, "No sound output")
        var uid: CFString = "" as CFString
        try read(id, kAudioDevicePropertyDeviceUID, &uid, "No sound output")
        return uid as String
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T, _ what: String) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
        guard st == noErr else { throw audioError(what, st) }
    }

    init(mute: Bool, queue: DispatchQueue, onSamples: @escaping ([Int16]) -> Void) throws {
        do {
            try open(mute: mute, queue: queue, onSamples: onSamples)
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    private func open(mute: Bool, queue: DispatchQueue, onSamples: @escaping ([Int16]) -> Void) throws {
        output = try Self.defaultOutputUID()
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "MacKeyBridge"
        description.isPrivate = true
        description.muteBehavior = mute ? .mutedWhenTapped : .unmuted  // sound comes back by itself if we crash
        var st = AudioHardwareCreateProcessTap(description, &tap)
        guard st == noErr else { throw audioError("macOS does not let MacKeyBridge record the sound", st) }

        // A tap can only be read through an aggregate device. The real output is left out of it: a headset would bring
        // its microphone along.
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacKeyBridge",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        st = AudioHardwareCreateAggregateDevice(config as CFDictionary, &device)
        guard st == noErr else { throw audioError("Cannot record the sound of this Mac", st) }

        // The tap can name another sample rate than the one the recording really runs at: believe the device.
        var asbd = AudioStreamBasicDescription()
        try Self.read(tap, kAudioTapPropertyFormat, &asbd, "Unknown sound format")
        try Self.read(device, kAudioDevicePropertyNominalSampleRate, &rate, "Unknown sound format")
        asbd.mSampleRate = rate
        guard let from = AVAudioFormat(streamDescription: &asbd),
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(audioSampleRate),
                                     channels: AVAudioChannelCount(audioChannels), interleaved: true),
              let conv = AVAudioConverter(from: from, to: to) else { throw audioError("Unknown sound format", 0) }

        st = AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, queue) { _, input, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: from, bufferListNoCopy: input), buffer.frameLength > 0,
                  let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(
                    Double(buffer.frameLength) * to.sampleRate / from.sampleRate) + 64) else { return }
            var given = false
            var error: NSError?
            conv.convert(to: out, error: &error) { _, status in
                if given {
                    status.pointee = .noDataNow
                    return nil
                }
                given = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, out.frameLength > 0, let p = out.int16ChannelData else { return }
            onSamples([Int16](UnsafeBufferPointer(start: p[0], count: Int(out.frameLength) * audioChannels)))
        }
        guard st == noErr, ioProc != nil else { throw audioError("Cannot record the sound of this Mac", st) }
        st = AudioDeviceStart(device, ioProc)
        guard st == noErr else { throw audioError("Cannot record the sound of this Mac", st) }
    }

    private func close() {
        if device != kAudioObjectUnknown {
            if let p = ioProc {
                AudioDeviceStop(device, p)
                AudioDeviceDestroyIOProcID(device, p)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        ioProc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }
}

// MARK: - Session

/// One direction at a time: with both, each computer would send back what it just received. Main thread only; the
/// packets are handled on `queue`.
final class AudioBridge {
    private let queue = DispatchQueue(label: "mackeybridge.audio", qos: .userInteractive)
    private var channel: AudioChannel?
    private var player: AudioPlayer?
    private var tap: AnyObject?
    private var sound: AudioJitterBuffer?
    private var sender: AudioSender? // queue only, after start
    private var ticker: DispatchSourceTimer?
    private var statsTimer: Timer?
    private var muteMac = false
    private var heard = false        // queue only
    private var lastBytes = 0
    private var retries = 0

    private(set) var direction = AudioDirection.off
    private(set) var recordingFailed = false
    var onStats: ((AudioBridgeStats) -> Void)?
    var onError: ((String) -> Void)?  // an empty text: works again

    /// Opens the UDP port the PC has to send to. For toWindows the recording begins with `pcIsReady`.
    func start(_ direction: AudioDirection, token: Data, muteMac: Bool) throws -> UInt16 {
        stop()
        if direction == .toWindows {
            guard #available(macOS 14.2, *) else {
                throw NSError(domain: "MacKeyBridge", code: 0, userInfo: [NSLocalizedDescriptionKey:
                    "Sending the Mac's sound needs macOS 14.2 or newer"])
            }
        }
        let ch = try AudioChannel(token: token, queue: queue)
        if direction == .fromWindows {
            let buffer = AudioJitterBuffer()
            queue.sync {
                ch.onPacket = { p in
                    if p.kind == .hello { buffer.senderIsQuiet() } else { buffer.push(position: p.position, samples: p.samples) }
                }
            }
            let pl = AudioPlayer()
            pl.onError = { [weak self] m in self?.onError?(m) }
            try pl.start(buffer)
            sound = buffer
            player = pl
        }
        channel = ch
        self.direction = direction
        self.muteMac = muteMac
        lastBytes = 0
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.report() }
        RunLoop.main.add(t, forMode: .common)
        statsTimer = t
        return ch.port
    }

    /// The PC plays what it gets. `report` starts the recording, which mutes this Mac, once the PC's datagrams arrive.
    func pcIsReady() {
        guard direction == .toWindows, sender == nil, let ch = channel else { return }
        let s = AudioSender { [weak ch] p in ch?.send(p) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 0.05)
        t.setEventHandler { s.tick(now: ProcessInfo.processInfo.systemUptime) }
        sender = s
        ticker = t
        t.resume()
    }

    /// The PC lost its sound device: the Mac plays its own sound again until `pcIsReady`.
    func pcIsNotReady() {
        guard direction == .toWindows else { return }
        tap = nil
        recordingFailed = false
        ticker?.cancel()
        ticker = nil
        sender = nil
    }

    private func openTap() {
        guard #available(macOS 14.2, *), let s = sender else { return }
        tap = nil
        do {
            tap = try SystemAudioTap(mute: muteMac, queue: queue) { [weak self] samples in
                s.feed(samples, now: ProcessInfo.processInfo.systemUptime)
                if s.sounding { self?.heard = true }
            }
            if recordingFailed { onError?("") }
            recordingFailed = false
        } catch {
            recordingFailed = true
            onError?(error.localizedDescription)
        }
    }

    /// Records only while the PC can be reached: otherwise nobody would hear the sound that is muted here.
    private func updateTap(pcReachable: Bool) {
        guard #available(macOS 14.2, *), sender != nil else { return }
        if !pcReachable {
            tap = nil
        } else if let t = tap as? SystemAudioTap {
            if t.outdated { openTap() }
        } else {
            retries = recordingFailed ? retries + 1 : 0
            if retries % 6 == 0 { openTap() }  // after a failure every 3 seconds: there may be an output again
        }
    }

    private func report() {
        guard let ch = channel else { return }
        let s = sender
        let (bytes, last, sending, gotSound) = queue.sync { (ch.bytes, ch.lastReceived, s?.sounding ?? false, heard) }
        var st = AudioBridgeStats()
        st.pcReachable = ProcessInfo.processInfo.systemUptime - last < 2
        st.kbps = max(0, bytes - lastBytes) * 8 * 2 / 1000
        lastBytes = bytes
        updateTap(pcReachable: st.pcReachable)
        st.captured = gotSound
        if let b = sound?.state {
            st.sounding = b.playing
            st.delayMs = b.levelMs
            st.lostMs = b.lostFrames * 1000 / audioSampleRate
        } else {
            st.sounding = sending
        }
        onStats?(st)
    }

    func stop() {
        statsTimer?.invalidate()
        statsTimer = nil
        pcIsNotReady()
        player?.stop()
        player = nil
        sound = nil
        queue.sync {
            channel?.onPacket = nil
            heard = false
        }
        channel = nil
        direction = .off
        onStats?(AudioBridgeStats())
    }
}
