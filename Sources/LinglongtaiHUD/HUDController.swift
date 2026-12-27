import AppKit
import Combine
import LinglongtaiShared
import SwiftUI

@MainActor
final class HUDController: NSObject {
    let store = TaskStore.shared
    private let surface = IslandSurface()
    private var panel: HUDPanel!
    private var hostingView: NSHostingView<HUDRootView>!
    private var cancellables = Set<AnyCancellable>()
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var frameTimer: Timer?
    private var currentFrameInterval: TimeInterval = 0
    private var reduceMotionEnabled = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var lastFrameTime = ProcessInfo.processInfo.systemUptime
    private var lastHeartbeatTime = -Double.infinity
    private var hiding = false
    private var detailsOpenedFromMenu = false
    private var contextMenuMonitor: Any?
    private var approvalKeyMonitor: Any?
    private var approvalOpenedAt = -Double.infinity
    private var approvalHotKey: GlobalHotKey?
    private var autoOpenedRequestID: UUID?
    // Decision keys are ignored briefly after the review opens, so a keystroke
    // meant for another app can't approve a request the user hasn't read yet.
    private static let approvalArmDelay = 0.6
    private static let activeFrameInterval: TimeInterval = 1.0 / 120
    private static let idleFrameInterval: TimeInterval = 1.0 / 20

    override init() {
        super.init()
        configurePanel()
        configureContextMenu()
        configureApprovalShortcuts()
        observeState()
        setFrameTimer(interval: Self.activeFrameInterval)
    }

