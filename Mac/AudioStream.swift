import Foundation

// Sound on the wire and the buffer that plays it (protocol 6). The same thing in C++ is Windows/Audio/Stream.cpp;
// keep the two in step.

let audioSampleRate = 48000
let audioChannels = 2         // interleaved, 16 bits
let audioPacketFrames = 240   // 5 ms = 960 bytes, fits into one Ethernet frame

enum AudioDirection: Int, Equatable {
    case off = 0
    case fromWindows = 1  // what the PC plays is heard on this Mac
    case toWindows = 2    // what this Mac plays is heard on the PC
}

/// [token 8]["MA"][version 1][kind][position u32][frames u16][samples]
struct AudioPacket: Equatable {
    enum Kind: UInt8 { case hello = 0, sound = 1 }  // hello = "I am here and have no sound to send"
    static let headerSize = 10

    var kind: Kind
    var position: UInt32       // number of the first frame; wraps around
    var samples: [Int16] = []

    func encode(token: Data) -> Data {
        let frames = UInt16(samples.count / audioChannels)
        var d = Data(capacity: token.count + Self.headerSize + samples.count * 2)
        d.append(token)
        d.append(contentsOf: [0x4D, 0x41, 1, kind.rawValue])
        withUnsafeBytes(of: position.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: frames.littleEndian) { d.append(contentsOf: $0) }
        samples.withUnsafeBytes { d.append(contentsOf: $0) }  // every Mac is little-endian, like the wire
        return d
    }

    static func decode(_ b: UnsafeRawBufferPointer, token: Data) -> AudioPacket? {
        let start = token.count + headerSize
        guard b.count >= start, token.elementsEqual(b[0..<token.count]) else { return nil }
        let h = token.count
        guard b[h] == 0x4D, b[h + 1] == 0x41, b[h + 2] == 1, let kind = Kind(rawValue: b[h + 3]) else { return nil }
        let position = UInt32(littleEndian: b.loadUnaligned(fromByteOffset: h + 4, as: UInt32.self))
        let count = Int(UInt16(littleEndian: b.loadUnaligned(fromByteOffset: h + 8, as: UInt16.self))) * audioChannels
        guard b.count == start + count * 2 else { return nil }
        let samples = [Int16](unsafeUninitializedCapacity: count) { p, n in
            if count > 0 { memcpy(p.baseAddress!, b.baseAddress! + start, count * 2) }
            n = count
        }
        return AudioPacket(kind: kind, position: position, samples: samples)
    }
}

/// Cuts sound into packets. Silence is not sent, only a hello every half second. Not thread-safe.
final class AudioSender {
    private let send: (AudioPacket) -> Void
    private var pending: [Int16] = []
    private var position: UInt32 = 0
    private var quietFrames = audioSampleRate
    private var lastFeed = -1.0
    private var lastHello = -1.0
    private(set) var sounding = false

    init(send: @escaping (AudioPacket) -> Void) { self.send = send }

    func feed(_ samples: [Int16], now: TimeInterval) {
        lastFeed = now
        let silent = samples.allSatisfy { $0 == 0 }
        quietFrames = silent ? min(quietFrames + samples.count / audioChannels, audioSampleRate) : 0
        if quietFrames >= audioSampleRate / 2 { return }  // tick() tells the other side
        sounding = true
        pending += samples
        let size = audioPacketFrames * audioChannels
        var at = 0
        while pending.count - at >= size {
            sendSound(Array(pending[at..<at + size]))
            at += size
        }
        pending.removeFirst(at)
    }

    /// Call often, also when there is no sound.
    func tick(now: TimeInterval) {
        if sounding && (quietFrames >= audioSampleRate / 2 || now - lastFeed > 0.1) {
            sounding = false
            quietFrames = audioSampleRate
            lastHello = -1
            if !pending.isEmpty {
                sendSound(pending + [Int16](repeating: 0, count: audioPacketFrames * audioChannels - pending.count))
                pending = []
            }
        }
        if !sounding && (lastHello < 0 || now - lastHello >= 0.5) {
            lastHello = now
            send(AudioPacket(kind: .hello, position: position))
        }
    }

