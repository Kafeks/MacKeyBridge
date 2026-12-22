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
    var bitrateKbps: Int {
        switch self {
        case .low: return 4000
        case .balanced: return 8000
        case .high: return 16000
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

final class FrameReassembler {
    private struct Pending {
        var fragments: [Data?]
        var received: Int = 0
        var created: TimeInterval
        var flags: UInt8
        var timestampUs: UInt64
    }
    private var frames: [UInt32: Pending] = [:]
    private var lastCompleteFrameId: UInt32 = 0
    private let maxAge: TimeInterval = 0.25

    func ingest(_ packet: DisplayVideoPacket, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (Data, Bool, UInt64)? {
        prune(now: now)
        if packet.frameId != 0 && lastCompleteFrameId != 0 && packet.frameId &+ 2 < lastCompleteFrameId { return nil }
        var p = frames[packet.frameId] ?? Pending(fragments: Array(repeating: nil, count: Int(packet.fragmentCount)),
                                                  created: now, flags: packet.flags, timestampUs: packet.timestampUs)
        guard Int(packet.fragmentIndex) < p.fragments.count else { return nil }
        if p.fragments[Int(packet.fragmentIndex)] == nil {
            p.fragments[Int(packet.fragmentIndex)] = packet.payload
            p.received += 1
            p.flags |= packet.flags
        }
        frames[packet.frameId] = p
        guard p.received == p.fragments.count else { return nil }
        frames.removeValue(forKey: packet.frameId)
        lastCompleteFrameId = packet.frameId
        var out = Data()
        out.reserveCapacity(p.fragments.compactMap { $0?.count }.reduce(0, +))
        for f in p.fragments { out.append(f ?? Data()) }
        return (out, p.flags & 0x01 != 0, p.timestampUs)
    }

    func reset() { frames.removeAll(); lastCompleteFrameId = 0 }

    private func prune(now: TimeInterval) {
        frames = frames.filter { now - $0.value.created < maxAge }
        if frames.count > 64 {
            let keep = frames.keys.sorted().suffix(32)
            frames = frames.filter { keep.contains($0.key) }
        }
    }
}
