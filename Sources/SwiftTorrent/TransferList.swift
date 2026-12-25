import SwiftUI

private func bytes(_ value: Int64) -> String {
    value.formatted(.byteCount(style: .file, spellsOutZero: false))
}

private struct Rates: View {
    let down, up: Int64

    var body: some View {
        HStack(spacing: 14) {
            Label("\(bytes(down))/s", systemImage: "arrow.down")
                .accessibilityLabel("Downloading \(bytes(down)) per second")
            Label("\(bytes(up))/s", systemImage: "arrow.up")
                .accessibilityLabel("Uploading \(bytes(up)) per second")
        }
        .labelStyle(.titleAndIcon)
        .monospacedDigit()
    }
}

struct TransferList: View {
    @ObservedObject var client: Client

    var body: some View {
        VStack(spacing: 0) {
            if !client.ready {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if client.transfers.isEmpty {
                emptyState
            } else {
                List(client.transfers) { transfer in
                    TransferRow(transfer: transfer, toggle: { client.toggle(transfer) },
                                remove: { client.removing = transfer })
                        .contextMenu {
                            Button("Ask Trackers for Peers") { client.reannounce(transfer) }
                                .disabled(transfer.paused)
                        }
                        .padding(.vertical, 9)
                }
                .listStyle(.inset)
            }
            Divider()
            HStack {
                Text(client.transfers.count == 1 ? "1 transfer" : "\(client.transfers.count) transfers")
                Menu {
                    Picker("Upload", selection: $client.uploadMode) {
                        ForEach(UploadMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }.pickerStyle(.inline)
                    if client.network.limit > 0 {
                        Divider()
                        let stats = client.network
                        Text(stats.tuning.upload == 0 ? "Upload: unlimited" : "Upload: \(bytes(Int64(stats.tuning.upload)))/s")
                        if stats.rtt > 0 { Text("TCP latency: \(stats.rtt) ms") }
                        Text("Open files & sockets: \(stats.descriptors)/\(stats.limit)")
                        Text("Peer limit: \(stats.connections) · File pool: \(stats.files)")
                    }
                } label: {
                    Label(client.uploadMode.rawValue, systemImage: "speedometer")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Upload mode and network statistics")
                Spacer()
                Rates(down: client.transfers.reduce(0) { $0 + $1.down },
                      up: client.transfers.reduce(0) { $0 + $1.up })
            }
            .foregroundStyle(.secondary)
            .font(.callout)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(.bar)
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Open Torrent", systemImage: "plus") { client.openFile() }
                    .help("Open Torrent (⌘O)")
                Button("Add Magnet Link", systemImage: "link") { client.present() }
                    .help("Add Magnet Link (⌘L)")
            }
        }
        .overlay {
            if client.dropTarget { RoundedRectangle(cornerRadius: 9).strokeBorder(.tint, lineWidth: 3) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, urls.count == 1 else { return false }
            client.present(url)
            return true
        } isTargeted: { client.dropTarget = $0 }
        .sheet(item: $client.draft) { draft in
            AddTransfer(client: client, draft: draft)
        }
        .alert("SwiftTorrent", isPresented: Binding(get: { client.warning != nil },
                                                   set: { if !$0 { client.warning = nil } })) {
            Button("OK") { client.warning = nil }
        } message: { Text(client.warning ?? "") }
        .alert("Remove transfer?", isPresented: Binding(get: { client.removing != nil },
                                                      set: { if !$0 { client.removing = nil } }),
               presenting: client.removing) { transfer in
            Button("Remove", role: .destructive) { client.remove(transfer) }
            Button("Cancel", role: .cancel) {}
        } message: { transfer in
            Text("\(transfer.name) will stop sharing. Downloaded files will stay on disk.")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 62, weight: .medium))
                .foregroundStyle(.white, Color.accentColor.gradient)
                .accessibilityHidden(true)
            Text("No transfers").font(.title2.bold())
            Text("Drop a .torrent file here or add a magnet link.")
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Open Torrent…", systemImage: "folder") { client.openFile() }
                    .buttonStyle(.borderedProminent)
                Button("Magnet Link…", systemImage: "link") { client.present() }
            }
            .controlSize(.large)
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TransferRow: View {
    let transfer: Transfer
    let toggle, remove: () -> Void

    private var peerDetails: String {
        var lines = ["\(transfer.peers) connected · \(transfer.known) known",
                     "\(transfer.connecting) connecting · \(transfer.candidates) candidates"]
        if transfer.trackerPeers == -2 { lines.append("Last tracker request failed") }
        if transfer.trackerPeers >= 0 { lines.append("Last tracker reply: \(transfer.trackerPeers) peers") }
        if transfer.dhtPeers >= 0 { lines.append("Last DHT reply: \(transfer.dhtPeers) peers") }
        return lines.joined(separator: "\n")
    }

    private var status: (text: String, icon: String, color: Color) {
        if transfer.error != nil { return ("Error", "exclamationmark.triangle.fill", .red) }
        if transfer.paused { return ("Paused", "pause.circle.fill", .secondary) }
        if transfer.retrySeconds > 0 {
            return ("File limit · retry in \(transfer.retrySeconds)s", "arrow.clockwise.circle", .orange)
        }
        let discovery = transfer.connecting > 0 ? "Connecting" : "Finding peers"
        switch transfer.phase {
        case .checking: return ("Checking", "checkmark.shield", .orange)
        case .metadata: return (transfer.peers == 0 ? discovery : "Getting metadata", "link", .accentColor)
        case .downloading: return (transfer.peers == 0 ? discovery : "Downloading", "arrow.down.circle.fill", .accentColor)
        case .seeding: return ("Seeding", "arrow.up.circle.fill", .green)
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: status.icon).font(.title).foregroundStyle(status.color).frame(width: 30)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(transfer.name).fontWeight(.semibold).truncationMode(.middle)
                    Spacer()
                    if transfer.total > 0 {
                        Text(transfer.progress, format: .percent.precision(.fractionLength(1)))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: transfer.progress).tint(status.color)
                HStack(spacing: 8) {
                    if let error = transfer.error {
                        Text(error).foregroundStyle(.red).help(error)
                    } else {
                        Text(status.text)
                        if transfer.total > 0 {
                            Text("\(bytes(transfer.done)) of \(bytes(transfer.total))")
                        }
                        if !transfer.paused {
                            Text("\(transfer.peers)/\(transfer.known) peers")
                                .help(peerDetails)
                            Spacer()
                            Rates(down: transfer.down, up: transfer.up)
                        }
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            let play = transfer.paused || transfer.error != nil
            Button(play ? "Resume" : "Pause", systemImage: play ? "play.fill" : "pause.fill", action: toggle)
                .help(play ? "Resume" : "Pause")
            Button("Show in Finder", systemImage: "magnifyingglass") {
                NSWorkspace.shared.activateFileViewerSelecting([transfer.folder])
            }
            .help("Show in Finder")
            Button("Remove Transfer", systemImage: "xmark", action: remove)
                .help("Remove Transfer")
        }
        .lineLimit(1)
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }
}

private struct AddTransfer: View {
    @ObservedObject var client: Client
    @ObservedObject var draft: Client.Draft
    @Environment(\.dismiss) private var dismiss
    @AppStorage("destination") private var destination = URL.downloadsDirectory.path

    private var input: URL? {
        if let source = draft.source, source.isFileURL { return source }
        let text = draft.link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("magnet:?") else { return nil }
        return URL(string: text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Transfer").font(.title2.bold())
            if let source = draft.source, source.isFileURL {
                Label(source.lastPathComponent, systemImage: "doc").lineLimit(2)
            } else {
                TextField("magnet:?xt=…", text: $draft.link).textFieldStyle(.roundedBorder)
            }
            HStack {
                Label(destination, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.directoryURL = URL(filePath: destination)
                    if panel.runModal() == .OK, let url = panel.url { destination = url.path }
                }
            }
            Text("Saves in a new subfolder. Completed downloads seed until paused or removed.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Transfer") {
                    guard let input else { return }
                    dismiss()
                    client.add(input, to: URL(filePath: destination, directoryHint: .isDirectory))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(input == nil || !client.ready)
            }
        }
        .frame(width: 410)
        .padding(24)
    }
}
