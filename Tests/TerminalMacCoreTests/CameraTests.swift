import XCTest
import CoreGraphics
import Foundation
@testable import TerminalMacCore

/// Camera (1.1.5): OBS's settings, macOS's word on its camera extension, and Sparehost's clicks that allow it. The
/// screens are test 2.0's (a copy of vm2, macOS 26.6.2, 1280 × 800 points, 2026-12-15).
final class CameraTests: XCTestCase {
    let size = CGSize(width: 1280, height: 800)
    /// A line of text at its place in points (its middle), as Vision reads it (0 to 1 from the top-left).
    func box(_ text: String, _ x: CGFloat, _ y: CGFloat, width: CGFloat = 120) -> ScreenTextBox {
        ScreenTextBox(text, CGRect(x: (x - width / 2) / size.width, y: (y - 8) / size.height, width: width / size.width, height: 16 / size.height))
    }
    func point(_ answer: CameraApproval) -> CGPoint? {
        var at: CGPoint?
        switch answer {
        case .click(let p), .flipSwitch(let p), .closeNote(let p): at = p
        default: break
        }
        if let p = at { return CGPoint(x: (p.x * size.width).rounded(), y: (p.y * size.height).rounded()) }
        return nil
    }

    func testExtensionStateFromSystemExtensionsList() {
        let waiting = """
        1 extension(s)
        --- com.apple.system_extension.cmio
        enabled\tactive\tteamID\tbundleID (version)\tname\t[state]
        \t\t2MMRE5MTB8\tcom.obsproject.obs-studio.mac-camera-extension (33.0.3/33.0.3)\tOBS Virtual Camera\t[activated waiting for user]
        """
        let enabled = """
        1 extension(s)
        --- com.apple.system_extension.cmio
        enabled\tactive\tteamID\tbundleID (version)\tname\t[state]
        *\t*\t2MMRE5MTB8\tcom.obsproject.obs-studio.mac-camera-extension (33.0.3/33.0.3)\tOBS Virtual Camera\t[activated enabled]
        """
        XCTAssertEqual(SystemExtensions.state(of: CameraLink.extensionID, inList: waiting), .waiting)
        XCTAssertEqual(SystemExtensions.state(of: CameraLink.extensionID, inList: enabled), .enabled)
        XCTAssertEqual(SystemExtensions.state(of: CameraLink.extensionID, inList: "0 extension(s)"), .missing)
        // Its switch was turned off again: it waits for the same yes.
        let disabled = enabled.replacingOccurrences(of: "[activated enabled]", with: "[activated disabled]")
        XCTAssertEqual(SystemExtensions.state(of: CameraLink.extensionID, inList: disabled), .waiting)
    }

    func testMacOSBoxOpensSystemSettings() {
        let boxes = [box("“OBS” would like to use a new", 628, 229, width: 200), box("camera extension", 589, 245),
                     box("OK", 640, 372, width: 20), box("Open System Settings", 640, 407, width: 140)]
        XCTAssertEqual(point(CameraApproval.next(boxes, enabled: false, hasPassword: false, points: size)), CGPoint(x: 640, y: 407))
        XCTAssertEqual(CameraApproval.next(boxes, enabled: true, hasPassword: false, points: size), .nothing)
    }

    func testSwitchOnTheCameraExtensionsSheet() {
        let boxes = [box("Camera Extensions", 535, 182), box("OBS", 490, 272, width: 26), box("OBS Virtual Camera", 528, 289, width: 102),
                     box("Done", 822, 577, width: 36),
                     // the page under the sheet: the same words lower down
                     box("Camera Extensions", 631, 646), box("OBS Virtual Camera", 624, 661, width: 102)]
        XCTAssertEqual(point(CameraApproval.next(boxes, enabled: false, hasPassword: false, points: size)), CGPoint(x: 802, y: 281))
        XCTAssertEqual(point(CameraApproval.next(boxes, enabled: false, hasPassword: false, points: size, switchNudge: 6)), CGPoint(x: 796, y: 281))
        guard case .flipSwitch = CameraApproval.next(boxes, enabled: false, hasPassword: false, points: size) else { XCTFail("not the switch"); return }
        // Allowed: Done.
        XCTAssertEqual(point(CameraApproval.next(boxes, enabled: true, hasPassword: false, points: size)), CGPoint(x: 822, y: 577))
    }

