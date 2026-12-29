import AppKit
import Combine
import SwiftUI
import UserNotifications
import OSLog
import Sparkle
import GhosttyKit

class AppDelegate: NSObject,
                    ObservableObject,
                    NSApplicationDelegate,
                    UNUserNotificationCenterDelegate,
                    GhosttyAppDelegate {
    // The application logger. We should probably move this at some point to a dedicated
    // class/struct but for now it lives here! 🤷‍♂️
    static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: String(describing: AppDelegate.self)
    )

    /// Various menu items so that we can programmatically sync the keyboard shortcut with the Ghostty config
    @IBOutlet private var menuAbout: NSMenuItem?
    @IBOutlet private var menuServices: NSMenu?
    @IBOutlet private var menuCheckForUpdates: NSMenuItem?
    @IBOutlet private var menuOpenConfig: NSMenuItem?
    /// "Keyboard Shortcuts…", directly under the settings item. Same place as
    /// the Windows host puts it, so the two describe one product.
    @IBOutlet private var menuKeybinds: NSMenuItem?
    @IBOutlet private var menuReloadConfig: NSMenuItem?
    @IBOutlet private var menuSecureInput: NSMenuItem?
    @IBOutlet private var menuQuit: NSMenuItem?

    @IBOutlet private var menuNewWindow: NSMenuItem?
    @IBOutlet private var menuNewTab: NSMenuItem?
    @IBOutlet private var menuSplitRight: NSMenuItem?
    @IBOutlet private var menuSplitLeft: NSMenuItem?
    @IBOutlet private var menuSplitDown: NSMenuItem?
    @IBOutlet private var menuSplitUp: NSMenuItem?
    @IBOutlet private var menuCloseSplit: NSMenuItem?
    @IBOutlet private var menuClose: NSMenuItem?
    @IBOutlet private var menuCloseTab: NSMenuItem?
    @IBOutlet private var menuCloseWindow: NSMenuItem?
    @IBOutlet private var menuCloseAllWindows: NSMenuItem?

    @IBOutlet private var menuUndo: NSMenuItem?
    @IBOutlet private var menuRedo: NSMenuItem?
    @IBOutlet private var menuCopy: NSMenuItem?
    @IBOutlet private var menuPaste: NSMenuItem?
    @IBOutlet private var menuPasteSelection: NSMenuItem?
    @IBOutlet private var menuSelectAll: NSMenuItem?
    @IBOutlet private var menuFindParent: NSMenuItem?
    @IBOutlet private var menuFind: NSMenuItem?
    @IBOutlet private var menuSelectionForFind: NSMenuItem?
    @IBOutlet private var menuScrollToSelection: NSMenuItem?
    @IBOutlet private var menuFindNext: NSMenuItem?
    @IBOutlet private var menuFindPrevious: NSMenuItem?
    @IBOutlet private var menuHideFindBar: NSMenuItem?

    @IBOutlet private var menuToggleVisibility: NSMenuItem?
    @IBOutlet private var menuToggleFullScreen: NSMenuItem?
    @IBOutlet private var menuBringAllToFront: NSMenuItem?
    @IBOutlet private var menuZoomSplit: NSMenuItem?
    @IBOutlet private var menuPreviousSplit: NSMenuItem?
    @IBOutlet private var menuNextSplit: NSMenuItem?
    @IBOutlet private var menuSelectSplitAbove: NSMenuItem?
    @IBOutlet private var menuSelectSplitBelow: NSMenuItem?
    @IBOutlet private var menuSelectSplitLeft: NSMenuItem?
    @IBOutlet private var menuSelectSplitRight: NSMenuItem?
    @IBOutlet private var menuReturnToDefaultSize: NSMenuItem?
    @IBOutlet private var menuFloatOnTop: NSMenuItem?
    @IBOutlet private var menuUseAsDefault: NSMenuItem?
    @IBOutlet private var menuSetAsDefaultTerminal: NSMenuItem?

    @IBOutlet private var menuIncreaseFontSize: NSMenuItem?
    @IBOutlet private var menuDecreaseFontSize: NSMenuItem?
    @IBOutlet private var menuResetFontSize: NSMenuItem?
    @IBOutlet private var menuChangeTitle: NSMenuItem?
    @IBOutlet private var menuChangeTabTitle: NSMenuItem?
    @IBOutlet private var menuReadonly: NSMenuItem?
    @IBOutlet private var menuQuickTerminal: NSMenuItem?
    @IBOutlet private var menuScreenshot: NSMenuItem?
    @IBOutlet private var menuTerminalInspector: NSMenuItem?
    @IBOutlet private var menuCommandPalette: NSMenuItem?

    @IBOutlet private var menuPoltergeistControlRoom: NSMenuItem?
    @IBOutlet private var menuPoltergeistSupervisor: NSMenuItem?
    @IBOutlet private var menuPoltergeistWatch: NSMenuItem?
    @IBOutlet private var menuPoltergeistShield: NSMenuItem?
    @IBOutlet private var menuPoltergeistAuthorise: NSMenuItem?
    @IBOutlet private var menuPoltergeistPersona: NSMenuItem?
    @IBOutlet private var menuPoltergeistDirectMentions: NSMenuItem?
    @IBOutlet private var menuLanguage: NSMenuItem?
    @IBOutlet private var menuPlugins: NSMenuItem?
    @IBOutlet private var menuReopenTab: NSMenuItem?

    @IBOutlet private var menuEqualizeSplits: NSMenuItem?
    /// The Stack submenu's items with their binding actions, once made
    /// (`stackMenuItems`).
    private var stackMenu: [(String, NSMenuItem)]?
    @IBOutlet private var menuMoveSplitDividerUp: NSMenuItem?
    @IBOutlet private var menuMoveSplitDividerDown: NSMenuItem?
    @IBOutlet private var menuMoveSplitDividerLeft: NSMenuItem?
    @IBOutlet private var menuMoveSplitDividerRight: NSMenuItem?

    /// The dock menu
    private var dockMenu: NSMenu = NSMenu()

    /// This is only true before application has become active.
    private var applicationHasBecomeActive: Bool = false

    /// This is set in applicationDidFinishLaunching with the system uptime so we can determine the
    /// seconds since the process was launched.
    private var applicationLaunchTime: TimeInterval = 0

    /// AppKit treats positional command-line arguments as documents to open. This
    /// filter consumes the corresponding open-file events for arguments following
    /// `-e`. It is initialized lazily because most launches never open a file.
    private lazy var commandLineOpenFileFilter = CommandLineOpenFileFilter(
        arguments: CommandLine.arguments,
        workingDirectory: FileManager.default.currentDirectoryPath,
        fileExists: { FileManager.default.fileExists(atPath: $0) }
    )

    /// This is the current configuration from the Ghostty configuration that we need.
    private var derivedConfig: DerivedConfig = DerivedConfig()

    /// The ghostty global state. Only one per process.
    let ghostty: Ghostty.App

    /// The global undo manager for app-level state such as window restoration.
    lazy var undoManager = ExpiringUndoManager()

    /// Listens for the control room's snapshot: the Dock badge is its
    /// "N waiting for you".
    private var waitingBadge: AnyCancellable?
    /// What the Dock's badge was last set to (task 1873).
    private var dockBadge = ControlRoomRules.DockBadge()

    /// The current state of the quick terminal.
    private var quickTerminalControllerState: QuickTerminalState = .uninitialized

    /// Whether the quick terminal has already been initialized.
    var quickControllerInitialized: Bool {
        if case .initialized = quickTerminalControllerState {
            return true
        }
        return false
    }

    /// Our quick terminal. This starts out uninitialized and only initializes if used.
    var quickController: QuickTerminalController {
        switch quickTerminalControllerState {
        case .initialized(let controller):
            return controller

        case .pendingRestore(let state):
            let controller = QuickTerminalController(
                ghostty,
                position: derivedConfig.quickTerminalPosition,
                baseConfig: state.baseConfig,
                restorationState: state
            )
            quickTerminalControllerState = .initialized(controller)
            return controller

        case .uninitialized:
            let controller = QuickTerminalController(
                ghostty,
                position: derivedConfig.quickTerminalPosition,
                restorationState: nil
            )
            quickTerminalControllerState = .initialized(controller)
            return controller
        }
    }

    /// Manages updates
    let updateController = UpdateController()
    var updateViewModel: UpdateViewModel {
        updateController.viewModel
    }

    /// The elapsed time since the process was started
    var timeSinceLaunch: TimeInterval {
        return ProcessInfo.processInfo.systemUptime - applicationLaunchTime
    }

    /// Tracks the windows that we hid for toggleVisibility.
    private(set) var hiddenState: ToggleVisibilityState?

    /// The observer for the app appearance.
    private var appearanceObserver: NSKeyValueObservation?

    /// Signals
    private var signals: [DispatchSourceSignal] = []

    private let appIconUpdater = AppIconUpdater()

    @MainActor private lazy var menuShortcutManager = Ghostty.MenuShortcutManager()

    /// Fills in the Plugins submenu, and rebuilds it each time it opens.
    @MainActor private lazy var pluginMenu = PluginMenu()

    /// Fills in the menu bar's `Role` submenu, and rebuilds it each time the
    /// Agents menu opens -- the terminal it is about changes underneath it.
    @MainActor private lazy var personaMenuBar = PersonaMenuBar()

    override init() {
#if DEBUG
        ghostty = Ghostty.App(configPath: ProcessInfo.processInfo.environment["GHOSTTY_CONFIG_PATH"])
#else
        ghostty = Ghostty.App()
#endif
        super.init()

        ghostty.delegate = self
        MainActor.assumeIsolated { ghostty.registerManagedTabHost() }
    }

    // MARK: - NSApplicationDelegate

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if
            let suite = UserDefaults.ghosttySuite,
            let clear = ProcessInfo.processInfo.environment["GHOSTTY_CLEAR_USER_DEFAULTS"],
            (clear as NSString).boolValue {
            UserDefaults.ghostty.removePersistentDomain(forName: suite)
        }
        #endif
        UserDefaults.ghostty.register(defaults: [
            // Disable the automatic full screen menu item because we handle
            // it manually.
            "NSFullScreenMenuItemEverywhere": false,

            // On macOS 26 RC1, the autofill heuristic controller causes unusable levels
            // of slowdowns and CPU usage in the terminal window under certain [unknown]
            // conditions. We don't know exactly why/how. This disables the full heuristic
            // controller.
            //
            // Practically, this means things like SMS autofill don't work, but that is
            // a desirable behavior to NOT have happen for a terminal, so this is a win.
            // Manual autofill via the `Edit => AutoFill` menu item still work as expected.
            "NSAutoFillHeuristicControllerEnabled": false,
        ])
    }

    /// Fill in the Language submenu.
    ///
    /// Built here rather than in the xib because the entries come from
    /// `AppLanguage.allCases`: adding a language should mean adding one enum
    /// case, not editing a nib by hand and hoping the two stay in step.
    private func setupLanguageMenu() {
        guard let item = menuLanguage else { return }

        let submenu = NSMenu(title: item.title)
        let effective = AppLanguage.effective
        for language in AppLanguage.allCases {
            let entry = NSMenuItem(
                title: language.displayName,
                action: #selector(selectLanguage(_:)),
                keyEquivalent: "")
            entry.target = self
            entry.representedObject = language.rawValue
            entry.state = (language == effective) ? .on : .off
            submenu.addItem(entry)
        }
        item.submenu = submenu
    }

    /// Open the most recently closed terminal again, where it was.
    ///
    /// Walks back through this run's closures and then keeps going into the
    /// previous session, which is what somebody pressing this repeatedly
    /// means -- and what every browser has taught them to expect.
    @IBAction func reopenClosedTab(_ sender: Any?) {
        guard let entry = ClosedTabs.shared.take() else { return }

        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = entry.directory
        config.context = GHOSTTY_SURFACE_CONTEXT_TAB

        // Onto the focused window when there is one, and into a new window
        // when there is not -- which is the case right after a restart,
        // when this is most likely to be reached for.
        let controller = NSApp.keyWindow?.windowController as? BaseTerminalController
        NotificationCenter.default.post(
            name: Ghostty.Notification.ghosttyNewTab,
            object: controller?.focusedSurface,
            userInfo: [Ghostty.Notification.NewSurfaceConfigKey: config])
    }

    @IBAction func selectLanguage(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let raw = item.representedObject as? String,
              let language = AppLanguage(rawValue: raw) else { return }

        // Already chosen: say nothing rather than offer a restart that would
        // change nothing.
        guard AppLanguage.select(language) else { return }
        setupLanguageMenu()

        let alert = NSAlert()
        alert.messageText = String(
            localized: "Restart Polter?",
            comment: "Language change restart prompt title")
        alert.informativeText = String(
            localized: "The language changes after Polter restarts.",
            comment: "Language change restart prompt body")
        alert.addButton(withTitle: String(
            localized: "Restart Now", comment: "Language change: restart"))
        alert.addButton(withTitle: String(
            localized: "Later", comment: "Language change: postpone"))
        alert.alertStyle = .informational

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        relaunch()
    }

    /// The copy waiting to open once this one has exited, while a quit that
    /// could still be called off is in progress. See `PendingRelaunch`.
    private var pendingRelaunch: PendingRelaunch?

    /// Start a fresh copy and stand down, so the new process reads the
    /// language that was just written.
    ///
    /// The quit this asks for can be refused -- the "Quit Polter?" box has a
    /// Cancel -- and every refusal goes through `cancelTermination` /
    /// `cancelTerminationLater`, which stop the waiting copy
    /// (`tools/quitting-is-called-off-in-one-place.py` holds that).
    private func relaunch() {
        // One waiting copy at most. Only reachable if a refusal slipped past
        // the two functions above; without it, N refused restarts would
        // reopen the app N times on the next quit.
        pendingRelaunch?.abandon()
        do {
            pendingRelaunch = try PendingRelaunch.schedule(
                waitingFor: ProcessInfo.processInfo.processIdentifier,
                bundle: Bundle.main.bundlePath)
        } catch {
            AppDelegate.logger.warning("could not schedule relaunch: \(error)")
            return
        }

        NSApp.terminate(nil)
    }

    /// **The one way a quit is called off**, answering synchronously.
    ///
    /// A quit can be in progress with a relaunch waiting on it
    /// (`relaunch`), and calling the quit off has to call that off too --
    /// or it opens the app on whatever quit comes next (issue #12). So no
    /// refusal is written anywhere else; the gate
    /// `tools/quitting-is-called-off-in-one-place.py` fails if one is.
    private func cancelTermination() -> NSApplication.TerminateReply {
        abandonRelaunch()
        return .terminateCancel
    }

    /// The same, for a quit that was answered `.terminateLater` and is
    /// refused afterwards.
    private func cancelTerminationLater() async {
        abandonRelaunch()
        await NSApp.reply(toApplicationShouldTerminate: false)
    }

    private func abandonRelaunch() {
        guard let pending = pendingRelaunch else { return }
        pending.abandon()
        pendingRelaunch = nil
        AppDelegate.logger.info("quit called off; the relaunch waiting on it was stopped")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A window tab dragged onto a pane goes into it (TabIntoPane).
        TabIntoPaneFollower.shared.install()

        // The Dock icon says how many terminals are waiting for the person,
        // whenever the core says that changed. The label is set directly:
        // nothing here asks for permission to notify.
        waitingBadge = ControlRoomFeed.shared(ghostty).listen { [weak self] _ in
            self?.setDockBadge()
        }

        // The core is told what projects there are, and what it asks to
        // have done about them is done (`dev-docs/poltergeist/projects.md`).
        ProjectLinker.start(ghostty)

        // System settings overrides
        UserDefaults.ghostty.register(defaults: [
            // Disable this so that repeated key events make it through to our terminal views.
            "ApplePressAndHoldEnabled": false,
        ])

        // Store our start time
        applicationLaunchTime = ProcessInfo.processInfo.systemUptime

        // Old screenshots are the core's to clear now, by the person's
        // settings (`poltergeist-shots-keep-days` / `-max-mb`, task 1511):
        // its sweep asks this host where they are and deletes only the
        // names `ShotStore` gives them. A fixed week here as well would
        // overrule a setting of more.

        // File › Reopen Closed Tab is hidden, with its ⇧⌘T (task 1708);
        // `ReopenTabEntry.offered` is the switch.
        if let file = menuReopenTab?.menu {
            ReopenTabEntry.apply(to: file, action: #selector(reopenClosedTab(_:)))
        }

        // The Language submenu is built from AppLanguage rather than the nib.
        setupLanguageMenu()

        // The Plugins submenu is filled in from what is installed on disk.
        if let item = menuPlugins { pluginMenu.attach(to: item) }

        // The same `Role` submenu the two right-click menus carry, built by
        // the same `PersonaMenu` -- and rebuilt when the Agents menu opens,
        // because which terminal it is about is decided then, not now.
        if let item = menuPoltergeistPersona { personaMenuBar.attach(to: item) }

        // The supervisor's direct-mentions switch, from the same
        // `MentionMenu` the two right-click menus call. Filled by the same
        // delegate as `Role`: that object is the Agents menu's delegate, and
        // a menu has only one.
        if let item = menuPoltergeistDirectMentions { personaMenuBar.attachMentions(to: item) }

        // Check if secure input was enabled when we last quit.
        if UserDefaults.ghostty.bool(forKey: "SecureInput") != SecureInput.shared.enabled {
            toggleSecureInput(self)
        }

        // Initial config loading
        ghosttyConfigDidChange(config: ghostty.config)

        // Start our update checker.
        updateController.startUpdater()

        // Register our service provider. This must happen after everything is initialized.
        NSApp.servicesProvider = ServiceProvider()

        // This registers the Ghostty => Services menu to exist.
        NSApp.servicesMenu = menuServices

        // Setup a local event monitor for app-level keyboard shortcuts. See
        // localEventHandler for more info why.
        _ = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown],
            handler: localEventHandler)

        // Notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(quickTerminalDidChangeVisibility),
            name: .quickTerminalDidChangeVisibility,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyConfigDidChange(_:)),
            name: .ghosttyConfigDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardSelectionDidChange(_:)),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyBellDidRing(_:)),
            name: .ghosttyBellDidRing,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(terminalWindowHasBell(_:)),
            name: .terminalWindowBellDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyNewWindow(_:)),
            name: Ghostty.Notification.ghosttyNewWindow,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyNewTab(_:)),
            name: Ghostty.Notification.ghosttyNewTab,
            object: nil)

        // Configure user notifications
        let actions = [
            UNNotificationAction(identifier: Ghostty.userNotificationActionShow, title: "Show")
        ]

        let center = UNUserNotificationCenter.current()

        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Ghostty.userNotificationCategory,
                actions: actions,
                intentIdentifiers: [],
                options: [.customDismissAction]
            )
        ])
        center.delegate = self

        // Observe our appearance so we can report the correct value to libghostty.
        self.appearanceObserver = NSApplication.shared.observe(
            \.effectiveAppearance,
             options: [.new, .initial]
        ) { _, change in
            guard let appearance = change.newValue else { return }
            guard let app = self.ghostty.app else { return }
            let scheme: ghostty_color_scheme_e
            if appearance.isDark {
                scheme = GHOSTTY_COLOR_SCHEME_DARK
            } else {
                scheme = GHOSTTY_COLOR_SCHEME_LIGHT
            }

            ghostty_app_set_color_scheme(app, scheme)
        }

        // Setup our menu
        setupMenuImages()

        // Setup signal handlers
        setupSignals()

        switch Ghostty.launchSource {
        case .app:
            // Don't have to do anything.
            break

        case .zig_run, .cli:
            // Part of launch services (clicking an app, using `open`, etc.) activates
            // the application and brings it to the front. When using the CLI we don't
            // get this behavior, so we have to do it manually.

            // This never gets called until we click the dock icon. This forces it
            // activate immediately.
            applicationDidBecomeActive(.init(name: NSApplication.didBecomeActiveNotification))

            // We run in the background, this forces us to the front.
            DispatchQueue.main.async {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                NSApp.unhide(nil)
                NSApp.arrangeInFront(nil)
            }
        }
    }

    func applicationDidHide(_ notification: Notification) {
        // Keep track of our hidden state to restore properly
        self.hiddenState = .init()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // If we're back manually then clear the hidden state because macOS handles it.
        self.hiddenState = nil

        // First launch stuff
        if !applicationHasBecomeActive {
            applicationHasBecomeActive = true

            // Let's launch our first window. We only do this if we have no other windows. It
            // is possible to have other windows in a few scenarios:
            //   - if we're opening a URL since `application(_:openFile:)` is called before this.
            //   - if we're restoring from persisted state
            // What was restored, read before anything is opened here
            // (task 1581). A restored control room has set `shared` by now.
            let atLaunch = ControlRoomRules.atLaunch(
                enabled: ghostty.config.polterControlRoomAtLaunch,
                restoredTerminals: TerminalController.all.count,
                roomRestored: ControlRoomController.shared != nil,
                initialWindow: derivedConfig.initialWindow)
            var opened: NSWindow?
            if TerminalController.all.isEmpty && derivedConfig.initialWindow {
                undoManager.disableUndoRegistration()
                opened = TerminalController.newWindow(ghostty).window
                undoManager.enableUndoRegistration()
            }
            // On the next turn, once the window just made or the ones
            // restored are on screen to be tabbed into.
            let front = opened ?? TerminalController.preferredParent?.window
            Self.logger.info("control room at launch: \(String(describing: atLaunch), privacy: .public)")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                ControlRoomController.atLaunch(self.ghostty, atLaunch, front: front)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return derivedConfig.shouldQuitAfterLastWindowClosed
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let windows = NSApplication.shared.windows
        if windows.isEmpty { return .terminateNow }

        // If we've already accepted to install an update, then we don't need to
        // confirm quit. The user is already expecting the update to happen.
        if updateController.shouldTerminateWithoutWarning {
            return .terminateNow
        }

        // If the user is shutting down, restarting, or logging out, we don't confirm quit.
        why: if let event = NSAppleEventManager.shared().currentAppleEvent {
            // If all Ghostty windows are in the background (i.e. you Cmd-Q from the Cmd-Tab
            // view), then this is null. I don't know why (pun intended) but we have to
            // guard against it.
            guard let keyword = AEKeyword("why?") else { break why }

            if let why = event.attributeDescriptor(forKeyword: keyword) {
                switch why.typeCodeValue {
                case kAEShutDown, kAERestart, kAEReallyLogOut:
                    return .terminateNow

                default:
                    break
                }
            }
        }

        // Unsaved changes in the settings window are asked about before the
        // terminals are: they are lost on quit whatever the terminals say,
        // and "no running process" must not wave them through (#896 D3).
        // After the shutdown check above, so a shutdown is never held up.
        if !SettingsWindowController.shared.mayQuit() { return cancelTermination() }

        // **The working-directories page's unsaved text is asked before a
        // quit goes on** (task 3492): a quit destroys its one live page like
        // any other close. The page's guard is the same one a tab, group,
        // page or window close uses; `.terminateLater` because the question
        // is a sheet. `stay` answers Cancel (or a save that is not ready)
        // with a refusal; `leave` carries the quit the rest of the way.
        //
        // After the shutdown/update/settings exits above, so a shutdown is
        // never held up, and before the terminals' question, so a draft is
        // not lost behind a running-process prompt.
        if let control = ControlRoomController.shared {
            control.model.leaveWorkdirs(
                then: { [weak self] in
                    DispatchQueue.main.async { self?.continueQuitAfterDraft() }
                },
                stay: { [weak self] in
                    Task { await self?.cancelTerminationLater() }
                })
            return .terminateLater
        }

        // If our app says we don't need to confirm, we can exit now.
        if !ghostty.needsConfirmQuit { return .terminateNow }

        return terminate()
    }

    /// The rest of `applicationShouldTerminate` once the working-directories
    /// page has let go (or there was nothing to ask). **`terminate()` may
    /// reply itself** when it returns `.terminateLater`; only the other
    /// answers are replied to here.
    private func continueQuitAfterDraft() {
        if !ghostty.needsConfirmQuit {
            Task { await NSApp.reply(toApplicationShouldTerminate: true) }
            return
        }
        switch terminate() {
        case .terminateNow:
            Task { await NSApp.reply(toApplicationShouldTerminate: true) }
        case .terminateLater:
            break
        case .terminateCancel:
            Task { await cancelTerminationLater() }
        @unknown default:
            Task { await cancelTerminationLater() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { ghostty.unregisterManagedTabHost() }

        // Whether the windows come back, for reading the project lines
        // that follow (task 1801).
        ProjectTrace.quitting()

        // A terminal the control room has borrowed goes back to its tab.
        ControlRoomController.shared?.applicationWillTerminate()

        // Written here, before AppKit closes the windows (it does, after
        // this, restoring them or not -- task 1801), so a bound tab's last
        // change does not depend on the order the windows close in.
        TerminalController.saveBoundProjectsBeforeQuit()

        // Each terminal writes down its last screenful and scrollback
        // (task 2086). Closing it would have, and quitting closes nothing:
        // the app is not freed, and AppKit's closing of the windows comes
        // after this with the process already on its way out. Waits a
        // second at most.
        if let app = ghostty.app {
            ghostty_app_quitting(app)
        }

        // We have no notifications we want to persist after death,
        // so remove them all now. In the future we may want to be
        // more selective and only remove surface-targeted notifications.
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    /// This is called when the application is already open and someone double-clicks the icon
    /// or clicks the dock icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // If we have visible windows then we allow macOS to do its default behavior
        // of focusing one of them.
        guard !flag else { return true }

        // If we have any windows in our terminal manager we don't do anything.
        // This is possible with flag set to false if there a race where the
        // window is still initializing and is not visible but the user clicked
        // the dock icon.
        guard TerminalController.all.isEmpty else { return true }

        // If the application isn't active yet then we don't want to process
        // this because we're not ready. This happens sometimes in Xcode runs
        // but I haven't seen it happen in releases. I'm unsure why.
        guard applicationHasBecomeActive else { return true }

        // No visible windows, open a new one.
        _ = TerminalController.newWindow(ghostty)
        return false
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        // `-e` makes existing path arguments part of the child command, but
        // AppKit also reports those paths as documents to open. Only consume
        // matching command arguments so unrelated Finder or Dock requests work.
        if commandLineOpenFileFilter.shouldIgnore(filename) {
            Self.logger.debug("ignoring command argument open-file event path=\(filename, privacy: .public)")
            return true
        }

        // Ghostty will validate as well but we can avoid creating an entirely new
        // surface by doing our own validation here. We can also show a useful error
        // this way.

        var isDirectory = ObjCBool(true)
        guard FileManager.default.fileExists(atPath: filename, isDirectory: &isDirectory) else { return false }

        // Set to true if confirmation is required before starting up the
        // new terminal.
        var requiresConfirm: Bool = false

        // Initialize the surface config which will be used to create the tab or window for the opened file.
        var config = Ghostty.SurfaceConfiguration()

        if isDirectory.boolValue {
            // When opening a directory, check the configuration to decide
            // whether to open in a new tab or new window.
            config.workingDirectory = filename
        } else {
            // Unconditionally require confirmation in the file execution case.
            // In the future I have ideas about making this more fine-grained if
            // we can not inherit of unsandboxed state. For now, we need to confirm
            // because there is a sandbox escape possible if a sandboxed application
            // somehow is tricked into `open`-ing a non-sandboxed application.
            requiresConfirm = true

            // When opening a file, we want to execute the file. To do this, we
            // don't override the command directly, because it won't load the
            // profile/rc files for the shell, which is super important on macOS
            // due to things like Homebrew. Instead, we set the command to
            // `<filename>; exit` which is what Terminal and iTerm2 do.
            config.initialInput = "\(Ghostty.Shell.quote(filename)); exit\n"

            // For commands executed directly, we want to ensure we wait after exit
            // because in most cases scripts don't block on exit and we don't want
            // the window to just flash closed once complete.
            config.waitAfterCommand = true

            // Set the parent directory to our working directory so that relative
            // paths in scripts work.
            config.workingDirectory = (filename as NSString).deletingLastPathComponent
        }

        if requiresConfirm {
            // Confirmation required. We use an app-wide NSAlert for now. In the future we
            // may want to show this as a sheet on the focused window (especially if we're
            // opening a tab). I'm not sure.
            let alert = NSAlert()
            alert.messageText = String(localized: "Allow Polter to execute \"\(filename)\"?", comment: "应用级提醒框／Dock 菜单")
            alert.addButton(withTitle: String(localized: "Allow", comment: "应用级提醒框／Dock 菜单"))
            alert.addButton(withTitle: String(localized: "Cancel", comment: "应用级提醒框／Dock 菜单"))
            alert.alertStyle = .warning
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                break

            default:
                return false
            }
        }

        switch ghostty.config.macosDockDropBehavior {
        case .new_tab:
            _ = TerminalController.newTab(
                ghostty,
                from: TerminalController.preferredParent?.window,
                withBaseConfig: config
            )
        case .new_window: _ = TerminalController.newWindow(ghostty, withBaseConfig: config)
        }

        return true
    }

    /// Setup signal handlers
    private func setupSignals() {
        // Register a signal handler for config reloading. It appears that all
        // of this is required. I've commented each line because its a bit unclear.
        // Warning: signal handlers don't work when run via Xcode. They have to be
        // run on a real app bundle.

        // We need to ignore signals we register with makeSignalSource or they
        // don't seem to handle.
        signal(SIGUSR2, SIG_IGN)

        // Make the signal source and register our event handle. We keep a weak
        // ref to ourself so we don't create a retain cycle.
        let sigusr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        sigusr2.setEventHandler { [weak self] in
            guard let self else { return }
            Ghostty.logger.info("reloading configuration in response to SIGUSR2")
            self.ghostty.reloadConfig()
        }

        // The signal source starts unactivated, so we have to resume it once
        // we setup the event handler.
        sigusr2.resume()

        // We need to keep a strong reference to it so it isn't disabled.
        signals.append(sigusr2)
    }

    // MARK: Notifications and Events

    /// This handles events from the NSEvent.addLocalEventMonitor. We use this so we can get
    /// events without any terminal windows open.
    private func localEventHandler(_ event: NSEvent) -> NSEvent? {
        return switch event.type {
        case .keyDown:
            localEventKeyDown(event)

        default:
            event
        }
    }

    private func localEventKeyDown(_ event: NSEvent) -> NSEvent? {
        // If the tab overview is visible and escape is pressed, close it.
        // This can't POSSIBLY be right and is probably a FirstResponder problem
        // that we should handle elsewhere in our program. But this works and it
        // is guarded by the tab overview currently showing.
        if event.keyCode == 0x35, // Escape key
           let window = NSApp.keyWindow,
           let tabGroup = window.tabGroup,
           tabGroup.isOverviewVisible {
            window.toggleTabOverview(nil)
            return nil
        }

        // If we have a main window then we don't process any of the keys
        // because we let it capture and propagate.
        guard NSApp.mainWindow == nil else { return event }

        // If this event as-is would result in a key binding then we send it.
        if let app = ghostty.app, let config = ghostty.config.config {
            var ghosttyEvent = event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)
            let match = (event.characters ?? "").withCString { ptr in
                ghosttyEvent.text = ptr
                if !ghostty_config_key_is_binding(config, ghosttyEvent) {
                    return false
                }

                return ghostty_app_key(app, ghosttyEvent)
            }

            // If the key was handled by Ghostty we stop the event chain. If
            // the key wasn't handled then we let it fall through and continue
            // processing. This is important because some bindings may have no
            // affect at this scope.
            if match {
                return nil
            }
        }

        // If this event would be handled by our menu then we do nothing.
        if let mainMenu = NSApp.mainMenu,
           mainMenu.performKeyEquivalent(with: event) {
            return nil
        }

        // If we reach this point then we try to process the key event
        // through the Ghostty key mechanism.

        // Ghostty must be loaded
        guard let ghostty = self.ghostty.app else { return event }

        // Build our event input and call ghostty
        if ghostty_app_key(ghostty, event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)) {
            // The key was used so we want to stop it from going to our Mac app
            Ghostty.logger.debug("local key event handled event=\(event, privacy: .public)")
            return nil
        }

        return event
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        syncFloatOnTopMenu(notification.object as? NSWindow)
    }

    @objc private func quickTerminalDidChangeVisibility(_ notification: Notification) {
        guard let quickController = notification.object as? QuickTerminalController else { return }
        self.menuQuickTerminal?.state = if quickController.visible { .on } else { .off }
    }

    @objc private func ghosttyConfigDidChange(_ notification: Notification) {
        // We only care if the configuration is a global configuration, not a surface one.
        guard notification.object == nil else { return }

        // Get our managed configuration object out
        guard let config = notification.userInfo?[
            Notification.Name.GhosttyConfigChangeKey
        ] as? Ghostty.Config else { return }

        ghosttyConfigDidChange(config: config)
    }

    @MainActor @objc private func keyboardSelectionDidChange(_ notification: Notification) {
        syncMenuShortcuts(ghostty.config)
        TerminalController.all.forEach { $0.relabelTabs() }
    }

    @objc private func ghosttyBellDidRing(_ notification: Notification) {
        if ghostty.config.bellFeatures.contains(.system) {
            NSSound.beep()
        }

        if ghostty.config.bellFeatures.contains(.audio) {
            if let configPath = ghostty.config.bellAudioPath,
               let sound = NSSound(contentsOfFile: configPath.path, byReference: false) {
                sound.volume = ghostty.config.bellAudioVolume
                sound.play()
            }
        }

        if ghostty.config.bellFeatures.contains(.attention) {
            // Bounce the dock icon if we're not focused.
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    @objc private func terminalWindowHasBell(_ notification: Notification) {
        guard notification.object is BaseTerminalController else { return }
        syncDockBadge()
    }

    private func requestBadgeAuthorizationAndSet(_ center: UNUserNotificationCenter) {
        center.requestAuthorization(options: [.badge]) { granted, error in
            if let error = error {
                Self.logger.warning("Error requesting badge authorization: \(error, privacy: .public)")
                return
            }

            // Permission granted, set the badge
            if granted {
                DispatchQueue.main.async {
                    self.setDockBadge()
                }
            }
        }
    }

    private func syncDockBadge() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized:
                // If we're authorized and allow badges, then set the badge.
                if settings.badgeSetting == .enabled {
                    DispatchQueue.main.async {
                        self.setDockBadge()
                    }
                } else if settings.badgeSetting == .notSupported {
                    // If badge setting is not supported, we may be in a sandbox that doesn't allow it.
                    // We can still attempt to set the badge and hope for the best, but we should also
                    // request authorization just in case it is a permissions issue.
                    self.requestBadgeAuthorizationAndSet(center)
                }

            case .notDetermined:
                // Not determined yet, request authorization for badge
                self.requestBadgeAuthorizationAndSet(center)

            case .denied, .provisional, .ephemeral:
                // In these known non-authorized states, do not attempt to set the badge.
                break

            @unknown default:
                // Handle future unknown states by doing nothing.
                break
            }
        }
    }

    @objc private func ghosttyNewWindow(_ notification: Notification) {
        let configAny = notification.userInfo?[Ghostty.Notification.NewSurfaceConfigKey]
        let config = configAny as? Ghostty.SurfaceConfiguration
        _ = TerminalController.newWindow(ghostty, withBaseConfig: config)
    }

    @objc private func ghosttyNewTab(_ notification: Notification) {
        let configAny = notification.userInfo?[Ghostty.Notification.NewSurfaceConfigKey]
        let config = configAny as? Ghostty.SurfaceConfiguration

        // Where it goes is `ControlRoomRules.newTab`; what is gathered here
        // is only what that asks about.
        let surfaceView = notification.object as? Ghostty.SurfaceView
        let home = surfaceView?.homeWindow
        let controlRoom = ControlRoomController.shared
        let beside = controlRoom?.terminalTabBeside
        let frontmost = TerminalController.preferredParent?.window
        // Who wants it (task 1823): the core's -- an agent's, or its own --
        // opens in the background; the person's comes forward.
        let byCore = notification.userInfo?[Ghostty.Notification.NewTabByCoreKey] as? Bool ?? false
        let plan = ControlRoomRules.newTab(
            asker: surfaceView.map { (lent: ControlRoomLender.shared.isLent($0), hasHome: home != nil) },
            byPerson: !byCore,
            controlRoomInFront: controlRoom?.window?.isKeyWindow ?? false,
            tabsBesideControlRoom: beside != nil,
            anyTerminalWindow: frontmost != nil)

        func window(_ which: ControlRoomRules.NewTab.Home) -> NSWindow? {
            switch which {
            case .askers: return home
            case .controlRooms: return beside
            case .frontmost: return frontmost
            }
        }

        let parent: NSWindow?
        let inFront: Bool
        switch plan {
        case .refused:
            return
        case .ownWindow:
            _ = TerminalController.newWindow(ghostty, withBaseConfig: config)
            return
        case let .inFront(of: which):
            parent = window(which)
            inFront = true
        case .behind(.controlRooms) where beside == nil:
            // The control room is the only window: the tab is the first
            // one beside it, and the control room stays in front.
            controlRoom?.newFirstTerminalTab(withBaseConfig: config, inFront: false)
            return
        case .inFront(of: .controlRooms) where beside == nil:
            controlRoom?.newFirstTerminalTab(withBaseConfig: config, inFront: true)
            return
        case let .behind(which):
            parent = window(which)
            inFront = false
        }
        guard let parent else { return }

        // We only want to listen to new tabs if the focused parent is
        // a regular terminal controller.
        guard parent.windowController is TerminalController else { return }

        // The core's tab does not pull the application in front of
        // whatever the person is using; theirs does.
        let activates = ControlRoomRules.newTabActivates(byPerson: !byCore)
        _ = TerminalController.newTab(
            ghostty, from: parent, withBaseConfig: config, inFront: inFront, activates: activates)
    }

    private func setDockBadge() {
        let bellCount = NSApp.windows
            .compactMap { $0.windowController as? BaseTerminalController }
            .reduce(0) { $0 + ($1.bell ? 1 : 0) }
        let wantsBadge = ghostty.config.bellFeatures.contains(.attention) && bellCount > 0
        let bells = wantsBadge ? (bellCount > 99 ? "99+" : String(bellCount)) : nil
        // "N waiting for you" comes first; the number is the core's.
        let label = ControlRoomRules.dockBadge(
            needsMe: ControlRoomFeed.shared(ghostty).latest?.needs_me, bells: bells)
        // Only when it changes, and without `display()`: the tile has no
        // view of its own to draw, and a badge shows when it is set.
        guard dockBadge.needsSetting(label) else { return }
        NSApp.dockTile.badgeLabel = label
        // WindowOpsTally is the main actor's; this method is not isolated.
        Task { @MainActor in WindowOpsTally.count(.badgeSets) }
    }

    private func ghosttyConfigDidChange(config: Ghostty.Config) {
        // Update the config we need to store
        self.derivedConfig = DerivedConfig(config)

        // Depending on the "window-save-state" setting we have to set the NSQuitAlwaysKeepsWindows
        // configuration. This is the only way to carefully control whether macOS invokes the
        // state restoration system.
        switch config.windowSaveState {
        case "never": UserDefaults.ghostty.setValue(false, forKey: "NSQuitAlwaysKeepsWindows")
        case "always": UserDefaults.ghostty.setValue(true, forKey: "NSQuitAlwaysKeepsWindows")
        case "default": fallthrough
        default: UserDefaults.ghostty.removeObject(forKey: "NSQuitAlwaysKeepsWindows")
        }

        // Sync our auto-update settings. If SUEnableAutomaticChecks (in our Info.plist) is
        // explicitly false (NO), auto-updates are disabled. Otherwise, we use the behavior
        // defined by our "auto-update" configuration (if set) or fall back to Sparkle
        // user-based defaults.
        if Bundle.main.infoDictionary?["SUEnableAutomaticChecks"] as? Bool == false {
            updateController.updater.automaticallyChecksForUpdates = false
            updateController.updater.automaticallyDownloadsUpdates = false
        } else if let autoUpdate = config.autoUpdate {
            updateController.updater.automaticallyChecksForUpdates =
                autoUpdate == .check || autoUpdate == .download
            updateController.updater.automaticallyDownloadsUpdates =
                autoUpdate == .download
            /*
             To test `auto-update` easily, uncomment the line below and
             delete `SUEnableAutomaticChecks` in Ghostty-Info.plist.

             Note: When `auto-update = download`, you may need to
             `Clean Build Folder` if a background install has already begun.
             */
            // updateController.updater.checkForUpdatesInBackground()
        }

        // Config could change keybindings, so update everything that depends on that
        DispatchQueue.main.async {
            self.syncMenuShortcuts(config)
        }
        TerminalController.all.forEach { $0.relabelTabs() }

        // Update our badge since config can change what we show.
        syncDockBadge()

        // Config could change window appearance. We wrap this in an async queue because when
        // this is called as part of application launch it can deadlock with an internal
        // AppKit mutex on the appearance.
        DispatchQueue.main.async { self.syncAppearance(config: config) }

        // Decide whether to hide/unhide app from dock and app switcher
        switch config.macosHidden {
        case .never:
            NSApp.setActivationPolicy(.regular)

        case .always:
            NSApp.setActivationPolicy(.accessory)
        }

        // Configuration errors are shown in the settings window, at
        // General › Advanced: opened there when it is closed, followed in
        // place when it is open (settings.md §7; the Windows host does the
        // same). The old errors window is no longer shown.
        //
        // In place when this is already the main thread, which is where the
        // config-change action arrives: queued, it would wait behind
        // whatever main-queue work is running -- a test that reloads and
        // then looks would never see it.
        let errorCount = config.errors.count
        let follow: @MainActor @Sendable () -> Void = {
            switch SettingsRules.onConfigChanged(
                errorCount: errorCount,
                windowOpen: SettingsWindowController.shared.isOpen) {
            case .open(let route): openSettings(route)
            case .refresh: SettingsWindowController.shared.configChanged()
            case .nothing: break
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(follow)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(follow) }
        }

        // The screenshot hotkey and its mouse gesture. Neither goes through
        // the event tap below -- that is the point of them: the tap costs
        // the Accessibility permission and these must not. Deferred for the
        // reason the appearance sync above is: this can run during launch,
        // and a failed registration puts up an alert.
        DispatchQueue.main.async { ScreenshotController.shared.configure(config) }

        // We need to handle our global event tap depending on if there are global
        // events that we care about in Ghostty.
        if ghostty_app_has_global_keybinds(ghostty.app!) {
            if timeSinceLaunch > 5 {
                // If the process has been running for awhile we enable right away
                // because no windows are likely to pop up.
                GlobalEventTap.shared.enable()
            } else {
                // If the process just started, we wait a couple seconds to allow
                // the initial windows and so on to load so our permissions dialog
                // doesn't get buried.
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) {
                    GlobalEventTap.shared.enable()
                }
            }
        } else {
            GlobalEventTap.shared.disable()
        }

        updateAppIcon(from: config)
    }

    /// Sync the appearance of our app with the theme specified in the config.
    private func syncAppearance(config: Ghostty.Config) {
        NSApplication.shared.appearance = .init(ghosttyConfig: config)
    }

    private func updateAppIcon(from config: Ghostty.Config) {
        Task.detached {
            await self.appIconUpdater.update(icon: AppIcon(config: config))
        }
    }

    // MARK: - Restorable State

    /// We support NSSecureCoding for restorable state. Required as of macOS Sonoma (14) but a good idea anyways.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }

    func application(_ app: NSApplication, willEncodeRestorableState coder: NSCoder) {
        guard ghostty.config.windowSaveState != "never" else { return }

        // Encode our quick terminal state if we have it.
        switch quickTerminalControllerState {
        case .initialized(let controller) where controller.restorable:
            let data = QuickTerminalRestorableState(from: controller)
            data.encode(with: coder)

        case .pendingRestore(let state):
            state.encode(with: coder)

        default:
            break
        }
    }

    func application(_ app: NSApplication, didDecodeRestorableState coder: NSCoder) {
        Self.logger.debug("application will restore window state")

        // Decode our quick terminal state.
        if ghostty.config.windowSaveState != "never",
            let state = QuickTerminalRestorableState(coder: coder) {
            quickTerminalControllerState = .pendingRestore(state)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive: UNNotificationResponse,
        withCompletionHandler: () -> Void
    ) {
        ghostty.handleUserNotification(response: didReceive)
        withCompletionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent: UNNotification,
        withCompletionHandler: (UNNotificationPresentationOptions) -> Void
    ) {
        let shouldPresent = ghostty.shouldPresentNotification(notification: willPresent)
        let options: UNNotificationPresentationOptions = shouldPresent ? [.banner, .sound] : []
        withCompletionHandler(options)
    }

    // MARK: - GhosttyAppDelegate

    func findSurface(forUUID uuid: UUID) -> Ghostty.SurfaceView? {
        for c in TerminalController.all {
            for view in c.surfaceTree where view.id == uuid {
                return view
            }
        }

        return nil
    }

    // MARK: - Global State

    func setSecureInput(_ mode: Ghostty.SetSecureInput) {
        let input = SecureInput.shared
        switch mode {
        case .on:
            input.global = true

        case .off:
            input.global = false

        case .toggle:
            input.global.toggle()
        }
        self.menuSecureInput?.state = if input.global { .on } else { .off }
        UserDefaults.ghostty.set(input.global, forKey: "SecureInput")
    }

    // MARK: - IB Actions

    /// Preferences… opens the settings window; the file itself is under
    /// General there (settings.md §3.2).
    @IBAction func openConfig(_ sender: Any?) {
        openSettings()
    }

    @IBAction func reloadConfig(_ sender: Any?) {
        ghostty.reloadConfig()
    }

    @IBAction func checkForUpdates(_ sender: Any?) {
        updateController.checkForUpdates()
        // UpdateSimulator.happyPath.simulate(with: updateViewModel)
    }

    @IBAction func newWindow(_ sender: Any?) {
        _ = TerminalController.newWindow(ghostty)
    }

    @IBAction func newTab(_ sender: Any?) {
        _ = TerminalController.newTab(
            ghostty,
            from: TerminalController.preferredParent?.window
        )
    }

    @IBAction func closeAllWindows(_ sender: Any?) {
        TerminalController.closeAllWindows()
    }

    /// "About Polter": the About group of the settings window's General
    /// section, as on Windows (settings.md §7) -- there is no About window
    /// of its own any more.
    @IBAction func showAbout(_ sender: Any?) {
        openSettings(.general(.about))
    }

    /// The keybind listing: the Keyboard Shortcuts group of the settings
    /// window's General section (settings.md §7).
    ///
    /// **The page reads the core's forward binding table**, not the reverse map
    /// the menu bar asks for its own accelerators -- which is why it can show
    /// shortcuts the menus cannot name. See `KeybindsModel`.
    @IBAction func showKeybinds(_ sender: Any?) {
        openSettings(.general(.keybinds))
    }

    @IBAction func showHelp(_ sender: Any) {
        // Polter's own docs. Upstream's describe a terminal that has no
        // supervisors, no groups and no plugins, which is most of what
        // somebody opening Help here is looking for.
        guard let url = URL(
            string: "https://github.com/Lugia123/polter/tree/main/docs/poltergeist"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    @IBAction func toggleSecureInput(_ sender: Any) {
        setSecureInput(.toggle)
    }

    @IBAction func toggleQuickTerminal(_ sender: Any) {
        quickController.toggle()
    }

    /// Go to the control room, opening it if it is closed. On the app
    /// delegate and not on a terminal controller because it needs no
    /// terminal: it has to work with no window open.
    @IBAction func poltergeistToggleControlRoom(_ sender: Any?) {
        ControlRoomController.show(ghostty)
    }

    @IBAction func takeScreenshot(_ sender: Any) {
        ScreenshotController.shared.trigger()
    }

    /// Toggles visibility of all Ghosty Terminal windows. When hidden, activates Ghostty as the frontmost application
    @IBAction func toggleVisibility(_ sender: Any) {
        // If we have focus, then we hide all windows.
        if NSApp.isActive {
            // Toggle visibility doesn't do anything if the focused window is native
            // fullscreen. This is only relevant if Ghostty is active.
            guard let keyWindow = NSApp.keyWindow,
                  !keyWindow.styleMask.contains(.fullScreen) else { return }

            NSApp.hide(nil)
            return
        }

        // If we're not active, we want to become active
        NSApp.activate(ignoringOtherApps: true)

        // Bring all windows to the front. Note: we don't use NSApp.unhide because
        // that will unhide ALL hidden windows. We want to only bring forward the
        // ones that we hid.
        hiddenState?.restore()
        hiddenState = nil
    }

    @IBAction func bringAllToFront(_ sender: Any) {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }

        NSApplication.shared.arrangeInFront(sender)
    }

    @IBAction func undo(_ sender: Any?) {
        undoManager.undo()
    }

    @IBAction func redo(_ sender: Any?) {
        undoManager.redo()
    }

    private struct DerivedConfig {
        let initialWindow: Bool
        let shouldQuitAfterLastWindowClosed: Bool
        let quickTerminalPosition: QuickTerminalPosition

        init() {
            self.initialWindow = true
            self.shouldQuitAfterLastWindowClosed = false
            self.quickTerminalPosition = .top
        }

        init(_ config: Ghostty.Config) {
            self.initialWindow = config.initialWindow
            self.shouldQuitAfterLastWindowClosed = config.shouldQuitAfterLastWindowClosed
            self.quickTerminalPosition = config.quickTerminalPosition
        }
    }

    struct ToggleVisibilityState {
        let hiddenWindows: [Weak<NSWindow>]
        let keyWindow: Weak<NSWindow>?

        fileprivate init() {
            // We need to know the key window so that we can bring focus back to the
            // right window if it was hidden.
            self.keyWindow = if let keyWindow = NSApp.keyWindow {
                .init(keyWindow)
            } else {
                nil
            }

            // We need to keep track of the windows that were visible because we only
            // want to bring back these windows if we remove the toggle.
            //
            // We also ignore fullscreen windows because they don't hide anyways.
            var visibleWindows = [Weak<NSWindow>]()
            NSApp.windows.filter {
                $0.isVisible &&
                !$0.styleMask.contains(.fullScreen)
            }.forEach { window in
                // We only keep track of selectedWindow if it's in a tabGroup,
                // so we can keep its selection state when restoring
                let windowToHide = window.tabGroup?.selectedWindow ?? window
                if !visibleWindows.contains(where: { $0.value === windowToHide }) {
                    visibleWindows.append(Weak(windowToHide))
                }
            }
            self.hiddenWindows = visibleWindows
        }

        func restore() {
            hiddenWindows.forEach { $0.value?.orderFrontRegardless() }
            keyWindow?.value?.makeKey()
        }
    }
}

// MARK: Menu

extension AppDelegate {
    /// This is called for the dock right-click menu.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        return dockMenu
    }

    private func reloadDockMenu() {
        let newWindow = NSMenuItem(title: String(localized: "New Window", comment: "应用级提醒框／Dock 菜单"), action: #selector(newWindow), keyEquivalent: "")
        let newTab = NSMenuItem(title: String(localized: "New Tab", comment: "应用级提醒框／Dock 菜单"), action: #selector(newTab), keyEquivalent: "")

        dockMenu.removeAllItems()
        dockMenu.addItem(newWindow)
        dockMenu.addItem(newTab)
    }

    /// Setup all the images for our menu items.
    private func setupMenuImages() {
        // Note: This COULD Be done all in the xib file, but I find it easier to
        // modify this stuff as code.
        self.menuAbout?.setImageIfDesired(systemSymbolName: "info.circle")
        self.menuCheckForUpdates?.setImageIfDesired(systemSymbolName: "square.and.arrow.down")
        self.menuOpenConfig?.setImageIfDesired(systemSymbolName: "gear")
        self.menuReloadConfig?.setImageIfDesired(systemSymbolName: "arrow.trianglehead.2.clockwise.rotate.90")
        self.menuSecureInput?.setImageIfDesired(systemSymbolName: "lock.display")
        self.menuNewWindow?.setImageIfDesired(systemSymbolName: "macwindow.badge.plus")
        self.menuNewTab?.setImageIfDesired(systemSymbolName: "macwindow")
        self.menuSplitRight?.setImageIfDesired(systemSymbolName: "rectangle.righthalf.inset.filled")
        self.menuSplitLeft?.setImageIfDesired(systemSymbolName: "rectangle.leadinghalf.inset.filled")
        self.menuSplitUp?.setImageIfDesired(systemSymbolName: "rectangle.tophalf.inset.filled")
        self.menuSplitDown?.setImageIfDesired(systemSymbolName: "rectangle.bottomhalf.inset.filled")
        self.menuCloseSplit?.setImageIfDesired(systemSymbolName: "xmark.rectangle")
        self.menuClose?.setImageIfDesired(systemSymbolName: "xmark")
        self.menuPasteSelection?.setImageIfDesired(systemSymbolName: "doc.on.clipboard.fill")
        self.menuIncreaseFontSize?.setImageIfDesired(systemSymbolName: "textformat.size.larger")
        self.menuResetFontSize?.setImageIfDesired(systemSymbolName: "textformat.size")
        self.menuDecreaseFontSize?.setImageIfDesired(systemSymbolName: "textformat.size.smaller")
        self.menuCommandPalette?.setImageIfDesired(systemSymbolName: "filemenu.and.selection")
        self.menuQuickTerminal?.setImageIfDesired(systemSymbolName: "apple.terminal")
        self.menuScreenshot?.setImageIfDesired(systemSymbolName: "camera.viewfinder")
        self.menuChangeTabTitle?.setImageIfDesired(systemSymbolName: "pencil.line")
        self.menuTerminalInspector?.setImageIfDesired(systemSymbolName: "scope")
        self.menuReadonly?.setImageIfDesired(systemSymbolName: "eye.fill")
        self.menuSetAsDefaultTerminal?.setImageIfDesired(systemSymbolName: "star.fill")
        self.menuToggleFullScreen?.setImageIfDesired(systemSymbolName: "square.arrowtriangle.4.outward")
        self.menuToggleVisibility?.setImageIfDesired(systemSymbolName: "eye")
        self.menuZoomSplit?.setImageIfDesired(systemSymbolName: "arrow.up.left.and.arrow.down.right")
        self.menuPreviousSplit?.setImageIfDesired(systemSymbolName: "chevron.backward.2")
        self.menuNextSplit?.setImageIfDesired(systemSymbolName: "chevron.forward.2")
        self.menuEqualizeSplits?.setImageIfDesired(systemSymbolName: "inset.filled.topleft.topright.bottomleft.bottomright.rectangle")
        self.menuSelectSplitLeft?.setImageIfDesired(systemSymbolName: "arrow.left")
        self.menuSelectSplitRight?.setImageIfDesired(systemSymbolName: "arrow.right")
        self.menuSelectSplitAbove?.setImageIfDesired(systemSymbolName: "arrow.up")
        self.menuSelectSplitBelow?.setImageIfDesired(systemSymbolName: "arrow.down")
        self.menuMoveSplitDividerUp?.setImageIfDesired(systemSymbolName: "arrow.up.to.line")
        self.menuMoveSplitDividerDown?.setImageIfDesired(systemSymbolName: "arrow.down.to.line")
        self.menuMoveSplitDividerLeft?.setImageIfDesired(systemSymbolName: "arrow.left.to.line")
        self.menuMoveSplitDividerRight?.setImageIfDesired(systemSymbolName: "arrow.right.to.line")
        self.menuFloatOnTop?.setImageIfDesired(systemSymbolName: "square.filled.on.square")
        self.menuFindParent?.setImageIfDesired(systemSymbolName: "text.page.badge.magnifyingglass")
    }

    /// Sync all of our menu item keyboard shortcuts with the Ghostty configuration.
    @MainActor private func syncMenuShortcuts(_ config: Ghostty.Config) {
        guard ghostty.readiness == .ready else { return }

        menuShortcutManager.reset()

        syncMenuShortcut(config, action: "check_for_updates", menuItem: self.menuCheckForUpdates)
        syncMenuShortcut(config, action: "open_config", menuItem: self.menuOpenConfig)
        syncMenuShortcut(config, action: "reload_config", menuItem: self.menuReloadConfig)
        syncMenuShortcut(config, action: "quit", menuItem: self.menuQuit)

        syncMenuShortcut(config, action: "new_window", menuItem: self.menuNewWindow)
        syncMenuShortcut(config, action: "new_tab", menuItem: self.menuNewTab)
        syncMenuShortcut(config, action: "close_surface", menuItem: self.menuClose)
        syncMenuShortcut(config, action: "close_tab", menuItem: self.menuCloseTab)
        syncMenuShortcut(config, action: "close_window", menuItem: self.menuCloseWindow)
        syncMenuShortcut(config, action: "close_all_windows", menuItem: self.menuCloseAllWindows)
        syncMenuShortcut(config, action: "new_split:right", menuItem: self.menuSplitRight)
        syncMenuShortcut(config, action: "new_split:left", menuItem: self.menuSplitLeft)
        syncMenuShortcut(config, action: "new_split:down", menuItem: self.menuSplitDown)
        syncMenuShortcut(config, action: "new_split:up", menuItem: self.menuSplitUp)

        syncMenuShortcut(config, action: "undo", menuItem: self.menuUndo)
        syncMenuShortcut(config, action: "redo", menuItem: self.menuRedo)
        syncMenuShortcut(config, action: "copy_to_clipboard", menuItem: self.menuCopy)
        syncMenuShortcut(config, action: "paste_from_clipboard", menuItem: self.menuPaste)
        syncMenuShortcut(config, action: "paste_from_selection", menuItem: self.menuPasteSelection)
        syncMenuShortcut(config, action: "select_all", menuItem: self.menuSelectAll)
        syncMenuShortcut(config, action: "start_search", menuItem: self.menuFind)
        syncMenuShortcut(config, action: "end_search", menuItem: self.menuHideFindBar)
        syncMenuShortcut(config, action: "search_selection", menuItem: self.menuSelectionForFind)
        syncMenuShortcut(config, action: "scroll_to_selection", menuItem: self.menuScrollToSelection)
        syncMenuShortcut(config, action: "navigate_search:next", menuItem: self.menuFindNext)
        syncMenuShortcut(config, action: "navigate_search:previous", menuItem: self.menuFindPrevious)

        syncMenuShortcut(config, action: "toggle_split_zoom", menuItem: self.menuZoomSplit)
        syncMenuShortcut(config, action: "goto_split:previous", menuItem: self.menuPreviousSplit)
        syncMenuShortcut(config, action: "goto_split:next", menuItem: self.menuNextSplit)
        syncMenuShortcut(config, action: "goto_split:up", menuItem: self.menuSelectSplitAbove)
        syncMenuShortcut(config, action: "goto_split:down", menuItem: self.menuSelectSplitBelow)
        syncMenuShortcut(config, action: "goto_split:left", menuItem: self.menuSelectSplitLeft)
        syncMenuShortcut(config, action: "goto_split:right", menuItem: self.menuSelectSplitRight)
        syncMenuShortcut(config, action: "resize_split:up,10", menuItem: self.menuMoveSplitDividerUp)
        syncMenuShortcut(config, action: "resize_split:down,10", menuItem: self.menuMoveSplitDividerDown)
        syncMenuShortcut(config, action: "resize_split:right,10", menuItem: self.menuMoveSplitDividerRight)
        syncMenuShortcut(config, action: "resize_split:left,10", menuItem: self.menuMoveSplitDividerLeft)
        syncMenuShortcut(config, action: "equalize_splits", menuItem: self.menuEqualizeSplits)
        for (action, item) in stackMenuItems() {
            syncMenuShortcut(config, action: action, menuItem: item)
        }
        syncMenuShortcut(config, action: "reset_window_size", menuItem: self.menuReturnToDefaultSize)

        syncMenuShortcut(config, action: "increase_font_size:1", menuItem: self.menuIncreaseFontSize)
        syncMenuShortcut(config, action: "decrease_font_size:1", menuItem: self.menuDecreaseFontSize)
        syncMenuShortcut(config, action: "reset_font_size", menuItem: self.menuResetFontSize)
        syncMenuShortcut(config, action: "prompt_surface_title", menuItem: self.menuChangeTitle)
        syncMenuShortcut(config, action: "prompt_tab_title", menuItem: self.menuChangeTabTitle)
        syncMenuShortcut(config, action: "toggle_quick_terminal", menuItem: self.menuQuickTerminal)
        syncMenuShortcut(config, action: "screenshot", menuItem: self.menuScreenshot)
        syncMenuShortcut(config, action: "toggle_visibility", menuItem: self.menuToggleVisibility)
        syncMenuShortcut(config, action: "toggle_window_float_on_top", menuItem: self.menuFloatOnTop)
        syncMenuShortcut(config, action: "inspector:toggle", menuItem: self.menuTerminalInspector)
        syncMenuShortcut(config, action: "toggle_command_palette", menuItem: self.menuCommandPalette)

        // Supervisor, watch and shield ship with `⌃⌘S`, `⌃⌘Y` and `⌃⌘B` --
        // the letters Windows has on Ctrl+Shift (task 1551; `Config.zig`
        // says why not `⌘⇧`). The control room and the authorise switch have
        // no default, so their rows show a shortcut only when somebody binds
        // one.
        syncMenuShortcut(config, action: "poltergeist_toggle_control_room", menuItem: self.menuPoltergeistControlRoom)
        syncMenuShortcut(config, action: "poltergeist_supervisor", menuItem: self.menuPoltergeistSupervisor)
        syncMenuShortcut(config, action: "poltergeist_toggle_watch", menuItem: self.menuPoltergeistWatch)
        syncMenuShortcut(config, action: "poltergeist_toggle_shielded", menuItem: self.menuPoltergeistShield)
        syncMenuShortcut(config, action: "poltergeist_toggle_authorise", menuItem: self.menuPoltergeistAuthorise)

        syncMenuShortcut(config, action: "toggle_secure_input", menuItem: self.menuSecureInput)

        // This menu item is NOT synced with the configuration because it disables macOS
        // global fullscreen keyboard shortcut. The shortcut in the Ghostty config will continue
        // to work but it won't be reflected in the menu item.
        //
        // syncMenuShortcut(config, action: "toggle_fullscreen", menuItem: self.menuToggleFullScreen)

        // Dock menu
        reloadDockMenu()
    }

    /// The Stack submenu, put in the **File menu, right after "Split Up"**
    /// (task 2661): one item for each of a stack's verbs, each with the binding
    /// action it is the menu form of. No key is bound by default; an item shows
    /// whatever key the config gives its action.
    ///
    /// **It used to hang off the Window menu, after "Resize Split"** (task
    /// 1604 put it there). What that cost is why it moved: the four
    /// directions a person splits with are in File, so File is where they
    /// look for the fifth thing -- and "Resize Split" is about the divider,
    /// not about what is in the panes. Reported as "there is no way to stack
    /// a terminal onto the one in this pane", with the submenu sitting one
    /// menu away the whole time.
    ///
    /// Put there once, and answered with the rows it put there: the second
    /// call (a config reload) returns the same rows rather than a second
    /// submenu. The rows are rebuilt only if the menu has been rearranged
    /// under us -- see the guard.
    @MainActor private func stackMenuItems() -> [(String, NSMenuItem)] {
        let title = String(localized: "Stack", comment: "层叠子菜单：一格里叠放多个终端")

        if let stackMenu, let splitUp = menuSplitUp,
           splitUp.menu?.items.contains(where: { $0.submenu?.title == title }) == true {
            return stackMenu
        }

        let submenu = NSMenu(title: title)
        let made: [(String, NSMenuItem)] = BaseTerminalController.stackMenuVerbs.map { row in
            let item = NSMenuItem(title: row.title,
                                  action: BaseTerminalController.menuBarSelector(for: row.verb),
                                  keyEquivalent: "")
            submenu.addItem(item)
            return (row.action, item)
        }

        if let splitUp = menuSplitUp, let file = splitUp.menu {
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = submenu
            file.insertItem(holder, at: file.index(of: splitUp) + 1)
        }

        stackMenu = made
        return made
    }

    /// The menu items the core's binding table drives, for the command
    /// palette to leave out of the menu's own commands (#50) -- it lists the
    /// core's commands already. "Toggle Full Screen" is one though it is not
    /// synced: see the note at the end of `syncMenuShortcuts`.
    @MainActor var coreMenuItems: Set<ObjectIdentifier> {
        var items = menuShortcutManager.coreItems
        if let fullScreen = menuToggleFullScreen { items.insert(ObjectIdentifier(fullScreen)) }
        return items
    }

    @MainActor private func syncMenuShortcut(_ config: Ghostty.Config, action: String, menuItem: NSMenuItem?) {
        menuShortcutManager.syncMenuShortcut(config, action: action, menuItem: menuItem)
    }

    @MainActor func performGhosttyBindingMenuKeyEquivalent(with event: NSEvent) -> Bool {
        menuShortcutManager.performGhosttyBindingMenuKeyEquivalent(with: event)
    }
}

// MARK: Floating Windows

extension AppDelegate {
    func syncFloatOnTopMenu(_ window: NSWindow?) {
        guard let window = (window ?? NSApp.keyWindow) as? TerminalWindow else {
            // If some other window became key we always turn this off
            self.menuFloatOnTop?.state = .off
            return
        }

        self.menuFloatOnTop?.state = window.level == .floating ? .on : .off
    }

    @IBAction func floatOnTop(_ menuItem: NSMenuItem) {
        menuItem.state = menuItem.state == .on ? .off : .on
        guard let window = NSApp.keyWindow else { return }
        window.level = menuItem.state == .on ? .floating : .normal
    }

    @IBAction func useAsDefault(_ sender: NSMenuItem) {
        let ud = UserDefaults.ghostty
        let key = TerminalWindow.defaultLevelKey
        if menuFloatOnTop?.state == .on {
            ud.set(NSWindow.Level.floating, forKey: key)
        } else {
            ud.removeObject(forKey: key)
        }
    }

    @IBAction func setAsDefaultTerminal(_ sender: NSMenuItem) {
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: .unixExecutable) { error in
            guard let error else { return }
            Task { @MainActor in
                let alert = NSAlert()
                alert.messageText = String(localized: "Failed to Set Default Terminal", comment: "应用级提醒框／Dock 菜单")
                // ⚠️ **One line, and it has to stay one line.** The check in
                // `tools/the-mac-strings-still-have-a-chinese-half.py` reads
                // `String(localized:` and the literal that follows it on the
                // same line; broken across lines for width, this string stops
                // being asked for in Chinese and nothing says so.
                alert.informativeText = String(localized: "Polter could not be set as the default terminal application.\n\nError: \(error.localizedDescription)", comment: "应用级提醒框／Dock 菜单")
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }
}

// MARK: NSMenuItemValidation

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        // Greyed out when nothing is left to come back, so the item says
        // whether there is anything rather than doing nothing when pressed.
        // Never live while the entry is hidden (task 1708), whatever the
        // stack holds.
        case #selector(reopenClosedTab(_:)):
            return ReopenTabEntry.offered && ClosedTabs.shared.canReopen

        case #selector(setAsDefaultTerminal(_:)):
            return NSWorkspace.shared.defaultTerminal != Bundle.main.bundleURL

        case #selector(floatOnTop(_:)),
            #selector(useAsDefault(_:)):
            // Float on top items only active if the key window is a primary
            // terminal window (not quick terminal).
            return NSApp.keyWindow is TerminalWindow

        case #selector(undo(_:)):
            if undoManager.canUndo {
                item.title = String(localized: "Undo \(undoManager.undoActionName)", comment: "应用级提醒框／Dock 菜单")
            } else {
                item.title = String(localized: "Undo", comment: "应用级提醒框／Dock 菜单")
            }
            return undoManager.canUndo

        case #selector(redo(_:)):
            if undoManager.canRedo {
                item.title = String(localized: "Redo \(undoManager.redoActionName)", comment: "应用级提醒框／Dock 菜单")
            } else {
                item.title = String(localized: "Redo", comment: "应用级提醒框／Dock 菜单")
            }
            return undoManager.canRedo

        default:
            return true
        }
    }
}

