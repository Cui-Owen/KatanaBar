import Foundation

struct WinGPUService: Sendable {
    static let remoteCollectorScript: String = #"""
import json
import os
import re
import socket
import subprocess
import sys

HOME = os.path.expanduser("~")
WGQ_BIN = os.path.join(HOME, ".local", "bin", "wgq")

def run_cmd(cmd, timeout=6):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except Exception as e:
        return -1, "", str(e)

def parse_gpus():
    rc, out, _ = run_cmd([
        "nvidia-smi",
        "--query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,power.limit",
        "--format=csv,noheader,nounits"
    ])
    gpus = []
    if rc == 0 and out.strip():
        for line in out.strip().splitlines():
            parts = [x.strip() for x in line.split(",")]
            if len(parts) >= 8:
                def to_int(s):
                    try: return int(float(s))
                    except Exception: return 0
                def to_float(s):
                    try: return float(s)
                    except Exception: return 0.0
                gpus.append({
                    "index": to_int(parts[0]),
                    "name": parts[1],
                    "utilizationPercent": to_int(parts[2]),
                    "memoryUsedMiB": to_int(parts[3]),
                    "memoryTotalMiB": to_int(parts[4]),
                    "temperatureC": to_int(parts[5]),
                    "powerDrawW": to_float(parts[6]),
                    "powerLimitW": to_float(parts[7]),
                })
    return gpus

def parse_gpu_compute_pids():
    rc, out, _ = run_cmd([
        "nvidia-smi",
        "--query-compute-apps=pid,used_gpu_memory",
        "--format=csv,noheader,nounits"
    ])
    pid_vram = {}
    if rc == 0 and out.strip():
        for line in out.strip().splitlines():
            parts = [x.strip() for x in line.split(",")]
            if len(parts) >= 2 and parts[0].isdigit():
                try:
                    vram = int(float(parts[1]))
                except Exception:
                    vram = 0
                pid_vram[int(parts[0])] = pid_vram.get(int(parts[0]), 0) + vram
    return pid_vram

def build_children_map():
    rc, out, _ = run_cmd(["ps", "-eo", "pid=,ppid="])
    children = {}
    if rc == 0:
        for line in out.splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                children.setdefault(int(parts[1]), []).append(int(parts[0]))
    return children

def descendants_of(root_pid, children_map):
    res = set()
    stack = [root_pid]
    while stack:
        cur = stack.pop()
        if cur in res:
            continue
        res.add(cur)
        for ch in children_map.get(cur, []):
            stack.append(ch)
    return res

def fetch_wgq_tasks(pid_vram, children_map):
    if not os.path.isfile(WGQ_BIN):
        return False, [], set()
    rc, out, _ = run_cmd([WGQ_BIN, "ls", "--json"])
    if rc != 0 or not out.strip():
        return True, [], set()
    try:
        raw = json.loads(out).get("tasks", [])
    except Exception:
        return True, [], set()

    managed_pids = set()
    tasks = []
    q_pos = 0
    for t in raw:
        st = str(t.get("state", "Q"))
        pos = None
        if st in ("Q", "H"):
            q_pos += 1
            pos = q_pos

        pid = t.get("pid")
        task_vram = None
        if isinstance(pid, int) and pid > 0:
            tree = descendants_of(pid, children_map)
            managed_pids.update(tree)
            vram_sum = sum(pid_vram.get(p, 0) for p in tree)
            if vram_sum > 0:
                task_vram = vram_sum

        tasks.append({
            "id": int(t["id"]),
            "name": str(t.get("name", f"task_{t['id']}")),
            "command": str(t.get("command", "")),
            "workdir": str(t.get("workdir", "")),
            "state": st,
            "queuePosition": pos,
            "createdAtEpoch": float(t.get("created_at") or 0),
            "startedAtEpoch": float(t["started_at"]) if t.get("started_at") else None,
            "finishedAtEpoch": float(t["finished_at"]) if t.get("finished_at") else None,
            "pid": pid if isinstance(pid, int) else None,
            "exitStatus": int(t["exit_status"]) if t.get("exit_status") is not None else None,
            "logPath": str(t.get("log_path", "")),
            "gpuMemoryMiB": task_vram,
        })
    return True, tasks, managed_pids

def derive_proc_label(comm, args):
    tokens = args.split()
    for i, tok in enumerate(tokens):
        if tok == "-m" and i + 1 < len(tokens):
            return tokens[i + 1]
        if tok.endswith(".py") or tok.endswith(".sh"):
            return os.path.basename(tok)
    return comm

def fetch_unmanaged_processes(pid_vram, managed_pids):
    uid = os.getuid()
    my_pid = os.getpid()
    rc, out, _ = run_cmd(["ps", "-u", str(uid), "-o", "pid=,etimes=,pcpu=,comm=,args="])
    if rc != 0:
        return []

