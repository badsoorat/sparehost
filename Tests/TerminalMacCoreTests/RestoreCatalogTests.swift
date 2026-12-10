import XCTest
import Foundation
@testable import TerminalMacCore

final class RestoreCatalogTests: XCTestCase {
    /// Trimmed from https://api.ipsw.me/v4/device/VirtualMac2,1?type=ipsw on 2026-12-10 (61 entries then,
    /// all on updates.cdn-apple.com). Kept as a string because the test target has no resources.
    /// The first 12 entries are real, in a shuffled order; the ones after `SYNTHETIC` are made up to
    /// test the filters, and each would win its major version if it were not filtered out.
    static let fixture = """
    {"name":"Apple Virtual Machine 1","identifier":"VirtualMac2,1","firmwares":[
    {"identifier":"VirtualMac2,1","version":"14.6.1","buildid":"23G93","sha1sum":"eb53bb5843675c4ab86765353322841941926c90","md5sum":"5545d8ee107f1152162f6505554f510b","sha256sum":"e387251e63387150ba76cf784bdb97d2016e5d43c6f809c90a115eb067a097b8","filesize":14790601661,"url":"https://updates.cdn-apple.com/2024SummerFCS/fullrestores/062-52859/932E0A8F-6644-4759-82DA-F8FA8DEA806A/UniversalMac_14.6.1_23G93_Restore.ipsw","releasedate":"2024-08-07T17:40:26Z","uploaddate":"2024-08-05T04:08:14Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"12.4","buildid":"21F79","sha1sum":"b5553b62da22e5fdbab2b56b6eb1fb74b58555ac","md5sum":"e22aabbeea0c500502176f974b23cb9c","sha256sum":"1f9e921f77bbcb5cf78026389d6f7331cdd675bc081ffac77fc00405a7e822b3","filesize":13837340777,"url":"https://updates.cdn-apple.com/2022SpringFCS/fullrestores/012-06874/9CECE956-D945-45E2-93E9-4FFDC81BB49A/UniversalMac_12.4_21F79_Restore.ipsw","releasedate":"2022-05-16T18:23:48Z","uploaddate":"2022-05-10T06:48:43Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"27.2","buildid":"26B123","sha1sum":"617360e5619dbb424ed3774b98732bb3cfeacc0b","md5sum":"819227d6e82c48faf880125c52ea4f95","sha256sum":"6613b34e8589db2202a01ec37a2648afb141ece13428175183f8f3e38438534f","filesize":25595669503,"url":"https://updates.cdn-apple.com/2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d/UniversalMac_27.2_26B123_Restore.ipsw","releasedate":"2026-10-26T18:14:17Z","uploaddate":"2026-10-23T13:19:03Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"15.6","buildid":"24G84","sha1sum":"7dd9ab8dba1e088c297934f7d14a0df144f7ec91","md5sum":"2ebb056bd4315b93785f3d8b17ec18a0","sha256sum":"8fbeaca047b66bcbc8ea557f2b3f95bcb84cd0f60cbfdadb52fc23ecfe671317","filesize":16814076831,"url":"https://updates.cdn-apple.com/2025SummerFCS/fullrestores/082-08674/51294E4D-A273-44BE-A280-A69FC347FB87/UniversalMac_15.6_24G84_Restore.ipsw","releasedate":"2025-07-29T17:33:27Z","uploaddate":"2025-07-19T21:07:56Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"26.0","buildid":"25A354","sha1sum":"4f724c214e6925a450a38ced592bfadaccbae696","md5sum":"47502f46f2ed0e7f5f5fda06476bee8c","sha256sum":"ec98309d97fdc399f7baa5f1e11d121e8ffda798d885219fee9c4c94b4f219d6","filesize":18267586270,"url":"https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-37622/CE01FAB2-7F26-48EE-AEE4-5E57A7F6D8BB/UniversalMac_26.0_25A354_Restore.ipsw","releasedate":"2025-09-15T17:27:40Z","uploaddate":"2025-09-11T02:34:48Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"27.2.1","buildid":"26B131","sha1sum":"834e8fd6d68520b2cabf0dc66cea28c2fc1462df","md5sum":"694c21aa50e05315cdb43271cdbf5e37","sha256sum":"233e85a09887579d47d0b195e7db72be7f204261059c6946f719acf6b300814f","filesize":25595954706,"url":"https://updates.cdn-apple.com/2026FallFCS/c202a724-db7e-4d56-917b-110aa0226507/UniversalMac_27.2.1_26B131_Restore.ipsw","releasedate":"2026-11-09T18:23:25Z","uploaddate":"2026-11-06T22:18:16Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"13.6","buildid":"22G120","sha1sum":"a1675f2c8412122a5e796981571b0269a966708e","md5sum":"eb723e78d57cf6fcaea56f97dc170dac","sha256sum":"9bf095739b8b2d5ebd20f7e8de938f10bc449f9843de21c4a41ae54d73526728","filesize":12893555341,"url":"https://updates.cdn-apple.com/2023FallFCS/fullrestores/042-55833/C0830847-A2F8-458F-B680-967991820931/UniversalMac_13.6_22G120_Restore.ipsw","releasedate":"2023-09-21T17:35:40Z","uploaddate":"2023-09-18T19:44:33Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"26.6.1","buildid":"25G76","sha1sum":"f9d12dadabc5a5b3090bc92c6f4027961a999024","md5sum":"2ffeafb4cdfc142e44e0fb8d2d259987","sha256sum":"ebea9fbe4afd84eed0a4f9673b75cd0f46e15576e01615026368b6e5f1af0f03","filesize":19772153977,"url":"https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-83079/25315EF6-AEAB-4588-9774-A3723774C47F/UniversalMac_26.6.1_25G76_Restore.ipsw","releasedate":"2026-08-06T17:20:35Z","uploaddate":"2026-08-03T14:26:03Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"15.6.1","buildid":"24G90","sha1sum":"a19ba56bb931769580060647a466c5b2d09da761","md5sum":"2c22273091d69ea84723a1f2d36332f3","sha256sum":"3d87686b691ac765eb6a6b3082b2334e2af9710096a00432dd519af89ff2ea78","filesize":16814137790,"url":"https://updates.cdn-apple.com/2025SummerFCS/fullrestores/093-10809/CFD6DD38-DAF0-40DA-854F-31AAD1294C6F/UniversalMac_15.6.1_24G90_Restore.ipsw","releasedate":"2025-08-20T17:44:26Z","uploaddate":"2025-08-18T07:54:22Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"12.6","buildid":"21G115","sha1sum":"3bae26d997c8ad246bb6ca4bd85bb8498f0680e9","md5sum":"e60dce4e98cbe3501ce9b9d5eef354d0","sha256sum":"5113f8d3c77fd725ea6357ced5764bc57183d2d388492c58c46ff2729d0658e5","filesize":14081739387,"url":"https://updates.cdn-apple.com/2022FallFCS/fullrestores/012-40537/0EC7C669-13E9-49FB-BD64-9EECC1D174B2/UniversalMac_12.6_21G115_Restore.ipsw","releasedate":"2022-09-12T17:17:27Z","uploaddate":"2022-09-01T00:22:18Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"27.0.1","buildid":"26A434","sha1sum":"7e020710acade1911309aa73901ed5a92790bafc","md5sum":"4b8c55bbeefa2aebe3a112f89822ecc4","sha256sum":"2f016638293c3e641b8b25391a76fbc16563b3711915a5551cf8aa0f5598a5c1","filesize":26637307067,"url":"https://updates.cdn-apple.com/2026FallFCS/59241290-5d51-4ca8-9df4-31624b9a4eac/UniversalMac_27.0.1_26A434_Restore.ipsw","releasedate":"2026-09-28T17:24:37Z","uploaddate":"2026-09-24T21:23:41Z","signed":false},
    {"identifier":"VirtualMac2,1","version":"26.6.2","buildid":"25G83","sha1sum":"4833c12d9d8d330d47216edbcaaf8cb4b926c99a","md5sum":"7df89dc33e7c7414c69b7292b32fe64e","sha256sum":"885503b7f4b06609e9a512f2befd40f59730640a3f1233e3892d60affdd51c95","filesize":19772231540,"url":"https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75212/A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D/UniversalMac_26.6.2_25G83_Restore.ipsw","releasedate":"2026-08-17T17:43:14Z","uploaddate":"2026-08-13T22:11:09Z","signed":false},
    {"identifier":"SYNTHETIC: entries below are made up for the filter tests"},
    {"identifier":"VirtualMac2,1","version":"15.7","buildid":"X-MIRROR","sha1sum":"0000000000000000000000000000000000000001","filesize":100,"url":"https://mirror.example.com/UniversalMac_15.7_Restore.ipsw","signed":true},
    {"identifier":"VirtualMac2,1","version":"14.7","buildid":"X-HTTP","sha1sum":"0000000000000000000000000000000000000002","filesize":100,"url":"http://updates.cdn-apple.com/UniversalMac_14.7_Restore.ipsw","signed":true},
    {"identifier":"VirtualMac2,1","version":"13.7","buildid":"X-LOOKALIKE","sha1sum":"0000000000000000000000000000000000000003","filesize":100,"url":"https://updates.cdn-apple.com.evil.example/UniversalMac_13.7_Restore.ipsw","signed":true},
    {"identifier":"VirtualMac2,1","version":"13.7.1","buildid":"X-SUFFIX","sha1sum":"0000000000000000000000000000000000000004","filesize":100,"url":"https://evilcdn-apple.com/UniversalMac_13.7.1_Restore.ipsw","signed":true},
    {"identifier":"VirtualMac2,1","version":"13.7.2","buildid":"X-USERINFO","sha1sum":"0000000000000000000000000000000000000005","filesize":100,"url":"https://updates.cdn-apple.com@evil.example/UniversalMac_13.7.2_Restore.ipsw","signed":true},
    {"identifier":"VirtualMac2,1","version":"11.7","buildid":"X-BIGSUR","sha1sum":"0000000000000000000000000000000000000006","filesize":100,"url":"https://updates.cdn-apple.com/UniversalMac_11.7_Restore.ipsw","signed":true},
    {"identifier":"VirtualMac2,1","version":"12.7","buildid":"X-BADSHA","sha1sum":"not-a-hash","filesize":100,"url":"https://updates.cdn-apple.com/UniversalMac_12.7_Restore.ipsw","signed":true},
    {"identifier":"Mac14,2","version":"12.7.1","buildid":"X-OTHERMODEL","sha1sum":"0000000000000000000000000000000000000008","filesize":100,"url":"https://updates.cdn-apple.com/UniversalMac_12.7.1_Restore.ipsw","signed":true},
    {"identifier":"VirtualMac2,1","version":"12.7.2","buildid":"X-NOSIZE","sha1sum":"0000000000000000000000000000000000000009","url":"https://updates.cdn-apple.com/UniversalMac_12.7.2_Restore.ipsw","signed":true}
    ]}
    """

