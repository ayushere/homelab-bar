import Foundation
import Testing
@testable import HomelabBar

private let status = try! JSONDecoder().decode(TailscaleStatus.self, from: Data("""
{"BackendState":"Running",
 "Self":{"HostName":"mac","DNSName":"mac.tail1.ts.net.","TailscaleIPs":["100.64.0.1"]},
 "Peer":{
  "a":{"HostName":"pve","DNSName":"proxmox-node.tail1.ts.net.","TailscaleIPs":["100.64.0.2"],"Online":true,"PrimaryRoutes":["192.168.1.50/32","10.0.5.0/24"]},
  "b":{"HostName":"laptop","DNSName":"laptop.tail1.ts.net.","TailscaleIPs":["100.64.0.3"],"Online":false}}}
""".utf8))

@Test func matchesByHostnameDNSNameAndIP() {
    #expect(status.access(for: ["pve"]) == .online)
    #expect(status.access(for: ["proxmox-node"]) == .online)            // MagicDNS short name
    #expect(status.access(for: ["proxmox-node.tail1.ts.net"]) == .online)
    #expect(status.access(for: ["100.64.0.2"]) == .online)
    #expect(status.access(for: ["LAPTOP"]) == .offline)                 // case-insensitive, peer offline
    #expect(status.access(for: ["mac"]) == .online)                     // this Mac itself
}

@Test func subnetRoutesAndMisses() {
    #expect(status.access(for: ["192.168.1.50"]) == .viaRoute("pve"))
    #expect(status.access(for: ["10.0.5.77"]) == .viaRoute("pve"))
    #expect(status.access(for: ["192.168.1.51"]) == .notOnTailnet)
    #expect(status.access(for: ["nas", ""]) == .notOnTailnet)
}

@Test func cidrMath() {
    #expect(TailscaleStatus.cidr("0.0.0.0/0", contains: "8.8.8.8"))
    #expect(!TailscaleStatus.cidr("10.0.0.0/8", contains: "11.0.0.1"))
    #expect(!TailscaleStatus.cidr("10.0.0.0/33", contains: "10.0.0.1"))
    #expect(TailscaleStatus.ipv4("1.2.3") == nil)
    #expect(TailscaleStatus.ipv4("1.2.3.256") == nil)
}

@Test func hostValidation() {
    let pve = HostConfig(name: "pve", ssh: "root@pve")
    #expect(pve.problem(among: []) == nil)
    #expect(HostConfig(name: "x", ssh: "-oProxyCommand=evil").problem(among: []) != nil)  // ssh option injection
    #expect(HostConfig(name: "x", ssh: "root@a b").problem(among: []) != nil)
    #expect(HostConfig(name: "pve", ssh: "root@other").problem(among: [pve]) != nil)       // duplicate name
    #expect(HostConfig(name: "x", ssh: "pi@pi", web: "pi.local").problem(among: []) != nil)
    #expect(HostConfig(name: "x", ssh: "pi@pi", web: "file:///etc/passwd").problem(among: []) != nil)
    #expect(HostConfig(name: "x", ssh: "pi@pi", web: "https://pi:8006").webURL != nil)
}

@Test func hostsFromDiskCantInjectSSHOptions() async {
    // Bypasses Settings validation, like a hand-edited hosts.json; must fail before ssh is started.
    guard case .failure(let e) = await Collector.run(HostConfig(name: "x", ssh: "-oProxyCommand=touch /tmp/pwned")) else {
        Issue.record("expected refusal"); return
    }
    #expect(e.localizedDescription.contains("Refusing"))
    #expect(!FileManager.default.fileExists(atPath: "/tmp/pwned"))
}

@Test func oldConfigFilesStillLoad() throws {
    let hosts = try JSONDecoder().decode([HostConfig].self, from: Data(#"[{"name":"pve","ssh":"root@pve"}]"#.utf8))
    #expect(hosts.first?.hiddenGuests == nil)
}
