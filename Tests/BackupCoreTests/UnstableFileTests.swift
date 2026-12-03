import Foundation
import Testing
@testable import BackupCore

/// Files written while the backup reads them: saved from a clone where the volume can make one; elsewhere left out
/// without a warning, once they are in a backup, until it happens three backups in a row.
@Suite struct UnstableFileTests {
    let dest = tmp()
    let cacheURL = tmp().appending(path: "cache.json")
    static let line = Data("0123456789abcdef\n".utf8)
    /// 1 MB of whole lines: reading it takes long enough for the writer to change it meanwhile.
    static let floor = 61_680

    func backup(_ source: URL) throws -> (report: BackupReport, repo: Repository) {
        let repo = try Repository(destination: dest, computerName: "Mac")
        let engine = BackupEngine(repository: repo, cache: HashCache(url: cacheURL), excludes: ExcludeRules(patterns: []))
        return (try engine.run(sources: [source]), repo)
    }

    /// A file of whole lines in a new folder to back up.
    func log(in parent: URL) throws -> (source: URL, file: URL) {
        let source = parent.appending(path: "progetto", directoryHint: .isDirectory)
        let file = source.appending(path: "registro.log")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(repeatElement(Self.line, count: Self.floor).joined()).write(to: file)
        return (source, file)
    }

    /// Appends lines to `file` without a pause until `body` returns, cutting it back to 1 MB when it doubles:
    /// its size changes at every write, whatever dates the filesystem keeps.
    func whileWritten(_ file: URL, _ body: () throws -> Void) throws {
        let fd = open(file.path, O_WRONLY | O_APPEND)
        try #require(fd >= 0)
        let done = DispatchSemaphore(value: 0)
        let floor = off_t(Self.floor * Self.line.count)
        let writer = Thread {
            var written = 0
            while !Thread.current.isCancelled {
                _ = Self.line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                written += 1
                if written == Self.floor { ftruncate(fd, floor); written = 0 }
            }
            done.signal()
        }
        writer.start()
        defer { writer.cancel(); done.wait(); close(fd) }
        try body()
    }

    @Test func fileWrittenDuringTheBackupIsSavedAsItWasAtOneMoment() throws {
        let (source, file) = try log(in: tmp())
        var result: (report: BackupReport, repo: Repository)?
        try whileWritten(file) { result = try backup(source) }
        let (report, repo) = try #require(result)
        #expect(report.warnings == [])
        #expect(report.skipped == nil)
        let entries = try repo.readSnapshot(try #require(report.snapshotID)).entries
        let entry = try #require(entries.first { $0.path == "registro.log" })
        let saved = try repo.readObject(try #require(entry.hash))
        #expect(Int64(saved.count) == entry.size)
        #expect(saved.count >= Self.floor * Self.line.count)
        // lines from the start with nothing torn or missing between them: the file as it was, not a mix of two moments
        let lines = Data(repeatElement(Self.line, count: saved.count / Self.line.count + 1).joined())
        #expect(saved == lines.prefix(saved.count))
    }

    @Test func withoutClonesAFileAlreadySavedIsLeftOutQuietlyUntilTheThirdBackupInARow() throws {
        try withVolume("ExFAT") { mount in
            let (source, file) = try log(in: mount)
            #expect(try backup(source).report.warnings == [])
            try whileWritten(file) {
                for _ in 1 ... 2 {
                    let report = try backup(source).report
                    #expect(report.warnings == [])
                    #expect(report.skipped == [file.path])
                }
                let third = try backup(source).report
                #expect(third.warnings.count == 1)
                #expect(third.warnings.first?.hasPrefix(file.path + ": modificato durante la lettura") == true)
                #expect(third.skipped == nil)
            }
        }
    }

    @Test func withoutClonesAFileSavedAgainStartsTheCountAnew() throws {
        try withVolume("ExFAT") { mount in
            let (source, file) = try log(in: mount)
            _ = try backup(source)
            try whileWritten(file) { for _ in 1 ... 2 { _ = try backup(source) } }
            let saved = try backup(source).report // nobody writes it now
            #expect(saved.warnings == [])
            #expect(saved.skipped == nil)
            try whileWritten(file) {
                let report = try backup(source).report
                #expect(report.warnings == [])
                #expect(report.skipped == [file.path])
            }
        }
    }

    @Test func withoutClonesAFileNeverSavedIsWarnedAtOnce() throws {
        try withVolume("ExFAT") { mount in
            let (source, file) = try log(in: mount)
            try whileWritten(file) {
                let report = try backup(source).report
                #expect(report.warnings.count == 1)
                #expect(report.warnings.first?.hasPrefix(file.path + ": modificato durante la lettura") == true)
            }
        }
    }
}
