import Foundation
import Testing
import TetherCore

/// Editor filtering and ordering for the file manager's "Edit with" menu.
@Suite struct EditorSelectionTests {
    private func option(_ name: String, _ key: String? = nil) -> EditorAppOption {
        EditorAppOption(url: URL(fileURLWithPath: "/Applications/\(name).app", isDirectory: true),
                        key: key ?? name)
    }

    @Test func editorRoleMatchingTheFileTypeCounts() {
        let editorDocs: [[String: Any]] = [
            ["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.text"]],
        ]
        #expect(EditorSelection.isEditor(bundleIdentifier: "com.example.Editor",
                                         documentTypes: editorDocs, forFileName: "notes.txt"))
        #expect(!EditorSelection.isEditor(bundleIdentifier: "com.example.Editor",
                                          documentTypes: editorDocs, forFileName: "photo.png"))
    }

    @Test func viewersBrowsersAndMissingRolesDoNotCount() {
        let viewerDocs: [[String: Any]] = [
            ["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.text"]],
        ]
        #expect(!EditorSelection.isEditor(bundleIdentifier: "org.mozilla.firefox",
                                          documentTypes: viewerDocs, forFileName: "notes.txt"))
        let shellDocs: [[String: Any]] = [
            ["CFBundleTypeRole": "Shell", "LSItemContentTypes": ["public.text"]],
        ]
        #expect(!EditorSelection.isEditor(bundleIdentifier: "com.example.Tool",
                                          documentTypes: shellDocs, forFileName: "notes.txt"))
        #expect(!EditorSelection.isEditor(bundleIdentifier: nil,
                                          documentTypes: [], forFileName: "notes.txt"))
    }

    @Test func declaredExtensionsAndWildcardCount() {
        let swiftDocs: [[String: Any]] = [
            ["CFBundleTypeRole": "Editor", "CFBundleTypeExtensions": ["SWIFT"]],
        ]
        #expect(EditorSelection.isEditor(bundleIdentifier: "com.example.Editor",
                                         documentTypes: swiftDocs, forFileName: "main.swift"))
        #expect(!EditorSelection.isEditor(bundleIdentifier: "com.example.Editor",
                                          documentTypes: swiftDocs, forFileName: "notes.txt"))
        let wildcardDocs: [[String: Any]] = [
            ["CFBundleTypeRole": "Editor", "CFBundleTypeExtensions": ["*"]],
        ]
        #expect(EditorSelection.isEditor(bundleIdentifier: "com.example.Editor",
                                         documentTypes: wildcardDocs, forFileName: "notes.anything"))
    }

    @Test func genericDataRoleDoesNotMakeEveryFileEditable() {
        // Notes.app declares Editor for public.data and public.directory as catch-all types.
        let genericDocs: [[String: Any]] = [
            ["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.data", "public.directory"]],
        ]
        #expect(!EditorSelection.isEditor(bundleIdentifier: "com.apple.Notes",
                                          documentTypes: genericDocs, forFileName: "notes.txt"))
        #expect(!EditorSelection.isEditor(bundleIdentifier: "com.apple.Notes",
                                          documentTypes: genericDocs, forFileName: "archive.bin"))
    }

    @Test func knownEditorsCountWithoutDocumentRoles() {
        #expect(EditorSelection.isEditor(bundleIdentifier: "com.microsoft.VSCode",
                                         documentTypes: [], forFileName: "main.swift"))
        #expect(EditorSelection.isEditor(bundleIdentifier: "com.jetbrains.intellij",
                                         documentTypes: [], forFileName: "main.swift"))
        #expect(EditorSelection.isKnownEditor(bundleIdentifier: "dev.zed.Zed"))
        #expect(!EditorSelection.isKnownEditor(bundleIdentifier: "com.apple.Preview"))
    }

    @Test func alwaysUseLeavesOnlyThePreferredEditor() {
        let preferred = option("Zed", "dev.zed.Zed")
        let textEdit = option("TextEdit", "com.apple.TextEdit")
        let vsCode = option("VS Code", "com.microsoft.VSCode")
        let xcode = option("Xcode", "com.apple.dt.Xcode")
        let plan = EditorSelection.menuPlan(mode: .systemDefault, alwaysUse: true, preferred: preferred,
                                            defaultApplication: textEdit, defaultIsEditor: true,
                                            recent: [vsCode], compatible: [textEdit, vsCode, xcode],
                                            editors: [textEdit, vsCode, xcode])
        #expect(plan.defaultApplication == nil)
        #expect(plan.preferred == preferred)
        #expect(plan.recent.isEmpty && plan.detected.isEmpty)
        #expect(plan.hasEditors)
    }

    @Test func missingPreferredEditorFallsBackToTheNormalMenu() {
        let defaultApp = option("TextEdit", "com.apple.TextEdit")
        let recent = option("VS Code", "com.microsoft.VSCode")
        let detected = option("Xcode", "com.apple.dt.Xcode")
        let plan = EditorSelection.menuPlan(alwaysUse: true, preferred: nil,
                                            defaultApplication: defaultApp, defaultIsEditor: true,
                                            recent: [recent], compatible: [recent, detected],
                                            editors: [recent, detected])
        #expect(plan.defaultApplication == defaultApp)
        #expect(plan.preferred == nil)
        #expect(plan.recent == [recent])
        #expect(plan.detected == [detected])
    }

    @Test func orderDeduplicationAndLimit() {
        let defaultApp = option("TextEdit", "com.apple.TextEdit")
        let preferred = option("Zed", "dev.zed.Zed")
        let recent = option("VS Code", "com.microsoft.VSCode")
        let xcode = option("Xcode", "com.apple.dt.Xcode")
        let nova = option("Nova", "com.panic.Nova")
        let apps = [defaultApp, preferred, xcode, recent, nova]
        let plan = EditorSelection.menuPlan(alwaysUse: false, preferred: preferred,
                                            defaultApplication: defaultApp, defaultIsEditor: true,
                                            recent: [preferred, recent], compatible: apps,
                                            editors: apps, limit: 3)
        #expect(plan.defaultApplication == defaultApp)
        #expect(plan.preferred == preferred)
        #expect(plan.recent == [recent])
        #expect(plan.detected == [xcode])
    }

    @Test func defaultApplicationIsNotRepeatedAsPreferred() {
        let textEdit = option("TextEdit", "com.apple.TextEdit")
        let xcode = option("Xcode", "com.apple.dt.Xcode")
        let plan = EditorSelection.menuPlan(alwaysUse: false, preferred: textEdit,
                                            defaultApplication: textEdit, defaultIsEditor: true,
                                            recent: [], compatible: [textEdit, xcode],
                                            editors: [textEdit, xcode])
        #expect(plan.defaultApplication == textEdit)
        #expect(plan.preferred == nil)
        #expect(plan.detected == [xcode])
    }

    @Test func systemDefaultListsAllCompatibleApplicationsAndDefaultHandler() {
        let firefox = option("Firefox", "org.mozilla.firefox")
        let preview = option("Preview", "com.apple.Preview")
        let textEdit = option("TextEdit", "com.apple.TextEdit")
        let plan = EditorSelection.menuPlan(mode: .systemDefault, alwaysUse: false, preferred: nil,
                                            defaultApplication: firefox, defaultIsEditor: false,
                                            recent: [], compatible: [firefox, preview, textEdit],
                                            editors: [textEdit])
        #expect(plan.defaultApplication == firefox)
        #expect(plan.detected == [preview, textEdit])
    }

    @Test func editorsOnlyLeavesOutNonEditorDefaultAndViewers() {
        let firefox = option("Firefox", "org.mozilla.firefox")
        let preview = option("Preview", "com.apple.Preview")
        let textEdit = option("TextEdit", "com.apple.TextEdit")
        let plan = EditorSelection.menuPlan(mode: .editorsOnly, alwaysUse: false, preferred: nil,
                                            defaultApplication: firefox, defaultIsEditor: false,
                                            recent: [], compatible: [firefox, preview, textEdit],
                                            editors: [textEdit])
        #expect(plan.defaultApplication == nil)
        #expect(plan.detected == [textEdit])
    }

    @Test func editorSettingsDefaultAndRoundTrip() throws {
        let fresh = AppSettings()
        #expect(fresh.editorAppPath.isEmpty && !fresh.alwaysUseEditor)
        #expect(fresh.editWithMenuMode == .editorsOnly)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"version":9}"#.utf8))
        #expect(old.editorAppPath.isEmpty && !old.alwaysUseEditor)
        #expect(old.editWithMenuMode == .editorsOnly)
        let unknown = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"version":9,"editWithMenuMode":"unknown"}"#.utf8))
        #expect(unknown.editWithMenuMode == .editorsOnly)

        var settings = AppSettings()
        settings.editorAppPath = "/Applications/Zed.app"
        settings.alwaysUseEditor = true
        settings.editWithMenuMode = .systemDefault
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.editorAppPath == settings.editorAppPath)
        #expect(decoded.alwaysUseEditor)
        #expect(decoded.editWithMenuMode == .systemDefault)
    }
}
