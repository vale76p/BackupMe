import Foundation
import Testing
@testable import BackupCore

func tmp() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "BackupMeTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func write(_ text: String, to url: URL) {
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}

extension Repository {
    /// repo.json's "format", 0 when it doesn't read.
    var archiveFormat: Int {
        ((try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "repo.json")))) as? [String: Any])?["format"] as? Int ?? 0
    }
}

func objectFile(_ r: Repository, _ h: String) -> URL? {
    ["lzfse", "raw"].map { r.root.appending(path: "objects/\(h.prefix(2))/\(h).\($0)") }
        .first { FileManager.default.fileExists(atPath: $0.path) }
}

func run(_ tool: String, _ args: [String]) throws -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    p.standardInput = FileHandle.nullDevice
    try p.run()
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) { if p.isRunning { p.terminate() } }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus, out)
}

/// A small disk image of filesystem `fs`, mounted until `body` returns.
func withVolume(_ fs: String, _ body: (URL) throws -> Void) throws {
    let dir = tmp(), mount = dir.appending(path: "vol"), image = dir.appending(path: "vol.dmg")
    try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
    try #require(try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "40m", "-fs", fs, "-volname", "T", image.path]).status == 0)
    try #require(try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path]).status == 0)
    defer { _ = try? run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
    try body(mount)
}