    private func setFrameTimer(interval: TimeInterval) {
        guard abs(currentFrameInterval - interval) > 0.001 || frameTimer == nil else { return }
        frameTimer?.invalidate()
        currentFrameInterval = interval
        lastFrameTime = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if interval >= Self.idleFrameInterval {
            timer.tolerance = 0.01
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    func show() {
        hiding = false
        detailsOpenedFromMenu = false
        store.resetInteraction()
        positionOnNotchedScreen()
        surface.setTarget(store.presentation)
        setFrameTimer(interval: Self.activeFrameInterval)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        syncApprovalAvailability()
    }

    func toggle() {
        if panel.isVisible && !hiding {
            hiding = true
            store.resetInteraction()
            surface.setTarget(.collapsed)
            setFrameTimer(interval: Self.activeFrameInterval)
            syncApprovalAvailability()
        } else {
            show()
        }
    }

    func showDetails() {
        if !panel.isVisible || hiding { show() }
        detailsOpenedFromMenu = true
        store.showTaskDetails()
        setFrameTimer(interval: Self.activeFrameInterval)
        panel.makeKeyAndOrderFront(nil)
    }

    private func configurePanel() {
        panel = HUDPanel(
            contentRect: NSRect(origin: .zero, size: IslandLayout.canvasSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = L("Agent 灵动岛 · 任务")
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true

        hostingView = NSHostingView(rootView: HUDRootView(store: store, surface: surface))
        // A fixed transparent canvas prevents AppKit intrinsic sizing from
        // fighting SwiftUI. Only the black contour and its clip animate.
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: IslandLayout.canvasSize)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.positionOnNotchedScreen() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastFrameTime = ProcessInfo.processInfo.systemUptime
                self.store.resetInteraction()
                self.positionOnNotchedScreen()
            }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.resetInteraction() }
        }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reduceMotionEnabled = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
        }
    }

    private func observeState() {
        store.$autoPopOnEvent.removeDuplicates().sink { [weak self] enabled in
            guard let self else { return }
            ApprovalRelay.updateHUDHeartbeat(canPresent: enabled && self.panel.isVisible && !self.hiding)
        }.store(in: &cancellables)
        store.$presentation.removeDuplicates()
            .sink { [weak self] presentation in
                guard let self, !self.hiding else { return }
                self.surface.setTarget(presentation)
                self.setFrameTimer(interval: Self.activeFrameInterval)
            }
            .store(in: &cancellables)
        store.$notchOffset.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.positionOnNotchedScreen()
                self?.setFrameTimer(interval: Self.activeFrameInterval)
            }
            .store(in: &cancellables)
        store.$notchWidthAdjustment.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.positionOnNotchedScreen()
                self?.setFrameTimer(interval: Self.activeFrameInterval)
            }
            .store(in: &cancellables)
        store.$activityWidth.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.positionOnNotchedScreen()
                self?.setFrameTimer(interval: Self.activeFrameInterval)
            }
            .store(in: &cancellables)
        store.$mediumWingWidth.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.positionOnNotchedScreen()
                self?.setFrameTimer(interval: Self.activeFrameInterval)
            }
            .store(in: &cancellables)
        store.$approvalReviewExpanded.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.positionOnNotchedScreen()
                self?.setFrameTimer(interval: Self.activeFrameInterval)
            }
            .store(in: &cancellables)
    }

    private func configureContextMenu() {
        // A local monitor covers SwiftUI buttons and blank areas alike, without
        // placing a transparent view over (and stealing) normal left clicks.
        contextMenuMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self, event.window === self.panel,
                  event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  self.store.presentation == .heavy, self.surface.frame.heavyOpacity >= 0.95 else { return event }
            let location = event.locationInWindow
            let point = CGPoint(x: location.x, y: self.panel.frame.height - location.y)
            guard self.surface.contains(point), self.store.beginContextMenu() else { return event }
            self.detailsOpenedFromMenu = false
            defer {
                let mouse = NSEvent.mouseLocation
                let point = CGPoint(x: mouse.x - self.panel.frame.minX, y: self.panel.frame.maxY - mouse.y)
                self.store.endContextMenu(pointerInside: self.surface.contains(point))
            }
            let menu = NSMenu(title: L("灵动岛"))
            let usage = NSMenuItem(title: L("AI 用量复盘…"), action: #selector(self.openUsageDashboard), keyEquivalent: "")
            usage.target = self
            menu.addItem(usage)
            let settings = NSMenuItem(title: L("设置…"), action: #selector(self.openSettings), keyEquivalent: "")
            settings.target = self
            menu.addItem(settings)
            menu.addItem(.separator())
            let quit = NSMenuItem(title: L("退出灵动岛"), action: #selector(self.exitIsland), keyEquivalent: "")
            quit.target = self
            menu.addItem(quit)
            NSMenu.popUpContextMenu(menu, with: event, for: self.hostingView)
            return nil
        }
    }

    private func configureApprovalShortcuts() {
        approvalHotKey = GlobalHotKey { [weak self] in
            guard let self, self.panel.isVisible, !self.hiding else { return }
            self.store.reviewPendingApproval()
        }
        // Re-arm on every reveal, including a card brought back from the
        // minimized notch, so a keystroke never decides an unseen request.
        store.$reviewingApproval.map { $0?.id }.removeDuplicates()
            .combineLatest(store.$approvalMinimized.removeDuplicates())
            .sink { [weak self] id, minimized in
                guard let self, id != nil, !minimized else { return }
                self.approvalOpenedAt = ProcessInfo.processInfo.systemUptime
                self.panel.makeKey()
            }
            .store(in: &cancellables)
        store.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.autoOpenApprovalIfNeeded() }
            .store(in: &cancellables)
        approvalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.store.reviewingApproval != nil else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard let action = ApprovalShortcut.action(
                keyCode: event.keyCode, command: flags.contains(.command), option: flags.contains(.option),
                control: flags.contains(.control), shift: flags.contains(.shift), isRepeat: event.isARepeat
            ) else { return event }
            let armed = ProcessInfo.processInfo.systemUptime - self.approvalOpenedAt >= Self.approvalArmDelay
            if action != .close && !armed { return nil }
            self.store.handleApprovalShortcut(action)
            return nil
        }
    }

    // Opt-in: opens the review for each new request exactly once, so Esc is respected.
    private func autoOpenApprovalIfNeeded() {
        guard store.autoOpenApproval, panel.isVisible, !hiding, store.reviewingApproval == nil,
              !store.contextMenuIsOpen, let task = store.approvalTask, let id = task.approvalRequestID,
              id != autoOpenedRequestID else { return }
        autoOpenedRequestID = id
        store.reviewPendingApproval()
    }

    private func syncApprovalHotKey() {
        let wanted = panel.isVisible && !hiding && store.approvalTask != nil
        if wanted { approvalHotKey?.register() } else { approvalHotKey?.unregister() }
    }

    @objc private func openUsageDashboard() { IslandAppActions.showUsageDashboard() }
    @objc private func openSettings() { IslandAppActions.showSettings() }
    @objc private func exitIsland() { IslandAppActions.quit() }

    private func positionOnNotchedScreen() {
        // A change of frontmost app must NOT move the island to another display.
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
                ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let layout = IslandLayout(
            screen: screen,
            heightAdjustment: store.notchOffset,
            widthAdjustment: store.notchWidthAdjustment,
            activityWidth: store.activityWidth,
            mediumWingWidth: store.mediumWingWidth,
            approvalExpanded: store.approvalReviewExpanded
        )
        let left = screen.auxiliaryTopLeftArea ?? .zero
        let right = screen.auxiliaryTopRightArea ?? .zero
        let center = layout.hasPhysicalNotch ? (left.maxX + right.minX) / 2 : screen.frame.midX
        let size = IslandLayout.canvasSize
        panel.setFrame(NSRect(x: center - size.width / 2, y: screen.frame.maxY - size.height,
                              width: size.width, height: size.height), display: true)
        surface.configure(layout, presentation: hiding ? .collapsed : store.presentation)
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let delta = min(0.05, now - lastFrameTime)
        lastFrameTime = now
        if now - lastHeartbeatTime >= 0.8 {
            syncApprovalAvailability()
            lastHeartbeatTime = now
        }
        guard panel.isVisible else {
            setFrameTimer(interval: Self.idleFrameInterval)
            return
        }

        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x - panel.frame.minX, y: panel.frame.maxY - mouse.y)
        let inside = surface.contains(point)
        // The rest of the fixed canvas is transparent AND click-through.
        let shouldIgnoreMouse = (!inside && !store.contextMenuIsOpen) || hiding
        if panel.ignoresMouseEvents != shouldIgnoreMouse {
            panel.ignoresMouseEvents = shouldIgnoreMouse
        }
        // Keyboard/menu opening must survive while the pointer is still at the
        // menu bar. Once it enters the island, normal hover/leave takes over.
        if store.presentation != .heavy || inside { detailsOpenedFromMenu = false }
        if !hiding && !detailsOpenedFromMenu { store.samplePointer(inside: inside, at: now) }
        if !surface.isSettled {
            surface.advance(by: delta, reduceMotion: reduceMotionEnabled)
        }

        if hiding && surface.isSettled {
            panel.orderOut(nil)
            hiding = false
        }

        // Run at full 120 Hz during spring motion or active notch hover; step
        // down to 20 Hz once settled so idle CPU stays near zero.
        let needsHighRate = !surface.isSettled || hiding || inside || store.presentation == .approval
        setFrameTimer(interval: needsHighRate ? Self.activeFrameInterval : Self.idleFrameInterval)
    }

    private func syncApprovalAvailability() {
        ApprovalRelay.updateHUDHeartbeat(canPresent: panel.isVisible && !hiding && store.autoPopOnEvent)
        syncApprovalHotKey()
        autoOpenApprovalIfNeeded()
    }

    deinit {
        frameTimer?.invalidate()
        if let contextMenuMonitor { NSEvent.removeMonitor(contextMenuMonitor) }
        if let approvalKeyMonitor { NSEvent.removeMonitor(approvalKeyMonitor) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
    }
}

