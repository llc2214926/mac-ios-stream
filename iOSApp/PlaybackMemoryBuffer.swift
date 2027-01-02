import Foundation

/// 多区间 LRU 内存缓存（上限 96 MiB）：
/// - 支持任意非对齐偏移写入（包括 MP4 末尾 moov / MKV 末尾 Cues 索引探测），块内连续区间自动合并；
/// - 固定文件首部（前 2 MiB）与尾部（末 4 MiB）元数据块免于淘汰，拖动进度条无需反复重拉索引。
final class PlaybackMemoryBuffer: @unchecked Sendable {
    static let capacity = 96 * 1_024 * 1_024
    private static let blockSize = 1 * 1_024 * 1_024
    private static let pinnedHeadBytes: Int64 = 2 * 1_024 * 1_024
    private static let pinnedTailBytes: Int64 = 4 * 1_024 * 1_024

    // 同一文件块的所有片段共用一份存储。锁内直接修改引用，避免取出字典值时触发 Data 写时复制。
    private final class Block {
        var data = Data(count: PlaybackMemoryBuffer.blockSize)
        var valid = IndexSet()
        var lastAccessTick: UInt64 = 0
    }

    private let lock = NSLock()
    private var blocks: [Int64: Block] = [:]
    private var tick: UInt64 = 0
    private var pinnedTail: Range<Int64> = 0..<0

    func setFileLength(_ length: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard length > 0 else {
            pinnedTail = 0..<0
            return
        }
        let size = Int64(Self.blockSize)
        let first = max(0, length - Self.pinnedTailBytes) / size
        pinnedTail = first..<((length - 1) / size + 1)
    }

    /// 只返回从 `lower` 起连续有效的字节，遇到缺口或块边界即停止。
    func read(from lower: Int64, through upper: Int64) -> Data? {
        guard lower >= 0, upper >= lower else { return nil }
        lock.lock()
        defer { lock.unlock() }

        let blockIndex = lower / Int64(Self.blockSize)
        let offset = Int(lower % Int64(Self.blockSize))
        let count = Int(min(upper - lower, Int64(Self.blockSize - offset - 1))) + 1
        guard let block = blocks[blockIndex],
              let range = block.valid.rangeView(of: offset..<(offset + count)).first,
              range.lowerBound == offset else { return nil }

        tick &+= 1
        block.lastAccessTick = tick
        return block.data.subdata(in: range)
    }

    /// 写入从任意 `position` 开始的连续字节；IndexSet 自动合并相邻或重叠的有效区间。
    func store(_ data: Data, at position: Int64) {
        guard position >= 0, !data.isEmpty, Int64(data.count - 1) <= Int64.max - position else { return }
        lock.lock()
        defer { lock.unlock() }

        var source = data.startIndex
        while source < data.endIndex {
            let cursor = position + Int64(source - data.startIndex)
            let blockIndex = cursor / Int64(Self.blockSize)
            let offset = Int(cursor % Int64(Self.blockSize))
            let take = min(Self.blockSize - offset, data.endIndex - source)
            let range = offset..<(offset + take)
            let block = blockForWrite(at: blockIndex)
            block.data.replaceSubrange(range, with: data[source..<(source + take)])
            block.valid.insert(integersIn: range)
            tick &+= 1
            block.lastAccessTick = tick
            source += take
        }
    }

    func clear() {
        lock.lock()
        blocks.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    private func isPinned(_ index: Int64) -> Bool {
        index * Int64(Self.blockSize) < Self.pinnedHeadBytes || pinnedTail.contains(index)
    }

    /// 按实际分配的整块计费；满额时复用最久未访问的非固定块，不临时分配第 97 块。
    private func blockForWrite(at index: Int64) -> Block {
        if let block = blocks[index] { return block }

        let block: Block
        if blocks.count >= Self.capacity / Self.blockSize,
           let victim = blocks.min(by: { lhs, rhs in
               let leftPinned = isPinned(lhs.key)
               let rightPinned = isPinned(rhs.key)
               if leftPinned != rightPinned { return !leftPinned }
               return lhs.value.lastAccessTick < rhs.value.lastAccessTick
           }) {
            blocks.removeValue(forKey: victim.key)
            block = victim.value
            block.valid.removeAll()
        } else {
            block = Block()
        }
        blocks[index] = block
        return block
    }
}
