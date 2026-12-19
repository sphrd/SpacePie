import Foundation
import Darwin

/// Paths where another file system is mounted (from getmntinfo).
func mountPoints() -> Set<String> {
    var result = Set<String>()
    var buf: UnsafeMutablePointer<statfs>?
    let n = getmntinfo(&buf, MNT_NOWAIT)
    guard n > 0, let mounts = buf else { return result }
    for i in 0..<Int(n) {
        var m = mounts[i]
        let path = withUnsafePointer(to: &m.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
        result.insert(path)
    }
    return result
}

/// Parallel scanner. Worker threads take directories from a shared LIFO stack and list each one with getattrlistbulk
/// (one system call returns many entries with their type, size, size on disk, flags and file id). A directory's totals
/// are aggregated as soon as its last child finishes. Symbolic links are not followed and other mounted volumes are not
/// entered: on the startup disk this skips /System/Volumes/* (including the data volume, which the firmlinked /Users,
/// /Applications... already cover), /Volumes/* and /dev, so nothing is counted twice. Every folder keeps the list of its
/// own files (the index the Files, File types and Duplicates views search). A file with several hard links counts its
/// size on disk once per scan; files evicted to iCloud (dataless) count 0 on disk, and dataless folders (e.g. a Logic
/// .logicx project in iCloud Drive) are not entered at all: listing them would download them. Without Full Disk Access
/// the folders macOS protects with a prompt are not entered either (FullDiskAccess.blocked), unless the scan starts there.
/// Which path counts each hard-linked file of a scanned drive or folder (the others count nothing on disk), kept with
/// the scan so live updates, rescans of a folder and deletes go on counting every file once. Thread-safe.
final class LinkTable {
    private let lock = NSLock()
    private var owner: [UInt64: String] = [:]          // file id -> the path that counts it
    private var paths: [UInt64: Set<String>] = [:]     // file id -> every path seen with it
    private var idOf: [String: UInt64] = [:]
    private var inDir: [String: Set<String>] = [:]     // folder -> its linked files' paths (lookups per folder)
    private var released = Set<UInt64>()               // files whose counted link went: the next link read counts them

    func knows(_ id: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return owner[id] != nil || released.contains(id) }

    private func remember(_ id: UInt64, _ path: String) {
        paths[id, default: []].insert(path)
        idOf[path] = id
        inDir[PathUtil.parent(path), default: []].insert(path)
    }

    /// True when path counts the file: no path does yet, path already does, or the one that did no longer holds it.
    func claim(_ id: UInt64, _ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        remember(id, path)
        if let o = owner[id], o != path {
            var st = stat()
            if lstat(o, &st) == 0 && UInt64(st.st_ino) == id { return false }
        }
        owner[id] = path
        released.remove(id)
        return true
    }

    /// path is an extra link whose counting path is unknown (a scan loaded from disk): noted, not counted.
    func note(_ id: UInt64, _ path: String) {
        lock.lock(); defer { lock.unlock() }
        remember(id, path)
    }

    /// Linked files that are no longer on the disk, in the folders dirs (their own files) or anywhere under the folders
    /// trees (removed folders), are forgotten. Where one counted a file that still has other links, the folders of those
    /// links are returned: read again, one of them counts the file from now on.
    func releaseMissing(dirs: [String], trees: [String] = []) -> [String] {
        lock.lock(); defer { lock.unlock() }
        if idOf.isEmpty { return [] }
        var candidates: [String] = []
        for d in dirs { candidates += inDir[PathUtil.trim(d)] ?? [] }
        if !trees.isEmpty {
            for (d, ps) in inDir where trees.contains(where: { PathUtil.isWithin(d, $0) }) { candidates += ps }
        }
        var out = Set<String>()
        for p in Set(candidates) where !PathUtil.exists(p) {
            guard let id = idOf[p] else { continue }
            idOf[p] = nil
            inDir[PathUtil.parent(p)]?.remove(p)
            paths[id]?.remove(p)
            if owner[id] == p {
                owner[id] = nil
                if paths[id]?.isEmpty == false { released.insert(id) }
                for other in paths[id] ?? [] { out.insert(PathUtil.parent(other)) }
            }
            if paths[id]?.isEmpty == true { paths[id] = nil; released.remove(id) }
        }
        return Array(out)
    }
}

final class Scanner {
    private let lock = NSCondition()
    private var _files: Int64 = 0, _dirs: Int64 = 0, _bytes: Int64 = 0, _alloc: Int64 = 0
    private var _current = ""
    private var _cancelled = false
    private var stack: [DirNode] = []
    private var finished = false
    private var skip = Set<String>()
    private var blocked = Set<String>()        // protected folders not entered without Full Disk Access
    var alsoBlocked = Set<String>()            // more folders to treat as protected (self-test)
    let links: LinkTable

    init(links: LinkTable = LinkTable()) { self.links = links }

    private(set) var rootPath = ""

    var filesSeen: Int64 { lock.lock(); defer { lock.unlock() }; return _files }
    var dirsSeen: Int64 { lock.lock(); defer { lock.unlock() }; return _dirs }
    var bytesSeen: Int64 { lock.lock(); defer { lock.unlock() }; return _bytes }
    /// Size on disk found so far: what a drive's used space measures (the progress of a whole-drive scan).
    var allocSeen: Int64 { lock.lock(); defer { lock.unlock() }; return _alloc }
    var current: String { lock.lock(); defer { lock.unlock() }; return _current }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }

    func cancel() { lock.lock(); _cancelled = true; lock.broadcast(); lock.unlock() }

    func run(_ path: String) -> DirNode {
        rootPath = path
        skip = mountPoints()
        skip.remove(path)
        skip.remove(path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path + "/")
        blocked = FullDiskAccess.blocked(for: path).union(alsoBlocked)
        let root = DirNode(name: path, parent: nil)
        if Dataless.isDataless(path) {
            root.skipped = .notDownloaded
            root.fileList = []
            return root
        }
        stack = [root]
        let n = min(32, max(8, 2 * ProcessInfo.processInfo.activeProcessorCount))
        let group = DispatchGroup()
        for i in 0..<n {
            group.enter()
            let t = Thread { [unowned self] in self.worker(); group.leave() }
            t.name = "scan-\(i)"
            t.stackSize = 1 << 20
            t.start()
        }
        group.wait()
        if cancelled { Scanner.aggregateAll(root) }
        return root
    }

    private func worker() {
        while true {
            lock.lock()
            while stack.isEmpty && !finished && !_cancelled { lock.wait() }
            if finished || _cancelled { lock.unlock(); return }
            let node = stack.removeLast()
            lock.unlock()
            process(node)
        }
    }

    private func process(_ node: DirNode) {
        let path = node.fullPath
        lock.lock(); _current = path; lock.unlock()
        var subs: [DirNode] = []
        let result = Scanner.readFolder(path, wantDirs: true, skip: skip, cancelled: { self.cancelled },
                                        followLink: node.parent == nil, firstLink: { id, name in self.links.claim(id, PathUtil.join(path, name)) })
        if let list = result.files {
            var b: Int64 = 0, a: Int64 = 0
            for f in list { b += f.bytes; a += f.alloc }
            node.fileList = list
            node.localBytes = b; node.localAlloc = a; node.localFiles = Int64(list.count)
        }
        node.denied = result.denied
        var toScan = 0
        for d in result.dirs {
            let c = DirNode(name: d.name, parent: node)
            c.modified = d.mtime
            if d.dataless { c.skipped = .notDownloaded }
            else if !blocked.isEmpty && blocked.contains(PathUtil.join(path, d.name)) { c.skipped = .needsAccess }
            if c.skipped == .no { toScan += 1 } else { c.fileList = [] }
            subs.append(c)
        }
        node.children = subs

        lock.lock()
        _bytes += node.localBytes; _alloc += node.localAlloc; _files += node.localFiles; _dirs += 1
        if toScan > 0 && !_cancelled {
            node.pending = toScan
            stack.append(contentsOf: subs.filter { $0.skipped == .no })
            lock.broadcast()
            lock.unlock()
        } else {
            lock.unlock()
            complete(node)
        }
    }

    private func complete(_ start: DirNode) {
        var node = start
        while true {
            node.aggregate()
            guard let p = node.parent else {
                lock.lock(); finished = true; lock.broadcast(); lock.unlock()
                return
            }
            lock.lock()
            p.pending -= 1
            let done = p.pending == 0
            lock.unlock()
            if !done { return }
            node = p
        }
    }

    static func aggregateAll(_ root: DirNode) {
        for n in root.descendants().reversed() { n.aggregate() }
    }

    static let sfDataless: UInt32 = 0x40000000          // SF_DATALESS in <sys/stat.h>

    /// Lists one directory. getattrlistbulk returns, per entry: length (u32), returned attribute set, the error code
    /// (u32, because it is requested), then the other requested attributes in the order of their bits: name
    /// (attrreference), object type (u32), modification time (timespec), access time (timespec), flags (u32), file id (u64);
    /// and for files the
    /// link count (u32), allocated size (off_t) and data length (off_t). Fields are only 4-byte aligned, so every read is
    /// unaligned. files == nil when the folder cannot be read.
    static func readFolder(_ path: String, wantDirs: Bool, skip: Set<String> = [], cancelled: () -> Bool = { false },
                           followLink: Bool = false, firstLink: (UInt64, String) -> Bool)                            -> (files: [FileRec]?, dirs: [(name: String, mtime: Int64, dataless: Bool)], denied: Bool) {
        var files: [FileRec] = []
                                   var dirs: [(name: String, mtime: Int64, dataless: Bool)] = []
        // Only a scan's own root may be a link (/tmp, /var, a linked folder the user picked); links inside are never followed.
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (followLink ? 0 : O_NOFOLLOW))
        if fd < 0 { return (nil, [], errno != ENOENT) }
        defer { close(fd) }
        var req = attrlist()
        req.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        req.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_ACCTIME) | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        req.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE) | attrgroup_t(ATTR_FILE_DATALENGTH)
        let bufSize = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        var failed = false
        while true {
            let count = getattrlistbulk(fd, &req, buf, bufSize, 0)
            if count < 0 { failed = true; break }
            if count == 0 { break }
            var entry = UnsafeRawPointer(buf)
            for _ in 0..<Int(count) {
                let entryLength = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += entryLength }
                var p = entry + 4
                let returned = p.loadUnaligned(as: attribute_set_t.self)
                p += MemoryLayout<attribute_set_t>.size
                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                    let err = p.loadUnaligned(as: UInt32.self)
                    p += 4
                    if err != 0 { continue }
                }
                guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { continue }
                let nameRef = p.loadUnaligned(as: attrreference_t.self)
                let namePtr = (p + Int(nameRef.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                p += MemoryLayout<attrreference_t>.size
                var type: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 { type = p.loadUnaligned(as: UInt32.self); p += 4 }
                var mtime: Int64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                    mtime = Int64(p.loadUnaligned(as: timespec.self).tv_sec); p += MemoryLayout<timespec>.size
                }
                // ATTR_CMN_ACCTIME (0x1000) comes after ATTR_CMN_MODTIME (0x400) and before ATTR_CMN_FLAGS (0x40000).
                var atime: Int64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_ACCTIME) != 0 {
                    atime = Int64(p.loadUnaligned(as: timespec.self).tv_sec); p += MemoryLayout<timespec>.size
                }
                var flags: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 { flags = p.loadUnaligned(as: UInt32.self); p += 4 }
                var fileId: UInt64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 { fileId = p.loadUnaligned(as: UInt64.self); p += 8 }
                if type == VDIR.rawValue {
                    if !wantDirs { continue }
                    let name = String(cString: namePtr)
                    if !skip.isEmpty && skip.contains(PathUtil.join(path, name)) { continue }   // another volume is mounted here
                    dirs.append((name, mtime, flags & Scanner.sfDataless != 0))   // a dataless folder is never opened
                } else if type == VLNK.rawValue {
                    continue
                } else {
                    var links: UInt32 = 1, allocSize: Int64 = 0, dataLen: Int64 = 0
                    if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 { links = p.loadUnaligned(as: UInt32.self); p += 4 }
                    if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 { allocSize = Int64(p.loadUnaligned(as: off_t.self)); p += 8 }
                    if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 { dataLen = Int64(p.loadUnaligned(as: off_t.self)); p += 8 }
                    var recFlags: UInt32 = 0
                    if type != VREG.rawValue { dataLen = 0; allocSize = 0 }             // sockets, pipes, devices: counted, no size
                    if flags & Scanner.sfDataless != 0 { allocSize = 0; recFlags |= FileRec.datalessFlag }
                    let name = String(cString: namePtr)
                    if links > 1 && fileId != 0 && !firstLink(fileId, name) { allocSize = 0; recFlags |= FileRec.hardLinkFlag }
                    files.append(FileRec(name: name, bytes: dataLen, alloc: allocSize, modified: mtime, flags: recFlags,
                                         accessed: atime))
                }
            }
            if cancelled() { break }
        }
        if failed && files.isEmpty && dirs.isEmpty { return (nil, [], true) }
        return (files, dirs, failed)
    }

    /// Files (not folders) directly inside a directory, from the index.
    static func listFiles(_ dir: DirNode) -> [FileEntry] { (dir.fileList ?? []).map { FileEntry(dir, $0) } }

    /// Reads a folder's own files again (not its subfolders) and updates the index and totals. Extra hard links keep
    /// counting nothing on disk.
    @discardableResult
    static func refreshFiles(_ dir: DirNode, links: LinkTable? = nil) -> Bool {
        guard let list = readFiles(dir, links: links) else { return false }
        dir.setFiles(list)
        return true
    }

    /// A folder's own files read again (hard links counted once, as in the scan); nil when it can't be read. With the
    /// drive's link table, a link counts when no other path of the file does; without it (or for a file the table does not
    /// know, e.g. a scan loaded from disk), a file that was an extra link stays one.
    static func readFiles(_ dir: DirNode, links: LinkTable? = nil) -> [FileRec]? {
        if dir.insideSkipped { return nil }
        var linked = Set<String>()
        for f in dir.fileList ?? [] where f.flags & FileRec.hardLinkFlag != 0 { linked.insert(f.name) }
        let path = dir.fullPath
        let r = readFolder(path, wantDirs: false, followLink: dir.parent == nil, firstLink: { id, name in
            guard let t = links else { return true }
            let p = PathUtil.join(path, name)
            if t.knows(id) || !linked.contains(name) { return t.claim(id, p) }
            t.note(id, p)
            return false
        })
        guard var list = r.files else { return nil }
        if links == nil && !linked.isEmpty {
            for i in list.indices where linked.contains(list[i].name) { list[i].alloc = 0; list[i].flags |= FileRec.hardLinkFlag }
        }
        return list
    }
}
