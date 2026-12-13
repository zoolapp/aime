import Foundation
import Testing
@testable import AIMECore

struct PathSafetyTests {
    private func checkWorkspace(_ root: URL, realRoot: URL) throws {
        let paths = AIMEPaths(userDataDir: root)
        let file = try PathSafety.checkedURL("aime/.lock", in: paths.userDataDir)
        #expect(file.path == realRoot.appendingPathComponent("aime/.lock").path)
        let lock = try #require(WorkspaceLock.acquire(paths))
        try withExtendedLifetime(lock) {
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(try WorkspaceLock.acquireChecked(paths) == nil)
            try ConfigLayers(paths: paths).prepareForDeploy()
        }
    }

    @Test func realAndSymlinkedWorkspaceRoots() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = folder.appendingPathComponent("user", isDirectory: true)
        let alias = folder.appendingPathComponent("alias", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        let resolved = try #require(realpath(root.path, nil))
        defer { free(resolved) }
        let realRoot = URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        try checkWorkspace(realRoot, realRoot: realRoot)
        try checkWorkspace(alias, realRoot: realRoot)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: "/private/tmp")))
    func privateTmpWorkspaceRoot() throws {
        var template = Array("/private/tmp/aime-f10.XXXXXX".utf8CString)
        try #require(mkdtemp(&template) != nil)
        let root = URL(fileURLWithFileSystemRepresentation: template, isDirectory: true, relativeTo: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        try checkWorkspace(root, realRoot: root)
    }

    @Test func firstLockCanCreateMissingWorkspace() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let paths = AIMEPaths(userDataDir: root)
        #expect(try WorkspaceLock.acquireChecked(paths) != nil)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("aime/.lock").path))
    }

    @Test(arguments: ["aime", "aime/imported", "aime/generated", "build"])
    func linkedWorkspaceDirectoriesSurfaceInSettingsLists(relative: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let paths = AIMEPaths(userDataDir: root.appendingPathComponent("user"))
        let link = paths.userDataDir.appendingPathComponent(relative)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let expected = "AIME 目录 \(relative) 是符号链接，为防止误写已停止；请改为普通文件夹"
        let deploy = #expect(throws: CocoaError.self) { try ConfigLayers(paths: paths).prepareForDeploy() }
        let subscriptions = #expect(throws: CocoaError.self) { try SubscriptionManager(paths: paths).checkedSubscriptions() }
        let package = #expect(throws: CocoaError.self) { try PackageManager(paths: paths).checkedInstalled("demo") }
        #expect(deploy?.localizedDescription == expected)
        #expect(subscriptions?.localizedDescription == expected)
        #expect(package?.localizedDescription == expected)
    }

    @Test func invalidLockPathThrowsInsteadOfReportingContention() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(at: root.appendingPathComponent("aime"), withDestinationURL: root)
        let error = #expect(throws: CocoaError.self) {
            try WorkspaceLock.acquireChecked(AIMEPaths(userDataDir: root))
        }
        #expect(error?.code == .fileReadInvalidFileName)
        #expect(error?.userInfo[NSFilePathErrorKey] as? String == "aime/.lock")
        #expect(throws: CocoaError.self) { try PathSafety.checkedURL("../outside", in: root) }
    }
}
