import CoreMedia
import Foundation

/// Turns scrcpy's Annex-B H.264/H.265 packets into CMSampleBuffers for hardware decoding.
final class VideoAssembler {
    enum Codec { case h264, h265 }

    let codec: Codec
    private(set) var format: CMVideoFormatDescription?
    private var lastParams: [Data] = []

    init(codec: Codec) {
        self.codec = codec
    }

    private func nalType(_ firstByte: UInt8) -> UInt8 {
        codec == .h264 ? firstByte & 0x1F : (firstByte >> 1) & 0x3F
    }

    private func isParameterSet(_ t: UInt8) -> Bool {
        codec == .h264 ? (t == 7 || t == 8) : (t == 32 || t == 33 || t == 34)
    }

    func handle(packet: Data, isConfig: Bool, isKeyFrame: Bool, pts: UInt64) -> CMSampleBuffer? {
        let ranges = Self.nalRanges(packet)
        var params: [Data] = []
        var slices: [Range<Int>] = []
        for r in ranges where !r.isEmpty {
            let t = nalType(packet[packet.startIndex + r.lowerBound])
            if isParameterSet(t) {
                params.append(packet.subdata(in: (packet.startIndex + r.lowerBound)..<(packet.startIndex + r.upperBound)))
            } else {
                slices.append(r)
            }
        }
        if !params.isEmpty { updateFormat(params) }
        guard !isConfig, !slices.isEmpty, let format else { return nil }

        var avcc = Data(capacity: packet.count + slices.count * 4)
        for r in slices {
            avcc.appendBE(UInt32(r.count))
            avcc.append(packet[(packet.startIndex + r.lowerBound)..<(packet.startIndex + r.upperBound)])
        }
        return Self.makeSample(avcc, format: format, pts: pts, keyFrame: isKeyFrame)
    }

    private func updateFormat(_ params: [Data]) {
        // Keep the latest of each parameter-set type, in canonical order.
        var byType: [UInt8: Data] = [:]
        for p in params { byType[nalType(p[p.startIndex])] = p }
        let order: [UInt8] = codec == .h264 ? [7, 8] : [32, 33, 34]
        let sets = order.compactMap { byType[$0] }
        guard sets.count == order.count, sets != lastParams else { return }

        var desc: CMFormatDescription?
        let status: OSStatus = Self.withParameterSets(sets) { ptrs, sizes in
            if codec == .h264 {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            } else {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)
            }
        }
        if status == noErr, let desc {
            format = desc
            lastParams = sets
        }
    }

    private static func withParameterSets<R>(_ sets: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
        let joined = [UInt8](sets.joined())
        return joined.withUnsafeBufferPointer { buf in
            var ptrs: [UnsafePointer<UInt8>] = []
            var offset = 0
            for s in sets {
                ptrs.append(buf.baseAddress! + offset)
                offset += s.count
            }
            return body(ptrs, sets.map(\.count))
        }
    }

    /// Byte ranges (relative to the start of `data`) of each NAL unit, without start codes.
    static func nalRanges(_ data: Data) -> [Range<Int>] {
        var result: [Range<Int>] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let p = raw.bindMemory(to: UInt8.self)
            let n = p.count
            var i = 0
            var start = -1
            while i + 2 < n {
                if p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 {
                    if start >= 0 {
                        var end = i
                        while end > start && p[end - 1] == 0 { end -= 1 }
                        result.append(start..<end)
                    }
                    i += 3
                    start = i
                } else {
                    i += 1
                }
            }
            if start >= 0 && start < n {
                result.append(start..<n)
            } else if start < 0 && n > 0 {
                result.append(0..<n) // no start code: treat whole packet as one NAL
            }
        }
        return result
    }

    private static func makeSample(_ avcc: Data, format: CMVideoFormatDescription, pts: UInt64, keyFrame: Bool) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        guard status == kCMBlockBufferNoErr, let block else { return nil }
        status = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            // When to show it is decided by the view's frame pacer (see FramePacer).
            if !keyFrame {
                CFDictionarySetValue(dict,
                                     Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}
