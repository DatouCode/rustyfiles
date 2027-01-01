import AppKit

/// One candidate of the address bar's path completion (Finder's Go to Folder).
struct PathSuggestion {
    /// What the address bar submits: a full path, or "@alias" for a folder alias.
    let text: String
    /// The full path shown in the list.
    let path: String
    /// The last component of `path`, used for the inline completion.
    let name: String
    /// The matched part of `name`, when the typed letters occur in it verbatim.
    let matchRange: Range<String.Index>?
    let isDirectory: Bool
    let score: Int
}

/// Completion for the address bar's path box: lists the directory of the typed address, ranks
/// its entries like CommandPalette does, and supplies the grey suffix Finder shows after the cursor.
@MainActor
enum PathCompleter {
    static let maxRows = 8

    /// The directory to list and the component being typed, for absolute, ~ or relative addresses.
    static func split(_ typed: String, base: String) -> (URL, String)? {
        let expanded = (typed as NSString).expandingTildeInPath
        let dirPart: String
        let prefix: String
        if let slash = expanded.lastIndex(of: "/") {
            dirPart = String(expanded[...slash])
            prefix = String(expanded[expanded.index(after: slash)...])
        } else {
            dirPart = ""
            prefix = expanded
        }
        let baseURL: URL
        if base.isEmpty {
            baseURL = FileManager.default.homeDirectoryForCurrentUser
        } else {
            let expandedBase = (base as NSString).expandingTildeInPath
            guard isDirectory(URL(fileURLWithPath: expandedBase)) else { return nil }
            baseURL = URL(fileURLWithPath: expandedBase)
        }
        let dir = dirPart.hasPrefix("/")
            ? URL(fileURLWithPath: dirPart)
            : baseURL.appendingPathComponent(dirPart).standardizedFileURL
        guard isDirectory(dir) else { return nil }
        return (dir, prefix)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func suggestions(for typed: String, base: String) -> [PathSuggestion] {
        let query = typed.trimmingCharacters(in: .whitespaces)
        if query.hasPrefix("@") { return aliasSuggestions(query) }
        guard let (dir, prefix) = split(query, base: base) else { return [] }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var found: [PathSuggestion] = []
        for name in names {
            if !prefix.hasPrefix(".") && name.hasPrefix(".") { continue }
            guard let score = CommandPalette.score(prefix, name) else { continue }
            let url = dir.appendingPathComponent(name)
            let isDir = isDirectory(url)
            found.append(PathSuggestion(text: url.path, path: url.path, name: name,
                                        matchRange: name.range(of: prefix, options: .caseInsensitive),
                                        isDirectory: isDir, score: score + (isDir ? 8 : 0)))
        }
        return ranked(found)
    }

    private static func aliasSuggestions(_ typed: String) -> [PathSuggestion] {
        let query = String(typed.dropFirst())
        var found: [PathSuggestion] = []
        for (key, target) in AppSettings.folderAliases {
            guard let score = CommandPalette.score(query, key) else { continue }
            let path = (target as NSString).expandingTildeInPath
            found.append(PathSuggestion(text: "@\(key)", path: path,
                                        name: URL(fileURLWithPath: path).lastPathComponent,
                                        matchRange: nil, isDirectory: true, score: score))
        }
        return ranked(found)
    }

    private static func ranked(_ found: [PathSuggestion]) -> [PathSuggestion] {
        Array(found.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.path.localizedCaseInsensitiveCompare(b.path) == .orderedAscending
        }.prefix(maxRows))
    }

    /// The grey suffix shown after the cursor: the rest of the highlighted entry's name when it
    /// starts with what was typed, falling back to the first prefix match in the list.
    static func inlineCompletion(for typed: String, suggestions: [PathSuggestion], selected: Int = 0) -> String {
        let prefix = typed.lastIndex(of: "/").map { String(typed[typed.index(after: $0)...]) } ?? typed
        guard !prefix.isEmpty else { return "" }
        let candidates = suggestions.indices.contains(selected)
            ? [suggestions[selected]] + suggestions
            : suggestions
        for s in candidates where s.text == s.path && s.name.lowercased().hasPrefix(prefix.lowercased()) {
            return String(s.name.dropFirst(prefix.count))
        }
        return ""
    }

