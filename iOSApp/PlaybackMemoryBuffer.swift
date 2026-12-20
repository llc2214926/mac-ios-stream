import Foundation

final class PlaybackMemoryBuffer: @unchecked Sendable {
    // shortcut: retain one contiguous offset window; add multi-range caching for frequent distant seeks.
    static let capacity = 100 * 1_024 * 1_024
    private static let segmentSize = 1 * 1_024 * 1_024
    private struct Segment {
        var offset: Int64
        var data: Data
    }

    private let lock = NSLock()
    private var segments: [Segment] = []
    private var byteCount = 0

    func read(from lower: Int64, through upper: Int64) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let first = segments.first, lower >= first.offset, upper >= lower else { return nil }
        let length = min(Int64(Self.segmentSize), upper - lower + 1)
        let limit = lower + length
        var cursor = lower
        var result = Data()
        for segment in segments {
            let end = segment.offset + Int64(segment.data.count)
            if end <= cursor { continue }
            if segment.offset > cursor { break }
            let next = min(limit, end)
            result.append(segment.data.subdata(in: Int(cursor - segment.offset)..<Int(next - segment.offset)))
            cursor = next
            if cursor == limit { return result }
        }
        return result.isEmpty ? nil : result
    }

    func store(_ data: Data, at position: Int64) {
        guard position >= 0, !data.isEmpty else { return }
        var incoming = data
        var incomingOffset = position
        if incoming.count > Self.capacity {
            let removed = incoming.count - Self.capacity
            incoming = Data(incoming.suffix(Self.capacity))
            let (offset, overflow) = incomingOffset.addingReportingOverflow(Int64(removed))
            guard !overflow else { return }
            incomingOffset = offset
        }
        let (incomingEnd, overflow) = incomingOffset.addingReportingOverflow(Int64(incoming.count))
        guard !overflow else { return }

        lock.lock()
        defer { lock.unlock() }
        guard let first = segments.first, let last = segments.last else {
            append(incoming, at: incomingOffset)
            trim(fromFront: true)
            return
        }
        let start = first.offset
        let end = last.offset + Int64(last.data.count)
        if incomingOffset > end || incomingEnd < start {
            segments.removeAll(keepingCapacity: true)
            byteCount = 0
            append(incoming, at: incomingOffset)
            trim(fromFront: true)
            return
        }
        if incomingOffset < start {
            let count = min(Int(start - incomingOffset), incoming.count)
            prepend(Data(incoming.prefix(count)), at: incomingOffset)
        }
        let currentEnd = segments[segments.count - 1].offset + Int64(segments[segments.count - 1].data.count)
        if incomingEnd > currentEnd {
            let suffixStart = Int(currentEnd - incomingOffset)
            append(Data(incoming.suffix(from: suffixStart)), at: currentEnd)
        }
        trim(fromFront: incomingOffset >= start)
    }

    func clear() {
        lock.lock()
        segments.removeAll(keepingCapacity: false)
        byteCount = 0
        lock.unlock()
    }

    private func append(_ data: Data, at offset: Int64) {
        var sourceOffset = 0
        var nextOffset = offset
        if let last = segments.indices.last {
            let lastEnd = segments[last].offset + Int64(segments[last].data.count)
            if lastEnd == nextOffset, segments[last].data.count < Self.segmentSize {
                let count = min(Self.segmentSize - segments[last].data.count, data.count)
                segments[last].data.append(data.subdata(in: 0..<count))
                byteCount += count
                sourceOffset = count
                nextOffset += Int64(count)
            }
        }
        while sourceOffset < data.count {
            let count = min(Self.segmentSize, data.count - sourceOffset)
            segments.append(Segment(offset: nextOffset, data: data.subdata(in: sourceOffset..<(sourceOffset + count))))
            byteCount += count
            sourceOffset += count
            nextOffset += Int64(count)
        }
    }

    private func prepend(_ data: Data, at offset: Int64) {
        var prefix: [Segment] = []
        var sourceOffset = 0
        var nextOffset = offset
        while sourceOffset < data.count {
            let count = min(Self.segmentSize, data.count - sourceOffset)
            prefix.append(Segment(offset: nextOffset, data: data.subdata(in: sourceOffset..<(sourceOffset + count))))
            sourceOffset += count
            nextOffset += Int64(count)
        }
        segments.insert(contentsOf: prefix, at: 0)
        byteCount += data.count
    }

    private func trim(fromFront: Bool) {
        while byteCount > Self.capacity {
            let excess = byteCount - Self.capacity
            let index = fromFront ? 0 : segments.count - 1
            let count = segments[index].data.count
            if count <= excess {
                byteCount -= count
                if fromFront { segments.removeFirst() }
                else { segments.removeLast() }
            } else {
                let amount = fromFront ? excess : count - excess
                if fromFront {
                    segments[index].data.removeSubrange(0..<amount)
                    segments[index].offset += Int64(amount)
                } else {
                    segments[index].data.removeSubrange(amount..<count)
                }
                byteCount -= excess
            }
        }
    }
}
