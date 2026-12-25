// swift-tools-version: 6.0
import Foundation
import PackageDescription

#if arch(arm64)
let defaultPrefix = "/opt/homebrew"
#else
let defaultPrefix = "/usr/local"
#endif
let brew = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"] ?? defaultPrefix
let torrent = "\(brew)/opt/libtorrent-rasterbar"
// Match the ABI of the installed bottle, including its feature macros.
let pc = try String(contentsOfFile: "\(torrent)/lib/pkgconfig/libtorrent-rasterbar.pc", encoding: .utf8)
let defines = pc.split(separator: "\n").first { $0.hasPrefix("Cflags:") }?
    .split(separator: " ").filter { $0.hasPrefix("-D") }.map(String.init) ?? []
let includes = [torrent, "\(brew)/opt/boost", "\(brew)/opt/openssl@4", "\(brew)/opt/openssl@3"]

let package = Package(
    name: "SwiftTorrent",
    // The local libtorrent bottle is built for this macOS release.
    platforms: [.macOS("\(max(14, ProcessInfo.processInfo.operatingSystemVersion.majorVersion)).0")],
    targets: [
        .target(
            name: "TorrentBridge",
            cxxSettings: [.unsafeFlags(defines + includes.map { "-I\($0)/include" })],
            linkerSettings: [.unsafeFlags(["-L\(torrent)/lib"]), .linkedLibrary("torrent-rasterbar")]
        ),
        .executableTarget(name: "SwiftTorrent", dependencies: ["TorrentBridge"]),
        .testTarget(name: "SwiftTorrentTests", dependencies: ["SwiftTorrent", "TorrentBridge"])
    ],
    cxxLanguageStandard: .cxx17
)
