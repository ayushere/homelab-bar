import Foundation

struct HostConfig: Codable, Identifiable, Equatable {
    var name: String
    var ssh: String            // user@host, anything `ssh` accepts (incl. ~/.ssh/config aliases)
    var web: String?           // optional web UI link shown in the detail view
    var hiddenGuests: [Int]?   // Proxmox VMIDs not to show
    var id: String { name }

    /// True when the ssh target can't be mistaken for an ssh option (it goes straight into ssh's argv).
    var safeTarget: Bool { !ssh.isEmpty && !ssh.hasPrefix("-") && !ssh.contains(where: \.isWhitespace) }

    /// The web UI link, only if it's http(s): it's opened with NSWorkspace, which would launch any URL scheme.
    var webURL: URL? { web.flatMap(URL.init(string:)).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil } }

    /// The host part of the ssh target, for Tailscale matching.
    var address: String { String(ssh.split(separator: "@").last ?? Substring(ssh)) }

    /// nil when valid. The ssh target goes straight into ssh's argv, so a leading "-" would be read as an option.
    func problem(among others: [HostConfig]) -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if others.contains(where: { $0.name == name }) { return "Another host is already called \(name)." }
        if !safeTarget { return "SSH target must look like user@host." }
        if let web, !web.isEmpty, webURL == nil { return "Web UI must be an http(s) URL, like https://host:8006." }
        return nil
    }
}

struct Snapshot: Decodable {
    struct Disk: Decodable { let mount: String; let size: Double; let used: Double }
    struct GPU: Decodable { let name: String; let busy: Double; let vramUsed: Double; let vramTotal: Double; let temp: Double?; let watts: Double? }
    /// One row of Proxmox `pvesh get /cluster/resources` (node, qemu, lxc, storage…).
    struct PveResource: Decodable {
        let id: String; let type: String
        let name: String?; let vmid: Int?; let status: String?; let storage: String?
        let uptime: Double?; let cpu: Double?; let maxcpu: Double?; let mem: Double?; let maxmem: Double?; let disk: Double?; let maxdisk: Double?
    }
    let hostname: String
    let cpu: Double
    let watts: Double?        // CPU package (Intel RAPL); nil when unreadable (non-root)
    let memTotal: Double
    let memUsed: Double
    let temp: Double?
    let load: Double
    let uptime: Double
    let disks: [Disk]
    let gpus: [GPU]
    let guests: [PveResource]?
}

enum Collector {
    static let configURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/homelab-bar/hosts.json")

    /// Hosts from the config file; empty on first run (added in Settings).
    /// A file that doesn't parse is left untouched and the app runs with no hosts, so nothing overwrites it.
    static func loadHosts() -> [HostConfig] {
        guard let data = try? Data(contentsOf: configURL) else { return [] }
        if let hosts = try? JSONDecoder().decode([HostConfig].self, from: data) { return hosts }
        NSLog("homelab-bar: \(configURL.path) is not valid JSON; fix or delete it")
        return []
    }

    static func saveHosts(_ hosts: [HostConfig]) throws {
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(hosts).write(to: configURL, options: .atomic)
    }

