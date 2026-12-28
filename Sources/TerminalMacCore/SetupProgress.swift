import Foundation

/// Turns `sparehost up`'s messages (the same ones a terminal shows) into what a setting-up tab shows: one line saying
/// what is happening, a progress value, and one line under the bar with how much is done.
///
/// The screen names the macOS being downloaded and shows the size on one line. The setup reports every 1%
/// (RestoreDownload), in GB as Finder and the macOS list count them (1 GB = 1,000,000,000 bytes).
public struct SetupProgress: Equatable {
    /// "macOS Sequoia 15.6.1": what this setup downloads and installs ("macOS" when not known yet).
    public var macOS: String
    /// "Step 1 of 2: downloading macOS Sequoia 15.6.1".
    public var status = "Starting…"
    /// 0–100, or nil while it can't be measured.
    public var percent: Double?
    /// "1.8 GB of 19.8 GB · 10%", one line under the bar; nil when there is nothing to count.
    public var amount: String?
    public var lastError: String?

    public init(macOS: String = "macOS") { self.macOS = macOS }

    /// Reads one line; true if anything shown changed.
    public mutating func read(_ line: String) -> Bool {
        let before = self
        if line.hasPrefix("Checking Apple") { status = "Finding the macOS version Apple offers for this Mac…"; amount = nil }
        else if line.hasPrefix("Using the cached") { status = "Using \(macOS), already on this Mac…"; amount = nil }
        else if line.hasPrefix("Resuming") { status = "Step 1 of 2: downloading \(macOS)" }
        else if line.hasPrefix("Waiting for the other") { status = "Waiting for the other setup's download of \(macOS)…"; percent = nil; amount = nil }
        else if line.hasPrefix("Downloading macOS:"), let p = Self.percent(in: line) {
            percent = p
            status = "Step 1 of 2: downloading \(macOS)"
            if let (done, total) = Self.sizes(in: line) { amount = "\(done) GB of \(total) GB · \(Int(p))%" }
            else { amount = "\(Int(p))%" }
        }
        else if line.hasPrefix("Downloading macOS") || line.hasPrefix("First run downloads") {
            status = "Step 1 of 2: downloading \(macOS)"; percent = nil; amount = nil
        }
        else if line.hasPrefix("Checking the download") { status = "Checking the download of \(macOS)…"; percent = nil; amount = nil }
        else if line.hasPrefix("Installing macOS") || line.hasPrefix("Retrying the incomplete") {
            status = "Step 2 of 2: installing \(macOS)"; percent = 0; amount = nil
        }
        else if line.hasPrefix("Downloading Windows:"), let p = Self.percent(in: line) {
            percent = p
            status = "Step 1 of 2: downloading \(macOS)"
            if let (done, total) = Self.sizes(in: line) { amount = "\(done) GB of \(total) GB · \(Int(p))%" }
            else { amount = "\(Int(p))%" }
        }
        else if line.hasPrefix("Checking the Windows disc") { status = "Checking the download…"; percent = nil; amount = nil }
        else if line.hasPrefix("Installing Windows:"), let p = Self.percent(in: line) {
            status = "Step 2 of 2: installing \(macOS)"; percent = p; amount = "\(Int(p))% installed"
        }
        else if line.hasPrefix("Windows is installed") { status = "\(macOS) is installed. Starting it…"; percent = 100; amount = nil }
        // iOS (update 10): Apple's download, then Apple installs it; the device's first start shows in its own tab.
        else if line.hasPrefix("Downloading iOS:"), let p = Self.percent(in: line) {
            percent = p
            status = "Step 1 of 2: downloading \(macOS) from Apple"
            if let (done, total) = Self.sizes(in: line) { amount = "\(done) GB of \(total) GB · \(Int(p))%" }
            else { amount = "\(Int(p))%" }
        }
        else if line.hasPrefix("Finding iOS") { status = "Asking Apple for \(macOS)…"; percent = nil; amount = nil }
        else if line.hasPrefix("Installing iOS") { status = "Step 1 of 2: Apple is installing \(macOS)…"; percent = nil; amount = nil }
        // Android (update 12): Google's files, then unpacking them; the phone's first start shows in its own tab.
        else if line.hasPrefix("Downloading Android:"), let p = Self.percent(in: line) {
            percent = p
            status = "Step 1 of 2: downloading \(macOS) from Google"
            if let (done, total) = Self.sizes(in: line) { amount = "\(done) GB of \(total) GB · \(Int(p))%" }
            else { amount = "\(Int(p))%" }
        }
        else if line.hasPrefix("Finding Android") { status = "Asking Google for \(macOS)…"; percent = nil; amount = nil }
        else if line.hasPrefix("Installing Android") { status = "Step 2 of 2: installing \(macOS)…"; percent = nil; amount = nil }
        else if line.hasPrefix("Android is ready") { status = "Step 2 of 2: starting it…"; percent = 100; amount = nil }
        else if line.hasPrefix("iOS is ready") { status = "Step 2 of 2: starting it…"; percent = 100; amount = nil }
        // Ubuntu (1.5.0): Canonical's ready-made disk, then its first start adds the desktop by itself.
        else if line.hasPrefix("Downloading Ubuntu:"), let p = Self.percent(in: line) {
            percent = p
            status = "Step 1 of 2: downloading \(macOS) from Canonical"
            if let (done, total) = Self.sizes(in: line) { amount = "\(done) GB of \(total) GB · \(Int(p))%" }
            else { amount = "\(Int(p))%" }
        }
        else if line.hasPrefix("Finding Ubuntu") { status = "Asking Canonical for \(macOS)…"; percent = nil; amount = nil }
        else if line.hasPrefix("Checking the Ubuntu disk") { status = "Checking the download…"; percent = nil; amount = nil }
        else if line.hasPrefix("Installing Ubuntu:"), let p = Self.percent(in: line) {
            status = "Step 2 of 2: adding Ubuntu's desktop"; percent = p; amount = "\(Int(p))% done"
        }
        else if line.hasPrefix("Installing Ubuntu") { status = "Step 2 of 2: adding Ubuntu's desktop"; percent = 0; amount = nil }
        else if line.hasPrefix("Ubuntu is installed") { status = "\(macOS) is installed. Starting it…"; percent = 100; amount = nil }
        else if line.hasPrefix("Installation:"), let p = Self.percent(in: line) {
            status = "Step 2 of 2: installing \(macOS)"; percent = p; amount = "\(Int(p))% installed"
        }
        else if line.hasPrefix("macOS is installed") { status = "\(macOS) is installed. Starting it…"; percent = 100; amount = nil }
        else if line.hasPrefix("sparehost: ") { lastError = String(line.dropFirst("sparehost: ".count)); return false }
        else { return false }
        return self != before
    }

    static func percent(in text: String) -> Double? {
        guard let range = text.range(of: #"\d+(?=%)"#, options: .regularExpression) else { return nil }
        return Double(text[range])
    }

    /// "(1.8 / 19.8 GB)" → ("1.8", "19.8"). Builds before 2026-12-10 (night) wrote GiB; those are converted to GB.
    static func sizes(in text: String) -> (String, String)? {
        guard let range = text.range(of: #"\(([\d.]+) / ([\d.]+) (GiB|GB)\)"#, options: .regularExpression) else { return nil }
        let parts = text[range].dropFirst().dropLast().split(separator: " ")
        guard parts.count == 4, var done = Double(parts[0]), var total = Double(parts[2]) else { return nil }
        if parts[3] == "GiB" { done *= 1.073741824; total *= 1.073741824 }
        return (String(format: "%.1f", done), String(format: "%.1f", total))
    }
}
