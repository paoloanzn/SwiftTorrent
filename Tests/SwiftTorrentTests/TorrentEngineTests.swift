import CryptoKit
import Foundation
import Testing
import TorrentBridge
@testable import SwiftTorrent

private func untilReady(_ engine: TorrentEngine, phase: Transfer.Phase) async throws -> Transfer {
    let deadline = ContinuousClock.now + .seconds(30)
    var latest: Transfer?
    while ContinuousClock.now < deadline {
        latest = try await engine.snapshot().first
        if let latest {
            if let error = latest.error { throw TorrentError(error) }
            if latest.phase == phase && !latest.paused { return latest }
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TorrentError("Timed out waiting for \(phase): \(String(describing: latest))")
}

private func testDirectory() throws -> URL {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}

@Test func adaptAndReleaseUploadLimit() {
    var control = SpeedControl()
    func sample(_ mode: UploadMode = .automatic, down: Int64 = 3_000_000, rtt: Int = 220,
                downloading: Bool = true, pressure: Bool = false) -> SpeedControl.Tuning {
        control.sample(mode: mode, hotspot: true, downloading: downloading, down: down, up: 3_000_000,
                       rtt: rtt, peers: 32, connecting: 112, pressure: pressure)
    }
    for _ in 0..<3 { #expect(sample().upload == 0) }
    let trial = sample()
    #expect(trial.upload == 2_000_000)
    #expect(trial.attempts == 5)
    var improved = control
    for _ in 0..<3 { _ = sample() }
    #expect(sample().upload == 0)
    for _ in 0..<4 {
        let result = improved.sample(mode: .automatic, hotspot: true, downloading: true, down: 4_000_000,
            up: 1_900_000, rtt: 150, peers: 32, connecting: 10, pressure: false)
        #expect(result.upload == 2_000_000)
    }
    control = improved
    #expect(sample(downloading: false).upload == 0)
    #expect(sample(.fixed).upload == 2_000_000)
    #expect(sample(.unlimited).upload == 0)
    #expect(sample(rtt: 600, pressure: true).attempts == 2)
    #expect(sample(rtt: 600).queueSeconds == 4)
    #expect(sample(rtt: 50).queueSeconds == 2)
}

@Test func invalidAndDuplicateTransfers() async throws {
    let root = try testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = TorrentEngine(directory: root, loopback: true)
    let invalid = root.appending(component: "broken.torrent")
    try Data("bad data".utf8).write(to: invalid)
    let damage = root.appending(component: "\(UUID().uuidString).fastresume")
    try Data().write(to: damage)
    let warnings = try await engine.restore()
    #expect(warnings.count == 1)
    await #expect(throws: TorrentError.self) { try await engine.add(invalid, to: root) }
    let magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Example")!
    let id = try await engine.add(magnet, to: root)
    await #expect(throws: TorrentError.self) { try await engine.add(magnet, to: root) }
    await engine.configure(.fixed, hotspot: true)
    let transfers = try await engine.snapshot()
    let stats = await engine.network
    #expect(stats.limit >= 256)
    #expect(stats.descriptors > 0)
    #expect(stats.connections + stats.files < stats.limit)
    #expect(stats.tuning.upload == 2_000_000)
    try await engine.reannounce(id)
    await engine.configure(.unlimited, hotspot: true)
    _ = try await engine.snapshot()
    let unlimited = await engine.network
    #expect(unlimited.tuning.upload == 0)
    #expect(transfers.map(\.id) == [id])
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 4)
    try await engine.shutdown()
}

// Never change the descriptor limit of the parent test runner or the app.
@Test func automaticFileLimitRecovery() async throws {
    await #expect(processExitsWith: .success) {
        try exerciseFileLimit()
    }
}

private func exerciseFileLimit() throws {
    let root = try testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let piece = Data(repeating: 3, count: 16384)
    try piece.write(to: root.appending(component: "test.bin"))
    var info = Data("d6:lengthi16384e4:name8:test.bin12:piece lengthi16384e6:pieces20:".utf8)
    info += Data(Insecure.SHA1.hash(data: piece)) + Data("e".utf8)
    var resume = Data("d11:file-format22:libtorrent resume file12:file-versioni2e4:info".utf8)
    resume += info + Data("9:info-hash20:".utf8) + Data(Insecure.SHA1.hash(data: info))
    resume += Data("6:pausedi0e9:save_path\(root.path.utf8.count):\(root.path)e".utf8)

    func check(_ message: UnsafePointer<CChar>?) throws {
        if let message { throw TorrentError(String(cString: message)) }
    }
    var session: OpaquePointer?
    try check(st_open(true, &session))
    defer { st_close(session) }
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { throw TorrentError("getrlimit") }
    var restricted = rlimit(rlim_cur: 1, rlim_max: limit.rlim_max)
    guard setrlimit(RLIMIT_NOFILE, &restricted) == 0 else { throw TorrentError("setrlimit") }
    defer { _ = setrlimit(RLIMIT_NOFILE, &limit) }
    try resume.withUnsafeBytes { try check(st_restore(session, $0.baseAddress, $0.count)) }
    var status = STStatus()
    func refresh() throws {
        usleep(25_000)
        try check(st_refresh(session))
        try check(st_status(session, 0, &status))
    }
    // Keep the failure in place across the first retry. It must keep trying.
    for _ in 0..<160 where status.retrySeconds < 2 { try refresh() }
    for _ in 0..<8 { try refresh() }
    guard setrlimit(RLIMIT_NOFILE, &limit) == 0 else { throw TorrentError("restore rlimit") }
    guard status.retrySeconds > 0 else { throw TorrentError("No repeated retry: \(String(cString: status.error))") }
    var bytes: UnsafeRawPointer?
    var size = 0
    try check(st_checkpoint(session, 0, true, &bytes, &size))
    guard let bytes, Data(bytes: bytes, count: size).range(of: Data("6:pausedi0e".utf8)) != nil else {
        throw TorrentError("Temporary failure persisted as manual pause")
    }
    var stats = STNetwork()
    try check(st_network(session, &stats))
    guard stats.pressure else { throw TorrentError("Did not reduce connection and file budgets") }
    for _ in 0..<240 where status.phase != STSeeding { try refresh() }
    guard status.phase == STSeeding, !status.paused, status.done == 16384 else {
        throw TorrentError("Did not resume automatically: \(String(cString: status.error))")
    }
}

@Test func resumeOnlyVerifiedPieces() async throws {
    let root = try testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let state = root.appending(component: "state")
    let engine = TorrentEngine(directory: state, loopback: true)
    _ = try await engine.restore()

    // Only the first piece matches. No seed is available to repair the second.
    let piece = Data(repeating: 1, count: 16384)
    let digest = Data(Insecure.SHA1.hash(data: piece))
    let header = Data("d4:infod6:lengthi32768e4:name8:test.bin12:piece lengthi16384e6:pieces40:".utf8)
    let metadata = root.appending(component: "partial.torrent")
    try (header + digest + digest + Data("ee".utf8)).write(to: metadata)
    try (piece + Data(repeating: 2, count: 16384)).write(to: root.appending(component: "test.bin"))
    let id = try await engine.add(metadata, to: root, separateFolder: false)
    let checked = try await untilReady(engine, phase: .downloading)
    #expect(checked.done == 16384)
    try await engine.shutdown()
    try FileManager.default.removeItem(at: metadata)

    let reopened = TorrentEngine(directory: state, loopback: true)
    let warnings = try await reopened.restore()
    #expect(warnings.isEmpty)
    let partial = try await untilReady(reopened, phase: .downloading)
    #expect(partial.id == id)
    #expect(partial.done == 16384)
    #expect(partial.total == 32768)
    try await reopened.shutdown()
}

@Test func localMagnetDownloadAndRestore() async throws {
    let root = try testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let seed = TorrentEngine(directory: root.appending(component: "seed"), loopback: true)
    let state = root.appending(component: "state")
    let peer = TorrentEngine(directory: state, loopback: true)
    _ = try await seed.restore()
    _ = try await peer.restore()

    // BitTorrent v1 fixture with distinct pieces and a short final piece.
    let pieceLength = 256 * 1024
    var pieces = Data()
    var payload = Data()
    for i in 0...128 {
        let piece = Data(repeating: UInt8(i), count: i == 128 ? 137 : pieceLength)
        payload.append(piece)
        pieces.append(contentsOf: Insecure.SHA1.hash(data: piece))
    }
    try payload.write(to: root.appending(component: "test.bin"))
    var info = Data("d6:lengthi\(payload.count)e4:name8:test.bin12:piece lengthi\(pieceLength)e6:pieces\(pieces.count):".utf8)
    info += pieces + Data("e".utf8)
    let metadata = root.appending(component: "fixture.torrent")
    try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: metadata)
    try await seed.add(metadata, to: root, separateFolder: false)
    _ = try await untilReady(seed, phase: .seeding)
    let port = try await seed.listeningPort()
    try #require(port != 0)
    let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
    let magnet = URL(string: "magnet:?xt=urn:btih:\(hash)&x.pe=127.0.0.1:\(port)")!
    let start = ContinuousClock.now
    let id = try await peer.add(magnet, to: root)
    let finished = try await untilReady(peer, phase: .seeding)
    print("Loopback: \(payload.count) bytes including magnet metadata in \(start.duration(to: .now))")
    #expect(finished.done == payload.count)
    #expect(finished.progress == 1)
    let downloaded = finished.folder.appending(component: "test.bin")
    #expect(try Data(contentsOf: downloaded) == payload)
    try await peer.setPaused(true, id: id)
    try await peer.shutdown()
    try await seed.shutdown()

    let reopened = TorrentEngine(directory: state, loopback: true)
    let warnings = try await reopened.restore()
    #expect(warnings.isEmpty)
    let saved = try await reopened.snapshot()
    #expect(saved.first?.paused == true)
    #expect(saved.first?.id == id)
    try await reopened.setPaused(false, id: id)
    _ = try await untilReady(reopened, phase: .seeding)
    try await reopened.remove(id)
    let remaining = try await reopened.snapshot()
    #expect(remaining.isEmpty)
    #expect(try Data(contentsOf: downloaded) == payload)
    #expect(try FileManager.default.contentsOfDirectory(atPath: state.path).isEmpty)
    try await reopened.shutdown()
}
