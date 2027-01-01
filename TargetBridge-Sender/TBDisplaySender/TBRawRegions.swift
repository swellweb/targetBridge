import Compression
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Rows `start ..< end` of a frame. Both bounds are even, because NV12 shares
/// one CbCr row between two picture rows.
struct TBRawRowSpan: Equatable, Sendable {
    var start: Int
    var end: Int

    var rows: Int { end - start }
}

/// Decides which rows of a raw NV12 frame have to be sent. Pure functions, so
/// they are unit tested.
enum TBRawRegionPlanner {
    /// Changed rows closer together than this are sent as one band: a few
    /// unchanged rows cost less than an extra band.
    static let mergeGap = 16
    /// With more separate bands than this, one band from the first to the last
    /// changed row is sent instead.
    static let maxSpans = 32
    /// Bands are cut into chunks of at most this many rows, so the chunks can
    /// be copied and compressed in parallel on both Macs.
    static let chunkRows = 64

    static func fullFrame(height: Int) -> [TBRawRowSpan] {
        height >= 2 ? [TBRawRowSpan(start: 0, end: height & ~1)] : []
    }

    /// Row spans covering `rects` (pixel coordinates, top-left origin),
    /// clamped to the frame, aligned to even rows and merged.
    static func rowSpans(for rects: [CGRect], frameHeight: Int) -> [TBRawRowSpan] {
        let height = frameHeight & ~1
        guard height > 0 else { return [] }
        var spans: [TBRawRowSpan] = []
        for rect in rects where !rect.isNull && !rect.isEmpty && rect.minY.isFinite && rect.maxY.isFinite {
            var start = Int(rect.minY.rounded(.down))
            var end = Int(rect.maxY.rounded(.up))
            start = max(0, min(start, height)) & ~1
            end = min(height, max(end, 0))
            end = min(height, (end + 1) & ~1)
            if end > start {
                spans.append(TBRawRowSpan(start: start, end: end))
            }
        }
        return merge(spans)
    }

    /// Sorts and joins spans that overlap or lie within `mergeGap` rows.
    static func merge(_ spans: [TBRawRowSpan]) -> [TBRawRowSpan] {
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var merged: [TBRawRowSpan] = []
        for span in sorted {
            if let last = merged.last, span.start <= last.end + mergeGap {
                merged[merged.count - 1].end = max(last.end, span.end)
            } else {
                merged.append(span)
            }
        }
        if merged.count > maxSpans, let first = merged.first, let last = merged.last {
            return [TBRawRowSpan(start: first.start, end: last.end)]
        }
        return merged
    }

    /// Widens spans to multiples of `alignment` rows (for rows sent at
    /// reduced size) and merges them; nil if the frame height isn't a multiple.
    static func aligned(_ spans: [TBRawRowSpan], to alignment: Int, height: Int) -> [TBRawRowSpan]? {
        guard alignment >= 2, height % alignment == 0 else { return nil }
        let widened = spans.map { span in
            TBRawRowSpan(start: span.start / alignment * alignment,
                         end: min(height, (span.end + alignment - 1) / alignment * alignment))
        }
        return merge(widened)
    }