    private func sendSound(_ samples: [Int16]) {
        send(AudioPacket(kind: .sound, position: position, samples: samples))
        position &+= UInt32(audioPacketFrames)
    }
}

/// Puts the packets in order, hides network jitter, and plays a little faster or slower (at most 0.5 %) so that the
/// clocks of the two computers never drift apart. The network thread pushes, the sound thread pulls.
final class AudioJitterBuffer {
    private static let capacity: UInt32 = 1 << 16  // 1.4 s
    private static let minTarget = UInt32(audioSampleRate * 40 / 1000)
    private static let startTarget = UInt32(audioSampleRate * 60 / 1000)
    private static let maxTarget = UInt32(audioSampleRate * 200 / 1000)
    private static let maxExcess = Double(audioSampleRate * 100 / 1000)

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let ring: UnsafeMutablePointer<Int16>  // everything outside [read - 1, end) is zero
    private var read: UInt32 = 0, end: UInt32 = 0
    private var fraction = 0.0
    private var started = false, isPlaying = false, quiet = false, ranDry = false
    private var average = 0.0, gain = 0.0
    private var target = AudioJitterBuffer.startTarget
    private var cleanFrames = 0
    private var lost = 0
    private var last = (0.0, 0.0)

    struct State: Equatable {
        var playing = false
        var levelMs = 0
        var targetMs = 0
        var lostFrames = 0
    }

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        let size = Int(Self.capacity) * audioChannels
        ring = .allocate(capacity: size)
        ring.initialize(repeating: 0, count: size)
    }

    deinit {
        lock.deallocate()
        ring.deallocate()
    }

    var state: State {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return State(playing: isPlaying, levelMs: Int(level) * 1000 / audioSampleRate,
                     targetMs: Int(target) * 1000 / audioSampleRate, lostFrames: max(lost, 0))
    }

    private var level: UInt32 { end &- read }

    private func slot(_ frame: UInt32) -> UnsafeMutablePointer<Int16> {
        ring + Int(frame & (Self.capacity - 1)) * audioChannels
    }

    /// The frame before the read position stays: the interpolation needs it.
    private func advance(_ frames: UInt32) {
        for i in 0..<frames {
            let s = slot(read &- 1 &+ i)
            s[0] = 0
            s[1] = 0
        }
        read = read &+ frames
    }

    /// A hello arrived: play the rest; running dry was no fault.
    func senderIsQuiet() {
        os_unfair_lock_lock(lock)
        quiet = true
        os_unfair_lock_unlock(lock)
    }

    func push(position: UInt32, samples: [Int16]) {
        let frames = samples.count / audioChannels
        guard frames > 0, frames <= Int(Self.capacity) / 4 else { return }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let ahead = Int(Int32(bitPattern: position &- read))
        if !started || ahead < -Int(Self.capacity) || ahead + frames > Int(Self.capacity) - 4 {
            ring.update(repeating: 0, count: Int(Self.capacity) * audioChannels)  // first packet, or the sender started over
            read = position
            end = position
            fraction = 0
            started = true
            isPlaying = false
        }
        // The sound went on while there was nothing to play, or this packet missed its turn: keep more in reserve. A
        // missed packet counts once a second, because the delay needs time to grow.
        if (ranDry && !quiet) || (isPlaying && ahead < 0 && cleanFrames >= audioSampleRate) {
            target = min(target + UInt32(audioSampleRate * 20 / 1000), Self.maxTarget)
            cleanFrames = 0
        }
        ranDry = false
        quiet = false
        let gap = Int(Int32(bitPattern: position &- end))
        if gap > 0 { lost += gap }  // taken back if the missing packet is only late
        for i in 0..<frames {
            let f = position &+ UInt32(i)
            if Int32(bitPattern: f &- read) < 0 { continue }  // too late, already played
            if Int32(bitPattern: f &- end) < 0 { lost -= 1 }
            let s = slot(f)
            s[0] = samples[i * 2]
            s[1] = samples[i * 2 + 1]
        }
        let newEnd = position &+ UInt32(frames)
        if Int32(bitPattern: newEnd &- end) > 0 { end = newEnd }
    }

    /// Always produces `frames` frames (-1...1), with silence if there is nothing.
    func pull(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if !isPlaying && level > 0 && (level >= target || quiet) {
            isPlaying = true
            average = Double(level)
            gain = 0
        }
        var step = 1.0
        if isPlaying {
            average += (Double(level) - average) * min(1, Double(frames) / Double(audioSampleRate))  // over about a second
            if average > Double(target) + Self.maxExcess && level > target {  // piled up during a network hiccup
                advance(level - target)
                average = Double(target)
                gain = 0
            }
            if !quiet { step += 0.005 * max(-1, min(1, (average - Double(target)) / Double(target))) }
        }

        for i in 0..<frames {
            if isPlaying && level == 0 {
                isPlaying = false
                fraction = 0
                ranDry = true
            }
            if isPlaying {
                gain = min(1, gain + 1.0 / 96)
                let a = slot(read &- 1), b = slot(read), c = slot(read &+ 1), d = slot(read &+ 2)
                last.0 = Self.interpolate(a[0], b[0], c[0], d[0], fraction) * gain
                last.1 = Self.interpolate(a[1], b[1], c[1], d[1], fraction) * gain
                fraction += step
                let whole = min(UInt32(fraction), level)
                fraction -= Double(whole)
                advance(whole)
            } else {  // fades out instead of clicking
                last.0 *= 0.98
                last.1 *= 0.98
            }
            left[i] = Float(last.0 / 32768)
            right[i] = Float(last.1 / 32768)
        }

        if isPlaying && !quiet {
            cleanFrames += frames
            if cleanFrames >= audioSampleRate * 30 {  // 30 good seconds: try with less delay
                cleanFrames = 0
                target = max(target - UInt32(audioSampleRate * 5 / 1000), Self.minTarget)
            }
        }
    }

    /// 4-point Hermite; exact at t = 0.
    @inline(__always)
    private static func interpolate(_ a: Int16, _ b: Int16, _ d: Int16, _ e: Int16, _ t: Double) -> Double {
        let a = Double(a), b = Double(b), d = Double(d), e = Double(e)
        let c1 = (d - a) / 2
        let c2 = a - 2.5 * b + 2 * d - e / 2
        let c3 = (e - a) / 2 + 1.5 * (b - d)
        return max(-32768, min(32767, ((c3 * t + c2) * t + c1) * t + b))
    }
}