@MainActor
enum IslandAppActions {
    private static var settingsWindow: NSWindow?
    private static var usageWindow: NSWindow?

    /// Our own window, not SwiftUI's `showSettingsWindow:` hook: that private action
    /// silently did nothing for this menu-bar-only app (seen on the English build).
    static func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 660),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = L("Agent 灵动岛设置")
            window.contentView = NSHostingView(rootView: AppSettingsView(store: TaskStore.shared))
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    static func showUsageDashboard() {
        if usageWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = L("Agent 灵动岛 · AI 用量复盘")
            window.titlebarAppearsTransparent = true
            window.backgroundColor = NSColor(red: 0.055, green: 0.058, blue: 0.066, alpha: 1)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: UsageDashboardView(store: UsageDashboardStore.shared))
            window.isReleasedWhenClosed = false
            window.center()
            usageWindow = window
        }
        UsageDashboardStore.shared.refreshNow()
        NSApp.activate(ignoringOtherApps: true)
        usageWindow?.makeKeyAndOrderFront(nil)
    }

    /// Brings an existing Usage Dashboard or Settings window forward if one is
    /// already open (or minimized in the Dock). Returns false when only the HUD
    /// notch panel is present so Dock-icon clicks can expand the notch instead.
    @discardableResult
    static func bringVisibleWindowToFront() -> Bool {
        for candidate in [usageWindow, settingsWindow].compactMap({ $0 }) {
            if candidate.isMiniaturized {
                NSApp.activate(ignoringOtherApps: true)
                candidate.deminiaturize(nil)
                candidate.makeKeyAndOrderFront(nil)
                return true
            }
            if candidate.isVisible {
                NSApp.activate(ignoringOtherApps: true)
                candidate.makeKeyAndOrderFront(nil)
                return true
            }
        }
        return false
    }

    static func quit() { NSApp.terminate(nil) }
}

