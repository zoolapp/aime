public import Foundation
import os

/// Three-layer customization on top of Rime's `*.custom.yaml` convention.
///
/// | Layer     | File                                      | Owner                          |
/// |-----------|-------------------------------------------|--------------------------------|
/// | defaults  | `SharedSupport/aime/defaults/<name>.yaml` | ships with AIME                |
/// | imported  | `aime/imported/<name>.custom.yaml`        | the user (verbatim, hand-written) |
/// | generated | `aime/generated/<name>.yaml`              | AIME Settings                  |
///
/// AIME owns the top-level `<name>.custom.yaml` and writes it as a *composed*, flat
/// patch: the `patch:` entries of all layers, later layers replacing earlier ones.
///
/// Why not reference the layers with `__patch` / `__include` from the custom file?
/// Those directives *execute* keypaths against the `patch:` node itself, turning
/// `menu/page_size: 5` into a nested `menu:` map that then replaces the whole `menu`
/// section of the target (see docs/decisions/0003-user-directory-and-patch-layering.md).
/// A literal, composed patch keeps librime's normal keypath semantics: librime applies
/// patch keys in sorted order, so a parent key (`style`) always lands before a child
/// key (`style/color_scheme`).
public struct ConfigLayers: Sendable {
    public static let shimMarker = "# Managed by AIME"

    public let paths: AIMEPaths

    public init(paths: AIMEPaths) {
        self.paths = paths
    }

    public func shimURL(_ target: ConfigTarget) -> URL {
        paths.userDataDir.appendingPathComponent("\(target.customName).custom.yaml")
    }

    public func importedURL(_ target: ConfigTarget) -> URL {
        paths.importedDir.appendingPathComponent("\(target.customName).custom.yaml")
    }

    public func generatedURL(_ target: ConfigTarget) -> URL {
        paths.generatedDir.appendingPathComponent("\(target.customName).yaml")
    }

    /// Shipped defaults; a copy in the user directory takes precedence.
    public func defaultsURL(_ target: ConfigTarget) -> URL? {
        let relative = "aime/defaults/\(target.customName).yaml"
        let user = paths.userDataDir.appendingPathComponent(relative)
        if FileManager.default.fileExists(atPath: user.path) { return user }
        guard let shared = paths.sharedDataDir?.appendingPathComponent(relative),
              FileManager.default.fileExists(atPath: shared.path) else { return nil }
        return shared
    }

    private enum CustomFile {
        case missing, managed(String), foreign(isSymlink: Bool)
        case unreadable(PatchReadError)
    }

