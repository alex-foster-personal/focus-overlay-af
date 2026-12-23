import AppKit

enum CLI {
    static let usage = """
    usage: FocusOverlay [command]
      (none), --run               run the overlay in this process
      --on | --off | --enabled    turn the overlay on or off, or print which it is
      --move <x> <y>              put the line's bottom-left corner at this screen point
      --reset-position            go back to top centre of the main screen
      --task                      print the top task, asking Things 3 directly
      --state | --displayed       report on the running overlay
      --refresh                   query Things 3 now and report
      --show | --hide | --toggle  show or hide the running overlay
      --open-task                 open the top task in Things 3
      --promote-task <1|2>        move a side task to the top of Today (writes to Things 3)
      --render-preview <png>      draw the line for the current task to a file
      --render-detail-preview <png>  draw the detail panel to a file
      --render-demo <folder>      draw both with made-up tasks, without asking Things 3
      --quit                      stop the running overlay
      --self-test                 run the offline tests
    """

    static func run(_ arguments: [String]) throws {
        let command = arguments.first ?? "--run"
        let values = Array(arguments.dropFirst())
        func expect(_ count: Int) throws {
            guard values.count == count else { throw OverlayError.message(usage) }
        }
        switch command {
        case "--run":
            try expect(0)
            try runOverlay()
        case "--on":
            try expect(0)
            try turnOn()
        case "--off":
            try expect(0)
            try turnOff()
        case "--enabled":
            try expect(0)
            print(try Settings.load().enabled ? "on" : "off")
        case "--move":
            try expect(2)
            guard let x = Double(values[0]), let y = Double(values[1]), x.isFinite, y.isFinite else {
                throw OverlayError.message("--move needs two numbers")
            }
            try setPosition(CGPoint(x: x, y: y))
        case "--reset-position":
            try expect(0)
            try setPosition(nil)
        case "--task":
            try expect(0)
            let result = ThingsQuery.runBlocking()
            guard !result.status.isFailure else {
                throw OverlayError.message("Things 3 is unavailable: \(result.detail ?? result.displayText)")
            }
            print(result.displayText)
        case "--state", "--displayed", "--refresh", "--show", "--hide", "--toggle", "--open-task":
            try expect(0)
            print(try ControlClient.request(String(command.dropFirst(2))))
        case "--promote-task":
            try expect(1)
            guard let index = Int(values[0]) else { throw OverlayError.message("--promote-task needs 1 or 2") }
            print(try ControlClient.request("promote-task \(index)"))
        case "--render-preview":
            try expect(1)
            _ = NSApplication.shared
            let view = FocusView(frame: NSRect(x: 0, y: 0, width: CFG.width, height: CFG.height))
            view.result = ThingsQuery.runBlocking()
            try Preview.write(view, to: URL(fileURLWithPath: values[0]))
            print(view.result.displayText)
        case "--render-detail-preview":
            try expect(1)
            _ = NSApplication.shared
            let result = ThingsQuery.runBlocking()
            guard !result.tasks.isEmpty else {
                throw OverlayError.message("no Today tasks to draw (status \(result.status.rawValue))")
            }
            let view = DetailView(frame: .zero)
            view.frame = NSRect(origin: .zero, size: view.apply(tasks: result.tasks))
            try Preview.write(view, to: URL(fileURLWithPath: values[0]))
            print("\(result.tasks.count) tasks drawn")
        case "--render-demo":
            try expect(1)
            _ = NSApplication.shared
            try Preview.writeDemo(to: URL(fileURLWithPath: values[0]))
        case "--quit":
            try expect(0)
            try quit()
        case "--self-test":
            try expect(0)
            try SelfTest.run()
        case "--help", "-h":
            print(usage)
        default:
            throw OverlayError.message(usage)
        }
    }

    private static func runOverlay() throws {
        guard try Settings.load().enabled else {
            print("Focus Overlay is switched off (--on to turn it on)")
            return
        }
        let lock = try InstanceLock()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        ControlServer.quitApplication = { NSApplication.shared.terminate(nil) }
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime((lock, delegate)) { app.run() }
    }

    private static func turnOn() throws {
        var settings = try Settings.load()
        settings.enabled = true
        try settings.save()
        if ControlClient.isOverlayRunning {
            print("Focus Overlay is on and running")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["kickstart", "gui/\(getuid())/\(CFG.label)"]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        print(process.terminationStatus == 0
            ? "Focus Overlay is on and started"
            : "Focus Overlay is on. No login agent is loaded: run ./install.sh, or FocusOverlay --run")
    }

    private static func turnOff() throws {
        var settings = try Settings.load()
        settings.enabled = false
        try settings.save()
        // A clean exit is not restarted by the login agent.
        if ControlClient.isOverlayRunning { try quit() }
        print("Focus Overlay is off (--on to turn it on)")
    }

    private static func setPosition(_ position: CGPoint?) throws {
        var settings = try Settings.load()
        settings.position = position
        try settings.save()
        if ControlClient.isOverlayRunning {
            print(try ControlClient.request("reload"))
        } else {
            print("position saved")
        }
    }

    private static func quit() throws {
        _ = try ControlClient.request("quit")
        for _ in 0..<40 {
            if !FileManager.default.fileExists(atPath: CFG.controlURL.path) { return }
            usleep(100_000)
        }
        throw OverlayError.message("the overlay did not stop within 4 seconds")
    }
}

@main
enum Main {
    static func main() {
        do {
            try CLI.run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            fputs("Focus Overlay error: \(error)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }
}
