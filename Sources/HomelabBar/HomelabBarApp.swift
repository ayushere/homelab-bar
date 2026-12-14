import SwiftUI

@main
enum Main {
    // Synchronous on purpose: calling App.main() from inside a MainActor job blocks the main actor,
    // so the Store's polling Task would never run.
    static func main() {
        if CommandLine.arguments.contains("--check") {
            Task { exit(await check()) }
            dispatchMain()
        }
        HomelabBarApp.main()
    }

    /// `HomelabBar --check`: polls every configured host once and prints what it got. Exit 1 if any host fails.
    static func check() async -> Int32 {
        var failed: Int32 = 0
        for host in Collector.loadHosts() {
            switch await Collector.run(host) {
            case .success(let s):
                assert(s.memTotal > 0 && (0...100).contains(s.cpu), "implausible snapshot from \(host.name)")
                print("✓ \(host.name): cpu \(fmt(s.cpu))% mem \(gb(s.memUsed))/\(gb(s.memTotal)) temp \(s.temp.map { fmt($0) + "°" } ?? "—") watts \(s.watts.map(fmt) ?? "—") disks \(s.disks.count) gpus \(s.gpus.count) guests \(s.guests?.count ?? 0)")
            case .failure(let e):
                failed = 1
                print("✗ \(host.name): \(e.localizedDescription)")
            }
        }
        let store = await Store()
        await store.refresh()
        let sections = await MainActor.run {
            ["Systems: " + store.systems.map(\.name).joined(separator: ", ")] + store.guests.map {
                "  \($0.info.type == "lxc" ? "LXC" : "VM ") \($0.info.vmid ?? 0) \($0.info.name ?? "?"): " +
                (store.host(for: $0.info).map { "ssh host \($0.name), temp \(store.cpuTemp($0.name).map { "\(Int($0.value))° fromHost=\($0.fromHost)" } ?? "—")" } ?? "Proxmox only")
                + ", tailscale \(store.tailnet(guest: $0.info).map { "\($0)" } ?? "unknown")"
            } + store.hosts.map { "  \($0.name) tailscale: \(store.tailnet($0).map { "\($0)" } ?? "unknown")" }
        }
        sections.forEach { print($0) }
        return failed
    }
}

struct HomelabBarApp: App {
    @State private var store = Store()
    var body: some Scene {
        MenuBarExtra {
            PopoverView(store: store)
        } label: {
            MenuLabel(store: store)
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(store: store) }
    }
}

@MainActor @Observable
final class Store {
    private(set) var hosts = Collector.loadHosts()
    var tailscale: TailscaleStatus?
    var snaps: [String: Snapshot] = [:]
    var errors: [String: String] = [:]
    var history: [String: [Double]] = [:]
    var lastUpdate: Date?
    var selected: String?

    init() {
        Task {
            while true {
                await refresh()
                let secs = UserDefaults.standard.double(forKey: "refreshSeconds")
                try? await Task.sleep(for: .seconds(secs > 0 ? secs : 5))
            }
        }
    }

    func refresh() async {
        async let ts = TailscaleStatus.fetch()
        let current = hosts
        await withTaskGroup(of: (String, Result<Snapshot, Error>).self) { group in
            for h in current { group.addTask { (h.name, await Collector.run(h)) } }
            for await (name, result) in group {
                guard hosts.contains(where: { $0.name == name }) else { continue }  // removed or renamed meanwhile
                switch result {
                case .success(let s):
                    snaps[name] = s; errors[name] = nil
                    history[name, default: []].append(s.cpu)
                    if history[name]!.count > 120 { history[name]!.removeFirst() }  // 10 min at 5 s
                case .failure(let e):
                    snaps[name] = nil; errors[name] = e.localizedDescription
                }
            }
        }
        tailscale = await ts
        lastUpdate = .now
    }

    /// Writes the config file, then polls right away so changes show without waiting.
    func save(_ new: [HostConfig]) throws {
        try Collector.saveHosts(new)
        for gone in Set(hosts.map(\.name)).subtracting(new.map(\.name)) { snaps[gone] = nil; errors[gone] = nil; history[gone] = nil }
        hosts = new
        Task { await refresh() }
    }

