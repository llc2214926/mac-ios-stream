import CoreServices
import CryptoKit
import Darwin
import Foundation

final class VideoIndex: @unchecked Sendable {
    private struct Identity: Equatable {
        let device: Int32
        let inode: UInt64
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }
    private struct Node {
        let identity: Identity
        var children: Set<String> = []
        var videos: [VideoCatalog.Entry] = []
        var positiveChildren = 0
        var hasVideo: Bool { !videos.isEmpty || positiveChildren > 0 }
    }
    private struct Scan {
        let identity: Identity
        let children: [String: Identity]
        let videos: [VideoCatalog.Entry]
    }
    private struct Frame {
        let path: String
        var descriptor: Int32
        var children: [String]
    }

    private var root: URL
    private let securityRoot: URL
    private let excludedDirectory: String
    private let output: URL
    private let key: SymmetricKey
    private let queue = DispatchQueue(label: "nearview.video-index", qos: .utility)
    private let stopLock = NSLock()
    private var stopped = false
    private var nodes: [String: Node] = [:]
    private var catalogPageCounts: [String: Int] = [:]
    private var stream: FSEventStreamRef?
    private var streamContext: Unmanaged<VideoIndex>?
    private var rootDescriptor: Int32 = -1
    private var hasSecurityScope = false
    private var debounce: DispatchWorkItem?
    private var dirty: Set<String> = []
    private var changedVideos: [String: Set<String>] = [:]
    private var changedVideoCount = 0
    private var needsFullScan = false
    private var needsRebuild = false
    private let onFailure: @Sendable (String) -> Void

    init(root: URL, assets: URL, payload: PairingPayload, onFailure: @escaping @Sendable (String) -> Void) {
        securityRoot = root
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        excludedDirectory = assets.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        output = assets.appendingPathComponent(VideoCatalog.assetsPath.last!, isDirectory: true)
        key = VideoCatalog.key(for: payload)
        self.onFailure = onFailure
    }

    func start() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    do {
                        try self.checkRunning()
                        self.hasSecurityScope = self.securityRoot.startAccessingSecurityScopedResource()
                        self.rootDescriptor = open(self.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard self.rootDescriptor >= 0 else { throw self.posixError() }
                        var canonicalPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                        let pathResult = canonicalPath.withUnsafeMutableBufferPointer {
                            fcntl(self.rootDescriptor, F_GETPATH, $0.baseAddress!)
                        }
                        guard pathResult == 0 else { throw self.posixError() }
                        let pathLength = canonicalPath.firstIndex(of: 0) ?? canonicalPath.endIndex
                        let canonical = String(decoding: canonicalPath[..<pathLength].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        self.root = URL(fileURLWithPath: canonical).standardizedFileURL
                        try self.observeChanges()
                        try self.rebuild()
                        continuation.resume()
                    } catch {
                        self.closeResources()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { self.stop() }
    }

    // 独立持有目录授权，直到后台读取退出后再清理会话文件。
    func stop(cleanup: @escaping @Sendable () -> Void = {}) {
        stopLock.withLock { stopped = true }
        queue.async {
            self.debounce?.cancel()
            self.debounce = nil
            self.closeResources()
            cleanup()
        }
    }

    private func checkRunning() throws {
        if stopLock.withLock({ stopped }) { throw CancellationError() }
    }

    private func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    private func closeResources() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        streamContext?.release()
        streamContext = nil
        if rootDescriptor >= 0 { close(rootDescriptor); rootDescriptor = -1 }
        if hasSecurityScope { securityRoot.stopAccessingSecurityScopedResource(); hasSecurityScope = false }
    }

    private func observeChanges() throws {
        let contextOwner = Unmanaged.passRetained(self)
        var context = FSEventStreamContext(version: 0, info: contextOwner.toOpaque(),
                                          retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let pointers = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let paths = (0..<count).map { String(cString: pointers[$0]) }
            let eventFlags = Array(UnsafeBufferPointer(start: flags, count: count))
            Unmanaged<VideoIndex>.fromOpaque(info).takeUnretainedValue().changed(paths: paths, flags: eventFlags)
        }
        let options = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents |
                                              kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root.path] as CFArray,
                                              FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, options) else {
            contextOwner.release()
            throw CocoaError(.fileReadUnknown)
        }
        self.streamContext = contextOwner
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else { throw CocoaError(.fileReadUnknown) }
    }
}

