# UNSW Katana Standard Templates (KDM Setup, Offline Resolution & PBS Scripts)

## 1. Python Helper for Offline HuggingFace Path Resolution

Add this helper at model load entry points so `transformers` / `huggingface_hub` never attempts metadata network calls on air-gapped compute nodes:

```python
from pathlib import Path


def resolve_hf_model_path(repo_or_path: str) -> str:
    """Resolve a cached HuggingFace repo_id to its local snapshots directory for air-gapped compute nodes."""
    if Path(repo_or_path).exists():
        return repo_or_path
    try:
        from huggingface_hub import snapshot_download

        return snapshot_download(repo_id=repo_or_path, local_files_only=True)
    except Exception:
        return repo_or_path
```

---

## 2. One-Time Scratch Environment & Offline Weight Setup on `kdm` (`00_setup_katana_scratch.sh`)

Run on the `kdm` node: `ssh kdm 'bash /srv/scratch/$USER/<project>/code/pbs/00_setup_katana_scratch.sh'`

```bash
#!/usr/bin/env bash
set -euo pipefail

export WORK_ROOT="/srv/scratch/${USER}/<project>"
export HF_HOME="${WORK_ROOT}/hf_cache"
export UV_CACHE_DIR="${WORK_ROOT}/.uv_cache"
export UV_PYTHON_INSTALL_DIR="${WORK_ROOT}/.uv_python"
export XDG_CACHE_HOME="${WORK_ROOT}/.cache"
export TORCH_HOME="${WORK_ROOT}/.cache/torch"
export PATH="${HOME}/.local/bin:${PATH}"

mkdir -p "${WORK_ROOT}"/{code,data,hf_cache,.cache,runs,evals,logs}

if ! command -v uv >/dev/null 2>&1; then
    curl -LsSf https://astral.sh/uv/install.sh | sh
fi

if [ ! -d "${WORK_ROOT}/.venv" ]; then
    uv venv --python 3.12 "${WORK_ROOT}/.venv"
fi

# Pin cu128 to match Katana GPU drivers (avoid default cu13 wheels from PyPI)
uv pip install --python "${WORK_ROOT}/.venv/bin/python" \
    --index-url https://download.pytorch.org/whl/cu128 \
    "torch==2.11.0+cu128" torchaudio

uv pip install --python "${WORK_ROOT}/.venv/bin/python" \
    --extra-index-url https://download.pytorch.org/whl/cu128 \
    --index-strategy unsafe-best-match \
    "torch==2.11.0+cu128" transformers accelerate peft safetensors pyarrow scikit-learn numpy

# Reclaim ~5 GB wheel cache immediately to protect the 128 GB scratch quota
rm -rf "${UV_CACHE_DIR}"

# Pre-cache weights on kdm and verify strict offline loading
"${WORK_ROOT}/.venv/bin/python" - <<'PY'
from huggingface_hub import snapshot_download
for repo in ["Qwen/Qwen2.5-7B-Instruct"]:
    print("Cached:", snapshot_download(repo_id=repo), flush=True)
PY

HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 "${WORK_ROOT}/.venv/bin/python" - <<'PY'
from huggingface_hub import snapshot_download
from transformers import AutoTokenizer
local_dir = snapshot_download("Qwen/Qwen2.5-7B-Instruct", local_files_only=True)
tok = AutoTokenizer.from_pretrained(local_dir, local_files_only=True)
print("Strict offline check OK, vocab_size =", len(tok))
PY

df -h "${HOME}" "/srv/scratch/${USER}"
```

---

## 3. Short Backfill-Friendly Array Template (Benchmarks, Feature Extraction, Sharded Eval)

Key properties: tight `walltime` (`measured * 1.5-1.8`, e.g., `00:45:00 <= 02:00:00`) to access both the `gpu-all` pool and `backfill_depth=50` gaps; `ncpus=4:mem=32gb` to halve fairshare burn and fit partially occupied nodes; explicit modern `gpu_model` chosen from `katanabar --advisor` or `pstat -g` (`L40S` / `A100` / `H200`, excluding `V100`).

