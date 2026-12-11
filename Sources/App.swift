import AppKit
import Carbon
import ServiceManagement

enum Role: String { case trackpad, controlled }

/// Settings, plus the pairing code in a file only this user can read.
enum Store {
    private static let defaults = UserDefaults.standard
    static var role: Role? {
        get { defaults.string(forKey: "role").flatMap(Role.init) }
        set { defaults.set(newValue?.rawValue, forKey: "role") }
    }
    static var edge: Edge {
        get { defaults.string(forKey: "edge").flatMap(Edge.init) ?? .right }
        set { defaults.set(newValue.rawValue, forKey: "edge") }
    }
    static var keyboardFollows: Bool {
        get { defaults.object(forKey: "keyboardFollows") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "keyboardFollows") }
    }

    private static func file(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OneTrackpad", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent(name)
    }
    private static func read(_ name: String) -> String? {
        (try? String(contentsOf: file(name), encoding: .utf8)).flatMap(PairingCode.normalize)
    }
    private static func write(_ name: String, _ value: String) {
        let path = file(name).path
        try? FileManager.default.removeItem(atPath: path)
        FileManager.default.createFile(atPath: path, contents: Data(value.utf8), attributes: [.posixPermissions: 0o600])
    }

    /// The code this Mac hands out when it is the controlled one.
    static func ownCode(renew: Bool = false) -> String {
        if !renew, let c = read("own-code") { return c }
        let c = PairingCode.normalize(PairingCode.generate())!
        write("own-code", c)
        return c
    }
    /// The other Mac's code, typed in on the trackpad Mac.
    static var peerCode: String? {
        get { read("peer-code") }
        set { if let newValue { write("peer-code", newValue) } }
    }
}

