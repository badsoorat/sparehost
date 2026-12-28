import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import TerminalMacCore

// Windows in the New sheet (picked 2026-12-16): two tiles on top, macOS and Windows 11; and Microsoft's own download
// page in a panel. The person picks a language and presses Microsoft's Download button there; Sparehost takes the link over,
// downloads it, checks it against the checksums on that page, and installs. Nothing on the page is pressed or changed by
// Sparehost. Our own words and symbols only: no Microsoft or Apple logos.

/// What Microsoft's page gave: the disc's link (good for 24 hours) and the checksums the page lists.
struct WindowsLink {
    let url: URL
    let checksums: [String]
    var arguments: [String] { ["--iso-url", url.absoluteString] + (checksums.isEmpty ? [] : ["--sha256", checksums.joined(separator: ",")]) }
}

/// Where the Windows disc comes from.
enum WindowsSource: Equatable {
    /// Microsoft's page, then the download.
    case microsoft
    /// Downloaded earlier and kept.
    case kept(URL)
    /// The person's own file.
    case file(URL, name: String)
    var file: URL? {
        switch self {
        case .microsoft: return nil
        case .kept(let url), .file(let url, _): return url
        }
    }
}

// MARK: - Microsoft's page

@MainActor
final class WindowsPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let web: WKWebView
    @Published var loading = true
    @Published var problem: String?
    var onLink: (WindowsLink) -> Void = { _ in }
    private var took = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()   // nothing of the visit stays on this Mac
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 860, height: 480), configuration: configuration)
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
        web.setAccessibilityLabel("Microsoft's download page")
    }

    func load() { problem = nil; loading = true; web.load(URLRequest(url: WindowsDownload.page)) }

    private func take(_ url: URL) {
        guard !took else { return }
        took = true
        web.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] text, _ in
            let sums = WindowsDownload.checksums(in: text as? String ?? "")
            stderr("windows page: got the link (\(WindowsDownload.name(for: url)), \(sums.count) checksums)")
            self?.onLink(WindowsLink(url: url, checksums: sums))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if WindowsDownload.isDisc(url) { decisionHandler(.cancel); take(url); return }
        // Frames inside the page are Microsoft's own business; only the page itself stays on Microsoft's site.
        if action.targetFrame?.isMainFrame == true, !WindowsDownload.staysInPanel(url) {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
            return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let url = response.response.url, WindowsDownload.isDisc(url) { decisionHandler(.cancel); take(url); return }
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }
    /// A link that asks for a new window: a disc is taken, anything else opens in the person's browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url {
            if WindowsDownload.isDisc(url) { take(url) } else if url.scheme == "https" { NSWorkspace.shared.open(url) }
        }
        return nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        // The choice is far down Microsoft's page: start there.
        webView.evaluateJavaScript("document.querySelector('#product-edition')?.scrollIntoView({block: 'center'}); 0")
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    private func failed(_ error: Error) {
        loading = false
        let code = (error as NSError).code
        guard !took, code != NSURLErrorCancelled, code != 102 else { return }   // 102: Sparehost itself stopped a load
        problem = "Microsoft's page didn't open: \(error.localizedDescription)"
    }
}

struct WindowsPageView: View {
    @ObservedObject var page: WindowsPage
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Download Windows 11").font(.headline)
                Text("Choose Windows 11 and your language, then click Microsoft's Download button. Sparehost does the rest.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ZStack {
                WebHolder(web: page.web)
                if let problem = page.problem {
                    VStack(spacing: 10) {
                        Text(problem).multilineTextAlignment(.center)
                        Button("Try Again") { page.load() }
                    }
                    .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                } else if page.loading { ProgressView() }
            }
            .frame(width: 860, height: 480)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)) }
            HStack {
                Text("microsoft.com").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction).controlSize(.large)
            }
        }
        .padding(20)
        .fixedSize()
    }
}

private struct WebHolder: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

// MARK: - The New sheet's tiles and its Windows part

struct SystemTiles: View {
    @ObservedObject var model: NewMachineModel

    private struct Choice {
        let system: GuestOS
        let title: String
        /// Two short lines on every tile (where it comes from, what it costs), so all of them read the same way.
        let detail: [String]
        var here = true
    }

    private var choices: [Choice] {
        [Choice(system: .macOS, title: "macOS", detail: ["From Apple", "Free"]),
         Choice(system: .windows, title: "Windows 11", detail: WindowsEngine.isHere ? ["Your own", "licence"] : ["Not in", "this copy"], here: WindowsEngine.isHere),
         Choice(system: .ios, title: "iOS", detail: ["Needs Xcode", "Free"]),
         Choice(system: .android, title: "Android", detail: ["From Google", "Free"]),
         Choice(system: .ubuntu, title: "Ubuntu", detail: ["From Canonical", "Free"])]
    }

