// Camera (1.1.5): what Sparehost and Sparehost Companion agree on, and the pure rules both use, tested by scripts/test.sh.
//
// Apple's engine gives a virtual Mac no camera. Sparehost gives it one through OBS Studio's own virtual camera (a
// signed, notarized camera extension), set up by Sparehost, not by hand:
//   1. Sparehost downloads OBS once on this Mac (a pinned version, checked by size, checksum and signature) and puts a
//      copy in the virtual Mac's shared folder.
//   2. Sparehost Companion inside copies it to /Applications, writes OBS's settings (no first-run boxes, Metal, one
//      source that reads the picture from the companion), opens it hidden and starts its virtual camera.
//   3. macOS asks once to allow OBS's camera extension; Sparehost answers inside the virtual Mac with its own clicks
//      (CameraApproval), as it answers the shut-down box.
//   4. While "Share camera" is on, Sparehost sends this Mac's camera, frame by frame, over the direct line (a second
//      port of the clipboard's virtio socket), and the companion serves it to OBS on the virtual Mac's own 127.0.0.1.
// Test 2.0 (2026-12-15, a copy of vm2) proved each step by hand.
import Foundation
import CoreGraphics

public enum CameraLink {
    /// The camera's direct line: Sparehost listens on this port of the virtual Mac's socket device (the clipboard's is
    /// 21328), only for a virtual Mac whose Camera is on.
    public static let port: UInt32 = 21329
    /// Inside the virtual Mac: the companion serves the picture to OBS here, on 127.0.0.1 only.
    public static let localPort: UInt16 = 21330
    public static let streamPath = "/cam.mjpg"
    public static var streamURL: String { "http://127.0.0.1:\(localPort)\(streamPath)" }
    /// OBS's own remote control (obs-websocket), on in Sparehost's OBS with a new random password at every launch.
    public static let websocketPort = 4455

    // The OBS release Sparehost uses: one tested version, never "the latest".
    public static let obsVersion = "33.0.3"
    /// OBS's own number for its version (major << 24 | minor << 16 | patch), as it writes in global.ini.
    public static let obsVersionNumber = (33 << 24) | (0 << 16) | 3
    public static let obsFileName = "OBS-Studio-33.0.3-macOS-Apple.dmg"
    public static let obsURL = URL(string: "https://github.com/obsproject/obs-studio/releases/download/33.0.3/OBS-Studio-33.0.3-macOS-Apple.dmg")!
    public static let obsBytes: Int64 = 209_590_030
    /// GitHub's digest for the file, checked again on this Mac (2026-12-15).
    public static let obsSHA256 = "92212873b6f84c54285203cac3f846590ac00dfad76b312cf266100ff5edf0c8"
    /// Wizards of OBS LLC's Apple Developer ID team: OBS.app must be signed by it.
    public static let obsTeam = "2MMRE5MTB8"
    public static let obsBundleID = "com.obsproject.obs-studio"
    public static let extensionID = "com.obsproject.obs-studio.mac-camera-extension"
    /// The camera's name inside the virtual Mac.
    public static let deviceName = "OBS Virtual Camera"
    /// In the virtual Mac's shared folder (exchange/obs): Sparehost's checked copy of OBS's disk image, for the companion
    /// to open and install from. Not OBS.app itself: an app read through the shared folder loses its frameworks' links
    /// ("Too many levels of symbolic links", test 2.2), while a disk image opened inside keeps them (test 2.0).
    public static let dropFolder = "obs"
    /// System Settings ▸ Login Items & Extensions ▸ Camera Extensions, opened straight at the sheet with OBS's switch
    /// (found in macOS 26's LoginItems settings and tried in test 2.2).
    public static let extensionSettingsURL =
        "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.cmio.extension-point"
    public static let dropFile = "OBS.dmg"
    public static var guestDrop: String { "/Volumes/My Shared Files/control/\(dropFolder)/\(dropFile)" }

    /// The line's messages (dictionaries, "t" says which), over TerminalMacCore's Line:
    ///   hello   companion → Sparehost, once: its build
    ///   camera  Sparehost → companion, on connecting and when anything changes: "share" (Bool), "obs" (where OBS is
    ///           in the shared folder, or "" while Sparehost is still getting it), "note" (what the picture says while
    ///           no camera is shared)
    ///   frame   Sparehost → companion: "jpeg" (Data), one picture from this Mac's camera
    ///   state   companion → Sparehost, when it changes: "obs" (ObsState), "extension" (ExtensionState), "live"
    ///           (Bool: OBS's virtual camera is on), "inUse" (Bool or absent: an app reads the camera), "hasPassword",
    ///           "problem" (text or absent), "picture" (Bool: OBS reads the picture and macOS lists its camera)
    ///   off       Sparehost → companion: the camera was turned off; the companion closes OBS and the line
    ///   retry     Sparehost → companion: Try Again after a problem
    ///   settings  Sparehost → companion: open System Settings at Camera Extensions (extensionSettingsURL), when macOS
    ///           waits for the yes but shows no box (it asks once per request: test 2.2's second start)
    ///   ping    either way, every second
    public enum ObsState: String { case missing, copying, installed, running, failed }
}

