import AVFoundation
import Foundation

// Before iOS 17, the display layer itself owns both the video queue and decode notifications.
protocol ViewerRenderer: AVQueuedSampleBufferRendering {
    var status: AVQueuedSampleBufferRenderingStatus { get }
    var requiresFlushToResumeDecoding: Bool { get }
    var decodeFailureNotification: Notification.Name { get }
    func flushAndRemoveImage()
}

extension AVSampleBufferDisplayLayer: ViewerRenderer {
    var decodeFailureNotification: Notification.Name { .AVSampleBufferDisplayLayerFailedToDecode }
}

@available(iOS 17, macOS 14, *)
extension AVSampleBufferVideoRenderer: ViewerRenderer {
    var decodeFailureNotification: Notification.Name { Self.didFailToDecodeNotification }
    func flushAndRemoveImage() { flush(removingDisplayedImage: true) }
}

/// The main actor submits work in wire order. The same queue owns the parser,
/// enqueues samples and flushes the renderer, even across rapid reconnects.
final class ViewerVideoProcessor: @unchecked Sendable {
    // The sample is fully populated before handoff and is never mutated again.
    struct Frame: @unchecked Sendable {
        let sample: CMSampleBuffer
        let size: CGSize
    }

    private let queue = DispatchQueue(label: "SteedDesk.ViewerVideo", qos: .userInitiated)
    private var video: ViewerVideo
    private let output: (any ViewerRenderer)?
    @MainActor private let legacyLayer: AVSampleBufferDisplayLayer?
    @MainActor private var generation = 0
    @MainActor private(set) var hevc: Bool

    @MainActor init(hevc: Bool, layer: AVSampleBufferDisplayLayer) {
        self.hevc = hevc
        video = ViewerVideo(hevc: hevc)
        if #available(iOS 17, macOS 14, *) {
            output = layer.sampleBufferRenderer
            legacyLayer = nil
        } else {
            output = nil
            legacyLayer = layer
        }
    }

    @MainActor func prepare(_ wire: Data) async throws -> Frame {
        let current = generation
        let result: Result<Frame, Error> = await withCheckedContinuation { completion in
            queue.async {
                dispatchPrecondition(condition: .notOnQueue(.main))
                completion.resume(returning: Result {
                    let sample = try self.video.sample(wire)
                    self.output?.enqueue(sample)
                    return Frame(sample: sample, size: self.video.size)
                })
            }
        }
        guard current == generation else { throw CancellationError() }
        let frame = try result.get()
        // Only iOS 15/16 need the layer itself to accept an already prepared sample.
        legacyLayer?.enqueue(frame.sample)
        return frame
    }

    @MainActor func flush(resetTo codec: Bool? = nil, removeImage: Bool = false) {
        generation &+= 1
        if let codec { hevc = codec }
        queue.async {
            if let codec { self.video = ViewerVideo(hevc: codec) }
            if removeImage { self.output?.flushAndRemoveImage() }
            else { self.output?.flush() }
        }
        if removeImage { legacyLayer?.flushAndRemoveImage() }
        else { legacyLayer?.flush() }
    }
}

/// Converts one SteedDesk Annex B access unit to the length-prefixed format AVFoundation accepts.
struct ViewerVideo {
    let hevc: Bool
    private(set) var size = CGSize.zero
    private var format: CMVideoFormatDescription?
    private var parameterSets = [Data]()

    enum PacketError: Error {
        case invalid, missingKeyframe
    }

    init(hevc: Bool) {
        self.hevc = hevc
    }

    mutating func sample(_ wire: Data) throws -> CMSampleBuffer {
        try wire.withUnsafeBytes { bytes in
            guard bytes.count > 14, bytes[0] == 1 else { throw PacketError.invalid }
            let key = bytes[1] & 1 == 1
            let width = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2, as: UInt16.self))
            let height = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt16.self))
            let timestamp = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 6, as: UInt64.self))
            guard width > 0, height > 0, timestamp <= Int64.max else { throw PacketError.invalid }
            let dimensions = CGSize(width: Int(width), height: Int(height))
            guard key || (format != nil && dimensions == size) else { throw PacketError.missingKeyframe }

            var sets: [Int: Data] = [:]
            var slices = [Range<Int>]()
            var length = 0
            var hasPicture = false
            for range in try Self.nals(bytes) {
                guard range.count > (hevc ? 2 : 1) else { throw PacketError.invalid }
                let kind = Int(hevc ? ((bytes[range.lowerBound] >> 1) & 0x3f) : (bytes[range.lowerBound] & 0x1f))
                if (hevc ? 32...34 : 7...8).contains(kind) {
                    sets[kind] = Data(bytes[range])
                } else {
                    if hevc ? kind < 32 : (1...5).contains(kind) { hasPicture = true }
                    slices.append(range)
                    length += 4 + range.count
                }
            }
            guard hasPicture else { throw PacketError.invalid }
            if key {
                let next = (hevc ? 32...34 : 7...8).compactMap { sets[$0] }
                if next.count == (hevc ? 3 : 2), next != parameterSets {
                    let desc = try hevc ? CMVideoFormatDescription(hevcParameterSets: next)
                                        : CMVideoFormatDescription(h264ParameterSets: next)
                    let actual = desc.dimensions
                    guard (1...8192).contains(actual.width), (1...8192).contains(actual.height),
                          abs(Int(actual.width) - Int(width)) <= 16,
                          abs(Int(actual.height) - Int(height)) <= 16 else { throw PacketError.invalid }
                    format = desc
                    parameterSets = next
                } else if size != dimensions || (!next.isEmpty && next != parameterSets) {
                    throw PacketError.missingKeyframe
                }
                size = dimensions
            }
            guard let format else { throw PacketError.missingKeyframe }

            // Write all NALs into a single Core Media-owned block. No pointers outlive wire.
            let block = try CMBlockBuffer(length: length, flags: .assureMemoryNow)
            try block.withUnsafeMutableBytes { output in
                var cursor = 0
                for nal in slices {
                    output.storeBytes(of: UInt32(nal.count).bigEndian, toByteOffset: cursor, as: UInt32.self)
                    cursor += 4
                    output[cursor..<(cursor + nal.count)].copyBytes(from: bytes[nal])
                    cursor += nal.count
                }
            }
            let pts = CMTime(value: Int64(timestamp), timescale: 1_000_000)
            let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                                            sampleTimings: [timing], sampleSizes: [length])
            sample.sampleAttachments[0][.displayImmediately] = true
            sample.sampleAttachments[0][.notSync] = !key
            return sample
        }
    }

    // Accept both three- and four-byte start codes. The transport header is not part of the bitstream.
    private static func nals(_ bytes: UnsafeRawBufferPointer) throws -> [Range<Int>] {
        var result = [Range<Int>]()
        guard let base = bytes.baseAddress else { throw PacketError.invalid }
        var cursor = 16
        var start: Int?
        while cursor < bytes.count, let hit = memchr(base + cursor, 1, bytes.count - cursor) {
            let end = base.distance(to: UnsafeRawPointer(hit))
            cursor = end + 1
            guard bytes[end - 1] == 0 && bytes[end - 2] == 0 else { continue }
            var prefix = end - 2
            while prefix > 14 && bytes[prefix - 1] == 0 { prefix -= 1 }
            if let start {
                guard start < prefix, result.count < 1024 else { throw PacketError.invalid }
                result.append(start..<prefix)
            } else if prefix != 14 {
                throw PacketError.invalid
            }
            start = cursor
        }
        guard let start, start < bytes.count else { throw PacketError.invalid }
        result.append(start..<bytes.count)
        return result
    }
}
