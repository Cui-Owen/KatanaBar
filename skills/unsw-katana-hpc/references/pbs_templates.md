# UNSW Katana 标准模板集（KDM 初始化、离线解析与 PBS 脚本）

## 1. Python 离线模型路径解析辅助函数

在模型加载入口加入以下辅助函数，彻底规避断网计算节点上 `transformers` / `huggingface_hub` 对仓库字符串发起元数据请求：

```python
from pathlib import Path


def resolve_hf_model_path(repo_or_path: str) -> str:
    """将已缓存的 HuggingFace repo_id 解析为本地 snapshots 物理路径，适配断网计算节点。"""
    if Path(repo_or_path).exists():
        return repo_or_path
    try:
        from huggingface_hub import snapshot_download

        return snapshot_download(repo_id=repo_or_path, local_files_only=True)
    except Exception:
        return repo_or_path
```

---

## 2. KDM 节点一次性 Scratch 环境与离线权重初始化脚本（`00_setup_katana_scratch.sh`）

在 `kdm` 节点执行：`ssh kdm 'bash /srv/scratch/$USER/<project>/code/pbs/00_setup_katana_scratch.sh'`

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

# 锁定 cu128 匹配 Katana 节点驱动，避免默认拉取 cu13
uv pip install --python "${WORK_ROOT}/.venv/bin/python" \
    --index-url https://download.pytorch.org/whl/cu128 \
    "torch==2.11.0+cu128" torchaudio

uv pip install --python "${WORK_ROOT}/.venv/bin/python" \
    --extra-index-url https://download.pytorch.org/whl/cu128 \
    --index-strategy unsafe-best-match \
    "torch==2.11.0+cu128" transformers accelerate peft safetensors pyarrow scikit-learn numpy

# 立即清理约 5 GB wheel 缓存，保护 128 GB scratch 配额
rm -rf "${UV_CACHE_DIR}"

# 在 kdm 预缓存权重并立即做断网加载自检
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

## 3. 短时回填快跑模板（适配测速、特征提取、分片推理评测）

特点：按“实测耗时 × 1.5–1.8 倍余量”精准压紧 `walltime`（如 `00:45:00` <= `02:00:00`），同时触发 `gpu-all` 全校借卡与 `backfill_depth=50` 碎片空档插队；`ncpus=4:mem=32gb` 省半数公平分并捡漏少核节点，按 `pstat -g` 空闲情况显式指定现代卡型（如 `gpu_model=L40S` / `A100` / `H200`，排除 `V100`）。
提交目录：`cd /srv/scratch/$USER/<project>/logs && qsub ../code/pbs/eval_array.pbs`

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

## 4. 同构训练与无损多棒切片接力模板（支持 `2h` 全校 76 张 `H200` 池抢跑或 `12h` 长跑）

### 4.1 Python 侧双缓冲原子存档与 `--max-wall-sec` 优雅退出片段

```python
import json
import math
import shutil
import sys
import time
from pathlib import Path
import torch


def atomic_save_checkpoint(out_dir: Path, tag: str, state_payload: dict, meta: dict) -> Path:
    """双缓冲无损目录替换（.tmp -> .old -> tag），防止存盘中途断电或超时丢失最新检查点。"""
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
    """优先读取 latest，若极端崩溃导致 latest 缺失则回退至 .old_latest。"""
    for name in ("latest", ".old_latest"):
        cand = out_dir / name
        if (cand / "trainer_state.pt").exists():
            return cand
    return None


# 训练循环内关键护栏示意（t_wall_start 在 main() 开头记录）：
# 1) 优化器更新前拦截非有限梯度（防 Hopper 掩码回退等异常污染检查点）：
#    if not math.isfinite(loss_val) or not math.isfinite(grad_norm):
#        raise RuntimeError(f"Non-finite loss/grad at step {global_step + 1}")
# 2) 到 --max-wall-sec（如 2h 作业设 6660s = 111 分钟）完整存盘后返回 75：
#    if max_wall_sec > 0 and not is_final_step and (time.perf_counter() - t_wall_start) >= max_wall_sec:
#        atomic_save_checkpoint(out_dir, "latest", payload, meta)
#        sys.exit(75)  # 触发下一棒 afterany，同时阻止下游 afterok 提前抢跑
```

### 4.2 `2h` 跨院借卡同构训练 PBS 脚本（当 `12h` 池拥堵时首选，解锁全校 76 张 `H200`）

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

# 硬校验收敛产物物理落盘，防止未收敛误返回 0 触发下游 afterok
test -f "${WORK_ROOT}/runs/${CFG}/converged/done.flag"
```

---

## 5. 常用监控、排期预测与排障单行命令（在本地终端执行）

```bash
# 0. 本机 KatanaBar 秒级交单决策摘要（含配额、14d 公平分衰减负载、真实可分配 GPU 池与推荐 #PBS 头）及交单后即时刷新
katanabar --advisor
katanabar --advisor --live
katanabar --refresh

# 1. 查看父数组依赖挂起状态（不带 -t 才能真实看到 H = 依赖正常挂起）
ssh katana 'qstat -u $USER'

# 2. 展开查看数组各子任务运行耗时
ssh katana 'qstat -t -u $USER'

# 3. 查询排队作业的最晚预计开跑时间与目标节点（注：-f 不可与 -u 混用，需传具体 JobID）
ssh katana 'qstat -f "<JobID>[]" | grep -E "Job Id:|Job_Name|job_state|eligible_time|comment|estimated\."'

# 4. 查看本学院队列与其他队列积压对比
ssh katana 'qstat -Q | grep -E "Queue|---|gpu"'

# 5. 查看全校当前空闲 GPU 节点（或仅筛选 H200）
ssh katana 'pstat -g | grep -E "Node|free"'
ssh katana 'pstat -g H200'

# 6. 检查 $HOME (15G) 与 /srv/scratch/$USER (128G) 配额余量
ssh katana 'df -h "$HOME" "/srv/scratch/$USER"'

# 7. 实时查看运行中作业日志尾部
ssh katana 'tail -n 30 /srv/scratch/$USER/<project>/logs/*.live.log'

# 8. 复盘已完成作业的真实 CPU/内存利用率与公平分扣减账单 (fs_usage = 实际分钟数 × 请求 ncpus)
ssh katana 'qstat -fx <JobID> | grep -E "fs_usage|cpupercent|GPU_duration|GPU_maxGpuMemoryUsed|mem =|ncpus =|walltime ="'
```