// MARK: - macOS's word on OBS's camera extension

public enum ExtensionState: String, Equatable {
    /// macOS doesn't know it: OBS hasn't asked yet (it asks at its first start).
    case missing
    /// OBS asked; macOS waits for the person (or Sparehost) to allow it in System Settings.
    case waiting
    case enabled
}

public enum SystemExtensions {
    /// Reads `systemextensionsctl list`: the line with the extension's identifier says "[activated enabled]" once allowed,
    /// "[activated waiting for user]" before, and "[activated disabled]" once its switch was turned off again: it needs
    /// the same yes, on the same switch. A line "terminated waiting to uninstall" (an older copy) doesn't count.
    public static func state(of identifier: String, inList list: String) -> ExtensionState {
        var seen = false
        for line in list.split(separator: "\n") where line.contains(identifier) {
            if line.contains("[activated enabled]") { return .enabled }
            if line.contains("waiting for user") || line.contains("[activated disabled]") { seen = true }
        }
        return seen ? .waiting : .missing
    }
}

// MARK: - OBS's settings, written by Sparehost Companion before it opens OBS

/// Sparehost's OBS: no first-run boxes, Metal, 1280×720 at 30 frames, one source (the picture from Sparehost Companion),
/// no sound sources, its remote control on for 127.0.0.1. Found in test 2.0 (2026-12-15):
///   - the Review App Permissions box: global.ini MacOSPermissionsDialogLastShown=1;
///   - the Auto-Configuration Wizard: user.ini FirstRun=true (OBS sets it once the wizard has been offered);
///   - "what's new": global.ini LastVersion = this version's number;
///   - "Check for updates automatically?": EnableAutoUpdates=false here and Sparkle's own keys (ObsConfig.updaterKeys);
///   - quitting while its camera runs asks first unless ConfirmOnExit=false;
///   - OpenGL in a virtual Mac is Apple's software renderer (6–9 frames a second at 27% CPU); Metal gives 30 at 7.5%.
public enum ObsConfig {
    /// Files under ~/Library/Application Support/obs-studio, by their path there.
    public static func files(home: String, password: String) -> [String: Data] {
        [
            "global.ini": Data(globalIni(home: home).utf8),
            "user.ini": Data(userIni().utf8),
            "basic/profiles/Untitled/basic.ini": Data(basicIni().utf8),
            "basic/scenes/Untitled.json": sceneJSON(),
            "plugin_config/obs-websocket/config.json": websocketConfig(password: password),
            marker: Data("Sparehost writes this OBS's settings each time it opens it. Your own OBS settings, if there were any, were moved to a folder named obs-studio before Sparehost.\n".utf8),
        ]
    }
    /// Tells Sparehost's OBS settings folder from someone's own.
    public static let marker = "sparehost.txt"

    /// Sparkle's keys in OBS's own settings (com.obsproject.obs-studio): never ask about updates, never update by itself.
    /// Sparehost decides OBS's version.
    public static let updaterKeys: [String: Bool] = ["SUEnableAutomaticChecks": false, "SUAutomaticallyUpdate": false, "SUHasLaunchedBefore": true]

    /// How OBS is opened: hidden in its menu bar item, with no "didn't shut down properly" box after a crash or a
    /// virtual Mac turned off.
    public static let launchArguments = ["--minimize-to-tray", "--disable-shutdown-check"]

    public static func globalIni(home: String) -> String {
        let support = home + "/Library/Application Support"
        return """
        [General]
        MaxLogs=10
        InfoIncrement=-1
        ProcessPriority=Normal
        EnableAutoUpdates=false
        BrowserHWAccel=true
        MacOSPermissionsDialogLastShown=1
        LastVersion=\(CameraLink.obsVersionNumber)

        [Video]
        Renderer=Metal
        DisableOSXVSync=true
        ResetOSXVSyncOnExit=true

        [Locations]
        Configuration=\(support)
        SceneCollections=\(support)
        Profiles=\(support)
        PluginManagerSettings=\(support)

        """
    }

