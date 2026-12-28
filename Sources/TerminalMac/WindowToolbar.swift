// Sparehost's toolbar for the VM window. Sparehost is a fork of terminal-mac 0.2.0-6 (Govijr, MIT); see NOTICE.md.
// This file is our main addition.
// Three buttons in the window's title bar, outside the VM picture:
//   ‹  Ctrl+←  the virtual Mac's desktop on the left   ("Move left a space")
//   ›  Ctrl+→  the virtual Mac's desktop on the right  ("Move right a space")
//   ▦  Ctrl+↑  the virtual Mac's Mission Control
// They lie outside the VM window, like a toolbar belonging to the app.
//
// How the keys get in: each press is handed straight to the VM view as keyboard events, and the view passes
// them to the virtual Mac's USB keyboard, the same way it passes on real typing. They never go through this
// Mac's window server, so this Mac's own desktops can't move.
// A second way, through the guest helper (the same as `sparehost action key ctrl+left`), can be picked live:
//   defaults write io.github.badsoorat.sparehost keys -string helper      (view is the default)
// The look is read when the window is made (stop and start the VM to see a change):
//   defaults write io.github.badsoorat.sparehost style -string macos      (macos, compact, tall or apple)
// Hover and press are read live: hoverAlpha 0.05, pressedAlpha 0.08, hoverIn 0.12, pressIn 0.05,
// release 0.22, hoverOut 0.28 (seconds).
//
// v2. When the window is maximised the toolbar must stay reachable, and it also works as a separator between the VM
// window and this Mac. So the compact look is a real toolbar row (Apple's compact style), and in full screen macOS
// is told not to hide it, like Safari's "Always Show Toolbar in Full Screen". Over the bar the Mac's own pointer
// shows, so pushing up through it brings the Mac's menu bar. Off: defaults write io.github.badsoorat.sparehost
// fullScreenBar -bool false, or Settings ▸ General (since 1.0.2.1 a change shows at once, in full screen too).
// The screen is sharp and resizes with the window. Sharp is terminal-mac's own 2x screen (sparehost display NAME
// --hidpi, VM stopped). Resizing is Apple's: the VM view resizes the virtual Mac's screen to the window. It runs only
// on a 2x VM, where the virtual Mac picks Retina sizes. Always on since 1.0.2.1 (its switch is gone).
// Each press and each change is logged to the VM's runtime.log as "toolbar: …".
//
// v3. The toolbar follows the macOS design system, modelled on the Screen Sharing app's toolbar. The default look
// is "macos": Apple's own toolbar buttons in macOS's regular toolbar, side by side so macOS puts them in one glass
// capsule (as Screen Sharing does), at the right; the window reads "TerminalMac · NAME". The old looks stay behind the
// style setting (compact, tall, apple).
//
// v4. Updates to this app are made here, not taken from the official terminal-mac releases, so the app has its own
// name. The app is now Sparehost with its own source copy; the `sparehost` command is new and `terminal-mac` keeps
// working. The window reads "Sparehost", and "Sparehost · NAME" only for a VM not called default (set in
// VirtualMachine.swift). Settings have their own domain, io.github.badsoorat.sparehost. The app icon is a file in
// resources/icon, drawn by scripts/make-icon.swift.

import AppKit
import Virtualization
import TerminalMacCore

private var toolbarPrefs: UserDefaults { SparehostPrefs.defaults }

private func toolbarNumber(_ key: String, _ fallback: Double) -> Double {
    toolbarPrefs.object(forKey: key) != nil ? toolbarPrefs.double(forKey: key) : fallback
}

// MARK: - Keys into the virtual Mac

