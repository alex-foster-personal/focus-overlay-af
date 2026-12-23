# Notes for coding agents

- macOS app in Swift with no package manager. `build.sh` compiles `Sources/*.swift`.
- Test with `./test.sh`. It must stay offline: no Things 3 calls, no user settings, no windows on screen.
- Do not run `install.sh`, `uninstall.sh`, `--run`, `--on` or any command that queries Things 3 unless the user asks. They change the user's Mac, raise permission prompts, or read personal data.
- Moving a side task to the top of Today (`--promote-task`, or a click on its title) is the only write to the user's Things 3 data.
- The overlay must stay click-through, except while ctrl is held over the line or the cursor is on a side task title. It must never activate itself or launch Things 3.
- Test data is made up. Never copy real tasks into the repository.

Layout: `Config.swift` (constants, settings, placement), `Things.swift` (AppleScript, parsing, policies), `Views.swift` (drawing), `Controller.swift` (app behaviour), `Control.swift` (socket), `Main.swift` (commands), `SelfTest.swift`.
