import Foundation
import Testing
@testable import AIMECore
import RimeKit

/// Proves the shim → imported → generated layering against a real librime deploy.
@MainActor
@Suite(.serialized)
struct PatchLayeringTests {
    let shared: URL
    let paths: AIMEPaths
    let layers: ConfigLayers

    init() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aime-layers-\(UUID().uuidString)")
        shared = root.appendingPathComponent("shared")
        paths = AIMEPaths(userDataDir: root.appendingPathComponent("user"), sharedDataDir: root.appendingPathComponent("shared"))
        layers = ConfigLayers(paths: paths)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.userDataDir, withIntermediateDirectories: true)
        try """
        config_version: "test"
        schema_list: []
        menu:
          page_size: 5
          alternative_select_keys: "123456789"
        switcher:
          caption: 〔方案选单〕
          hotkeys: [F4]
        engine:
          processors: [ascii_composer, speller]
          translators: [script_translator]
        """.write(to: shared.appendingPathComponent("default.yaml"), atomically: true, encoding: .utf8)
    }

    private func deploy() throws -> ConfigValue {
        let engine = RimeEngine.shared
        engine.initialize(RimeTraits(sharedDataDir: shared, userDataDir: paths.userDataDir, minLogLevel: 2))
        try layers.prepareForDeploy()
        engine.deployAndWait()
        return try ConfigValue.load(contentsOf: paths.builtConfig("default"))
    }

    static let handWritten = """
    # 我的配置（注释必须被保留）
    patch:
      menu/page_size: 9
      switcher/caption: 「方案选单」
    """

    @Test func importedLayerApplies() throws {
        try FileManager.default.createDirectory(at: paths.userDataDir, withIntermediateDirectories: true)
        try Self.handWritten.write(to: layers.shimURL(.default), atomically: true, encoding: .utf8)
        try layers.installShim(.default)

        // The hand-written file moved verbatim into the imported layer.
        #expect(try String(contentsOf: layers.importedURL(.default), encoding: .utf8) == Self.handWritten)
        #expect(try layers.hasForeignCustomFile(.default) == false)

        let built = try deploy()
        #expect(built.value(at: "menu/page_size")?.intValue == 9)
        #expect(built.value(at: "switcher/caption")?.stringValue == "「方案选单」")
    }

    @Test func generatedLayerOverridesImported() throws {
        try Self.handWritten.write(to: layers.shimURL(.default), atomically: true, encoding: .utf8)
        try layers.setGenerated(.default, keypath: "menu/page_size", value: 5)
        #expect(layers.generatedValue(.default, keypath: "menu/page_size") == 5)

        var built = try deploy()
        #expect(built.value(at: "menu/page_size")?.intValue == 5)
        // Untouched imported values survive.
        #expect(built.value(at: "switcher/caption")?.stringValue == "「方案选单」")

        try layers.setGenerated(.default, keypath: "menu/page_size", value: nil)
        built = try deploy()
        #expect(built.value(at: "menu/page_size")?.intValue == 9)
    }

    @Test func defaultsLayerAppendsWithoutClobbering() throws {
        let sharedDefaults = shared.appendingPathComponent("aime/defaults")
        try FileManager.default.createDirectory(at: sharedDefaults, withIntermediateDirectories: true)
        try "patch:\n  engine/translators/+:\n    - table_translator@extra\n".write(
            to: sharedDefaults.appendingPathComponent("default.yaml"), atomically: true, encoding: .utf8)
        try Self.handWritten.write(to: layers.shimURL(.default), atomically: true, encoding: .utf8)
        try layers.installShim(.default)
        let built = try deploy()
        #expect(built.value(at: "engine/processors")?.listValue == ["ascii_composer", "speller"])
        #expect(built.value(at: "engine/translators")?.listValue == ["script_translator", "table_translator@extra"])
        #expect(built.value(at: "menu/page_size")?.intValue == 9)
        #expect(built.value(at: "menu/alternative_select_keys")?.stringValue == "123456789")
    }

    @Test func composeRespectsLayerPrecedence() {
        let composed = ConfigLayers.compose([
            [.init("style/font_point", 14), .init("engine/translators/+", ["a"])],
            [.init("style", .map([.init("font_point", 16)])), .init("engine/translators/+", ["b"])],
            [.init("style/color_scheme", "ink")],
        ])
        #expect(composed.map(\.key) == ["engine/translators/+", "style", "style/color_scheme"])
        #expect(composed.first?.value == ["a", "b"])
    }

    @Test func collectionMapsMergeInsteadOfReplacing() {
        let composed = ConfigLayers.compose([
            [.init("preset_color_schemes/aime_light", .map([.init("name", "AIME")]))],
            [.init("preset_color_schemes", .map([.init("mac_light", .map([.init("name", "Mac")]))])),
             .init("style", .map([.init("color_scheme", "mac_light")]))],
        ])
        #expect(composed.map(\.key) == ["preset_color_schemes/aime_light", "preset_color_schemes/mac_light", "style"])
    }

    @Test func collectionDirectivesMergeInsteadOfBecomingItems() {
        let composed = ConfigLayers.compose([[
            .init("preset_color_schemes", .map([
                .init("__include", "squirrel.yaml:/preset_color_schemes"),
                .init("mac_light", .map([.init("name", "Mac")])),
            ])),
        ]])
        #expect(composed.map(\.key) == ["preset_color_schemes/+", "preset_color_schemes/mac_light"])
        #expect(composed.first?.value == .map([.init("__include", "squirrel.yaml:/preset_color_schemes")]))
    }

    /// #22: one unresolvable include used to drop the whole optional patch, Settings included.
    @Test func missingIncludeDoesNotDropThePatch() throws {
        try "switcher:\n  hotkeys: [F9]\n".write(to: paths.userDataDir.appendingPathComponent("extra.yaml"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        try """
        patch:
          menu:
            __include: squirrel.yaml:/menu
            page_size: 9
          switcher:
            __include: extra:/switcher
        """.write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)
        try layers.setGenerated(.default, keypath: "switcher/caption", value: "「方案」")

        let shim = try ConfigValue.load(contentsOf: layers.shimURL(.default))
        #expect(shim["patch"]?["menu"]?["__include"]?.stringValue == "squirrel.yaml:/menu?")
        #expect(shim["patch"]?["switcher"]?["__include"]?.stringValue == "extra:/switcher")
        let built = try deploy()
        #expect(built.value(at: "menu/page_size")?.intValue == 9)
        #expect(built.value(at: "switcher/hotkeys")?.listValue == ["F9"])
        #expect(built.value(at: "switcher/caption")?.stringValue == "「方案」")
    }

    @Test(arguments: ["", "\"\""])
    func emptyImportedCollectionKeepsSelectedSkin(empty: String) throws {
        try FileManager.default.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        try """
        patch:
          app_options: \(empty)
          style:
            color_scheme: flat_light
            color_scheme_dark: flat_dark
          preset_color_schemes/wechat_light:
            name: 微信浅色
            back_color: 0xFFFFFF
          app_options/com.apple.Terminal:
            ascii_mode: true
          style/color_scheme: wechat_light
        """.write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)
        try layers.setGenerated(.default, keypath: "menu/page_size", value: 9)
        let built = try deploy()
        #expect(built.value(at: "style/color_scheme")?.stringValue == "wechat_light")
        #expect(built.value(at: "preset_color_schemes/wechat_light/name")?.stringValue == "微信浅色")
        #expect(built.value(at: "app_options/com.apple.Terminal/ascii_mode")?.boolValue == true)
        #expect(built.value(at: "menu/page_size")?.intValue == 9)
        // Empty strings remain strings outside collection keys.
        #expect(try ConfigValue.parse(yaml: "label: \"\"\n")["label"] == .string(""))
    }

    @Test func sameLayerParentAndChildBothSurvive() {
        let composed = ConfigLayers.compose([[
            .init("style/font_point", 22), .init("style", .map([.init("color_scheme", "dark")])),
        ]])
        #expect(Set(composed.map(\.key)) == ["style/font_point", "style"])
    }

    @Test func appendFoldsIntoEarlierReplacement() {
        let composed = ConfigLayers.compose([
            [.init("items/=", ["A"])],
            [.init("items/+", ["B"])],
        ])
        #expect(composed.map(\.key) == ["items/="])
        #expect(composed.first?.value == ["A", "B"])
    }

    @Test func corruptLayerIsAnErrorNotAnEmptyPatch() throws {
        try FileManager.default.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        try "patch:\n  menu/page_size: 9\n".write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)
        try layers.installShim(.default)
        let good = try String(contentsOf: layers.shimURL(.default), encoding: .utf8)
        try "patch: [unclosed\n".write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try layers.installShim(.default) }
        #expect(throws: (any Error).self) { try layers.setGenerated(.default, keypath: "menu/page_size", value: 5) }
        // The last good shim is kept.
        #expect(try String(contentsOf: layers.shimURL(.default), encoding: .utf8) == good)
    }

    @Test func dirtyTargetsSurvivePreparationAndRetryUntilMarkedDeployed() throws {
        let fm = FileManager.default
        try layers.setGenerated(.default, keypath: "menu/page_size", value: 7)
        try layers.setGenerated(.frontend, keypath: "style/color_scheme", value: "aime_light")
        try fm.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        let untouched = paths.builtConfig("untouched.schema")
        try "schema: {}\n".write(to: untouched, atomically: true, encoding: .utf8)
        let expected = ["aime", "default"]

        // A failed deploy may leave partial output. Each retry must invalidate it,
        // even when the composed shims have not changed since the previous attempt.
        for _ in 0..<2 {
            for configID in expected {
                try "partial: true\n".write(to: paths.builtConfig(configID), atomically: true, encoding: .utf8)
            }
            #expect(try layers.prepareForDeploy() == expected)
            #expect(fm.fileExists(atPath: layers.deployingListURL.path))
            #expect(layers.dirtyTargets() == Set(expected))
            for configID in expected {
                #expect(!fm.fileExists(atPath: paths.builtConfig(configID).path))
            }
            #expect(fm.fileExists(atPath: untouched.path))
        }

        layers.markDeployed()
        #expect(!fm.fileExists(atPath: layers.deployingListURL.path))
        #expect(layers.dirtyTargets().isEmpty)
        #expect(try layers.prepareForDeploy().isEmpty)
        layers.markDeployed() // Acknowledging an already clean workspace is harmless.
        #expect(layers.dirtyTargets().isEmpty)
    }

    @Test func editDuringDeployOutlivesItsAcknowledgement() throws {
        try layers.setGenerated(.default, keypath: "menu/page_size", value: 7)
        #expect(try layers.prepareForDeploy() == ["default"])
        // The user changes the same target again while librime is still building.
        try layers.setGenerated(.default, keypath: "menu/page_size", value: 9)
        layers.markDeployed()
        #expect(layers.dirtyTargets() == ["default"])
        #expect(try layers.prepareForDeploy() == ["default"])
    }

    @Test func failedPreparationPreservesDirtyTargetsAndBuiltOutput() throws {
        let fm = FileManager.default
        try layers.setGenerated(.default, keypath: "menu/page_size", value: 7)
        try fm.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        let built = paths.builtConfig("default")
        let previous = "menu: {page_size: 5}\n"
        try previous.write(to: built, atomically: true, encoding: .utf8)
        try "patch: [unclosed\n".write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)

        #expect(throws: (any Error).self) { try layers.prepareForDeploy() }
        #expect(fm.fileExists(atPath: layers.dirtyListURL.path))
        #expect(layers.dirtyTargets() == ["default"])
        #expect(try String(contentsOf: built, encoding: .utf8) == previous)
    }

    @Test func unsafeSchemasAreIgnoredOnReadAndRejectedOnWrite() throws {
        let store = SettingsStore(paths: paths)
        try "schema:\n  schema_id: ../user\n".write(
            to: shared.appendingPathComponent("bad.schema.yaml"), atomically: true, encoding: .utf8)
        #expect(SchemaDiscovery.available(paths: paths).isEmpty)
        let list = "schema_list: [{schema: ../user}, {schema: demo.v2}]\n"
        try FileManager.default.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        try list.write(to: paths.builtConfig("default"), atomically: true, encoding: .utf8)
        #expect(store.enabledSchemas() == ["demo.v2"])
        #expect(store.pendingSchemas() == ["demo.v2"])
        #expect(throws: (any Error).self) { try store.setEnabledSchemas(["demo", "../user"]) }
        #expect(throws: (any Error).self) { try layers.writeImported(.default, yaml: "patch:\n  " + list) }
        #expect(!FileManager.default.fileExists(atPath: paths.aimeDir.path))
        try FileManager.default.createDirectory(at: paths.generatedDir, withIntermediateDirectories: true)
        try ("patch:\n  " + list).write(to: layers.generatedURL(.default), atomically: true, encoding: .utf8)
        #expect(store.pendingSchemas() == ["demo.v2"])
        #expect(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [.frontend]) }
        #expect(!FileManager.default.fileExists(atPath: layers.shimURL(.frontend).path))
    }

    @Test func invalidSchemaListStopsBeforeOtherLayerWrites() throws {
        let invalid = "patch:\n  schema_list: [{schema: ../user}]\n"
        try FileManager.default.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        try invalid.write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try layers.setGenerated(.default, keypath: "menu/page_size", value: 8) }
        #expect(!FileManager.default.fileExists(atPath: layers.generatedURL(.default).path))
        try FileManager.default.moveItem(at: layers.importedURL(.default), to: layers.shimURL(.default))
        #expect(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [.frontend]) }
        #expect(!FileManager.default.fileExists(atPath: layers.shimURL(.frontend).path))
        #expect(try String(contentsOf: layers.shimURL(.default), encoding: .utf8) == invalid)
    }

    @Test(arguments: ["../user", "", ".", "..", "bad\\name", "bad\nname"])
    func unsafeTargetsLeaveAdjacentFilesUntouched(_ id: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.aimeDir, withIntermediateDirectories: true)
        let adjacent = [paths.aimeDir.appendingPathComponent("user.yaml"),
                        paths.aimeDir.appendingPathComponent("user.custom.yaml"),
                        paths.userDataDir.deletingLastPathComponent().appendingPathComponent("user.custom.yaml")]
        for url in adjacent { try Self.handWritten.write(to: url, atomically: true, encoding: .utf8) }
        let target = ConfigTarget.schema(id)
        #expect(throws: (any Error).self) { try layers.invalidateBuild(target) }
        #expect(throws: (any Error).self) { try layers.setGenerated(target, keypath: "a", value: 1) }
        #expect(throws: (any Error).self) { try layers.writeImported(target, yaml: "patch: {}") }
        #expect(throws: (any Error).self) { try layers.installShim(target) }
        #expect(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [.default, target]) }
        for url in adjacent { #expect(try String(contentsOf: url, encoding: .utf8) == Self.handWritten) }
        #expect(!fm.fileExists(atPath: paths.generatedDir.path))
        #expect(!fm.fileExists(atPath: layers.shimURL(.default).path))
    }

    @Test(arguments: [false, true])
    func invalidDirtyLinesAreDroppedWithoutLosingValidTargets(deploying: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.aimeDir, withIntermediateDirectories: true)
        let list = deploying ? layers.deployingListURL : layers.dirtyListURL
        var dirty = Data("default\n../x\nwindows\r\nvalid.schema\nbad\\name\n".utf8)
        if deploying { dirty.append(0xFF) }
        try dirty.write(to: list)
        let files = [paths.builtConfig("windows"), paths.userDataDir.appendingPathComponent("x.yaml")]
        for url in files { try Self.handWritten.write(to: url, atomically: true, encoding: .utf8) }
        try Self.handWritten.write(to: paths.builtConfig("default"), atomically: true, encoding: .utf8)
        try layers.setGenerated(.frontend, keypath: "style/color_scheme", value: "aime_light")
        let expected = ["aime", "default", "valid.schema"]
        let clean = expected.joined(separator: "\n")
        #expect(try String(contentsOf: layers.dirtyListURL, encoding: .utf8) == (deploying ? "aime" : clean))
        #expect(try layers.prepareForDeploy() == expected)
        #expect(try String(contentsOf: layers.deployingListURL, encoding: .utf8) == clean)
        #expect(!fm.fileExists(atPath: paths.builtConfig("default").path))
        for url in files { #expect(try String(contentsOf: url, encoding: .utf8) == Self.handWritten) }
    }

    @Test func generatedSettingsComposeWithLinkedCustomPatch() throws {
        let fm = FileManager.default
        let outside = shared.appendingPathComponent("dotfile")
        let bytes = Data("\(ConfigLayers.shimMarker)\npatch:\n  menu/page_size: 5\n  switcher/caption: 自定义\n".utf8)
        try bytes.write(to: outside)
        let link = layers.shimURL(.default)
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(try layers.hasForeignCustomFile(.default))

        try layers.setGenerated(.default, keypath: "menu/page_size", value: 9)
        #expect(try layers.prepareForDeploy() == ["default"])

        #expect(try Data(contentsOf: outside) == bytes)
        #expect(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
        #expect(try String(contentsOf: link, encoding: .utf8).hasPrefix(ConfigLayers.shimMarker))
        let patch = try ConfigValue.load(contentsOf: link)["patch"]
        #expect(patch?["menu/page_size"]?.intValue == 9)
        #expect(patch?["switcher/caption"]?.stringValue == "自定义")
        #expect(try fm.destinationOfSymbolicLink(atPath: layers.importedURL(.default).path) == outside.path)
    }

    @Test func relativeLinkedPatchSurvivesDeployment() throws {
        let fm = FileManager.default
        let dotfile = shared.appendingPathComponent("dotfile")
        let bytes = Data(Self.handWritten.utf8)
        try bytes.write(to: dotfile)
        let shim = layers.shimURL(.default)
        try fm.createSymbolicLink(atPath: shim.path, withDestinationPath: "../shared/dotfile")

        try layers.setGenerated(.default, keypath: "menu/page_size", value: 6)
        let built = try deploy()
        let imported = layers.importedURL(.default)
        #expect(try fm.destinationOfSymbolicLink(atPath: imported.path).hasPrefix("/"))
        #expect(try Data(contentsOf: imported) == bytes)
        #expect(try ConfigValue.load(contentsOf: shim)["patch"]?["switcher/caption"]?.stringValue == "「方案选单」")
        #expect(built.value(at: "switcher/caption")?.stringValue == "「方案选单」")
        #expect(built.value(at: "menu/page_size")?.intValue == 6)
        #expect(try Data(contentsOf: dotfile) == bytes)
    }

    @Test func deployingLinkedCustomPatchBacksUpExistingImport() throws {
        let fm = FileManager.default
        let outside = shared.appendingPathComponent("dotfile")
        try Self.handWritten.write(to: outside, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: layers.shimURL(.default), withDestinationURL: outside)
        try fm.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        let previous = "patch: {a: 1}\n"
        try previous.write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)

        try layers.prepareForDeploy(extraTargets: [.default, .frontend])
        #expect(layers.managedTargets() == [.frontend, .default])
        #expect(try fm.destinationOfSymbolicLink(atPath: layers.importedURL(.default).path) == outside.path)
        let backup = paths.aimeDir.appendingPathComponent("backup")
        let files = fm.enumerator(atPath: backup.path)?.allObjects as? [String] ?? []
        let saved = try #require(files.first { $0.hasSuffix("default.custom.yaml") })
        #expect(try String(contentsOf: backup.appendingPathComponent(saved), encoding: .utf8) == previous)
    }

    @Test func unrequestedLinkedCustomPatchIsNotParsedOrAdopted() throws {
        let outside = shared.appendingPathComponent("dotfile")
        try Data([0xFF]).write(to: outside)
        try FileManager.default.createSymbolicLink(at: layers.shimURL(.default), withDestinationURL: outside)
        try layers.prepareForDeploy()
        let error = #expect(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [.default]) }
        #expect(error?.localizedDescription.contains("default.custom.yaml") == true)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: layers.shimURL(.default).path) == outside.path)
        try FileManager.default.removeItem(at: outside)
        #expect(try layers.hasForeignCustomFile(.default))
    }

    @Test func linkedCustomPatchRejectsUnsafeSchemaBeforeAdoption() throws {
        let fm = FileManager.default
        let outside = shared.appendingPathComponent("dotfile")
        try "patch:\n  schema_list: [{schema: ../user}]\n".write(to: outside, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: layers.shimURL(.default), withDestinationURL: outside)
        #expect(throws: (any Error).self) { try layers.setGenerated(.default, keypath: "menu/page_size", value: 9) }
        #expect(!fm.fileExists(atPath: layers.generatedURL(.default).path))
        #expect(try fm.destinationOfSymbolicLink(atPath: layers.shimURL(.default).path) == outside.path)
    }

    @Test func importedPatchWriteReplacesLinkWithoutChangingTarget() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        let outside = shared.appendingPathComponent("dotfile")
        try Self.handWritten.write(to: outside, atomically: true, encoding: .utf8)
        let link = layers.importedURL(.default)
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        try layers.prepareForDeploy(extraTargets: [.default])
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == outside.path)
        let replacement = "patch: {a: 2}\n"
        try layers.writeImported(.default, yaml: replacement)
        #expect(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
        #expect(try String(contentsOf: link, encoding: .utf8) == replacement)
        #expect(try String(contentsOf: outside, encoding: .utf8) == Self.handWritten)
    }

    @Test func linkedImportedDirectoryReportsRelativePath() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.aimeDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: paths.importedDir, withDestinationURL: shared)
        let error = #expect(throws: CocoaError.self) { try layers.prepareForDeploy() }
        #expect(error?.localizedDescription == "AIME 目录 aime/imported 是符号链接，为防止误写已停止；请改为普通文件夹")
    }

    @Test(arguments: [false, true])
    func linkedConfigDirectoriesAreRejected(build: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.aimeDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: build ? paths.stagingDir : paths.generatedDir, withDestinationURL: shared)
        let adjacent = shared.appendingPathComponent("default.yaml")
        let previous = try Data(contentsOf: adjacent)
        if build {
            try "default".write(to: layers.dirtyListURL, atomically: true, encoding: .utf8)
            #expect(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [.frontend]) }
        } else {
            #expect(throws: (any Error).self) { try layers.setGenerated(.default, keypath: "a", value: 1) }
        }
        #expect(try Data(contentsOf: adjacent) == previous)
        #expect(!fm.fileExists(atPath: paths.importedDir.path))
    }

    @Test func unrelatedUnreadablePatchesStayInPlaceDuringDeploy() throws {
        let fm = FileManager.default
        let bytes = Data([0xD6, 0xD0, 0xCE, 0xC4]) // GBK
        let other = ConfigTarget.schema("other")
        let directory = ConfigTarget.schema("x")
        try bytes.write(to: layers.shimURL(other))
        try fm.createDirectory(at: layers.shimURL(directory), withIntermediateDirectories: false)
        let child = layers.shimURL(directory).appendingPathComponent("keep")
        try bytes.write(to: child)
        try bytes.write(to: layers.shimURL(.frontend))

        #expect(try layers.prepareForDeploy(extraTargets: [.default]) == ["default"])
        #expect(layers.managedTargets() == [.default])
        for target in [other, directory, .frontend] {
            #expect(try layers.hasForeignCustomFile(target))
            #expect(!fm.fileExists(atPath: layers.importedURL(target).path))
        }
        #expect(try Data(contentsOf: layers.shimURL(other)) == bytes)
        #expect(try Data(contentsOf: layers.shimURL(.frontend)) == bytes)
        #expect(try Data(contentsOf: child) == bytes)
        let error = #expect(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [directory]) }
        #expect(error?.localizedDescription.contains("x.custom.yaml") == true)
        #expect(error?.localizedDescription.contains("目录") == true)
        #expect(try Data(contentsOf: child) == bytes)
    }

    @Test(.enabled(if: geteuid() != 0))
    func unreadablePatchIsPreservedUntilPermissionsAreRestored() throws {
        let fm = FileManager.default
        let target = ConfigTarget.schema("locked")
        let url = layers.shimURL(target)
        try Self.handWritten.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        #expect(try layers.prepareForDeploy(extraTargets: [.default]) == ["default"])
        let error = #expect(throws: (any Error).self) { try layers.setGenerated(target, keypath: "a", value: 1) }
        #expect(error?.localizedDescription.contains("无法读取手写补丁 locked.custom.yaml") == true)
        #expect(!fm.fileExists(atPath: layers.generatedURL(target).path))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try String(contentsOf: url, encoding: .utf8) == Self.handWritten)
    }

    @Test func enabledSchemaReportsUnreadablePatchByRelativeName() throws {
        try SettingsStore(paths: paths).setEnabledSchemas(["rime_ice"])
        let target = ConfigTarget.schema("rime_ice")
        let bytes = Data([0xD6, 0xD0, 0xCE, 0xC4])
        try bytes.write(to: layers.shimURL(target))
        let error = try #require(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [.frontend]) }
        #expect(error.localizedDescription.contains("无法读取手写补丁 rime_ice.custom.yaml"))
        #expect(error.localizedDescription.contains("不是 UTF-8 编码"))
        #expect(!error.localizedDescription.contains(paths.userDataDir.path))
        #expect(String(describing: error) == error.localizedDescription)
        #expect(try Data(contentsOf: layers.shimURL(target)) == bytes)
        #expect(!FileManager.default.fileExists(atPath: layers.importedURL(target).path))
        #expect(layers.managedTargets().contains(.frontend))
        #expect(layers.dirtyTargets().contains("default"))
    }

    @Test func unreadableSchemaDoesNotBlockOtherVocabularyMounts() throws {
        try SettingsStore(paths: paths).setEnabledSchemas(["rime_ice", "demo"])
        let shipped = shared.appendingPathComponent("aime/aime_tech.tsv")
        try FileManager.default.createDirectory(at: shipped.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: shipped)
        let bad = ConfigTarget.schema("rime_ice")
        try Data([0xFF]).write(to: layers.shimURL(bad))
        #expect(throws: (any Error).self) { try layers.prepareForDeploy() }
        #expect(!FileManager.default.fileExists(atPath: layers.generatedURL(bad).path))
        #expect(layers.generatedValue(.schema("demo"), keypath: SubscriptionManager.tableName) != nil)
        try Self.handWritten.write(to: layers.shimURL(bad), atomically: true, encoding: .utf8)
        try layers.prepareForDeploy()
        #expect(layers.generatedValue(bad, keypath: SubscriptionManager.tableName) != nil)
    }

    @Test(arguments: [false, true])
    func undecodableCustomFilePreservesOriginalAndBuild(deploy: Bool) throws {
        let bytes = Data([0xFF, 0xFE, 0x80])
        let shim = layers.shimURL(.default)
        try bytes.write(to: shim)
        try FileManager.default.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        try Self.handWritten.write(to: paths.builtConfig("default"), atomically: true, encoding: .utf8)
        #expect(!layers.managedTargets().contains(.default))
        if deploy {
            #expect(throws: (any Error).self) { try layers.prepareForDeploy(extraTargets: [.default]) }
        } else {
            #expect(throws: (any Error).self) { try layers.installShim(.default) }
        }
        #expect(try Data(contentsOf: shim) == bytes)
        #expect(try String(contentsOf: paths.builtConfig("default"), encoding: .utf8) == Self.handWritten)
        #expect(!FileManager.default.fileExists(atPath: paths.aimeDir.path))
        #expect(try layers.prepareForDeploy(extraTargets: [.frontend]) == ["aime"])
        #expect(try Data(contentsOf: shim) == bytes)
    }

    @Test func foreignCustomFileIsBackedUpNotDeleted() throws {
        try FileManager.default.createDirectory(at: paths.importedDir, withIntermediateDirectories: true)
        try "patch: {a: 1}\n".write(to: layers.importedURL(.default), atomically: true, encoding: .utf8)
        try "patch: {b: 2}\n".write(to: layers.shimURL(.default), atomically: true, encoding: .utf8)
        try layers.installShim(.default)
        let backups = FileManager.default.enumerator(atPath: paths.aimeDir.appendingPathComponent("backup").path)?.allObjects as? [String] ?? []
        #expect(backups.contains { $0.hasSuffix("default.custom.yaml") })
        #expect(try String(contentsOf: layers.importedURL(.default), encoding: .utf8).contains("b: 2"))
    }

    @Test func worksWithoutImportedLayer() throws {
        try layers.setGenerated(.default, keypath: "menu/page_size", value: 7)
        try layers.setGenerated(.default, keypath: "ascii_composer/switch_key", value: .map([.init("Shift_L", "commit_code")]))
        let built = try deploy()
        #expect(built.value(at: "menu/page_size")?.intValue == 7)
        // Sibling keys of patched keypaths must survive.
        #expect(built.value(at: "menu/alternative_select_keys")?.stringValue == "123456789")
        #expect(built.value(at: "switcher/hotkeys")?.listValue?.count == 1)
        #expect(built.value(at: "ascii_composer/switch_key/Shift_L")?.stringValue == "commit_code")
        #expect(layers.managedTargets() == [.default])
    }
}