    static func union(_ lhs: [TBRawRowSpan], _ rhs: [TBRawRowSpan]) -> [TBRawRowSpan] {
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }
        return merge(lhs + rhs)
    }

    /// Cuts spans into chunks of at most `maxRows` rows (kept even).
    static func chunks(_ spans: [TBRawRowSpan], maxRows: Int = chunkRows) -> [TBRawRowSpan] {
        let step = max(2, maxRows & ~1)
        var result: [TBRawRowSpan] = []
        for span in spans {
            var start = span.start
            while start < span.end {
                let end = min(span.end, start + step)
                result.append(TBRawRowSpan(start: start, end: end))
                start = end
            }
        }
        return result
    }

    /// ScreenCaptureKit reports dirty rects relative to the captured content.
    /// It is not documented whether that is in points or in output pixels, so
    /// this converts them conservatively: rects that only make sense as
    /// pixels are used as they are; rects that fit the content size in points
    /// are sent in both readings. Sending a few extra rows is harmless,
    /// missing rows would leave stale pixels on the receiver. The same goes
    /// for a stream with fewer pixels than the content has points, and for
    /// rects in the content's own pixels (points times its scale factor)
    /// when the stream has a different size: those readings are added too.
    static func pixelRects(
        dirtyRects: [CGRect],
        contentSize: CGSize?,
        scaleFactor: Double?,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> [CGRect] {
        guard !dirtyRects.isEmpty, pixelWidth > 0, pixelHeight > 0 else { return dirtyRects }
        var factor = 1.0
        if let contentSize, contentSize.height > 0 {
            factor = Double(pixelHeight) / Double(contentSize.height)
        } else if let scaleFactor, scaleFactor > 0 {
            factor = scaleFactor
        }
        func scaled(by value: Double) -> [CGRect] {
            let scale = CGFloat(value)
            return dirtyRects.map {
                CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale)
            }
        }
        // Rects in the content's own pixels, when the stream isn't that size.
        var extra: [CGRect] = []
        if contentSize != nil, let scaleFactor, scaleFactor > 1.01, abs(factor / scaleFactor - 1) > 0.01 {
            extra = scaled(by: factor / scaleFactor)
        }
        // Stream smaller than the content: rects in points shrink with it.
        if factor < 0.99 { return dirtyRects + scaled(by: factor) + extra }
        guard factor > 1.01 else { return dirtyRects + extra }

        let pointWidth = Double(pixelWidth) / factor
        let pointHeight = Double(pixelHeight) / factor
        let fitPoints = dirtyRects.allSatisfy {
            Double($0.maxX) <= pointWidth + 1 && Double($0.maxY) <= pointHeight + 1
        }
        guard fitPoints else { return dirtyRects + extra }
        return dirtyRects + scaled(by: factor) + extra
    }
}

/// The numbers behind the latency setting. Pure functions, unit tested.
enum TBLatencyLimits {
    /// Balanced, encoder: besides any existing one-second ceiling, at most
    /// 1.5x the average over about three frames. VideoToolbox takes pairs of
    /// [bytes, seconds].
    static func encoderDataRateLimits(averageBitRate: Int, peakBitRate: Int?, frameRate: Int) -> [Double]? {
        guard averageBitRate > 0, frameRate > 0 else { return nil }
        let window = 3.0 / Double(frameRate)
        let burstBytes = Double(averageBitRate) / 8 * 1.5 * window
        var limits: [Double] = []
        if let peakBitRate { limits += [Double(peakBitRate) / 8, 1.0] }
        limits += [burstBytes, window]
        return limits
    }

    /// Changed rows: how much smaller a change is sent first. 1 = full size,
    /// 2 = half (a quarter of the data), 4 = quarter (a sixteenth).
    /// `seconds` is the estimated time to send the change at full size.
    static func rowScale(seconds: Double, frameInterval: Double, mode: TBLatencyMode) -> Int {
        guard seconds.isFinite, seconds > 0, frameInterval > 0 else { return 1 }
        switch mode {
        case .standard:
            return 1
        case .balanced:
            return seconds > 2 * frameInterval ? 2 : 1
        case .low:
            if seconds <= frameInterval { return 1 }
            return seconds / 4 > frameInterval ? 4 : 2
        }
    }

    /// Refinement: rows sent at reduced size are sent again at full size
    /// once nothing large has changed for this long.
    static func refineDelay(_ mode: TBLatencyMode) -> TimeInterval {
        mode == .low ? 0.1 : 0.05
    }