    private struct PatchReadError: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    private func customFile(_ target: ConfigTarget, adoptingLink: Bool = false) throws -> CustomFile {
        try target.validateName()
        let relative = "\(target.customName).custom.yaml"
        let url = try PathSafety.checkedURL(relative, in: paths.userDataDir, allowLeafSymlink: true)
        func unreadable(_ reason: String, _ action: String) -> CustomFile {
            .unreadable(PatchReadError(description: "无法读取手写补丁 \(relative)（\(reason)），已保留原文件；请\(action)后重新部署"))
        }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return errno == ENOENT ? .missing : unreadable("无法访问", "检查文件权限")
        }
        let linked = info.st_mode & S_IFMT == S_IFLNK
        if linked {
            guard adoptingLink else { return .foreign(isSymlink: true) }
            guard stat(url.path, &info) == 0 else { return unreadable("链接目标不可用", "检查符号链接") }
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return unreadable(info.st_mode & S_IFMT == S_IFDIR ? "同名路径是目录" : "不是普通文件", "移走同名项")
        }
        guard let data = try? Data(contentsOf: url) else { return unreadable("读取失败", "检查文件权限") }
        guard let text = String(data: data, encoding: .utf8) else { return unreadable("不是 UTF-8 编码", "转为 UTF-8 ") }
        if linked { return .foreign(isSymlink: true) }
        return text.hasPrefix(Self.shimMarker) ? .managed(text) : .foreign(isSymlink: false)
    }

    public func hasForeignCustomFile(_ target: ConfigTarget) throws -> Bool {
        switch try customFile(target) {
        case .foreign, .unreadable: true
        case .missing, .managed: false
        }
    }

    private static func validateSchemas(_ patch: [ConfigValue.Entry]) throws {
        for entry in patch where ["schema_list", "schema_list/+", "schema_list/="].contains(entry.key) {
            for item in entry.value.listValue ?? [] {
                if let id = item["schema"]?.stringValue { try ConfigTarget.schema(id).validateName() }
            }
        }
    }

    private enum Layer { case imported, generated }

    @discardableResult
    private func checkTarget(_ target: ConfigTarget, replacing: Layer? = nil, adoptingPatch: Bool = true) throws -> CustomFile {
        let file = try customFile(target, adoptingLink: adoptingPatch)
        _ = try PathSafety.checkedURL("aime/imported/\(target.customName).custom.yaml", in: paths.userDataDir,
                                      allowLeafSymlink: true)
        _ = try PathSafety.checkedURL("aime/generated/\(target.customName).yaml", in: paths.userDataDir)
        _ = try PathSafety.checkedURL("build/\(target.configID).yaml", in: paths.userDataDir)
        // Validate a linked patch only when adopting it. Its contents never determine ownership.
        if case let .foreign(isSymlink) = file, !isSymlink || adoptingPatch {
            _ = try PathSafety.checkedURL("aime/backup", in: paths.userDataDir)
            if target == .default { try Self.validateSchemas(Self.patchEntries(at: shimURL(target))) }
        }
        // Validate the other layers before writing. The replacement is checked separately
        // so a user can still repair a bad schema list.
        if target == .default {
            try Self.validateSchemas(defaultsPatch(target))
            if replacing != .imported { try Self.validateSchemas(importedPatch(target)) }
            if replacing != .generated { try Self.validateSchemas(generatedPatch(target)) }
        }
        if case let .unreadable(error) = file, adoptingPatch { throw error }
        return file
    }

    // MARK: - Layers

    public enum LayerError: Error, CustomStringConvertible {
        case unreadable(URL, String)
        case notAPatch(URL)

        public var description: String {
            switch self {
            case let .unreadable(url, reason): "无法解析 \(url.lastPathComponent)：\(reason)"
            case let .notAPatch(url): "\(url.lastPathComponent) 的 patch 不是映射（map）"
            }
        }
    }

    /// Reads a layer's `patch:` entries. A missing file is an empty layer; an existing
    /// file that cannot be parsed is an error — silently treating it as empty would
    /// drop the user's settings from the composed shim.
    static func patchEntries(at url: URL?) throws -> [ConfigValue.Entry] {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return [] }
        let document: ConfigValue
        do { document = try ConfigValue.load(contentsOf: url) } catch {
            throw LayerError.unreadable(url, String(describing: error))
        }
        guard let patch = document["patch"] else { return [] }
        if case .null = patch { return [] }
        guard let entries = patch.entries else { throw LayerError.notAPatch(url) }
        return entries
    }

    public func defaultsPatch(_ target: ConfigTarget) throws -> [ConfigValue.Entry] {
        try target.validateName()
        return try Self.patchEntries(at: defaultsURL(target))
    }
    public func importedPatch(_ target: ConfigTarget) throws -> [ConfigValue.Entry] {
        try target.validateName()
        return try Self.patchEntries(at: importedURL(target))
    }
    public func generatedPatch(_ target: ConfigTarget) throws -> [ConfigValue.Entry] {
        try target.validateName()
        return try Self.patchEntries(at: generatedURL(target))
    }

    public func generatedValue(_ target: ConfigTarget, keypath: String) -> ConfigValue? {
        (try? generatedPatch(target))?.last { $0.key == keypath }?.value
    }

    /// Merges layers into one literal patch.
    ///
    /// * Across layers, a key replaces the same key and every descendant key of earlier
    ///   layers (`style` drops an earlier `style/font_point`).
    /// * Within one layer nothing is removed: librime applies a patch in sorted key
    ///   order, so a parent key already lands before its children.
    /// * An append (`k/+`) whose target an earlier layer replaced (`k` or `k/=`) is folded
    ///   into that list, because sorted order would otherwise run the append first.
    public static func compose(_ layers: [[ConfigValue.Entry]]) -> [ConfigValue.Entry] {
        var composed: [ConfigValue.Entry] = []
        for layer in layers {
            let entries = layer.flatMap(expandCollections)
            let earlierCount = composed.count
            var earlier = Array(composed[..<earlierCount])
            var current: [ConfigValue.Entry] = []
            for entry in entries {
                let key = entry.key
                if key.hasSuffix("/+") {
                    let base = String(key.dropLast(2))
                    if let index = earlier.lastIndex(where: { $0.key == base || $0.key == base + "/=" }),
                       let list = earlier[index].value.listValue, let extra = entry.value.listValue {
                        earlier[index].value = .list(list + extra)
                    } else if let index = earlier.lastIndex(where: { $0.key == key }),
                              let list = earlier[index].value.listValue, let extra = entry.value.listValue {
                        earlier[index].value = .list(list + extra)
                    } else {
                        current.append(entry)
                    }
                    continue
                }
                let base = key.hasSuffix("/=") ? String(key.dropLast(2)) : key
                earlier.removeAll { $0.key == key || $0.key == base || $0.key == base + "/=" || $0.key.hasPrefix(base + "/") }
                current.append(entry)
            }
            composed = earlier + current
        }
        return composed
    }

    /// Keys whose children are independent named items. Patching the whole map (common
    /// in squirrel.custom.yaml) would wipe the items AIME ships, so it is split into one
    /// key per item: user items still win, shipped items survive.
    static let collectionKeys: Set<String> = ["preset_color_schemes", "app_options"]

    static func expandCollections(_ entry: ConfigValue.Entry) -> [ConfigValue.Entry] {
        // Older AIME versions serialized an empty YAML scalar as "". Collection keys
        // cannot be strings: librime otherwise rejects later child patches (#22).
        if collectionKeys.contains(entry.key), entry.value == .string("") {
            return [.init(entry.key, .null)]
        }
        // An empty map keeps its meaning ("clear the collection").
        guard collectionKeys.contains(entry.key), let children = entry.value.entries, !children.isEmpty else { return [entry] }
        // Directives (`__include: squirrel.yaml:/preset_color_schemes`) act on the whole map, so
        // they are merged into it (`/+`) instead of becoming an item named `__include`.
        let directives = children.filter { $0.key.hasPrefix("__") }
        let merge = directives.isEmpty ? [] : [ConfigValue.Entry("\(entry.key)/+", .map(directives))]
        return merge + children.filter { !$0.key.hasPrefix("__") }.map { ConfigValue.Entry("\(entry.key)/\($0.key)", $0.value) }
    }

    /// librime attaches `<name>.custom:/patch?` as an optional patch: when any reference in it
    /// fails to resolve, the whole patch is dropped without an error, AIME Settings included
    /// (#22: an imported `__include: squirrel.yaml:/style`, a file the importer skips, kept every
    /// color scheme chosen in Settings from taking effect). References to config files found in
    /// neither data directory are made optional, so librime skips just that include.
    func softenMissingReferences(_ value: ConfigValue) -> ConfigValue {
        switch value {
        case let .map(entries):
            return .map(entries.map { entry in
                guard entry.key == "__include" || entry.key == "__patch" else {
                    return .init(entry.key, softenMissingReferences(entry.value))
                }
                switch entry.value {
                case let .string(reference): return .init(entry.key, .string(softened(reference)))
                case let .list(items):
                    return .init(entry.key, .list(items.map {
                        if case let .string(reference) = $0 { .string(softened(reference)) } else { softenMissingReferences($0) }
                    }))
                default: return .init(entry.key, softenMissingReferences(entry.value))
                }
            })
        case let .list(items):
            return .list(items.map(softenMissingReferences))
        default:
            return value
        }
    }

    /// `resource:/key/path` → `resource:/key/path?` when `resource.yaml` does not exist.
    /// Local references (`/key`, `:/key`) and already optional ones are kept.
    func softened(_ reference: String) -> String {
        guard !reference.hasSuffix("?"), let sharedDir = paths.sharedDataDir,
              let separator = reference.firstIndex(of: ":"), separator != reference.startIndex
        else { return reference }
        var resource = String(reference[..<separator])
        if resource.hasSuffix(".yaml") { resource.removeLast(".yaml".count) }
        let exists = [paths.userDataDir, sharedDir].contains {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("\(resource).yaml").path)
        }
        return exists ? reference : reference + "?"
    }

    public func composedPatch(_ target: ConfigTarget) throws -> [ConfigValue.Entry] {
        Self.compose([try defaultsPatch(target), try importedPatch(target), try generatedPatch(target)])
    }

    /// Writes the composed shim. A pre-existing hand-written custom file is moved into
    /// the imported layer first so nothing the user wrote is lost.
    public func installShim(_ target: ConfigTarget) throws {
        let file = try checkTarget(target)
        _ = try checkedDirtyTargets()
        let fm = FileManager.default
        try fm.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.generatedDir, withIntermediateDirectories: true)
        let shim = shimURL(target)
        if case let .foreign(isSymlink) = file {
            let imported = importedURL(target)
            let destination = isSymlink ? try fm.destinationOfSymbolicLink(atPath: shim.path) : nil
            if fm.fileExists(atPath: imported.path) { try backup(imported) }
            if let destination, !destination.hasPrefix("/") {
                // Keep the original base, including the filesystem's handling of symlinks before "..".
                let absolute = shim.deletingLastPathComponent().path + "/" + destination
                try fm.createSymbolicLink(atPath: imported.path, withDestinationPath: absolute)
                try fm.removeItem(at: shim)
            } else {
                try fm.moveItem(at: shim, to: imported)
            }
        }
        let patch = softenMissingReferences(.map(try composedPatch(target))).entries ?? []
        let header = """
        \(Self.shimMarker) — do not edit by hand; regenerated before every deploy.
        # Layers, in order (later wins):
        #   defaults   aime/defaults/\(target.customName).yaml (shipped with AIME)
        #   imported   aime/imported/\(target.customName).custom.yaml (edit this for hand-written patches)
        #   generated  aime/generated/\(target.customName).yaml (AIME Settings)

        """
        let body = patch.isEmpty ? "patch: {}\n" : try ConfigValue.map([.init("patch", .map(patch))]).yamlString()
        let contents = header + body
        if case let .managed(previous) = file, previous == contents { return }
        try contents.write(to: shim, atomically: true, encoding: .utf8)
        try invalidateBuild(target)
    }

    /// Sets (or removes, when `value` is nil) one keypath in the generated layer.
    public func setGenerated(_ target: ConfigTarget, keypath: String, value: ConfigValue?) throws {
        try updateGenerated(target) { patch in
            if let index = patch.firstIndex(where: { $0.key == keypath }) {
                if let value { patch[index].value = value } else { patch.remove(at: index) }
            } else if let value {
                patch.append(ConfigValue.Entry(keypath, value))
            }
        }
    }

    public func updateGenerated(_ target: ConfigTarget, _ body: (inout [ConfigValue.Entry]) throws -> Void) throws {
        try checkTarget(target, replacing: .generated)
        _ = try checkedDirtyTargets()
        // Throws on a corrupt generated file instead of overwriting it with one edit.
        var patch = try generatedPatch(target)
        try body(&patch)
        try Self.validateSchemas(patch)
        try FileManager.default.createDirectory(at: paths.generatedDir, withIntermediateDirectories: true)
        let header = "# Generated by AIME Settings. Safe to delete to reset visual settings.\n"
        let body = patch.isEmpty ? "patch: {}\n" : try ConfigValue.map([.init("patch", .map(patch))]).yamlString()
        try (header + body).write(to: generatedURL(target), atomically: true, encoding: .utf8)
        try installShim(target)
    }

    /// Replaces the whole imported layer for a target with raw YAML (advanced editor).
    public func writeImported(_ target: ConfigTarget, yaml: String) throws {
        try checkTarget(target, replacing: .imported)
        _ = try checkedDirtyTargets()
        let document = try ConfigValue.parse(yaml: yaml)
        if let patch = document["patch"], patch.entries == nil, patch != .null {
            throw LayerError.notAPatch(importedURL(target))
        }
        try Self.validateSchemas(document["patch"]?.entries ?? [])
        try FileManager.default.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        try yaml.write(to: importedURL(target), atomically: true, encoding: .utf8)
        try installShim(target)
    }

    /// Moves a file into `aime/backup/<timestamp>/` instead of deleting it.
    public func backup(_ url: URL) throws {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let folder = try PathSafety.checkedURL("aime/backup/\(stamp)", in: paths.userDataDir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var destination = folder.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            destination = folder.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        }
        try FileManager.default.moveItem(at: url, to: destination)
    }

    // MARK: - Deploy bookkeeping

    /// librime compares source timestamps at one-second resolution, so two edits within
    /// the same second would be missed. Edited targets are recorded as dirty and their
    /// built files are dropped right before the next deploy (`prepareForDeploy`), which
    /// keeps `build/` readable for the settings UI in the meantime.
    public func invalidateBuild(_ target: ConfigTarget) throws {
        try target.validateName()
        _ = try readList(deployingListURL)
        var dirty = try readList(dirtyListURL)
        dirty.insert(target.configID)
        try FileManager.default.createDirectory(at: paths.aimeDir, withIntermediateDirectories: true)
        try dirty.sorted().joined(separator: "\n").write(to: dirtyListURL, atomically: true, encoding: .utf8)
    }

    var dirtyListURL: URL { paths.aimeDir.appendingPathComponent(".dirty") }

    /// Targets taken by a deploy that has not been acknowledged yet (`markDeployed`).
    /// Edits made while it runs go to `dirtyListURL`, so they are never acknowledged
    /// by a deploy that may have read the files before they changed.
    var deployingListURL: URL { paths.aimeDir.appendingPathComponent(".dirty.deploying") }

    /// Everything still waiting for a successful deploy.
    public func dirtyTargets() -> Set<String> {
        (try? checkedDirtyTargets()) ?? []
    }

    private func checkedDirtyTargets() throws -> Set<String> {
        try readList(dirtyListURL).union(readList(deployingListURL))
    }

    private func readList(_ url: URL) throws -> Set<String> {
        let file = try PathSafety.checkedURL("aime/\(url.lastPathComponent)", in: paths.userDataDir)
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        // Split on LF bytes so a CR stays on its own invalid line, not the next target.
        var names = Set<String>()
        for line in data.split(separator: 0x0A) {
            guard let name = String(bytes: line, encoding: .utf8), PathSafety.isSafeComponent(name) else { continue }
            _ = try PathSafety.checkedURL("build/\(name).yaml", in: paths.userDataDir)
            names.insert(name)
        }
        return names
    }

    /// Re-composes every managed shim (picking up hand edits to imported files and new
    /// shipped defaults), then removes built output of dirty targets so librime rebuilds
    /// them. Call immediately before starting maintenance; acknowledge success with
    /// `markDeployed()` so failed deployments remain retryable.
    @discardableResult
    public func prepareForDeploy(extraTargets: [ConfigTarget] = []) throws -> [String] {
        // Migrations and vocabulary mounts can write layers too. Check the entire batch first.
        _ = try checkedDirtyTargets()
        var blocked: [ConfigTarget: PatchReadError] = [:]
        func preflight(_ target: ConfigTarget, required: Bool) throws {
            do { try checkTarget(target, adoptingPatch: required) }
            catch let error as PatchReadError { blocked[target] = error }
        }
        try preflight(.default, required: extraTargets.contains(.default))
        let subscriptions = SubscriptionManager(paths: paths)
        let schemas = try subscriptions.checkedMountSchemas()
        let targets = Set(try checkedManagedTargets() + extraTargets + schemas.map(ConfigTarget.schema))
        for target in targets.union([.frontend]) where target != .default {
            try preflight(target, required: targets.contains(target))
        }
        migrateStyleOverrides()
        migrateSpellingVariants()
        // Vocabulary tables (bundled + subscribed) are regenerated only when their inputs changed.
        do {
            try subscriptions.ensureTables(excluding: Set(blocked.keys))
        } catch {
            // Keep the previous tables; vocabulary is never worth failing a deploy for.
            Logger(subsystem: "app.zool.aime", category: "vocabulary").error("vocabulary tables: \(String(describing: error), privacy: .public)")
        }
        // A broken layer aborts the deploy; the previous build stays in place.
        let writable = Set(try checkedManagedTargets() + extraTargets).subtracting(blocked.keys)
        for target in writable.sorted(by: { $0.configID < $1.configID }) {
            try installShim(target)
        }
        // Keep the previous build and all pending edits until every required patch is readable.
        if !blocked.isEmpty {
            throw PatchReadError(description: blocked.values.map(\.description).sorted().joined(separator: "\n"))
        }
        let dirty = try checkedDirtyTargets().sorted()
        // Hand the pending targets to this deploy (keeping any a failed one left behind);
        // later edits start a fresh dirty list.
        try? dirty.joined(separator: "\n").write(to: deployingListURL, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: dirtyListURL)
        for configID in dirty {
            try? FileManager.default.removeItem(at: paths.builtConfig(configID))
        }
        return dirty
    }

    /// Acknowledges the deploy started by the last `prepareForDeploy`. Without it (a
    /// failed deploy) its targets stay pending and the next deploy rebuilds them.
    public func markDeployed() {
        guard (try? readList(deployingListURL)) != nil else { return }
        try? FileManager.default.removeItem(at: deployingListURL)
    }

    /// Visual settings made in AIME Settings live under `style/aime/*` (they win over the
    /// color scheme). Older versions wrote them to `style/*`; move those once.
    func migrateStyleOverrides() {
        let moved = SettingCatalog.bundled.settings
            .filter { $0.file == "frontend" && $0.keypath.hasPrefix("style/aime/") }
            .map { (old: "style/" + $0.keypath.dropFirst("style/aime/".count), new: $0.keypath) }
        guard let patch = try? generatedPatch(.frontend), patch.contains(where: { entry in moved.contains { $0.old == entry.key } }) else { return }
        try? updateGenerated(.frontend) { patch in
            for pair in moved {
                guard let index = patch.firstIndex(where: { $0.key == pair.old }) else { continue }
                let value = patch[index].value
                patch.remove(at: index)
                if !patch.contains(where: { $0.key == pair.new }) { patch.append(.init(pair.new, value)) }
            }
        }
    }

    /// Fuzzy pinyin toggled on a double-pinyin schema by 0.1.6 and earlier sits after the
    /// schema's xform/xlit rules and never matches (#9); move it back in front once.
    func migrateSpellingVariants(catalog: SettingCatalog = .bundled) {
        let keypath = "speller/algebra"
        for target in managedTargets() {
            guard case .schema = target, let patch = try? generatedPatch(target),
                  let list = patch.first(where: { $0.key == keypath })?.value.listValue else { continue }
            let fixed = SettingsStore.relocatingMisplacedVariants(list, keypath: keypath, catalog: catalog)
            guard fixed != list else { continue }
            try? updateGenerated(target) { patch in
                guard let index = patch.firstIndex(where: { $0.key == keypath }) else { return }
                patch[index] = .init(keypath, .list(fixed))
            }
        }
    }

    /// Every target that currently has a shim in the user directory.
    public func managedTargets() -> [ConfigTarget] {
        (try? checkedManagedTargets()) ?? []
    }

    private func checkedManagedTargets() throws -> [ConfigTarget] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: paths.userDataDir.path) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        return try names.sorted().compactMap { name in
            guard name.hasSuffix(".custom.yaml") else { return nil }
            let target = ConfigTarget(customName: String(name.dropLast(".custom.yaml".count)))
            guard case .managed = try customFile(target) else { return nil }
            return target
        }
    }
}

extension ConfigTarget {
    /// Inverse of `customName`.
    public init(customName: String) {
        switch customName {
        case "default": self = .default
        case "aime": self = .frontend
        default: self = .schema(customName)
        }
    }
}