private extension VideoIndex {
    private func parent(of path: String) -> String {
        guard let separator = path.lastIndex(of: "/") else { return "" }
        return String(path[..<separator])
    }

    private func openDirectory(_ path: String) throws -> Int32 {
        try checkRunning()
        var descriptor = dup(rootDescriptor)
        guard descriptor >= 0 else { throw posixError() }
        for component in path.split(separator: "/") {
            let next = openat(descriptor, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(descriptor)
            guard next >= 0 else { throw posixError() }
            descriptor = next
        }
        return descriptor
    }

    private func scan(_ descriptor: Int32, path: String) throws -> Scan {
        try checkRunning()
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        let copied = dup(descriptor)
        guard copied >= 0 else { throw posixError() }
        guard let directory = fdopendir(copied) else { close(copied); throw posixError() }
        defer { closedir(directory) }
        rewinddir(directory)
        var children: [String: Identity] = [:]
        var videos: [VideoCatalog.Entry] = []
        while true {
            try checkRunning()
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw posixError() }
                break
            }
            var entry = item.pointee
            let name = withUnsafePointer(to: &entry.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) { String(validatingCString: $0) }
            }
            guard let name, VideoCatalog.validName(name), entry.d_type != UInt8(DT_LNK) else { continue }
            let video = VideoCatalog.isVideo(name)
            guard entry.d_type == UInt8(DT_DIR) || entry.d_type == UInt8(DT_UNKNOWN) || video else { continue }
            var metadata = stat()
            guard fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw posixError()
            }
            let type = metadata.st_mode & mode_t(S_IFMT)
            if type == mode_t(S_IFDIR) {
                let child = path.isEmpty ? name : path + "/" + name
                guard root.appendingPathComponent(child).path != excludedDirectory else { continue }
                children[child] = Identity(metadata)
            } else if type == mode_t(S_IFREG), video {
                videos.append(VideoCatalog.Entry(name: name, isDirectory: false, size: UInt64(exactly: metadata.st_size)))
            }
        }
        return Scan(identity: Identity(info), children: children, videos: videos)
    }

    private func rebuild() throws {
        try checkRunning()
        // 根目录被替换时不沿用旧文件描述符发布另一棵树。
        var current = stat(), opened = stat()
        guard lstat(root.path, &current) == 0, fstat(rootDescriptor, &opened) == 0,
              Identity(current) == Identity(opened), current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        if FileManager.default.fileExists(atPath: output.path) { try FileManager.default.removeItem(at: output) }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        nodes.removeAll(keepingCapacity: true)
        catalogPageCounts.removeAll(keepingCapacity: true)
        try buildSubtree("")
    }

    private func buildSubtree(_ rootPath: String) throws {
        let descriptor = try openDirectory(rootPath)
        let result: Scan
        do { result = try scan(descriptor, path: rootPath) } catch { close(descriptor); throw error }
        nodes[rootPath] = Node(identity: result.identity, children: Set(result.children.keys), videos: result.videos)
        var stack = [Frame(path: rootPath, descriptor: descriptor, children: Array(result.children.keys))]
        defer { for frame in stack where frame.descriptor >= 0 { close(frame.descriptor) } }
        while !stack.isEmpty {
            try checkRunning()
            if let path = stack[stack.count - 1].children.popLast() {
                let name = (path as NSString).lastPathComponent
                if stack[stack.count - 1].descriptor < 0 {
                    stack[stack.count - 1].descriptor = try openDirectory(stack.last!.path)
                }
                let child = openat(stack.last!.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw posixError() }
                let result: Scan
                do { result = try scan(child, path: path) } catch { close(child); throw error }
                nodes[path] = Node(identity: result.identity, children: Set(result.children.keys), videos: result.videos)
                stack.append(Frame(path: path, descriptor: child, children: Array(result.children.keys)))
                if stack.count > 32, stack[stack.count - 33].descriptor >= 0 {
                    close(stack[stack.count - 33].descriptor)
                    stack[stack.count - 33].descriptor = -1
                }
            } else {
                let frame = stack.removeLast()
                if frame.descriptor >= 0 { close(frame.descriptor) }
                guard var node = nodes[frame.path] else { continue }
                node.positiveChildren = node.children.reduce(0) { $0 + (nodes[$1]?.hasVideo == true ? 1 : 0) }
                nodes[frame.path] = node
                try publish(frame.path)
            }
        }
    }

    private func prune(_ path: String) {
        var stack = [path]
        while let path = stack.popLast() {
            guard let node = nodes.removeValue(forKey: path) else { continue }
            stack.append(contentsOf: node.children)
            removeCatalog(path)
        }
    }

    private func refreshVideos(_ names: Set<String>, in path: String, affected: inout Set<String>) throws {
        guard var node = nodes[path] else { return }
        let descriptor = try openDirectory(path)
        defer { close(descriptor) }
        let wasPositive = node.hasVideo
        for name in names {
            guard VideoCatalog.validName(name) else { continue }
            var info = stat()
            if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), VideoCatalog.isVideo(name) {
                let entry = VideoCatalog.Entry(name: name, isDirectory: false, size: UInt64(exactly: info.st_size))
                if let index = node.videos.firstIndex(where: { $0.name == name }) { node.videos[index] = entry }
                else { node.videos.append(entry) }
                } else {
                node.videos.removeAll { $0.name == name }
                }
            } else if errno == ENOENT || errno == ENOTDIR {
                node.videos.removeAll { $0.name == name }
            } else {
                throw posixError()
            }
        }
        nodes[path] = node
        affected.insert(path)
        var childPath = path
        var childPositive = wasPositive
        var parentPositive = node.hasVideo
        while !childPath.isEmpty, childPositive != parentPositive {
            let parentPath = parent(of: childPath)
            guard var parent = nodes[parentPath] else { break }
            let oldPositive = parent.hasVideo
            parent.positiveChildren += parentPositive ? 1 : -1
            nodes[parentPath] = parent
            affected.insert(parentPath)
            childPath = parentPath
            childPositive = oldPositive
            parentPositive = parent.hasVideo
        }
    }

    private func refresh(_ path: String, affected: inout Set<String>) throws {
        guard let previous = nodes[path] else { return }
        let descriptor = try openDirectory(path)
        defer { close(descriptor) }
        let result = try scan(descriptor, path: path)
        for child in previous.children {
            if result.children[child] == nil || nodes[child]?.identity != result.children[child] { prune(child) }
        }
        for child in result.children.keys where nodes[child] == nil { try buildSubtree(child) }
        let positive = result.children.keys.reduce(0) { $0 + (nodes[$1]?.hasVideo == true ? 1 : 0) }
        let node = Node(identity: result.identity, children: Set(result.children.keys), videos: result.videos, positiveChildren: positive)
        nodes[path] = node
        affected.insert(path)
        var childPath = path
        var wasPositive = previous.hasVideo
        var isPositive = node.hasVideo
        while !childPath.isEmpty, wasPositive != isPositive {
            let parentPath = parent(of: childPath)
            guard var parent = nodes[parentPath] else { break }
            let oldPositive = parent.hasVideo
            parent.positiveChildren += isPositive ? 1 : -1
            nodes[parentPath] = parent
            affected.insert(parentPath)
            childPath = parentPath
            wasPositive = oldPositive
            isPositive = parent.hasVideo
        }
    }

    private func removeCatalog(_ path: String) {
        let pages = catalogPageCounts.removeValue(forKey: path) ?? 1
        for page in 0..<pages {
            try? FileManager.default.removeItem(at: output.appendingPathComponent(VideoCatalog.fileName(for: path, offset: page * VideoCatalog.pageSize)))
        }
    }

    private func publish(_ path: String) throws {
        try checkRunning()
        guard let node = nodes[path] else { return }
        guard path.isEmpty || node.hasVideo else {
            removeCatalog(path)
            return
        }
        let folders = node.children.compactMap { child -> VideoCatalog.Entry? in
            guard nodes[child]?.hasVideo == true else { return nil }
            return VideoCatalog.Entry(name: (child as NSString).lastPathComponent, isDirectory: true, size: nil)
        }
        let entries = folders + node.videos
        let pageCount = max(1, (entries.count + VideoCatalog.pageSize - 1) / VideoCatalog.pageSize)
        let snapshotID = UUID()
        // 先写后续页，避免首屏先宣告尚不存在的页面。
        for page in (0..<pageCount).reversed() {
            let offset = page * VideoCatalog.pageSize
            let end = min(offset + VideoCatalog.pageSize, entries.count)
            let nextOffset = end < entries.count ? end : nil
            let catalog = VideoCatalog(entries: Array(entries[offset..<end]), nextOffset: nextOffset, snapshotID: snapshotID)
            let data = try catalog.encrypted(using: key, path: path, offset: offset)
            let destination = output.appendingPathComponent(VideoCatalog.fileName(for: path, offset: offset))
            try stopLock.withLock {
                if stopped { throw CancellationError() }
                try data.write(to: destination, options: .atomic)
            }
        }
        let previousPageCount = catalogPageCounts[path] ?? pageCount
        if pageCount < previousPageCount {
            for page in pageCount..<previousPageCount {
                try? FileManager.default.removeItem(at: output.appendingPathComponent(VideoCatalog.fileName(for: path, offset: page * VideoCatalog.pageSize)))
            }
        }
        catalogPageCounts[path] = pageCount
    }
}


