import XCTest
@testable import TerminalMacCore

final class SettingsCatalogTests: XCTestCase {
    func testEverySettingsSwitchHasACommandName() {
        let app = SettingsCatalog.all.filter { $0.scope == .app }.map(\.name)
        let machine = SettingsCatalog.all.filter { $0.scope == .machine }.map(\.name)
        XCTAssertEqual(app, ["toolbar-in-full-screen", "ask-before-closing-tab", "check-updates", "install-updates"])
        XCTAssertEqual(machine, ["clipboard", "sound", "microphone", "mute", "camera", "share-camera", "passwordless", "unlocked", "awake", "screen", "memory", "storage"])
    }

    func testNamesAreUniqueWithinAScope() {
        for scope in [SettingInfo.Scope.app, .machine] {
            let names = SettingsCatalog.all.filter { $0.scope == scope }.map(\.name)
            XCTAssertEqual(Set(names).count, names.count)
        }
    }

    func testSetForAVirtualMac() throws {
        let parsed = try SettingsCatalog.parseSet(["vm1", "clipboard", "on"])
        XCTAssertEqual(parsed.machine, "vm1")
        XCTAssertEqual(parsed.setting.name, "clipboard")
        XCTAssertEqual(parsed.value, "on")
    }

    func testSoundAndMicrophoneAreOnUnlessTurnedOff() throws {
        for name in ["sound", "microphone"] {
            let setting = try SettingsCatalog.named(name, scope: .machine)
            XCTAssertEqual(setting.kind, .pref(key: name, fallback: true))
            XCTAssertEqual(try SettingsCatalog.parseSet(["vm1", name, "off"]).value, "off")
        }
    }

    func testMuteIsLiveAndTakesOnOrOff() throws {
        let setting = try SettingsCatalog.named("mute", scope: .machine)
        XCTAssertEqual(setting.kind, .live)
        XCTAssertEqual(setting.values, ["on", "off"])
        XCTAssertEqual(try SettingsCatalog.parseSet(["vm1", "mute", "yes"]).value, "on")
    }

    func testMemoryTakesWholeGigabytes() throws {
        for word in ["8", "8GB", "8 gb"] { XCTAssertEqual(try SettingsCatalog.parseSet(["vm1", "memory", word]).value, "8") }
        for word in ["on", "lots", "0", "-4", "6.5", "9999"] { XCTAssertThrowsError(try SettingsCatalog.parseSet(["vm1", "memory", word])) }
    }

    func testSetForSparehostItself() throws {
        let parsed = try SettingsCatalog.parseSet(["check-updates", "OFF"])
        XCTAssertNil(parsed.machine)
        XCTAssertEqual(parsed.setting.name, "check-updates")
        XCTAssertEqual(parsed.value, "off")
    }

    func testSwitchWordsAndScreenWords() throws {
        let awake = try SettingsCatalog.named("awake", scope: .machine)
        XCTAssertEqual(try SettingsCatalog.value("yes", for: awake), "on")
        XCTAssertEqual(try SettingsCatalog.value("0", for: awake), "off")
        XCTAssertThrowsError(try SettingsCatalog.value("sharp", for: awake))
        let screen = try SettingsCatalog.named("screen", scope: .machine)
        XCTAssertEqual(try SettingsCatalog.value("2x", for: screen), "sharp")
        XCTAssertEqual(try SettingsCatalog.value("Standard", for: screen), "standard")
        XCTAssertThrowsError(try SettingsCatalog.value("on", for: screen))
    }

    func testAVirtualMacSettingIsNotASparehostOne() {
        XCTAssertThrowsError(try SettingsCatalog.parseSet(["clipboard", "on"]))
        XCTAssertThrowsError(try SettingsCatalog.parseSet(["vm1", "check-updates", "on"]))
    }

    func testBadNamesAndShapesAreRefused() {
        XCTAssertThrowsError(try SettingsCatalog.parseSet(["../x", "clipboard", "on"]))
        XCTAssertThrowsError(try SettingsCatalog.parseSet(["vm1"]))
        XCTAssertThrowsError(try SettingsCatalog.parseSet(["vm1", "clipboard", "on", "extra"]))
        XCTAssertThrowsError(try SettingsCatalog.parseSet(["vm1", "nosuch", "on"]))
    }
}