    ignore_comms = {
        "systemd", "(sd-pam)", "sshd", "bash", "zsh", "sh", "fish",
        "ps", "python3", "tmux: server", "tmux", "wgq", "nvidia-smi", "cat", "tail",
        "node", "code", "rg", "git", "tar", "gzip", "scp", "sftp-server", "dbus-daemon"
    }
    interesting_bins = ("python", "uv", "torchrun", "accelerate", "pytest", "ffmpeg", "rsync", "cargo", "swift")

    procs = []
    for line in out.splitlines():
        m = re.match(r"^\s*(\d+)\s+(\d+)\s+([\d.]+)\s+(\S+)\s+(.*)$", line)
        if not m:
            continue
        pid = int(m.group(1))
        if pid == my_pid or pid in managed_pids:
            continue
        etimes = int(m.group(2))
        pcpu = float(m.group(3))
        comm = m.group(4)
        args = m.group(5).strip()

        if "wgq _worker" in args or "unattended-upgrade" in args or "/usr/bin/python3 -" in args:
            continue
        if comm in ("node", "rg", "git", "sftp-server", "sshd", "systemd", "dbus-daemon"):
            continue

        vram = pid_vram.get(pid)
        is_gpu = vram is not None and vram > 0
        has_compute_bin = any(k in args for k in interesting_bins)
        is_active_compute = (has_compute_bin and pcpu >= 0.5) or (comm not in ignore_comms and pcpu >= 15.0)

        if not (is_gpu or is_active_compute):
            continue

        cwd = None
        try:
            cwd = os.readlink(f"/proc/{pid}/cwd")
            if cwd.startswith(HOME):
                cwd = "~" + cwd[len(HOME):]
        except Exception:
            pass

        procs.append({
            "pid": pid,
            "name": derive_proc_label(comm, args),
            "command": args[:240],
            "workdir": cwd,
            "elapsedSeconds": etimes,
            "cpuPercent": pcpu,
            "gpuMemoryMiB": vram,
        })

    procs.sort(key=lambda x: ((x["gpuMemoryMiB"] or 0), x["cpuPercent"]), reverse=True)
    return procs[:10]

def fetch_host_stats():
    cores = os.cpu_count() or 1
    try:
        load1 = os.getloadavg()[0]
    except Exception:
        load1 = 0.0

    mem_total = 0
    mem_avail = 0
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    mem_total = int(line.split()[1]) // 1024
                elif line.startswith("MemAvailable:"):
                    mem_avail = int(line.split()[1]) // 1024
    except Exception:
        pass
    mem_used = max(mem_total - mem_avail, 0)

    st = os.statvfs(HOME)
    disk_total = st.f_blocks * st.f_frsize
    disk_free = st.f_bavail * st.f_frsize
    disk_used = max(disk_total - disk_free, 0)
    return cores, load1, mem_used, mem_total, disk_used, disk_total

def main():
    gpus = parse_gpus()
    pid_vram = parse_gpu_compute_pids()
    children_map = build_children_map()
    wgq_installed, queue_tasks, managed_pids = fetch_wgq_tasks(pid_vram, children_map)
    unmanaged = fetch_unmanaged_processes(pid_vram, managed_pids)
    cores, load1, mem_used, mem_total, disk_used, disk_total = fetch_host_stats()

    for t in queue_tasks:
        wd = t.get("workdir", "")
        if wd.startswith(HOME):
            t["workdir"] = "~" + wd[len(HOME):]

