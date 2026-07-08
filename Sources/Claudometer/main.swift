import Cocoa
import ServiceManagement
import UserNotifications

// MARK: - Model

struct UsageEntry {
    let label: String
    let percent: Int
    let resets: String
}

enum UsageError: Error, CustomStringConvertible {
    case claudeNotFound
    case timedOut
    case processFailed(String)
    case noData

    var description: String {
        switch self {
        case .claudeNotFound: return "claude CLI not found"
        case .timedOut: return "timed out waiting for claude"
        case .processFailed(let s): return "claude failed: \(s)"
        case .noData: return "no usage data in output"
        }
    }
}

// MARK: - Fetching

final class UsageFetcher {
    static let shared = UsageFetcher()

    private var cachedClaudePath: String?

    private func resolveClaudePath() -> String? {
        if let cached = cachedClaudePath { return cached }
        let candidates = [
            NSString(string: "~/.local/bin/claude").expandingTildeInPath,
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            cachedClaudePath = path
            return path
        }
        // Fall back to resolving via the user's login shell PATH.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "which claude"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let path = String(data: data, encoding: .utf8)?.trimmingCharacters(
                in: .whitespacesAndNewlines),
                !path.isEmpty, FileManager.default.isExecutableFile(atPath: path)
            {
                cachedClaudePath = path
                return path
            }
        } catch {
            // ignore, handled by caller via nil return
        }
        return nil
    }

    // A dedicated empty directory to run `claude` in, so its CLAUDE.md / project
    // auto-discovery has nothing real to walk (keeps it away from ~/Documents etc.).
    private func sandboxWorkingDirectory() -> URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Claudometer/cwd", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func fetch(completion: @escaping (Result<[UsageEntry], UsageError>) -> Void) {
        guard let claudePath = resolveClaudePath() else {
            DispatchQueue.main.async { completion(.failure(.claudeNotFound)) }
            return
        }

        let workingDir = sandboxWorkingDirectory()

        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: claudePath)
            // --safe-mode disables MCP servers, plugins, custom agents/commands and
            // hooks (the machinery that connects the Atlassian/Drive/Mixpanel
            // connectors and pulls in extra OS permissions), while keeping auth and
            // the /usage data intact. This is what keeps the app from being
            // attributed with Screen Recording / Apple Music / folder access.
            process.arguments = ["--safe-mode"]
            process.currentDirectoryURL = workingDir

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            var finished = false
            let lock = NSLock()

            func finishOnce(_ result: Result<[UsageEntry], UsageError>) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                DispatchQueue.main.async { completion(result) }
            }

            do {
                try process.run()
            } catch {
                finishOnce(.failure(.processFailed(error.localizedDescription)))
                return
            }

            if let data = "/usage\n".data(using: .utf8) {
                stdinPipe.fileHandleForWriting.write(data)
            }
            stdinPipe.fileHandleForWriting.closeFile()

            // Safety timeout in case auth/login flow hangs waiting for input.
            let timeoutWorkItem = DispatchWorkItem {
                if process.isRunning {
                    process.terminate()
                }
                finishOnce(.failure(.timedOut))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeoutWorkItem)

            let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeoutWorkItem.cancel()

            let output = String(data: outData, encoding: .utf8) ?? ""
            let entries = UsageFetcher.parse(output)
            if entries.isEmpty {
                finishOnce(.failure(.noData))
            } else {
                finishOnce(.success(entries))
            }
        }
    }

    static func parse(_ output: String) -> [UsageEntry] {
        var entries: [UsageEntry] = []
        for rawLine in output.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let label = String(line[line.startIndex..<colonIdx]).trimmingCharacters(
                in: .whitespaces)
            var rest = String(line[line.index(after: colonIdx)...]).trimmingCharacters(
                in: .whitespaces)
            guard let percentRange = rest.range(of: "% used") else { continue }
            let percentStr = String(rest[rest.startIndex..<percentRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            guard let percent = Int(percentStr) else { continue }
            rest = String(rest[percentRange.upperBound...])
            var resets = ""
            if let resetsRange = rest.range(of: "resets ") {
                resets = String(rest[resetsRange.upperBound...]).trimmingCharacters(
                    in: .whitespaces)
            }
            entries.append(UsageEntry(label: label, percent: percent, resets: resets))
        }
        return entries
    }
}

// MARK: - Status Bar UI

final class StatusBarController {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var timer: Timer?
    private var lastEntries: [UsageEntry] = []
    private var lastError: UsageError?
    private var lastUpdated: Date?

