import Foundation

/// 多区间 LRU 内存缓存（上限 96 MiB）：
/// - 支持任意非对齐偏移写入（包括 MP4 末尾 moov / MKV 末尾 Cues 索引探测），块内连续区间自动合并；
/// - 固定文件首部（前 2 MiB）与尾部（末 4 MiB）元数据块免于淘汰，拖动进度条无需反复重拉索引。
final class PlaybackMemoryBuffer: @unchecked Sendable {
    static let capacity = 96 * 1_024 * 1_024
    private static let blockSize = 1 * 1_024 * 1_024
    private static let pinnedHeadBytes: Int64 = 2 * 1_024 * 1_024
    private static let pinnedTailBytes: Int64 = 4 * 1_024 * 1_024

    private struct Block {
        let index: Int64
        var startInBlock: Int
        var endInBlock: Int
        var data: Data // 长度恒等于 endInBlock - startInBlock
        var lastAccessTick: UInt64
        var pinned: Bool
    }

    private let lock = NSLock()
    private var blocks: [Int64: Block] = [:]
    private var totalBytes = 0
    private var tick: UInt64 = 0
    private var totalFileLength: Int64 = 0

    func setFileLength(_ length: Int64) {
        lock.lock()
        totalFileLength = max(0, length)
        let tailStartIndex = max(0, (totalFileLength - Self.pinnedTailBytes) / Int64(Self.blockSize))
        for key in blocks.keys {
            if key * Int64(Self.blockSize) < Self.pinnedHeadBytes || key >= tailStartIndex {
                blocks[key]?.pinned = true
            }
        }
        lock.unlock()
    }

    /// 读取从 `lower` 开始的连续已缓存字节（单次最多返回 1 MiB 切片）。
    func read(from lower: Int64, through upper: Int64) -> Data? {
        guard lower >= 0, upper >= lower else { return nil }
        lock.lock()
        defer { lock.unlock() }

        let blockIndex = lower / Int64(Self.blockSize)
        let offsetInBlock = Int(lower % Int64(Self.blockSize))
        guard var block = blocks[blockIndex],
              offsetInBlock >= block.startInBlock,
              offsetInBlock < block.endInBlock else {
            return nil
        }
        tick &+= 1
        block.lastAccessTick = tick
        blocks[blockIndex] = block

        let localStart = offsetInBlock - block.startInBlock
        let available = block.endInBlock - offsetInBlock
        let maxReadable = min(available, Int(min(Int64(Self.blockSize), upper - lower + 1)))
        guard maxReadable > 0 else { return nil }
        return block.data.subdata(in: localStart..<(localStart + maxReadable))
    }

    /// 写入从任意 `position` 开始的连续字节；支持块内任意起点创建、前后衔接与覆盖合并。
    func store(_ data: Data, at position: Int64) {
        guard position >= 0, !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        var cursor = position
        var sourceOffset = 0
        let blockLen = Int64(Self.blockSize)
        let tailStartIndex = totalFileLength > 0
            ? max(0, (totalFileLength - Self.pinnedTailBytes) / blockLen)
            : Int64.max

        while sourceOffset < data.count {
            let blockIndex = cursor / blockLen
            let startOffset = Int(cursor % blockLen)
            let take = min(Self.blockSize - startOffset, data.count - sourceOffset)
            let endOffset = startOffset + take
            let slice = data.subdata(in: sourceOffset..<(sourceOffset + take))

            tick &+= 1
            let isPinned = (cursor < Self.pinnedHeadBytes) || (blockIndex >= tailStartIndex)

            if var existing = blocks[blockIndex] {
                // 若新区间与已有区间重叠或紧邻，直接合并为单一连续区间；否则保留更大或更新的区间
                if endOffset >= existing.startInBlock && startOffset <= existing.endInBlock {
                    let mergedStart = min(existing.startInBlock, startOffset)
                    let mergedEnd = max(existing.endInBlock, endOffset)
                    var merged = Data(count: mergedEnd - mergedStart)
                    let oldDestRange = (existing.startInBlock - mergedStart)..<(existing.endInBlock - mergedStart)
                    merged.replaceSubrange(oldDestRange, with: existing.data)
                    let newDestRange = (startOffset - mergedStart)..<(endOffset - mergedStart)
                    merged.replaceSubrange(newDestRange, with: slice)

                    totalBytes += merged.count - existing.data.count
                    existing.startInBlock = mergedStart
                    existing.endInBlock = mergedEnd
                    existing.data = merged
                    existing.lastAccessTick = tick
                    existing.pinned = existing.pinned || isPinned
                    blocks[blockIndex] = existing
                } else if slice.count >= existing.data.count {
                    totalBytes += slice.count - existing.data.count
                    blocks[blockIndex] = Block(
                        index: blockIndex,
                        startInBlock: startOffset,
                        endInBlock: endOffset,
                        data: slice,
                        lastAccessTick: tick,
                        pinned: existing.pinned || isPinned
                    )
                }
            } else {
                blocks[blockIndex] = Block(
                    index: blockIndex,
                    startInBlock: startOffset,
                    endInBlock: endOffset,
                    data: slice,
                    lastAccessTick: tick,
                    pinned: isPinned
                )
                totalBytes += slice.count
            }

            cursor += Int64(take)
            sourceOffset += take
        }

        evictIfNeeded()
    }

    func clear() {
        lock.lock()
        blocks.removeAll(keepingCapacity: false)
        totalBytes = 0
        lock.unlock()
    }

    private func evictIfNeeded() {
        while totalBytes > Self.capacity, !blocks.isEmpty {
            let candidate = blocks.values
                .filter { !$0.pinned }
                .min(by: { $0.lastAccessTick < $1.lastAccessTick })
                ?? blocks.values.min(by: { $0.lastAccessTick < $1.lastAccessTick })
            guard let victim = candidate, let removed = blocks.removeValue(forKey: victim.index) else {
                break
            }
            totalBytes -= removed.data.count
        }
    }
}
