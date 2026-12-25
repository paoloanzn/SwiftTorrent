import Foundation
import TorrentBridge

struct Transfer: Identifiable, Equatable, Sendable {
    enum Phase: Sendable { case checking, metadata, downloading, seeding }

    let id: UUID
    let name: String
    let folder: URL
    let phase: Phase
    let paused: Bool
    let error: String?
    let progress: Double
    let done, total, down, up: Int64
    let peers, known, connecting, candidates, retrySeconds: Int
    let trackerPeers, dhtPeers: Int

    fileprivate init(id: UUID, status: STStatus) {
        self.id = id
        let title = String(cString: status.name)
        name = title.isEmpty ? "Magnet \(id.uuidString.prefix(8))" : title
        folder = URL(filePath: String(cString: status.path), directoryHint: .isDirectory)
        phase = switch status.phase {
        case STChecking: .checking
        case STMetadata: .metadata
        case STSeeding: .seeding
        default: .downloading
        }
        paused = status.paused
        let message = String(cString: status.error)
        error = message.isEmpty ? nil : message
        progress = min(1, max(0, Double(status.progress)))
        done = status.done
        total = status.total
        down = paused ? 0 : Int64(status.down)
        up = paused ? 0 : Int64(status.up)
        peers = paused ? 0 : Int(status.peers)
        known = max(peers, Int(status.known))
        connecting = Int(status.connecting)
        candidates = Int(status.candidates)
        trackerPeers = Int(status.trackerPeers)
        dhtPeers = Int(status.dhtPeers)
        retrySeconds = Int(status.retrySeconds)
    }
}

enum UploadMode: String, CaseIterable, Sendable {
    case automatic = "Automatic"
    case fixed = "2 MB/s"
    case unlimited = "Unlimited"
}

struct NetworkStats: Sendable, Equatable {
    var descriptors = 0, limit = 0, connections = 0, files = 0, rtt = 0
    var pressure = false
    var tuning = SpeedControl.Tuning()
}

// One session-wide decision every five seconds. Never cap downloads. Keep
// libtorrent's peer selection and per-peer, rate-based request sizing.
struct SpeedControl {
    struct Tuning: Sendable, Equatable {
        var upload = 0, attempts = 16, queueSeconds = 3
    }

    private var baseline = 0, samples = 0, cooldown = 0
    private var downloadSum: Int64 = 0, uploadSum: Int64 = 0
    private var rttSum = 0, rttSamples = 0
    private var trial: (down: Int64, rtt: Int)?
    private var cap = 0

    mutating func sample(mode: UploadMode, hotspot: Bool, downloading: Bool, down: Int64, up: Int64,
                         rtt: Int, peers: Int, connecting: Int, pressure: Bool) -> Tuning {
        if !downloading || mode != .automatic {
            self = SpeedControl()
            cap = mode == .fixed ? 2_000_000 : 0
        } else {
            samples += 1
            downloadSum += down
            uploadSum += up
            if rtt > 0 {
                rttSum += rtt
                rttSamples += 1
                if baseline == 0 { baseline = rtt }
                baseline = min(rtt, baseline + max(1, baseline / 100))
            }
            if samples == 4 { evaluate(hotspot: hotspot) }
        }
        let busy = connecting > max(24, peers * 2) || (down > 0 && peers >= 40)
        let attempts = pressure ? 2 : busy ? 5 : hotspot ? 12 : 24
        // Increase the horizon only on very long paths, with the original
        // hard limit on outstanding requests. Keep healthy paths responsive.
        let queue = rtt >= 500 ? 4 : rtt > 0 && rtt < 100 ? 2 : 3
        return Tuning(upload: cap, attempts: attempts, queueSeconds: queue)
    }

    private mutating func evaluate(hotspot: Bool) {
        let down = downloadSum / Int64(samples), up = uploadSum / Int64(samples)
        let rtt = rttSamples >= 2 ? rttSum / rttSamples : 0
        samples = 0; downloadSum = 0; uploadSum = 0; rttSum = 0; rttSamples = 0
        if let before = trial {
            // Reject a trial that didn't improve throughput or relieve queueing.
            let faster = down > before.down + max(32_000, before.down / 10)
            let lowerDelay = rtt > 0 && rtt * 5 < before.rtt * 4 && down * 10 >= before.down * 9
            if !faster && !lowerDelay { cap = 0 }
            trial = nil
            cooldown = cap == 0 ? 6 : 3
        } else if cooldown > 0 {
            cooldown -= 1
        } else if cap > 0 {
            // Probe for recovered uplink capacity, then remeasure uncapped.
            cap = up < cap / 2 || cap >= 4_000_000 ? 0 : cap * 5 / 4
            cooldown = 2
        } else if up >= 256_000 && ((hotspot && up >= 2_250_000) || rtt > baseline + max(60, baseline / 3)) {
            trial = (down, rtt)
            cap = Int(min(hotspot ? 2_000_000 : 100_000_000, up * 3 / 4))
        }
    }
}