    func tailnet(_ h: HostConfig) -> TailscaleStatus.Access? {
        tailscale?.access(for: [h.address, h.name, snaps[h.name]?.hostname ?? ""])
    }
    func tailnet(guest g: Snapshot.PveResource) -> TailscaleStatus.Access? { tailscale?.access(for: [g.name ?? ""]) }

    var online: Int { hosts.filter { snaps[$0.name] != nil }.count }
    /// CPU package (RAPL) + GPU board power. Not wall power.
    var totalWatts: Double { snaps.values.reduce(0) { $0 + ($1.watts ?? 0) + $1.gpus.reduce(0) { $0 + ($1.watts ?? 0) } } }
    var allGPUs: [Snapshot.GPU] { hosts.compactMap { snaps[$0.name] }.flatMap(\.gpus) }

    /// CPU temp for a host. VMs have no CPU sensors, so a host that is a guest on a Proxmox node
    /// (matched by name) gets that node's CPU temp, with `fromHost` set.
    func cpuTemp(_ name: String) -> (value: Double, fromHost: Bool)? {
        guard let s = snaps[name] else { return nil }
        if let t = s.temp { return (t, false) }
        return allGuests.first { host(for: $0.info)?.name == name }?.nodeTemp.map { ($0, true) }
    }

    typealias Guest = (node: String, nodeTemp: Double?, info: Snapshot.PveResource)
    /// Guests to show: all of them minus the ones unticked in Settings.
    var guests: [Guest] {
        allGuests.filter { g in !(hosts.first { $0.name == g.node }?.hiddenGuests ?? []).contains(g.info.vmid ?? -1) }
    }
    /// Every VM and container reported by any Proxmox node, by VMID.
    var allGuests: [Guest] {
        hosts.flatMap { h -> [Guest] in
            guard let s = snaps[h.name] else { return [] }
            return (s.guests ?? []).filter { $0.type == "qemu" || $0.type == "lxc" }.map { (h.name, s.temp, $0) }
        }.sorted { ($0.info.vmid ?? 0) < ($1.info.vmid ?? 0) }
    }
    /// The configured SSH host that is this guest, matched by name.
    func host(for g: Snapshot.PveResource) -> HostConfig? {
        hosts.first { $0.name == g.name || (g.name != nil && snaps[$0.name]?.hostname == g.name) }
    }
    /// Configured hosts that aren't a Proxmox guest: the physical machines.
    var systems: [HostConfig] {
        let guestHosts = Set(allGuests.compactMap { host(for: $0.info)?.name })
        return hosts.filter { !guestHosts.contains($0.name) }
    }
}

// MARK: - Menu bar label (two tiny lines, like Stats)

struct MenuLabel: View {
    let store: Store
    @AppStorage("menuBarHost") private var menuBarHost = ""
    var body: some View {
        Image(nsImage: render())
    }

    func render() -> NSImage {
        let first = (store.hosts.first { $0.name == menuBarHost } ?? store.systems.first).flatMap { store.snaps[$0.name] }
        let gpu = store.allGPUs.first
        let line1 = first.map { "CPU \(Int($0.cpu))% · \($0.temp.map { "\(Int($0))°" } ?? "—")" } ?? "CPU —"
        let line2 = "\(gpu.map { "GPU \(Int($0.busy))%" } ?? "\(store.online)/\(store.hosts.count) up") · \(Int(store.totalWatts))W"
        let warn = store.lastUpdate != nil && store.online < store.hosts.count
        let view = HStack(spacing: 3) {
            Image(systemName: "server.rack").font(.system(size: 12))
            VStack(alignment: .leading, spacing: -1) { Text(line1); Text(line2) }
                .font(.system(size: 9, weight: .medium, design: .monospaced))
            if warn { Text("!").font(.system(size: 11, weight: .bold)) }
        }
        .foregroundStyle(.black)
        let r = ImageRenderer(content: view)
        r.scale = 2
        let img = r.nsImage ?? NSImage()
        img.isTemplate = true  // follows menu bar light/dark
        return img
    }
}

// MARK: - Popover

