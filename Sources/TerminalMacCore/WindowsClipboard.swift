import Foundation

/// Sync clipboard with a Windows machine, seen from this Mac: the name of its own virtual serial port, what of a copy Windows
/// can use, and how a message from Windows is told from the firmware's noise. Windows' end is in
/// windows-companion/SparehostCompanion.cs; the messages are ClipboardSync's, the same a virtual Mac's Companion speaks.
public enum WindowsClipboard {
    public static let port = "com.sparehost.clipboard", id = "clipboard"

    /// The kinds of one copied item to send, in the Mac's names: the rest are a Mac app's own, and Windows has no use for them.
    public static func kinds(of types: [String]) -> [String] {
        func first(_ wanted: [String]) -> [String] { wanted.first(where: types.contains).map { [$0] } ?? [] }
        let text = first(["public.utf8-plain-text", "public.url"]), rtf = first(["public.rtf"])
        // Word, Excel and Numbers add a picture of the text: then the text is what was meant.
        let picture = !text.isEmpty && !rtf.isEmpty ? [] : first(["public.png", "public.tiff", "public.jpeg"])
        return text + first(["public.html"]) + rtf + picture + first(["org.nspasteboard.ConcealedType"])
    }

    public enum Start: Equatable { case message, noise, tooShort }

    /// The first bytes on the line: a message starts with its length, then Apple's mark for a property list. The machine's
    /// firmware opens the port too, for a moment, at every start.
    public static func start(_ bytes: Data) -> Start {
        let mark = Data("bplist00".utf8), bytes = Data(bytes)
        if bytes.count > 4, !mark.starts(with: bytes[4..<min(bytes.count, 12)]) { return .noise }
        if let first = bytes.first, first > 0x20 { return .noise }   // over 512 MB
        return bytes.count < 12 ? .tooShort : .message
    }
}
