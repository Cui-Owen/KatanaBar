---
name: unsw-katana-hpc
description: >-
  Operational guide, queue optimization rules, fairshare conservation, quota
  guardrails, and offline deployment templates for UNSW Katana HPC (OpenPBS
  23.06 + KDM data mover). Use whenever planning, uploading data, setting up
  Python/CUDA environments, writing PBS job scripts, selecting GPUs, sizing
  walltime/CPU requests, chaining array jobs, or debugging runs on UNSW Katana
  (`katana` / `kdm` / `/srv/scratch`).
---

# UNSW Katana HPC Scheduling & Engineering Guide

This skill documents verified operational practices for the UNSW Katana cluster (OpenPBS 23.06), covering node separation, storage quotas, fairshare conservation, backfill scheduling, lossless checkpoint-resume chaining, and air-gapped compute node pitfalls. Follow these rules whenever planning Katana workloads, initializing environments, or submitting PBS jobs. Complete scripts and code snippets are in [references/pbs_templates.md](references/pbs_templates.md).

---

## 0. Five Core Scheduling Principles (Fast Turnaround + Low Fairshare Burn)

Katana shared queues do not charge dollars per GPU-hour, but dynamically adjust job priority via decaying recent usage (`resources_used.fs_usage = actual_walltime_minutes * requested_ncpus`, **independent of GPU tier**). Apply these five rules when planning jobs:

1. **Prefer fast GPUs (`H200`) to cut both walltime and fairshare burn together**:
   - The `12h` general pool has **28 `H200` (141 GB HBM3e)** GPUs (and the `<= 2h` shared cluster-wide pool has **76**). `H200` delivers ~5.5x memory bandwidth and ~2.7x compute over `L40S` (12 in general pool) while incurring the exact same `fs_usage` per minute.
   - When hardware homogeneity is needed, pin `gpu_model=H200` and **lift small-VRAM bottlenecks** (disable `gradient_checkpointing` to save ~33% backward recompute, scale `micro_batch_size` with equivalent effective token-normalized gradients, and length-bucket batches) to cut runtime and fairshare burn to ~1/4 of slower GPUs.
2. **Check `estimated.start_time` to choose between `12h` direct runs and `<= 2h` checkpoint relays**:
   - If the `12h` general pool has headroom and a stage finishes in one pass, use `walltime=12:00:00` and chain downstream stages directly with `depend=afterok:$J_S1` (avoid appending unnecessary `afterany` legs after a guaranteed single-pass `12h` run, as PBS will still queue the trivial skip leg).
   - If the `12h` pool is congested (`estimated.start_time` delayed by several hours), split 3-6h training runs into **2-3 legs of `walltime=02:00:00`** so they route into `<school>gpu2`, accessing the **76 `H200`** GPUs in the `<= 2h` shared pool (paired with `--max-wall-sec`, exit code `75`, and atomic double-buffered checkpoints).
3. **Keep short-job `walltime` tight to leverage backfill (`backfill_depth = 50`)**:
   - While top-of-queue jobs wait for nodes/GPUs to accumulate, the scheduler scans up to 50 jobs behind them and immediately backfills shorter jobs that fit into reservation gaps, regardless of fairshare rank.
   - For benchmarks, feature extraction, probes, or sharded evaluation, **never pad `walltime` blindly to `02:00:00`**; set `measured_runtime * 1.5-1.8` (e.g., `00:45:00` for a 25-minute run) to maximize backfill probability.
4. **Right-size GPU jobs to `ncpus=4:mem=32gb` to halve fairshare burn and fit partially occupied nodes**:
   - Pre-encoded GPU training/inference workloads typically use `< 1` CPU core and `< 20 GB` host RAM. Default to `ncpus=4:mem=32gb` (only raise to `6-8` CPUs for heavy online audio/image decoding): this **cuts `fs_usage` per minute in half** compared to 8 CPUs and lets jobs land on nodes that have free GPUs but fewer than 8 free CPU cores (also compatible with `A100` nodes capped at `6 CPUs + 62 GB` per GPU).