enum Tone {
    static let ok = Color(red: 0.49, green: 0.83, blue: 0.78)
    static let warn = Color(red: 0.94, green: 0.65, blue: 0.29)
    static let bad = Color(red: 0.94, green: 0.42, blue: 0.42)
    static func of(_ pct: Double) -> Color { pct >= 90 ? bad : pct >= 75 ? warn : ok }
    static func temp(_ c: Double) -> Color { c >= 85 ? bad : c >= 70 ? warn : ok }
}

func fmt(_ v: Double) -> String { v < 10 && v != v.rounded() ? String(format: "%.1f", v) : String(Int(v.rounded())) }
func gb(_ bytes: Double) -> String { let g = bytes / 1_073_741_824; return g < 10 ? String(format: "%.1f GB", g) : "\(Int(g.rounded())) GB" }
func uptime(_ s: Double) -> String { s >= 86400 ? "up \(Int(s / 86400))d" : s >= 3600 ? "up \(Int(s / 3600))h" : "up \(Int(s / 60))m" }

struct PopoverView: View {
    @Bindable var store: Store
    var body: some View {
        // MenuBarExtra windows grow with content but never shrink, which left a blank strip.
        // So the overview stays laid out (hidden) under the detail view: the window keeps one height.
        let detail = store.selected.flatMap { name in store.hosts.first { $0.name == name } }
        ZStack(alignment: .top) {
            Overview(store: store)
                .opacity(detail == nil ? 1 : 0)
                .allowsHitTesting(detail == nil)
                .accessibilityHidden(detail != nil)
            if let detail { HostDetail(store: store, host: detail) }
        }
        .frame(width: 380)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

struct Overview: View {
    let store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Homelab").font(.system(size: 15, weight: .semibold))
                    Text("\(store.online) of \(store.hosts.count) hosts online · \(store.lastUpdate.map { "updated \($0.formatted(date: .omitted, time: .standard))" } ?? "connecting…")")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        if store.tailscale != nil { TailscaleLogo().frame(width: 11, height: 11) }
                        Text(store.tailscale.map { $0.running ? "Connected as \($0.me.hostName)" : "Tailscale is \($0.backendState.lowercased())" } ?? "Tailscale not found on this Mac")
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    Text("\(Int(store.totalWatts)) W").font(.system(size: 20, weight: .medium, design: .monospaced)).foregroundStyle(Tone.ok)
                    Text("CPU + GPU, not wall").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            Divider()
            if store.hosts.isEmpty {
                VStack(spacing: 6) {
                    Text("No servers yet").font(.system(size: 13, weight: .semibold))
                    Text("Add a Proxmox node, Raspberry Pi or any Linux machine you can reach with an SSH key.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(24)
            }
            let guests = store.guests
            if !store.systems.isEmpty { section("SYSTEMS", store.systems.count) }
            ForEach(store.systems) { hostRow($0) }
            ForEach([("VMS", "qemu"), ("LXCS", "lxc")], id: \.1) { title, type in
                let list = guests.filter { $0.info.type == type }
                if !list.isEmpty {
                    section(title, list.count)
                    ForEach(list, id: \.info.id) { g in
                        // Guests we can SSH into get full in-guest stats; the rest show what Proxmox reports.
                        if let h = store.host(for: g.info), store.snaps[h.name] != nil { hostRow(h) } else { GuestRow(g: g, tailnet: store.tailnet(guest: g.info)); Divider() }
                    }
                }
            }
            if !storageRows.isEmpty { StorageList(rows: storageRows).padding(.vertical, 8) }
            Footer(web: store.systems.first { store.snaps[$0.name]?.guests != nil }?.webURL)
        }
    }

    private func section(_ title: String, _ count: Int) -> some View {
        Text("\(title)  \(count)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 2)
    }

    private func hostRow(_ host: HostConfig) -> some View {
        VStack(spacing: 0) {
            Button { store.selected = host.name } label: { HostRow(host: host, snap: store.snaps[host.name], error: store.errors[host.name], temp: store.cpuTemp(host.name), tailnet: store.tailnet(host)) }
                .buttonStyle(.plain)
            Divider()
        }
    }

    private var storageRows: [(String, Double, Double)] {
        store.hosts.flatMap { h -> [(String, Double, Double)] in
            guard let s = store.snaps[h.name] else { return [] }
            let pools = (s.guests ?? []).filter { $0.type == "storage" }
                .compactMap { r in r.maxdisk.flatMap { $0 > 0 ? ("\(h.name) · \(r.storage ?? r.id)", r.disk ?? 0, $0) : nil } }
            return s.guests != nil ? pools : s.disks.map { ("\(h.name) · \($0.mount)", $0.used, $0.size) }
        }
    }
}

struct HostRow: View {
    let host: HostConfig
    let snap: Snapshot?
    let error: String?
    let temp: (value: Double, fromHost: Bool)?
    let tailnet: TailscaleStatus.Access?
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Circle().fill(snap != nil ? Color.green : error != nil ? Tone.bad : Color.gray).frame(width: 7, height: 7)
                Text(host.name).font(.system(size: 13, weight: .semibold))
                TailnetBadge(access: tailnet)
                Text(subtitle).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text(snap.map { uptime($0.uptime) } ?? (error != nil ? "unreachable" : "…"))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(snap == nil && error != nil ? Tone.bad : .secondary)
            }
            if let s = snap {
                HStack(spacing: 10) {
                    Meter(label: "CPU", value: "\(fmt(s.cpu))%", pct: s.cpu)
                    Meter(label: "RAM", value: "\(Int(s.memUsed / s.memTotal * 100))%", pct: s.memUsed / s.memTotal * 100)
                    Meter(label: temp?.fromHost == true ? "Host temp" : "Temp", value: temp.map { "\(Int($0.value))°" } ?? "—",
                          pct: temp?.value ?? 0, color: temp.map { Tone.temp($0.value) })
                    let w = s.watts ?? 0
                    Meter(label: "Power", value: w > 0 ? "\(fmt(w)) W" : "—", pct: min(w / 65 * 100, 100), color: Tone.ok)
                }
                ForEach(Array(s.gpus.enumerated()), id: \.offset) { _, g in
                    HStack(spacing: 10) {
                        Meter(label: "GPU", value: "\(Int(g.busy))%", pct: g.busy)
                        Meter(label: "VRAM", value: "\(Int(g.vramUsed / max(g.vramTotal, 1) * 100))%", pct: g.vramUsed / max(g.vramTotal, 1) * 100)
                        Meter(label: "GPU temp", value: g.temp.map { "\(Int($0))°" } ?? "—", pct: g.temp ?? 0, color: g.temp.map(Tone.temp))
                        Meter(label: "GPU pwr", value: g.watts.map { "\(fmt($0)) W" } ?? "—", pct: min((g.watts ?? 0) / 225 * 100, 100), color: Tone.ok)
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .help(error ?? "Show details")
    }
    private var subtitle: String {
        guard let s = snap else { return host.ssh.split(separator: "@").last.map(String.init) ?? host.ssh }
        if let g = s.guests { return "Proxmox · \(g.filter { $0.type == "qemu" || $0.type == "lxc" }.count) guests" }
        return "\(gb(s.memUsed)) / \(gb(s.memTotal))"
    }
}

/// A Proxmox guest we can't SSH into: stats as Proxmox sees them (RAM is host-side, so ZFS/ARC guests look full).
struct GuestRow: View {
    let g: Store.Guest
    let tailnet: TailscaleStatus.Access?
    var body: some View {
        let r = g.info, running = r.status == "running"
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Circle().fill(running ? Color.green : Color.gray).frame(width: 7, height: 7)
                Text(r.name ?? r.id).font(.system(size: 13, weight: .semibold))
                TailnetBadge(access: tailnet)
                Text("\(r.type == "lxc" ? "CT" : "VM") \(r.vmid ?? 0) · \(g.node)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                Spacer()
                Text(running ? uptime(r.uptime ?? 0) : r.status ?? "—").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
            if running {
                let cpu = (r.cpu ?? 0) * 100, ram = (r.mem ?? 0) / max(r.maxmem ?? 1, 1) * 100
                HStack(spacing: 10) {
                    Meter(label: "CPU", value: "\(fmt(cpu))%", pct: cpu)
                    Meter(label: "RAM", value: "\(Int(ram))%", pct: ram)
                    Meter(label: "Host temp", value: g.nodeTemp.map { "\(Int($0))°" } ?? "—", pct: g.nodeTemp ?? 0, color: g.nodeTemp.map(Tone.temp))
                    if r.type == "lxc", let size = r.maxdisk, size > 0 {
                        Meter(label: "Disk", value: "\(Int((r.disk ?? 0) / size * 100))%", pct: (r.disk ?? 0) / size * 100)
                    } else { Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .help("\(r.name ?? r.id): \(gb(r.mem ?? 0)) / \(gb(r.maxmem ?? 0)) RAM as Proxmox sees it")
    }
}

/// Whether a machine is on this Mac's tailnet: the Tailscale icon when it is, nothing when it isn't
/// (or when Tailscale isn't available on this Mac). The icon itself is never recoloured or altered.
struct TailnetBadge: View {
    let access: TailscaleStatus.Access?
    var body: some View {
        if let access {
            switch access {
            case .online: logo("On your tailnet, online")
            case .offline: labelled("offline", "On your tailnet, but offline")
            case .viaRoute(let via): labelled("via \(via)", "Reachable over Tailscale through \(via)'s subnet route")
            case .notOnTailnet: EmptyView()
            }
        }
    }
    private func logo(_ help: String) -> some View {
        TailscaleLogo().frame(width: 12, height: 12).help(help).accessibilityLabel("Tailscale: \(help)")
    }
    private func labelled(_ text: String, _ help: String) -> some View {
        HStack(spacing: 3) {
            TailscaleLogo().frame(width: 12, height: 12)
            Text(text).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).fixedSize()
        }
        .help(help).accessibilityElement(children: .ignore).accessibilityLabel("Tailscale: \(help)")
    }
}

/// Tailscale's nine-dot icon, drawn from the official media kit SVG (tailscale.com/press, viewBox 169):
/// dots r=18 on a 54-pt grid, four solid, five at 40% opacity; #1E1E1F on light backgrounds, white on dark.
struct TailscaleLogo: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let ink = scheme == .dark ? Color.white : Color(red: 0x1E / 255, green: 0x1E / 255, blue: 0x1F / 255)
        Canvas { ctx, size in
            let k = min(size.width, size.height) / 169
            for row in 0..<3 {
                for col in 0..<3 {
                    let solid = row == 1 || (row == 2 && col == 1)
                    let dot = CGRect(x: (12.5 + 54 * Double(col)) * k, y: (12.5 + 54 * Double(row)) * k, width: 36 * k, height: 36 * k)
                    ctx.fill(Path(ellipseIn: dot), with: .color(ink.opacity(solid ? 1 : 0.4)))
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

struct Meter: View {
    let label: String, value: String, pct: Double
    var color: Color? = nil
    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(label).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.system(size: 10, design: .monospaced)).foregroundStyle(color ?? Tone.of(pct))
            }.font(.system(size: 10))
            Bar(pct: pct, color: color ?? Tone.of(pct))
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct Bar: View {
    let pct: Double, color: Color
    var height: CGFloat = 4
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(color).frame(width: max(g.size.width * min(pct, 100) / 100, 2))
            }
        }.frame(height: height)
    }
}

struct StorageList: View {
    let rows: [(String, Double, Double)]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("STORAGE").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(rows, id: \.0) { name, used, size in
                HStack(spacing: 10) {
                    Text(name).font(.system(size: 11)).lineLimit(1).frame(width: 130, alignment: .leading)
                    Bar(pct: used / size * 100, color: Tone.of(used / size * 100), height: 6)
                    Text("\(gb(used)) / \(gb(size))").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        .frame(width: 110, alignment: .trailing)
                }
            }
        }.padding(.horizontal, 16)
    }
}

struct Footer: View {
    let web: URL?
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                if let url = web { Button("Proxmox UI") { NSWorkspace.shared.open(url) } }
                Button("Settings…") { NSApp.activate(); openSettings() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless).font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
}

// MARK: - Host detail

struct HostDetail: View {
    let store: Store
    let host: HostConfig
    var body: some View {
        let s = store.snaps[host.name]
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button { store.selected = nil } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless).accessibilityLabel("Back")
                VStack(alignment: .leading, spacing: 1) {
                    Text(host.name).font(.system(size: 15, weight: .semibold))
                    Text(s.map { "\($0.hostname) · load \(fmt($0.load)) · \(uptime($0.uptime))" } ?? store.errors[host.name] ?? "…")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if let w = s?.watts { Text("\(fmt(w)) W").font(.system(size: 18, design: .monospaced)).foregroundStyle(Tone.ok) }
            }
            if let s {
                HStack { Text("CPU · last 10 min").foregroundStyle(.secondary); Spacer(); Text("\(fmt(s.cpu))%").foregroundStyle(Tone.of(s.cpu)) }
                    .font(.system(size: 11))
                Sparkline(values: store.history[host.name] ?? []).frame(height: 54)
                HStack(alignment: .top, spacing: 12) {
                    Card(title: "MEMORY") {
                        Text("\(gb(s.memUsed)) / \(gb(s.memTotal))").font(.system(size: 15, design: .monospaced)).foregroundStyle(Tone.of(s.memUsed / s.memTotal * 100))
                        Bar(pct: s.memUsed / s.memTotal * 100, color: Tone.of(s.memUsed / s.memTotal * 100))
                    }
                    Card(title: "SENSORS") {
                        Text("\(store.cpuTemp(host.name).map { "\($0.fromHost ? "Host CPU" : "CPU") \(Int($0.value))°" } ?? "CPU —") · \(s.watts.map { "\(fmt($0)) W" } ?? "— W")")
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)  // both cards take the taller one's height
                if let guests = s.guests?.filter({ $0.type == "qemu" || $0.type == "lxc" }).sorted(by: { ($0.vmid ?? 0) < ($1.vmid ?? 0) }), !guests.isEmpty {
                    Text("GUESTS").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    ForEach(guests, id: \.id) { g in
                        HStack(spacing: 8) {
                            Text("\(g.vmid ?? 0)").foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
                            Circle().fill(g.status == "running" ? Color.green : .gray).frame(width: 6, height: 6)
                            Text(g.name ?? g.id).lineLimit(1).layoutPriority(1)
                            if g.type == "lxc" { Text("LXC").font(.system(size: 10)).foregroundStyle(.secondary) }
                            Spacer(minLength: 4)
                            Text("\(Int((g.cpu ?? 0) * 100))%").frame(width: 36, alignment: .trailing)
                            Text("\(gb(g.mem ?? 0)) / \(gb(g.maxmem ?? 0))").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).frame(width: 108, alignment: .trailing)
                        }.font(.system(size: 12, design: .monospaced))
                    }
                }
                ForEach(Array(s.gpus.enumerated()), id: \.offset) { _, g in
                    Card(title: "GPU · \(g.name)  \(g.temp.map { "\(Int($0))°" } ?? "") \(g.watts.map { "· \(fmt($0)) W" } ?? "")") {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) { Text("Busy \(Int(g.busy))%"); Bar(pct: g.busy, color: Tone.of(g.busy)) }
                            VStack(alignment: .leading, spacing: 4) { Text("VRAM \(gb(g.vramUsed)) / \(gb(g.vramTotal))"); Bar(pct: g.vramUsed / g.vramTotal * 100, color: Tone.of(g.vramUsed / g.vramTotal * 100)) }
                        }.font(.system(size: 11, design: .monospaced))
                    }
                }
            }
            if let url = host.webURL {
                Button("Open web UI") { NSWorkspace.shared.open(url) }.buttonStyle(.borderless).font(.system(size: 12, weight: .medium))
            }
        }
        .padding(16)
    }
}

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            content
        }
        .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct Sparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { g in
            let pts = values.enumerated().map { i, v in
                CGPoint(x: values.count < 2 ? 0 : g.size.width * CGFloat(i) / CGFloat(values.count - 1),
                        y: g.size.height * (1 - CGFloat(min(v, 100)) / 100))
            }
            ZStack {
                Path { p in guard let f = pts.first else { return }; p.move(to: CGPoint(x: f.x, y: g.size.height)); pts.forEach { p.addLine(to: $0) }; p.addLine(to: CGPoint(x: pts.last!.x, y: g.size.height)) }
                    .fill(Tone.ok.opacity(0.15))
                Path { p in guard let f = pts.first else { return }; p.move(to: f); pts.dropFirst().forEach { p.addLine(to: $0) } }
                    .stroke(Tone.ok, lineWidth: 1.5)
            }
        }
        .accessibilityLabel("CPU history, \(values.count) samples, peak \(Int(values.max() ?? 0)) percent")
    }
}