    /// Finder's path bar names: localized display names for system folders ("Users" → "用户").
    static func displayComponents(for path: String) -> [String] {
        let fm = FileManager.default
        var parts: [String] = []
        var current = ""
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            current += "/" + component
            parts.append(fm.displayName(atPath: current))
        }
        return parts.isEmpty ? ["/"] : parts
    }
}

/// The grey completion suffix drawn after the address field's text.
@MainActor
final class PathGhostView: NSView {
    var text = "" { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        (text as NSString).draw(in: NSRect(x: 0, y: (bounds.height - 18) / 2, width: bounds.width, height: 18),
                                withAttributes: [.font: Metrics.textSm, .foregroundColor: p.textTertiary])
    }
}

/// A non-activating popup under the address bar, so the address field keeps the keyboard.
@MainActor
final class PathSuggestionsPanel: NSPanel {
    let content = PathSuggestionsView()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PathSuggestionsView: FlippedView {
    static let headerHeight: CGFloat = 28
    static let rowHeight: CGFloat = 30
    static let maxRows = PathCompleter.maxRows

    var suggestions: [PathSuggestion] = [] { didSet { needsDisplay = true } }
    var selected = 0 { didSet { needsDisplay = true } }
    var onPick: ((Int) -> Void)?
    var onHover: ((Int) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        updateTrackingAreas()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    private func row(at point: NSPoint) -> Int? {
        let r = Int((point.y - Self.headerHeight) / Self.rowHeight)
        return suggestions.indices.contains(r) ? r : nil
    }

    override func mouseMoved(with event: NSEvent) {
        guard let r = row(at: convert(event.locationInWindow, from: nil)) else { return }
        if r != selected { onHover?(r) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let r = row(at: convert(event.locationInWindow, from: nil)) else { return }
        onPick?(r)
    }

    override func draw(_ dirtyRect: NSRect) {
        let p = Palette.of(self)
        let r = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        if !p.dark { p.cardBg.withAlphaComponent(0.86).setFill() } else { p.cardBg.setFill() }
        r.fill()
        p.border.setStroke()
        r.stroke()

        (String(localized: "Go") + ":").draw(
            in: NSRect(x: 14, y: 7, width: bounds.width - 28, height: 16),
            withAttributes: [.font: Metrics.textXs, .foregroundColor: p.textSecondary])
        p.divider.setFill()
        NSRect(x: 12, y: Self.headerHeight, width: bounds.width - 24, height: 1).fill()

        let regular = NSFont.systemFont(ofSize: 13.5)
        let bold = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle

        for (i, s) in suggestions.enumerated() {
            let y = Self.headerHeight + CGFloat(i) * Self.rowHeight
            let isSelected = i == selected
            if isSelected {
                Draw.roundedRect(NSRect(x: 4, y: y + 1, width: bounds.width - 8, height: Self.rowHeight - 2),
                                 radius: Metrics.radiusSmall, fill: p.accent)
            }
            let primary = isSelected ? p.accentText : p.text
            let secondary = isSelected ? p.accentText.withAlphaComponent(0.72) : p.textSecondary
            let line = NSMutableAttributedString()
            let parts = PathCompleter.displayComponents(for: s.path)
            for (j, part) in parts.enumerated() {
                if j > 0 {
                    line.append(NSAttributedString(string: " › ", attributes: [.font: regular, .foregroundColor: secondary]))
                }
                if j == parts.count - 1, let range = s.matchRange, s.name == part {
                    line.append(NSAttributedString(string: String(s.name[..<range.lowerBound]),
                                                   attributes: [.font: regular, .foregroundColor: primary]))
                    line.append(NSAttributedString(string: String(s.name[range]),
                                                   attributes: [.font: bold, .foregroundColor: primary]))
                    line.append(NSAttributedString(string: String(s.name[range.upperBound...]),
                                                   attributes: [.font: regular, .foregroundColor: primary]))
                } else {
                    let font = j == parts.count - 1 ? bold : regular
                    line.append(NSAttributedString(string: part, attributes: [.font: font, .foregroundColor: primary]))
                }
            }
            line.addAttributes([.paragraphStyle: para], range: NSRange(location: 0, length: line.length))
            line.draw(in: NSRect(x: 14, y: y + 6, width: bounds.width - 28, height: 18))
        }
    }
}