@MainActor
enum GuestKeys {
    static let control: UInt16 = 59
    // The flags a real keyboard sends: Control plus left Control's own bit (0x1), and 0x100, which macOS puts on
    // every key event from hardware. Arrows also carry Fn and keypad flags on every Mac keyboard; the VM view
    // passes on the keys themselves, so the guest sees Control and the arrow, not an Fn key.
    static let hardware: UInt = 0x100
    static let leftControl = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x1 | hardware)
    static let none = NSEvent.ModifierFlags(rawValue: hardware)
    private static var last: Task<Void, Never>?

    /// Control + an arrow, as a keyboard sends it: Control down, arrow down and up, Control up, 20 ms apart.
    /// Presses wait for the one before, so two quick clicks never mix their keys.
    static func controlArrow(_ arrow: UInt16, into view: VZVirtualMachineView) {
        let arrowFlags = leftControl.union([.numericPad, .function])
        let character: Int = [123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey,
                              125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey][Int(arrow)] ?? 0
        let text = UnicodeScalar(UInt32(character)).map { String(Character($0)) } ?? ""
        let steps: [(NSEvent.EventType, UInt16, NSEvent.ModifierFlags, String)] = [
            (.flagsChanged, control, leftControl, ""),
            (.keyDown, arrow, arrowFlags, text),
            (.keyUp, arrow, arrowFlags, text),
            (.flagsChanged, control, none, "")
        ]
        let previous = last
        last = Task { @MainActor [weak view] in
            await previous?.value
            for (type, code, flags, characters) in steps {
                guard let view, let window = view.window,
                      let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil,
                                                   characters: characters, charactersIgnoringModifiers: characters,
                                                   isARepeat: false, keyCode: code) else { return }
                switch type {
                case .flagsChanged: view.flagsChanged(with: event)
                case .keyDown: view.keyDown(with: event)
                default: view.keyUp(with: event)
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }
}

// MARK: - Sync clipboard's toggle

/// One toggle: when it is on, anything copied on either desktop can be pasted into the other. The work is ClipboardSync's (Sources/ClipboardSync); the toolbar only shows
/// the toggle. Closures, so the design preview can draw the button without a VM.
struct ClipboardToggle {
    let isOn: () -> Bool
    let set: (Bool) -> Void
    /// Whether Sparehost Companion runs inside the virtual Mac (its counter moves).
    let guestThere: () -> Bool
    /// Opens Sparehost Companion inside the virtual Mac by itself (Companion.open); answers how it went, and why not.
    var openGuest: (@escaping (Companion.Outcome, String?) -> Void) -> Void = { $0(.failed, nil) }
    /// Whether opening it is for Sparehost to do now, or it comes by itself.
    var mayOpen: () -> Bool = { true }
    var system = GuestOS.macOS
}

// MARK: - Mute microphone's toggle

/// Mute microphone (1.1.4.1): mutes the virtual Mac's microphone while it runs, at once, through Sparehost Companion
/// inside (MachineRuntime.setMicMuted). Closures, like ClipboardToggle.
struct MicToggle {
    let isMuted: () -> Bool
    /// Mutes (true) or turns it back on; calls back with nil when done, or with why it couldn't.
    let set: (Bool, @escaping (String?) -> Void) -> Void
}

// MARK: - Share camera's toggle

/// Share camera (1.1.5): sends this Mac's camera to the virtual Mac's OBS Virtual Camera while it is on
/// (MachineRuntime.setCameraShared). Off at every start. Closures, like MicToggle.
struct CameraToggle {
    let isOn: () -> Bool
    /// Turns it on (true) or off; calls back with nil when done, or with why it couldn't.
    let set: (Bool, @escaping (String?) -> Void) -> Void
    /// Where the camera's set-up is (CameraSetup.sentence), for the tip.
    let status: () -> String
    /// Whether it has been set up and is on; until then the button opens its settings, where Set Up Camera is.
    var isReady: () -> Bool = { true }
    var openSettings: () -> Void = {}
}

// MARK: - The toolbar

@MainActor
final class WindowToolbar: NSObject, NSToolbarDelegate {
    enum Key: Int, CaseIterable {
        case left, right, missionControl
        var symbol: String { ["chevron.left", "chevron.right", "rectangle.3.group"][rawValue] }
        var tip: String { ["Desktop on the left", "Desktop on the right", "Mission Control"][rawValue] + ", in the virtual Mac" }
        var label: String { ["Left", "Right", "Mission Control"][rawValue] }
        var arrow: UInt16 { [123, 124, 126][rawValue] }
        var chord: String { ["ctrl+left", "ctrl+right", "ctrl+up"][rawValue] }
    }

    private weak var window: NSWindow?
    /// a window's tabs can show different virtual Macs, so the view, its screen and its clipboard are
    /// whatever the front tab shows (`retarget`). nil while the tab's virtual Mac is off: the buttons dim.
    private(set) weak var view: VZVirtualMachineView?
    private let viaHelper: (String) -> Void
    private var buttons: [ToolbarStripButton] = []
    private var timer: Timer?
    private(set) var clipboard: ClipboardToggle?
    private weak var clipboardItem: NSToolbarItemGroup?
    private(set) var mic: MicToggle?
    private weak var micItem: NSToolbarItemGroup?
    /// A mute or unmute on its way to the virtual Mac.
    private var micBusy = false
    /// Why the last press didn't work; its tooltip says so until the next press or another virtual Mac.
    private var micProblem: String?
    private(set) var camera: CameraToggle?
    private weak var cameraItem: NSToolbarItemGroup?
    private var cameraBusy = false
    private var cameraFailure: String?
    private var keyToolbarItems: [NSToolbarItem] = []
    private var clipboardOnSince: Date?
    private var setupShown = false
    /// Why Sparehost Companion couldn't be opened at the last try (locked or not logged in, or its screen not seen); nil
    /// when nothing is waited for.
    private var waitingFor: Companion.Outcome?
    /// Tries stopped because another app came to the front (Companion.open); after 3 it says how to open it by hand.
    private var interruptedTries = 0
    /// Whether Sparehost Companion answered at the last look: when it stops answering, Sparehost opens it again.
    private var companionWasThere = false
    /// The front tab's virtual Mac: its own Sync clipboard setting (vm.<name>.…).
    private(set) var vmName: String?
    /// false when a window owns the toolbar and asks this for its items.
    private let ownsToolbar: Bool
    let style: String
    private(set) var sharp: Bool

    /// `viaHelper` presses a key chord through the guest helper; used only when `keys` is set to `helper`.
    /// `sharp` says the VM's screen is 2x (Retina); only then does its screen follow the window.
    init(window: NSWindow, view: VZVirtualMachineView?, sharp: Bool = false, clipboard: ClipboardToggle? = nil,
         mic: MicToggle? = nil, camera: CameraToggle? = nil, vmName: String? = nil, ownsToolbar: Bool = true,
         viaHelper: @escaping (String) -> Void) {
        self.window = window
        self.view = view
        self.sharp = sharp
        self.clipboard = clipboard
        self.mic = mic
        self.camera = camera
        self.vmName = vmName
        self.ownsToolbar = ownsToolbar
        self.viaHelper = viaHelper
        let wanted = toolbarPrefs.string(forKey: "style") ?? "macos"
        style = ["macos", "compact", "tall", "apple"].contains(wanted) ? wanted : "macos"
        super.init()
        if ownsToolbar { addToolbar(window) }
        applyFollow()
        // Pick up hover, press and the size lock without a restart.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.buttons.forEach { $0.refresh() }
                self?.applyFollow()
                self?.refreshClipboard()
                self?.refreshMic()
                self?.refreshCamera()
            }
        }
        stderr("toolbar: on (style \(style), keys \(toolbarPrefs.string(forKey: "keys") ?? "view"), screen \(sharp ? "2x" : "1x"))")
    }

    // MARK: Full screen: the bar stays

    /// macOS asks the window's delegate which parts hide in full screen; leaving out "auto-hide toolbar" keeps the
    /// bar on screen, between the virtual Mac and this Mac's menu bar.
    /// Off: the bar hides with the menu bar and slides down when the pointer reaches the top of the screen, as in
    /// Safari with "Always Show Toolbar in Full Screen" off. macOS doesn't hide this window's bar unless asked, so "off"
    /// has to ask for it.
    func fullScreenOptions(_ proposed: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        let on = toolbarPrefs.object(forKey: "fullScreenBar") == nil || toolbarPrefs.bool(forKey: "fullScreenBar")
        guard window?.toolbar != nil else { return proposed }
        var options = proposed
        if on {
            options.remove(.autoHideToolbar)
            stderr("toolbar: full screen, bar stays (macOS offered \(proposed.rawValue))")
        } else {
            options.formUnion([.fullScreen, .autoHideMenuBar, .autoHideToolbar])
            stderr("toolbar: full screen, bar hides (macOS offered \(proposed.rawValue))")
        }
        return options
    }

    /// Makes the setting show in a window already in full screen (1.0.2.1). macOS asks fullScreenOptions only as a
    /// window enters full screen, and then detaches its toolbar for good ("hides/shows on rollover", in Apple's
    /// header): setting the app's presentation options afterwards does nothing (tried on 2026-12-12, macOS kept the old
    /// ones). So when the setting differs from what the full-screen window in front got, the window leaves full screen
    /// and enters it again by itself, which takes about two seconds. Called when the setting changes (Settings,
    /// `sparehost set`: `changed`) and when a full-screen window comes back to the front after a change made elsewhere.
    private static var reentering = false
    /// The setting the last re-entry was for: if macOS still didn't take it, coming back to the window doesn't try again.
    private static var reenteredFor: Bool?

    static func applyFullScreenBar(changed: Bool = false) {
        if changed { reenteredFor = nil }
        let options = NSApp.presentationOptions
        guard !reentering, options.contains(.fullScreen),
              let window = MachineWindowController.all.compactMap({ $0.window }).first(where: { window in
                  window.styleMask.contains(.fullScreen) && window.isOnActiveSpace && window.toolbar != nil
              }) else { return }
        let keep = toolbarPrefs.object(forKey: "fullScreenBar") == nil || toolbarPrefs.bool(forKey: "fullScreenBar")
        guard options.contains(.autoHideToolbar) == keep, reenteredFor != keep else { return }
        reentering = true
        reenteredFor = keep
        stderr("toolbar: full screen, bar \(keep ? "stays" : "hides"): leaving full screen and entering it again to show it")
        var observer: NSObjectProtocol?
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated {
                    reentering = false
                    if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
                }
            }
        }
        window.toggleFullScreen(nil)
    }

    // MARK: The virtual Mac's screen follows the window

    /// On a 2x VM, Apple's VM view resizes the virtual Mac's screen to the window, live. Always, since 1.0.2.1: the
    /// "Resize with window" switch is gone. A 1x VM can't (Apple resizes only Retina screens); its picture scales.
    private var following: Bool?
    private func applyFollow() {
        guard let view else { return }
        let follow = sharp
        guard follow != following else { return }
        following = follow
        view.automaticallyReconfiguresDisplay = follow
        if follow { stderr("toolbar: the virtual Mac's screen follows the window") }
        else if !sharp { stderr("toolbar: screen size fixed (1x VM; sparehost display NAME --hidpi makes it 2x and lets it follow)") }
    }

    /// Shows a button's hover or pressed state without a pointer: used to draw the design board.
    func demo(_ index: Int, hover: Bool, pressed: Bool) {
        guard buttons.indices.contains(index) else { return }
        buttons[index].show(hover: hover, pressed: pressed)
    }

    // MARK: The toolbar row: title on the left, buttons on the right. "macos" (v3) is Apple's own buttons in
    // the regular toolbar; Compact (v2) uses Apple's compact toolbar style with the small pill; Tall and Apple the
    // regular style.

    nonisolated static let pillItem = NSToolbarItem.Identifier("sparehost.toolbar.pill")
    nonisolated static let groupItem = NSToolbarItem.Identifier("sparehost.toolbar.group")
    /// One toolbar item per key, in Key order. Side by side, macOS 26 puts them in one glass capsule.
    nonisolated static let keyItems = ["left", "right", "mission"].map { NSToolbarItem.Identifier("sparehost.toolbar.\($0)") }
    /// Sync clipboard: its own capsule, left of ‹ › ▦ (a space between keeps the two capsules apart).
    nonisolated static let clipboardItemID = NSToolbarItem.Identifier("sparehost.toolbar.clipboard")
    /// Mute microphone (1.1.4.1): its own capsule, left of Sync clipboard.
    nonisolated static let micItemID = NSToolbarItem.Identifier("sparehost.toolbar.mic")
    /// Share camera (1.1.5): its own capsule, left of Mute microphone.
    nonisolated static let cameraItemID = NSToolbarItem.Identifier("sparehost.toolbar.camera")

    /// the items a window's toolbar puts after its tabs: Share camera, Mute microphone, Sync clipboard, then ‹ › ▦ (or
    /// the old looks).
    var trailingItemIdentifiers: [NSToolbarItem.Identifier] {
        [Self.cameraItemID, .space, Self.micItemID, .space, Self.clipboardItemID, .space]
            + (style == "macos" ? Self.keyItems : [style == "apple" ? Self.groupItem : Self.pillItem])
    }

    /// Points the buttons at the front tab's virtual Mac (nil: its virtual Mac is off, the buttons dim).
    func retarget(view: VZVirtualMachineView?, sharp: Bool, clipboard: ClipboardToggle?, mic: MicToggle?,
                  camera: CameraToggle? = nil, vmName: String?) {
        let changed = self.view !== view || self.vmName != vmName
        self.view = view
        self.sharp = sharp
        self.clipboard = clipboard
        self.mic = mic
        self.camera = camera
        self.vmName = vmName
        if changed { following = nil; setupShown = false; clipboardOnSince = nil; micProblem = nil; cameraFailure = nil }
        applyFollow()
        let on = view != nil
        for item in keyToolbarItems { item.isEnabled = on }
        // ‹ › ▦ move a virtual Mac's desktops: a Windows tab has none to move, so they go rather than sit dimmed.
        let mac = vmName.flatMap { MachineLibrary.shared.machine($0) }.map { $0.guest == .macOS } ?? true
        if #available(macOS 15.0, *) { for item in keyToolbarItems { item.isHidden = !mac } }
        buttons.forEach { $0.isEnabled = on }
        if let group = clipboardItem {
            group.isEnabled = clipboard != nil
            group.subitems.forEach { $0.isEnabled = clipboard != nil }
            let isOn = clipboard?.isOn() ?? false
            if isOn, clipboardOnSince == nil { clipboardOnSince = Date() }
            show(clipboardOn: isOn, in: group)
        }
        if let group = micItem {
            group.isEnabled = mic != nil
            group.subitems.forEach { $0.isEnabled = mic != nil }
            show(micMuted: mic?.isMuted() ?? false, in: group)
        }
        if let group = cameraItem {
            group.isEnabled = camera != nil
            group.subitems.forEach { $0.isEnabled = camera != nil }
            show(cameraOn: camera?.isOn() ?? false, in: group)
        }
    }

    private func addToolbar(_ window: NSWindow) {
        let toolbar = NSToolbar(identifier: "sparehost.toolbar.\(style)")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        // Adding a toolbar makes AppKit stretch the content by the old title bar's height (macOS 26: content
        // 525 → 557 with a 40-point compact row). The VM picture keeps its size; the window grows by the bar.
        let picture = window.contentView?.frame.size
        window.toolbarStyle = style == "compact" ? .unifiedCompact : .unified
        window.toolbar = toolbar
        if let picture { window.setContentSize(picture) }
    }

    nonisolated func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let clip: [NSToolbarItem.Identifier] = MainActor.assumeIsolated { clipboard != nil } ? [Self.clipboardItemID, .space] : []
        let mic: [NSToolbarItem.Identifier] = MainActor.assumeIsolated { self.mic != nil } ? [Self.micItemID, .space] : []
        let camera: [NSToolbarItem.Identifier] = MainActor.assumeIsolated { self.camera != nil } ? [Self.cameraItemID, .space] : []
        if style == "macos" { return [.flexibleSpace] + camera + mic + clip + Self.keyItems }
        return [.flexibleSpace] + camera + mic + clip + [style == "apple" ? Self.groupItem : Self.pillItem]
    }
    nonisolated func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    nonisolated func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                             willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        MainActor.assumeIsolated { makeItem(id) }
    }

    func makeItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        if id == Self.cameraItemID, camera != nil || !ownsToolbar {
            // Like Mute microphone: Apple's toolbar toggle, drawn selected while this Mac's camera is shared.
            let group = NSToolbarItemGroup(itemIdentifier: id, images: [Self.cameraImage(on: false)],
                                           selectionMode: .selectAny, labels: ["Share Camera"],
                                           target: self, action: #selector(cameraPressed(_:)))
            group.label = "Share Camera"
            group.autovalidates = false
            group.subitems.forEach { $0.autovalidates = false }
            cameraItem = group
            group.isEnabled = camera != nil
            group.subitems.forEach { $0.isEnabled = camera != nil }
            show(cameraOn: camera?.isOn() ?? false, in: group)
            return group
        }
        if id == Self.micItemID, mic != nil || !ownsToolbar {
            // Like Share camera and Sync clipboard: Apple's toolbar toggle, drawn selected while it is on (the virtual
            // Mac hears this Mac's microphone), so all three read the same way: highlighted means it is going in.
            let group = NSToolbarItemGroup(itemIdentifier: id, images: [Self.micImage(muted: false)],
                                           selectionMode: .selectAny, labels: ["Microphone"],
                                           target: self, action: #selector(micPressed(_:)))
            group.label = "Microphone"
            group.autovalidates = false
            group.subitems.forEach { $0.autovalidates = false }
            micItem = group
            group.isEnabled = mic != nil
            group.subitems.forEach { $0.isEnabled = mic != nil }
            show(micMuted: mic?.isMuted() ?? false, in: group)
            return group
        }
        if id == Self.clipboardItemID, clipboard != nil || !ownsToolbar {
            // Apple's own toolbar toggle: one button in a group that can be selected; macOS draws "on" as selected.
            let group = NSToolbarItemGroup(itemIdentifier: id, images: [Self.clipboardImage(on: false)],
                                           selectionMode: .selectAny, labels: ["Sync Clipboard"],
                                           target: self, action: #selector(clipboardPressed(_:)))
            group.label = "Sync Clipboard"
            group.autovalidates = false
            group.subitems.forEach { $0.autovalidates = false }
            clipboardItem = group
            let on = clipboard?.isOn() ?? false
            if on { clipboardOnSince = Date() }
            group.isEnabled = clipboard != nil
            show(clipboardOn: on, in: group)
            return group
        }
        if let index = Self.keyItems.firstIndex(of: id), let key = Key(rawValue: index) {
            // Apple's own toolbar button: Apple's glass, hover and press. Its button never takes the keyboard from
            // the VM view (refusesFirstResponder is true on all three).
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: key.symbol, accessibilityDescription: key.tip)
            item.label = key.label
            item.toolTip = key.tip
            item.isBordered = true
            item.tag = key.rawValue
            item.target = self
            item.action = #selector(itemPressed(_:))
            item.autovalidates = false
            item.isEnabled = view != nil
            keyToolbarItems.append(item)
            return item
        }
        if id == Self.groupItem {
            // Apple's own toolbar buttons, one group, so they share one capsule.
            let group = NSToolbarItemGroup(itemIdentifier: id,
                                           images: Key.allCases.map { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.tip)! },
                                           selectionMode: .momentary, labels: Key.allCases.map(\.label),
                                           target: self, action: #selector(groupPressed(_:)))
            for (item, key) in zip(group.subitems, Key.allCases) { item.toolTip = key.tip }
            return group
        }
        guard id == Self.pillItem else { return nil }
        let pill = style == "compact"
            ? makePill(button: NSSize(width: 30, height: 22), symbolSize: 12, inset: 3, spacing: 2)
            : makePill(button: NSSize(width: 38, height: 28), symbolSize: 14, inset: 4, spacing: 4)
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = pill
        item.label = "Desktops"
        item.isBordered = false
        return item
    }

    // MARK: Sync clipboard

    static func clipboardImage(on: Bool) -> NSImage {
        NSImage(systemSymbolName: on ? "doc.on.clipboard.fill" : "doc.on.clipboard",
                accessibilityDescription: on ? "Sync clipboard: on" : "Sync clipboard: off")!
    }

    private func show(clipboardOn on: Bool, in group: NSToolbarItemGroup) {
        group.setSelected(on, at: 0)
        group.subitems.first?.image = Self.clipboardImage(on: on)
        group.subitems.first?.toolTip = clipboardTip(on: on)
    }

    private func clipboardTip(on: Bool) -> String {
        let windows = clipboard?.system == .windows
        if clipboard?.system == .android {
            guard on else { return "Sync clipboard: off. Click to share copied text with the phone." }
            return clipboard?.guestThere() == true ? "Sync clipboard: on. Text you copy on this Mac or the phone can be pasted on the other." : "Sync clipboard: on, connecting to the phone"
        }
        if clipboard?.system == .ubuntu {
            guard on else { return "Sync clipboard: off. Click to share the clipboard with Ubuntu." }
            return clipboard?.guestThere() == true ? "Sync clipboard: on. Anything you copy on this Mac or in Ubuntu can be pasted in the other." : "Sync clipboard: on. It starts once Ubuntu shows its desktop."
        }
        guard on else { return "Sync clipboard: off. Click to share the clipboard with \(windows ? "Windows" : "the virtual Mac")." }
        if windows, let clipboard, !clipboard.guestThere() {
            return clipboard.mayOpen() ? "Sync clipboard: on, adding Sparehost Companion to Windows" : "Sync clipboard: on. It starts once Windows shows its desktop (sign in there)."
        }
        if clipboard?.guestThere() == false {
            switch waitingFor {
            case .loginScreen?: return "Sync clipboard: on. It starts once the virtual Mac shows its desktop (log in there)."
            case .unseen?: return "Sync clipboard: on. It starts when this window shows the virtual Mac's desktop."
            default: return "Sync clipboard: on, starting Sparehost Companion in the virtual Mac"
            }
        }
        waitingFor = nil
        return "Sync clipboard: on. Anything you copy on " + (windows ? "this Mac or in Windows can be pasted in the other." : "either Mac can be pasted on the other.")
    }

    @objc private func clipboardPressed(_ sender: NSToolbarItemGroup) {
        guard clipboard != nil, let vmName else { return }
        let on = sender.isSelected(at: 0)
        ClipboardSwitch.set(on, machine: vmName)
        clipboardOnSince = on ? Date() : nil
        setupShown = false
        show(clipboardOn: on, in: sender)
        stderr("toolbar: Sync clipboard \(on ? "on" : "off")")
    }

    /// Every second: the tooltip follows the guest. If it is on and Sparehost Companion hasn't answered in 4 seconds,
    /// Sparehost opens it in the virtual Mac by itself, so the user never opens a file in the virtual Mac. It types only
    /// once it sees the logged-in desktop (Companion.open); until then (locked, not logged in, or this window not on
    /// screen) it says nothing, looks again a few seconds later, and logs only when what it waits for changes. Only if
    /// opening fails in a logged-in desktop does it say, once, how to open it by hand. If the Companion quits later
    /// (or the virtual Mac restarts), the same starts over 4 seconds after it stops answering; after a restart it
    /// usually opens by itself at login, and Sparehost then types nothing.
    private func refreshClipboard() {
        guard let clipboard, let group = clipboardItem else { return }
        let on = clipboard.isOn()
        group.subitems.first?.toolTip = clipboardTip(on: on)
        // Switched on anywhere (here, Settings or `sparehost set`), the 4 seconds start now.
        if !on { clipboardOnSince = nil } else if clipboardOnSince == nil { clipboardOnSince = Date() }
        let there = on && clipboard.guestThere()
        if there {
            setupShown = false
            interruptedTries = 0
            clipboardOnSince = Date()
        } else if companionWasThere, on, clipboard.mayOpen() {
            stderr("toolbar: Sparehost Companion stopped answering; opening it again if it doesn't come back in 4 seconds")
        }
        companionWasThere = there
        guard on, !setupShown, let since = clipboardOnSince, Date().timeIntervalSince(since) > 4, !clipboard.guestThere(), clipboard.mayOpen(),
              let window, window.isVisible, window.attachedSheet == nil else { return }
        setupShown = true
        if waitingFor == nil { stderr("toolbar: Sync clipboard is on, Sparehost Companion not running inside yet; opening it") }
        clipboard.openGuest { [weak self] outcome, why in
            guard let self else { return }
            if outcome == .loginScreen || outcome == .unseen {
                if self.waitingFor != outcome {
                    stderr("toolbar: Sparehost Companion waits: " + (outcome == .loginScreen ? "the virtual Mac isn't at its desktop (locked, not logged in, or setup screens)"
                                                                                               : "its screen isn't on show in this window"))
                }
                self.waitingFor = outcome
                self.setupShown = false
                if self.clipboardOnSince != nil { self.clipboardOnSince = Date() }
                return
            }
            self.waitingFor = nil
            if outcome == .interrupted, self.interruptedTries < 3 {
                self.interruptedTries += 1
                stderr("toolbar: Sparehost Companion: another app came to the front; trying again (\(self.interruptedTries) of 3)")
                self.setupShown = false
                if self.clipboardOnSince != nil { self.clipboardOnSince = Date().addingTimeInterval(6) }
                return
            }
            if outcome == .running { self.interruptedTries = 0 }
            guard outcome == .failed || outcome == .interrupted, let window = self.window, window.attachedSheet == nil else { return }
            let alert = NSAlert()
            if clipboard.system == .windows {
                guard clipboard.isOn() else { return }
                alert.messageText = "The clipboard isn't shared with Windows yet"
                alert.informativeText = (why ?? "Sparehost couldn't add Sparehost Companion to Windows. Restart it, then try again.")
                    .replacingOccurrences(of: ", then try again.", with: ", then turn Sync clipboard off and on.")
                alert.addButton(withTitle: "OK")
                alert.beginSheetModal(for: window)
                return
            }
            alert.messageText = "Open Sparehost Companion once"
            alert.informativeText = "Sparehost couldn't open it by itself. In the virtual Mac, open Finder, choose Go ▸ Go to Folder, type /Volumes/My Shared Files/tools and open Sparehost Companion. Syncing starts as soon as it runs; Sync clipboard stays on here."
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
        }
    }

    // MARK: Mute microphone

    static func micImage(muted: Bool) -> NSImage {
        NSImage(systemSymbolName: muted ? "mic.slash.fill" : "mic.fill",
                accessibilityDescription: muted ? "Microphone: muted" : "Microphone: on")!
    }

    private func show(micMuted muted: Bool, in group: NSToolbarItemGroup) {
        group.setSelected(mic != nil && !muted, at: 0)   // selected = on, like the camera and the clipboard (none: not on)
        group.subitems.first?.image = Self.micImage(muted: muted)
        group.subitems.first?.toolTip = micTip(muted: muted)
    }

    private func micTip(muted: Bool) -> String {
        guard mic != nil else { return "Mute microphone: for a running virtual Mac that started with its microphone on (its settings)." }
        if micBusy { return muted ? "Muting the virtual Mac's microphone…" : "Turning the virtual Mac's microphone back on…" }
        if let micProblem { return "Mute microphone didn't work: \(micProblem)" }
        return muted ? "Microphone muted: apps in the virtual Mac hear silence. Click to turn it back on."
                     : "Microphone on: apps in the virtual Mac hear this Mac's microphone. Click to mute it."
    }

    @objc private func micPressed(_ sender: NSToolbarItemGroup) {
        guard mic != nil, !micBusy else { show(micMuted: mic?.isMuted() ?? false, in: sender); return }
        setMic(muted: !sender.isSelected(at: 0))
    }

    /// Virtual Machine ▸ Microphone does what the button does, also when the toolbar is hidden or without it.
    func toggleMic() { if let mic { setMic(muted: !mic.isMuted()) } }

    private func setMic(muted: Bool) {
        guard let mic, !micBusy else { return }
        let target = vmName
        micBusy = true
        micProblem = nil
        if let micItem { show(micMuted: muted, in: micItem) }
        stderr("toolbar: microphone \(muted ? "mute" : "on")")
        mic.set(muted) { [weak self] problem in
            guard let self else { return }
            self.micBusy = false
            if let problem { stderr("toolbar: microphone: \(problem)") }
            guard self.vmName == target else { return }   // another tab is in front now: its own state shows
            self.micProblem = problem
            if let group = self.micItem { self.show(micMuted: self.mic?.isMuted() ?? false, in: group) }
        }
    }

    /// Every second: the button follows the virtual Mac (`sparehost set NAME mute` changes it too).
    private func refreshMic() {
        guard let group = micItem, !micBusy else { return }
        show(micMuted: mic?.isMuted() ?? false, in: group)
    }

    // MARK: Share camera

    static func cameraImage(on: Bool) -> NSImage {
        NSImage(systemSymbolName: on ? "video.fill" : "video.slash.fill",
                accessibilityDescription: on ? "Camera: shared" : "Camera: not shared")!
    }

    private func show(cameraOn on: Bool, in group: NSToolbarItemGroup) {
        group.setSelected(on, at: 0)
        group.subitems.first?.image = Self.cameraImage(on: on)
        group.subitems.first?.toolTip = cameraTip(on: on)
    }

    private func cameraTip(on: Bool) -> String {
        guard let camera else { return "Share camera: for a running virtual Mac." }
        if cameraBusy { return on ? "Sharing this Mac's camera…" : "Stopping this Mac's camera…" }
        if let cameraFailure { return "Share camera didn't work: \(cameraFailure)" }
        let status = camera.status()
        if !camera.isReady() { return "Camera: \(status) Click to open its settings." }
        return (on ? "Camera shared: apps in the virtual Mac see this Mac's camera (OBS Virtual Camera). Click to stop."
                   : "Camera not shared: apps in the virtual Mac see a “Camera off” picture. Click to share this Mac's camera.")
            + "\n" + status
    }

    @objc private func cameraPressed(_ sender: NSToolbarItemGroup) {
        guard camera != nil, !cameraBusy else { show(cameraOn: camera?.isOn() ?? false, in: sender); return }
        setCamera(on: sender.isSelected(at: 0))
    }

    /// Virtual Machine ▸ Share Camera does what the button does, also when the toolbar is hidden or without it.
    func toggleCamera() { if let camera { setCamera(on: !camera.isOn()) } }

    private func setCamera(on: Bool) {
        guard let camera, !cameraBusy else { return }
        if !camera.isReady() {
            if let cameraItem { show(cameraOn: false, in: cameraItem) }
            stderr("toolbar: camera: not set up; opening its settings")
            camera.openSettings()
            return
        }
        let target = vmName
        cameraBusy = true
        cameraFailure = nil
        if let cameraItem { show(cameraOn: on, in: cameraItem) }
        stderr("toolbar: camera \(on ? "share" : "stop")")
        camera.set(on) { [weak self] problem in
            guard let self else { return }
            self.cameraBusy = false
            if let problem { stderr("toolbar: camera: \(problem)") }
            guard self.vmName == target else { return }
            self.cameraFailure = problem
            if let group = self.cameraItem { self.show(cameraOn: self.camera?.isOn() ?? false, in: group) }
        }
    }

    /// Every second: the button follows the virtual Mac (`sparehost set NAME share-camera` changes it too).
    private func refreshCamera() {
        guard let group = cameraItem, !cameraBusy else { return }
        show(cameraOn: camera?.isOn() ?? false, in: group)
    }

    @objc private func itemPressed(_ sender: NSToolbarItem) {
        guard let key = Key(rawValue: sender.tag) else { return }
        press(key)
    }

    @objc private func groupPressed(_ sender: NSToolbarItemGroup) {
        guard let key = Key(rawValue: sender.selectedIndex) else { return }
        press(key)
    }

    // MARK: The pill: a strip of buttons, sized for a title bar

    private func makePill(button size: NSSize, symbolSize: CGFloat, inset: CGFloat, spacing: CGFloat) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = spacing
        stack.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        for key in Key.allCases {
            let b = ToolbarStripButton()
            b.image = NSImage(systemSymbolName: key.symbol, accessibilityDescription: key.tip)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .semibold))
            b.isBordered = false
            b.imagePosition = .imageOnly
            b.contentTintColor = .labelColor
            b.toolTip = key.tip
            b.setAccessibilityLabel(key.tip)
            b.tag = key.rawValue
            b.target = self
            b.action = #selector(buttonPressed(_:))
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: size.width).isActive = true
            b.heightAnchor.constraint(equalToConstant: size.height).isActive = true
            stack.addArrangedSubview(b)
            buttons.append(b)
        }
        let count = CGFloat(Key.allCases.count)
        let frame = NSRect(x: 0, y: 0, width: size.width * count + spacing * (count - 1) + inset * 2, height: size.height + inset * 2)
        stack.frame = frame
        stack.autoresizingMask = [.width, .height]
        let radius = frame.height / 2
        if #available(macOS 26.0, *) {
            // macOS 26: Liquid Glass.
            let glass = NSGlassEffectView(frame: frame)
            glass.cornerRadius = radius
            glass.contentView = stack
            return glass
        }
        // Older macOS: a blur with the Dock's two edge lines (white 15% inside, black 25% outside).
        let fx = NSVisualEffectView(frame: frame)
        fx.material = .hudWindow
        fx.blendingMode = .withinWindow
        fx.state = .active
        fx.maskImage = Self.pillMask(radius: radius)
        fx.addSubview(stack)
        let edge = ToolbarEdgeView(frame: frame)
        edge.radius = radius
        edge.autoresizingMask = [.width, .height]
        fx.addSubview(edge)
        return fx
    }

    private static func pillMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    // MARK: Pressing

    @objc private func buttonPressed(_ sender: NSButton) {
        guard let key = Key(rawValue: sender.tag) else { return }
        press(key)
    }

    func press(_ key: Key) {
        let route = toolbarPrefs.string(forKey: "keys") == "helper" ? "helper" : "view"
        stderr("toolbar: \(key.label) → \(key.chord) via \(route)")
        if route == "helper" { viaHelper(key.chord); return }
        guard let view else { stderr("toolbar: no VM view"); return }
        GuestKeys.controlArrow(key.arrow, into: view)
    }
}