    public static func userIni() -> String {
        """
        [General]
        Pre19Defaults=false
        Pre21Defaults=false
        Pre23Defaults=false
        Pre24.1Defaults=false
        ConfirmOnExit=false
        HotkeyFocusType=NeverDisableHotkeys
        YtDockCleanupDone=true
        FirstRun=true

        [BasicWindow]
        SysTrayEnabled=true
        SysTrayWhenStarted=true
        SysTrayMinimizeToTray=true
        PreviewEnabled=false
        ShowTransitions=true
        ShowStatusBar=true

        [Basic]
        Profile=Untitled
        ProfileDir=Untitled
        SceneCollection=Untitled
        SceneCollectionFile=Untitled.json
        ConfigOnNewProfile=true

        """
    }

    public static func basicIni() -> String {
        """
        [General]
        Name=Untitled

        [Output]
        Mode=Simple

        [Video]
        BaseCX=1280
        BaseCY=720
        OutputCX=1280
        OutputCY=720
        FPSType=0
        FPSCommon=30
        FPSInt=30
        FPSNum=30
        FPSDen=1
        ScaleType=bicubic
        ColorFormat=NV12
        ColorSpace=709
        ColorRange=Partial

        [Audio]
        SampleRate=48000
        ChannelSetup=Stereo

        """
    }