    func catalog(newest: String) throws -> RestoreCatalog {
        try RestoreCatalog(json: Data(Self.fixture.utf8), appleNewest: XCTUnwrap(MacOSVersion(newest)))
    }

    func testNewestBuildPerMajorNewestMajorFirst() throws {
        let catalog = try catalog(newest: "27.2.1")
        XCTAssertEqual(catalog.latest.map(\.version), ["27.2.1", "26.6.2", "15.6.1", "14.6.1", "13.6", "12.6"])
        XCTAssertEqual(catalog.all.map(\.version),
                       ["27.2.1", "27.2", "27.0.1", "26.6.2", "26.6.1", "26.0", "15.6.1", "15.6", "14.6.1", "13.6", "12.6", "12.4"])
    }

    func testNonAppleHostsAreRejected() throws {
        let builds = Set(try catalog(newest: "27.2.1").all.map(\.build))
        for rejected in ["X-MIRROR", "X-HTTP", "X-LOOKALIKE", "X-SUFFIX", "X-USERINFO"] { XCTAssertFalse(builds.contains(rejected), rejected) }
        for link in ["https://mirror.example.com/a.ipsw", "http://updates.cdn-apple.com/a.ipsw", "https://updates.cdn-apple.com.evil.example/a.ipsw",
                     "https://evilcdn-apple.com/a.ipsw", "https://cdn-apple.com/a.ipsw", "https://updates.cdn-apple.com@evil.example/a.ipsw",
                     "https://updates.cdn-apple.com:8443/a.ipsw", "ftp://updates.cdn-apple.com/a.ipsw"] {
            XCTAssertFalse(RestoreCatalog.isAppleDownload(try XCTUnwrap(URL(string: link))), link)
        }
        XCTAssertTrue(RestoreCatalog.isAppleDownload(try XCTUnwrap(URL(string: "https://updates.cdn-apple.com/a.ipsw"))))
        XCTAssertTrue(RestoreCatalog.isAppleDownload(try XCTUnwrap(URL(string: "HTTPS://Updates.CDN-Apple.com/a.ipsw"))))
    }