    private let intervalOptionsMinutes: [Double] = [0.5, 1, 2, 5, 10, 15, 30]
    private var intervalMinutes: Double {
        get {
            let stored = UserDefaults.standard.double(forKey: "refreshIntervalMinutes")
            return stored > 0 ? stored : 5
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "refreshIntervalMinutes")
        }
    }

    // Notification threshold in percent; 0 = off.
    private let notifyOptionsPercent = [50, 70, 80, 90, 95]
    private var notifyThresholdPercent: Int {
        get { UserDefaults.standard.integer(forKey: "notifyThresholdPercent") }
        set { UserDefaults.standard.set(newValue, forKey: "notifyThresholdPercent") }
    }
    // Limits (by label) already notified for the current window. An entry is
    // re-armed when its percent falls back below the threshold — which is what
    // happens when the session/week resets.
    private var notifiedLabels: Set<String> = []

    // MARK: - Appearance knobs (tweak these two to restyle the tray icon)
    //
    // Displayed icon height, in points. The menu bar gives ~22pt of usable
    // height, so this is the practical ceiling before it clips top/bottom.
    private static let iconPointSize: CGFloat = 22
    // Tint for the inline Claude icon. Claude orange (#D97757).
    private static let iconColor = NSColor(red: 0.851, green: 0.467, blue: 0.341, alpha: 1)
    // Vertical nudge for the inline icon, in points. Positive = down (adds top
    // margin), negative = up. Applied on top of cap-height centering.
    private static let iconVerticalOffset: CGFloat = 1.2

    // MARK: - Test mode
    //
    // Set true to skip the claude CLI entirely and render `testEntries` instead,
    // so you can preview the menu bar at any S/W values (e.g. the 70%/90% alert
    // tints) without burning real usage. Edit the numbers, rebuild, look.
    private static let testMode = false
    private static let testEntries: [UsageEntry] = [
        UsageEntry(label: "Current session", percent: 58, resets: "Jul 2 at 2:29am (test)"),
        UsageEntry(label: "Current week (all models)", percent: 27, resets: "Jul 6 at 7:59am (test)"),
    ]

    private static let rawIcon: NSImage? = {
        guard
            let url = Bundle.module.url(
                forResource: "TrayIconTemplate@2x", withExtension: "png", subdirectory: "Resources"),
            let image = NSImage(contentsOf: url)
        else { return nil }
        image.size = NSSize(width: iconPointSize, height: iconPointSize)
        return image
    }()

    init() {
        if let button = statusItem.button {
            button.title = ""
            button.attributedTitle = placeholderTitle()
        }
        statusItem.menu = NSMenu()
        refresh()
        scheduleTimer()

        // Refresh on wake from sleep, so the numbers aren't stale for up to a
        // full interval after opening the lid. Small delay to let the network
        // and login state settle before spawning the CLI.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                self?.refresh()
            }
        }
    }

    // Bakes `color` into the icon's alpha mask so it can be embedded inline in
    // attributed text (NSTextAttachment ignores NSImage.isTemplate tinting).
    // Uses the drawingHandler initializer (not lockFocus) so AppKit renders a
    // sharp representation at whatever backing scale the status bar needs,
    // instead of baking one low-res bitmap that then gets upscaled and blurred.
    private func tintedIcon(_ color: NSColor) -> NSImage? {
        guard let source = StatusBarController.rawIcon else { return nil }
        let size = source.size
        return NSImage(size: size, flipped: false) { rect in
            color.set()
            rect.fill()
            source.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
    }

    private func scheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: intervalMinutes * 60, repeats: true) {
            [weak self] _ in
            self?.refresh()
        }
    }

    @objc private func refresh() {
        if StatusBarController.testMode {
            lastEntries = StatusBarController.testEntries
            lastError = nil
            lastUpdated = Date()
            checkNotifyThreshold()
            render()
            return
        }
        UsageFetcher.shared.fetch { [weak self] result in
            guard let self = self else { return }
            self.lastUpdated = Date()
            switch result {
            case .success(let entries):
                self.lastEntries = entries
                self.lastError = nil
                self.checkNotifyThreshold()
            case .failure(let error):
                self.lastError = error
            }
            self.render()
        }
    }

    // MARK: - Threshold notifications

    private func checkNotifyThreshold() {
        let threshold = notifyThresholdPercent
        guard threshold > 0 else { return }
        for entry in lastEntries {
            if entry.percent >= threshold {
                if !notifiedLabels.contains(entry.label) {
                    notifiedLabels.insert(entry.label)
                    postNotification(for: entry, threshold: threshold)
                }
            } else {
                // Dropped back below the threshold — the window reset; re-arm.
                notifiedLabels.remove(entry.label)
            }
        }
    }

    private func postNotification(for entry: UsageEntry, threshold: Int) {
        // UNUserNotificationCenter requires a real bundle; skip when running the
        // bare binary via `swift run`.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = "Claude usage at \(entry.percent)%"
        content.body =
            entry.resets.isEmpty
            ? "\(entry.label) passed \(threshold)%."
            : "\(entry.label) passed \(threshold)%. Resets \(entry.resets)."
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "claudometer-\(entry.label)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func requestNotificationPermission() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
            _, _ in
        }
    }

    private func abbreviate(_ label: String) -> String {
        let lower = label.lowercased()
        if lower.contains("session") { return "S" }
        if lower.contains("week") {
            if lower.contains("opus") { return "W\u{2022}Opus" }
            if lower.contains("sonnet") { return "W\u{2022}Sonnet" }
            return "W"
        }
        return String(label.prefix(3))
    }

    // The menu bar title shows only the general limits: the session bar and the
    // all-models weekly bar. Model-specific weekly bars (W•Opus, W•Fable, ...)
    // appear whenever a model gets its own limit and would crowd the menu bar;
    // they stay visible in the dropdown menu and tooltip.
    private func titleEntries() -> [UsageEntry] {
        let modelNames = ["opus", "sonnet", "haiku", "fable"]
        return lastEntries.filter { entry in
            let lower = entry.label.lowercased()
            return !modelNames.contains { lower.contains($0) }
        }
    }

    private func render() {
        renderTitle()
        renderMenu()
    }

    private func tooltipText() -> String {
        if let error = lastError, lastEntries.isEmpty {
            return "Claudometer — \(error.description)"
        }
        let lines = lastEntries.map { entry -> String in
            entry.resets.isEmpty
                ? "\(entry.label): \(entry.percent)% used"
                : "\(entry.label): \(entry.percent)% used, resets \(entry.resets)"
        }
        return lines.isEmpty ? "Claudometer" : lines.joined(separator: "\n")
    }

    // `gap` is a run of spaces rendered in `font` on each side of the icon.
    // NSTextAttachment has no margin of its own and the image fills its bounds,
    // so padding has to come from surrounding space glyphs rather than a wider
    // bounds rect (which would just stretch the image).
    private func iconAttachment(color: NSColor, font: NSFont, gap: String = "  ")
        -> NSAttributedString
    {
        let attachment = NSTextAttachment()
        attachment.image = tintedIcon(color)
        // Center the icon on the font's cap-height band (where the digits/letters
        // visually sit) rather than pinning it to the baseline, which put it too high.
        let size = StatusBarController.iconPointSize
        // Higher y raises the icon; subtract the offset so a positive knob = down.
        let y = ((font.capHeight - size) / 2).rounded() - StatusBarController.iconVerticalOffset
        attachment.bounds = CGRect(x: 0, y: y, width: size, height: size)
        let spaced = NSMutableAttributedString(string: gap, attributes: [.font: font])
        spaced.append(NSAttributedString(attachment: attachment))
        spaced.append(NSAttributedString(string: gap, attributes: [.font: font]))
        return spaced
    }

    // Shown before the first /usage fetch returns: bracketed Claude icon in the
    // default tint, so the menu bar reads as "Claudometer, loading" rather than "[…]".
    private func placeholderTitle() -> NSAttributedString {
        let font = NSFont.menuBarFont(ofSize: 0)
        let bracketAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.labelColor, .font: font,
        ]
        let s = NSMutableAttributedString(string: "[", attributes: bracketAttrs)
        s.append(iconAttachment(color: StatusBarController.iconColor, font: font))
        s.append(NSAttributedString(string: "]", attributes: bracketAttrs))
        return s
    }

    private func renderTitle() {
        guard let button = statusItem.button else { return }
        button.toolTip = tooltipText()

        let font = NSFont.menuBarFont(ofSize: 0)
        let bracketAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.labelColor, .font: font,
        ]

        let combined = NSMutableAttributedString(string: "[ ", attributes: bracketAttrs)

        if lastError != nil, lastEntries.isEmpty {
            combined.append(
                NSAttributedString(
                    string: " \u{26A0}\u{FE0E} usage]",
                    attributes: [.foregroundColor: NSColor.systemRed, .font: font]))
            button.attributedTitle = combined
            return
        }

        let shown = titleEntries()

        // Labels (S / W) and separators render smaller and gray so the numbers
        // stand out; the percentages stay full-size in the primary color.
        let labelFont = NSFont.menuBarFont(ofSize: max(9, font.pointSize - 3))
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.65), .font: labelFont,
        ]
        let numberAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.labelColor, .font: font,
        ]

        combined.append(NSAttributedString(string: " ", attributes: numberAttrs))
        if shown.isEmpty {
            combined.append(iconAttachment(color: StatusBarController.iconColor, font: font))
        } else {
            for (index, entry) in shown.enumerated() {
                if index > 0 {
                    //combined.append(NSAttributedString(string: "  \u{00B7}  "))
                    combined.append(
                        iconAttachment(color: StatusBarController.iconColor, font: font))
                }
                combined.append(
                    NSAttributedString(
                        string: abbreviate(entry.label) + " ", attributes: labelAttrs))
                combined.append(
                    NSAttributedString(string: "\(entry.percent)%", attributes: numberAttrs))
            }
        }
        combined.append(NSAttributedString(string: "  ]", attributes: bracketAttrs))
        button.attributedTitle = combined
    }

    private func renderMenu() {
        let menu = NSMenu()

        let titleItem = NSMenuItem(title: "Claudometer", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        if let error = lastError, lastEntries.isEmpty {
            let errItem = NSMenuItem(
                title: "Error: \(error.description)", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        } else {
            for entry in lastEntries {
                let detail =
                    entry.resets.isEmpty
                    ? "\(entry.label): \(entry.percent)% used"
                    : "\(entry.label): \(entry.percent)% used, resets \(entry.resets)"
                let item = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            if let error = lastError {
                let warnItem = NSMenuItem(
                    title: "\u{26A0}\u{FE0E} last refresh failed: \(error.description)",
                    action: nil, keyEquivalent: "")
                warnItem.isEnabled = false
                menu.addItem(warnItem)
            }
        }

        menu.addItem(.separator())

        if let updated = lastUpdated {
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .medium
            let updatedItem = NSMenuItem(
                title: "Last checked: \(formatter.string(from: updated))", action: nil,
                keyEquivalent: "")
            updatedItem.isEnabled = false
            menu.addItem(updatedItem)
        }

        let refreshItem = NSMenuItem(
            title: "Refresh Now", action: #selector(refresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let intervalMenu = NSMenu()
        for minutes in intervalOptionsMinutes {
            let title = minutes < 1 ? "Every \(Int(minutes * 60)) sec" : "Every \(Int(minutes)) min"
            let item = NSMenuItem(
                title: title, action: #selector(setInterval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = minutes
            item.state = (minutes == intervalMinutes) ? .on : .off
            intervalMenu.addItem(item)
        }
        let intervalItem = NSMenuItem(title: "Check Every", action: nil, keyEquivalent: "")
        // Show the current interval next to the label, dimmed like a subtitle.
        let current =
            intervalMinutes < 1
            ? "\(Int(intervalMinutes * 60)) sec" : "\(Int(intervalMinutes)) min"
        let intervalTitle = NSMutableAttributedString(string: "Check Every  ")
        intervalTitle.append(
            NSAttributedString(
                string: current, attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
        intervalItem.attributedTitle = intervalTitle
        menu.setSubmenu(intervalMenu, for: intervalItem)
        menu.addItem(intervalItem)

        let notifyMenu = NSMenu()
        let offItem = NSMenuItem(title: "Off", action: #selector(setNotifyThreshold(_:)), keyEquivalent: "")
        offItem.target = self
        offItem.representedObject = 0
        offItem.state = (notifyThresholdPercent == 0) ? .on : .off
        notifyMenu.addItem(offItem)
        notifyMenu.addItem(.separator())
        for percent in notifyOptionsPercent {
            let item = NSMenuItem(
                title: "At \(percent)%", action: #selector(setNotifyThreshold(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = percent
            item.state = (percent == notifyThresholdPercent) ? .on : .off
            notifyMenu.addItem(item)
        }
        let notifyItem = NSMenuItem(title: "Notify Me", action: nil, keyEquivalent: "")
        menu.setSubmenu(notifyMenu, for: notifyItem)
        menu.addItem(notifyItem)

        let loginItem = NSMenuItem(
            title: "Launch at Login", action: #selector(toggleLaunchAtLogin),
            keyEquivalent: "")
        loginItem.target = self
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: "Quit Claudometer", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func setInterval(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Double else { return }
        intervalMinutes = minutes
        scheduleTimer()
        renderMenu()
    }

    @objc private func setNotifyThreshold(_ sender: NSMenuItem) {
        guard let percent = sender.representedObject as? Int else { return }
        notifyThresholdPercent = percent
        // Changing the threshold changes what "already notified" means; start clean.
        notifiedLabels = []
        if percent > 0 {
            requestNotificationPermission()
            // Fire immediately if a limit is already past the new threshold.
            checkNotifyThreshold()
        }
        renderMenu()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        renderMenu()
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusBarController = StatusBarController()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
