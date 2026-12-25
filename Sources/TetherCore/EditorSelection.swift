import Foundation
import UniformTypeIdentifiers

/// An application offered in the file manager's "Edit with" menu, together with the identity used
/// to avoid showing the same app twice (its bundle identifier, or its path when it has none).
public struct EditorAppOption: Equatable, Sendable {
    public let url: URL
    public let key: String

    public init(url: URL, key: String) {
        self.url = url
        self.key = key
    }
}

/// The applications an "Edit with" menu shows after filtering, ordering and "Always use" are
/// applied. A nil `defaultApplication` hides the default handler: it is either unsafe for the file
/// type or not an editor.
public struct EditorMenuPlan: Equatable, Sendable {
    public var defaultApplication: EditorAppOption?
    public var preferred: EditorAppOption?
    public var recent: [EditorAppOption]
    public var detected: [EditorAppOption]

    public var hasEditors: Bool {
        preferred != nil || !recent.isEmpty || !detected.isEmpty
    }

    public init(defaultApplication: EditorAppOption? = nil, preferred: EditorAppOption? = nil,
                recent: [EditorAppOption] = [], detected: [EditorAppOption] = []) {
        self.defaultApplication = defaultApplication
        self.preferred = preferred
        self.recent = recent
        self.detected = detected
    }
}

/// Pure editor rules shared by the file manager and tests. Application lookup itself stays in the
/// app (`NSWorkspace` lives there); everything here works on bundle metadata and file names.
public enum EditorSelection {
    /// Editors that do not always describe themselves as `CFBundleTypeRole = Editor` in their
    /// Info.plist. Bundle identifiers are compared lowercased.
    public static let knownEditorBundleIDs: Set<String> = [
        "com.apple.TextEdit",
        "com.apple.dt.Xcode",
        "com.apple.ScriptEditor2",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "com.sublimetext.3",
        "com.sublimetext.4",
        "com.barebones.BBEdit",
        "com.coteditor.CotEditor",
        "com.macromates.TextMate",
        "com.panic.Nova",
        "com.panic.Coda2",
        "com.github.atom",
        "com.todesktop.230313mzl4w4u92",
        "org.vim.MacVim",
    ]
    private static let lowercaseKnownEditorBundleIDs = Set(knownEditorBundleIDs.map { $0.lowercased() })

    /// Catch-all types some apps (Notes, Finder-like tools) declare with an Editor role for their
    /// own documents. They do not make an app an editor for every file in those broad families.
    private static let genericContentTypeIdentifiers: Set<String> = [
        "public.data", "public.item", "public.directory", "public.folder", "public.content",
    ]

    /// Whether an app is a well-known editor. JetBrains IDEs use one bundle prefix for every IDE.
    public static func isKnownEditor(bundleIdentifier: String?) -> Bool {
        guard let id = bundleIdentifier?.lowercased() else { return false }
        return lowercaseKnownEditorBundleIDs.contains(id) || id.hasPrefix("com.jetbrains.")
    }

    /// The content type of a file name, falling back to plain text for extensionless files as the
    /// rest of the file manager does.
    public static func contentType(forFileName name: String) -> UTType {
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) { return type }
        return .plainText
    }

    /// Whether the app's document declarations include an Editor role for this file's type.
    public static func isEditor(bundleIdentifier: String?, documentTypes: [[String: Any]],
                                forFileName fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return isEditor(bundleIdentifier: bundleIdentifier, documentTypes: documentTypes,
                        for: contentType(forFileName: fileName), fileExtension: ext)
    }

    /// Whether the app's document declarations include an Editor role for this type or extension.
    public static func isEditor(bundleIdentifier: String?, documentTypes: [[String: Any]],
                                for type: UTType, fileExtension: String = "") -> Bool {
        if isKnownEditor(bundleIdentifier: bundleIdentifier) { return true }
        let ext = fileExtension.lowercased()
        for documentType in documentTypes {
            guard let role = documentType["CFBundleTypeRole"] as? String,
                  role.lowercased() == "editor" else { continue }
            if let identifiers = documentType["LSItemContentTypes"] as? [String] {
                for identifier in identifiers {
                    guard !genericContentTypeIdentifiers.contains(identifier) else { continue }
                    if identifier == type.identifier { return true }
                    if let declared = UTType(identifier), type.conforms(to: declared) { return true }
                }
            }
            if let extensions = documentType["CFBundleTypeExtensions"] as? [String] {
                if extensions.contains("*") { return true }
                if !ext.isEmpty, extensions.contains(where: { $0.lowercased() == ext }) { return true }
            }
        }
        return false
    }

    /// Orders the menu's applications and applies the menu mode and "Always use this application".
    ///
    /// `preferred` and `recent` are choices the user made explicitly, so the caller adds them
    /// without the Editor-role test; `compatible` contains every application macOS offers for the
    /// file's type and `editors` the subset that declared support as an editor. With `alwaysUse`
    /// on and a preferred app, only that app is offered (plus the always-present "Other
    /// Application…" item the view adds). Otherwise `.systemDefault` keeps every compatible app
    /// and the default handler, while `.editorsOnly` leaves out viewers, browsers and a default
    /// handler that is not an editor.
    public static func menuPlan(mode: EditWithMenuMode = .editorsOnly,
                                alwaysUse: Bool, preferred: EditorAppOption?,
                                defaultApplication: EditorAppOption?, defaultIsEditor: Bool,
                                recent: [EditorAppOption], compatible: [EditorAppOption],
                                editors: [EditorAppOption], limit: Int = 10) -> EditorMenuPlan {
        if alwaysUse, let preferred {
            return EditorMenuPlan(preferred: preferred)
        }
        var seen = Set<String>()
        var plan = EditorMenuPlan()
        if let defaultApplication, mode == .systemDefault || defaultIsEditor,
           seen.insert(defaultApplication.key).inserted {
            plan.defaultApplication = defaultApplication
        }
        var remaining = max(0, limit)
        if let preferred, remaining > 0, seen.insert(preferred.key).inserted {
            plan.preferred = preferred
            remaining -= 1
        }
        for app in recent where remaining > 0 {
            guard seen.insert(app.key).inserted else { continue }
            plan.recent.append(app)
            remaining -= 1
        }
        for app in (mode == .systemDefault ? compatible : editors) where remaining > 0 {
            guard seen.insert(app.key).inserted else { continue }
            plan.detected.append(app)
            remaining -= 1
        }
        return plan
    }
}