private extension VideoIndex {
    func changed(paths: [String], flags: [FSEventStreamEventFlags]) {
        guard !stopLock.withLock({ stopped }) else { return }
        let dropped = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs |
                                             kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
                                             kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount |
                                             kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagEventIdsWrapped)
        for (path, flag) in zip(paths, flags) {
            let eventPath = URL(fileURLWithPath: path).standardizedFileURL.path
            let normalized: String
            if root.path.hasPrefix("/private/"), !eventPath.hasPrefix("/private/") {
                normalized = "/private" + eventPath
            } else if !root.path.hasPrefix("/private/"), eventPath.hasPrefix("/private/") {
                normalized = String(eventPath.dropFirst("/private".count))
            } else {
                normalized = eventPath
            }
            guard normalized != excludedDirectory, !normalized.hasPrefix(excludedDirectory + "/") else { continue }
            if flag & dropped != 0 { needsFullScan = true }
            if needsFullScan || dirty.count >= 2_048 { needsFullScan = true; dirty.removeAll(); continue }
            guard normalized == root.path || normalized.hasPrefix(root.path + "/") else { continue }
            let relative = normalized == root.path ? "" : String(normalized.dropFirst(root.path.count + 1))
            var knownParent = parent(of: relative)
            while !knownParent.isEmpty, nodes[knownParent] == nil { knownParent = parent(of: knownParent) }
            let isDirectory = flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0
            let renamed = flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed) != 0
            if isDirectory || renamed || flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile) == 0 {
                dirty.insert(knownParent)
                if isDirectory, nodes[relative] != nil { dirty.insert(relative) }
                continue
            }
            let name = (relative as NSString).lastPathComponent
            guard VideoCatalog.isVideo(name), nodes[knownParent] != nil else {
                if nodes[knownParent] == nil, !knownParent.isEmpty { dirty.insert(knownParent) }
                continue
            }
            var names = changedVideos[knownParent, default: []]
            if names.insert(name).inserted { changedVideoCount += 1 }
            changedVideos[knownParent] = names
            if changedVideoCount >= 2_048 { needsFullScan = true; dirty.removeAll(); changedVideos.removeAll(); break }
        }
        guard debounce == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.applyChanges() }
        debounce = work
        queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
    }

    func applyChanges() {
        debounce = nil
        let paths = dirty
        let videoChanges = changedVideos
        let full = needsFullScan || needsRebuild
        dirty.removeAll(keepingCapacity: true)
        changedVideos.removeAll(keepingCapacity: true)
        changedVideoCount = 0
        needsFullScan = false
        do {
            try checkRunning()
            if full {
                try rebuild()
            } else {
                var affected: Set<String> = []
                for path in paths.sorted(by: { $0.count < $1.count }) where nodes[path] != nil {
                    try refresh(path, affected: &affected)
                }
                for (parent, names) in videoChanges where !paths.contains(parent) {
                    try refreshVideos(names, in: parent, affected: &affected)
                }
                for path in affected.sorted(by: { $0.count > $1.count }) where nodes[path] != nil { try publish(path) }
            }
            needsRebuild = false
        } catch is CancellationError {
            return
        } catch {
            // 读取失败不能当作空目录；撤回旧快照，下一次变动重新协调。
            needsRebuild = true
            try? FileManager.default.removeItem(at: output)
            onFailure("视频目录暂时无法更新：" + error.localizedDescription)
        }
    }
}