    /// Up to five stand in one row; more go in two rows of equal tiles, never a squeezed row.
    private var rows: [[Choice]] {
        let all = choices, across = all.count <= 5 ? all.count : (all.count + 1) / 2
        return stride(from: 0, to: all.count, by: across).map { Array(all[$0..<min($0 + across, all.count)]) }
    }

    var body: some View {
        VStack(spacing: 8) {
            // The same marks as the cards on Home.
            ForEach(rows, id: \.first?.system) { row in
                HStack(spacing: 8) {
                    ForEach(row, id: \.system) { tile($0) }
                    // A short last row keeps its tiles as wide as the ones above.
                    ForEach(row.count..<max(row.count, rows[0].count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity) }
                }
                // Every tile takes the height of the tallest in its row, so their edges line up whatever the words.
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("System")
    }

    private func tile(_ choice: Choice) -> some View {
        let on = model.system == choice.system
        return Button { model.system = choice.system } label: {
            VStack(spacing: 3) {
                SystemMark(system: choice.system, size: 24).frame(height: 28)
                    .foregroundStyle(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                Text(choice.title).font(.headline)
                Text(choice.detail.joined(separator: "\n")).font(.subheadline).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.vertical, 12).padding(.horizontal, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(on ? AnyShapeStyle(Color.accentColor.opacity(0.1)) : AnyShapeStyle(.fill.quinary), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: on ? 2 : 1)
            }
            .contentShape(Rectangle())
            .opacity(choice.here ? 1 : 0.4)   // our own button style doesn't dim by itself
        }
        .buttonStyle(PressStyle())
        .disabled(!choice.here)
        .accessibilityLabel("\(choice.title), \(choice.detail.joined(separator: " "))")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }
}

/// The Windows installer pop-up: Microsoft's page, a disc kept earlier, or the person's own file.
struct WindowsSourceMenu: View {
    @ObservedObject var model: NewMachineModel
    private enum Pick: Hashable { case microsoft, kept, file, choose }

    var body: some View {
        Picker("Windows installer", selection: Binding(get: { current }, set: pick)) {
            if let name = fileName { Label(name, systemImage: "doc").tag(Pick.file) }
            if model.keptDisc != nil { Label("Already on This Mac", systemImage: "internaldrive").tag(Pick.kept) }
            Label("Download from Microsoft", systemImage: "arrow.down.circle").tag(Pick.microsoft)
            Divider()
            Label("Choose a File…", systemImage: "folder").tag(Pick.choose)
        }
    }

    private var fileName: String? { if case .file(_, let name) = model.windowsSource { return name }; return nil }
    private var current: Pick {
        switch model.windowsSource {
        case .microsoft: return .microsoft
        case .kept: return .kept
        case .file: return .file
        }
    }
    private func pick(_ pick: Pick) {
        switch pick {
        case .microsoft: model.windowsSource = .microsoft
        case .kept: if let disc = model.keptDisc { model.windowsSource = .kept(disc) }
        case .file: break
        case .choose: model.chooseDisc()
        }
    }
}

extension NewMachineModel {
    /// A Windows disc kept in Sparehost's own cache.
    var keptDisc: URL? { InstallerCache(root: MachineLibrary.shared.store.root).items().first { $0.isWindows && $0.complete }?.file }

    /// "Choose a File…": an ISO already on this Mac, read at once to see that this Mac can run it.
    func chooseDisc() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .data]
        panel.message = "Choose a Windows 11 disc (.iso) for Arm64."
        let picked: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { self?.objectWillChange.send(); return }
            self?.use(disc: url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: picked) } else { picked(panel.runModal()) }
    }

    func use(disc url: URL) {
        do {
            let image = try WindowsImage.disc(url)
            windowsSource = .file(url, name: [WindowsName.full(build: image.build), image.language].compactMap { $0 }.joined(separator: ", "))
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Sparehost can't use this file"
            alert.informativeText = error.localizedDescription
            if let window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
        }
    }

    func createWindows(title: String, name id: String, plan: ResourcePlan) {
        var arguments = ["--display-name", title, "--memory", String(plan.memoryGiB), "--cpus", String(plan.cores), "--disk", String(storageSize), "--fit"]
        if !setUpForMe { arguments.append("--manual") }
        let placeholder = Machine(name: id, cpu: plan.cores, memoryGiB: plan.memoryGiB, diskGiB: storageSize, width: 1440, height: 900, installed: false,
                                  scale: 1, displayName: title, osVersion: "11", os: .windows)
        if let file = windowsSource.file {
            onCreate(InstallJob(name: id, title: title, arguments: arguments + ["--iso", file.path], placeholder: placeholder))
            return
        }
        if keepInstaller { arguments.append("--keep-installer") }
        let create = onCreate
        onWindowsPage { link in create(InstallJob(name: id, title: title, arguments: arguments + link.arguments, placeholder: placeholder)) }
    }
}
