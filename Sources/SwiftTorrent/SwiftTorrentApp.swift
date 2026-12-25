import SwiftUI
import UniformTypeIdentifiers
import Network
import TorrentBridge

@main
struct SwiftTorrentApp: App {
    @NSApplicationDelegateAdaptor(Client.self) private var client

    var body: some Scene {
        Window("SwiftTorrent", id: "transfers") {
            TransferList(client: client)
                .frame(minWidth: 570, minHeight: 340)
                .onOpenURL { client.present($0) }
        }
        .defaultSize(width: 720, height: 470)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Torrent…") { client.openFile() }.keyboardShortcut("o")
                Button("Add Magnet Link…") { client.present() }.keyboardShortcut("l")
            }
        }
    }
}

@MainActor
final class Client: NSObject, NSApplicationDelegate, ObservableObject {
    final class Draft: ObservableObject, Identifiable {
        let source: URL?
        @Published var link: String

        init(source: URL?) {
            self.source = source
            link = source?.absoluteString ?? ""
        }
    }

    @Published var removing: Transfer?
    @Published var dropTarget = false
    @Published private(set) var transfers: [Transfer] = []
    @Published var draft: Draft?
    @Published var warning: String?
    @Published private(set) var ready = false
    private let engine = TorrentEngine(directory: URL.applicationSupportDirectory
        .appending(path: "SwiftTorrent/Transfers", directoryHint: .isDirectory))
    private var closing = false
    private let path = NWPathMonitor()
    private var hotspot = false
    private var poll: Task<Void, Never>?
    @Published private(set) var network = NetworkStats()
    @Published var uploadMode = UploadMode(rawValue: UserDefaults.standard.string(forKey: "uploadMode") ?? "") ?? .automatic {
        didSet {
            UserDefaults.standard.set(uploadMode.rawValue, forKey: "uploadMode")
            configure()
        }
    }

    private func configure() {
        run { [mode = uploadMode, hotspot] in await $0.configure(mode, hotspot: hotspot) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = st_raise_file_limit()
        NSApp.setActivationPolicy(.regular)
        path.pathUpdateHandler = { [weak self] update in
            let constrained = update.isConstrained || update.isExpensive
            Task { @MainActor in
                guard let self, self.hotspot != constrained else { return }
                self.hotspot = constrained
                self.configure()
            }
        }
        path.start(queue: .main)
        Task {
            do {
                await engine.configure(uploadMode, hotspot: hotspot)
                let problems = try await engine.restore()
                if !problems.isEmpty { warning = problems.joined(separator: "\n") }
                await refresh()
            } catch { warning = error.localizedDescription }
            ready = true
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !closing else { return .terminateLater }
        closing = true
        poll?.cancel()
        poll = nil
        Task {
            do { try await engine.shutdown() } catch {
                let alert = NSAlert()
                alert.messageText = "Some transfers could not be saved."
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "Keep Running")
                alert.addButton(withTitle: "Quit Anyway")
                if alert.runModal() == .alertFirstButtonReturn {
                    closing = false
                    sender.reply(toApplicationShouldTerminate: false)
                    sender.windows.first?.makeKeyAndOrderFront(nil)
                    await refresh()
                    return
                }
            }
            path.cancel()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url { self?.present(url) }
        }
    }

    func present(_ source: URL? = nil) {
        if let source, !(source.isFileURL && source.pathExtension.lowercased() == "torrent"),
           source.scheme?.lowercased() != "magnet" {
            warning = "Choose a .torrent file or a magnet link."
            return
        }
        draft = Draft(source: source)
    }

    func refresh() async {
        guard !closing else { return }
        do {
            let next = try await engine.snapshot()
            let stats = await engine.network
            let pending = await engine.needsMaintenance
            if next != transfers { transfers = next }
            if stats != network { network = stats }
            if pending || next.contains(where: { !$0.paused || $0.retrySeconds > 0 }) { scheduleRefresh() }
        } catch {
            warning = error.localizedDescription
            scheduleRefresh()
        }
    }

    // Recovery must keep ticking even if libtorrent paused the last torrent
    // or the SwiftUI view disappeared while the app was in the background.
    private func scheduleRefresh() {
        guard !closing, poll == nil else { return }
        poll = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            poll = nil
            await refresh()
        }
    }

    func reannounce(_ transfer: Transfer) {
        run { try await $0.reannounce(transfer.id) }
    }

    func add(_ source: URL, to folder: URL) {
        run { try await $0.add(source, to: folder) }
    }

    func toggle(_ transfer: Transfer) {
        run { try await $0.setPaused(!transfer.paused && transfer.error == nil, id: transfer.id) }
    }

    func remove(_ transfer: Transfer) {
        run { try await $0.remove(transfer.id) }
    }

    private func run(_ operation: @escaping (TorrentEngine) async throws -> Void) {
        Task {
            do { try await operation(engine) } catch { warning = error.localizedDescription }
            await refresh()
        }
    }
}
