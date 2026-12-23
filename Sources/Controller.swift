import AppKit
import CoreServices
import Darwin

/// An FSEvents stream over the Things 3 database folder.
final class ChangeWatcher {
    private let onChange: () -> Void
    private var stream: FSEventStreamRef?

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    var isRunning: Bool { stream != nil }

    func start(directory: URL) throws {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in
                guard let info else { return }
                Unmanaged<ChangeWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
            },
            &context, [directory.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            CFG.fsEventLatency, flags
        ) else { throw OverlayError.message("could not create the FSEvents stream") }
        FSEventStreamSetDispatchQueue(created, DispatchQueue.main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            throw OverlayError.message("could not start the FSEvents stream")
        }
        stream = created
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

/// Held for the life of the process. The kernel releases the lock when the process ends.
final class InstanceLock {
    private let descriptor: Int32

    init() throws {
        try ensureStateDirectory()
        descriptor = open(CFG.lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw UnixSocket.failure("cannot open instance lock") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw OverlayError.message("another Focus Overlay instance is already running")
        }
    }
}

final class OverlayController: NSObject {
    private let panel = OverlayController.makePanel(width: CFG.width, title: "Focus Overlay Line")
    private let detailPanel = OverlayController.makePanel(width: CFG.detailCentreWidth, title: "Focus Overlay Detail")
    private let view = FocusView(frame: NSRect(x: 0, y: 0, width: CFG.width, height: CFG.height))
    private let detailView = DetailView(frame: .zero)
    private lazy var watcher = ChangeWatcher { [weak self] in self?.scheduleRefresh() }
    private lazy var server = ControlServer { [weak self] request in
        guard let self else { throw OverlayError.message("overlay is shutting down") }
        return try self.handle(request)
    }

    private var databaseDirectory = URL(fileURLWithPath: "/")
    private var placementSource = "default"
    private var result = FocusResult.pending

    private var timers: [Timer] = []
    private var debounceTimer: Timer?
    private var cooldownTimer: Timer?
    private var retryTimer: Timer?
    private var dwellTimer: Timer?

    private var lastQueryStart: TimeInterval?
    private var queryInFlight = false
    private var pendingRefresh = false
    private var queryCount = 0
    private var consecutiveFailures = 0
    private var lastFailureDetail: String?
    private var lastFingerprint: DatabaseFingerprint?
    private var lastQueriedDay: Date?

    private var visible = true
    private var isPeeking = false
    private var isClickArmed = false
    private var isDetailVisible = false
    private var isPromoteArmed = false
    private var lastAction: String?

    /// Click-through and non-activating by default.
    static func makePanel(width: CGFloat, title: String) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: CFG.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = title
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }

    func start() throws {
        databaseDirectory = try ThingsDatabase.directory()
        panel.contentView = view
        detailPanel.contentView = detailView
        view.onOpenTask = { [weak self] in _ = self?.openTask() }
        detailView.onPromote = { [weak self] index in _ = self?.promote(index: index) }
        try place()
        panel.orderFrontRegardless()
        try watcher.start(directory: databaseDirectory)
        try server.start()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        startQuery()
        timers = [
            schedule(every: CFG.backstopPollInterval) { [weak self] in self?.backstopTick() },
            schedule(every: CFG.peekPollInterval) { [weak self] in self?.updatePeek() },
        ]
        Log.event("start", "pid=\(ProcessInfo.processInfo.processIdentifier)")
    }

    func stop() {
        timers.forEach { $0.invalidate() }
        [debounceTimer, cooldownTimer, retryTimer, dwellTimer].forEach { $0?.invalidate() }
        watcher.stop()
        server.stop()
    }