5. **Use the 16-GPU concurrency limit and 2,000-job queue cap properly (`Q` parallelism vs overnight `afterok`)**:
   - Per-user limits: up to **2,000** queued/held jobs (`max_array_size = 1000` per array) and **16 concurrent GPUs + 1,018 CPUs + 13.85 TB RAM** running simultaneously.
   - **Independent runs**: submit as `ngpus=1` job arrays directly in `Q` state (every job accumulates `+1` priority point per 30s of `eligible_time` immediately; avoid requesting `ngpus > 1` on a single node unless truly required, and avoid artificial `H` chaining that forfeits queue wait credit).
   - **Unattended/overnight downstream stages**: pre-chain with `depend=afterok` to remove idle gaps between stages (note: `H` state does not accrue `eligible_time`; never submit duplicate placeholder jobs).

### Local `KatanaBar` Integration (Avoid Redundant SSH Probes)

If `KatanaBar` is installed locally (check `katanabar` in `PATH`, or `/Applications/KatanaBar.app/Contents/MacOS/KatanaBar`), coordinate with it before and after job operations:

1. **Read cluster status before submitting (`< 50ms` from local snapshot; auto-refreshes over SSH when stale)**:
   ```bash
   katanabar --advisor
   ```
   A single call reports: (1) `$HOME` (15 GB) and `/srv/scratch/$USER` (128 GB) free quota; (2) active GPU usage (`/16`), `24h` `fs_usage`, and `14d` decayed fairshare tier (`LIGHT / MODERATE / HEAVY` — when `HEAVY`, tighten `walltime` for backfill and stay at `ncpus=4`); (3) actually allocatable GPUs in `<= 2h` and `12h` pools verified against `>= 4` free CPUs and `>= 31 GiB` free RAM per GPU, plus recommended `#PBS -l` headers; (4) optional local GPU workstation status if enabled, so small smoke tests can run locally without spending cluster fairshare. Pass `--live` to bypass the 90s cache or `--advisor-json` for machine-readable output. Fall back to direct `ssh katana` commands below if `KatanaBar` is not installed.
2. **Wake the menu bar immediately after `qsub` or `qdel`**:
   ```bash
   katanabar --refresh
   ```
   Triggers an immediate snapshot refresh to verify new jobs, parent array hold states (`H` vs `Q`), and `estimated.start_time`.

---

## 1. Node Role Separation & Data/Code Sync

1. **Strict separation across the three node classes**:
   - **`kdm` (`kdm.restech.unsw.edu.au`)**: Dedicated to large `rsync` transfers, `uv pip install`, and pre-downloading HuggingFace weights (has fast outbound internet access).
   - **`katana` (`katana.restech.unsw.edu.au`)**: Lightweight login operations only (`qsub`, `qstat`, `pstat`, tailing logs). Never run heavy I/O, large archive extraction, or model inference on login nodes.
   - **GPU compute nodes**: **Completely air-gapped (no outbound internet)**; they can only read cached files under `/srv/scratch/$USER` and `$HOME`.
2. **Local-to-cluster sync practices**:
   - Connect via UNSW VPN or campus `uniwide` Wi-Fi with passwordless SSH aliases `katana` and `kdm` in `~/.ssh/config`.
   - **Store compact features**: quantize preprocessed features to `int16`/`fp16` where appropriate and transfer with `rsync -az` to save transfer time and stay within the `128 GB` scratch quota.
   - **Direct relay from a LAN workstation without VPN**: to transfer large datasets (`> 10 GB`) from a local workstation that lacks UNSW VPN without filling laptop disk, open a reverse tunnel from your VPN-connected laptop (`ssh -R 2222:kdm.restech.unsw.edu.au:22 <workstation>`), then run `rsync -avz --partial -e 'ssh -p 2222' <src> <zID>@localhost:<dst>` on the workstation.
   - **Prevent stale code overwrites**: whenever you hotfix training or PBS scripts on your laptop or `kdm`, sync those edits back to any secondary workstation and verify `sha256sum` before future data syncs.

---

## 2. Storage Quota Guardrails & Directory Layout