// MARK: - Button and edge

// The soft pill behind each icon, with fluid motion and a barely noticeable hover and pressed state: white 5% on hover, 8%
// pressed, and fades only: in over 0.12 s on hover, to pressed in 0.05 s, back to hover in 0.22 s on release,
// out over 0.28 s. The button tracks the press itself (pressed while the pointer stays on it, acts on release
// over it), so AppKit adds no pressed look of its own, and it never takes keyboard focus from the VM view.
final class ToolbarStripButton: NSButton {
    static var hoverAlpha: CGFloat { CGFloat(toolbarNumber("hoverAlpha", 0.05)) }
    static var pressedAlpha: CGFloat { CGFloat(toolbarNumber("pressedAlpha", 0.08)) }
    private var hovering = false
    private var pressed = false
    private var level: CGFloat = 0

    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { super.init(coder: coder); wantsLayer = true }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func layout() { super.layout(); layer?.cornerRadius = bounds.height / 2 }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; update() }
    override func mouseExited(with event: NSEvent) { hovering = false; update() }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = pill(level)
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true; update()
        var inside = true
        while let e = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                      inMode: .eventTracking, dequeue: true) {
            inside = bounds.contains(convert(e.locationInWindow, from: nil))
            if e.type == .leftMouseUp { break }
            if pressed != inside { pressed = inside; update() }
        }
        pressed = false; hovering = inside; update()
        if inside, let action { NSApp.sendAction(action, to: target, from: self) }
    }

    /// Shows a state without a pointer: used to draw the design board.
    func show(hover: Bool, pressed: Bool) { hovering = hover; self.pressed = pressed; update() }

    /// Picks up a changed hoverAlpha or pressedAlpha straight away, without a fade.
    func refresh() {
        let target = pressed ? Self.pressedAlpha : (hovering ? Self.hoverAlpha : 0)
        guard target != level else { return }
        level = target
        layer?.backgroundColor = pill(target)
    }

    private func pill(_ alpha: CGFloat) -> CGColor {
        var c = NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { c = NSColor.labelColor.withAlphaComponent(alpha).cgColor }
        return c
    }

    private func update() {
        let target = pressed ? Self.pressedAlpha : (hovering ? Self.hoverAlpha : 0)
        guard target != level, let layer else { return }
        let duration: Double
        if pressed { duration = toolbarNumber("pressIn", 0.05) }
        else if target > level { duration = toolbarNumber("hoverIn", 0.12) }
        else if hovering { duration = toolbarNumber("release", 0.22) }
        else { duration = toolbarNumber("hoverOut", 0.28) }
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        fade.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        fade.toValue = pill(target)
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: target > level ? .easeOut : .easeInEaseOut)
        level = target
        layer.backgroundColor = pill(target)
        layer.add(fade, forKey: "pill")
    }
}

/// The Dock's two edge lines (measured on the Dock), for macOS before 26; takes no clicks.
final class ToolbarEdgeView: NSView {
    var radius: CGFloat = 13 { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let outer = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
        outer.lineWidth = 1
        NSColor.black.withAlphaComponent(0.25).setStroke()
        outer.stroke()
        let inner = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: radius - 1.5, yRadius: radius - 1.5)
        inner.lineWidth = 1
        NSColor.white.withAlphaComponent(0.15).setStroke()
        inner.stroke()
    }
}
