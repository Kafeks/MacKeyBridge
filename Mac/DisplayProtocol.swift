import Foundation

enum DisplayQuality: Int, CaseIterable, Identifiable {
    case low = 0
    case balanced = 1
    case high = 2

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .low: return "Low"
        case .balanced: return "Balanced"
        case .high: return "High"
        }
    }
}

struct DisplayVideoPacket {
    static let magic: UInt16 = 0x4D56 // "MV"
    static let headerSize = 24

    var frameId: UInt32
    var fragmentIndex: UInt16
    var fragmentCount: UInt16
    var flags: UInt8
    var streamId: UInt8
    var timestampUs: UInt64
    var payload: Data

    var isKeyframe: Bool { flags & 0x01 != 0 }
    var isConfig: Bool { flags & 0x02 != 0 }

    func encode() -> Data {
        var d = Data(count: Self.headerSize + payload.count)
        d.withUnsafeMutableBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            b[0] = UInt8(Self.magic & 0xFF)
            b[1] = UInt8(Self.magic >> 8)
            b[2] = 1 // version
            b[3] = flags
            b[4] = streamId
            b[5] = 0
            var fid = frameId.littleEndian
            memcpy(b.baseAddress! + 6, &fid, 4)
            var fi = fragmentIndex.littleEndian
            memcpy(b.baseAddress! + 10, &fi, 2)
            var fc = fragmentCount.littleEndian
            memcpy(b.baseAddress! + 12, &fc, 2)
            var ts = timestampUs.littleEndian
            memcpy(b.baseAddress! + 14, &ts, 8)
            var plen = UInt16(payload.count).littleEndian
            memcpy(b.baseAddress! + 22, &plen, 2)
        }
        d.replaceSubrange(Self.headerSize..<Self.headerSize + payload.count, with: payload)
        return d
    }

    static func decode(_ data: Data) -> DisplayVideoPacket? {
        guard data.count >= headerSize else { return nil }
        return data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            let magic = UInt16(b[0]) | (UInt16(b[1]) << 8)
            guard magic == Self.magic, b[2] == 1 else { return nil }
            let flags = b[3]
            let streamId = b[4]
            var frameId: UInt32 = 0
            memcpy(&frameId, b.baseAddress! + 6, 4)
            frameId = UInt32(littleEndian: frameId)
            var fi: UInt16 = 0; memcpy(&fi, b.baseAddress! + 10, 2); fi = UInt16(littleEndian: fi)
            var fc: UInt16 = 0; memcpy(&fc, b.baseAddress! + 12, 2); fc = UInt16(littleEndian: fc)
            var ts: UInt64 = 0; memcpy(&ts, b.baseAddress! + 14, 8); ts = UInt64(littleEndian: ts)
            var plen: UInt16 = 0; memcpy(&plen, b.baseAddress! + 22, 2); plen = UInt16(littleEndian: plen)
            let end = headerSize + Int(plen)
            guard end <= data.count, fc > 0, fi < fc else { return nil }
            return DisplayVideoPacket(frameId: frameId, fragmentIndex: fi, fragmentCount: fc, flags: flags,
                                      streamId: streamId, timestampUs: ts, payload: Data(data[headerSize..<end]))
        }
    }
}

/// Collects the fragments of each frame; frames that stay incomplete are forgotten after a quarter of a second.
final class FrameReassembler {
    struct Frame {
        let id: UInt32
        let data: Data
        let isKeyframe: Bool
        let timestampUs: UInt64
    }
    private struct Pending {
        var fragments: [Data?]
        var received = 0
        let created: TimeInterval
    }
    private var frames: [UInt32: Pending] = [:]
    private let maxAge: TimeInterval = 0.25

    func ingest(_ packet: DisplayVideoPacket, now: TimeInterval) -> Frame? {
        frames = frames.filter { now - $0.value.created < maxAge }
        var p = frames[packet.frameId] ?? Pending(fragments: Array(repeating: nil, count: Int(packet.fragmentCount)), created: now)
        let i = Int(packet.fragmentIndex)
        guard p.fragments.count == Int(packet.fragmentCount), p.fragments[i] == nil else { return nil }
        frames[packet.frameId] = nil  // keeps the array uniquely referenced: no copy for every fragment
        p.fragments[i] = packet.payload
        p.received += 1
        guard p.received == p.fragments.count else {
            frames[packet.frameId] = p
            return nil
        }
        var data = Data(capacity: p.fragments.reduce(0) { $0 + ($1?.count ?? 0) })
        for f in p.fragments { if let f = f { data.append(f) } }
        return Frame(id: packet.frameId, data: data, isKeyframe: packet.isKeyframe, timestampUs: packet.timestampUs)
    }
}

/// H.264 frames build on each other: after a gap nothing can be decoded until the next keyframe.
struct FrameGate {
    enum Verdict: Equatable { case decode, needKeyframe, stale }
    private var last: UInt32?
    private var broken = true

    mutating func check(id: UInt32, keyframe: Bool) -> Verdict {
        if let l = last, Int32(bitPattern: id &- l) <= 0 { return .stale }  // older than what is already on the screen
        if !keyframe {
            guard !broken, let l = last, id == l &+ 1 else {
                broken = true
                return .needKeyframe
            }
        }
        broken = false
        last = id
        return .decode
    }
}

/// Splits an Annex B stream at its 3- or 4-byte start codes.
func annexBToNalUnits(_ data: Data) -> [Data] {
    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Data] in
        let b = raw.bindMemory(to: UInt8.self)
        var out: [Data] = []
        var start = -1
        func finish(_ end: Int) {
            guard start >= 0 else { return }
            var e = end
            while e > start && b[e - 1] == 0 { e -= 1 }  // first zero of a 4-byte start code, or padding
            if e > start { out.append(Data(b[start..<e])) }
        }
        var i = 0
        while i + 3 <= b.count {
            if b[i + 2] > 1 {
                i += 3
            } else if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                finish(i)
                start = i + 3
                i += 3
            } else {
                i += 1
            }
        }
        finish(b.count)
        return out
    }
}
