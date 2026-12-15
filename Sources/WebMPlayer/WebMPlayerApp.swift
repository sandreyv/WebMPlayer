import AppKit
import WebMPlayerCore

@MainActor
final class WebMPlayerAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var playerWindowController: PlayerWindowController?
    private var pendingOpenURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessResourceLimits.raiseOpenFileLimit()
        NSApp.setActivationPolicy(.regular)
        buildMenu()

        if let url = pendingOpenURLs.first {
            pendingOpenURLs.removeAll()
            openVideo(url)
        } else {
            playerController().showWindow()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        handleOpenURLs(urls)
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        handleOpenURLs([URL(fileURLWithPath: filename)])
        return true
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        handleOpenURLs(filenames.map(URL.init(fileURLWithPath:)))
        sender.reply(toOpenOrPrint: .success)
    }

    private func handleOpenURLs(_ urls: [URL]) {
        // A file the player cannot read goes to the window too, so the window says why
        // Ensures Open With handles unsupported or damaged files gracefully instead of showing an empty window.
        guard let url = urls.first(where: { SupportedVideoFile.canOpen($0) }) ?? urls.first else {
            if NSApp.mainMenu != nil {
                playerController().showWindow()
            }
            return
        }

        if playerWindowController == nil, NSApp.mainMenu == nil {
            pendingOpenURLs = [url]
            return
        }

        openVideo(url)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            playerController().showWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        playerWindowController?.tearDown()
    }

    private func openVideo(_ url: URL) {
        let controller = playerController()
        if !SupportedVideoFile.canOpen(url) {
            // The reason comes as a sheet on the window, so the window must be up first.
            controller.showWindow()
        }
        controller.open(url)
        controller.showWindow()
    }

    private func playerController() -> PlayerWindowController {
        if let playerWindowController {
            return playerWindowController
        }

        let controller = PlayerWindowController()
        playerWindowController = controller
        return controller
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        // Standard macOS Hide (Cmd+H) and Minimize (Cmd+M) menu items.
        appMenu.addItem(withTitle: "Hide WebM Player", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit WebM Player", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        fileMenu.addItem(withTitle: "Open Video...", action: #selector(openDocument(_:)), keyEquivalent: "o")
        // Report item 19: the player remembered files but showed the list nowhere.
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu(title: "Open Recent")
        recentMenu.delegate = self
        recentItem.submenu = recentMenu
        fileMenu.addItem(recentItem)
        fileMenu.addItem(withTitle: "Reveal in Finder", action: #selector(revealCurrentFile(_:)), keyEquivalent: "f")
        fileMenu.addItem(withTitle: "Stop", action: #selector(stopPlayback(_:)), keyEquivalent: ".")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close", action: #selector(closePlayerWindow(_:)), keyEquivalent: "w")

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    /// Rebuilds the Open Recent submenu each time it opens so entries are always current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        playerController().fillRecentMenu(menu)
    }

    @objc private func openDocument(_ sender: Any?) {
        playerController().chooseFile()
    }

    @objc private func revealCurrentFile(_ sender: Any?) {
        playerWindowController?.revealCurrentFile()
    }

    @objc private func stopPlayback(_ sender: Any?) {
        playerWindowController?.stopPlayback()
    }

    @objc private func closePlayerWindow(_ sender: Any?) {
        NSApp.keyWindow?.performClose(sender)
    }
}
