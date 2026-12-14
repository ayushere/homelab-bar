import SwiftUI
import ServiceManagement

struct SettingsView: View {
    let store: Store
    var body: some View {
        TabView {
            GeneralPane(store: store).tabItem { Label("General", systemImage: "gearshape") }
            HostsPane(store: store).tabItem { Label("Hosts", systemImage: "server.rack") }
        }
        .frame(width: 660, height: 480)
    }
}

struct GeneralPane: View {
    let store: Store
    @AppStorage("refreshSeconds") private var refresh = 5.0
    @AppStorage("menuBarHost") private var menuBarHost = ""
    @State private var atLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Picker("Refresh every", selection: $refresh) {
                ForEach([2.0, 5, 10, 30, 60], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
            Picker("Menu bar shows", selection: $menuBarHost) {
                Text("First system").tag("")
                ForEach(store.hosts) { Text($0.name).tag($0.name) }
            }
            Toggle("Open at login", isOn: $atLogin)
                .onChange(of: atLogin) { _, on in
                    do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
                    catch { atLogin = SMAppService.mainApp.status == .enabled }
                }
            LabeledContent("Tailscale on this Mac") {
                Text(store.tailscale.map { $0.running ? "Connected as \($0.me.hostName)" : $0.backendState } ?? "Not installed")
            }
            LabeledContent("Config file") {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Collector.configURL]) }
            }
        }
        .formStyle(.grouped)
    }
}

struct HostsPane: View {
    let store: Store
    @State private var selection: String?
    @State private var isNew = false
    @State private var draft = HostConfig(name: "", ssh: "")
    @State private var testResult: String?
    @State private var testing = false
    @State private var saveError: String?

    private var current: HostConfig? { store.hosts.first { $0.name == selection } }
    private var problem: String? { draft.problem(among: store.hosts.filter { isNew || $0.name != selection }) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(store.hosts) { h in
                        HStack(spacing: 6) {
                            Circle().fill(store.snaps[h.name] != nil ? Color.green : store.errors[h.name] != nil ? Tone.bad : Color.gray)
                                .frame(width: 7, height: 7)
                            Text(h.name).lineLimit(1)
                            Spacer()
                            TailnetBadge(access: store.tailnet(h))
                        }
                        .tag(h.name)
                    }
                }
                Divider()
                HStack(spacing: 2) {
                    Button { add() } label: { Image(systemName: "plus").frame(width: 24, height: 22) }
                        .accessibilityLabel("Add host")
                    Button { remove() } label: { Image(systemName: "minus").frame(width: 24, height: 22) }
                        .accessibilityLabel("Remove host").disabled(current == nil)
                    Spacer()
                }
                .buttonStyle(.borderless).padding(6)
            }
            .frame(width: 210)
            Divider()
            if current == nil && !isNew {
                ContentUnavailableView("No host selected", systemImage: "server.rack",
                                       description: Text("Press + to add a Proxmox node, Raspberry Pi or any Linux machine."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                editor
            }
        }
        .onChange(of: selection) { _, name in
            guard let h = store.hosts.first(where: { $0.name == name }) else { return }
            draft = h; isNew = false; testResult = nil; saveError = nil
        }
    }

    private var editor: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name, prompt: Text("pve"))
                TextField("SSH", text: $draft.ssh, prompt: Text("root@pve.local"))
                TextField("Web UI", text: Binding(get: { draft.web ?? "" }, set: { draft.web = $0.isEmpty ? nil : $0 }),
                          prompt: Text("https://pve.local:8006 (optional)"))
            } header: {
                Text(isNew ? "New host" : "Host")
            } footer: {
                Text("Connects with your SSH key, never a password. Use root for Proxmox (guest list, power readings). Set up a key with: ssh-copy-id \(draft.ssh.isEmpty ? "root@host" : draft.ssh)")
                    .textSelection(.enabled)
            }
            Section {
                HStack {
                    Button("Test connection") { Task { await test() } }.disabled(testing || draft.ssh.isEmpty)
                    if testing { ProgressView().controlSize(.small) }
                    Spacer()
                    if isNew { Button("Cancel") { isNew = false; draft = HostConfig(name: "", ssh: "") } }
                    Button(isNew ? "Add host" : "Save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(problem != nil || (!isNew && draft == current))
                }
                if let testResult { Text(testResult).font(.callout).textSelection(.enabled) }
                if let msg = saveError ?? (draft.name.isEmpty && draft.ssh.isEmpty ? nil : problem) {
                    Text(msg).font(.callout).foregroundStyle(Tone.bad)
                }
            }
            if let host = current, !isNew,
               let guests = store.snaps[host.name]?.guests?.filter({ $0.type == "qemu" || $0.type == "lxc" })
                   .sorted(by: { ($0.vmid ?? 0) < ($1.vmid ?? 0) }), !guests.isEmpty {
                Section("Proxmox guests to show") {
                    ForEach(guests, id: \.id) { g in
                        Toggle(isOn: shown(host, g.vmid ?? -1)) {
                            HStack(spacing: 8) {
                                Text("\(g.vmid ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                                Text(g.name ?? g.id)
                                Text(g.type == "lxc" ? "LXC" : "VM").font(.caption).foregroundStyle(.secondary)
                                if g.status != "running" { Text(g.status ?? "").font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                TailnetBadge(access: store.tailnet(guest: g))
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func shown(_ host: HostConfig, _ vmid: Int) -> Binding<Bool> {
        Binding {
            !(host.hiddenGuests ?? []).contains(vmid)
        } set: { show in
            var list = store.hosts
            guard let i = list.firstIndex(where: { $0.name == host.name }) else { return }
            var hidden = Set(list[i].hiddenGuests ?? [])
            if show { hidden.remove(vmid) } else { hidden.insert(vmid) }
            list[i].hiddenGuests = hidden.isEmpty ? nil : hidden.sorted()
            do { try store.save(list) } catch { saveError = error.localizedDescription }
        }
    }

    private func add() {
        selection = nil; isNew = true
        draft = HostConfig(name: "", ssh: ""); testResult = nil; saveError = nil
    }

    private func remove() {
        guard let name = current?.name else { return }
        do { try store.save(store.hosts.filter { $0.name != name }); selection = nil } catch { saveError = error.localizedDescription }
    }

    private func save() {
        var list = store.hosts
        if isNew { list.append(draft) } else if let i = list.firstIndex(where: { $0.name == selection }) { list[i] = draft }
        do {
            try store.save(list)
            isNew = false; saveError = nil
            selection = draft.name
        } catch { saveError = error.localizedDescription }
    }

    private func test() async {
        testing = true; testResult = nil
        defer { testing = false }
        switch await Collector.run(draft) {
        case .failure(let e):
            testResult = "✗ \(e.localizedDescription)"
        case .success(let s):
            var parts = ["✓ Connected to \(s.hostname)"]
            if let g = s.guests {
                parts.append("Proxmox VE, \(g.filter { $0.type == "qemu" || $0.type == "lxc" }.count) guests found")
            } else {
                parts.append("Linux")
            }
            parts.append(s.temp.map { "CPU temp \(Int($0))°" } ?? "no CPU temp sensor (normal for VMs)")
            parts.append(s.watts.map { "CPU power \(fmt($0)) W" } ?? "CPU power not readable (needs root or the udev rule in the README)")
            if !s.gpus.isEmpty { parts.append("\(s.gpus.count) GPU\(s.gpus.count == 1 ? "" : "s")") }
            testResult = parts.joined(separator: " · ")
        }
    }
}
