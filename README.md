# Claudometer

A tiny macOS menu bar app that shows your **Claude Code usage limits** at a glance — session and weekly percentages, right in the status bar, updated automatically.

<img src="preview.png" width="full" alt="Claudometer in the macOS menu bar: [ s 58% ✳ w 27% ]">

It works by running the Claude Code CLI in the background (`claude --safe-mode`, feeding it `/usage`) and parsing the result, so it always reflects the same numbers you'd see in the terminal.

## Features

- **Live usage in the menu bar** — the session (`s`) and all-models weekly (`w`) percentages, separated by a Claude-orange icon. Model-specific weekly limits (Opus, Fable, ...) are kept out of the bar to avoid clutter.
- **Click for detail** — every limit including model-specific ones, reset times, a *Refresh Now* action, and a configurable refresh interval (30s – 30min).
- **Threshold notifications (optional)** — pick *Notify Me → At 80%* (or 50–95%) to get a macOS notification when a limit crosses that line; fires once per session/week window and re-arms after the reset.
- **Launch at Login (optional)** — one checkbox in the menu, registered via `SMAppService`.
- **Fresh after sleep** — refreshes as soon as the Mac wakes instead of waiting out the timer.
- **Private by design** — runs `claude` in `--safe-mode` inside an empty sandbox directory, so it never loads your projects, MCP servers, or plugins, and never requests extra macOS permissions.
- **Lightweight** — a single Swift executable, no dependencies, no background daemons beyond a timer.

## Requirements

- macOS 13 (Ventura) or later
- [Claude Code CLI](https://claude.com/claude-code) installed and logged in — Claudometer reads usage by invoking your existing `claude` login. It looks for the binary in `~/.local/bin`, Homebrew paths, and your login shell `PATH`.

## Install

### From a release DMG

1. Run `./make-dmg.sh` (or download a release) to get `Claudometer.dmg`.
2. Open it and drag **Claudometer.app** onto **Applications**.
3. Because the app is ad-hoc signed (no paid Apple Developer certificate), macOS Gatekeeper blocks it on first launch. Either:
   - Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**; or
   - run `xattr -dr com.apple.quarantine /Applications/Claudometer.app` and open it normally.

### From source

```bash
cd claudometer
./build.sh && ./install.sh 
```

That builds the app, replaces any installed copy in `/Applications`, and launches it.

## Configuration

**Refresh interval** is set from the menu (persisted in `UserDefaults`).

**Appearance** is controlled by a few constants at the top of [`Sources/Claudometer/main.swift`](Sources/Claudometer/main.swift) — change them and rebuild:

| Constant | What it does |
|---|---|
| `iconPointSize` | Height of the inline Claude icon, in points (menu bar caps around 22pt) |
| `iconColor` | Icon tint (Claude orange `#D97757`) |
| `iconVerticalOffset` | Vertical nudge in points — positive = down (adds top margin), negative = up |
| `testMode` / `testEntries` | Set `testMode = true` to render hardcoded `testEntries` instead of calling the CLI — handy for previewing the layout at any percentages |

## How it works

```
menu bar timer ──► UsageFetcher ──► claude --safe-mode  (stdin: "/usage")
                                          │
                        parse "N% used, resets ..." lines
                                          │
                   StatusBarController renders [ S x%  W y% ]
```

- `UsageFetcher` resolves the `claude` binary, runs it in an empty Application Support subdirectory, pipes `/usage` to its stdin, and parses the `% used` lines (with a 25s safety timeout).
- `StatusBarController` renders the attributed menu bar title — the tinted Claude icon is baked into an `NSTextAttachment` so it can sit inline with the text.
- The app is a menu bar accessory (`LSUIElement`), so it has no Dock icon or main window.

## Build scripts

This project builds with plain Swift Package Manager plus three shell scripts that automate the packaging steps SPM doesn't do. See [Why shell scripts?](#why-shell-scripts) below for the rationale.

| Script | What it does |
|---|---|
| [`build.sh`](build.sh) | `swift build -c release`, then assembles a proper `Claudometer.app` bundle: copies the binary + resources, generates a multi-resolution `AppIcon.icns` from `AppIcon.png`, writes `Info.plist`, and ad-hoc signs it. |
| [`install.sh`](install.sh) | Runs `build.sh`, quits any running copy, installs to `/Applications`, and relaunches. **Your normal dev loop.** |
| [`make-dmg.sh`](make-dmg.sh) | Runs `build.sh`, stages the `.app` with an `/Applications` symlink and a first-launch readme, and produces a distributable `Claudometer.dmg`. |

### Why shell scripts?

`swift build` only produces a bare executable — a Unix binary sitting in `.build/release/`. A real macOS menu bar app needs more than that: a `.app` **bundle** (a specific folder layout), an `Info.plist` describing it, a compiled `.icns` icon, and a code signature so macOS will run it. Xcode does all of this invisibly when you press ⌘R, but this project skips Xcode and uses SPM directly, so those packaging steps have to happen *somewhere*.

The scripts are just that "somewhere" — a written-down record of the exact `cp`, `sips`, `iconutil`, `codesign`, and `hdiutil` commands you'd otherwise type by hand every build. Nothing here *requires* scripts; they're convenience wrappers. The alternatives:

- **Xcode project** — the mainstream path. Xcode manages the bundle, plist, icons, and signing through its GUI. Heavier, and the config lives in a hard-to-diff `.xcodeproj`.
- **A Makefile / [Just](https://github.com/casey/just) / Fastlane** — same idea as the shell scripts, different syntax. For a handful of steps, `.sh` files are the lowest-friction option.
- **Run the commands manually** — totally possible, just tedious and easy to get wrong (forgetting to re-sign, or to quit the old copy, is exactly the kind of thing a script prevents).

So: shell scripts like these are **common for small SPM-based Mac/CLI projects** precisely because they replace Xcode's hidden build phases with something short and version-controlled. Bigger projects tend to graduate to Xcode or a dedicated build tool.

## License

MIT — see [LICENSE](LICENSE).
