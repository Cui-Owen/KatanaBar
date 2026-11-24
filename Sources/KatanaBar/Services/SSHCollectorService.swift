import Foundation

enum CollectorError: LocalizedError, Sendable {
    case sshFailed(code: Int32, stderr: String)
    case timeout
    case invalidJSON(detail: String)

    var errorDescription: String? {
        switch self {
        case .sshFailed(let code, let stderr):
            let clean = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.localizedCaseInsensitiveContains("Could not resolve hostname")
                || clean.localizedCaseInsensitiveContains("Operation timed out")
                || clean.localizedCaseInsensitiveContains("Connection timed out")
                || clean.localizedCaseInsensitiveContains("Network is unreachable")
                || clean.localizedCaseInsensitiveContains("Connection closed") {
                return String(localized: "未连接校园网或 UNSW VPN（无法访问 Katana）")
            }
            return clean.isEmpty ? String(localized: "SSH 连接返回退出码 \(code)") : String(localized: "SSH 异常: \(clean)")
        case .timeout:
            return String(localized: "连接 Katana 超时（请检查 UNSW VPN 状态）")
        case .invalidJSON(let detail):
            return String(localized: "解析集群返回数据失败: \(detail)")
        }
    }
}

struct SSHCollectorService: Sendable {
    /// Embedded read-only Python 3.12 script executed via stdin over a single SSH call on Katana.
    /// Writes zero files to $HOME or /srv/scratch.
    static let remotePythonCollector: String = #"""
import concurrent.futures
import getpass
import glob
import grp
import json
import os
import re
import subprocess
import sys
import time

USER = getpass.getuser()
HOME = os.path.expanduser("~")
SCRATCH = f"/srv/scratch/{USER}"

def run_cmd(cmd, timeout=8):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except Exception as e:
        return -1, "", str(e)

def parse_pbs_epoch(s):
    if not s or not isinstance(s, str):
        return None
    for fmt in ("%a %b %d %H:%M:%S %Y", "%a %b  %d %H:%M:%S %Y"):
        try:
            return time.mktime(time.strptime(s.strip(), fmt))
        except Exception:
            pass
    return None

def short_job_id(raw_id):
    s = raw_id.strip()
    if "@" in s:
        s = s.split("@", 1)[0]
    if ".kman" in s:
        s = s.split(".kman", 1)[0]
    elif "." in s:
        s = s.split(".", 1)[0]
    return s

def extract_vnode_name(vnode_str):
    if not vnode_str or not isinstance(vnode_str, str):
        return None
    m = re.search(r"\(?([a-zA-Z0-9_-]+):", vnode_str)
    if m:
        return m.group(1)
    return vnode_str.strip("()")

def parse_depend(dep_str):
    edges = []
    if not dep_str or not isinstance(dep_str, str):
        return edges
    for clause in dep_str.split(","):
        parts = clause.strip().split(":")
        if len(parts) < 2:
            continue
        rel = parts[0].strip()
        if rel in ("afterany", "afterok", "afternotok", "after"):
            for target in parts[1:]:
                tid = short_job_id(target)
                if tid:
                    edges.append({"relation": rel, "targetJobId": tid})
    return edges

def parse_array_counts(s):
    res = {"Queued": 0, "Running": 0, "Exiting": 0, "Expired": 0}
    if not s or not isinstance(s, str):
        return res
    for m in re.finditer(r"(Queued|Running|Exiting|Expired):(\d+)", s):
        res[m.group(1)] = int(m.group(2))
    return res

def count_indices_spec(spec):
    if not spec or not isinstance(spec, str) or spec.strip() == "-":
        return 0
    total = 0
    for part in spec.split(","):
        part = part.strip()
        if "-" in part:
            seg = part.split("-", 1)
            step = 1
            if ":" in seg[1]:
                end_s, step_s = seg[1].split(":", 1)
                step = max(int(step_s), 1)
            else:
                end_s = seg[1]
            try:
                total += max((int(end_s) - int(seg[0])) // step + 1, 0)
            except Exception:
                pass
        elif part.isdigit():
            total += 1
    return total

def parse_gpu_model_req(rlist):
    if not isinstance(rlist, dict):
        return None
    ngpus = int(rlist.get("ngpus", 0) or 0)
    sel = str(rlist.get("select", ""))
    m = re.search(r"gpu_model=([A-Za-z0-9_-]+)", sel)
    if m:
        return m.group(1)
    if ngpus <= 0 and "ngpus=" not in sel:
        return "CPU"
    if "mem_per_gpu_gte_62" in sel or "mem_per_gpu_gte_93" in sel:
        return "现代卡(无V100)"
    return "任意GPU"

def parse_avg_gpu_util(rused):
    if not isinstance(rused, dict):
        return None
    raw = rused.get("GPU_smUtilization_average_per_node_gpu")
    if not raw or not isinstance(raw, str):
        return None
    vals = [int(x) for x in re.findall(r":(\d+)%", raw)]
    if vals:
        return f"{round(sum(vals)/len(vals))}%"
    return None

def parse_jobs_bundle(raw_jobs_dict):
    parents = {}
    subjobs_by_parent = {}

    for full_key, info in raw_jobs_dict.items():
        if not isinstance(info, dict):
            continue
        sid = short_job_id(full_key)
        m_sub = re.match(r"^(\d+)\[(\d+)\]$", sid)
        if m_sub:
            p_id = f"{m_sub.group(1)}[]"
            idx = int(m_sub.group(2))
            rused = info.get("resources_used") or {}
            subjobs_by_parent.setdefault(p_id, []).append({
                "id": sid,
                "index": idx,
                "state": str(info.get("job_state", "Q")),
                "execNode": extract_vnode_name(info.get("exec_vnode")),
                "walltimeUsed": rused.get("walltime"),
                "startTimeEpoch": parse_pbs_epoch(info.get("stime")),
                "exitStatus": info.get("Exit_status"),
                "comment": info.get("comment"),
                "_maxGpuMem": rused.get("GPU_maxGpuMemoryUsed"),
                "_avgGpuUtil": parse_avg_gpu_util(rused),
                "_cpuPct": rused.get("cpupercent"),
                "_obittime": parse_pbs_epoch(info.get("obittime") or info.get("mtime")),
            })
        else:
            parents[sid] = (full_key, info)

    items = []
    for sid, (full_key, info) in parents.items():
        rlist = info.get("Resource_List") or {}
        rused = info.get("resources_used") or {}
        vlist = info.get("Variable_List") or {}
        est = info.get("estimated") or {}
        is_arr = str(info.get("array", "")).lower() == "true" or sid.endswith("[]")
        acounts = parse_array_counts(info.get("array_state_count"))
        arr_spec = info.get("array_indices_submitted")
        total_arr = count_indices_spec(arr_spec) if is_arr else 1

        subs = sorted(subjobs_by_parent.get(sid, []), key=lambda x: x["index"])
        # Aggregate runtime metrics from subjobs when parent is an array container
        exec_node = extract_vnode_name(info.get("exec_vnode"))
        if not exec_node and subs:
            running_nodes = sorted({s["execNode"] for s in subs if s.get("execNode") and s.get("state") == "R"})
            any_nodes = sorted({s["execNode"] for s in subs if s.get("execNode")})
            chosen = running_nodes or any_nodes
            if chosen:
                exec_node = ",".join(chosen[:3]) + ("..." if len(chosen) > 3 else "")

        wall_used = rused.get("walltime")
        if not wall_used and subs:
            w_cands = [s["walltimeUsed"] for s in subs if s.get("walltimeUsed")]
            if w_cands:
                wall_used = max(w_cands)

        exit_status = info.get("Exit_status")
        if exit_status is None and subs:
            exits = [s["exitStatus"] for s in subs if s.get("exitStatus") is not None]
            if exits:
                non_zero = [e for e in exits if e != 0]
                exit_status = non_zero[0] if non_zero else 0

        max_gpu_mem = rused.get("GPU_maxGpuMemoryUsed")
        if not max_gpu_mem and subs:
            gm = [s["_maxGpuMem"] for s in subs if s.get("_maxGpuMem")]
            if gm:
                max_gpu_mem = gm[-1]

        avg_gpu_util = parse_avg_gpu_util(rused)
        if not avg_gpu_util and subs:
            gu = [s["_avgGpuUtil"] for s in subs if s.get("_avgGpuUtil")]
            if gu:
                avg_gpu_util = gu[-1]

        cpu_pct = rused.get("cpupercent")
        if cpu_pct is None and subs:
            cp = [s["_cpuPct"] for s in subs if s.get("_cpuPct") is not None]
            if cp:
                cpu_pct = max(cp)

        start_ep = parse_pbs_epoch(info.get("stime"))
        if start_ep is None and subs:
            st_cands = [s["startTimeEpoch"] for s in subs if s.get("startTimeEpoch")]
            if st_cands:
                start_ep = min(st_cands)

        fin_ep = parse_pbs_epoch(info.get("obittime")) or (
            float(info["history_timestamp"]) if info.get("history_timestamp") else parse_pbs_epoch(info.get("mtime"))
        )

        clean_subs = [
            {k: v for k, v in s.items() if not k.startswith("_")}
            for s in subs
        ]

        out_path = info.get("Output_Path")
        if isinstance(out_path, str) and ":" in out_path:
            out_path = out_path.split(":", 1)[1]

        items.append({
            "id": sid,
            "fullId": full_key,
            "jobName": str(info.get("Job_Name", sid)),
            "queue": str(info.get("queue", "")),
            "rawState": str(info.get("job_state", "Q")),
            "holdTypes": str(info.get("Hold_Types", "n")),
            "isArray": is_arr,
            "arrayIndicesSubmitted": arr_spec,
            "arrayIndicesRemaining": info.get("array_indices_remaining"),
            "arrayQueuedCount": acounts["Queued"],
            "arrayRunningCount": acounts["Running"],
            "arrayExitingCount": acounts["Exiting"],
            "arrayExpiredCount": acounts["Expired"],
            "totalArrayTaskCount": max(total_arr, 1),
            "ncpus": int(rlist.get("ncpus", 1) or 1),
            "ngpus": int(rlist.get("ngpus", 0) or 0),
            "memRequested": str(rlist.get("mem", "-")),
            "gpuModelRequested": parse_gpu_model_req(rlist),
            "walltimeRequested": str(rlist.get("walltime", "00:00:00")),
            "walltimeUsed": wall_used,
            "createdTimeEpoch": parse_pbs_epoch(info.get("ctime")),
            "startTimeEpoch": start_ep,
            "finishedTimeEpoch": fin_ep,
            "eligibleTime": info.get("eligible_time"),
            "estimatedStartEpoch": parse_pbs_epoch(est.get("start_time")),
            "estimatedStartRaw": est.get("start_time"),
            "estimatedNode": extract_vnode_name(est.get("exec_vnode")),
            "execNode": exec_node,
            "comment": info.get("comment"),
            "dependRaw": info.get("depend"),
            "upstreamDependencies": parse_depend(info.get("depend")),
            "workdir": vlist.get("PBS_O_WORKDIR"),
            "outputPath": out_path,
            "exitStatus": exit_status,
            "cpuPercent": cpu_pct,
            "maxGpuMemoryUsed": max_gpu_mem,
            "avgGpuUtilization": avg_gpu_util,
            "subjobs": clean_subs,
        })
    return items

def fetch_active_jobs():
    rc, out, _ = run_cmd(["/opt/pbs/bin/qstat", "-u", USER])
    ids = []
    for line in out.splitlines():
        m = re.match(r"^(\d+(?:\[\])?)\.kman", line.strip())
        if m:
            ids.append(m.group(1))
    if not ids:
        return "23.06", []
    rc2, out2, _ = run_cmd(["/opt/pbs/bin/qstat", "-t", "-f", "-F", "json"] + ids, timeout=10)
    if rc2 != 0 or not out2.strip():
        return "23.06", []
    data = json.loads(out2)
    ver = str(data.get("pbs_version", "23.06"))
    return ver, parse_jobs_bundle(data.get("Jobs") or {})

def fetch_recent_finished():
    rc, out, _ = run_cmd(["/opt/pbs/bin/qstat", "-x", "-u", USER])
    finished_ids = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 10 and re.match(r"^\d+", parts[0]) and parts[9] == "F":
            jid = short_job_id(parts[0])
            finished_ids.append(jid)
    recent_ids = finished_ids[-10:]
    if not recent_ids:
        return []
    rc2, out2, _ = run_cmd(["/opt/pbs/bin/qstat", "-x", "-t", "-f", "-F", "json"] + recent_ids, timeout=10)
    if rc2 != 0 or not out2.strip():
        return []
    data = json.loads(out2)
    items = parse_jobs_bundle(data.get("Jobs") or {})
    items.sort(key=lambda x: x.get("finishedTimeEpoch") or 0, reverse=True)
    return items

def fetch_pstat_gpu():
    rc, out, _ = run_cmd(["/usr/local/bin/pstat", "-g", "--json"], timeout=10)
    if rc != 0 or not out.strip():
        return []
    data = json.loads(out)
    nodes_out = []
    for name, n in sorted((data.get("nodes") or {}).items()):
        owners = n.get("owners") or []
        owner = owners[0] if owners else "general"
        nodes_out.append({
            "name": name,
            "state": str(n.get("state", "unknown")),
            "ownerGroup": owner,
            "gpuModel": str(n.get("gpu_model") or "GPU"),
            "ngpusUsed": int(n.get("ngpus_used", 0) or 0),
            "ngpusTotal": int(n.get("ngpus", 0) or 0),
            "ncpusUsed": int(n.get("ncpus_used", 0) or 0),
            "ncpusTotal": int(n.get("ncpus", 0) or 0),
            "memUsedBytes": int(n.get("mem_used", 0) or 0),
            "memTotalBytes": int(n.get("mem", 0) or 0),
            "cpuPerGpuBin": n.get("cpu_per_gpu_bin"),
            "memPerGpuBin": n.get("mem_per_gpu_bin"),
            "runningJobCount": len(n.get("jobs") or {}),
        })
    return nodes_out

def fetch_queues(faculty_group):
    rc, out, _ = run_cmd(["/opt/pbs/bin/qstat", "-Q", "-f", "-F", "json"], timeout=8)
    if rc != 0 or not out.strip():
        return []
    qdict = json.loads(out).get("Queue") or {}
    fac_prefix = faculty_group.lower() + "gpu"
    wanted = [f"{fac_prefix}2", f"{fac_prefix}12", "generalgpu2", "generalgpu12", "enggpu2", "csegpu2"]
    seen = set()
    res = []
    for qname in wanted:
        if qname in seen or qname not in qdict:
            continue
        seen.add(qname)
        q = qdict[qname]
        sc = str(q.get("state_count", ""))
        counts = {m.group(1): int(m.group(2)) for m in re.finditer(r"(\w+):(\d+)", sc)}
        rassigned = q.get("resources_assigned") or {}
        res.append({
            "name": qname,
            "priority": int(q.get("Priority", 0) or 0),
            "running": counts.get("Running", 0) + counts.get("Begun", 0),
            "queued": counts.get("Queued", 0),
            "held": counts.get("Held", 0) + counts.get("Waiting", 0),
            "total": int(q.get("total_jobs", 0) or 0),
            "assignedNodes": int(rassigned.get("nodect", 0) or 0),
            "isUserFacultyQueue": qname.startswith(fac_prefix),
        })
    return res

def fetch_quotas():
    rc, out, _ = run_cmd(["df", "-Pk", HOME, SCRATCH], timeout=5)
    quotas = []
    if rc == 0:
        for line in out.splitlines()[1:]:
            parts = line.split()
            if len(parts) >= 6:
                total_b = int(parts[1]) * 1024
                used_b = int(parts[2]) * 1024
                mnt = parts[5]
                label = "Home 主目录 (15G 上限)" if mnt.startswith("/home") else "Scratch 工作区 (128G 上限)"
                quotas.append({
                    "label": label,
                    "mountPath": mnt,
                    "usedBytes": used_b,
                    "totalBytes": total_b,
                })
    quotas.sort(key=lambda x: 0 if "scratch" in x["mountPath"] else 1)
    return quotas

def discover_logs(workdirs):
    cand_dirs = set()
    for wd in workdirs:
        if wd and os.path.isdir(wd):
            cand_dirs.add(wd)
    for d in glob.glob(f"{SCRATCH}/*/logs"):
        if os.path.isdir(d):
            cand_dirs.add(d)
    files = []
    seen_paths = set()
    for d in cand_dirs:
        proj = os.path.basename(os.path.dirname(d)) if d.endswith("/logs") else os.path.basename(d)
        for pat in ("*.live.log", "*.log", "*.o[0-9]*"):
            for fp in glob.glob(os.path.join(d, pat)):
                if fp in seen_paths or not os.path.isfile(fp):
                    continue
                seen_paths.add(fp)
                try:
                    st = os.stat(fp)
                    files.append({
                        "name": os.path.basename(fp),
                        "path": fp,
                        "projectName": proj,
                        "sizeBytes": st.st_size,
                        "modifiedEpoch": st.st_mtime,
                    })
                except Exception:
                    pass
    files.sort(key=lambda x: x["modifiedEpoch"], reverse=True)
    return files[:20]

def detect_faculty_group():
    try:
        for gid in os.getgroups():
            if 40000 < gid < 40400:
                return grp.getgrgid(gid).gr_name
    except Exception:
        pass
    return "GENERAL"

def main():
    fac_group = detect_faculty_group()
    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as ex:
        f_active = ex.submit(fetch_active_jobs)
        f_fin = ex.submit(fetch_recent_finished)
        f_gpu = ex.submit(fetch_pstat_gpu)
        f_q = ex.submit(fetch_queues, fac_group)
        f_df = ex.submit(fetch_quotas)

        pbs_ver, active_jobs = f_active.result()
        fin_jobs = f_fin.result()
        gpu_nodes = f_gpu.result()
        queues = f_q.result()
        quotas = f_df.result()

    workdirs = [j.get("workdir") for j in (active_jobs + fin_jobs) if j.get("workdir")]
    logs = discover_logs(workdirs)

    payload = {
        "serverTimestamp": int(time.time()),
        "username": USER,
        "primaryGroup": fac_group,
        "pbsVersion": pbs_ver,
        "activeJobs": active_jobs,
        "recentFinishedJobs": fin_jobs,
        "gpuNodes": gpu_nodes,
        "queues": queues,
        "quotas": quotas,
        "recentLogs": logs,
    }
    sys.stdout.write(json.dumps(payload, ensure_ascii=False))

if __name__ == "__main__":
    main()
"""#

    func fetchClusterSnapshot(hostAlias: String, useControlMaster: Bool) async throws -> ClusterSnapshot {
        let sshArgs = buildSSHArgs(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            remoteCommand: "/usr/bin/python3.12 -"
        )
        let (code, stdout, stderr) = try await Self.runProcess(
            executable: "/usr/bin/ssh",
            arguments: sshArgs,
            stdinString: Self.remotePythonCollector,
            timeoutSeconds: 15
        )
        guard code == 0 else {
            throw CollectorError.sshFailed(code: code, stderr: stderr)
        }

        guard let data = stdout.data(using: .utf8), !data.isEmpty else {
            throw CollectorError.invalidJSON(detail: String(localized: "返回内容为空"))
        }

        struct RawPayload: Decodable {
            var serverTimestamp: Int
            var username: String
            var primaryGroup: String
            var pbsVersion: String
            var activeJobs: [PBSJobItem]
            var recentFinishedJobs: [PBSJobItem]
            var gpuNodes: [GPUNodeItem]
            var queues: [QueueSummary]
            var quotas: [StorageQuota]
            var recentLogs: [LogFileEntry]
        }

        do {
            let decoded = try JSONDecoder().decode(RawPayload.self, from: data)
            return ClusterSnapshot(
                fetchedAt: Date(),
                serverTimestamp: decoded.serverTimestamp,
                username: decoded.username,
                primaryGroup: decoded.primaryGroup,
                pbsVersion: decoded.pbsVersion,
                activeJobs: decoded.activeJobs,
                recentFinishedJobs: decoded.recentFinishedJobs,
                gpuNodes: decoded.gpuNodes,
                queues: decoded.queues,
                quotas: decoded.quotas,
                recentLogs: decoded.recentLogs
            )
        } catch {
            throw CollectorError.invalidJSON(detail: error.localizedDescription)
        }
    }

    func fetchLogTail(hostAlias: String, useControlMaster: Bool, remotePath: String, lineCount: Int = 80) async throws -> String {
        let encodedPathData = try JSONEncoder().encode(remotePath)
        let jsonPathLiteral = String(data: encodedPathData, encoding: .utf8) ?? "\"\""
        let pyScript = """
import json, os, subprocess, sys
p = json.loads(\(jsonPathLiteral)) if False else \(jsonPathLiteral)
if not os.path.isfile(p):
    sys.stdout.write(f"[日志文件尚未生成或不存在]\\n{p}\\n")
else:
    r = subprocess.run(["tail", "-n", "\(max(lineCount, 10))", p], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    sys.stdout.write(r.stdout)
"""
        let sshArgs = buildSSHArgs(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            remoteCommand: "/usr/bin/python3.12 -"
        )
        let (code, stdout, stderr) = try await Self.runProcess(
            executable: "/usr/bin/ssh",
            arguments: sshArgs,
            stdinString: pyScript,
            timeoutSeconds: 10
        )
        guard code == 0 else {
            throw CollectorError.sshFailed(code: code, stderr: stderr)
        }
        return stdout.isEmpty ? String(localized: "(日志当前为空)") : stdout
    }

    private func buildSSHArgs(hostAlias: String, useControlMaster: Bool, remoteCommand: String) -> [String] {
        var args = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=7",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2"
        ]
        if useControlMaster {
            args += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPersist=180",
                "-o", "ControlPath=/tmp/katanabar-cm-%r@%h:%p"
            ]
        }
        args += [hostAlias, remoteCommand]
        return args
    }

    /// Non-blocking subprocess execution that reads stdout & stderr concurrently to prevent >64KB pipe deadlocks
    /// and enforces a strict wall-clock timeout.
    private static func runProcess(
        executable: String,
        arguments: [String],
        stdinString: String?,
        timeoutSeconds: Double
    ) async throws -> (Int32, String, String) {
        try await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments

            var env = ProcessInfo.processInfo.environment
            if env["HOME"] == nil {
                env["HOME"] = NSHomeDirectory()
            }
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let inPipe: Pipe?
            if stdinString != nil {
                let p = Pipe()
                proc.standardInput = p
                inPipe = p
            } else {
                inPipe = nil
            }

            try proc.run()

            if let input = stdinString, let inHandle = inPipe?.fileHandleForWriting {
                if let d = input.data(using: .utf8) {
                    try? inHandle.write(contentsOf: d)
                }
                try? inHandle.close()
            }

            final class TimeoutFlag: @unchecked Sendable {
                var didTimeout = false
            }
            let flag = TimeoutFlag()

            let watchdog = DispatchWorkItem {
                if proc.isRunning {
                    flag.didTimeout = true
                    proc.terminate()
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)

            async let outData = Task.detached {
                outPipe.fileHandleForReading.readDataToEndOfFile()
            }.value
            async let errData = Task.detached {
                errPipe.fileHandleForReading.readDataToEndOfFile()
            }.value

            let (stdoutBytes, stderrBytes) = await (outData, errData)
            proc.waitUntilExit()
            watchdog.cancel()

            if flag.didTimeout {
                throw CollectorError.timeout
            }

            let outStr = String(data: stdoutBytes, encoding: .utf8) ?? ""
            let errStr = String(data: stderrBytes, encoding: .utf8) ?? ""
            return (proc.terminationStatus, outStr, errStr)
        }.value
    }
}
