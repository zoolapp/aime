import Foundation
import Testing

final class WorkspaceCommandTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("aime-cli-\(UUID().uuidString)")
    var user: URL { root.appendingPathComponent("user") }

    init() throws {
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func failure(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("aime")
        process.arguments = arguments + ["--user-dir", user.path, "--shared-dir", root.path]
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus != 0)
        return String(decoding: message, as: UTF8.self)
    }

    @Test func importReportsLinkedControlDirectory() throws {
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: user.appendingPathComponent("aime"), withDestinationURL: source)
        let message = try failure(["import-squirrel", "--from", source.path, "--no-deploy"])
        #expect(message.contains("AIME 目录 aime 是符号链接，为防止误写已停止；请改为普通文件夹"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: source.path).isEmpty)
    }

    @Test func removeReportsMissingSubscription() throws {
        let message = try failure(["subscribe", "remove", "missing"])
        #expect(message.contains("未找到"))
        #expect(message.contains("missing"))
    }
}