    /// One scene with one source: OBS's media source reading the companion's picture (MJPEG over HTTP on 127.0.0.1),
    /// filling 1280×720, muted. No Desktop Audio or Mic source, so OBS never holds the microphone.
    public static func sceneJSON() -> Data {
        let sceneID = "5b6c1a4e-0d3f-4e65-9d38-3f0a2c7e5a10"
        let sourceID = "8a0e7f52-6c1d-4b8e-a5f3-2d9c4e1b7f60"
        let item: [String: Any] = [
            "name": "Sparehost camera", "source_uuid": sourceID, "visible": true, "locked": true, "rot": 0.0,
            "pos": ["x": 0.0, "y": 0.0], "scale": ["x": 1.0, "y": 1.0], "align": 5,
            "bounds_type": 2, "bounds_align": 0, "bounds_crop": false, "bounds": ["x": 1280.0, "y": 720.0],
            "crop_left": 0, "crop_top": 0, "crop_right": 0, "crop_bottom": 0, "id": 1, "group_item_backup": false,
            "scale_filter": "disable", "blend_method": "default", "blend_type": "normal", "private_settings": [String: Any](),
        ]
        func source(_ name: String, _ uuid: String, _ id: String, _ settings: [String: Any], muted: Bool) -> [String: Any] {
            ["prev_ver": CameraLink.obsVersionNumber, "name": name, "uuid": uuid, "id": id, "versioned_id": id,
             "settings": settings, "mixers": 0, "sync": 0, "flags": 0, "volume": 1.0, "balance": 0.5, "enabled": true,
             "muted": muted, "push-to-mute": false, "push-to-mute-delay": 0, "push-to-talk": false, "push-to-talk-delay": 0,
             "hotkeys": [String: Any](), "deinterlace_mode": 0, "deinterlace_field_order": 0, "monitoring_type": 0,
             "monitoring_enabled": false, "private_settings": [String: Any]()]
        }
        var scene = source("Scene", sceneID, "scene", ["id_counter": 1, "custom_size": false, "items": [item]], muted: false)
        scene["canvas_uuid"] = "6c69626f-6273-4c00-9d88-c5136d61696e"     // OBS's main canvas, the same in every OBS
        let media = source("Sparehost camera", sourceID, "ffmpeg_source", [
            "is_local_file": false, "input": CameraLink.streamURL, "input_format": "mpjpeg",
            "reconnect_delay_sec": 1, "restart_on_activate": false, "close_when_inactive": false, "hw_decode": false,
            "clear_on_media_end": false, "buffering_mb": 1,
        ], muted: true)
        let collection: [String: Any] = [
            "name": "Untitled", "sources": [scene, media], "groups": [Any](), "scene_order": [["name": "Scene"]],
            "current_scene": "Scene", "current_program_scene": "Scene", "canvases": [Any](),
            "current_transition": "Fade", "transition_duration": 300, "transitions": [Any](),
            "quick_transitions": [Any](), "saved_projectors": [Any](), "preview_locked": false,
            "virtual-camera": ["type2": 3], "version": 2,
        ]
        return (try? JSONSerialization.data(withJSONObject: collection, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    /// obs-websocket 5's settings (OBS 30 and later keep them here): on, port 4455, a password, no pop-ups.
    public static func websocketConfig(password: String) -> Data {
        let config: [String: Any] = ["alerts_enabled": false, "auth_required": true, "first_load": false,
                                     "server_enabled": true, "server_password": password, "server_port": CameraLink.websocketPort]
        return (try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}

// MARK: - Allowing the camera extension inside the virtual Mac, by Sparehost's clicks

/// What Sparehost does next on the virtual Mac's screen while OBS's camera extension waits for a yes (test 2.0,
/// macOS 26, 2026-12-15): macOS's box "“OBS” would like to use a new camera extension" ▸ Open System Settings, which
/// opens Login Items & Extensions with its Camera Extensions sheet ▸ the OBS Virtual Camera switch ▸ a "System
/// Extensions" password box ▸ OK (a virtual Mac with no password: the field stays empty) ▸ Done ▸ quit System Settings.
/// Nothing is typed. A virtual Mac with a password: Sparehost stops at that box for the person.
public enum CameraApproval: Equatable {
    case click(CGPoint)
    /// Quit the app in front (System Settings, once it's allowed).
    case quitFront
    /// The password box of a virtual Mac that has a password: only the person can answer it.
    case needsPassword
    /// The OBS Virtual Camera switch. It has its own case because it must not be clicked twice: the second click turns
    /// the camera off again.
    case flipSwitch(CGPoint)
    /// OK on macOS's "Note: Disabling the system extension…": the switch was turned off, by a second click or a person.
    /// The box covers the sheet until it is closed.
    case closeNote(CGPoint)
    case nothing

    /// `enabled`: macOS already says the extension is allowed. `points`: the screen's size in points (the switch has no
    /// words, so it is found from the words around it). `switchNudge`: points left (+) or right (−) of the usual place,
    /// for a second try when a click missed.
    public static func next(_ boxes: [ScreenTextBox], enabled: Bool, hasPassword: Bool,
                            points: CGSize, switchNudge: CGFloat = 0) -> CameraApproval {
        // macOS's own box, before anything is allowed.
        // Its question wraps ("“OBS” would like to use a new" / "camera extension"), so the two halves are looked for.
        if ScreenText.contains("would like to use", in: boxes), ScreenText.contains("camera extension", in: boxes),
           let open = ScreenText.find("Open System Settings", in: boxes) {
            return enabled ? .nothing : .click(open.center)
        }
        // macOS's note after the switch was turned off; its text wraps, so the start of it is looked for.
        if ScreenText.contains("Disabling the system", in: boxes),
           let ok = boxes.filter({ ScreenText.normalized($0.text) == "ok" }).max(by: { $0.rect.midY < $1.rect.midY }) {
            return .closeNote(ok.center)
        }
        // The password box the switch brings.
        if ScreenText.contains("System Extensions", in: boxes), ScreenText.contains("Enter your password", in: boxes) {
            // Allowed already: this box belongs to a second click on the switch, which would turn it off again (a busy Mac
            // showed the first box only after that click, 2026-12-15).
            if enabled { return ScreenText.find("Cancel", in: boxes).map { .click($0.center) } ?? .nothing }
            guard !hasPassword else { return .needsPassword }
            guard let ok = boxes.filter({ ScreenText.normalized($0.text) == "ok" }).max(by: { $0.rect.midY < $1.rect.midY }) else { return .nothing }
            return .click(ok.center)
        }
        // The Camera Extensions sheet: its Done button, and the OBS Virtual Camera line above it.
        if let done = boxes.first(where: { ScreenText.normalized($0.text) == "done" }),
           let line = boxes.filter({ ScreenText.normalized($0.text) == "obs virtual camera" && $0.rect.midY < done.rect.midY
                                       && $0.rect.minX < done.rect.minX })
                          .min(by: { $0.rect.midY < $1.rect.midY }) {
            if enabled { return .click(done.center) }
            // The switch sits on the line's row, 20 points left of Done's middle (Done and the switch's "…" button
            // share the sheet's right edge); the row's middle is between "OBS" and "OBS Virtual Camera".
            let dx = (20 + switchNudge) / points.width
            let title = boxes.first { ScreenText.normalized($0.text) == "obs" && $0.rect.midY < line.rect.midY
                && line.rect.midY - $0.rect.midY < 30 / points.height && abs($0.rect.minX - line.rect.minX) < 20 / points.width }
            let y = title.map { ($0.rect.midY + line.rect.midY) / 2 } ?? (line.rect.midY - 9 / points.height)
            return .flipSwitch(CGPoint(x: done.rect.midX - dx, y: y))
        }
        // Allowed, the sheet closed: System Settings still in front on Login Items & Extensions.
        if enabled, ScreenText.contains("Login Items & Extensions", in: boxes),
           boxes.contains(where: { ScreenText.normalized($0.text) == "system settings" && $0.rect.midY < 0.04 }) {
            return .quitFront
        }
        return .nothing
    }
}