    /// Runs the collector script on the host over ssh (key auth only, multiplexed connection).
    static func run(_ host: HostConfig) async -> Result<Snapshot, Error> {
        // Checked here too, not only in Settings: hosts.json can be edited by hand.
        guard host.safeTarget else {
            return .failure(NSError(domain: "ssh", code: 2, userInfo: [NSLocalizedDescriptionKey: "Refusing SSH target \"\(host.ssh)\": it must look like user@host."]))
        }
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(filePath: "/usr/bin/ssh")
                p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5",
                               "-o", "StrictHostKeyChecking=accept-new",
                               "-o", "ControlMaster=auto", "-o", "ControlPath=~/.ssh/hlb-%C", "-o", "ControlPersist=120",
                               "--", host.ssh, "sh", "-s"]
                let input = Pipe(), output = Pipe(), errors = Pipe()
                p.standardInput = input; p.standardOutput = output; p.standardError = errors
                do { try p.run() } catch { return cont.resume(returning: .failure(error)) }
                input.fileHandleForWriting.write(Data(script.utf8))
                try? input.fileHandleForWriting.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                let err = errors.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                do {
                    cont.resume(returning: .success(try JSONDecoder().decode(Snapshot.self, from: data)))
                } catch {
                    let msg = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    let last = msg.split(separator: "\n").last.map(String.init)
                    cont.resume(returning: .failure(NSError(domain: "ssh", code: Int(p.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: last ?? (data.isEmpty ? "no output" : "bad output: \(error)")])))
                }
            }
        }
    }

    /// POSIX sh + awk, piped to `sh -s` on the remote host. Prints one JSON object.
    /// Samples /proc/stat and RAPL 1 s apart, so CPU % and watts need no state on the Mac.
    static let script = #"""
    rapl=/sys/class/powercap/intel-rapl:0
    s1=$(head -1 /proc/stat); e1=$(cat $rapl/energy_uj 2>/dev/null)
    sleep 1
    s2=$(head -1 /proc/stat); e2=$(cat $rapl/energy_uj 2>/dev/null)
    cpu=$(printf '%s\n%s\n' "$s1" "$s2" | awk '{idle=$5+$6; t=0; for(i=2;i<=NF;i++) t+=$i; if(NR==1){i1=idle;t1=t} else printf "%.1f", (t>t1) ? (1-(idle-i1)/(t-t1))*100 : 0}')
    watts=null
    if [ -n "$e1" ] && [ -n "$e2" ]; then
      watts=$(awk -v a="$e1" -v b="$e2" -v m="$(cat $rapl/max_energy_range_uj 2>/dev/null || echo 0)" 'BEGIN{d=b-a; if(d<0)d+=m; printf "%.1f", d/1e6}')
    fi
    mem=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf "\"memTotal\":%d,\"memUsed\":%d", t*1024, (t-a)*1024}' /proc/meminfo)
    temp=null
    for h in /sys/class/hwmon/hwmon*; do
      case "$(cat $h/name 2>/dev/null)" in coretemp|k10temp|zenpower|cpu_thermal|soc_thermal)
        t=$(cat $h/temp1_input 2>/dev/null) && temp=$(awk -v t="$t" 'BEGIN{printf "%.0f", t/1000}'); break;; esac
    done
    # SBCs (Raspberry Pi etc.) without a matching hwmon: the first thermal zone is the SoC
    if [ "$temp" = null ] && t=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null); then temp=$(awk -v t="$t" 'BEGIN{printf "%.0f", t/1000}'); fi
    disks=$(df -P -B1 -x tmpfs -x devtmpfs -x overlay -x efivarfs -x squashfs -x fuse 2>/dev/null | awk 'NR>1 && $2 > 1e9 && $6 !~ /^\/(boot|snap|run|etc)/ {printf "%s{\"mount\":\"%s\",\"size\":%s,\"used\":%s}", (n++?",":""), $6, $2, $3}')
    gpus=""
    for d in /sys/class/drm/card*/device; do
      [ -r $d/gpu_busy_percent ] || continue
      hw=$(ls -d $d/hwmon/hwmon* 2>/dev/null | head -1)
      g=$(awk -v b="$(cat $d/gpu_busy_percent)" -v u="$(cat $d/mem_info_vram_used)" -v vt="$(cat $d/mem_info_vram_total)" \
          -v t="$(cat $hw/temp1_input 2>/dev/null || echo -1)" -v p="$(cat $hw/power1_average 2>/dev/null || echo -1)" \
          'BEGIN{printf "{\"name\":\"AMD GPU\",\"busy\":%s,\"vramUsed\":%s,\"vramTotal\":%s,\"temp\":%s,\"watts\":%s}", b, u, vt, (t<0?"null":t/1000), (p<0?"null":p/1e6)}')
      gpus="$gpus${gpus:+,}$g"
    done
    if command -v nvidia-smi >/dev/null 2>&1; then
      g=$(nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null |
          awk -F', ' '{printf "%s{\"name\":\"%s\",\"busy\":%s,\"vramUsed\":%d,\"vramTotal\":%d,\"temp\":%s,\"watts\":%s}", (n++?",":""), $1, $2, $3*1048576, $4*1048576, $5, ($6 ~ /^[0-9.]+$/ ? $6 : "null")}')
      [ -n "$g" ] && gpus="$gpus${gpus:+,}$g"
    fi
    guests=null
    command -v pvesh >/dev/null 2>&1 && guests=$(pvesh get /cluster/resources --output-format json 2>/dev/null || echo null)
    printf '{"hostname":"%s","cpu":%s,"watts":%s,%s,"temp":%s,"load":%s,"uptime":%s,"disks":[%s],"gpus":[%s],"guests":%s}\n' \
      "$(hostname)" "$cpu" "$watts" "$mem" "$temp" "$(cut -d' ' -f1 /proc/loadavg)" "$(cut -d' ' -f1 /proc/uptime)" "$disks" "$gpus" "$guests"
    """#
}
