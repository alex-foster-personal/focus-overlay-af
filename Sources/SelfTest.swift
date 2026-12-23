import AppKit

/// Offline checks with made-up data. They do not contact Things 3, read your settings, or put a
/// window on screen.
enum SelfTest {
    static func run() throws {
        var checks = 0
        func require(_ condition: Bool, _ message: String) throws {
            checks += 1
            guard condition else { throw OverlayError.message("self-test failed: \(message)") }
            print("[PASS] \(message)")
        }
        _ = NSApplication.shared
        try parsing(require)
        try settingsAndPlacement(require)
        try layout(require)
        try policies(require)
        try drawing(require)
        print("[PASS] \(checks) of \(checks) self-tests passed")
    }

    private typealias Require = (Bool, String) throws -> Void

    private static func blob(_ fields: [String: String]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func ok(_ records: [String]) -> FocusResult {
        ThingsQuery.parse(output: ThingsMarker.ok + records.joined(separator: ThingsQuery.recordSeparator), exitStatus: 0)
    }

    private static func parsing(_ require: Require) throws {
        let trio = ok([
            blob(["id": "demo1", "name": "Water the example plant", "notes": "Use the small can", "tagNames": "garden",
                  "when": "2001-03-14T12:00:00Z", "status": "open"]),
            blob(["id": "demo2", "name": "Email Example Person", "notes": "person@example.com", "status": "open"]),
            blob(["id": "demo3", "name": "Call 555-0100", "status": "completed"]),
        ])
        try require(trio.tasks.map(\.id) == ["demo1", "demo2", "demo3"], "three records parse in order")
        try require(trio.displayText == "Water the example plant", "the first record drives the line")
        try require(trio.tasks[1].notes == "person@example.com" && trio.tasks[2].notes.isEmpty, "each task keeps its own notes")
        try require(trio.tasks[0].metadataRows.map(\.label) == ["when", "tags"], "a past date and tags are listed, open status is not")
        try require(trio.tasks[2].metadataRows.map(\.label) == ["status"], "an unusual status is listed")
        let today = FocusTask(id: "demo4", title: "x", when: ISO8601DateFormatter().string(from: Date()))
        try require(today.metadataRows.isEmpty, "a task scheduled today has no date row")
        try require(ok([blob(["id": "a", "name": "first\nsecond\t third"])]).displayText == "first second third",
                    "newlines, tabs and repeated spaces collapse")
        try require(ok([blob(["id": "a", "name": "  "])]).displayText == "(untitled task)", "a blank name gets a placeholder")
        let hostile = "sep \u{1E} \"quoted\" \\ 日本語 👩‍👩‍👧"
        try require(ok([blob(["id": "a", "name": "x", "notes": hostile])]).tasks.first?.notes == hostile,
                    "separators, quotes and emoji inside notes survive")
        try require(ok(["{\"name\":", blob(["id": "b", "name": "second"])]).status == .unavailable,
                    "a broken first record never promotes the second to the line")
        try require(ok([blob(["id": "a", "name": "first"]), "{"]).tasks.count == 1, "a broken later record is dropped")
        try require(trio.thingsURL?.absoluteString == "things:///show?id=demo1", "the deep link targets the top task")
        try require(FocusResult(status: .empty).thingsURL == nil, "no task means no deep link")
        try require(ThingsQuery.parse(output: ThingsMarker.empty, exitStatus: 0).displayText == "Today is empty",
                    "an empty Today says so")
        try require(ThingsQuery.parse(output: ThingsMarker.notRunning, exitStatus: 0).status == .notRunning,
                    "a closed Things 3 is reported")
        let refused = ThingsQuery.parse(output: "execution error: not allowed (-1743)", exitStatus: 1)
        try require(refused.status == .unavailable && (refused.detail ?? "").contains("-1743"), "the failure reason is kept")
        try require((ThingsQuery.parse(output: "", exitStatus: 15).detail ?? "").contains("15"),
                    "a killed query keeps its exit status")
        try require(ThingsQuery.script.hasPrefix("if not (application \"Things3\" is running) then return")
                    && !ThingsQuery.script.contains("activate"),
                    "the query script never launches or raises Things 3")
        try require(ThingsReorder.isWellFormed(id: "AbC123-_x"), "a plain id may be promoted")
        try require(!ThingsReorder.isWellFormed(id: "") && !ThingsReorder.isWellFormed(id: "a\" & \"b"),
                    "an empty id or one carrying script syntax is refused")
        // U+0D4E is a letter that joins the character after it into one Swift `Character`.
        try require(!ThingsReorder.isWellFormed(id: "\u{0D4E}\""), "a quote joined to a letter is refused")
        // Plain AppleScript that addresses no application. `log` writes to stderr.
        let noisy = AppleScriptRunner.run("log \"made up warning\"\nreturn \"made up reply\"", timeout: 20)
        try require(noisy.exitStatus == 0 && noisy.output == "made up reply", "a warning stays out of a good reply")
        let broken = AppleScriptRunner.run("error \"made up failure\"", timeout: 20)
        try require(broken.exitStatus != 0 && broken.output.contains("made up failure"), "a script error is reported")
    }

    private static func settingsAndPlacement(_ require: Require) throws {
        func parse(_ json: String) throws -> Settings { try Settings.parse(Data(json.utf8)) }
        try require(try Settings.parse(nil) == Settings(), "no settings file means on, default position")
        try require(try !parse("{\"enabled\": false}").enabled, "the off switch is read")
        let moved = Settings(enabled: true, position: CGPoint(x: 120, y: 340))
        try require(try Settings.parse(moved.encoded()) == moved, "settings survive a round trip")
        for bad in ["", "{}", "{\"enabled\": \"no\"}", "{\"enabled\": true, \"x\": 1}", "{\"enabled\": true, \"z\": 1}"] {
            try require((try? parse(bad)) == nil, "settings '\(bad)' are rejected")
        }

        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let fallback = Placement.resolve(saved: nil, screens: [screen], primaryVisible: visible)
        try require(fallback.frame.origin == NSPoint(x: 620, y: 875 - CFG.height) && fallback.source == "default",
                    "the default position is top centre")
        let saved = Placement.resolve(saved: CGPoint(x: 10, y: 20), screens: [screen], primaryVisible: visible)
        try require(saved.frame.origin == NSPoint(x: 10, y: 20) && saved.source == "saved", "a saved position is used")
        let lost = Placement.resolve(saved: CGPoint(x: 5000, y: 20), screens: [screen], primaryVisible: visible)
        try require(lost.frame == fallback.frame && lost.source.contains("off screen"),
                    "an off screen position falls back and says so")
        let panel = NSSize(width: 600, height: 200)
        let below = Placement.detailFrame(size: panel, line: fallback.frame, visible: visible)
        try require(below.maxY == fallback.frame.minY - CFG.detailTopGap, "the detail panel opens below the line")
        let above = Placement.detailFrame(size: panel, line: saved.frame, visible: visible)
        try require(above.minY == saved.frame.maxY + CFG.detailTopGap && above.minX == 0,
                    "near the bottom left it opens above and stays on screen")
    }

    private static func layout(_ require: Require) throws {
        let three = DetailLayout.make(titleHeights: [30, 20, 20], bodyHeights: [100, 40, 40])
        try require(three.columns[1].maxX <= three.columns[0].minX && three.columns[0].maxX <= three.columns[2].minX,
                    "the second task sits left of the first and the third right")
        try require(three.promoteTargets.keys.sorted() == [1, 2], "only side titles are clickable")
        let title = three.promoteTargets[1]!
        try require(three.promoteIndex(at: NSPoint(x: title.midX, y: title.midY)) == 1, "a side title promotes its task")
        try require(three.promoteIndex(at: NSPoint(x: title.midX, y: three.columns[1].maxY - 1)) == nil,
                    "clicking side notes does nothing")
        try require(three.size.height == 130 + CFG.detailPadding * 2, "the panel fits the tallest column")
        let one = DetailLayout.make(titleHeights: [30], bodyHeights: [40])
        try require(one.promoteTargets.isEmpty && one.size.width == CFG.detailCentreWidth + CFG.detailPadding * 2,
                    "one task gives one column")
        try require(DetailLayout.make(titleHeights: [], bodyHeights: []) == .empty, "no tasks gives no panel")
    }

    private static func policies(_ require: Require) throws {
        try require(RefreshPolicy.delayBeforeQuery(lastQueryStart: nil, now: 100) == 0, "the first query is immediate")
        try require(RefreshPolicy.delayBeforeQuery(lastQueryStart: 100, now: 100.5) == 1, "a burst of writes is rate limited")
        try require(!RefreshPolicy.shouldDisplayFailure(consecutiveFailures: 1)
                    && RefreshPolicy.shouldDisplayFailure(consecutiveFailures: 2), "one failure is retried, two are shown")
        let today = Calendar.current.startOfDay(for: Date())
        let a = DatabaseFingerprint(entries: ["db:1:1"]), b = DatabaseFingerprint(entries: ["db:2:2"])
        try require(!BackstopPolicy.shouldQuery(fingerprint: a, lastQueried: a, day: today, lastQueriedDay: today),
                    "an unchanged database is not queried again")
        try require(BackstopPolicy.shouldQuery(fingerprint: b, lastQueried: a, day: today, lastQueriedDay: today),
                    "a changed database is queried")
        try require(BackstopPolicy.shouldQuery(fingerprint: a, lastQueried: a, day: today,
                                               lastQueriedDay: today.addingTimeInterval(-86_400)), "a new day is queried")
    }

    private static func drawing(_ require: Require) throws {
        func hasInk(_ bitmap: NSBitmapImageRep) -> Bool {
            for x in 0..<bitmap.pixelsWide {
                for y in 0..<bitmap.pixelsHigh where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                    return true
                }
            }
            return false
        }
        let task = FocusTask(id: "demo1", title: String(repeating: "a very long made up title ", count: 8), notes: "Example notes")
        let line = FocusView(frame: NSRect(x: 0, y: 0, width: CFG.width, height: CFG.height))
        line.result = FocusResult(status: .ok, tasks: [task])
        try require(hasInk(try Preview.bitmap(of: line)), "the line draws visible text offscreen")
        let size = task.title.size(withAttributes: FocusStyle.lineAttributes(status: .ok))
        try require(size.height <= CFG.lineHeight, "the text fits the line height")
        let detail = DetailView(frame: .zero)
        detail.frame = NSRect(origin: .zero, size: detail.apply(tasks: [task, task, task]))
        // The background alone is opaque enough to count as ink, so look for the light text on it.
        func hasText(_ bitmap: NSBitmapImageRep, rows: Range<Int>) -> Bool {
            rows.contains { y in
                (0..<bitmap.pixelsWide).contains { x in (bitmap.colorAt(x: x, y: y)?.redComponent ?? 0) > 0.4 }
            }
        }
        let panelBitmap = try Preview.bitmap(of: detail)
        try require(detail.frame.width > CFG.width && hasText(panelBitmap, rows: 0..<panelBitmap.pixelsHigh),
                    "the detail panel draws its text offscreen")
        let short = DetailView(frame: .zero)
        let long = DetailView(frame: .zero)
        let words = String(repeating: "made up words ", count: 20)
        try require(long.apply(tasks: [FocusTask(id: "a", title: "x", notes: words)]).height
                    > short.apply(tasks: [FocusTask(id: "a", title: "x", notes: "word")]).height, "long notes wrap")
        long.frame = NSRect(origin: .zero, size: long.layout.size)
        let drawn = try Preview.bitmap(of: long)
        // White text on the dark panel, looked for in the lower half where only wrapped notes can be.
        let lower = hasText(drawn, rows: drawn.pixelsHigh / 2..<drawn.pixelsHigh - drawn.pixelsHigh / 8)
        try require(lower, "wrapped notes are drawn past the first line")
        try require(FocusStyle.color(for: .unavailable) == FocusStyle.failureColor
                    && FocusStyle.color(for: .ok) == FocusStyle.taskColor, "failures are red, tasks are white")
        let panel = OverlayController.makePanel(width: CFG.width, title: "self-test")
        try require(panel.ignoresMouseEvents && panel.styleMask.contains(.nonactivatingPanel),
                    "a new panel is click-through and cannot take focus")
    }
}
