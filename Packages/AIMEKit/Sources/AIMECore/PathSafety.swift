import Foundation

enum PathSafety {
    static func isSafeComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.unicodeScalars.contains {
            $0 == "/" || $0 == "\\" || CharacterSet.controlCharacters.contains($0)
        }
    }

    static func invalidPath(_ relative: String, reason: String = "文件路径无效") -> CocoaError {
        CocoaError(.fileReadInvalidFileName, userInfo: [
            NSFilePathErrorKey: relative, NSLocalizedDescriptionKey: "\(reason)：\(relative)",
        ])
    }

    static func posixError(_ number: Int32, relative: String) -> POSIXError {
        let code = POSIXErrorCode(rawValue: number) ?? .EIO
        return POSIXError(code, userInfo: [
            NSFilePathErrorKey: relative, NSLocalizedDescriptionKey: "\(POSIXError(code).localizedDescription)：\(relative)",
        ])
    }

    static func isSymlink(_ url: URL, relative: String) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info.st_mode & S_IFMT == S_IFLNK }
        if errno == ENOENT { return false }
        throw posixError(errno, relative: relative)
    }

    private static func canonicalRoot(_ root: URL, relative: String, allowMissing: Bool = true) throws -> URL {
        guard let path = realpath(root.path, nil) else {
            // First-run callers may check a path before creating the workspace.
            if allowMissing && errno == ENOENT { return root }
            throw posixError(errno, relative: relative)
        }
        defer { free(path) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
    }

    private static let workspaceDirectories = ["aime", "aime/imported", "aime/generated", "build"]

    static func checkWorkspaceDirectories(in root: URL) throws {
        for directory in workspaceDirectories { _ = try checkedURL(directory, in: root) }
    }

    /// Check each component below the trusted root, including dangling links.
    /// Only callers that handle the leaf link themselves may opt out of its check.
    static func checkedURL(_ relative: String, in root: URL, allowLeafSymlink: Bool = false) throws -> URL {
        try checkedPath(relative, in: root, allowLeafSymlink: allowLeafSymlink).url
    }

    /// Manifest reads may encounter internal directory links. Return the outermost
    /// link so a package change can detach it before using the strict writer.
    static func checkedPath(_ relative: String, in root: URL, allowLeafSymlink: Bool = false,
                            allowInternalDirectories: Bool = false) throws -> (url: URL, link: String?) {
        let components = relative.components(separatedBy: "/")
        guard components.allSatisfy(isSafeComponent) else { throw invalidPath(relative) }
        let base = try canonicalRoot(root, relative: relative)
        var url = base
        var link: String?
        for (index, component) in components.enumerated() {
            url.appendPathComponent(component, isDirectory: false)
            if allowLeafSymlink && index == components.count - 1 { continue }
            if try isSymlink(url, relative: relative) {
                let prefix = components[...index].joined(separator: "/")
                if workspaceDirectories.contains(prefix) {
                    throw CocoaError(.fileReadInvalidFileName, userInfo: [
                        NSFilePathErrorKey: relative,
                        NSLocalizedDescriptionKey: "AIME 目录 \(prefix) 是符号链接，为防止误写已停止；请改为普通文件夹",
                    ])
                }
                if allowInternalDirectories && index < components.count - 1 {
                    let resolved = try canonicalRoot(url, relative: relative, allowMissing: false)
                    guard resolved.pathComponents.starts(with: base.pathComponents) else { throw invalidPath(relative) }
                    if link == nil { link = prefix }
                    continue
                }
                throw invalidPath(relative, reason: "路径中包含符号链接")
            }
        }
        // Standardizing separately can strip /private only from the existing root.
        guard url.pathComponents.starts(with: base.pathComponents) else {
            throw invalidPath(relative)
        }
        return (url, link)
    }
}
