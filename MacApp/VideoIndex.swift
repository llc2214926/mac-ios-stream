import CoreServices
import Darwin
import Foundation
import UniformTypeIdentifiers

struct OpenedVideoFile: Sendable {
    let descriptor: Int32
    let size: Int64
    let etag: String
    let contentType: String
}

enum VideoFileAccessError: Error {
    case notFound
    case forbidden
}

/// 纯内存实时视频目录索引 + 安全 openat 文件访问器：
/// - 免除磁盘临时 .bin 文件与重复 AES 加解密开销，毫秒级响应目录查询；
/// - 过滤隐藏目录与 macOS `._` 资源分叉伪视频文件，杜绝误点损坏条目；
/// - 基于目录文件描述符与 `O_NOFOLLOW` 安全打开视频文件，彻底替代外部 dufs 进程。
final class VideoIndex: @unchecked Sendable {
    fileprivate struct Identity: Equatable {
        let device: Int32
        let inode: UInt64
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }

    fileprivate struct Node {
        let identity: Identity
        var children: Set<String> = []
        var videos: [VideoCatalog.Entry] = []
        var positiveChildren = 0
        var hasVideo: Bool { !videos.isEmpty || positiveChildren > 0 }
    }

    fileprivate struct Scan {
        let identity: Identity
        let children: [String: Identity]
        let videos: [VideoCatalog.Entry]
    }

    fileprivate struct Frame {
        let path: String
        var descriptor: Int32
        var children: [String]
    }

    struct PublishedDirectory: Sendable {
        let pages: [Int: Data]
        let hasMultiplePages: Bool
    }

    let catalogSessionID = UUID()
    private var root: URL
    private let securityRoot: URL
    private let queue = DispatchQueue(label: "nearview.video-index", qos: .utility)
    private let stateLock = NSLock()
    private var stopped = false
    private var rootDescriptor: Int32 = -1
    private var currentRootID: String?
    private var hasSecurityScope = false

    private var nodes: [String: Node] = [:]
    private var published: [String: PublishedDirectory] = [:]
    private var existingPaths: Set<String> = []
    private static let emptyCatalogData: Data = (try? JSONEncoder().encode(VideoCatalog(entries: []))) ?? Data()
    private var currentRevision: UInt64 = 1

    private var stream: FSEventStreamRef?
    private var streamContext: Unmanaged<VideoIndex>?
    private var debounce: DispatchWorkItem?
    private var dirty: Set<String> = []
    private var changedVideos: [String: Set<String>] = [:]
    private var changedVideoCount = 0
    private var needsFullScan = false
    private var needsRebuild = false
    private let onFailure: @Sendable (String) -> Void

    init(root: URL, onFailure: @escaping @Sendable (String) -> Void) {
        self.securityRoot = root
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        self.onFailure = onFailure
    }

    var rootID: String? {
        stateLock.withLock { stopped ? nil : currentRootID }
    }

    var revision: UInt64 {
        stateLock.withLock { currentRevision }
    }

    func catalogPage(path: String, offset: Int, offsetProvided: Bool) -> (data: Data, requiresPaginationUpgrade: Bool, revision: UInt64)? {
        stateLock.withLock {
            guard !stopped else { return nil }
            if let directory = published[path], let page = directory.pages[offset] {
                return (page, !offsetProvided && directory.hasMultiplePages, currentRevision)
            }
            // 若用户当前停留在某个真实存在的子目录，而该目录下的视频刚被移空，返回空目录而非 404
            if offset == 0, existingPaths.contains(path), !Self.emptyCatalogData.isEmpty {
                return (Self.emptyCatalogData, false, currentRevision)
            }
            return nil
        }
    }

    /// Open media only beneath the selected shared root; symlinks and path traversal are rejected.
    func openVideoFile(relativeComponents: [String]) throws -> OpenedVideoFile {
        try openFile(relativeComponents: relativeComponents, isSubtitle: false)
    }

    func openSubtitleFile(relativeComponents: [String]) throws -> OpenedVideoFile {
        try openFile(relativeComponents: relativeComponents, isSubtitle: true)
    }