// MARK: - Self test

func runAudioStreamTests(_ check: (String, Bool) -> Void) {
    let token = Data([1, 2, 3, 4, 5, 6, 7, 8])
    let packet = AudioPacket(kind: .sound, position: 0x01020304, samples: [1, -2])
    var wire = packet.encode(token: token)
    check("sound packet layout", [UInt8](wire) == [1, 2, 3, 4, 5, 6, 7, 8, 0x4D, 0x41, 1, 1, 4, 3, 2, 1, 1, 0, 1, 0, 0xFE, 0xFF])
    func decode(_ d: Data) -> AudioPacket? { [UInt8](d).withUnsafeBytes { AudioPacket.decode($0, token: token) } }
    check("sound packet survives the wire", decode(wire) == packet)
    check("a cut sound packet is refused", decode(wire.dropLast()) == nil)
    wire[0] = 9
    check("a sound packet with a wrong token is refused", decode(wire) == nil)

    var left = [Float](repeating: 0, count: 480), right = left

    let drifts = [1.0003, 0.9997]
    var steady = [Bool](repeating: false, count: drifts.count)
    steady.withUnsafeMutableBufferPointer { out in
        let results = out.baseAddress!
        DispatchQueue.concurrentPerform(iterations: drifts.count) { results[$0] = soundSurvivesDrift(drifts[$0]) }
    }
    for (drift, ok) in zip(drifts, steady) {
        check("clocks \(Int(((drift - 1) * 1e6).rounded())) ppm apart: no gap, no click, no growing delay", ok)
    }

    let shuffled = AudioJitterBuffer()
    for i in 0..<21 {  // wraps around at 2^32; every pair arrives swapped, every packet twice
        let index = i == 0 ? 0 : ((i - 1) ^ 1) + 1
        let samples = [Int16](repeating: Int16(100 + index), count: 480)
        for _ in 0..<2 { shuffled.push(position: 0xFFFFFF00 &+ UInt32(index * 240), samples: samples) }
    }
    var ordered = true
    for block in 0..<10 {
        shuffled.pull(left: &left, right: &right, frames: 480)
        ordered = ordered && (left[200] * 32768).rounded() == Float(100 + block * 2)
    }
    check("swapped and repeated sound packets are sorted", ordered && shuffled.state.lostFrames == 0)

    // The PC stops sending without a warning whenever nothing plays there: that must not add delay.
    let pauses = AudioJitterBuffer()
    var now = 0.0, sent = 0, hellos = 0
    let sender = AudioSender { p in
        if p.kind == .hello {
            hellos += 1
            pauses.senderIsQuiet()
        } else {
            sent += 1
            pauses.push(position: p.position, samples: p.samples)
        }
    }
    for i in 0..<2000 {
        if i % 200 < 33 { sender.feed([Int16](repeating: 5000, count: 960), now: now) }
        sender.tick(now: now)
        pauses.pull(left: &left, right: &right, frames: 480)
        now += 0.01
    }
    check("pauses do not add delay", pauses.state.targetMs == 60 && pauses.state.lostFrames == 0 && sent == 660 && hellos > 20)
}