// MARK: - Termination Flow

extension AppDelegate {
    func terminate() -> NSApplication.TerminateReply {
        let controllersNeedConfirmation = NSApplication.shared.windows
            .compactMap { $0.windowController as? BaseTerminalController }
            .filter { !$0.windowCanBeClosedWithoutConfirmation() }

        guard !controllersNeedConfirmation.isEmpty else {
            return .terminateNow
        }

        if controllersNeedConfirmation.count == 1 {
            Task {
                let response = await controllersNeedConfirmation[0].confirmCloseAsync(
                    messageText: String(localized: "Quit Polter?", comment: "退出确认对话框标题"),
                    informativeText: String(localized: "The terminal still has a running process. If you quit, the process will be killed.", comment: "退出确认：仍有进程在跑"),
                    confirmButtonTitle: String(localized: "Terminate", comment: "退出确认按钮"),
                )

                if [.OK, .alertFirstButtonReturn].contains(response) {
                    await NSApp.reply(toApplicationShouldTerminate: true)
                } else {
                    await self.cancelTerminationLater()
                }
            }

            return .terminateLater
        } else {
            // `String(...)` so the key is `%@`, the one the table has: an
            // `Int` interpolated here makes the key `%lld`, which the table
            // never matches. Keep the literal on one line.
            let alert = NSAlert.reviewWindowsAlert(
                messageText: String(localized: "You have \(String(controllersNeedConfirmation.count)) windows with running processes. Do you want to review these windows before quitting?", comment: "应用级提醒框／Dock 菜单")
            )

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                reviewWindows(controllersNeedConfirmation)
                return .terminateLater
            case .alertSecondButtonReturn:
                return .terminateNow
            default:
                return cancelTermination()
            }
        }
    }

    private func reviewWindows(_ controllers: [BaseTerminalController]) {
        Task {
            for controller in controllers {
                let response = await controller.confirmCloseAsync(
                    messageText: String(localized: "Quit Polter?", comment: "退出确认对话框标题"),
                    informativeText: String(localized: "The terminal still has a running process. If you quit, the process will be killed.", comment: "退出确认：仍有进程在跑"),
                    confirmButtonTitle: String(localized: "Terminate", comment: "退出确认按钮"),
                )

                if [.OK, .alertFirstButtonReturn].contains(response) {
                    // Close this window and until next review is cancelled
                    await controller.window?.close()
                    continue
                } else {
                    await self.cancelTerminationLater()
                    // Cancel the review
                    return
                }
            }
            await NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}

/// Represents the state of the quick terminal controller.
private enum QuickTerminalState {
    /// Controller has not been initialized and has no pending restoration state.
    case uninitialized
    /// Restoration state is pending; controller will use this when first accessed.
    case pendingRestore(QuickTerminalRestorableState)
    /// Controller has been initialized.
    case initialized(QuickTerminalController)
}