    func testPasswordBox() {
        let boxes = [box("System Extensions", 593, 229), box("System Extensions is trying to", 623, 261, width: 180),
                     box("Enter your password to allow this.", 625, 309, width: 190), box("VM2", 545, 345, width: 30),
                     box("Password", 560, 377, width: 60), box("Cancel", 581, 419, width: 44), box("OK", 698, 419, width: 20),
                     box("Done", 822, 577, width: 36)]
        XCTAssertEqual(point(CameraApproval.next(boxes, enabled: false, hasPassword: false, points: size)), CGPoint(x: 698, y: 419))
        XCTAssertEqual(CameraApproval.next(boxes, enabled: false, hasPassword: true, points: size), .needsPassword)
        // Allowed already: the box of a second click on the switch, which would turn it off. Cancel, with or without a password.
        XCTAssertEqual(point(CameraApproval.next(boxes, enabled: true, hasPassword: false, points: size)), CGPoint(x: 581, y: 419))
        XCTAssertEqual(point(CameraApproval.next(boxes, enabled: true, hasPassword: true, points: size)), CGPoint(x: 581, y: 419))
    }

    /// Seen on a copy of vm2 on a busy Mac, 2026-12-15: it lies over the Camera Extensions sheet, whose words still show.
    func testClosesTheDisablingNote() {
        let boxes = [box("System Settings", 107, 14), box("OBS", 490, 272, width: 26), box("OBS Virtual Camera", 528, 289, width: 102),
                     box("Note: Disabling the system", 640, 320, width: 180), box("extension will make sure that it will", 640, 336, width: 200),
                     box("OK", 640, 425, width: 20), box("Done", 822, 577, width: 36)]
        for enabled in [false, true] {
            let answer = CameraApproval.next(boxes, enabled: enabled, hasPassword: false, points: size)
            guard case .closeNote = answer else { XCTFail("not the note"); return }
            XCTAssertEqual(point(answer), CGPoint(x: 640, y: 425))
        }
    }

    func testQuitsSystemSettingsOnceAllowed() {
        let boxes = [box("System Settings", 107, 14), box("Login Items & Extensions", 683, 90, width: 180)]
        XCTAssertEqual(CameraApproval.next(boxes, enabled: true, hasPassword: false, points: size), .quitFront)
        XCTAssertEqual(CameraApproval.next(boxes, enabled: false, hasPassword: false, points: size), .nothing)
        // Some other app in front: nothing.
        XCTAssertEqual(CameraApproval.next([box("Google Chrome", 100, 14)], enabled: true, hasPassword: false, points: size), .nothing)
    }

    func testObsSettings() throws {
        let files = ObsConfig.files(home: "/tmp/home", password: "secret")
        XCTAssertTrue(String(decoding: files["global.ini"]!, as: UTF8.self).contains("Renderer=Metal"))
        XCTAssertTrue(String(decoding: files["global.ini"]!, as: UTF8.self).contains("LastVersion=553648131"))
        XCTAssertTrue(String(decoding: files["global.ini"]!, as: UTF8.self).contains("MacOSPermissionsDialogLastShown=1"))
        XCTAssertTrue(String(decoding: files["user.ini"]!, as: UTF8.self).contains("FirstRun=true"))
        XCTAssertTrue(String(decoding: files["user.ini"]!, as: UTF8.self).contains("ConfirmOnExit=false"))
        let scene = try XCTUnwrap(JSONSerialization.jsonObject(with: files["basic/scenes/Untitled.json"]!) as? [String: Any])
        let sources = try XCTUnwrap(scene["sources"] as? [[String: Any]])
        let media = try XCTUnwrap(sources.first { $0["id"] as? String == "ffmpeg_source" })
        XCTAssertEqual((media["settings"] as? [String: Any])?["input"] as? String, "http://127.0.0.1:21330/cam.mjpg")
        XCTAssertNil(scene["DesktopAudioDevice1"]); XCTAssertNil(scene["AuxAudioDevice1"])   // OBS never holds the mic
        let socket = try XCTUnwrap(JSONSerialization.jsonObject(with: files["plugin_config/obs-websocket/config.json"]!) as? [String: Any])
        XCTAssertEqual(socket["server_password"] as? String, "secret")
        XCTAssertEqual(socket["server_enabled"] as? Bool, true)
        XCTAssertEqual(socket["first_load"] as? Bool, false)
        XCTAssertEqual(CameraLink.obsVersionNumber, 553648131)
    }
}