    private func schedule(every interval: TimeInterval, _ body: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in body() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func schedule(after delay: TimeInterval, _ body: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in body() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    //----- Placement

    private func place() throws {
        guard let primary = NSScreen.screens.first else { throw OverlayError.message("no screen is available") }
        let placement = Placement.resolve(
            saved: try Settings.load().position,
            screens: NSScreen.screens.map(\.frame), primaryVisible: primary.visibleFrame
        )
        if placement.source != placementSource {
            Log.event("placement", placement.source)
            placementSource = placement.source
        }
        hideDetail()
        panel.setFrame(placement.frame, display: true)
    }

    @objc private func screensChanged() {
        do { try place() } catch { Log.event("placement", "failed: \(error)") }
    }

    //----- Hover and ctrl-click

    /// Reads the cursor position and modifier keys. Neither needs an event monitor or a permission.
    private func updatePeek() {
        guard visible else { return }
        let cursor = NSEvent.mouseLocation
        let margin = -CFG.peekMargin
        let overLine = panel.frame.insetBy(dx: margin, dy: margin).contains(cursor)
        let overDetail = isDetailVisible && detailPanel.frame.insetBy(dx: margin, dy: margin).contains(cursor)
        let over = overLine || overDetail

        let armed = overLine && NSEvent.modifierFlags.contains(CFG.openTaskModifier) && result.thingsURL != nil
        if armed != isClickArmed {
            isClickArmed = armed
            panel.ignoresMouseEvents = !armed
        }
        updateDetail(cursor: cursor, over: over)

        let peeking = over && !armed
        guard peeking != isPeeking else { return }
        isPeeking = peeking
        NSAnimationContext.runAnimationGroup { context in
            context.duration = CFG.peekFadeDuration
            panel.animator().alphaValue = peeking ? CFG.peekAlpha : 1
        }
    }

    private func updateDetail(cursor: NSPoint, over: Bool) {
        guard over else {
            dwellTimer?.invalidate()
            dwellTimer = nil
            hideDetail()
            return
        }
        guard isDetailVisible else {
            guard dwellTimer == nil else { return }
            dwellTimer = schedule(after: CFG.detailDwell) { [weak self] in
                self?.dwellTimer = nil
                self?.showDetail()
            }
            return
        }
        let inWindow = NSPoint(x: cursor.x - detailPanel.frame.minX, y: cursor.y - detailPanel.frame.minY)
        let hot = detailView.layout.promoteIndex(at: detailView.convert(inWindow, from: nil))
        detailView.hotIndex = hot
        if (hot != nil) != isPromoteArmed {
            isPromoteArmed = hot != nil
            detailPanel.ignoresMouseEvents = !isPromoteArmed
        }
    }

    private func layoutDetail() -> Bool {
        guard result.status == .ok, !result.tasks.isEmpty else { return false }
        let size = detailView.apply(tasks: result.tasks)
        let line = panel.frame
        let screen = NSScreen.screens.first { $0.frame.intersects(line) } ?? NSScreen.main
        detailView.frame = NSRect(origin: .zero, size: size)
        detailPanel.setFrame(
            Placement.detailFrame(size: size, line: line, visible: screen?.visibleFrame ?? line), display: true
        )
        return true
    }

    private func showDetail() {
        guard layoutDetail() else { return }
        isDetailVisible = true
        detailPanel.alphaValue = 0
        detailPanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = CFG.detailFadeDuration
            detailPanel.animator().alphaValue = 1
        }
    }

    private func hideDetail() {
        guard isDetailVisible else { return }
        isDetailVisible = false
        isPromoteArmed = false
        detailView.hotIndex = nil
        detailPanel.ignoresMouseEvents = true
        detailPanel.orderOut(nil)
    }

    //----- Actions

    private func openTask() -> Bool {
        guard let url = result.thingsURL else {
            lastAction = "no task to open (status \(result.status.rawValue))"
            return false
        }
        let opened = NSWorkspace.shared.open(url)
        lastAction = opened ? "opened \(result.taskID)" : "macOS refused to open \(url.absoluteString)"
        Log.event("open-task", lastAction ?? "")
        return opened
    }

    private func promote(index: Int) -> Bool {
        guard index > 0, index < result.tasks.count else {
            lastAction = "cannot promote index \(index); side tasks are 1 to \(max(1, result.tasks.count - 1))"
            return false
        }
        let id = result.tasks[index].id
        guard ThingsReorder.isWellFormed(id: id) else {
            lastAction = "refusing to promote a malformed Things id"
            return false
        }
        lastAction = "requested promotion of \(id)"
        Log.event("promote-task", lastAction ?? "")
        hideDetail()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply = AppleScriptRunner.run(ThingsReorder.script(id: id), timeout: CFG.queryTimeout)
            DispatchQueue.main.async {
                guard let self else { return }
                if reply.exitStatus == 0 {
                    self.lastAction = "promoted \(id)"
                    self.scheduleRefresh()
                } else {
                    self.lastAction = "promote failed (exit \(reply.exitStatus)): \(reply.output)"
                }
                Log.event("promote-task", self.lastAction ?? "")
            }
        }
        return true
    }

    //----- Refreshing

    private func scheduleRefresh() {
        debounceTimer?.invalidate()
        debounceTimer = schedule(after: CFG.changeDebounce) { [weak self] in self?.attemptRefresh() }
    }

    private func backstopTick() {
        guard BackstopPolicy.shouldQuery(
            fingerprint: DatabaseFingerprint.of(databaseDirectory), lastQueried: lastFingerprint,
            day: Calendar.current.startOfDay(for: Date()), lastQueriedDay: lastQueriedDay
        ) else { return }
        scheduleRefresh()
    }