    /// Bytes of changed rows at full size: NV12 = 1.5 bytes per pixel,
    /// 10-bit RGB = 4 bytes per pixel.
    static func rowBytes(_ spans: [TBRawRowSpan], width: Int, rgb10: Bool) -> Int {
        let rows = spans.reduce(0) { $0 + $1.rows }
        return rgb10 ? rows * width * 4 : rows * width + rows / 2 * width
    }
}

enum TBRawDirtyRects {
    /// Changed areas of a ScreenCaptureKit frame in pixel coordinates, or nil
    /// if the frame carries no usable dirty-rect information (then the whole
    /// frame has to be sent).
    static func pixelRects(in sampleBuffer: CMSampleBuffer, pixelWidth: Int, pixelHeight: Int) -> [CGRect]? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawRects = info[SCStreamFrameInfo.dirtyRects] as? [Any] else {
            return nil
        }
        var rects: [CGRect] = []
        rects.reserveCapacity(rawRects.count)
        for value in rawRects {
            guard let dictionary = value as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else {
                return nil
            }
            rects.append(rect)
        }
        var contentSize: CGSize?
        if let dictionary = info[SCStreamFrameInfo.contentRect] as? NSDictionary,
           let contentRect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) {
            contentSize = contentRect.size
        }
        let scaleFactor = (info[SCStreamFrameInfo.scaleFactor] as? NSNumber)?.doubleValue
        return TBRawRegionPlanner.pixelRects(
            dirtyRects: rects,
            contentSize: contentSize,
            scaleFactor: scaleFactor,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
    }
}

/// Builds packet type 0x24 (changed rows of a raw NV12 frame) and, for
/// parallel data streams, type 0x26 parts (a frame sequence followed by a 0x24
/// payload). The wire format is documented in the Receiver's raw_regions.h.
enum TBRawRegionPacketBuilder {
    static let headerBytes = 14
    static let bandBytes = 13
    static let maxBands = 4096
    static let flagFullFrame: UInt8 = 0x01
    static let encodingRaw: UInt8 = 0
    static let encodingLZ4: UInt8 = 1
    /// Encoding bits 4-5: the band is carried at 1/2 (0x10) or 1/4 (0x20) size.
    static func scaleBits(_ scale: Int) -> UInt8 {
        switch scale {
        case 2: return 0x10
        case 4: return 0x20
        default: return 0
        }
    }
    static let formatNV12: UInt8 = 1
    /// 10-bit RGB as captured ('l10r'): 4 bytes per pixel, one plane.
    static let formatRGB10: UInt8 = 2

    struct Summary {
        var bands: Int
        var rows: Int
        var rawBytes: Int
        var wireBytes: Int
        /// 1, or 2 / 4 when the rows went out at reduced size.
        var scale: Int = 1
    }

    private struct Shared<T>: @unchecked Sendable {
        let value: T
    }

    private struct Chunk {
        var data: UnsafeMutableRawPointer?
        var length: Int
        var encoding: UInt8
    }

    /// One packet (type 0x24), as before parallel streams existed.
    static func makePacket(
        pixelBuffer: CVPixelBuffer,
        spans: [TBRawRowSpan],
        fullFrame: Bool,
        compress: Bool
    ) -> (packet: Data, summary: Summary)? {
        guard let built = makePackets(
            pixelBuffer: pixelBuffer,
            spans: spans,
            fullFrame: fullFrame,
            compress: compress,
            parts: 1,
            frameSequence: nil
        ), let packet = built.packets.first else { return nil }
        return (packet, built.summary)
    }

