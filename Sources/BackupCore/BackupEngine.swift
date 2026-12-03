import CryptoKit
import Foundation

public struct BackupReport: Codable, Sendable {
    public var snapshotID: String?
    public var date: Date
    public var duration: TimeInterval
    public var fileCount: Int
    public var newBytes: Int64
    public var warnings: [String]
    public var error: String?
    /// Folders skipped by the excludes or a CACHEDIR.TAG, and files over the size limit, as
    /// "<source folder name>/<path>"; at most 200.
    public var excluded: [String]?
    /// Files left out without a warning, as absolute paths; at most 200: macOS denied reading them (`skipUnreadable`),
    /// or they were changing while read and are already in an earlier backup.
    public var skipped: [String]?
    /// Files and folders only in the cloud (iCloud "Ottimizza spazio", File Provider): not downloaded, so not
    /// in this backup unless an earlier one already had their content.
    public var cloudOnly: Int?

    public init(snapshotID: String?, date: Date, duration: TimeInterval, fileCount: Int,
                newBytes: Int64, warnings: [String], error: String?, excluded: [String]? = nil, skipped: [String]? = nil,
                cloudOnly: Int? = nil) {
        self.snapshotID = snapshotID; self.date = date; self.duration = duration; self.fileCount = fileCount
        self.newBytes = newBytes; self.warnings = warnings; self.error = error; self.excluded = excluded
        self.skipped = skipped; self.cloudOnly = cloudOnly
    }
}

public enum BackupError: Error, Equatable {
    case sourceOverlapsDestination(String)
    case cancelled
}

struct FileStat {
    var kind: EntryKind
    var inode: UInt64
    var size: Int64
    var mtime: Date
    var ctime: Date
    var mode: UInt16
    /// Only in the cloud: reading it would download it.
    var dataless: Bool

    init?(path: String, followSymlink: Bool = false) {
        var st = stat()
        guard (followSymlink ? stat(path, &st) : lstat(path, &st)) == 0 else { return nil }
        switch st.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        case S_IFREG: kind = .file
        default: return nil // sockets, fifos, devices are skipped
        }
        inode = UInt64(st.st_ino)
        size = Int64(st.st_size)
        mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9)
        ctime = Date(timeIntervalSince1970: TimeInterval(st.st_ctimespec.tv_sec) + TimeInterval(st.st_ctimespec.tv_nsec) / 1e9)
        mode = UInt16(st.st_mode & 0o7777)
        dataless = st.st_flags & 0x4000_0000 != 0 // SF_DATALESS
    }

    func unchanged(since o: FileStat) -> Bool { size == o.size && mtime == o.mtime && ctime == o.ctime }
}

public final class BackupEngine {
    private let repository: Repository
    private let cache: HashCache
    private let excludes: ExcludeRules
    /// Absolute paths never descended into: the excludes' own plus the archives' folder, so a source holding the
    /// destination (the whole profile, with OneDrive inside Library) never backs up its own backups.
    private let skipped: Set<String>
    /// Files the user has no permission to read, and never saved before, are listed in the report's `skipped`,
    /// not as warnings.
    private let skipUnreadable: Bool
    /// Items left in the cloud by the current run.
    private var cloudOnly = 0
    /// Files of the current run that didn't fit in the destination, and the smallest of them: anything at least
    /// as big is skipped without copying it until the disk is full again.
    private var noRoom = (count: 0, bytes: Int64(0), from: Int64.max)
    /// Files already in the backups that this run couldn't read: errors, or retention would drop their last copies.
    private var lostKnown: [String] = []

    /// Warnings starting with this mean a backup can't be restored in full: the app notifies them.
    public static let damagedPrefix = "Archivio danneggiato:"

    public init(repository: Repository, cache: HashCache, excludes: ExcludeRules, skipUnreadable: Bool = false) {
        self.repository = repository; self.cache = cache; self.excludes = excludes; self.skipUnreadable = skipUnreadable
        skipped = excludes.paths.union([ExcludeRules.resolved(repository.root.deletingLastPathComponent().path)])
    }

    /// Returns an error if a source is `repositoryRoot` or inside it. A source containing it is fine: it is skipped.
    public static func validate(sources: [URL], repositoryRoot: URL) -> BackupError? {
        let root = repositoryRoot.resolvingSymlinksInPath().path
        for s in sources {
            let p = s.resolvingSymlinksInPath().path
            if p == root || p.hasPrefix(root + "/") { return .sourceOverlapsDestination(s.path) }
        }
        return nil
    }

