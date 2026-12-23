import AppKit
import Foundation

enum CFG {
    static let label = "io.github.alex-foster-personal.focus-overlay-af"

    //----- The line
    static let width: CGFloat = 200
    static let fontSize: CGFloat = 11
    /// The height AppKit reserves for one line of this font. It is measured with the same call the
    /// draw path uses, because `ascender - descender` comes out smaller and clips descenders.
    static let lineHeight: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
        return ceil("Ågjpqy".size(withAttributes: [.font: font]).height)
    }()
    static let verticalPadding: CGFloat = 1
    static let height: CGFloat = lineHeight + verticalPadding * 2
    static let haloAlpha: CGFloat = 0.55
    static let haloBlurRadius: CGFloat = 1.25

    //----- Hover and ctrl-click
    static let peekAlpha: CGFloat = 0.1
    static let peekMargin: CGFloat = 6
    static let peekPollInterval: TimeInterval = 0.1
    static let peekFadeDuration: TimeInterval = 0.15
    static let openTaskModifier: NSEvent.ModifierFlags = .control
    static let thingsShowURLPrefix = "things:///show?id="

    //----- Detail panel
    /// The task on the line plus the two after it.
    static let quickDrawCount = 3
    /// How many Today items are examined while looking for open ones.
    static let todayScanCap = 60
    static let detailDwell: TimeInterval = 0.4
    static let detailFadeDuration: TimeInterval = 0.12
    static let detailTopGap: CGFloat = 4
    static let detailCentreWidth: CGFloat = 260
    static let detailSideWidth: CGFloat = 150
    static let detailColumnGap: CGFloat = 12
    static let detailPadding: CGFloat = 10
    static let detailCornerRadius: CGFloat = 6
    static let detailTitleFontSize: CGFloat = 11
    static let detailNotesFontSize: CGFloat = 10
    static let detailMetaFontSize: CGFloat = 9
    static let detailNotesMaxLines = 12
    static let detailSideNotesMaxLines = 6
    static let detailTitleMaxLines = 3

    //----- Refreshing
    static let changeDebounce: TimeInterval = 0.25
    static let minimumQueryInterval: TimeInterval = 1.5
    static let backstopPollInterval: TimeInterval = 45
    static let queryTimeout: TimeInterval = 30
    static let failureTolerance = 2
    static let failureRetryDelay: TimeInterval = 1
    static let fsEventLatency: CFTimeInterval = 0.05

    //----- Paths
    static let osascriptPath = "/usr/bin/osascript"
    /// `FOCUS_OVERLAY_STATE_DIR` moves settings and the control socket, for tests and manual runs.
    /// The login agent does not inherit your shell environment, so it always uses the default.
    static let stateDirectory: URL = {
        if let custom = ProcessInfo.processInfo.environment["FOCUS_OVERLAY_STATE_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/focus-overlay-af", isDirectory: true)
    }()
    static var configURL: URL { stateDirectory.appendingPathComponent("config.json") }
    static var lockURL: URL { stateDirectory.appendingPathComponent("instance.lock") }
    static var controlURL: URL { stateDirectory.appendingPathComponent("control.sock") }
}

enum OverlayError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let text): return text
        }
    }
}

/// Timestamped lines on stderr. Task titles and notes are not logged; error text from macOS or
/// Things 3 is logged as it arrives.
enum Log {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func event(_ kind: String, _ message: String) {
        fputs("\(formatter.string(from: Date())) [\(kind)] \(message)\n", stderr)
        fflush(stderr)
    }
}

func ensureStateDirectory() throws {
    try FileManager.default.createDirectory(
        at: CFG.stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    guard chmod(CFG.stateDirectory.path, S_IRWXU) == 0 else {
        throw OverlayError.message("cannot secure state directory: \(String(cString: strerror(errno)))")
    }
}

/// `config.json`. A missing file means the defaults. A file that does not parse is an error.
struct Settings: Equatable {
    var enabled = true
    /// Bottom-left corner of the line in screen points, or nil for the default position.
    var position: CGPoint?

    static func parse(_ data: Data?) throws -> Settings {
        guard let data else { return Settings() }
        let problem = OverlayError.message(
            "\(CFG.configURL.path) must be {\"enabled\": true|false} with optional numbers \"x\" and \"y\" (both or neither)"
        )
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let enabled = object["enabled"] as? Bool,
              Set(object.keys).isSubset(of: ["enabled", "x", "y"]) else { throw problem }
        var settings = Settings(enabled: enabled, position: nil)
        if object["x"] != nil || object["y"] != nil {
            guard let x = object["x"] as? Double, let y = object["y"] as? Double,
                  x.isFinite, y.isFinite else { throw problem }
            settings.position = CGPoint(x: x, y: y)
        }
        return settings
    }

    func encoded() throws -> Data {
        var object: [String: Any] = ["enabled": enabled]
        if let position {
            object["x"] = Double(position.x)
            object["y"] = Double(position.y)
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func load() throws -> Settings {
        guard FileManager.default.fileExists(atPath: CFG.configURL.path) else { return Settings() }
        return try parse(Data(contentsOf: CFG.configURL))
    }

    func save() throws {
        try ensureStateDirectory()
        try encoded().write(to: CFG.configURL, options: .atomic)
    }
}

//----- Placement

struct Placement: Equatable {
    let frame: NSRect
    /// "default", "saved", or "default (saved position is off screen)".
    let source: String

    /// `screens` are full screen frames; `primaryVisible` is the main display minus menu bar and Dock.
    static func resolve(saved: CGPoint?, screens: [NSRect], primaryVisible: NSRect) -> Placement {
        let size = NSSize(width: CFG.width, height: CFG.height)
        let fallback = NSRect(
            origin: NSPoint(x: (primaryVisible.midX - CFG.width / 2).rounded(), y: primaryVisible.maxY - CFG.height),
            size: size
        )
        guard let saved else { return Placement(frame: fallback, source: "default") }
        let wanted = NSRect(origin: saved, size: size)
        guard screens.contains(where: { $0.intersects(wanted) }) else {
            return Placement(frame: fallback, source: "default (saved position is off screen)")
        }
        return Placement(frame: wanted, source: "saved")
    }

    /// The detail panel goes under the line, or above it when there is no room under, and is kept
    /// inside the screen horizontally.
    static func detailFrame(size: NSSize, line: NSRect, visible: NSRect) -> NSRect {
        var x = line.midX - size.width / 2
        if visible.width >= size.width {
            x = min(max(x, visible.minX), visible.maxX - size.width)
        }
        var y = line.minY - CFG.detailTopGap - size.height
        if y < visible.minY { y = line.maxY + CFG.detailTopGap }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }
}