Submit from the logs directory: `cd /srv/scratch/$USER/<project>/logs && qsub ../code/pbs/eval_array.pbs`

```pbs
#!/bin/bash
#PBS -N fast_eval_array
#PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=L40S
#PBS -l walltime=00:45:00
#PBS -J 0-7
#PBS -j oe

set -euo pipefail

export WORK_ROOT="/srv/scratch/${USER}/<project>"
export HF_HOME="${WORK_ROOT}/hf_cache"
export XDG_CACHE_HOME="${WORK_ROOT}/.cache"
export TORCH_HOME="${WORK_ROOT}/.cache/torch"
export TRITON_CACHE_DIR="${TMPDIR:-/tmp}/${USER}_triton"
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1
export PYTORCH_CUDA_ALLOC_CONF="expandable_segments:True"

mkdir -p "${WORK_ROOT}/logs" "${XDG_CACHE_HOME}" "${TRITON_CACHE_DIR}"
ARR_IDX="${PBS_ARRAY_INDEX:-0}"
exec > >(tee -a "${WORK_ROOT}/logs/${PBS_JOBNAME}_idx${ARR_IDX}.live.log") 2>&1

nvidia-smi
cd "${WORK_ROOT}/code"
"${WORK_ROOT}/.venv/bin/python" -m your_pkg.eval_shard --shard-idx "${ARR_IDX}" --num-shards 8
```

---

## 4. Homogeneous Training & Lossless Multi-Leg Relay Template (`2h` Shared 76-H200 Pool or `12h` Direct)

### 4.1 Python Double-Buffered Atomic Checkpointing & Graceful `--max-wall-sec` Exit

```python
import json
import math
import shutil
import sys
import time
from pathlib import Path
import torch


def atomic_save_checkpoint(out_dir: Path, tag: str, state_payload: dict, meta: dict) -> Path:
    """Double-buffered atomic directory swap (.tmp -> .old -> tag) to prevent checkpoint loss on interruption."""
    tmp_dir = out_dir / f".tmp_{tag}"
    old_dir = out_dir / f".old_{tag}"
    final_dir = out_dir / tag
    if tmp_dir.exists():
        shutil.rmtree(tmp_dir)
    tmp_dir.mkdir(parents=True, exist_ok=True)
    torch.save(state_payload, tmp_dir / "trainer_state.pt")
    with (tmp_dir / "meta.json").open("w", encoding="utf-8") as fh:
        json.dump(meta, fh, indent=2, ensure_ascii=False)
    if old_dir.exists():
        shutil.rmtree(old_dir)
    if final_dir.exists():
        final_dir.rename(old_dir)
    tmp_dir.rename(final_dir)
    if old_dir.exists():
        shutil.rmtree(old_dir)
    return final_dir


def resolve_resume_dir(out_dir: Path) -> Path | None:
    """Prefer latest; fall back to .old_latest if a crash occurred mid-swap."""
    for name in ("latest", ".old_latest"):
        cand = out_dir / name
        if (cand / "trainer_state.pt").exists():
            return cand
    return None


# Training loop guardrails (record t_wall_start at the start of main()):
# 1) Reject non-finite loss/gradients before optimizer.step() to protect checkpoints:
#    if not math.isfinite(loss_val) or not math.isfinite(grad_norm):
#        raise RuntimeError(f"Non-finite loss/grad at step {global_step + 1}")
# 2) Flush checkpoint and exit 75 at --max-wall-sec (e.g., 6660s = 111 min for a 2h job):
#    if max_wall_sec > 0 and not is_final_step and (time.perf_counter() - t_wall_start) >= max_wall_sec:
#        atomic_save_checkpoint(out_dir, "latest", payload, meta)
#        sys.exit(75)  # Releases next afterany leg while keeping downstream afterok stages held
```