Katana enforces hard personal quotas (hitting the cap immediately aborts training or corrupts checkpoints):
- **`$HOME` (`/home/<zID>`) hard cap: `15 GB`**
- **`/srv/scratch/$USER` default hard cap: `128 GB`** (shared across all your projects, with inactivity auto-purge — pull important artifacts back to local/permanent storage promptly)

**Checklist before creating projects or submitting jobs**:
1. Check remaining space via `katanabar --advisor` (or `ssh katana 'df -h "$HOME" "/srv/scratch/$USER"'`) and clean up obsolete caches before uploading large assets. **Always run `qstat -u $USER` before deleting any `/srv/scratch` directory to confirm no running or queued job depends on it.**
2. Isolate virtual environments and caches by lifecycle:
   - Keep project-specific assets inside `/srv/scratch/$USER/<project>/`; **place shared `.venv` environments and `hf_cache` reused across multiple projects in dedicated shared directories (e.g., `/srv/scratch/$USER/venvs/`, `/srv/scratch/$USER/hf_cache/`) — never reference a `.venv` or cache inside another temporary project folder**, so cleaning up an old project cannot break active jobs.
   - Redirect all framework caches out of `$HOME`:
     - `WORK_ROOT="/srv/scratch/${USER}/<project>"`
     - `HF_HOME="${WORK_ROOT}/hf_cache"`, `TORCH_HOME="${WORK_ROOT}/.cache/torch"`, `XDG_CACHE_HOME="${WORK_ROOT}/.cache"`
     - `UV_CACHE_DIR="${WORK_ROOT}/.uv_cache"`, `UV_PYTHON_INSTALL_DIR="${WORK_ROOT}/.uv_python"`
   - Immediately run `rm -rf "${UV_CACHE_DIR}"` after `uv pip install` on `kdm` (reclaims ~4-5 GB of wheel cache).
3. **Keep Triton cache on compute-node local disk**: set `TRITON_CACHE_DIR="${TMPDIR:-/tmp}/${USER}_triton"` to avoid NFS lock contention across concurrent array subjobs.
4. **Keep PBS logs out of `$HOME`**: OpenPBS `#PBS -o` **does not expand `$USER`**. Use `#PBS -j oe`, `cd /srv/scratch/$USER/<project>/logs` before running `qsub ../code/...pbs`, and mirror stdout/stderr in-script via `exec > >(tee -a "${WORK_ROOT}/logs/${PBS_JOBNAME}_idx${ARR_IDX}.live.log") 2>&1`.

---

## 3. Queue Routing, GPU Selection, Fairshare & Start-Time Checks

### 1. Automatic Faculty Routing & `walltime <= 12:00:00` Boundary
- **Do not hardcode `-q`**: OpenPBS automatically routes jobs to your faculty queue based on `walltime` (e.g., `<school>gpu2` for `<= 02:00:00`, accessing the cluster-wide `gpu-all` pool of ~177 GPUs; `<school>gpu12` for `2h < walltime <= 12:00:00`, accessing the `gpu-general` pool of ~68 GPUs), applying your faculty's fairshare weight rather than competing in `generalgpu*`.
- **Avoid empty `> 12:00:00` queues**: `qstat -Q` may list `<school>gpu48` or `<school>gpu100`, but if your school/group has not purchased dedicated GPU nodes bound to those queues, any GPU job with `walltime > 12:00:00` routed there will stay queued indefinitely. Verify dedicated school GPU ownership first; otherwise keep `walltime <= 12:00:00`.

### 2. GPU Pool Sizes & Resource Templates
- **Pool sizes**: `H200` (141 GB) — **28** in `12h` general / **76** in `<= 2h` shared; `A100` — **16** general (some nodes cap at `6 CPUs + 62 GB` per GPU); `L40S` (48 GB) — **12** general; `V100` (32 GB, SM 7.0, **no native `bfloat16`** — exclude for modern LLM workloads) — **12** general.
- **Pattern A (homogeneous hardware for controlled ablations — default)**:
  ```pbs
  #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=H200
  ```
  *Note: increase to `ncpus=8:mem=64gb` only for heavy CPU-side data decoding or large host-RAM buffering.*