    private func attemptRefresh() {
        guard !queryInFlight else {
            pendingRefresh = true
            return
        }
        let delay = RefreshPolicy.delayBeforeQuery(
            lastQueryStart: lastQueryStart, now: ProcessInfo.processInfo.systemUptime
        )
        guard delay <= 0 else {
            cooldownTimer?.invalidate()
            cooldownTimer = schedule(after: delay) { [weak self] in self?.attemptRefresh() }
            return
        }
        startQuery()
    }

    /// Records what the database looked like before a query, so a write during the query is seen.
    private func noteQueryStart() {
        lastQueryStart = ProcessInfo.processInfo.systemUptime
        lastFingerprint = DatabaseFingerprint.of(databaseDirectory)
        lastQueriedDay = Calendar.current.startOfDay(for: Date())
        queryCount += 1
    }

    private func startQuery() {
        queryInFlight = true
        noteQueryStart()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let next = ThingsQuery.runBlocking()
            DispatchQueue.main.async {
                guard let self else { return }
                self.queryInFlight = false
                self.receive(next)
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    self.attemptRefresh()
                }
            }
        }
    }

    private func receive(_ next: FocusResult) {
        if next.status.isFailure {
            consecutiveFailures += 1
            lastFailureDetail = next.detail ?? next.displayText
            guard RefreshPolicy.shouldDisplayFailure(consecutiveFailures: consecutiveFailures) else {
                retryTimer?.invalidate()
                retryTimer = schedule(after: CFG.failureRetryDelay) { [weak self] in self?.attemptRefresh() }
                return
            }
        } else {
            consecutiveFailures = 0
        }
        show(next)
    }

    private func show(_ next: FocusResult) {
        guard next != result else { return }
        result = next
        view.result = next
        if isDetailVisible && !layoutDetail() { hideDetail() }
        Log.event("focus-task", "\(next.status.rawValue) \(next.taskID) \(next.detail ?? "")")
    }

    //----- Control

    private func handle(_ request: String) throws -> ControlReply {
        let parts = request.split(separator: " ").map(String.init)
        switch parts.first {
        case "state" where parts.count == 1: break
        case "displayed" where parts.count == 1: return ControlReply(body: result.displayText)
        case "refresh" where parts.count == 1:
            noteQueryStart()
            let next = ThingsQuery.runBlocking()
            // An explicit refresh reports a failure at once.
            consecutiveFailures = next.status.isFailure ? CFG.failureTolerance : 0
            if next.status.isFailure { lastFailureDetail = next.detail ?? next.displayText }
            show(next)
        case "show" where parts.count == 1: setVisible(true)
        case "hide" where parts.count == 1: setVisible(false)
        case "toggle" where parts.count == 1: setVisible(!visible)
        case "reload" where parts.count == 1: try place()
        case "open-task" where parts.count == 1:
            guard openTask() else { throw OverlayError.message(lastAction ?? "open-task failed") }
        case "promote-task" where parts.count == 2:
            guard let index = Int(parts[1]) else { throw OverlayError.message("promote-task needs a number") }
            guard promote(index: index) else { throw OverlayError.message(lastAction ?? "promote-task failed") }
        case "quit" where parts.count == 1:
            return ControlReply(body: "quitting", quitAfterReply: true)
        default:
            throw OverlayError.message("invalid control command: \(request)")
        }
        return ControlReply(body: try stateJSON())
    }

    private func setVisible(_ next: Bool) {
        visible = next
        if next {
            panel.orderFrontRegardless()
        } else {
            hideDetail()
            panel.orderOut(nil)
        }
    }

    private func stateJSON() throws -> String {
        let frame = panel.frame
        let payload: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "status": result.status.rawValue,
            "displayText": result.displayText,
            "detail": result.detail ?? NSNull(),
            "visible": visible,
            "placement": placementSource,
            "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
            // Notes are not reported, only their length.
            "tasks": result.tasks.map { task in
                ["id": task.id, "title": task.title, "notesChars": task.notes.count] as [String: Any]
            },
            "watching": watcher.isRunning,
            "queryCount": queryCount,
            "consecutiveFailures": consecutiveFailures,
            "lastFailureDetail": lastFailureDetail ?? NSNull(),
            "lastAction": lastAction ?? NSNull(),
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller = OverlayController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try controller.start()
        } catch {
            Log.event("fatal", "startup: \(error)")
            exit(EXIT_FAILURE)
        }
    }

    func applicationWillTerminate(_ notification: Notification) { controller.stop() }
}