struct TorrentError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func check(_ message: UnsafePointer<CChar>?) throws {
    if let message { throw TorrentError(String(cString: message)) }
}

private final class Session {
    let raw: OpaquePointer

    init(loopback: Bool) throws {
        var pointer: OpaquePointer?
        try check(st_open(loopback, &pointer))
        guard let pointer else { throw TorrentError("Could not start libtorrent.") }
        raw = pointer
    }

    deinit { st_close(raw) }
}

// Only this actor touches the bridge. Its synchronous methods cannot interleave
// index changes, native buffer reads or atomic resume-file replacements.
actor TorrentEngine {
    private let directory: URL
    private let loopback: Bool
    private var session: Session?
    private var ids: [UUID] = [] // Same order as the native status batch.
    private var lastSave = ContinuousClock.now
    private var retry = Set<UUID>()
    private var retryRestore: ContinuousClock.Instant?
    private var nextSaveRetry = ContinuousClock.now
    private var closed = false
    private var uploadMode = UploadMode.automatic
    private var hotspot = false
    private var control = SpeedControl()
    private var nextSample = ContinuousClock.now
    private(set) var network = NetworkStats()
    var needsMaintenance: Bool { !retry.isEmpty || retryRestore != nil }

    private func descriptorFailure(_ error: Error) -> Bool {
        var reason = error as NSError
        while let inner = reason.userInfo[NSUnderlyingErrorKey] as? NSError { reason = inner }
        return reason.domain == NSPOSIXErrorDomain && [Int(EMFILE), Int(ENFILE)].contains(reason.code)
    }

    func configure(_ mode: UploadMode, hotspot: Bool) {
        guard uploadMode != mode || self.hotspot != hotspot else { return }
        uploadMode = mode
        self.hotspot = hotspot
        control = SpeedControl()
        nextSample = .now
    }

    private func tune(_ raw: OpaquePointer, _ transfers: [Transfer]) throws {
        let active = transfers.contains { !$0.paused && $0.phase == .downloading }
        guard ContinuousClock.now >= nextSample || (!active && network.tuning.upload != 0 && uploadMode == .automatic) else { return }
        var info = STNetwork()
        try check(st_network(raw, &info))
        let tuning = control.sample(mode: uploadMode, hotspot: hotspot, downloading: active,
            down: transfers.reduce(0) { $0 + $1.down }, up: transfers.reduce(0) { $0 + $1.up },
            rtt: Int(info.rtt), peers: transfers.reduce(0) { $0 + $1.peers },
            connecting: transfers.reduce(0) { $0 + $1.connecting }, pressure: info.pressure)
        if network.tuning != tuning {
            try check(st_tune(raw, Int32(tuning.upload), Int32(tuning.attempts), Int32(tuning.queueSeconds)))
        }
        network = NetworkStats(descriptors: Int(info.descriptors), limit: Int(info.limit),
            connections: Int(info.connections), files: Int(info.files), rtt: Int(info.rtt),
            pressure: info.pressure, tuning: tuning)
        nextSample = .now + .seconds(5)
    }

    init(directory: URL, loopback: Bool = false) {
        self.directory = directory
        self.loopback = loopback
    }

    private func start() throws -> OpaquePointer {
        guard !closed else { throw TorrentError("SwiftTorrent is closing.") }
        if let session { return session.raw }
        let session = try Session(loopback: loopback)
        network = NetworkStats()
        control = SpeedControl()
        nextSample = .now
        self.session = session
        return session.raw
    }

    private func file(_ id: UUID) -> URL {
        directory.appending(component: "\(id.uuidString).fastresume")
    }

    func restore() throws -> [String] {
        retryRestore = nil
        do { return try loadRecords() }
        catch where descriptorFailure(error) {
            if let raw = session?.raw { try check(st_back_off(raw)) }
            retryRestore = .now + .seconds(5)
            return []
        }
    }

    private func loadRecords() throws -> [String] {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var warnings: [String] = []
        for url in files where url.pathExtension == "fastresume" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  !ids.contains(id) else { continue }
            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                guard !data.isEmpty else { throw TorrentError("Empty resume file.") }
                let raw = try start()
                try data.withUnsafeBytes { bytes in
                    try check(st_restore(raw, bytes.baseAddress, bytes.count))
                }
                ids.append(id)
            } catch where descriptorFailure(error) {
                throw error
            } catch {
                warnings.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if ids.isEmpty { session = nil }
        return warnings
    }

    @discardableResult
    func add(_ source: URL, to destination: URL, separateFolder: Bool = true) throws -> UUID {
        guard source.isFileURL || source.scheme?.lowercased() == "magnet" else {
            throw TorrentError("Choose a .torrent file or a magnet link.")
        }
        let id = UUID()
        let input = source.isFileURL ? source.path : source.absoluteString
        var folder = destination
        if separateFolder {
            // Never merge an untrusted torrent with files already in Downloads.
            let title = source.isFileURL ? source.deletingPathExtension().lastPathComponent : "Magnet"
            let prefix = String(decoding: title.utf8.prefix(120), as: UTF8.self)
            folder.append(component: "\(prefix) – \(id.uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        do {
            let raw = try start()
            try check(st_add(raw, input, folder.path))
            ids.append(id)
            do {
                try save(ids.count - 1, raw)
            } catch {
                try check(st_remove(raw, ids.count - 1))
                ids.removeLast()
                throw error
            }
        } catch {
            if ids.isEmpty { session = nil }
            if separateFolder { _ = rmdir(folder.path) } // Only removes an empty folder.
            throw error
        }
        return id
    }

    private func save(_ index: Int, _ raw: OpaquePointer, flush: Bool = false) throws {
        var buffer: UnsafeRawPointer?
        var count = 0
        try check(st_checkpoint(raw, index, flush, &buffer, &count))
        guard let buffer, count > 0 else { throw TorrentError("Missing resume data.") }
        do {
            try Data(bytes: buffer, count: count).write(to: file(ids[index]), options: .atomic)
            retry.remove(ids[index])
        } catch where descriptorFailure(error) {
            try check(st_back_off(raw))
            retry.insert(ids[index])
            if flush { throw error }
        }
    }

    func reannounce(_ id: UUID) throws {
        guard let raw = session?.raw, let index = ids.firstIndex(of: id) else { return }
        try check(st_reannounce(raw, index))
    }

    func setPaused(_ paused: Bool, id: UUID) throws {
        guard let raw = session?.raw, let index = ids.firstIndex(of: id) else { return }
        try check(st_pause(raw, index, paused))
        retry.insert(id)
        try save(index, raw)
    }

    func remove(_ id: UUID) throws {
        guard let raw = session?.raw, let index = ids.firstIndex(of: id) else { return }
        try FileManager.default.removeItem(at: file(id))
        try check(st_remove(raw, index))
        ids.remove(at: index)
        retry.remove(id)
        if ids.isEmpty { session = nil }
    }

    func snapshot() throws -> [Transfer] {
        if let retryRestore, ContinuousClock.now >= retryRestore {
            let problems = try restore()
            if !problems.isEmpty { throw TorrentError(problems.joined(separator: "\n")) }
        }
        guard let raw = session?.raw else { network = NetworkStats(); return [] }
        try check(st_refresh(raw))
        let checkpoint = lastSave.duration(to: .now) >= .seconds(30)
        let retrying = !retry.isEmpty && ContinuousClock.now >= nextSaveRetry
        if retrying { nextSaveRetry = .now + .seconds(5) }
        if checkpoint { lastSave = .now }
        var result: [Transfer] = []
        result.reserveCapacity(ids.count)
        var failures: [String] = []
        for (index, id) in ids.enumerated() {
            var status = STStatus()
            try check(st_status(raw, index, &status))
            result.append(Transfer(id: id, status: status))
            if (checkpoint && status.dirty) || (retrying && retry.contains(id)) {
                do { try save(index, raw) } catch {
                    retry.insert(id)
                    failures.append(error.localizedDescription)
                }
            }
        }
        try tune(raw, result)
        if !failures.isEmpty { throw TorrentError(failures.joined(separator: "\n")) }
        return result
    }

    func shutdown() throws {
        guard let raw = session?.raw else { closed = true; return }
        var failures: [String] = []
        for index in ids.indices {
            do { try save(index, raw, flush: true) } catch { failures.append(error.localizedDescription) }
        }
        // Keep the session alive if quitting is cancelled after a failed save.
        if !failures.isEmpty { throw TorrentError(failures.joined(separator: "\n")) }
        closed = true
        ids.removeAll()
        session = nil
    }

    func listeningPort() throws -> UInt16 {
        var port: UInt16 = 0
        try check(st_port(try start(), &port))
        return port
    }
}