@MainActor
private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hudController: HUDController?
    private var statusItem: NSStatusItem?
    private var onboarding: AlphaOnboardingController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchArgs = ProcessInfo.processInfo.arguments
        let isHeadlessRun = launchArgs.contains("--self-test") || launchArgs.contains("--qa-snapshot-dir")
        NSApp.setActivationPolicy(isHeadlessRun ? .accessory : .regular)
        if launchArgs.contains("--self-test") {
            TaskStoreAcceptance.run()
            NSApp.terminate(nil)
            return
        }
        if let snapIndex = launchArgs.firstIndex(of: "--qa-snapshot-dir"),
           launchArgs.indices.contains(snapIndex + 1) {
            let outDir = URL(fileURLWithPath: launchArgs[snapIndex + 1], isDirectory: true)
            QASnapshotRenderer.captureAll(to: outDir)
            return
        }
        hudController = HUDController()
        hudController?.show()
        configureStatusItem()
        _ = UsageDashboardStore.shared
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--open-usage-dashboard") {
            IslandAppActions.showUsageDashboard()
        }
        if !args.contains("--qa-empty") && !args.contains("--qa-demo") && !args.contains("--data-dir") {
            let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/linglongtaictl")
            Task {
                let failure = await Task.detached(priority: .utility) { () -> String? in
                    do {
                        try AlphaIntegrationSetup.upgradeExisting(home: FileManager.default.homeDirectoryForCurrentUser, bundled: bundled)
                        return nil
                    } catch { return error.localizedDescription }
                }.value
                if let failure { TaskStore.shared.notice = LF("接入升级未完成：%@ 请打开接入与验证。", failure) }
            }
            onboarding = AlphaOnboardingController(store: TaskStore.shared)
            if !UserDefaults.standard.bool(forKey: "alpha.hasSeenSetup") {
                onboarding?.show()
                UserDefaults.standard.set(true, forKey: "alpha.hasSeenSetup")
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if IslandAppActions.bringVisibleWindowToFront() {
            return false
        }
        // Exclude HUDPanel and NSStatusBarWindow (both live at statusBar level
        // and cannot become main); only count real standard windows such as onboarding.
        let hasOtherVisibleWindow = sender.windows.contains { window in
            !(window is HUDPanel) && window.isVisible && window.level == .normal && window.canBecomeMain
        }
        if hasOtherVisibleWindow {
            return true
        }
        IslandAppActions.showUsageDashboard()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let usage = NSMenuItem(title: L("AI 用量复盘…"), action: #selector(showUsageDashboard), keyEquivalent: "")
        usage.target = self
        menu.addItem(usage)
        let details = NSMenuItem(title: L("查看任务"), action: #selector(showTasks), keyEquivalent: "")
        details.target = self
        menu.addItem(details)
        let settings = NSMenuItem(title: L("Agent 灵动岛设置…"), action: #selector(showSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: L("显示 / 隐藏 Agent 灵动岛"), action: #selector(toggleHUD), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        return menu
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let appIcon = NSApp.applicationIconImage?.copy() as? NSImage {
            // The AppIcon has a transparent safety margin around the mark;
            // 24pt gives it the same visual weight as neighboring menu-bar apps.
            appIcon.size = NSSize(width: 24, height: 24)
            appIcon.isTemplate = false
            appIcon.accessibilityDescription = L("Agent 灵动岛")
            item.button?.image = appIcon
        } else {
            item.button?.image = NSImage(systemSymbolName: "circle.dashed", accessibilityDescription: L("Agent 灵动岛"))
        }
        item.button?.toolTip = L("Agent 灵动岛 · 你的 Agent 管家")

        let menu = NSMenu()
        let setup = NSMenuItem(title: L("接入与验证…"), action: #selector(showIntegrationSetup), keyEquivalent: "")
        setup.target = self
        menu.addItem(setup)
        let details = NSMenuItem(title: L("查看任务"), action: #selector(showTasks), keyEquivalent: "")
        details.target = self
        menu.addItem(details)
        let usage = NSMenuItem(title: L("AI 用量复盘…"), action: #selector(showUsageDashboard), keyEquivalent: "u")
        usage.target = self
        menu.addItem(usage)
        let toggle = NSMenuItem(title: L("显示 / 隐藏 Agent 灵动岛"), action: #selector(toggleHUD), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        let settings = NSMenuItem(title: L("Agent 灵动岛设置…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出 Agent 灵动岛"), action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        item.menu = menu
        statusItem = item
    }

    @objc private func toggleHUD() {
        hudController?.toggle()
    }

    @objc private func showTasks() {
        hudController?.showDetails()
    }

    @objc private func showUsageDashboard() {
        IslandAppActions.showUsageDashboard()
    }

    @objc private func showSettings() {
        IslandAppActions.showSettings()
    }

    @objc private func showIntegrationSetup() {
        if onboarding == nil { onboarding = AlphaOnboardingController(store: TaskStore.shared) }
        onboarding?.show()
    }

    @objc private func quitApp() {
        IslandAppActions.quit()
    }
}
