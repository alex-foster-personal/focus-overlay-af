# focus-overlay-af

Focus Overlay is a small macOS app that keeps the top task of your Things 3 Today list on screen as one line of text that clicks pass through.
It is for people who plan their day in Things 3 and want the current task in view without giving it a window.

Started Mon 10 Aug 2026 as a private tool. This public copy was cleaned up and published, with a fresh history, on Wed 23 Dec 2026.

![The top task floats as one line under the menu bar; pointing at it opens a panel with the next two tasks, and clicking one of them moves it to the top](docs/demo.gif)

## Requirements

- macOS 14 or later
- [Things 3](https://culturedcode.com/things/) for Mac, installed and opened at least once
- Xcode or the Xcode command line tools (`xcode-select --install`), to build from source

There are no other dependencies.

## Install

From a clone of this repository:

```bash
./install.sh
```

This builds `Focus Overlay.app`, signs it ad hoc on your Mac, copies it to `~/Applications`, and loads a login agent, `io.github.alex-foster-personal.focus-overlay-af`. It does not use `sudo`.

macOS will ask you to allow Focus Overlay to access data from other apps (to watch the Things database for changes) and to control Things 3 (to read and reorder Today). Allow both. If you refused one, change it in System Settings under Privacy & Security.

## Use

The line appears at the top centre of the main screen, just under the menu bar.

| You do | It does |
|---|---|
| Hover over the line | The line fades to 10% opacity so you can see what is under it |
| Keep hovering for 0.4 seconds | A panel opens with the top three open tasks and their notes, dates and tags |
| Click the title of a side task in that panel | **Moves that task to the top of Today in Things 3** |
| Hold ctrl and click the line | Opens the top task in Things 3 |
| Click anywhere else on the line or panel | The click goes to whatever is underneath |

![The detail panel, drawn with made-up tasks](docs/detail-panel.png)

The same actions and a few more are available from a terminal:

```bash
FO="$HOME/Applications/Focus Overlay.app/Contents/MacOS/FocusOverlay"

"$FO" --task                 # print the top task, for example: Water the example plants
"$FO" --move 100 600         # put the line's bottom-left corner at this point (origin is bottom left)
"$FO" --reset-position       # back to top centre
"$FO" --off                  # turn it off, and keep it off across logins
"$FO" --on                   # turn it back on
"$FO" --enabled              # print on or off
"$FO" --hide                 # hide the running overlay (--show, --toggle)
"$FO" --refresh              # query Things 3 now
"$FO" --state                # the running overlay as JSON (task titles, never notes)
"$FO" --open-task            # same as ctrl-click
"$FO" --promote-task 1       # same as clicking the left side task (2 is the right one)
"$FO" --render-preview /tmp/line.png          # draw the line to a file
"$FO" --render-detail-preview /tmp/panel.png  # draw the panel to a file, notes included
"$FO" --render-demo /tmp/demo                 # draw both with made-up tasks, without asking Things 3
"$FO" --quit                 # stop until the next login or --on
"$FO" --help
```

`--task`, `--render-preview` and `--render-detail-preview` ask Things 3 from your terminal, so macOS may ask you to give your terminal the same permissions.

Settings live in `~/Library/Application Support/focus-overlay-af/config.json`:

```json
{"enabled": true, "x": 100, "y": 600}
```

`x` and `y` are optional, but must be given together. A file that does not parse is reported as an error. Set `FOCUS_OVERLAY_STATE_DIR` to use a different directory for manual runs. The app restricts that directory to your user, so give it one of its own. The login agent does not see your shell environment, so an overlay started by `--on` through the login agent uses the default directory.

### What the line can say

| Line | Meaning |
|---|---|
| a task title | The first open task in Today |
| `Loading Today` | No answer from Things 3 yet |
| `Today is empty` | No open task was found |
| `Things3 not running` (red) | Start Things 3. The overlay never launches it |
| `Things3 unavailable` (red) | The query failed. `--state` shows the reason |

## How it works

- A borderless, non-activating AppKit panel that ignores mouse events. A 10 Hz timer reads the cursor position and modifier keys to handle hover and ctrl, so it needs no Accessibility or Input Monitoring permission.
- Tasks are read with AppleScript through a short-lived `osascript` process.
- An FSEvents stream on the Things database folder triggers a refresh. Refreshes are debounced by 0.25 seconds and kept at least 1.5 seconds apart. A 45 second timer covers missed events and the change of day, and skips the query when neither the database nor the date has changed.
- The command line talks to the running app over a Unix socket that only your user can open.
- Log lines (start, placement, task changes by id, actions, errors) go to `stderr.log` next to the settings.

## Test

```bash
./test.sh
```

It builds the app and runs offline checks with made-up data: parsing, settings, placement, panel layout, offscreen drawing and command line errors. It does not install anything, contact Things 3 or put a window on screen. CI runs the same script.

The picture at the top is made from `--render-demo` drawings, with a drawn stand-in for the desktop and the editor.

## Uninstall

```bash
./uninstall.sh          # removes the login agent and the app, keeps settings and logs
./uninstall.sh --purge  # removes those too
```

You can also remove the permissions under System Settings, Privacy & Security.

## Known gaps

- It relies on two undocumented parts of Things 3's AppleScript support (the `_private_experimental_ json` property and the `_private_experimental_ reorder to dos` command). A Things update can break either one.
- The automated tests do not talk to Things 3. Reading, reordering, live hover and click behaviour, the permission prompts, `install.sh` and `uninstall.sh` have no automated coverage and have not been exercised on this published copy.
- The app is signed ad hoc and not notarised, so macOS may ask for the permissions again after you rebuild.
- If the Things database folder cannot be read at startup, the app exits and the login agent retries every 10 seconds. The reason is in `stderr.log`.
- Only the first 60 items of Today are searched for open tasks.
- The line is a fixed 200 points wide with a fixed font and colours. It is moved with `--move`, not by dragging.
- One line on one screen. There is no multi-display mirroring.
- The hover panel shows task notes on screen, which matters if you are sharing your screen. Use `--off` or `--hide` first.
- English only.

## Licence

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

Things is a product of Cultured Code. This project is independent and not affiliated with or endorsed by them.
