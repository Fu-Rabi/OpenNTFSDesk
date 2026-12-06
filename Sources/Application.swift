import Foundation
import AppKit
import SwiftUI

@MainActor
final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let model = DeskModel()
    var window: NSWindow!
    var quitting = false
    private var monitor: VolumeMonitor?
    private var tray: NSStatusItem?
    private var files: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let main = NSMenu()
        let menuItem = NSMenuItem()
        main.addItem(menuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Open NTFS Desk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menuItem.submenu = appMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        for (name, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: name, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = edit
        NSApp.mainMenu = main

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 830, height: 550),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Open NTFS Desk"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: DeskView(m: model))
        model.presentFiles = { [weak self] in self?.showFiles() }
        model.dismissFiles = { [weak self] in self?.files?.close(); self?.files = nil }
        monitor = VolumeMonitor { [weak self] in self?.model.refresh() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(volumeUnmounted(_:)), name: NSWorkspace.didUnmountNotification, object: nil)
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: "Open NTFS Desk")
        status.button?.toolTip = "Open NTFS Desk"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        status.menu = menu
        tray = status
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func volumeUnmounted(_ notification: Notification) {
        if let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { model.finderDidUnmount(url) }
    }

    @objc func bringForward() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        bringForward()
        return true
    }

    private func showFiles() {
        let browser = files ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 440),
                                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        if files == nil {
            browser.contentView = NSHostingView(rootView: FileBrowserView(m: model))
            browser.isReleasedWhenClosed = false
            browser.center()
            files = browser
        }
        browser.title = model.selectedName + " — Files"
        browser.makeKeyAndOrderFront(nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add("Show Open NTFS Desk", to: menu, action: #selector(bringForward))
        menu.addItem(.separator())
        for row in model.managerVolumes {
            let item = add(model.displayName(row), to: menu, action: #selector(selectVolume(_:)))
            item.representedObject = row.id
            item.state = model.diskID == row.id ? .on : .off
            item.isEnabled = !model.busy
        }
        menu.addItem(.separator())
        add(model.mountLabel, to: menu, action: #selector(mountSelected)).isEnabled = !model.busy && model.canMount
        add("Open in Finder", to: menu, action: #selector(reveal)).isEnabled = !model.busy && model.canReveal
        add("Verify…", to: menu, action: #selector(verify)).isEnabled = !model.busy && model.canVerify
        menu.addItem(.separator())
        add("Quit Open NTFS Desk", to: menu, action: #selector(quit))
    }

    @discardableResult private func add(_ title: String, to menu: NSMenu, action: Selector) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }
    @objc private func selectVolume(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { model.diskID = id; bringForward() }
    }
    @objc private func mountSelected() { bringForward(); model.performMount() }
    @objc private func reveal() { model.revealSelected() }
    @objc private func verify() { bringForward(); model.verifySelected() }
    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.busy { NSSound.beep(); return .terminateCancel }
        guard model.session != nil else { return .terminateNow }
        guard !quitting else { return .terminateCancel }
        quitting = true
        model.busy = true
        Task {
            do { try await model.closeSession(); sender.reply(toApplicationShouldTerminate: true) }
            catch {
                self.quitting = false
                self.model.busy = false
                self.model.message = error.localizedDescription
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
}

@main
struct Program {
    @MainActor static func main() {
        let args = CommandLine.arguments.dropFirst()
        if args.contains("--list") {
            do {
                let result = try VolumeService.inventory()
                FileHandle.standardOutput.write(try JSONEncoder().encode(result.volumes))
                print("")
                for warning in result.problems { fputs(warning + "\n", stderr) }
                exit(result.problems.isEmpty ? 0 : 2)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if args.contains("--self-test") {
            Task {
                do { try await Verification.run(finder: args.contains("--finder"), device: args.contains("--device")); exit(0) }
                catch { fputs("FAIL: \(error.localizedDescription)\n", stderr); exit(1) }
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let applicationDelegate = Application()
        app.delegate = applicationDelegate
        withExtendedLifetime(applicationDelegate) { app.run() }
    }
}