    /// Backs up every source. A source that is missing or can't be listed (e.g. folder permission revoked)
    /// does not stop the others, but sets `error`: the backup is partial and must not count as a success.
    public func run(sources: [URL], now: Date = Date(), progress: (Double) -> Void = { _ in },
                    isCancelled: () -> Bool = { false }) throws -> BackupReport {
        // the BackupMe folder, not this Mac's archive alone: another Mac's archive is no source either
        if let err = Self.validate(sources: sources, repositoryRoot: repository.root.deletingLastPathComponent()) { throw err }
        let start = Date()
        return try repository.withLock {
            // an index that can't be read fails the backup: taken for "nothing stored", the whole source would be stored again
            try repository.loadPackIndex()
            // a run that fails or is cancelled keeps the hashes it computed: they are valid without a manifest
            defer { try? cache.save(dropUnseen: false) }
            // an interrupted, failed or unchanged run still publishes what it copied
            defer { try? repository.flushPack() }
            var sourceErrors: [String] = []
            var scans: [Scan] = []
            cloudOnly = 0
            noRoom = (0, 0, .max)
            lostKnown = []
            for s in sources {
                var scan = Scan(source: s.path)
                if let err = scanSource(&scan) { sourceErrors.append(err) } else { scans.append(scan) }
            }

            let total = scans.reduce(0) { $0 + $1.found.count }
            var done = 0
            var warnings: [String] = []
            var excluded: [String] = []
            var denied: [String] = []
            var entries: [Entry] = []
            entries.reserveCapacity(total) // growing an array of a million entries copies it
            var newBytes: Int64 = 0
            var fileCount = 0
            // taken out one at a time: each source's scan is freed once stored, not kept until the manifest is written
            while !scans.isEmpty {
                var scan = scans.removeFirst()
                let lostBefore = lostKnown.count
                var pass = try store(scan, isCancelled: isCancelled) { done += 1; progress(Double(done) / Double(total)) }
                newBytes += pass.newBytes
                // a commit during the pass may have stored refs pointing to objects read before it: read it again
                if gitChanged(scan, since: start) {
                    let again = Date()
                    var rescan = Scan(source: scan.source)
                    var consistent = false
                    if scanSource(&rescan) == nil {
                        scan = rescan
                        lostKnown.removeLast(lostKnown.count - lostBefore) // the second pass decides, once
                        pass = try store(scan, isCancelled: isCancelled) {}
                        newBytes += pass.newBytes
                        consistent = !gitChanged(scan, since: again)
                    }
                    if !consistent {
                        pass.warnings.append("\((scan.source as NSString).lastPathComponent): il repository git è cambiato "
                                             + "durante il backup, ripeti il backup per averne una copia coerente")
                    }
                }
                entries += pass.entries; fileCount += pass.fileCount; denied += pass.denied
                // a volume unplugged or asleep halfway: the files not read yet are missing, with only "not found" warnings
                if Self.device(scan.source) != scan.device {
                    sourceErrors.append("Cartella scollegata durante il backup (disco o NAS staccato o in standby), parte dei suoi file manca: \(scan.source)")
                }
                sourceErrors += scan.unreadable
                warnings += scan.warnings + pass.warnings
                excluded += scan.excluded
            }
            if isCancelled() { throw BackupError.cancelled }
            // a partial backup rather than none: failing would make cleanup delete everything copied, and the next
            // attempt would fill the disk again with the same files
            // a source missing or cut short: forgetting its hashes would read the whole of it again when it is back.
            // Not for files lost or a full disk: backups partial for months would keep every deleted path
            let keepUnseen = !sourceErrors.isEmpty
            sourceErrors += lostKnown
            if noRoom.count > 0 {
                let size = ByteCountFormatter.string(fromByteCount: noRoom.bytes, countStyle: .file)
                sourceErrors.append("Spazio esaurito nella destinazione: \(noRoom.count) file (\(size)) non \(noRoom.count == 1 ? "salvato" : "salvati") in questo backup")
            }
            // bounded like the excluded list: 400k cloud files offline would mean MBs in every report and manifest
            let error = sourceErrors.isEmpty ? nil : Self.bounded(sourceErrors, "errori", "errore").joined(separator: "\n")
            // bounded once for the report and once for the manifest, both from the whole list: bounding the bounded
            // list again said "altri 1 avvisi"
            var shown = Self.bounded(warnings, "avvisi", "avviso")
            func report(_ id: String?) -> BackupReport {
                BackupReport(snapshotID: id, date: now, duration: Date().timeIntervalSince(start), fileCount: fileCount,
                             newBytes: newBytes, warnings: shown, error: id == nil ? (error ?? "Nessun file da salvare") : error,
                             excluded: Array(excluded.prefix(Self.excludedLimit)),
                             skipped: denied.isEmpty ? nil : Array(denied.prefix(Self.excludedLimit)),
                             cloudOnly: cloudOnly == 0 ? nil : cloudOnly)
            }
            guard !entries.isEmpty else { return report(nil) }

            // identical to the last manifest: don't upload another copy of it
            let digest = Self.digest(sources: sources.map(\.path), entries: entries)
            if let last = cache.lastManifest, last.digest == digest, repository.snapshotExists(last.id) {
                // the newest backup must be restorable: a damaged one is written again below
                let damaged = repository.snapshotDamaged(last.id)
                if damaged == false {
                    // the deferred flush swallows its error: objects not published would be reported as saved
                    try repository.flushPack()
                    try? cache.save(dropUnseen: !keepUnseen)
                    return report(last.id)
                }
                // not read is not damaged (only in the cloud, a destination not answering yet after sleep): no alarm
                if damaged == true { shown.append("\(Self.damagedPrefix) il backup del \(Snapshot.date(fromID: last.id)?.formatted(date: .abbreviated, time: .shortened) ?? last.id) non si legge più e non si può ripristinare: i file sono stati salvati in un backup nuovo. Dopo «Controlla ora» lo elimini da Impostazioni › Avanzate.") }
            }
            var date = now
            while repository.snapshotExists(Snapshot.id(for: date)) { date += 1 } // one manifest per second, never overwritten
            // the manifest says the backup is partial too: the kit and other Macs read only that. Not the damaged
            // older backup: it is about another one, this backup is complete without it
            let snapshot = Snapshot(date: date, sources: sources.map(\.path), entries: entries,
                                    warnings: Self.bounded(sourceErrors + warnings, "avvisi", "avviso"))
            try repository.writeSnapshot(snapshot) // written last: a backup without manifest does not exist
            cache.lastManifest = (digest, snapshot.id)
            try? cache.save(dropUnseen: !keepUnseen)
            return report(snapshot.id)
        }
    }

