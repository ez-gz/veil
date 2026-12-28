import AppKit
import ApplicationServices
import VeilCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private let status = NSTextField(wrappingLabelWithString: "Paused. Configure secrets or use the synthetic demo.")
    private let appPicker = NSPopUpButton(frame: .zero, pullsDown: true)
    private let minimumField = NSTextField(string: "6")
    private let minimumStepper = NSStepper()
    private let secrets = NSTextView()
    private let toggle = NSButton(title: "Start masking", target: nil, action: nil)
    private let monitorState = NSTextField(labelWithString: "")
    private let stateDot = NSView()
    private lazy var permission = NSButton(title: "Grant Accessibility…", target: self, action: #selector(requestAccess))
    private let permissionGranted = NSStackView()
    private enum MonitorState { case paused, waiting, active }
    private var currentState: MonitorState?
    private var maskCount = 0
    private let overlay = Overlay()
    private let worker = DispatchQueue(label: "Veil.accessibility", qos: .userInitiated)
    private var timer: Timer?
    private var matcher: Matcher?
    private var scope = AppScope(allApps: false, bundleIDs: ["com.googlecode.iterm2"])
    private var minimumLength = 6
    private var configuredSecrets: [Secret] = []
    private var appChoices: [AppChoice] = []
    private var enabled = false
    private var busy = false
    private var pendingRescan = false
    private var generation = 0
    private var observer: AccessibilityObserver?
    private var monitoringActivity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let defaults = UserDefaults.standard
        scope.allApps = defaults.bool(forKey: "allApps")
        scope.bundleIDs = Set(defaults.stringArray(forKey: "selectedApps") ?? ["com.googlecode.iterm2"])
        let savedMinimum = defaults.object(forKey: "minimumLength") as? Int ?? 6
        minimumLength = (1...1024).contains(savedMinimum) ? savedMinimum : 6
        buildMenu()
        buildWindow()
        let polling = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(polling, forMode: .common)
        timer = polling
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeAppChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeAppDeactivated(_:)), name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
        showSettings()
    }

    private func buildMenu() {
        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: "Pause", action: #selector(pause), keyEquivalent: "p").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Veil", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let parent = NSMenuItem(); parent.submenu = appMenu; menu.addItem(parent)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editParent = NSMenuItem(); editParent.submenu = edit; menu.addItem(editParent)
        NSApp.mainMenu = menu
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        let tray = NSMenu()
        tray.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: "").target = self
        tray.addItem(withTitle: "Pause", action: #selector(pause), keyEquivalent: "").target = self
        tray.addItem(withTitle: "Quit Veil", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        statusItem.menu = tray
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 540), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Veil"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.center()
        let content = window.contentView!
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 15
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -14)
        ])

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "eye.slash.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
        icon.contentTintColor = .controlAccentColor
        let badge = boxed(row([icon], spacing: 0), inset: NSEdgeInsets(top: 7, left: 8, bottom: 7, right: 8), radius: 9)
        badge.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.12)
        badge.borderWidth = 0
        stateDot.wantsLayer = true
        stateDot.layer?.cornerRadius = 3.5
        NSLayoutConstraint.activate([stateDot.widthAnchor.constraint(equalToConstant: 7), stateDot.heightAnchor.constraint(equalToConstant: 7)])
        monitorState.font = .systemFont(ofSize: 11, weight: .medium)
        let pill = boxed(row([stateDot, monitorState], spacing: 5), inset: NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8), radius: 9)
        pill.fillColor = NSColor.labelColor.withAlphaComponent(0.05)
        pill.borderWidth = 0
        toggle.target = self; toggle.action = #selector(startOrPause)
        toggle.bezelStyle = .rounded
        let header = row([badge, label("Veil", size: 24, weight: .semibold), pill, NSView(), toggle])
        addFullWidth(header, to: stack)

        appPicker.setAccessibilityIdentifier("applicationPicker")
        appPicker.widthAnchor.constraint(equalToConstant: 245).isActive = true
        appPicker.cell?.lineBreakMode = .byTruncatingTail
        refreshApps()
        minimumField.integerValue = minimumLength
        minimumField.alignment = .right
        minimumField.delegate = self
        minimumField.target = self; minimumField.action = #selector(minimumChanged)
        minimumField.setAccessibilityIdentifier("minimumMatchLength")
        minimumField.widthAnchor.constraint(equalToConstant: 54).isActive = true
        minimumStepper.minValue = 1; minimumStepper.maxValue = 1024; minimumStepper.increment = 1
        minimumStepper.integerValue = minimumLength
        minimumStepper.target = self; minimumStepper.action = #selector(stepMinimum)
        minimumStepper.setAccessibilityIdentifier("minimumMatchStepper")
        let scopeGroup = column()
        scopeGroup.addArrangedSubview(label("Scope & Sensitivity", size: 14, weight: .semibold))
        addFullWidth(row([label("Applications"), NSView(), appPicker]), to: scopeGroup)
        let range = label("1–1024 characters", size: 11, color: .secondaryLabelColor)
        addFullWidth(row([label("Minimum match length"), NSView(), range, minimumField, minimumStepper]), to: scopeGroup)
        let scopeNote = label("Only the active window is scanned. Shorter lengths can match more text.", size: 11, color: .secondaryLabelColor)
        scopeGroup.addArrangedSubview(scopeNote)
        addFullWidth(card(scopeGroup), to: stack)

        let secretGroup = column()
        let secretHeading = column(spacing: 3)
        secretHeading.addArrangedSubview(label("Secrets", size: 14, weight: .semibold))
        secretHeading.addArrangedSubview(label("label=secret · in-memory only", size: 11, color: .secondaryLabelColor))
        let demo = NSButton(title: "Load demo", target: self, action: #selector(loadDemo))
        demo.toolTip = "Load a synthetic key and select TextEdit"
        addFullWidth(row([secretHeading, NSView(), demo]), to: secretGroup)
        secrets.isRichText = false; secrets.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        secrets.isAutomaticQuoteSubstitutionEnabled = false
        secrets.isAutomaticDashSubstitutionEnabled = false
        secrets.isAutomaticSpellingCorrectionEnabled = false
        secrets.setAccessibilityIdentifier("secretConfiguration")
        secrets.textContainerInset = NSSize(width: 8, height: 8)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.borderType = .noBorder; scroll.documentView = secrets
        scroll.wantsLayer = true; scroll.layer?.cornerRadius = 6; scroll.layer?.masksToBounds = true
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor; scroll.layer?.borderWidth = 1
        secrets.frame = scroll.contentView.bounds
        secrets.autoresizingMask = [.width]; secrets.isVerticallyResizable = true
        secrets.textContainer?.widthTracksTextView = true
        scroll.heightAnchor.constraint(equalToConstant: 132).isActive = true
        addFullWidth(scroll, to: secretGroup)
        addFullWidth(card(secretGroup), to: stack)

        let footer = column(spacing: 6)
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.setAccessibilityIdentifier("monitorStatus")
        status.maximumNumberOfLines = 3
        addFullWidth(status, to: footer)
        permission.image = NSImage(systemSymbolName: "exclamationmark.shield.fill", accessibilityDescription: nil)
        permission.imagePosition = .imageLeading
        permission.contentTintColor = .systemOrange
        let check = NSImageView()
        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        check.contentTintColor = .systemGreen
        permissionGranted.orientation = .horizontal; permissionGranted.alignment = .centerY; permissionGranted.spacing = 5
        permissionGranted.addArrangedSubview(check)
        permissionGranted.addArrangedSubview(label("Accessibility granted", size: 11, weight: .medium))
        footer.addArrangedSubview(row([permission, permissionGranted]))
        let limitation = NSTextField(wrappingLabelWithString: "Best-effort masking: text can appear before masks, and window-only captures may omit them. Test with synthetic data first.")
        limitation.font = .systemFont(ofSize: 11); limitation.textColor = .secondaryLabelColor
        addFullWidth(limitation, to: footer)
        addFullWidth(footer, to: stack)
        updateMonitor(.paused)
        refreshPermission()
    }

    private func label(_ title: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let text = NSTextField(labelWithString: title)
        text.font = .systemFont(ofSize: size, weight: weight)
        text.textColor = color
        return text
    }

    private func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal; stack.alignment = .centerY; stack.spacing = spacing
        return stack
    }

    private func column(spacing: CGFloat = 7) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        return stack
    }

    private func addFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func boxed(_ view: NSView, inset: NSEdgeInsets, radius: CGFloat) -> NSBox {
        let box = NSBox()
        box.boxType = .custom; box.titlePosition = .noTitle
        box.cornerRadius = radius; box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = NSColor.labelColor.withAlphaComponent(0.035)
        box.contentViewMargins = .zero
        let content = box.contentView!
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset.left),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset.right),
            view.topAnchor.constraint(equalTo: content.topAnchor, constant: inset.top),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -inset.bottom)
        ])
        return box
    }

    private func card(_ view: NSView) -> NSBox {
        boxed(view, inset: NSEdgeInsets(top: 11, left: 13, bottom: 11, right: 13), radius: 10)
    }

    private func refreshPermission() {
        let trusted = AXIsProcessTrusted()
        permission.isHidden = trusted
        permissionGranted.isHidden = !trusted
        toggle.bezelColor = !enabled && trusted ? .controlAccentColor : nil
    }

    private func updateMonitor(_ state: MonitorState, masks: Int = 0) {
        if currentState != state {
            currentState = state
            let caption: String
            let color: NSColor
            switch state {
            case .paused: caption = "Paused"; color = .tertiaryLabelColor
            case .waiting: caption = "Waiting"; color = .systemOrange
            case .active: caption = "Active"; color = .systemGreen
            }
            monitorState.stringValue = caption
            stateDot.layer?.backgroundColor = color.cgColor
            toggle.title = state == .paused ? "Start masking" : "Pause masking"
            statusItem.button?.image = NSImage(systemSymbolName: state == .paused ? "eye.slash" : "eye.slash.fill",
                                               accessibilityDescription: "Veil — \(caption)")
            refreshPermission()
        }
        if maskCount != masks {
            maskCount = masks
            statusItem.button?.title = masks > 0 ? String(masks) : ""
        }
    }

    @objc private func showSettings() { overlay.hide(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func applicationDidBecomeActive(_ notification: Notification) {
        if window != nil { refreshPermission() }
    }
    @objc private func refreshApps() {
        appChoices = AppCatalog.choices(including: scope.bundleIDs)
        rebuildPicker()
    }
    private func rebuildPicker() {
        let menu = NSMenu(); menu.autoenablesItems = false
        let names = appChoices.filter { scope.bundleIDs.contains($0.bundleID) }.map(\.name)
        let summary = scope.allApps ? "All apps — active window" : names.isEmpty ? "Choose apps…" : names.joined(separator: ", ")
        menu.addItem(withTitle: summary, action: nil, keyEquivalent: "")
        let all = menu.addItem(withTitle: "All apps — active window", action: #selector(selectAllApps), keyEquivalent: "")
        all.target = self; all.state = scope.allApps ? .on : .off
        menu.addItem(.separator())
        for choice in appChoices {
            let item = menu.addItem(withTitle: choice.name, action: #selector(selectApp(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = choice.bundleID
            item.toolTip = choice.bundleID
            item.state = !scope.allApps && scope.bundleIDs.contains(choice.bundleID) ? .on : .off
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Refresh app list", action: #selector(refreshApps), keyEquivalent: "").target = self
        appPicker.menu = menu
    }
    @objc private func selectAllApps() {
        scope.allApps.toggle()
        selectionChanged()
    }
    @objc private func selectApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if scope.allApps {
            scope.allApps = false
            scope.bundleIDs = [id]
            selectionChanged()
            return
        }
        scope.allApps = false
        if scope.bundleIDs.contains(id) { scope.bundleIDs.remove(id) } else { scope.bundleIDs.insert(id) }
        selectionChanged()
    }
    private func selectionChanged() {
        resetScan()
        UserDefaults.standard.set(scope.allApps, forKey: "allApps")
        UserDefaults.standard.set(scope.bundleIDs.sorted(), forKey: "selectedApps")
        rebuildPicker()
        status.stringValue = "Application selection updated. Only the active window of a selected app is scanned."
        if enabled { tick() }
    }
    @objc private func stepMinimum() {
        minimumField.integerValue = minimumStepper.integerValue
        minimumChanged()
    }
    @objc private func minimumChanged() {
        do {
            guard let value = Int(minimumField.stringValue), (1...1024).contains(value) else {
                throw ConfigurationError("Enter a whole-number match length from 1 to 1024.")
            }
            guard value != minimumLength else { return }
            let updated = enabled ? try Matcher(secrets: configuredSecrets, threshold: value) : nil
            minimumLength = value; minimumStepper.integerValue = value
            UserDefaults.standard.set(value, forKey: "minimumLength")
            if let updated { generation += 1; overlay.hide(); matcher = updated; tick() }
            status.stringValue = "Minimum match length: \(value) consecutive characters."
        } catch {
            minimumField.integerValue = minimumLength; minimumStepper.integerValue = minimumLength
            status.stringValue = error.localizedDescription
        }
    }
    func controlTextDidEndEditing(_ notification: Notification) {
        if notification.object as? NSTextField === minimumField { minimumChanged() }
    }
    @objc private func loadDemo() {
        pause()
        scope = AppScope(allApps: false, bundleIDs: ["com.apple.TextEdit"])
        selectionChanged()
        minimumField.integerValue = 6; minimumChanged()
        secrets.string = "Synthetic key A=N8v2K6p4R9t3W5x7"
        status.stringValue = "Demo loaded. Start masking, then focus TextEdit with the synthetic key visible."
    }
    @objc private func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        status.stringValue = "Enable Veil in System Settings → Privacy & Security → Accessibility. Then start masking."
    }
    @objc private func pause() {
        enabled = false
        resetScan()
        if let activity = monitoringActivity { ProcessInfo.processInfo.endActivity(activity); monitoringActivity = nil }
        updateMonitor(.paused)
        status.stringValue = "Paused. Masks removed."
    }
    @objc private func startOrPause() {
        if enabled { pause(); return }
        do {
            let parsed = try secrets.string.split(whereSeparator: \.isNewline).map { line -> Secret in
                guard let separator = line.firstIndex(of: "=") else { throw ConfigurationError("Use label=secret on each line.") }
                return Secret(label: String(line[..<separator]).trimmingCharacters(in: .whitespaces), value: String(line[line.index(after: separator)...]))
            }
            guard !parsed.isEmpty else { throw ConfigurationError("Add at least one secret or load the synthetic demo.") }
            guard scope.allApps || !scope.bundleIDs.isEmpty else { throw ConfigurationError("Select at least one application, or choose All apps.") }
            guard let value = Int(minimumField.stringValue), (1...1024).contains(value) else { throw ConfigurationError("Enter a whole-number match length from 1 to 1024.") }
            let compiled = try Matcher(secrets: parsed, threshold: value)
            guard AXIsProcessTrusted() else {
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unavailable"
                status.stringValue = "Accessibility access is required. Use the access button, enable Veil, then retry. Front app: \(front)."
                return
            }
            minimumLength = value; minimumStepper.integerValue = value
            UserDefaults.standard.set(value, forKey: "minimumLength")
            matcher = compiled; configuredSecrets = parsed; generation += 1; enabled = true
            monitoringActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Track visual secret masks while another app is active")
            updateMonitor(.waiting)
            status.stringValue = "Ready. Focus any selected app. Secret edits apply after pausing and restarting."
            tick()
        } catch { status.stringValue = error.localizedDescription }
    }
    @objc private func activeAppChanged() {
        resetScan()
        tick()
    }
    @objc private func activeAppDeactivated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              observer?.pid == app.processIdentifier else { return }
        resetScan()
    }
    private func resetScan() {
        generation += 1
        pendingRescan = false
        overlay.hide()
        if enabled { updateMonitor(.waiting) }
        observer?.stop()
        observer = nil
    }
    private func scanIsCurrent(_ epoch: Int, pid: pid_t) -> Bool {
        enabled && generation == epoch && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }
    private func tick() {
        guard enabled else { return }
        guard AXIsProcessTrusted() else { pause(); status.stringValue = "Accessibility access was revoked. Monitoring paused."; return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              scope.allows(app.bundleIdentifier, excluding: Bundle.main.bundleIdentifier ?? "labs.lowercase.veil"), let matcher else {
            if observer != nil { resetScan() }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unavailable"
            let description = "Waiting for a selected app’s active window. Front app: \(front). Secret edits apply after pausing and restarting."
            if status.stringValue != description { status.stringValue = description }
            return
        }
        let pid = app.processIdentifier
        if observer?.pid != pid {
            resetScan()
            let observer = AccessibilityObserver(pid: pid) { [weak self] in self?.tick() }
            self.observer = observer
            observer.start()
        }
        guard !busy else { pendingRescan = true; return }
        busy = true
        let epoch = generation
        worker.async {
            let result = AccessibilityScanner.scan(pid: pid, matcher: matcher) { rectangles in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.scanIsCurrent(epoch, pid: pid) else { return }
                    self.overlay.showAdditional(rectangles)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                defer {
                    if self.pendingRescan {
                        self.pendingRescan = false
                        self.tick()
                    }
                }
                guard self.scanIsCurrent(epoch, pid: pid) else { return }
                self.overlay.show(result.rectangles)
                self.observer?.updateTargets(window: result.window, focus: result.focusedElement)
                let coverage = result.limited || result.unsupported > 0 ? "Incomplete coverage" : "AX scan completed"
                let matches = result.labels.isEmpty ? "No matches" : "Matched labels: " + result.labels.sorted().joined(separator: ", ")
                let description = result.message ?? "\(matches). \(result.rectangles.count) masks; \(result.broadMasks) whole-element fallbacks. \(coverage); \(result.inspected) text elements checked, \(result.unsupported) unsupported."
                if self.status.stringValue != description { self.status.stringValue = description }
                self.updateMonitor(result.window == nil ? .waiting : .active, masks: result.rectangles.count)
            }
        }
    }
    func applicationWillTerminate(_ notification: Notification) { pause(); timer?.invalidate() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