    func subtitleCatalog(forVideoComponents components: [String]) throws -> SubtitleCatalog {
        guard let videoName = components.last, VideoCatalog.isVideo(videoName),
              components.allSatisfy(VideoCatalog.validName) else {
            throw VideoFileAccessError.notFound
        }
        let video = try openVideoFile(relativeComponents: components)
        close(video.descriptor)

        let directoryPath = components.dropLast().joined(separator: "/")
        let descriptor = try openDirectory(directoryPath)
        defer { close(descriptor) }
        let directory = try directoryStream(descriptor)
        defer { closedir(directory) }

        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw posixError() }
                break
            }
            var entry = item.pointee
            guard let name = withUnsafePointer(to: &entry.d_name, { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }), VideoCatalog.subtitleVariantSuffix(videoName: videoName, subtitleName: name) != nil,
               entry.d_type != UInt8(DT_LNK) else { continue }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_size > 0, info.st_size <= SubtitleCatalog.maximumFileBytes else { continue }
            if names.count < SubtitleCatalog.maximumCandidateNames {
                names.append(name)
            } else if let last = names.max(by: { $0.localizedStandardCompare($1) == .orderedAscending }),
                      name.localizedStandardCompare(last) == .orderedAscending,
                      let lastIndex = names.firstIndex(of: last) {
                names[lastIndex] = name
            }
        }
        names.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        return SubtitleCatalog.matching(videoName: videoName, siblingNames: names)
    }

    private func openFile(relativeComponents: [String], isSubtitle: Bool) throws -> OpenedVideoFile {
        guard !relativeComponents.isEmpty,
              let fileName = relativeComponents.last,
              (isSubtitle ? VideoCatalog.isSubtitle(fileName) : VideoCatalog.isVideo(fileName)),
              relativeComponents.allSatisfy(VideoCatalog.validName) else {
            throw VideoFileAccessError.notFound
        }

        let baseFD = stateLock.withLock { () -> Int32 in
            guard !stopped, rootDescriptor >= 0 else { return -1 }
            return dup(rootDescriptor)
        }
        guard baseFD >= 0 else { throw VideoFileAccessError.notFound }

        var dirFD = baseFD
        for folder in relativeComponents.dropLast() {
            let next = openat(dirFD, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(dirFD)
            guard next >= 0 else { throw VideoFileAccessError.notFound }
            dirFD = next
        }

        let fileFD = openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        close(dirFD)
        guard fileFD >= 0 else { throw VideoFileAccessError.notFound }

        var info = stat()
        guard fstat(fileFD, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size > 0,
              !isSubtitle || info.st_size <= SubtitleCatalog.maximumFileBytes else {
            close(fileFD)
            throw VideoFileAccessError.notFound
        }

        if !isSubtitle { _ = fcntl(fileFD, F_RDAHEAD, 1) }
        let ext = (fileName as NSString).pathExtension.lowercased()
        return OpenedVideoFile(
            descriptor: fileFD,
            size: Int64(info.st_size),
            etag: NearviewSourceVersion.fromStat(info),
            contentType: Self.mimeType(forExtension: ext)
        )
    }

    private static func mimeType(forExtension ext: String) -> String {
        if let utType = UTType(filenameExtension: ext), let preferred = utType.preferredMIMEType {
            return preferred
        }
        switch ext {
        case "mkv": return "video/x-matroska"
        case "rmvb", "rm": return "application/vnd.rn-realmedia-vbr"
        case "flv", "f4v": return "video/x-flv"
        case "ts", "mts", "m2ts", "m2t": return "video/mp2t"
        case "webm": return "video/webm"
        case "avi", "divx": return "video/x-msvideo"
        case "wmv", "asf": return "video/x-ms-wmv"
        default: return "application/octet-stream"
        }
    }

    func start() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    do {
                        try self.checkRunning()
                        self.hasSecurityScope = self.securityRoot.startAccessingSecurityScopedResource()
                        let openedFD = open(self.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard openedFD >= 0 else { throw self.posixError() }
                        self.stateLock.withLock { self.rootDescriptor = openedFD }

                        var canonicalPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                        let pathResult = canonicalPath.withUnsafeMutableBufferPointer {
                            fcntl(openedFD, F_GETPATH, $0.baseAddress!)
                        }
                        guard pathResult == 0 else { throw self.posixError() }
                        let pathLength = canonicalPath.firstIndex(of: 0) ?? canonicalPath.endIndex
                        let canonical = String(
                            decoding: canonicalPath[..<pathLength].map { UInt8(bitPattern: $0) },
                            as: UTF8.self
                        )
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

    func stop(cleanup: @escaping @Sendable () -> Void = {}) {
        stateLock.withLock { stopped = true }
        queue.async {
            self.debounce?.cancel()
            self.debounce = nil
            self.closeResources()
            cleanup()
        }
    }

    private func checkRunning() throws {
        if stateLock.withLock({ stopped }) { throw CancellationError() }
    }

    private func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private func closeResources() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        streamContext?.release()
        streamContext = nil
        let fdToClose = stateLock.withLock { () -> Int32 in
            let current = rootDescriptor
            rootDescriptor = -1
            currentRootID = nil
            published.removeAll()
            existingPaths.removeAll()
            return current
        }
        if fdToClose >= 0 {
            close(fdToClose)
        }
        nodes.removeAll()
        if hasSecurityScope {
            securityRoot.stopAccessingSecurityScopedResource()
            hasSecurityScope = false
        }
    }

    private func observeChanges() throws {
        let contextOwner = Unmanaged.passRetained(self)
        var context = FSEventStreamContext(
            version: 0,
            info: contextOwner.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let pointers = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let paths = (0..<count).map { String(cString: pointers[$0]) }
            let eventFlags = Array(UnsafeBufferPointer(start: flags, count: count))
            Unmanaged<VideoIndex>.fromOpaque(info).takeUnretainedValue().changed(paths: paths, flags: eventFlags)
        }
        let options = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
        )
        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.3,
            options
        ) else {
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
    func parent(of path: String) -> String {
        guard let separator = path.lastIndex(of: "/") else { return "" }
        return String(path[..<separator])
    }

    static let unavailableEntryErrors: Set<Int32> = [ENOENT, ENOTDIR, EACCES, EPERM, ELOOP]

    func canSkip(_ error: Error, at path: String) -> Bool {
        let value = error as NSError
        guard !path.isEmpty, value.domain == NSPOSIXErrorDomain, let code = Int32(exactly: value.code) else { return false }
        return Self.unavailableEntryErrors.contains(code)
    }

    func openDirectory(_ path: String) throws -> Int32 {
        try checkRunning()
        let baseFD = stateLock.withLock { rootDescriptor >= 0 ? dup(rootDescriptor) : -1 }
        guard baseFD >= 0 else { throw posixError() }
        var descriptor = baseFD
        for component in path.split(separator: "/") {
            let parentFD = descriptor
            defer { close(parentFD) }
            descriptor = openat(parentFD, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw posixError() }
        }
        return descriptor
    }

    // dup 共享目录偏移；每个索引或字幕枚举都需要自己的读游标。
    func directoryStream(_ descriptor: Int32) throws -> UnsafeMutablePointer<DIR> {
        let streamFD = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard streamFD >= 0 else { throw posixError() }
        guard let directory = fdopendir(streamFD) else {
            let error = posixError()
            close(streamFD)
            throw error
        }
        return directory
    }

    func scan(_ descriptor: Int32, path: String) throws -> Scan {
        try checkRunning()
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        let directory = try directoryStream(descriptor)
        defer { closedir(directory) }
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
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }
            // 排除所有 `.` 开头的隐藏文件/目录（如 .DS_Store、.Trash、._AppleDouble 资源分叉）与符号链接
            guard let name, VideoCatalog.validName(name), entry.d_type != UInt8(DT_LNK) else { continue }
            let video = VideoCatalog.isVideo(name)
            guard entry.d_type == UInt8(DT_DIR) || entry.d_type == UInt8(DT_UNKNOWN) || video else { continue }

            var fileStat = stat()
            guard fstatat(descriptor, name, &fileStat, AT_SYMLINK_NOFOLLOW) == 0 else {
                if Self.unavailableEntryErrors.contains(errno) { continue }
                throw posixError()
            }
            let type = fileStat.st_mode & mode_t(S_IFMT)
            if type == mode_t(S_IFDIR) {
                let child = path.isEmpty ? name : path + "/" + name
                children[child] = Identity(fileStat)
            } else if type == mode_t(S_IFREG), video, fileStat.st_size > 0 {
                videos.append(VideoCatalog.Entry(
                    name: name,
                    isDirectory: false,
                    size: UInt64(exactly: fileStat.st_size),
                    modifiedAt: Int64(fileStat.st_mtimespec.tv_sec)
                ))
            }
        }
        return Scan(identity: Identity(info), children: children, videos: videos)
    }

    func validateRoot() throws -> Identity {
        try checkRunning()
        let baseFD = stateLock.withLock { rootDescriptor }
        var current = stat(), opened = stat()
        guard baseFD >= 0,
              lstat(root.path, &current) == 0,
              fstat(baseFD, &opened) == 0,
              Identity(current) == Identity(opened),
              current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return Identity(opened)
    }

    func rebuild() throws {
        let identity = try validateRoot()
        nodes.removeAll(keepingCapacity: true)
        var staged: [String: PublishedDirectory] = [:]
        try buildSubtree("", into: &staged)
        let knownPaths = Set(nodes.keys)
        stateLock.withLock {
            currentRootID = "\(identity.device)-\(identity.inode)"
            published = staged
            existingPaths = knownPaths
            currentRevision &+= 1
        }
    }

    func makeFrame(_ path: String, parentFD: Int32? = nil) throws -> Frame? {
        do {
            let descriptor: Int32
            if let parentFD {
                let name = (path as NSString).lastPathComponent
                descriptor = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { throw posixError() }
            } else {
                descriptor = try openDirectory(path)
            }
            let result: Scan
            do { result = try scan(descriptor, path: path) } catch { close(descriptor); throw error }
            nodes[path] = Node(identity: result.identity, videos: result.videos)
            return Frame(path: path, descriptor: descriptor, children: Array(result.children.keys))
        } catch where canSkip(error, at: path) {
            return nil
        }
    }

    func buildSubtree(_ rootPath: String, into staged: inout [String: PublishedDirectory]) throws {
        guard let first = try makeFrame(rootPath) else { return }
        var stack = [first]
        defer { for frame in stack where frame.descriptor >= 0 { close(frame.descriptor) } }

        while !stack.isEmpty {
            try checkRunning()
            if let path = stack[stack.count - 1].children.popLast() {
                let parentPath = stack.last!.path
                if stack[stack.count - 1].descriptor < 0 {
                    do {
                        stack[stack.count - 1].descriptor = try openDirectory(parentPath)
                    } catch where canSkip(error, at: parentPath) {
                        stack.removeLast()
                        var discarded: Set<String> = []
                        prune(parentPath, removed: &discarded, staged: &staged)
                        continue
                    }
                }
                guard let child = try makeFrame(path, parentFD: stack.last!.descriptor) else { continue }
                stack.append(child)
                if stack.count > 32, stack[stack.count - 33].descriptor >= 0 {
                    close(stack[stack.count - 33].descriptor)
                    stack[stack.count - 33].descriptor = -1
                }
            } else {
                let frame = stack.removeLast()
                if frame.descriptor >= 0 { close(frame.descriptor) }
                guard var node = nodes[frame.path] else { continue }
                // 子树扫描完成后才加入父节点，避免留下不可读或已移走的目录。
                if let parent = stack.last { nodes[parent.path]?.children.insert(frame.path) }
                node.positiveChildren = node.children.reduce(0) { $0 + (nodes[$1]?.hasVideo == true ? 1 : 0) }
                nodes[frame.path] = node
                if let encoded = try encodeDirectory(frame.path) {
                    staged[frame.path] = encoded
                } else {
                    staged.removeValue(forKey: frame.path)
                }
            }
        }
    }

    func prune(_ path: String, removed: inout Set<String>, staged: inout [String: PublishedDirectory]) {
        var stack = [path]
        while let current = stack.popLast() {
            guard let node = nodes.removeValue(forKey: current) else { continue }
            stack.append(contentsOf: node.children)
            staged.removeValue(forKey: current)
            removed.insert(current)
        }
    }

    func refreshVideos(_ names: Set<String>, in path: String, descriptor: Int32, affected: inout Set<String>) throws {
        guard let previous = nodes[path] else { return }
        var node = previous
        for name in names {
            guard VideoCatalog.validName(name) else { continue }
            var info = stat()
            if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), VideoCatalog.isVideo(name), info.st_size > 0 {
                    let entry = VideoCatalog.Entry(
                        name: name,
                        isDirectory: false,
                        size: UInt64(exactly: info.st_size),
                        modifiedAt: Int64(info.st_mtimespec.tv_sec)
                    )
                    if let index = node.videos.firstIndex(where: { $0.name == name }) {
                        node.videos[index] = entry
                    } else {
                        node.videos.append(entry)
                    }
                } else {
                    node.videos.removeAll { $0.name == name }
                }
            } else if Self.unavailableEntryErrors.contains(errno) {
                node.videos.removeAll { $0.name == name }
            } else {
                throw posixError()
            }
        }
        guard node.videos != previous.videos else { return }
        nodes[path] = node
        affected.insert(path)
        propagatePositivity(from: path, wasPositive: previous.hasVideo, isPositive: node.hasVideo, affected: &affected)
    }

    func refresh(
        _ initialPath: String, videos: Set<String>? = nil,
        affected: inout Set<String>, removed: inout Set<String>, staged: inout [String: PublishedDirectory]
    ) throws {
        var path = initialPath
        while let previous = nodes[path] {
            let result: Scan
            do {
                let descriptor = try openDirectory(path)
                defer { close(descriptor) }
                if let videos, path == initialPath {
                    var info = stat()
                    guard fstat(descriptor, &info) == 0 else { throw posixError() }
                    if Identity(info) == previous.identity {
                        try refreshVideos(videos, in: path, descriptor: descriptor, affected: &affected)
                        return
                    }
                }
                result = try scan(descriptor, path: path)
            } catch where canSkip(error, at: path) {
                // 子目录在事件到达后消失或失去权限，向上找到仍可访问的父目录重新核对。
                prune(path, removed: &removed, staged: &staged)
                path = parent(of: path)
                continue
            }
            let oldFolders = previous.children.filter { nodes[$0]?.hasVideo == true }
            for child in previous.children {
                if result.children[child] == nil || nodes[child]?.identity != result.children[child] {
                    prune(child, removed: &removed, staged: &staged)
                }
            }
            for child in result.children.keys where nodes[child] == nil {
                try buildSubtree(child, into: &staged)
            }
            let children = Set(result.children.keys.filter { nodes[$0] != nil })
            let folders = children.filter { nodes[$0]?.hasVideo == true }
            let node = Node(identity: result.identity, children: children, videos: result.videos, positiveChildren: folders.count)
            nodes[path] = node
            // readdir 顺序可能变化，目录页只发布排序后的可见内容。
            if previous.positiveChildren != folders.count || oldFolders != folders ||
                previous.videos.count != result.videos.count ||
                (previous.videos != result.videos && Set(previous.videos) != Set(result.videos)) {
                affected.insert(path)
            }
            propagatePositivity(from: path, wasPositive: previous.hasVideo, isPositive: node.hasVideo, affected: &affected)
            return
        }
    }

    func propagatePositivity(from startPath: String, wasPositive: Bool, isPositive: Bool, affected: inout Set<String>) {
        var childPath = startPath
        var oldChildPositive = wasPositive
        var newChildPositive = isPositive
        while !childPath.isEmpty, oldChildPositive != newChildPositive {
            let parentPath = parent(of: childPath)
            guard var parentNode = nodes[parentPath] else { break }
            let oldParentPositive = parentNode.hasVideo
            parentNode.positiveChildren += newChildPositive ? 1 : -1
            nodes[parentPath] = parentNode
            affected.insert(parentPath)
            childPath = parentPath
            oldChildPositive = oldParentPositive
            newChildPositive = parentNode.hasVideo
        }
    }

    func encodeDirectory(_ path: String) throws -> PublishedDirectory? {
        try checkRunning()
        guard let node = nodes[path] else { return nil }
        guard path.isEmpty || node.hasVideo else { return nil }
        let folders = node.children.compactMap { child -> VideoCatalog.Entry? in
            guard nodes[child]?.hasVideo == true else { return nil }
            return VideoCatalog.Entry(name: (child as NSString).lastPathComponent, isDirectory: true, size: nil)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let sortedVideos = node.videos.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let entries = folders + sortedVideos

        let pageCount = max(1, (entries.count + VideoCatalog.pageSize - 1) / VideoCatalog.pageSize)
        let snapshotID = UUID()
        var pages: [Int: Data] = [:]
        for page in 0..<pageCount {
            let offset = page * VideoCatalog.pageSize
            let end = min(offset + VideoCatalog.pageSize, entries.count)
            let nextOffset = end < entries.count ? end : nil
            let catalog = VideoCatalog(entries: Array(entries[offset..<end]), nextOffset: nextOffset, snapshotID: snapshotID)
            let data = try JSONEncoder().encode(catalog)
            guard data.count <= VideoCatalog.maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            pages[offset] = data
        }
        return PublishedDirectory(pages: pages, hasMultiplePages: pageCount > 1)
    }

    func changed(paths: [String], flags: [FSEventStreamEventFlags]) {
        guard !stateLock.withLock({ stopped }) else { return }
        let dropped = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagRootChanged |
            kFSEventStreamEventFlagMount |
            kFSEventStreamEventFlagUnmount |
            kFSEventStreamEventFlagEventIdsWrapped
        )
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
            if flag & dropped != 0 { needsFullScan = true }
            if needsFullScan || dirty.count >= 2_048 {
                needsFullScan = true
                dirty.removeAll()
                continue
            }
            let rootPrefix = root.path == "/" ? "/" : root.path + "/"
            guard normalized == root.path || normalized.hasPrefix(rootPrefix) else { continue }
            let relative = normalized == root.path ? "" : String(normalized.dropFirst(rootPrefix.count))
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }

            let directParent = parent(of: relative)
            var knownParent = directParent
            while !knownParent.isEmpty, nodes[knownParent] == nil {
                knownParent = parent(of: knownParent)
            }
            let isDirectory = flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0
            let renamed = flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed) != 0
            if isDirectory || renamed || flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile) == 0 {
                dirty.insert(knownParent)
                if isDirectory, nodes[relative] != nil { dirty.insert(relative) }
                continue
            }
            let name = (relative as NSString).lastPathComponent
            guard VideoCatalog.isVideo(name) else { continue }
            guard directParent == knownParent else {
                dirty.insert(knownParent)
                continue
            }
            var names = changedVideos[knownParent, default: []]
            if names.insert(name).inserted { changedVideoCount += 1 }
            changedVideos[knownParent] = names
            if changedVideoCount >= 2_048 {
                needsFullScan = true
                dirty.removeAll()
                changedVideos.removeAll()
                break
            }
        }
        guard debounce == nil, needsFullScan || needsRebuild || !dirty.isEmpty || !changedVideos.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.applyChanges() }
        debounce = work
        queue.asyncAfter(deadline: .now() + .milliseconds(180), execute: work)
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
            if full {
                try rebuild()
            } else {
                _ = try validateRoot()
                var affected: Set<String> = []
                var removed: Set<String> = []
                var staged: [String: PublishedDirectory] = [:]
                for path in paths.sorted(by: { $0.count < $1.count }) where nodes[path] != nil {
                    try refresh(path, affected: &affected, removed: &removed, staged: &staged)
                }
                for (parentPath, names) in videoChanges where !paths.contains(parentPath) {
                    try refresh(parentPath, videos: names, affected: &affected, removed: &removed, staged: &staged)
                }
                for path in affected.sorted(by: { $0.count > $1.count }) where nodes[path] != nil {
                    if let encoded = try encodeDirectory(path) {
                        staged[path] = encoded
                    } else {
                        staged.removeValue(forKey: path)
                        removed.insert(path)
                    }
                }
                let knownPaths = Set(nodes.keys)
                stateLock.withLock {
                    var changed = !staged.isEmpty
                    for dead in removed {
                        if published.removeValue(forKey: dead) != nil { changed = true }
                    }
                    for (k, v) in staged { published[k] = v }
                    existingPaths = knownPaths
                    if changed { currentRevision &+= 1 }
                }
            }
            needsRebuild = false
        } catch is CancellationError {
            return
        } catch {
            needsRebuild = true
            stateLock.withLock {
                currentRootID = nil
                published.removeAll()
                existingPaths.removeAll()
            }
            onFailure("视频目录无法继续访问：" + error.localizedDescription)
        }
    }
}