    /// Splits the changed rows into up to `parts` packets of similar size.
    /// With a `frameSequence` they are type 0x26 parts for parallel streams,
    /// otherwise a single type 0x24 packet. Accepts NV12 or 10-bit RGB
    /// ('l10r'). Returns nil if the pixel buffer is neither.
    static func makePackets(
        pixelBuffer: CVPixelBuffer,
        spans: [TBRawRowSpan],
        fullFrame: Bool,
        compress: Bool,
        parts: Int,
        frameSequence: UInt32?,
        scale requestedScale: Int = 1
    ) -> (packets: [Data], summary: Summary)? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        // Main plane: Y for NV12, the pixels for RGB10. Second plane: CbCr.
        let format: UInt8
        let width: Int
        let height: Int
        let yBase: UnsafeMutableRawPointer
        let yStride: Int
        let rowBytes: Int
        var uvBase: UnsafeMutableRawPointer?
        var uvStride = 0
        var uvRowBytes = 0
        if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_ARGB2101010LEPacked {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            format = formatRGB10
            width = CVPixelBufferGetWidth(pixelBuffer)
            height = CVPixelBufferGetHeight(pixelBuffer)
            yBase = base
            yStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            rowBytes = width * 4
        } else {
            guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2,
                  let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let chroma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return nil }
            format = formatNV12
            width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            yBase = base
            yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            rowBytes = width
            uvBase = chroma
            uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            uvRowBytes = width
            guard uvStride >= width, CVPixelBufferGetHeightOfPlane(pixelBuffer, 1) >= height / 2 else { return nil }
        }
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0, yStride >= rowBytes else { return nil }

        let clamped = spans.compactMap { span -> TBRawRowSpan? in
            let start = max(0, span.start) & ~1
            let end = min(height, span.end) & ~1
            return end > start ? TBRawRowSpan(start: start, end: end) : nil
        }
        let chunks = TBRawRegionPlanner.chunks(clamped)
        guard !chunks.isEmpty, chunks.count <= maxBands else { return nil }

        // Reduced size (latency setting): every band, the width and the
        // height must divide into whole NV12 row pairs at that size.
        var scale = requestedScale == 2 || requestedScale == 4 ? requestedScale : 1
        if scale > 1 {
            let alignment = 2 * scale
            if width % alignment != 0
                || chunks.contains(where: { $0.start % alignment != 0 || $0.rows % alignment != 0 }) {
                scale = 1
            }
        }
        let scaledRowBytes = rowBytes / scale
        let scaledUVRowBytes = uvRowBytes / scale
        let rawSizes = chunks.map { scaledRowBytes * ($0.rows / scale) + scaledUVRowBytes * ($0.rows / scale / 2) }
        let source = Shared(value: (
            y: UnsafeRawPointer(yBase), uv: uvBase.map { UnsafeRawPointer($0) },
            rowBytes: rowBytes, uvRowBytes: uvRowBytes, yStride: yStride, uvStride: uvStride,
            scale: scale, rgb10: format == formatRGB10
        ))
        let spansBox = Shared(value: chunks)

        // Reduced size: every `scale`-th pixel of every `scale`-th row (the
        // Receiver repeats them), main plane first, then CbCr pairs.
        @Sendable func packScaled(_ span: TBRawRowSpan, _ scale: Int, into destination: UnsafeMutableRawPointer) {
            let s = source.value
            let outRows = span.rows / scale
            if s.rgb10 {
                let outWidth = s.rowBytes / 4 / scale
                for row in 0..<outRows {
                    let src = (s.y + (span.start + row * scale) * s.yStride).assumingMemoryBound(to: UInt32.self)
                    let dst = (destination + row * outWidth * 4).assumingMemoryBound(to: UInt32.self)
                    for x in 0..<outWidth { dst[x] = src[x * scale] }
                }
                return
            }
            let outWidth = s.rowBytes / scale
            for row in 0..<outRows {
                let src = (s.y + (span.start + row * scale) * s.yStride).assumingMemoryBound(to: UInt8.self)
                let dst = (destination + row * outWidth).assumingMemoryBound(to: UInt8.self)
                for x in 0..<outWidth { dst[x] = src[x * scale] }
            }
            guard let uv = s.uv else { return }
            let uvDestination = destination + outWidth * outRows
            for row in 0..<(outRows / 2) {
                let src = (uv + (span.start / 2 + row * scale) * s.uvStride).assumingMemoryBound(to: UInt8.self)
                let dst = (uvDestination + row * outWidth).assumingMemoryBound(to: UInt8.self)
                for pair in 0..<(outWidth / 2) {
                    dst[2 * pair] = src[2 * pair * scale]
                    dst[2 * pair + 1] = src[2 * pair * scale + 1]
                }
            }
        }

        // Copies the rows of chunk `index` into `destination`, tightly packed:
        // main-plane rows, then (NV12 only) CbCr rows.
        @Sendable func pack(_ index: Int, into destination: UnsafeMutableRawPointer) {
            let s = source.value
            let span = spansBox.value[index]
            if s.scale > 1 {
                packScaled(span, s.scale, into: destination)
                return
            }
            if s.yStride == s.rowBytes {
                memcpy(destination, s.y + span.start * s.yStride, s.rowBytes * span.rows)
            } else {
                for row in 0..<span.rows {
                    memcpy(destination + row * s.rowBytes, s.y + (span.start + row) * s.yStride, s.rowBytes)
                }
            }
            guard let uv = s.uv, s.uvRowBytes > 0 else { return }
            let uvDestination = destination + s.rowBytes * span.rows
            let uvRows = span.rows / 2
            if s.uvStride == s.uvRowBytes {
                memcpy(uvDestination, uv + (span.start / 2) * s.uvStride, s.uvRowBytes * uvRows)
            } else {
                for row in 0..<uvRows {
                    memcpy(uvDestination + row * s.uvRowBytes, uv + (span.start / 2 + row) * s.uvStride, s.uvRowBytes)
                }
            }
        }

        // Compressed chunks are encoded first, because their sizes decide how
        // they are spread over the parts.
        var compressed: UnsafeMutableBufferPointer<Chunk>?
        var lengths = rawSizes
        var encodings = [UInt8](repeating: encodingRaw, count: chunks.count)
        if compress {
            let results = UnsafeMutableBufferPointer<Chunk>.allocate(capacity: chunks.count)
            results.initialize(repeating: Chunk(data: nil, length: 0, encoding: encodingRaw))
            let resultsBox = Shared(value: results)
            let sizesBox = Shared(value: rawSizes)
            DispatchQueue.concurrentPerform(iterations: chunks.count) { index in
                let rawSize = sizesBox.value[index]
                let packed = UnsafeMutableRawPointer.allocate(byteCount: rawSize, alignment: 16)
                pack(index, into: packed)
                let output = UnsafeMutableRawPointer.allocate(byteCount: rawSize, alignment: 16)
                let scratch = UnsafeMutableRawPointer.allocate(
                    byteCount: max(1, compression_encode_scratch_buffer_size(COMPRESSION_LZ4_RAW)),
                    alignment: 16
                )
                let written = compression_encode_buffer(
                    output.assumingMemoryBound(to: UInt8.self), rawSize,
                    packed.assumingMemoryBound(to: UInt8.self), rawSize,
                    scratch, COMPRESSION_LZ4_RAW
                )
                scratch.deallocate()
                if written > 0, written < rawSize {
                    packed.deallocate()
                    resultsBox.value[index] = Chunk(data: output, length: written, encoding: encodingLZ4)
                } else {
                    output.deallocate()
                    resultsBox.value[index] = Chunk(data: packed, length: rawSize, encoding: encodingRaw)
                }
            }
            for index in 0..<chunks.count {
                lengths[index] = results[index].length
                encodings[index] = results[index].encoding
            }
            compressed = results
        }

        // Spread the chunks over the parts, always onto the lightest one.
        let partCount = max(1, min(parts, chunks.count))
        var groups = [[Int]](repeating: [], count: partCount)
        var groupBytes = [Int](repeating: 0, count: partCount)
        for index in 0..<chunks.count {
            let lightest = groupBytes.indices.min { groupBytes[$0] < groupBytes[$1] } ?? 0
            groups[lightest].append(index)
            groupBytes[lightest] += lengths[index]
        }

        let prefix = frameSequence == nil ? 5 : 9
        var packets: [UnsafeMutableRawPointer] = []
        var packetSizes: [Int] = []
        var chunkTargets = [UnsafeMutableRawPointer?](repeating: nil, count: chunks.count)
        for (groupIndex, group) in groups.enumerated() {
            let tableBytes = headerBytes + bandBytes * group.count
            let size = prefix + tableBytes + groupBytes[groupIndex]
            let packet = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            packets.append(packet)
            packetSizes.append(size)

            func put32(_ value: Int, at offset: Int) {
                let v = UInt32(truncatingIfNeeded: value)
                packet.storeBytes(of: UInt8(truncatingIfNeeded: v >> 24), toByteOffset: offset, as: UInt8.self)
                packet.storeBytes(of: UInt8(truncatingIfNeeded: v >> 16), toByteOffset: offset + 1, as: UInt8.self)
                packet.storeBytes(of: UInt8(truncatingIfNeeded: v >> 8), toByteOffset: offset + 2, as: UInt8.self)
                packet.storeBytes(of: UInt8(truncatingIfNeeded: v), toByteOffset: offset + 3, as: UInt8.self)
            }
            func put8(_ value: UInt8, at offset: Int) {
                packet.storeBytes(of: value, toByteOffset: offset, as: UInt8.self)
            }
            put32(size - 4, at: 0)
            if let frameSequence {
                put8(TBMonitorPacketType.rawRegionsPart.rawValue, at: 4)
                put32(Int(frameSequence), at: 5)
            } else {
                put8(TBMonitorPacketType.rawRegions.rawValue, at: 4)
            }
            put8(format, at: prefix)
            put8(fullFrame ? flagFullFrame : 0, at: prefix + 1)
            put32(width, at: prefix + 2)
            put32(height, at: prefix + 6)
            put8(UInt8(truncatingIfNeeded: group.count >> 8), at: prefix + 10)
            put8(UInt8(truncatingIfNeeded: group.count), at: prefix + 11)
            // Part count, so the Receiver draws the frame only once all parts arrived.
            put8(frameSequence == nil ? 0 : UInt8(clamping: partCount), at: prefix + 12)
            put8(0, at: prefix + 13)
            var dataOffset = prefix + tableBytes
            for (slot, index) in group.enumerated() {
                let entry = prefix + headerBytes + slot * bandBytes
                put32(chunks[index].start, at: entry)
                put32(chunks[index].rows, at: entry + 4)
                put32(lengths[index], at: entry + 8)
                put8(encodings[index] | scaleBits(scale), at: entry + 12)
                chunkTargets[index] = packet + dataOffset
                dataOffset += lengths[index]
            }
        }

        // Fill in the chunk data.
        if let compressed {
            for index in 0..<chunks.count {
                if let data = compressed[index].data, let target = chunkTargets[index] {
                    memcpy(target, data, compressed[index].length)
                    data.deallocate()
                }
            }
            compressed.deallocate()
        } else {
            let targets = Shared(value: chunkTargets)
            DispatchQueue.concurrentPerform(iterations: chunks.count) { index in
                if let target = targets.value[index] {
                    pack(index, into: target)
                }
            }
        }

        let data = zip(packets, packetSizes).map { packet, size in
            Data(bytesNoCopy: packet, count: size, deallocator: .custom { pointer, _ in
                pointer.deallocate()
            })
        }
        let summary = Summary(
            bands: chunks.count,
            rows: chunks.reduce(0) { $0 + $1.rows },
            rawBytes: rawSizes.reduce(0, +),
            wireBytes: packetSizes.reduce(0, +),
            scale: scale
        )
        return (data, summary)
    }
}