@main
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private var controller: Controller?
    private var receiver: Receiver?
    private var activity: NSObjectProtocol?

    static func main() {
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_: Notification) {
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Forwarding trackpad input")
        installEditMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refreshIcon()

        if Store.role == nil { askRole() }
        if !AXIsProcessTrusted() { requestAccessibility() }
        startRole()
        if Store.role == .trackpad, Store.peerCode == nil { enterCode() }
        if Store.role == .controlled, receiver?.isConnected == false { showCode() }
    }

    func applicationWillTerminate(_: Notification) {
        controller?.stop()
        receiver?.stop()
    }

    private func startRole() {
        controller?.stop(); controller = nil
        receiver?.stop(); receiver = nil
        switch Store.role {
        case .trackpad:
            let c = Controller()
            c.edge = Store.edge
            c.keyboardFollows = Store.keyboardFollows
            c.onChange = { [weak self] in self?.refreshIcon() }
            c.onTripEnd = { Log.write($0) }
            controller = c
            c.start(code: Store.peerCode)
        case .controlled:
            let r = Receiver(injector: SystemInjector())
            r.onChange = { [weak self] in self?.refreshIcon() }
            receiver = r
            r.start(code: Store.ownCode())
        case nil: break
        }
        refreshIcon()
    }

    // MARK: Status

    private var status: String {
        if !AXIsProcessTrusted() { return "Needs Accessibility permission" }
        if let c = controller {
            let name = c.link.peerName ?? "the other Mac"
            if Store.peerCode == nil { return "Enter the other Mac's pairing code to start" }
            if c.link.versionMismatch { return "Install the same version on both Macs" }
            if c.isRemote { return "Controlling \(name)" }
            if c.link.isUsable { return "Connected to \(name)" }
            if c.link.isConnected { return "\(name) needs Accessibility permission" }
            if c.link.codeLooksWrong { return "Can't connect – check the pairing code" }
            if let e = c.link.browseError { return "Network problem: \(e)" }
            return c.link.foundAny ? "Connecting…" : "Looking for the other Mac…"
        }
        if let r = receiver {
            if r.isActive { return "Being controlled" }
            if r.isConnected { return "Connected" }
            if let e = r.listenError { return "Network problem: \(e)" }
            return "Waiting for the trackpad Mac…"
        }
        return "Not set up"
    }

    private func refreshIcon() {
        guard let button = item?.button else { return }
        let active = controller?.isRemote == true || receiver?.isActive == true
        let connected = controller?.link.isUsable == true || receiver?.isConnected == true
        let name = active ? "rectangle.and.hand.point.up.left.filled" : "rectangle.and.hand.point.up.left"
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: "OneTrackpad")
        button.image?.isTemplate = true
        button.appearsDisabled = !connected
        button.toolTip = "OneTrackpad: \(status)"
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        if !AXIsProcessTrusted() { add(menu, "Open Accessibility Settings…", #selector(openAccessibility)) }
        if let c = controller, Store.keyboardFollows, c.tapRunning, IsSecureEventInputEnabled() {
            menu.addItem(withTitle: "Keyboard held by a password field on this Mac", action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())

        if let c = controller {
            let toggle = add(menu, c.isRemote ? "Return to This Mac" : "Switch to Other Mac", #selector(toggleRemote))
            toggle.keyEquivalent = "k"
            toggle.keyEquivalentModifierMask = [.control, .option, .command]
            toggle.isEnabled = c.link.isUsable && c.tapRunning

            let sides = NSMenu()
            for (edge, title) in [(Edge.left, "Left"), (.right, "Right"), (.top, "Above"), (.bottom, "Below")] {
                let i = add(sides, title, #selector(pickEdge(_:)), on: Store.edge == edge)
                i.representedObject = edge.rawValue
            }
            let side = NSMenuItem(title: "Other Mac Is On The", action: nil, keyEquivalent: "")
            side.submenu = sides
            menu.addItem(side)
            add(menu, "Keyboard Follows Pointer", #selector(toggleKeyboard), on: Store.keyboardFollows)
            add(menu, "Enter Pairing Code…", #selector(enterCode))
        }
        if receiver != nil {
            add(menu, "Show Pairing Code…", #selector(showCode))
            add(menu, "Make New Pairing Code…", #selector(renewCode))
        }

        menu.addItem(.separator())
        add(menu, "This Mac Has the Trackpad", #selector(becomeTrackpad), on: Store.role == .trackpad)
        add(menu, "This Mac Is Controlled", #selector(becomeControlled), on: Store.role == .controlled)
        menu.addItem(.separator())
        add(menu, "Open at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        add(menu, "Quit OneTrackpad", #selector(quit))
        menu.autoenablesItems = false
        for i in menu.items where i.action == nil && i.submenu == nil { i.isEnabled = false }
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, on: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
        menu.addItem(i)
        return i
    }

    @objc private func toggleRemote() { controller?.toggle() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func pickEdge(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let edge = Edge(rawValue: raw) else { return }
        Store.edge = edge
        controller?.edge = edge
    }
    @objc private func toggleKeyboard() {
        Store.keyboardFollows.toggle()
        controller?.keyboardFollows = Store.keyboardFollows
    }
    @objc private func becomeTrackpad() {
        guard Store.role != .trackpad else { return }
        Store.role = .trackpad
        startRole()
        if Store.peerCode == nil { enterCode() }
    }
    @objc private func becomeControlled() {
        guard Store.role != .controlled else { return }
        Store.role = .controlled
        startRole()
        showCode()
    }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            alert("Couldn't change the login setting", error.localizedDescription)
        }
    }

    // MARK: Dialogs

    private func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    @objc private func openAccessibility() {
        requestAccessibility()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @discardableResult
    private func alert(_ title: String, _ text: String, buttons: [String] = ["OK"], field: NSTextField? = nil) -> Int {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        buttons.forEach { a.addButton(withTitle: $0) }
        a.accessoryView = field
        if let field, field.isEditable { a.window.initialFirstResponder = field }
        return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    private func askRole() {
        let choice = alert("Which Mac is this?",
                           "Run OneTrackpad on both Macs. Pick the one whose trackpad you want to use for both.",
                           buttons: ["Has the Trackpad", "Is Controlled"])
        Store.role = choice == 0 ? .trackpad : .controlled
    }

    @objc private func showCode() {
        let code = PairingCode.format(Store.ownCode())
        let field = NSTextField(labelWithString: code)
        field.font = .monospacedSystemFont(ofSize: 20, weight: .medium)
        field.isSelectable = true
        field.sizeToFit()
        alert("Pairing code for this Mac",
              "Enter this on the Mac with the trackpad. Anyone on your network who has it can control this Mac, so keep it private.",
              field: field)
    }

    @objc private func renewCode() {
        guard alert("Make a new pairing code?", "The trackpad Mac will disconnect until you enter the new code there.",
                    buttons: ["Make New Code", "Cancel"]) == 0 else { return }
        _ = Store.ownCode(renew: true)
        startRole()
        showCode()
    }

    @objc private func enterCode() {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "XXXX-XXXX-XXXX-XXXX"
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        while true {
            guard alert("Enter the other Mac's pairing code",
                        "Open OneTrackpad on the other Mac, choose “This Mac Is Controlled”, and copy the code it shows.",
                        buttons: ["Connect", "Cancel"], field: field) == 0 else { return }
            if let code = PairingCode.normalize(field.stringValue) {
                Store.peerCode = code
                return startRole()
            }
            alert("That code isn't right", "It should be 16 letters and numbers.")
        }
    }

    /// Menu bar apps have no menus, and without an Edit menu ⌘V does nothing in text fields.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let holder = NSMenuItem()
        holder.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem())
        main.addItem(holder)
        NSApp.mainMenu = main
    }
}