/// A 440 Hz tone for three minutes; the clocks differ by `drift`, the packets arrive up to 8 ms late.
private func soundSurvivesDrift(_ drift: Double) -> Bool {
    let buffer = AudioJitterBuffer()
    var left = [Float](repeating: 0, count: 480), right = left
    var waiting: [(at: Double, packet: AudioPacket)] = []
    var now = 0.0, nextPull = 0.0, block = 0, lastArrival = 0.0
    let sender = AudioSender { p in
        lastArrival = max(lastArrival, now + Double.random(in: 0...0.008))
        waiting.append((lastArrival, p))
    }
    let tone: [Int16] = (0..<48000).flatMap { n -> [Int16] in
        let v = Int16(10000 * sin(2 * Double.pi * 440 * Double(n) / 48000))
        return [v, v]
    }
    var previous: Float?, biggestStep: Float = 0, maxLevel = 0, silent = 0
    while now < 180 {
        sender.feed(Array(tone[(block % 100) * 960..<(block % 100 + 1) * 960]), now: now)
        sender.tick(now: now)
        block += 1
        now += 0.01
        while nextPull < now {
            while let first = waiting.first, first.at <= nextPull {
                waiting.removeFirst()
                if first.packet.kind == .sound { buffer.push(position: first.packet.position, samples: first.packet.samples) }
            }
            buffer.pull(left: &left, right: &right, frames: 480)
            if nextPull > 1 {
                let s = buffer.state
                maxLevel = max(maxLevel, s.levelMs)
                if !s.playing { silent += 1 }
                for v in left {
                    if let p = previous { biggestStep = max(biggestStep, abs(v - p)) }
                    previous = v
                }
            }
            nextPull += 0.01 / drift
        }
    }
    return silent == 0 && biggestStep * 32768 < 600 && maxLevel < 110 && buffer.state.lostFrames == 0
}
