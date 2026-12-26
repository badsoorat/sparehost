import Foundation
import TerminalMacCore

/// Downloads a macOS restore image from Apple into Sparehost's own cache, as `macOS-<build>.ipsw.part`, then renames it.
///
/// A stopped download deletes its partial file, which would only take up space. URLSession's download tasks keep their partial file in macOS's shared temp
/// folder, among other apps' files, and leave it there even when cancelled (tested 2026-12-10: TMPDIR is ignored too).
/// So Sparehost writes the file itself, where it can find it:
///   - stopped (Stop, closing the tab, Quit, Ctrl-C, or the process told to end): the .part file is deleted at once;
///   - failed on its own (the network dropped): the .part file stays so Try Again continues from there (HTTP Range);
///     Sparehost deletes it when that tab is closed, at Quit, or at its next launch if nothing continued it.
final class RestoreDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let destination: URL
    let partial: URL
    private let queue: OperationQueue = { let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1; return queue }()
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var total: Int64 = 0
    private var lastPercent = -1
    private var failure: Error?
    private var continuation: CheckedContinuation<URL, Error>?
    private var signals: [DispatchSourceSignal] = []

    /// What is downloaded, for its messages: "macOS" (an Apple restore image) or "OBS" (1.1.5, the camera).
    let label: String
    let item: String
    /// Whose server, for its messages.
    private var server: String { label == "macOS" ? "Apple's" : "The \(label) download's" }
    /// A process told to end deletes the partial file and ends. Off inside the app and a running virtual Mac's process
    /// (OBS): a download there must never decide how they end.
    private let endsWithProcess: Bool
    /// Says "Downloading <label>: N%" itself. Off where one bar covers several files (Android, which counts through onProgress).
    private let prints: Bool
    private let quietLimit: TimeInterval
    /// Bytes so far and in all, several times a second, on the download's own queue.
    private let onProgress: ((Int64, Int64) -> Void)?
    private var lastProgress = Date.distantPast
    /// Where a server may send the download on to; nil: anywhere secure, as macOS allows.
    private let allows: ((URL) -> Bool)?
    /// Checks the whole file before it gets its final name, so a file with that name has always been checked. It throws
    /// when the file is wrong, which is then deleted.
    private let check: ((URL) throws -> Void)?
    /// The network's own reason, when that is why it stopped.
    private(set) var networkError: URLError?
    /// What the server answered, when it wasn't the file (403: Microsoft's link has run out).
    private(set) var refusal: Int?
    private var task: URLSessionDataTask?
    private var stopped = false
    private let gate = NSLock()

    init(destination: URL, label: String = "macOS", item: String = "macOS installer", endsWithProcess: Bool = true,
         quietLimit: TimeInterval = 120, prints: Bool = true, allows: ((URL) -> Bool)? = nil, check: ((URL) throws -> Void)? = nil,
         onProgress: ((Int64, Int64) -> Void)? = nil) {
        self.destination = destination
        self.label = label
        self.item = item
        self.endsWithProcess = endsWithProcess
        self.quietLimit = quietLimit
        self.prints = prints
        self.onProgress = onProgress
        self.allows = allows
        self.check = check
        partial = destination.appendingPathExtension("part")
    }

    static let stopSignals: [Int32] = [SIGTERM, SIGINT, SIGHUP]

    func run(from url: URL) async throws -> URL {
        // Builds of 2.0 before this one left URLSession resume notes; they are no use now.
        try? FileManager.default.removeItem(at: destination.appendingPathExtension("resume"))
        if endsWithProcess { deleteWhenStopped() }
        defer { if endsWithProcess { restoreSignals() } }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let existing = Self.size(partial)
            var request = URLRequest(url: url)
            // The file as it is: Google's server compresses a ZIP once more otherwise, and then its size, and so how far the
            // download has got and where it can continue, isn't known.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if existing > 0 {
                request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
                stderr("Resuming the \(label) download…")
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = quietLimit
            configuration.timeoutIntervalForResource = 86400
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            let task = session.dataTask(with: request)
            gate.lock(); self.task = task; let already = stopped; gate.unlock()
            task.resume()
            if already { task.cancel() }
        }
    }

    /// Stopped by the person: the download ends with CancellationError and its partial file is deleted.
    func stop() {
        gate.lock(); stopped = true; let task = self.task; gate.unlock()
        task?.cancel()
    }

    // MARK: Stopped means deleted

    private func deleteWhenStopped() {
        let partial = self.partial
        let item = self.item
        for number in Self.stopSignals {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                try? FileManager.default.removeItem(at: partial)
                stderr("Download stopped. Deleted the partly downloaded \(item).")
                exit(128 + number)
            }
            source.resume()
            signals.append(source)
        }
    }

    private func restoreSignals() {
        signals.forEach { $0.cancel() }
        signals = []
        for number in Self.stopSignals { signal(number, SIG_DFL) }
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let allows, !(request.url.map(allows) ?? false) {
            failure = Failure("\(server) server sent the download to another site, so Sparehost stopped it.")
            completionHandler(nil)
        } else { completionHandler(request) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard failure == nil else { completionHandler(.cancel); return }
        do {
            guard let http = response as? HTTPURLResponse else { throw Failure("The \(label) download failed: no answer from its server.") }
            switch http.statusCode {
            case 206:
                // "bytes 1000-1999/2000": continuing exactly where the partial file ends.
                let existing = Self.size(partial)
                guard let range = http.value(forHTTPHeaderField: "Content-Range"),
                      let (start, size) = Self.parse(contentRange: range), start == existing else {
                    throw Failure("\(server) server didn't continue the download where it stopped. Try again to start it over.")
                }
                let file = try FileHandle(forWritingTo: partial)
                try file.seekToEnd()
                handle = file; written = existing; total = size
            case 200:
                // A fresh download (or a server that ignored the Range): start the file over.
                guard FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw Failure("Sparehost couldn't write the \(label) download to \(partial.deletingLastPathComponent().path)")
                }
                handle = try FileHandle(forWritingTo: partial); written = 0; total = max(http.expectedContentLength, 0)
            case 416:
                try? FileManager.default.removeItem(at: partial)
                throw Failure("The partly downloaded \(item) didn't match its server's file, so it was deleted. Try again.")
            default:
                refusal = http.statusCode
                throw Failure("\(server) server answered \(http.statusCode). Try again later.")
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle else { return }
        do { try handle.write(contentsOf: data) } catch { failure = error; dataTask.cancel(); return }
        written += Int64(data.count)
        guard total > 0 else { return }
        if let onProgress, Date().timeIntervalSince(lastProgress) > 0.2 || written == total { lastProgress = Date(); onProgress(written, total) }
        guard prints else { return }
        // Every 1%, in GB as Finder and the macOS list count them (the size updates with each 1%).
        let percent = Int(Double(written) / Double(total) * 100)
        if percent != lastPercent {
            lastPercent = percent
            stderr(String(format: "Downloading \(label): %d%% (%.1f / %.1f GB)", percent, Double(written) / 1e9, Double(total) / 1e9))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        let result: Result<URL, Error>
        gate.lock(); let wasStopped = stopped; gate.unlock()
        networkError = error as? URLError
        if wasStopped { try? FileManager.default.removeItem(at: partial); result = .failure(CancellationError()) }
        else if let failure { result = .failure(failure) }
        else if let error { result = .failure(Failure("The \(label) download stopped: \(error.localizedDescription) Try again to continue it.")) }
        else if total > 0, written != total { result = .failure(Failure("The \(label) download ended early. Try again to continue it.")) }
        else {
            do {
                do { try check?(partial) } catch { try? FileManager.default.removeItem(at: partial); throw error }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: partial, to: destination)
                result = .success(destination)
            } catch { result = .failure(error) }
        }
        continuation?.resume(with: result)
        continuation = nil
    }

    // MARK: Helpers

    static func size(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// "bytes 100-199/200" → (100, 200).
    static func parse(contentRange: String) -> (start: Int64, total: Int64)? {
        let text = contentRange.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("bytes ") else { return nil }
        let parts = text.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]),
              let start = parts[0].split(separator: "-").first.flatMap({ Int64($0) }) else { return nil }
        return (start, total)
    }
}