- **Pattern B (flexible GPU model for non-homogeneous workloads)**: internal node attributes like `mem_per_gpu_gte_62` are rejected by `qsub -l select=` (`Resource invalid`). Instead, check `katanabar --advisor` or `pstat -g` and explicitly request an available modern model (`H200`, `A100`, `L40S`, or `RP6000`, excluding `V100`):
  ```pbs
  #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=L40S
  ```

### 3. Priority Formula, Fairshare Hygiene & Start-Time Estimation
- **Scheduler priority formula** (paired with `backfill_depth = 50` and `opt_backfill_fuzzy = medium`):
  `Score = 5000 * fairshare_factor + 16 * ncpus + 2 * mem(GB) + eligible_time(s) / 30`
- **Fairshare (`fs_usage`) rules**:
  1. **Charged strictly on actual runtime**: `Q` (queued), `H` (held), and deleted-before-start jobs incur `fs_usage = 0`. Jobs that exit early are billed only for actual minutes run. Historical usage decays exponentially with a rolling half-life.
  2. **Avoid cancelling long-queued jobs unnecessarily**: a job waiting in `Q` accumulates `+120` priority points per hour; do not `qdel` and resubmit for minor non-fatal tweaks, or its `eligible_time` resets to zero.
  3. **Audit resource usage after pilot runs**: run `ssh katana 'qstat -fx <JobID> | grep -E "fs_usage|cpupercent|GPU_duration|mem ="'` to verify actual CPU/RAM utilization and trim oversized requests.
- **Inspect pessimistic estimated start time and target vnode** (in OpenPBS 23.06, `-f` cannot be combined with `-u`; pass a specific JobID; estimates are generated for `Q` jobs assuming preceding jobs run full walltime, so jobs often start earlier):
  ```bash
  ssh katana 'qstat -f "<JobID>[]" | grep -E "Job Id:|Job_Name|job_state|eligible_time|comment|estimated\."'
  ssh katana 'qstat -Q | grep -E "Queue|---|gpu"'
  ssh katana 'pstat -g H200'
  ```

---

## 4. Air-Gapped Compute Nodes & Python / CUDA / Hopper Pitfalls

1. **Pin PyTorch to `cu128`**: Katana GPU drivers currently support up to CUDA 12.8; always install with `--index-url https://download.pytorch.org/whl/cu128` so PyPI does not pull incompatible `cu13` wheels.
2. **Offline HuggingFace path resolution (`HF_HUB_OFFLINE=1`)**: always export `HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1` in PBS scripts, and resolve repo IDs to local physical `snapshots/<hash>` directories via `snapshot_download(repo_id, local_files_only=True)` before calling `from_pretrained` (prevents `transformers` from crashing on unguarded `model_info()` network calls).
3. **Pre-submission offline check & single-shard smoke test**:
   - Before `qsub`, run a quick offline tokenizer/model load and checkpoint read/write check on `kdm` with `HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1`.
   - For new scripts, core logic edits (custom hooks, evaluation, or data loaders), or first-time array launches, run 1 tiny end-to-end smoke shard (a few train steps -> a few eval items -> write output, locally or on a short single-GPU job) to measure real throughput, peak VRAM, and host RAM (sizing `mem` and GPU choice from measurements rather than blindly guessing `32gb`). Skip repeated smoke tests when only sweeping hyperparameters on a verified script.
