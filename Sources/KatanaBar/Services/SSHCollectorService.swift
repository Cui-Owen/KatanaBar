import Foundation

enum CollectorError: LocalizedError, Sendable {
    case sshFailed(code: Int32, stderr: String)
    case timeout
    case invalidJSON(detail: String)

    var isAuthenticationFailure: Bool {
        guard case .sshFailed(_, let stderr) = self else { return false }
        return stderr.localizedCaseInsensitiveContains("Permission denied")
            || stderr.localizedCaseInsensitiveContains("Host key verification failed")
            || stderr.localizedCaseInsensitiveContains("Authentication failed")
    }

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

    static func formatDecodingError(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }
        func renderPath(_ keys: [CodingKey]) -> String {
            guard !keys.isEmpty else { return "<root>" }
            var out = ""
            for key in keys {
                if let idx = key.intValue {
                    out += "[\(idx)]"
                } else {
                    out += out.isEmpty ? key.stringValue : ".\(key.stringValue)"
                }
            }
            return out
        }
        switch decodingError {
        case .typeMismatch(let type, let ctx):
            let path = renderPath(ctx.codingPath)
            let typeName = String(describing: type)
            return String(localized: "\(path) 类型不匹配（期望 \(typeName)）")
        case .valueNotFound(let type, let ctx):
            let path = renderPath(ctx.codingPath)
            let typeName = String(describing: type)
            return String(localized: "\(path) 字段值为空（期望 \(typeName)）")
        case .keyNotFound(let key, let ctx):
            let path = renderPath(ctx.codingPath + [key])
            return String(localized: "\(path) 缺少必填字段")
        case .dataCorrupted(let ctx):
            let prefix = ctx.codingPath.isEmpty ? "" : "\(renderPath(ctx.codingPath)): "
            return "\(prefix)\(ctx.debugDescription)"
        @unknown default:
            return error.localizedDescription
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

def opt_str(v):
    if v is None:
        return None
    s = str(v)
    return s if s != "" else None

def opt_int(v):
    if v is None or isinstance(v, bool):
        return None
    try:
        return int(v)
    except Exception:
        try:
            return int(float(v))
        except Exception:
            return None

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
    s = str(raw_id).strip()
    if "@" in s:
        s = s.split("@", 1)[0]
    if ".kman" in s:
        s = s.split(".kman", 1)[0]
    elif "." in s:
        s = s.split(".", 1)[0]
    return s

def extract_vnode_name(vnode_str):
    s = opt_str(vnode_str)
    if not s:
        return None
    m = re.search(r"\(?([a-zA-Z0-9_-]+):", s)
    if m:
        return m.group(1)
    return s.strip("()") or None

def parse_hms_sec(s):
    raw = opt_str(s)
    if not raw:
        return -1
    parts = raw.strip().split(":")
    try:
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + int(parts[2])
        if len(parts) == 2:
            return int(parts[0]) * 3600 + int(parts[1]) * 60
    except Exception:
        pass
    return -1

def parse_depend_clauses(dep_str):
    upstream = []
    downstream = []
    dep_s = opt_str(dep_str)
    if not dep_s:
        return upstream, downstream
    before_map = {
        "beforeany": "afterany",
        "beforeok": "afterok",
        "beforenotok": "afternotok",
        "before": "after",
    }
    for clause in dep_s.split(","):
        parts = clause.strip().split(":")
        if len(parts) < 2:
            continue
        rel = parts[0].strip()
        if rel in ("afterany", "afterok", "afternotok", "after"):
            for target in parts[1:]:
                tid = short_job_id(target)
                if tid:
                    upstream.append({"relation": rel, "targetJobId": tid})
        elif rel in before_map:
            mapped = before_map[rel]
            for target in parts[1:]:
                tid = short_job_id(target)
                if tid:
                    downstream.append({"relation": mapped, "childJobId": tid})
    return upstream, downstream

def parse_array_counts(s):
    res = {"Queued": 0, "Running": 0, "Exiting": 0, "Expired": 0}
    raw = opt_str(s)
    if not raw:
        return res
    for m in re.finditer(r"(Queued|Running|Exiting|Expired):(\d+)", raw):
        res[m.group(1)] = int(m.group(2))
    return res

def count_indices_spec(spec):
    spec_s = opt_str(spec)
    if not spec_s or spec_s.strip() == "-":
        return 0
    spec_s = spec_s.split("%", 1)[0]
    total = 0
    for part in spec_s.split(","):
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
    ngpus = opt_int(rlist.get("ngpus")) or 0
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
    raw = opt_str(rused.get("GPU_smUtilization_average_per_node_gpu"))
    if not raw:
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
                "walltimeUsed": opt_str(rused.get("walltime")),
                "fsUsage": opt_int(rused.get("fs_usage")),
                "startTimeEpoch": parse_pbs_epoch(info.get("stime")),
                "exitStatus": opt_int(info.get("Exit_status")),
                "comment": opt_str(info.get("comment")),
                "_maxGpuMem": opt_str(rused.get("GPU_maxGpuMemoryUsed")),
                "_avgGpuUtil": parse_avg_gpu_util(rused),
                "_cpuPct": opt_int(rused.get("cpupercent")),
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
        arr_spec = opt_str(info.get("array_indices_submitted"))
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

        wall_used = opt_str(rused.get("walltime"))
        if not wall_used and subs:
            r_walls = [s["walltimeUsed"] for s in subs if s.get("state") == "R" and s.get("walltimeUsed")]
            if r_walls:
                wall_used = max(r_walls, key=parse_hms_sec)
            else:
                w_cands = [s["walltimeUsed"] for s in subs if s.get("walltimeUsed")]
                if w_cands:
                    wall_used = max(w_cands, key=parse_hms_sec)

        parent_exit = opt_int(info.get("Exit_status"))
        exit_status = parent_exit
        if subs:
            exits = [s["exitStatus"] for s in subs if s.get("exitStatus") is not None]
            if exits:
                hard_errors = [e for e in exits if e not in (0, 75)]
                if hard_errors:
                    exit_status = hard_errors[0]
                elif 75 in exits:
                    exit_status = 75
                elif len(exits) == len(subs) or parent_exit in (None, 0):
                    exit_status = 0

        max_gpu_mem = opt_str(rused.get("GPU_maxGpuMemoryUsed"))
        if not max_gpu_mem and subs:
            gm = [s["_maxGpuMem"] for s in subs if s.get("_maxGpuMem")]
            if gm:
                max_gpu_mem = gm[-1]

        avg_gpu_util = parse_avg_gpu_util(rused)
        if not avg_gpu_util and subs:
            gu = [s["_avgGpuUtil"] for s in subs if s.get("_avgGpuUtil")]
            if gu:
                avg_gpu_util = gu[-1]

        cpu_pct = opt_int(rused.get("cpupercent"))
        if cpu_pct is None and subs:
            cp = [s["_cpuPct"] for s in subs if s.get("_cpuPct") is not None]
            if cp:
                cpu_pct = max(cp)

        fs_usage = opt_int(rused.get("fs_usage"))
        if subs:
            sub_fs = [s["fsUsage"] for s in subs if s.get("fsUsage") is not None]
            if sub_fs:
                fs_usage = sum(sub_fs)

        start_ep = parse_pbs_epoch(info.get("stime"))
        if start_ep is None and subs:
            st_cands = [s["startTimeEpoch"] for s in subs if s.get("startTimeEpoch")]
            if st_cands:
                start_ep = min(st_cands)

        fin_ep = parse_pbs_epoch(info.get("obittime"))
        if fin_ep is None and info.get("history_timestamp") is not None:
            try:
                fin_ep = float(info["history_timestamp"])
            except Exception:
                fin_ep = None
        if fin_ep is None:
            fin_ep = parse_pbs_epoch(info.get("mtime"))

        clean_subs = [
            {k: v for k, v in s.items() if not k.startswith("_")}
            for s in subs
        ]

        out_path = opt_str(info.get("Output_Path"))
        if out_path and ":" in out_path:
            out_path = out_path.split(":", 1)[1] or None

        up_edges, down_edges = parse_depend_clauses(info.get("depend"))

        items.append({
            "id": sid,
            "fullId": str(full_key),
            "jobName": str(info.get("Job_Name", sid)),
            "queue": str(info.get("queue", "")),
            "rawState": str(info.get("job_state", "Q")),
            "holdTypes": str(info.get("Hold_Types", "n")),
            "isArray": is_arr,
            "arrayIndicesSubmitted": arr_spec,
            "arrayIndicesRemaining": opt_str(info.get("array_indices_remaining")),
            "arrayQueuedCount": acounts["Queued"],
            "arrayRunningCount": acounts["Running"],
            "arrayExitingCount": acounts["Exiting"],
            "arrayExpiredCount": acounts["Expired"],
            "totalArrayTaskCount": max(total_arr, 1),
            "ncpus": opt_int(rlist.get("ncpus")) or 1,
            "ngpus": opt_int(rlist.get("ngpus")) or 0,
            "memRequested": str(rlist.get("mem", "-")),
            "gpuModelRequested": parse_gpu_model_req(rlist),
            "walltimeRequested": str(rlist.get("walltime", "00:00:00")),
            "walltimeUsed": wall_used,
            "createdTimeEpoch": parse_pbs_epoch(info.get("ctime")),
            "startTimeEpoch": start_ep,
            "finishedTimeEpoch": fin_ep,
            "eligibleTime": opt_str(info.get("eligible_time")),
            "estimatedStartEpoch": parse_pbs_epoch(est.get("start_time")),
            "estimatedStartRaw": opt_str(est.get("start_time")),
            "estimatedNode": extract_vnode_name(est.get("exec_vnode")),
            "execNode": exec_node,
            "comment": opt_str(info.get("comment")),
            "dependRaw": opt_str(info.get("depend")),
            "upstreamDependencies": up_edges,
            "_downstreamEdges": down_edges,
            "workdir": opt_str(vlist.get("PBS_O_WORKDIR")),
            "outputPath": out_path,
            "exitStatus": exit_status,
            "fsUsage": fs_usage,
            "cpuPercent": cpu_pct,
            "maxGpuMemoryUsed": max_gpu_mem,
            "avgGpuUtilization": avg_gpu_util,
            "subjobs": clean_subs,
        })

    # Reconcile reverse before* edges (when PBS clears after* on an unlocked child while parent is still E/R)
    by_id = {it["id"]: it for it in items}
    by_num = {it["id"].replace("[]", ""): it for it in items}
    for it in items:
        for d in it.pop("_downstreamEdges", []):
            child_id = d["childJobId"]
            child = by_id.get(child_id) or by_num.get(child_id.replace("[]", ""))
            if child is not None:
                existing_targets = {e["targetJobId"].replace("[]", "") for e in child["upstreamDependencies"]}
                if it["id"].replace("[]", "") not in existing_targets:
                    child["upstreamDependencies"].append({"relation": d["relation"], "targetJobId": it["id"]})

    return items

def numeric_id_key(jid):
    m = re.match(r"^(\d+)", str(jid))
    return int(m.group(1)) if m else 0

def fetch_active_jobs():
    rc, out, _ = run_cmd(["/opt/pbs/bin/qselect", "-u", USER])
    ids = [short_job_id(line) for line in out.splitlines() if line.strip()]
    if rc != 0:
        rc_fb, out_fb, _ = run_cmd(["/opt/pbs/bin/qstat", "-u", USER])
        ids = []
        for line in out_fb.splitlines():
            m = re.match(r"^(\d+(?:\[\])?)", line.strip())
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
    rc, out, _ = run_cmd(["/opt/pbs/bin/qselect", "-x", "-s", "FX", "-u", USER])
    finished_ids = [short_job_id(line) for line in out.splitlines() if line.strip()]
    if rc != 0:
        rc_fb, out_fb, _ = run_cmd(["/opt/pbs/bin/qstat", "-x", "-u", USER])
        finished_ids = []
        for line in out_fb.splitlines():
            parts = line.split()
            if len(parts) >= 10 and re.match(r"^\d+", parts[0]) and parts[-2] in ("F", "X"):
                finished_ids.append(short_job_id(parts[0]))
    finished_ids.sort(key=numeric_id_key)
    recent_ids = finished_ids[-80:]
    if not recent_ids:
        return []
    rc2, out2, _ = run_cmd(["/opt/pbs/bin/qstat", "-x", "-t", "-f", "-F", "json"] + recent_ids, timeout=12)
    if rc2 != 0 or not out2.strip():
        return []
    data = json.loads(out2)
    items = parse_jobs_bundle(data.get("Jobs") or {})
    items.sort(key=lambda x: (x.get("finishedTimeEpoch") or 0, numeric_id_key(x.get("id"))), reverse=True)
    return items

def fetch_pstat_gpu():
    rc, out, _ = run_cmd(["/usr/local/bin/pstat", "-g", "--json"], timeout=10)
    if rc != 0 or not out.strip():
        return []
    data = json.loads(out)
    nodes_out = []
    for name, n in sorted((data.get("nodes") or {}).items()):
        owners = n.get("owners") or []
        owner = str(owners[0]) if owners else "general"
        nodes_out.append({
            "name": str(name),
            "state": str(n.get("state", "unknown")),
            "ownerGroup": owner,
            "gpuModel": str(n.get("gpu_model") or "GPU"),
            "ngpusUsed": opt_int(n.get("ngpus_used")) or 0,
            "ngpusTotal": opt_int(n.get("ngpus")) or 0,
            "ncpusUsed": opt_int(n.get("ncpus_used")) or 0,
            "ncpusTotal": opt_int(n.get("ncpus")) or 0,
            "memUsedBytes": opt_int(n.get("mem_used")) or 0,
            "memTotalBytes": opt_int(n.get("mem")) or 0,
            "cpuPerGpuBin": opt_int(n.get("cpu_per_gpu_bin")),
            "memPerGpuBin": opt_int(n.get("mem_per_gpu_bin")),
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

def discover_logs(workdirs, active_job_names):
    cand_dirs = set()
    for wd in workdirs:
        if wd and os.path.isdir(wd):
            cand_dirs.add(wd)
    for d in glob.glob(f"{SCRATCH}/*/logs"):
        if os.path.isdir(d):
            cand_dirs.add(d)
    files = []
    seen_paths = set()
    active_prefixes = tuple(f"{n}_" for n in active_job_names if n) + tuple(f"{n}." for n in active_job_names if n)
    for d in cand_dirs:
        proj = os.path.basename(os.path.dirname(d)) if d.endswith("/logs") else os.path.basename(d)
        for pat in ("*.live.log", "*.log", "*.o[0-9]*", "*.e[0-9]*"):
            for fp in glob.glob(os.path.join(d, pat)):
                if fp in seen_paths or not os.path.isfile(fp):
                    continue
                seen_paths.add(fp)
                try:
                    st = os.stat(fp)
                    bname = os.path.basename(fp)
                    files.append({
                        "name": bname,
                        "path": fp,
                        "projectName": proj,
                        "sizeBytes": st.st_size,
                        "modifiedEpoch": st.st_mtime,
                        "_prio": 1 if (bname.startswith(active_prefixes) or bname.endswith(".live.log")) else 0,
                    })
                except Exception:
                    pass
    files.sort(key=lambda x: (x["_prio"], x["modifiedEpoch"]), reverse=True)
    chosen = files[:40]
    chosen.sort(key=lambda x: x["modifiedEpoch"], reverse=True)
    return [{k: v for k, v in f.items() if not k.startswith("_")} for f in chosen]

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
    active_names = [j.get("jobName") for j in active_jobs if j.get("jobName") and j.get("rawState") in ("R", "B", "E")]
    logs = discover_logs(workdirs, active_names)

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
        let (code, stdout, stderr) = try await SSHProcessRunner.runSSH(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            socketPrefix: "katanabar-cm",
            connectTimeout: 7,
            remoteCommand: "/usr/bin/python3.12 -",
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
            throw CollectorError.invalidJSON(detail: CollectorError.formatDecodingError(error))
        }
    }

    func fetchLogTail(hostAlias: String, useControlMaster: Bool, remotePath: String, lineCount: Int = 80) async throws -> String {
        let encodedPathData = try JSONEncoder().encode(remotePath)
        let jsonPathLiteral = String(data: encodedPathData, encoding: .utf8) ?? "\"\""
        let pyScript = """
import os, subprocess, sys
p = \(jsonPathLiteral)
if not os.path.isfile(p):
    sys.stdout.write(f"[日志文件尚未生成或不存在]\\n{p}\\n")
else:
    r = subprocess.run(["tail", "-n", "\(max(lineCount, 10))", p], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    sys.stdout.write(r.stdout)
"""
        let (code, stdout, stderr) = try await SSHProcessRunner.runSSH(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            socketPrefix: "katanabar-cm",
            connectTimeout: 7,
            remoteCommand: "/usr/bin/python3.12 -",
            stdinString: pyScript,
            timeoutSeconds: 10
        )
        guard code == 0 else {
            throw CollectorError.sshFailed(code: code, stderr: stderr)
        }
        return stdout.isEmpty ? String(localized: "(日志当前为空)") : stdout
    }
}