    func testVersionsBelowTwelveAndBrokenEntriesAreDropped() throws {
        let builds = Set(try catalog(newest: "27.2.1").all.map(\.build))
        for dropped in ["X-BIGSUR", "X-BADSHA", "X-OTHERMODEL", "X-NOSIZE"] { XCTAssertFalse(builds.contains(dropped), dropped) }
        XCTAssertEqual(builds.count, 12)
    }

    func testEntriesNewerThanApplesNewestAreDropped() throws {
        let capped = try catalog(newest: "27.0.1")
        XCTAssertEqual(capped.latest.first?.version, "27.0.1")
        XCTAssertFalse(capped.all.contains { ["27.2", "27.2.1"].contains($0.version) })
        let older = try catalog(newest: "26.6.1")
        XCTAssertEqual(older.latest.map(\.version), ["26.6.1", "15.6.1", "14.6.1", "13.6", "12.6"])
        XCTAssertEqual(try catalog(newest: "14.0").latest.map(\.version), ["13.6", "12.6"])
        let fromApple = try RestoreCatalog(json: Data(Self.fixture.utf8),
                                           appleNewest: MacOSVersion(OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)))
        XCTAssertEqual(fromApple.latest.first?.version, "15.6")
    }

    func testEntryCarriesEverythingTheSheetNeeds() throws {
        let sonoma = try XCTUnwrap(try catalog(newest: "27.2.1").all.first { $0.version == "14.6.1" })
        XCTAssertEqual(sonoma.build, "23G93")
        XCTAssertEqual(sonoma.url.host, "updates.cdn-apple.com")
        XCTAssertEqual(sonoma.sha1, "eb53bb5843675c4ab86765353322841941926c90")
        XCTAssertEqual(sonoma.sha256, "e387251e63387150ba76cf784bdb97d2016e5d43c6f809c90a115eb067a097b8")
        XCTAssertEqual(sonoma.sizeBytes, 14_790_601_661)
        XCTAssertEqual(sonoma.major, 14)
        XCTAssertEqual(sonoma.title, "macOS Sonoma")
        XCTAssertEqual(sonoma.fullTitle, "macOS Sonoma 14.6.1")
        XCTAssertEqual(try catalog(newest: "27.2.1").latest.first?.title, "macOS 27")
    }

    func testUnreadableListsThrow() throws {
        let newest = MacOSVersion(major: 26)
        XCTAssertThrowsError(try RestoreCatalog(json: Data("not json".utf8), appleNewest: newest))
        XCTAssertThrowsError(try RestoreCatalog(json: Data(#"{"name":"Apple Virtual Machine 1"}"#.utf8), appleNewest: newest))
        XCTAssertEqual(try RestoreCatalog(json: Data(#"{"firmwares":[]}"#.utf8), appleNewest: newest).latest, [])
    }
}