4. **Upfront path validation & stage-level atomic saving**: for multi-stage runs over 30 minutes (e.g., multiple sequential arms or train + judge evaluation), resolve all required local model/dataset paths at script startup (failing in seconds with `fs_usage = 0` if anything is missing), save each completed arm/shard atomically, and skip already completed stages on rerun.
5. **Hopper (`H200`) + `torch 2.11+cu128` + `transformers 4.57+` SDPA packed-mask NaN bug**:
   - **Observed failure**: on `H200` (SM90) with large `micro_batch_size` and gradient checkpointing disabled, passing a 2D `attention_mask` — or even `attention_mask=None` with `use_cache=False` — causes `transformers 4.57.3`'s `_preprocess_mask_arguments` to call `find_packed_sequence_indices(position_ids)` (which never returns `None`), forcing `allow_is_causal_skip = False` under `torch >= 2.6` and materializing a 4D boolean mask `[B, 1, L, L]`. This disables native FlashAttention, expands KV heads via `repeat_kv` (spiking VRAM to 65-127 GiB), and falls back to a masked Hopper kernel that can produce **finite forward loss with `grad_norm = NaN`** across block boundaries.
   - **Fix**: for right-padded single-sequence causal LM training (e.g., `Qwen2Model` / `LlamaModel`) with pad labels set to `-100`, pass pre-mapped **`attention_mask={"full_attention": None}`** (bypassing `create_causal_mask`), call `torch.backends.cuda.enable_cudnn_sdp(False)` at init, wrap the forward pass in `with torch.nn.attention.sdpa_kernel(SDPBackend.FLASH_ATTENTION):` to enforce native FlashAttention (`is_causal=True, enable_gqa=True`), and assert `math.isfinite(loss) and math.isfinite(grad_norm)` before `optimizer.step()` to fail fast and protect checkpoints.

---

## 5. OpenPBS 23.06 Array Dependency Chains, `2h` Relay Checkpoints & Hold Verification

1. **Four guardrails for lossless `2h` multi-leg checkpoint relays**:
   - **Guardrail A (in-process walltime budget `--max-wall-sec` + exit code `75`)**: never let OpenPBS SIGKILL a job at walltime. Record start time at script entry; for `walltime=02:00:00`, set `--max-wall-sec` to `6480-6660` (108-111 min, leaving 9-12 min for init, eval, and checkpoint flush). On reaching the limit, finish the current step, atomically save `latest`, and call `sys.exit(75)`. Exit code `75` allows the next `depend=afterany` leg to run while blocking downstream `depend=afterok:<final_leg>` stages until true convergence exits `0`.
   - **Guardrail B (double-buffered atomic directory swap `.tmp -> .old -> latest`)**: never `rmtree(latest)` before writing the new checkpoint. Write to `.tmp_latest`, rename `latest -> .old_latest`, rename `.tmp_latest -> latest`, then delete `.old_latest`; `--resume-auto` falls back to `.old_latest` if `latest` is missing.
   - **Guardrail C (write convergence flag only at terminal state + trailing `test -f` + defer inline eval)**: never write a `converged/` marker during intermediate epochs; end the PBS script with `test -f ".../converged/..."`. If a script runs training followed by evaluation, guard the eval phase with `if [ "${SECONDS}" -ge 5400 ]; then exit 75; fi` so evaluation runs cleanly in the next leg.
   - **Guardrail D (distinct per-leg job names for queue/log clarity)**: suffix each leg with `-N <job>_p1`, `_p2`, `_p3` (keeping any `-J` array range identical across legs):
     ```bash
     cd /srv/scratch/$USER/<project>/logs
     S1_P1=$(qsub -N exp_s1_p1 ../code/pbs/01_stage1_2h.pbs)
     S1_P2=$(qsub -N exp_s1_p2 -W depend=afterany:${S1_P1} ../code/pbs/01_stage1_2h.pbs)
     S1_P3=$(qsub -N exp_s1_p3 -W depend=afterany:${S1_P2} ../code/pbs/01_stage1_2h.pbs)
     S2_P1=$(qsub -N exp_s2_p1 -W depend=afterok:${S1_P3} ../code/pbs/02_stage2_2h.pbs)
     ```
2. **Verify array dependency holds (`H` vs `Q` display quirk)**:
   - `qstat -t -u $USER` expands subjobs and displays dependency-held array subjobs as `Q`. To confirm a dependency hold is active, run `qstat -u $USER` **without `-t`** or `qstat -f "<JobID>[]"` and verify the parent array shows `H` with `Hold_Types = s` (`u` = user hold, `o` = admin/other hold).
