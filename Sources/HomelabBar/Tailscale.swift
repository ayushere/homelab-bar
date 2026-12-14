import Foundation

/// The parts of `tailscale status --json` (run on this Mac) that tell whether a machine is on the tailnet.
struct TailscaleStatus: Decodable {
    struct Node: Decodable {
        let hostName: String
        let dnsName: String
        let ips: [String]?
        let online: Bool?
        let routes: [String]?  // subnet routes this node advertises, e.g. 192.168.1.50/32
        enum CodingKeys: String, CodingKey {
            case hostName = "HostName", dnsName = "DNSName", ips = "TailscaleIPs", online = "Online", routes = "PrimaryRoutes"
        }
        var shortDNS: String { String(dnsName.split(separator: ".").first ?? "") }
    }
    let backendState: String
    let me: Node
    let peers: [String: Node]?
    enum CodingKeys: String, CodingKey { case backendState = "BackendState", me = "Self", peers = "Peer" }

    var running: Bool { backendState == "Running" }

    enum Access: Equatable { case online, offline, viaRoute(String), notOnTailnet }

    /// Matches any of the given names/addresses (ssh target host, configured name, reported hostname)
    /// against tailnet peers by hostname, MagicDNS name or Tailscale IP; an IPv4 target inside a
    /// peer's advertised subnet route counts as reachable through that peer.
    func access(for names: [String]) -> Access {
        let keys = Set(names.map { $0.lowercased() }.filter { !$0.isEmpty })
        let nodes = [me] + (peers.map { Array($0.values) } ?? [])
        if let n = nodes.first(where: { n in
            keys.contains(n.hostName.lowercased()) || keys.contains(n.shortDNS.lowercased())
                || keys.contains(n.dnsName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))
                || !(keys.isDisjoint(with: n.ips ?? []))
        }) {
            return n.online ?? true ? .online : .offline  // Self has no Online field
        }
        for ip in keys {
            if let via = nodes.first(where: { ($0.routes ?? []).contains { Self.cidr($0, contains: ip) } }) { return .viaRoute(via.hostName) }
        }
        return .notOnTailnet
    }

    static func cidr(_ cidr: String, contains ip: String) -> Bool {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let bits = Int(parts[1]), (0...32).contains(bits),
              let net = ipv4(String(parts[0])), let addr = ipv4(ip) else { return false }
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
        return net & mask == addr & mask
    }

    static func ipv4(_ s: String) -> UInt32? {
        let o = s.split(separator: ".").compactMap { UInt32($0) }
        guard o.count == 4, o.allSatisfy({ $0 < 256 }), s.split(separator: ".").count == 4 else { return nil }
        return o[0] << 24 | o[1] << 16 | o[2] << 8 | o[3]
    }

    static let cliPaths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]

    /// nil when Tailscale isn't installed on this Mac or its status can't be read.
    static func fetch() async -> TailscaleStatus? {
        guard let cli = cliPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process(), out = Pipe()
                p.executableURL = URL(filePath: cli)
                p.arguments = ["status", "--json"]
                p.standardOutput = out; p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { return cont.resume(returning: nil) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if p.isRunning { p.terminate() } }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: try? JSONDecoder().decode(TailscaleStatus.self, from: data))
            }
        }
    }
}