    static let excludedLimit = 200
    /// A file changing while read, and already in the backups, is a warning from this many backups in a row.
    static let skipsBeforeWarning = 3

    /// At most `excludedLimit` lines, then one saying how many more there were.
    static func bounded(_ lines: [String], _ what: String, _ one: String) -> [String] {
        guard lines.count > excludedLimit else { return lines }
        let more = lines.count - excludedLimit
        return Array(lines.prefix(excludedLimit)) + [more == 1 ? "… e un altro \(one)" : "… e altri \(more) \(what)"]
    }

    private struct Scan {
        var source: String
        var found: [(path: String, stat: FileStat)] = []
        var warnings: [String] = []
        var excluded: [String] = []
        /// Folders that couldn't be listed: their files are missing from this backup, so it is partial.
        var unreadable: [String] = []
        /// The source's volume when scanned: another one, or none, after storing means it went away meanwhile.
        var device: dev_t?
    }

    static func device(_ path: String) -> dev_t? { var st = stat(); return stat(path, &st) == 0 ? st.st_dev : nil }

    private func store(_ scan: Scan, isCancelled: () -> Bool, tick: () -> Void) throws
        -> (entries: [Entry], warnings: [String], fileCount: Int, newBytes: Int64, denied: [String]) {
        var r: (entries: [Entry], warnings: [String], fileCount: Int, newBytes: Int64, denied: [String]) = ([], [], 0, 0, [])
        r.entries.reserveCapacity(scan.found.count)
        for item in scan.found {
            if isCancelled() { throw BackupError.cancelled }
            // a pool per file: the compressed copies would otherwise stay in memory until the whole backup ends
            try autoreleasepool {
                let full = item.path.isEmpty ? scan.source : scan.source + "/" + item.path
                var st = item.stat
                var hash: String?
                var linkTarget: String?
                switch st.kind {
                case .directory: break
                case .symlink:
                    linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: full)
                case .file:
                    guard let s = try storeFile(full, stat: st, warnings: &r.warnings, denied: &r.denied) else { tick(); return }
                    hash = s.hash; st = s.stat; r.newBytes += s.written; r.fileCount += 1
                }
                r.entries.append(Entry(source: scan.source, path: item.path, kind: st.kind, hash: hash, size: st.size,
                                       mtime: st.mtime, mode: st.mode, linkTarget: linkTarget))
                tick()
            }
        }
        return r
    }

    /// True if a repository of the source has a git operation in progress (a lock file), or refs changed since `date`.
    /// A lock older than 10 minutes is a leftover of a crashed git, not an operation: it would warn at every backup.
    private func gitChanged(_ scan: Scan, since date: Date) -> Bool {
        let fm = FileManager.default
        func live(_ lock: String) -> Bool { FileStat(path: lock).map { $0.mtime > date.addingTimeInterval(-600) } ?? false }
        for item in scan.found where item.stat.kind == .directory && (item.path == ".git" || item.path.hasSuffix("/.git")) {
            let git = scan.source + "/" + item.path
            let top = (try? fm.contentsOfDirectory(atPath: git)) ?? []
            if top.contains(where: { $0.hasSuffix(".lock") && live(git + "/" + $0) }) { return true }
            // objects/pack too: `git maintenance` / gc repack loose objects into a new pack without touching any ref
            var paths = [git + "/HEAD", git + "/packed-refs", git + "/refs", git + "/objects/pack"]
            paths += (fm.enumerator(atPath: git + "/refs")?.allObjects as? [String] ?? []).map { git + "/refs/" + $0 }
            for p in paths {
                if p.hasSuffix(".lock") { if live(p) { return true } else { continue } }
                if let st = FileStat(path: p), st.ctime > date { return true }
            }
        }
        return false
    }

    /// Hashed entry by entry: one JSON of a million entries would hold hundreds of MB at every hourly backup.
    private static func digest(sources: [String], entries: [Entry]) -> String {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        enc.outputFormatting = .sortedKeys
        var hasher = SHA256()
        hasher.update(data: (try? enc.encode(sources)) ?? Data())
        for e in entries { autoreleasepool { hasher.update(data: (try? enc.encode(e)) ?? Data()) } }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Returns an error message if the source itself is missing or unreadable. A source is a folder or a single file.
    private func scanSource(_ scan: inout Scan) -> String? {
        let source = scan.source
        // the source itself may be a symlink to the real folder or file
        guard let st = FileStat(path: source, followSymlink: true) else { return "Non trovato: \(source)" }
        scan.device = Self.device(source)
        if st.kind == .file {
            // a file the backup can't read is a missing source, not a warning: the backup would count as complete
            guard let h = FileHandle(forReadingAtPath: source) else { return "File non leggibile: \(source)" }
            try? h.close()
            scan.found.append(("", st))
            return nil
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: source)
        } catch {
            return "Cartella non leggibile: \(source) (\(error.localizedDescription))"
        }
        walk(rel: "", stat: st, resolved: ExcludeRules.resolved(source), into: &scan)
        return nil
    }

    private func walk(rel: String, stat st: FileStat, resolved: String, insideGit: Bool = false, into scan: inout Scan) {
        let full = rel.isEmpty ? scan.source : scan.source + "/" + rel
        scan.found.append((rel, st))
        guard st.kind == .directory else { return }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: full) } catch {
            // an error, not a warning: as a "complete" backup it would let cleanup drop the last ones holding these files
            scan.unreadable.append("Cartella non leggibile, il suo contenuto manca da questo backup: \(full) (\(error.localizedDescription))")
            return
        }
        Activity.beat() // a scan of a million files gives no progress until it ends
        for name in names.sorted() {
            guard let child = FileStat(path: full + "/" + name) else { continue }
            let path = rel.isEmpty ? name : rel + "/" + name
            let isDir = child.kind == .directory
            let tooBig = child.kind == .file && excludes.maxFileSize.map { child.size > $0 } == true
            // excludes never apply inside .git: a branch named "build" is a file under .git/refs/heads
            // `resolved`: the skipped paths are compared without symlinks, as the source may be reached through one
            if !insideGit, excludes.excludes(name: name, isDirectory: isDir, path: path) || skipped.contains(resolved + "/" + path)
                || (isDir && isCacheDirectory(full + "/" + name)) || tooBig {
                if isDir || tooBig, scan.excluded.count < Self.excludedLimit {
                    scan.excluded.append((scan.source as NSString).lastPathComponent + "/" + path)
                }
                continue
            }
            // a folder only in the cloud: listing it would download its listing, and its files are all in the cloud
            if isDir, child.dataless { cloudOnly += 1; continue }
            walk(rel: path, stat: child, resolved: resolved, insideGit: insideGit || name == ".git", into: &scan)
        }
    }

    /// Hashes and stores one file. Returns nil (with a warning) if the source is unreadable or changing while read;
    /// throws if the archive can't be written (disk full, destination gone), which fails the whole backup.
    /// Files above `Repository.streamThreshold` are hashed and copied as streams, never held in memory.
    private func storeFile(_ path: String, stat initial: FileStat, warnings: inout [String], denied: inout [String]) throws
        -> (hash: String, stat: FileStat, written: Int64)? {
        if let h = cache.lookup(path: path, inode: initial.inode, size: initial.size, mtime: initial.mtime, ctime: initial.ctime),
           repository.hasObject(h) {
            return (h, initial, 0)
        }
        // never read a file that is only in the cloud: that would download it. Evicting it changes its ctime but
        // not its content, so the hash of the same inode, size and date is still right
        if initial.dataless {
            if let h = cache.lookup(path: path, inode: initial.inode, size: initial.size, mtime: initial.mtime, ctime: nil),
               repository.hasObject(h) {
                return (h, initial, 0)
            }
            cloudOnly += 1
            return nil
        }
        // never hashed or copied: it can't be written there, and isn't a full disk to retry every 15 minutes
        if initial.size > repository.maxFileSize {
            let limit = ByteCountFormatter.string(fromByteCount: repository.maxFileSize, countStyle: .file)
            warnings.append("\(path): troppo grande per il filesystem della destinazione (al massimo \(limit) per file), non salvato")
            return nil
        }
        var url = URL(fileURLWithPath: path)
        var st = initial
        var clone: URL?
        defer { if let clone { Self.discard(clone) } }
        for attempt in 0..<2 {
            let big = st.size >= Repository.streamThreshold
            var data = Data()
            let hash: String
            do {
                if big { hash = try streamHash(url) } else {
                    // read, not mapped: compression re-reads the bytes later, and a file rewritten in place
                    // meanwhile would be stored under a hash that doesn't match it
                    data = try Data(contentsOf: url)
                    hash = sha256Hex(data)
                }
            } catch {
                // skipped silently only if never saved; one already in the backups makes the backup partial, or
                // retention would end up deleting its last copy. Gone (ENOENT): deleted meanwhile, a warning
                if skipUnreadable, Self.isPermissionDenied(error), !cache.knows(path) { denied.append(path) } else if
                    cache.knows(path), Self.posixCode(error) != ENOENT {
                    lostKnown.append("File già salvato che ora non si legge, la sua copia resta nei backup precedenti (se non ti serve più, escludilo): \(path) (\(error.localizedDescription))")
                } else {
                    // gone meanwhile (ENOENT): nothing to retry
                    let retry = Self.posixCode(error) == ENOENT ? "" : " Non salvato in questo backup: si riprova al prossimo"
                    warnings.append("\(path): \(error.localizedDescription)\(retry)")
                }
                return nil
            }
            var stable = FileStat(path: url.path).map { $0.unchanged(since: st) } ?? false
            var written: Int64 = 0
            if stable, !repository.hasObject(hash) {
                // a big file that can't fit is not copied until the disk is full, at every attempt
                guard st.size < noRoom.from, !big || st.size <= repository.availableCapacity() ?? .max else {
                    noRoom = (noRoom.count + 1, noRoom.bytes + st.size, min(noRoom.from, st.size))
                    return nil
                }
                do {
                    if big {
                        // nil: the file changed between hashing and copying, and nothing was stored
                        if let w = try repository.putObjectFile(from: url, hash: hash) { written = w } else { stable = false }
                    } else {
                        written = try repository.putObject(data, hash: hash)
                    }
                } catch where Self.posixCode(error) == ENOSPC {
                    // shortcut: the manifest still needs room; a disk filled to the last byte fails the backup as before
                    noRoom = (noRoom.count + 1, noRoom.bytes + st.size, min(noRoom.from, st.size))
                    return nil
                }
            }
            guard stable else {
                // being written: read again from a clone, the file as it was at one moment and that nobody else writes.
                // Where none can be made (not APFS, a read-only volume) the file itself is read once more
                if attempt == 0 {
                    clone = Self.clone(path)
                    url = clone ?? url
                    if let again = FileStat(path: url.path) { st = again; continue }
                }
                // already in the backups: said only when it happens some backups in a row, a file never saved at once
                if cache.knows(path), cache.skipped(path) < Self.skipsBeforeWarning { denied.append(path) } else {
                    warnings.append("\(path): modificato durante la lettura, saltato")
                }
                return nil
            }
            // racily clean: where times are kept to the second (HFS+, FAT, some NAS) a same-size rewrite in this
            // second leaves size, mtime and ctime as they are, and the cached hash would be wrong for good. Kept with a
            // date that never matches, read again next time: the path is still known to be in the backups. On ctime,
            // which only the system sets: an mtime in the future would make it racy for good
            let whole = st.ctime.timeIntervalSince1970.rounded() == st.ctime.timeIntervalSince1970 // APFS keeps nanoseconds
            let racy = whole && Date().timeIntervalSince(st.ctime) <= 2
            // a clone's inode and ctime are its own: read again next time too, as a file still being written would be
            cache.store(path: path, inode: st.inode, size: st.size, mtime: racy || clone != nil ? .distantPast : st.mtime,
                        ctime: st.ctime, hash: hash)
            return (hash, st, written)
        }
        return nil
    }

    /// A clone of the file in a private folder of its own volume: made in an instant, it takes no space and holds the
    /// file as it was at that moment. nil where it can't be made.
    static func clone(_ path: String) -> URL? {
        let fm = FileManager.default
        guard let dir = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: URL(fileURLWithPath: path), create: true) else { return nil }
        let copy = dir.appending(path: "clone")
        guard clonefile(path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else { try? fm.removeItem(at: dir); return nil }
        return copy
    }

    /// Removes a clone and its folder. shortcut: one left by a crash while a big file is read stays in the volume's
    /// temporary items until macOS clears them; remove leftovers when a backup starts if they are ever seen.
    static func discard(_ clone: URL) {
        lchflags(clone.path, 0) // a clone keeps its source's flags: an append-only log (uappnd) couldn't be removed
        try? FileManager.default.removeItem(at: clone.deletingLastPathComponent())
    }

    /// The POSIX error under a Foundation one (ENOSPC, EACCES…), wherever Foundation put it.
    public static func posixCode(_ error: Error) -> Int32? {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain {
            switch e.code {
            case NSFileWriteOutOfSpaceError: return ENOSPC
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: return EACCES
            case NSFileWriteVolumeReadOnlyError: return EROFS
            default: break
            }
        }
        let posix = e.domain == NSPOSIXErrorDomain ? e : e.userInfo[NSUnderlyingErrorKey] as? NSError
        return posix.flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil }
    }

    /// A read or a listing that may work in a while: a destination not answering yet after a sleep (a cloud file being
    /// downloaded again, a volume or a share reconnecting, one unplugged under an open descriptor). Not damage.
    public static func isTransient(_ error: Error) -> Bool {
        guard let code = posixCode(error) else { return false }
        return [EIO, ETIMEDOUT, ENXIO, ESTALE, EDEADLK, ENOTCONN, EAGAIN, ENETDOWN, EHOSTDOWN, EHOSTUNREACH, EACCES, ENOENT,
                ENOTDIR, EBADF].contains(code)
    }

    static func isPermissionDenied(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain, e.code == NSFileReadNoPermissionError { return true }
        let posix = e.userInfo[NSUnderlyingErrorKey] as? NSError ?? e
        return posix.domain == NSPOSIXErrorDomain && (posix.code == Int(EACCES) || posix.code == Int(EPERM))
    }
}

private struct AnyEncodable: Encodable {
    let value: Encodable
    init(_ value: Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