### 4.2 `2h` Homogeneous `H200` Training Script (Unlocks 76-H200 `<= 2h` Pool When `12h` Is Congested)

```pbs
#!/bin/bash
#PBS -N train_stage1
#PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=H200
#PBS -l walltime=02:00:00
#PBS -J 0-1
#PBS -j oe

set -euo pipefail

export WORK_ROOT="/srv/scratch/${USER}/<project>"
export HF_HOME="${WORK_ROOT}/hf_cache"
export XDG_CACHE_HOME="${WORK_ROOT}/.cache"
export TORCH_HOME="${WORK_ROOT}/.cache/torch"
export TRITON_CACHE_DIR="${TMPDIR:-/tmp}/${USER}_triton"
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1
export PYTORCH_CUDA_ALLOC_CONF="expandable_segments:True"

mkdir -p "${WORK_ROOT}/logs" "${XDG_CACHE_HOME}" "${TRITON_CACHE_DIR}"
ARR_IDX="${PBS_ARRAY_INDEX:-0}"
exec > >(tee -a "${WORK_ROOT}/logs/${PBS_JOBNAME}_idx${ARR_IDX}.live.log") 2>&1

CONFIGS=("cfg_a" "cfg_b")
CFG="${CONFIGS[$ARR_IDX]}"

if [ -f "${WORK_ROOT}/runs/${CFG}/converged/done.flag" ]; then
    echo "[Skip] ${CFG} already converged."
    exit 0
fi

nvidia-smi
cd "${WORK_ROOT}/code"
"${WORK_ROOT}/.venv/bin/python" -m your_pkg.train \
    --config "${CFG}" \
    --output-dir "${WORK_ROOT}/runs/${CFG}" \
    --micro-batch-size 32 \
    --no-gradient-checkpointing \
    --save-every-steps 200 \
    --max-wall-sec 6660 \
    --resume-auto

# Enforce presence of terminal convergence artifact so incomplete legs never trigger downstream afterok
test -f "${WORK_ROOT}/runs/${CFG}/converged/done.flag"
```

---

## 5. Common Monitoring, ETA & Audit One-Liners (Run Locally)

```bash
# 0. Instant KatanaBar pre-submission summary (quotas, 14d fairshare tier, verified GPU pools, #PBS headers) & refresh
katanabar --advisor
katanabar --advisor --live
katanabar --refresh

# 1. Inspect parent array hold state (omit -t to see true H = dependency-held status)
ssh katana 'qstat -u $USER'

# 2. Expand array subjobs to inspect per-shard runtime
ssh katana 'qstat -t -u $USER'

# 3. Check pessimistic estimated start time and target vnode (-f cannot be combined with -u; pass JobID)
ssh katana 'qstat -f "<JobID>[]" | grep -E "Job Id:|Job_Name|job_state|eligible_time|comment|estimated\."'

# 4. Compare queue backlog across faculty and general GPU queues
ssh katana 'qstat -Q | grep -E "Queue|---|gpu"'

# 5. List currently free GPU nodes across the cluster (or filter to H200)
ssh katana 'pstat -g | grep -E "Node|free"'
ssh katana 'pstat -g H200'

# 6. Check $HOME (15 GB) and /srv/scratch/$USER (128 GB) quota usage
ssh katana 'df -h "$HOME" "/srv/scratch/$USER"'

# 7. Tail live logs from running jobs
ssh katana 'tail -n 30 /srv/scratch/$USER/<project>/logs/*.live.log'

# 8. Audit completed job CPU/RAM efficiency and fairshare charge (fs_usage = actual minutes * requested ncpus)
ssh katana 'qstat -fx <JobID> | grep -E "fs_usage|cpupercent|GPU_duration|GPU_maxGpuMemoryUsed|mem =|ncpus =|walltime ="'
```
