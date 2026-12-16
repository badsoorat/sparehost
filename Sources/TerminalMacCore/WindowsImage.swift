import Foundation

/// What a Windows installation disc (ISO) holds, read from its sources/install.wim: which editions, for which processor, in
/// which language. Only the file's header and its own description are read, never the 7 GB in between.
public struct WindowsImage: Equatable {
    public struct Edition: Equatable {
        public let index: Int
        public let name: String
    }
    public let editions: [Edition]
    /// "arm64", "x64", "x86"; nil when the file doesn't say.
    public let architecture: String?
    /// "26300.9457"
    public let build: String?
    /// "en-US"
    public let language: String?

    public init(editions: [Edition], architecture: String?, build: String?, language: String?) {
        self.editions = editions; self.architecture = architecture; self.build = build; self.language = language
    }

    /// The edition Sparehost installs: Pro, else Home, else the first one on the disc.
    public var preferred: Edition? {
        editions.first { $0.name == "Windows 11 Pro" } ?? editions.first { $0.name == "Windows 11 Home" } ?? editions.first
    }

    /// Why this disc can't be used here; nil when it can.
    public var problem: String? {
        if let architecture, architecture != "arm64" {
            return "This is Windows for Intel PCs. A Mac with Apple silicon runs Windows 11 for Arm: choose “Windows 11 (multi-edition ISO for Arm64)” on Microsoft's page."
        }
        guard preferred != nil else { return "This disc has no Windows to install." }
        if let build, let major = Int(build.split(separator: ".").first ?? ""), major < 22000 {
            return "This is an older Windows. Sparehost installs Windows 11 for Arm."
        }
        return nil
    }

    /// Reads a disc file (ISO): that it starts on an Arm machine, and what it installs.
    public static func disc(_ url: URL) throws -> WindowsImage {
        let disc = try UDFDisc(url: url)
        guard let wim = try disc.file("sources/install.wim") else {
            throw Failure("This disc has no Windows to install (sources/install.wim). Use the ISO from Microsoft's page.")
        }
        let image = try read { try disc.contents(of: wim, at: $0, count: $1) }
        if let problem = image.problem { throw Failure(problem) }
        guard try disc.file("efi/boot/bootaa64.efi") != nil else { throw Failure("This disc can't start on a Mac with Apple silicon. Use Windows 11 for Arm64 from Microsoft's page.") }
        return image
    }

    /// Reads install.wim through `read(offset, count)`.
    public static func read(_ read: (UInt64, Int) throws -> Data) throws -> WindowsImage {
        let header = try read(0, 208)
        guard header.count >= 96, header.prefix(8) == Data("MSWIM\0\0\0".utf8) else { throw Failure("This disc's install.wim isn't a Windows image.") }
        func number(_ at: Int, _ bytes: Int) -> UInt64 {
            (0..<bytes).reduce(UInt64(0)) { $0 | UInt64(header[header.startIndex + at + $1]) << (8 * UInt64($1)) }
        }
        let size = number(72, 7), offset = number(80, 8)
        guard size > 2, size < 32 * 1024 * 1024 else { throw Failure("This disc's install.wim has no description of its editions.") }
        let data = try read(offset, Int(size))
        guard data.count == Int(size), let xml = String(data: data, encoding: .utf16LittleEndian) else {
            throw Failure("This disc's install.wim can't be read. It may not have downloaded completely.")
        }
        return parse(xml: xml)
    }

    static func parse(xml: String) -> WindowsImage {
        func first(_ tag: String, in text: String) -> String? {
            guard let open = text.range(of: "<\(tag)>"), let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
            return String(text[open.upperBound..<close.lowerBound])
        }
        var editions: [Edition] = []
        var architecture: String?, build: String?, language: String?
        for part in xml.components(separatedBy: "<IMAGE ").dropFirst() {
            guard let quote = part.range(of: "INDEX=\""), let index = Int(part[quote.upperBound...].prefix { $0.isNumber }),
                  let name = first("DISPLAYNAME", in: part) ?? first("NAME", in: part) else { continue }
            editions.append(Edition(index: index, name: first("NAME", in: part) ?? name))
            if architecture == nil, let raw = first("ARCH", in: part) {
                architecture = ["0": "x86", "9": "x64", "12": "arm64"][raw] ?? "other"
            }
            if build == nil, let major = first("BUILD", in: part) {
                build = [major, first("SPBUILD", in: part)].compactMap { $0 }.joined(separator: ".")
            }
            if language == nil { language = first("DEFAULT", in: part) ?? first("LANGUAGE", in: part) }
        }
        return WindowsImage(editions: editions, architecture: architecture, build: build, language: language)
    }
}

/// Microsoft's download of Windows 11 for Arm. Microsoft makes a link for each person, good for 24 hours, on its own page;
/// Sparehost shows that page in a panel, and takes over when the person presses Microsoft's own Download button.
public enum WindowsDownload {
    public static let page = URL(string: "https://www.microsoft.com/software-download/windows11arm64")!
    /// Said when the link no longer works; the app then offers Microsoft's page again.
    public static let linkExpired = "Microsoft's link has run out (it works for 24 hours). Try Again opens Microsoft's page for a new one."
    /// About what it weighs (26H2: 8.5 GB), for the space line before the link says so exactly.
    public static let typicalBytes: Int64 = 8_530_000_000

    /// A link to a Windows disc on Microsoft's own download servers.
    public static func isDisc(_ url: URL) -> Bool {
        isMicrosofts(url) && url.path.lowercased().hasSuffix(".iso")
    }

    /// Over a secure connection, on one of Microsoft's own servers.
    public static func isMicrosofts(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "microsoft.com" || host.hasSuffix(".microsoft.com")
    }

    /// The panel stays on Microsoft's sites: links elsewhere open in the person's own browser.
    public static func staysInPanel(_ url: URL) -> Bool {
        url.scheme == "about" || isMicrosofts(url)
    }

    /// Its name in the cache: "Win11_26H2_English_Arm64".
    public static func name(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        let safe = String(base.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "_" }.prefix(80))
        return safe.isEmpty ? "Windows11" : safe
    }

    /// The SHA-256 sums Microsoft lists on that page, one for each language: 64 hex digits, each once.
    public static func checksums(in text: String) -> [String] {
        var seen = Set<String>(), found: [String] = []
        let words = text.uppercased().split { !($0.isASCII && ($0.isNumber || ("A"..."Z").contains($0))) }
        for word in words where word.count == 64 && word.allSatisfy(\.isHexDigit) && seen.insert(String(word)).inserted { found.append(String(word)) }
        return found
    }
}