    payload = {
        "hostname": socket.gethostname(),
        "wgqInstalled": wgq_installed,
        "gpus": gpus,
        "cpuCores": cores,
        "load1m": round(load1, 2),
        "memUsedMiB": mem_used,
        "memTotalMiB": mem_total,
        "diskUsedBytes": disk_used,
        "diskTotalBytes": disk_total,
        "queueTasks": queue_tasks,
        "unmanagedProcesses": unmanaged,
    }
    sys.stdout.write(json.dumps(payload, ensure_ascii=False))

if __name__ == "__main__":
    main()
"""#

    func fetchSnapshot(hostAlias: String, useControlMaster: Bool) async throws -> WinGPUSnapshot {
        let (code, stdout, stderr) = try await SSHProcessRunner.runSSH(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            socketPrefix: "katanabar-wg",
            connectTimeout: 4,
            remoteCommand: "/usr/bin/python3 -",
            stdinString: Self.remoteCollectorScript,
            timeoutSeconds: 10
        )
        guard code == 0 else {
            throw CollectorError.sshFailed(code: code, stderr: stderr)
        }
        guard let data = stdout.data(using: .utf8), !data.isEmpty else {
            throw CollectorError.invalidJSON(detail: String(localized: "返回内容为空"))
        }

        struct RawPayload: Decodable {
            var hostname: String
            var wgqInstalled: Bool
            var gpus: [LocalGPUDevice]
            var cpuCores: Int
            var load1m: Double
            var memUsedMiB: Int
            var memTotalMiB: Int
            var diskUsedBytes: Int64
            var diskTotalBytes: Int64
            var queueTasks: [WinGPUTask]
            var unmanagedProcesses: [WinGPUProcess]
        }

        do {
            let decoded = try JSONDecoder().decode(RawPayload.self, from: data)
            return WinGPUSnapshot(
                fetchedAt: Date(),
                hostname: decoded.hostname,
                wgqInstalled: decoded.wgqInstalled,
                gpus: decoded.gpus,
                cpuCores: decoded.cpuCores,
                load1m: decoded.load1m,
                memUsedMiB: decoded.memUsedMiB,
                memTotalMiB: decoded.memTotalMiB,
                diskUsedBytes: decoded.diskUsedBytes,
                diskTotalBytes: decoded.diskTotalBytes,
                queueTasks: decoded.queueTasks,
                unmanagedProcesses: decoded.unmanagedProcesses
            )
        } catch {
            throw CollectorError.invalidJSON(detail: CollectorError.formatDecodingError(error))
        }
    }

    func performQueueAction(
        hostAlias: String,
        useControlMaster: Bool,
        wgqArguments: [String]
    ) async throws {
        let argsLiteral = String(data: try JSONEncoder().encode(wgqArguments), encoding: .utf8) ?? "[]"
        let py = """
import os, subprocess, sys
wgq = os.path.expanduser("~/.local/bin/wgq")
r = subprocess.run([wgq] + \(argsLiteral), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
if r.returncode != 0:
    sys.stderr.write(r.stderr or f"wgq exited {r.returncode}")
    sys.exit(r.returncode)
"""
        let (code, _, stderr) = try await SSHProcessRunner.runSSH(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            socketPrefix: "katanabar-wg",
            connectTimeout: 4,
            remoteCommand: "/usr/bin/python3 -",
            stdinString: py,
            timeoutSeconds: 10
        )
        guard code == 0 else {
            throw CollectorError.sshFailed(code: code, stderr: stderr)
        }
    }

    func enqueueTask(
        hostAlias: String,
        useControlMaster: Bool,
        name: String,
        workdir: String,
        command: String,
        atTop: Bool,
        hold: Bool
    ) async throws {
        var wgqArgs = ["add", "--json"]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            wgqArgs += ["-n", trimmedName]
        }
        let trimmedDir = workdir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDir.isEmpty {
            wgqArgs += ["-d", trimmedDir]
        }
        if atTop { wgqArgs.append("--top") }
        if hold { wgqArgs.append("--hold") }
        wgqArgs += ["--", command]
        try await performQueueAction(hostAlias: hostAlias, useControlMaster: useControlMaster, wgqArguments: wgqArgs)
    }

    func installBundledPlugin(hostAlias: String, useControlMaster: Bool) async throws {
        guard let url = Bundle.main.url(forResource: "wgq", withExtension: nil),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            throw CollectorError.invalidJSON(detail: "Missing bundled wgq resource")
        }
        let encoded = String(data: try JSONEncoder().encode(content), encoding: .utf8) ?? "\"\""
        let py = """
import os
dst_dir = os.path.expanduser("~/.local/bin")
os.makedirs(dst_dir, exist_ok=True)
dst = os.path.join(dst_dir, "wgq")
with open(dst, "w", encoding="utf-8") as f:
    f.write(\(encoded))
os.chmod(dst, 0o755)
"""
        let (code, _, stderr) = try await SSHProcessRunner.runSSH(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            socketPrefix: "katanabar-wg",
            connectTimeout: 4,
            remoteCommand: "/usr/bin/python3 -",
            stdinString: py,
            timeoutSeconds: 10
        )
        guard code == 0 else {
            throw CollectorError.sshFailed(code: code, stderr: stderr)
        }
    }

    func fetchLogTail(hostAlias: String, useControlMaster: Bool, remotePath: String, lineCount: Int = 90) async throws -> String {
        let jsonPath = String(data: try JSONEncoder().encode(remotePath), encoding: .utf8) ?? "\"\""
        let py = """
import os, subprocess, sys
p = os.path.expanduser(\(jsonPath))
if not os.path.isfile(p):
    sys.stdout.write("[LOG_MISSING]\\n" + p + "\\n")
else:
    r = subprocess.run(["tail", "-n", "\(max(lineCount, 10))", p], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    sys.stdout.write(r.stdout)
"""
        let (code, stdout, stderr) = try await SSHProcessRunner.runSSH(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            socketPrefix: "katanabar-wg",
            connectTimeout: 4,
            remoteCommand: "/usr/bin/python3 -",
            stdinString: py,
            timeoutSeconds: 10
        )
        guard code == 0 else {
            throw CollectorError.sshFailed(code: code, stderr: stderr)
        }
        if stdout.isEmpty {
            return String(localized: "(日志当前为空)")
        }
        return stdout.replacingOccurrences(of: "[LOG_MISSING]", with: String(localized: "[日志文件尚未生成或不存在]"))
    }
}
