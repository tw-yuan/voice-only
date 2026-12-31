import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var activity: NSObjectProtocol?

    private lazy var window: NSWindow = {
        let window = NSWindow(contentViewController: NSHostingController(rootView: MainWindow(model: model)))
        window.title = "只留人聲"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        // 關閉視窗不會觸發 onDisappear；不停止播放的話，Discord 會一直收到靜音
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [model] _ in
            MainActor.assumeIsolated { model.stopPlaying() }
        }
        return window
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = menu()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: Panel(model: model) { [weak self] in self?.showWindow() })
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        refreshIcon()
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                         reason: "即時處理麥克風")
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin || !model.setupDone { showWindow() }
        Task { await model.launch() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let isLoggingOut = event?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        guard model.discordIsListening, !isLoggingOut else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "結束後，Discord 會收不到你的聲音"
        alert.addButton(withTitle: "結束")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    private func showWindow() {
        popover.performClose(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func togglePanel() {
        guard let button = item.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func refreshIcon() {
        let (symbol, state) = withObservationTracking {
            model.phase == .starting || model.isRunning
                ? (model.enabled ? ("waveform", "去除喇叭聲") : ("waveform.slash", "原音直送"))
                : ("exclamationmark.triangle", model.headline)
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.refreshIcon() }
        }
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "只留人聲，\(state)")
    }

    private func menu() -> NSMenu {
        let app = NSMenu(), windows = NSMenu(title: "視窗"), bar = NSMenu()
        app.addItem(withTitle: "結束只留人聲", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        windows.addItem(withTitle: "關閉", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        windows.addItem(withTitle: "縮到最小", action: #selector(NSWindow.performMiniaturize), keyEquivalent: "m")
        for submenu in [app, windows] {
            let holder = NSMenuItem()
            holder.submenu = submenu
            bar.addItem(holder)
        }
        return bar
    }
}
