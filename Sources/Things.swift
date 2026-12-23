import Foundation

/// Markers that start every reply from the AppleScript. A reply without one is a failure, and its
/// full text becomes the reported reason.
enum ThingsMarker {
    static let ok = "@@OK@@"
    static let empty = "@@EMPTY@@"
    static let notRunning = "@@NOT_RUNNING@@"
}

enum FocusStatus: String {
    case pending, ok, empty, notRunning, unavailable

    var isFailure: Bool { self == .notRunning || self == .unavailable }
}

struct FocusTask: Equatable {
    let id: String
    let title: String
    var notes = ""
    var tagNames = ""
    /// The scheduled date as an ISO 8601 instant, or empty.
    var when = ""
    /// `open`, `completed`, or `canceled`.
    var status = ""

    /// Rows drawn between the title and the notes. Ordinary values are left out.
    var metadataRows: [(label: String, value: String)] {
        var rows: [(String, String)] = []
        if let date = FocusTask.parseISO(when), !Calendar.current.isDateInToday(date) {
            let formatter = DateFormatter()
            formatter.dateFormat = "EEE d MMM"
            rows.append(("when", formatter.string(from: date)))
        }
        if !tagNames.isEmpty { rows.append(("tags", tagNames)) }
        if !status.isEmpty, status != "open" { rows.append(("status", status)) }
        return rows
    }

    static func parseISO(_ iso: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: iso)
    }
}

struct FocusResult: Equatable {
    let status: FocusStatus
    let detail: String?
    /// Top of Today first. Empty unless `status` is `ok`.
    let tasks: [FocusTask]

    init(status: FocusStatus, detail: String? = nil, tasks: [FocusTask] = []) {
        self.status = status
        self.detail = detail
        self.tasks = status == .ok ? tasks : []
    }

    static let pending = FocusResult(status: .pending)

    var title: String { tasks.first?.title ?? "" }
    var taskID: String { tasks.first?.id ?? "" }

    var thingsURL: URL? {
        guard !taskID.isEmpty,
              let encoded = taskID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        return URL(string: CFG.thingsShowURLPrefix + encoded)
    }

    var displayText: String {
        switch status {
        case .pending: return "Loading Today"
        case .ok: return title.isEmpty ? "(untitled task)" : title
        case .empty: return "Today is empty"
        case .notRunning: return "Things3 not running"
        case .unavailable: return "Things3 unavailable"
        }
    }
}

/// Runs one AppleScript in a short lived `osascript` child, which can be killed if Things 3 stops
/// answering. The output is stdout on success and stderr on failure, so a warning can never carry
/// the task records in a good reply into an error message or the log.
enum AppleScriptRunner {
    static func run(_ script: String, timeout: TimeInterval) -> (output: String, exitStatus: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CFG.osascriptPath)
        process.arguments = ["-e", script]
        let replies = Pipe()
        let errors = Pipe()
        process.standardOutput = replies
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return ("osascript launch failed: \(error)", -1) }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // Both pipes are drained at once, so a full one cannot stall the child.
        var errorData = Data()
        let errorsDrained = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: errorsDrained) {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
        }
        let replyData = replies.fileHandleForReading.readDataToEndOfFile()
        errorsDrained.wait()
        process.waitUntilExit()
        watchdog.cancel()
        let data = process.terminationStatus == 0 ? replyData : errorData
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (text, process.terminationStatus)
    }
}

enum ThingsQuery {
    /// Separates one task record from the next. JSON requires control characters to be escaped,
    /// so this byte cannot occur inside a record.
    static let recordSeparator = "\u{1E}"

    /// Never launches Things 3: the `is running` test does not start the app.
    /// `_private_experimental_ json` is an undocumented Things 3 property.
    static let script = """
    if not (application "Things3" is running) then return "\(ThingsMarker.notRunning)"
    tell application "Things3"
        set todayTasks to to dos of list "Today"
        set total to count of todayTasks
        if total is 0 then return "\(ThingsMarker.empty)"
        if total > \(CFG.todayScanCap) then set total to \(CFG.todayScanCap)
        set reply to "\(ThingsMarker.ok)"
        set found to 0
        repeat with i from 1 to total
            set t to item i of todayTasks
            if status of t is open then
                if found > 0 then set reply to reply & "\(recordSeparator)"
                set reply to reply & (_private_experimental_ json of t)
                set found to found + 1
                if found is \(CFG.quickDrawCount) then exit repeat
            end if
        end repeat
        if found is 0 then return "\(ThingsMarker.empty)"
        return reply
    end tell
    """

    /// The overlay is one line, so newlines, tabs and runs of spaces collapse.
    static func singleLine(_ raw: String) -> String {
        String(raw.map { $0.isNewline || $0 == "\t" ? " " : $0 })
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Records are read in order and reading stops at the first bad one, so a later task can never
    /// take the place of the top task.
    static func parseTasks(_ raw: String) -> [FocusTask] {
        var tasks: [FocusTask] = []
        for segment in raw.components(separatedBy: recordSeparator) {
            let data = Data(segment.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let name = object["name"] as? String else { break }
            func string(_ key: String) -> String { (object[key] as? String) ?? "" }
            tasks.append(FocusTask(
                id: string("id"), title: singleLine(name), notes: string("notes"),
                tagNames: string("tagNames"), when: string("when"), status: string("status")
            ))
        }
        return tasks
    }

    static func parse(output: String, exitStatus: Int32) -> FocusResult {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(ThingsMarker.notRunning) { return FocusResult(status: .notRunning) }
        if trimmed.hasPrefix(ThingsMarker.empty) { return FocusResult(status: .empty) }
        if trimmed.hasPrefix(ThingsMarker.ok) {
            let tasks = parseTasks(String(trimmed.dropFirst(ThingsMarker.ok.count)))
            guard !tasks.isEmpty else {
                return FocusResult(status: .unavailable, detail: "could not read the task record from Things 3")
            }
            return FocusResult(status: .ok, tasks: tasks)
        }
        if trimmed.isEmpty {
            return FocusResult(status: .unavailable, detail: "osascript exit \(exitStatus) with no output")
        }
        return FocusResult(status: .unavailable, detail: "osascript exit \(exitStatus): \(singleLine(trimmed))")
    }

    static func runBlocking() -> FocusResult {
        let reply = AppleScriptRunner.run(script, timeout: CFG.queryTimeout)
        return parse(output: reply.output, exitStatus: reply.exitStatus)
    }
}

/// Moves a task to the top of Today. This is the only write to Things 3. The command is
/// undocumented, so failures are reported in full.
enum ThingsReorder {
    /// The id is interpolated into a script, so it is validated first.
    /// ASCII only, checked scalar by scalar: some letters join the next character into one
    /// `Character`, which would carry a quote past a per-character test.
    static func isWellFormed(id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.count <= 64 && id.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "-" || $0 == "_")
        }
    }

    static func script(id: String) -> String {
        """
        tell application "Things3"
            if not (application "Things3" is running) then error "Things3 is not running"
            _private_experimental_ reorder to dos in list "Today" with ids "\(id)"
        end tell
        """
    }
}

/// The Things 3 database folder. Its name differs per installation, so it is discovered.
enum ThingsDatabase {
    static let groupContainer = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Group Containers/JLMPQHK86H.com.culturedcode.ThingsMac", isDirectory: true)

    static func directory() throws -> URL {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: groupContainer.path)
        } catch {
            throw OverlayError.message(
                "cannot read the Things 3 folder. Is Things 3 installed, and was access to data from other apps allowed? (\(error.localizedDescription))"
            )
        }
        let matches = names.filter { $0.hasPrefix("ThingsData-") }.sorted()
        guard matches.count == 1 else {
            throw OverlayError.message("expected one ThingsData-* folder in \(groupContainer.path), found \(matches.count)")
        }
        return groupContainer.appendingPathComponent(matches[0], isDirectory: true)
            .appendingPathComponent("Things Database.thingsdatabase", isDirectory: true)
    }
}

/// Names, sizes and modification times of the database files.
struct DatabaseFingerprint: Equatable {
    let entries: [String]

    static func of(_ directory: URL) -> DatabaseFingerprint? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        return DatabaseFingerprint(entries: names.sorted().map { name in
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
            let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
            return "\(name):\(size):\(modified)"
        })
    }
}

/// The slow timer only queries Things 3 when the database changed or the day rolled over (a task
/// scheduled for a later date enters Today without any write).
enum BackstopPolicy {
    static func shouldQuery(
        fingerprint: DatabaseFingerprint?, lastQueried: DatabaseFingerprint?, day: Date, lastQueriedDay: Date?
    ) -> Bool {
        guard let fingerprint, let lastQueried, let lastQueriedDay else { return true }
        return fingerprint != lastQueried || day != lastQueriedDay
    }
}

enum RefreshPolicy {
    /// Seconds to wait so two queries stay at least `minimumQueryInterval` apart.
    static func delayBeforeQuery(lastQueryStart: TimeInterval?, now: TimeInterval) -> TimeInterval {
        guard let lastQueryStart else { return 0 }
        return max(0, CFG.minimumQueryInterval - (now - lastQueryStart))
    }

    /// One failed query is retried before the line turns red.
    static func shouldDisplayFailure(consecutiveFailures: Int) -> Bool {
        consecutiveFailures >= CFG.failureTolerance
    }
}
