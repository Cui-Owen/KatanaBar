---
name: unsw-katana-hpc
description: >-
  Operational guide, queue optimization rules, fairshare conservation, quota
  guardrails, and offline deployment templates for UNSW Katana HPC (OpenPBS
  23.06 + KDM data mover). Use whenever planning, uploading data, setting up
  Python/CUDA environments, writing PBS job scripts, selecting GPUs, sizing
  walltime/CPU requests, chaining array jobs, or debugging runs on UNSW Katana
  (`katana` / `kdm` / `/srv/scratch`).
  适用于在 UNSW Katana 集群上传数据、配置离线环境、选卡排队、维护公平分、编写 PBS 脚本与排查作业故障。
---

# UNSW Katana HPC 高效调度与工程规范

本技能整理 UNSW Katana 集群（OpenPBS 23.06）在节点分工、存储配额、公平分（`fairshare`）维护、回填插队、无损切片续训与断网计算节点避坑上的实测准则。涉及 Katana 实验规划、环境初始化或提交 PBS 作业时按本规范执行。完整代码片段与脚本模板见 [references/pbs_templates.md](references/pbs_templates.md)。

---

## 零、 五大核心调度策略：最早拿结果且最省公平分

Katana 公共队列不按卡时扣经费，但按近期资源消耗动态扣减公平分（实测账单 `resources_used.fs_usage = 实际运行分钟数 × 申请 ncpus`，**不按 GPU 档次加价**）。规划作业时统一遵循以下五条准则：

1. **优先锁定顶配快卡（`H200`），同步压缩耗时与公平分消耗**：
   - 12h 公共池中 **`H200`（141 GB HBM3e）有 28 张**（全校 `<=2h` 池共 **76 张**），显存带宽是 `L40S`（公共池仅 12 张）的 5.5 倍、算力是 2.7 倍，且每分钟扣减的 `fs_usage` 与慢卡完全相同。
   - 需要硬件同构时默认直选 `gpu_model=H200`，并**解除面向小显存卡的省显存限制**（关闭 `gradient_checkpointing` 省去约 33% 反向重算、放大 `micro_batch_size` 并保持有效词元归一梯度等价、同批样本按长度排序分桶），把耗时与公平分消耗同步压降至慢卡的约 1/4。
2. **对比 `estimated.start_time`，动态切换“`12h` 直跑”与“`2h` 跨院借卡接力”**：
   - 若 `12h` 公共池空闲且单轮可跑完，设 `walltime=12:00:00`，下游直挂 `depend=afterok:$J_S1`（不在确定单轮跑完的 `12h` 作业后多挂冗余 `afterany` 空棒，否则 PBS 仍会为 1 秒 `skip` 重新排一轮队）。
   - 若 `12h` 池拥堵（`estimated.start_time` 推迟数小时以上），立即将 3–6 小时的训练切分为 **2–3 棒 `walltime=02:00:00` 接力链**，转入 `<school>gpu2` 跨院借用全校 **76 张 `H200`**（配合 `--max-wall-sec` 优雅退出码 `75` 与双缓冲原子存档）。
3. **短任务精准压紧 `walltime`，利用回填插队（`backfill_depth = 50`）**：
   - 当排在队列头部的大作业等待凑卡预留节点时，调度器会向后扫描 50 单，允许能在预留窗口内结束的短作业**无视分数高低直接插队上卡**。
   - 测速、特征提取、探针与分片评测拆小后，**严禁随手虚填 `02:00:00`**——一律按“实测耗时 × 1.5–1.8 倍安全余量”精准填写（如 25 分钟任务填 `00:45:00`），最大化填入预留空档的概率。
4. **纯 GPU 任务精简为 `ncpus=4:mem=32gb`，省一半公平分并适配少核空闲节点**：
   - 预编码特征分片的 GPU 训练/推理实测仅占 `<1` 核 CPU 与 `<20 GB` 主机内存。新提交作业默认设 `ncpus=4:mem=32gb`（仅重度在线音频/图像解码任务才升至 `6–8` 核）：既使每分钟扣减的 `fs_usage` **比 8 核直接减半**，又能在他人超额占核导致“节点有空 GPU 但剩余核数不足 8 个”时直接上卡（同时兼容部分单卡上限 `6 CPUs + 62 GB` 的 `A100` 节点）。
5. **用好 `16` 卡并发与 `2,000` 挂单池，区分“真并行入 `Q`”与“过夜 `afterok` 防断档”**：
   - 单用户上限为同时挂单 **`2,000`**（单数组 `max_array_size = 1000`）、同时并发运行 **`16` 张 GPU + `1,018` 核 CPU + `13.85 TB` 内存**。
   - **无数据依赖的任务**：一律按 `ngpus=1` 数组直接并排交成 `Q`（从提交起即按每 30 秒 `+1` 分累积 `eligible_time`；避免申请 `ngpus>1` 等同机多卡，也避免人为串行挂 `H` 损失排队时长分）。
   - **跨夜间/无人值守的下游阶段**：提前用 `depend=afterok` 串入队列消除人工接棒空窗（注：`H` 状态期间不累加 `eligible_time`；切勿提交重复占坑作业白耗公平分）。

### 附：与本机 `KatanaBar` 的前后协同流程（免重复 SSH 探针）

若本机已安装 `KatanaBar`（优先查找 `PATH` 中的 `katanabar`，其次 `/Applications/KatanaBar.app/Contents/MacOS/KatanaBar`），规划、提交或取消作业时优先与其协同：
1. **交单前一键读取全局态势（`< 50ms` 读本地快照，过期自动 SSH 刷新）**：
   ```bash
   katanabar --advisor
   ```
   单次输出即可同时核验：① `$HOME`（15G）与 `/srv/scratch/$USER`（128G）剩余配额；② 当前并发占卡（`/16`）、`24h` 实扣 `fs_usage` 与 `14d` 衰减公平分负载档位（`LIGHT / MODERATE / HEAVY`——若处于 `HEAVY`，短任务必须压紧 `walltime` 靠 `backfill_depth=50` 插空，并严守 `ncpus=4`）；③ 经 `>=4 空闲核 + >=31 GiB 空闲内存` 核验后的 `<=2h` 与 `12h` 各型号真实可分配 GPU 数及推荐 `#PBS -l` 头；④ 若用户启用了可选的本地 GPU 服务器且当前在线空闲，小规模代码自检或短探针可优先分流至本地免耗公平分。（需强制绕过 90s 本地缓存时加 `--live`，脚本解析可传 `--advisor-json`；若本机未安装 `KatanaBar` 则回退至下方标准 `ssh katana` 命令。）
2. **执行 `qsub` 或 `qdel` 后即时同步顶部菜单栏**：
   ```bash
   katanabar --refresh
   ```
   立即唤醒常驻菜单栏拉取新挂单、核对父数组依赖挂起状态（`H` vs `Q`）与预计开跑时间。

---

## 一、 节点职责分离与多端代码数据流转

1. **三类集群节点职责严格分离**：
   - **`kdm`（`kdm.restech.unsw.edu.au`）**：唯一用于执行 `rsync` 大文件传输、`uv pip install` 装包、`huggingface_hub` 预下载权重的节点（直连高速外网）。
   - **`katana`（`katana.restech.unsw.edu.au`）**：仅用于轻量终端操作（`qsub`、`qstat`、`pstat`、查看日志尾部），严禁跑重 I/O、解压巨型归档或模型推理。
   - **GPU 计算节点**：**完全断网（Air-Gapped）**，只能读取 `/srv/scratch/$USER` 与 `$HOME` 下的已缓存文件。
2. **本地终端与集群的数据代码同步**：
   - 日常在本地终端连接 UNSW VPN 或校园网 `uniwide`（免 VPN 且走校内高速内网），配置 SSH 别名 `katana` 与 `kdm` 免密直连。
   - **紧凑特征优先**：预处理特征尽量存为 `int16` / `fp16` 等紧凑量化格式（开启 `rsync -az` 可大幅压缩实际传输体积），既省传输时间又省 `128 GB` scratch 配额。
   - **局域网工作站超大分片（`>10 GB`）中转免落盘**：若需从未装校内 VPN 的局域网工作站（`<workstation>`）直传大文件且不占笔记本磁盘，可在已连 VPN/校园网的笔记本上建反向隧道 `ssh -R 2222:kdm.restech.unsw.edu.au:22 <workstation>`，再在工作站执行 `rsync -avz --partial -e 'ssh -p 2222' <src> <zID>@localhost:<dst>`。
   - **多端代码同步防反向覆盖**：凡在笔记本或 `kdm` 热修了训练/PBS 脚本，必须同步回数据源工作站并核对 `sha256sum`，防止后续补传大体量数据分片时将旧代码反向覆盖回 `kdm`。

---

## 二、 存储配额红线与路径规范

Katana 对个人目录实施严格硬配额（写满即触发训练中断或损坏检查点）：
- **`$HOME`（`/home/<zID>`）硬上限仅 `15 GB`**。
- **`/srv/scratch/$USER` 默认硬上限仅 `128 GB`**（账号下所有课题共享同一 `128 GB` 池，且存在未访问自动清理策略，关键产物需及时拉回本地归档）。

**每次建项或交作业前必须执行以下检查与重定向**：
1. 先运行 `KatanaBar --advisor`（或回退执行 `ssh katana 'df -h "$HOME" "/srv/scratch/$USER"'`）核实剩余容量；上传大文件前先清理旧课题废弃缓存。
2. 虚拟环境与框架缓存统一收纳进 `/srv/scratch/$USER/<project>/`：
   - `WORK_ROOT="/srv/scratch/${USER}/<project>"`
   - `HF_HOME="${WORK_ROOT}/hf_cache"`、`TORCH_HOME="${WORK_ROOT}/.cache/torch"`、`XDG_CACHE_HOME="${WORK_ROOT}/.cache"`
   - `UV_CACHE_DIR="${WORK_ROOT}/.uv_cache"`、`UV_PYTHON_INSTALL_DIR="${WORK_ROOT}/.uv_python"`
   - 在 `kdm` 完成 `uv pip install` 后立即执行 `rm -rf "${UV_CACHE_DIR}"`（当场释放约 `4–5 GB` wheel 缓存）。
3. **Triton 编译缓存必须走计算节点本地盘**：设 `TRITON_CACHE_DIR="${TMPDIR:-/tmp}/${USER}_triton"`，防止数组作业多卡并发写 NFS 产生锁冲突。
4. **日志落盘防污染 `$HOME`**：OpenPBS 的 `#PBS -o` **不会展开 `$USER` 环境变量**。脚本统一写 `#PBS -j oe`，提交时必须先 `cd /srv/scratch/$USER/<project>/logs` 再执行 `qsub ../code/...pbs`，并在脚本内用 `exec > >(tee -a "${WORK_ROOT}/logs/${PBS_JOBNAME}_idx${ARR_IDX}.live.log") 2>&1` 实时落盘。

---

## 三、 队列路由、选卡模板、公平分维护与排期预测

### 1. 自动学院队列路由与 `walltime <= 12:00:00` 硬边界
- **无需手动写 `-q`**：OpenPBS 会根据账号所属学院组自动按 `walltime` 路由至对应学院队列（如 `<school>gpu2` 对应 `<= 02:00:00`，绑定全校 `gpu-all` 共 177 张 GPU；`<school>gpu12` 对应 `2h < walltime <= 12:00:00`，绑定公共池 `gpu-general` 共 68 张 GPU），独立核算本学院公平权重，避开 `generalgpu*` 的公共拥堵。
- **警惕 `> 12:00:00` 无卡空队列**：虽然 `qstat -Q` 中可能存在 `<school>gpu48` / `<school>gpu100` 等长时队列，但若所属学院未采购绑定其上的独占物理 GPU 节点，GPU 作业一旦设 `walltime > 12:00:00` 掉入其中，将永久无法分配硬件（提交长作业前务必先核实学院是否有独占长时 GPU 池，否则严格守住 `<= 12:00:00`）。

### 2. GPU 卡型分布与省分选卡模板
- **卡池规模**：`H200`（141 GB）公共池 **28 张** / 全校 `<=2h` 池 **76 张**；`A100` 公共池 **16 张**（部分节点单卡上限 `6 CPUs + 62 GB`）；`L40S`（48 GB）公共池 **12 张**；`V100`（32 GB，SM 7.0 **无原生 `bfloat16`**，现代大模型训练/推理必须排除）公共池 **12 张**。
- **模式 A（严格硬件同构对比实验，如论文主表消融——默认首选）**：
  ```pbs
  #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=H200
  ```
  *注：重度 CPU 在线解码或需大主机内存缓存时再升回 `ncpus=8:mem=64gb`。*
- **模式 B（非同构任务多卡池抢卡：按 `pstat -g` 空闲状态显式指定现代卡型）**：注意 `mem_per_gpu_gte_62` 等属于节点内部属性，不可直接写入用户 `qsub -l select=`（会报 `Resource invalid`）；非同构任务按 `pstat -g` 实时空闲情况显式传 `gpu_model=H200`、`A100`、`L40S` 或 `RP6000`（排除 `V100`）：
  ```pbs
  #PBS -l select=1:ncpus=4:mem=32gb:ngpus=1:gpu_model=L40S
  ```

### 3. 排序算分公式、公平分维护与预计开跑时间查询
- **动态综合优先级公式**（服务器配置，叠加 `backfill_depth = 50` 与 `opt_backfill_fuzzy = medium`）：
  `Score = 5000 * fairshare_factor + 16 * ncpus + 2 * mem(GB) + eligible_time(s) / 30`
- **公平分（`fs_usage`）维护守则**：
  1. **只按实际占用计费**：`Q`（排队）、`H`（挂起）及未启动即 `qdel` 的作业 `fs_usage = 0`；提前 `exit 0` 的作业仅按实际运行分钟数计费；历史消耗按滑动半衰期自动指数衰减恢复。
  2. **不轻易重交已久排作业**：已在 `Q` 状态排了数小时的正常作业每小时已累积 `+120` 分，非致命错误不要 `qdel` 重交（避免 `eligible_time` 清零）。
  3. **账单复盘**：跑完基准或首轮后，用 `ssh katana 'qstat -fx <JobID> | grep -E "fs_usage|cpupercent|GPU_duration|mem ="'` 核查真实 CPU/内存利用率与扣分，及时裁掉虚高核数。
- **查询最晚预计开跑时间与目标节点**（OpenPBS 23.06 中 `-f` 不可与 `-u` 混用，需传具体作业 ID；仅对 `Q` 状态生成，`estimated.start_time` 为按前序跑满全部 `walltime` 推算的悲观下界，前序提前结束即会提前上卡）：
  ```bash
  ssh katana 'qstat -f "<JobID>[]" | grep -E "Job Id:|Job_Name|job_state|eligible_time|comment|estimated\."'
  ssh katana 'qstat -Q | grep -E "Queue|---|gpu"'
  ssh katana 'pstat -g H200'
  ```

---

## 四、 断网计算节点与 Python / CUDA / Hopper 避坑准则

1. **PyTorch 显式锁定 `cu128`**：Katana 当前驱动上限适配 `cu128`，装包统一指定 `--index-url https://download.pytorch.org/whl/cu128`（避免 PyPI 默认拉取 `cu13` 导致驱动不兼容）。
2. **`HF_HUB_OFFLINE=1` 本地物理路径解析**：计算节点脚本必设 `export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1`；加载模型/分词器前先用 `snapshot_download(repo_id, local_files_only=True)` 解析为本地 `snapshots/<hash>` 物理路径再传给 `from_pretrained`，规避 `transformers` 对仓库名字符串无保护调用 `model_info()` 联网崩溃。
3. **上线前强制 KDM 离线自检**：`qsub` 前先在 `kdm` 以 `HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1` 跑通一次分词器、模型初始化与检查点读写自检。
4. **Hopper (`H200`) + `torch 2.11+cu128` + `transformers 4.57+` 因果序列 `SDPA` 伪打包掩码陷阱（防反向 `NaN` 与空转耗分）**：
   - **实测故障**：在 `H200`（SM90）下放大 `micro_batch_size` 且关闭重算时，不仅传入二维 `attention_mask` 会生成四维布尔掩码，即便传入 **`attention_mask=None`（配合 `use_cache=False`）**，`transformers 4.57.3` 的 `_preprocess_mask_arguments` 也会自动调用永不返回 `None` 的 `find_packed_sequence_indices(position_ids)`，在 `torch >= 2.6` 下强制将 `allow_is_causal_skip` 置为 `False` 并物化出四维布尔掩码 `[B, 1, L, L]`。这会阻断原生 `FlashAttention`、迫使 `repeat_kv` 展开 KV 头（显存暴涨至 65–127 GiB），并回退至 Hopper 带掩码内核，在跨分块边界步出现**前向 `loss` 有限、反向 `grad_norm = NaN`** 的故障。
   - **标准解法**：凡连续右填充（right-padded）且填充位标签全为 `-100` 的单序列因果自回归训练（如 `Qwen2Model` / `LlamaModel`），可传入预映射字典 **`attention_mask={"full_attention": None}`**（跳过 `create_causal_mask`），初始化时设 `torch.backends.cuda.enable_cudnn_sdp(False)`，并在前向处包裹 `with torch.nn.attention.sdpa_kernel(SDPBackend.FLASH_ATTENTION):` 锁定原生 `FlashAttention`（`is_causal=True, enable_gqa=True`）；同时在 `optimizer.step()` 前强制检查 `math.isfinite(loss) and math.isfinite(grad_norm)`，一旦异常立即抛错退出，保护检查点并防空转耗分。

---

## 五、 OpenPBS 23.06 数组依赖链、`2h` 无损切片续训与状态核验

1. **`2h` 借卡接力与跨墙钟续训的四道防错护栏**：
   - **护栏 A（进程内优雅限时 `--max-wall-sec` + 退出码 `75`）**：严禁等 OpenPBS 到墙钟强杀。在训练入口记录总墙钟时间，对 `walltime=02:00:00` 设为 `6480–6660s`（108–111 分钟，预留 9–12 分钟给初始化、评测与存盘）；到点后完整走完当前步、原子落盘 `latest` 并执行 `sys.exit(75)`。退出码 `75` 可确保棒间 `depend=afterany` 照常放行下一棒，同时严格锁住下游阶段的 `depend=afterok:<末棒>` 直至真正收敛返回 `0`。
   - **护栏 B（双缓冲原子目录替换 `.tmp -> .old -> latest`）**：禁止先 `rmtree(latest)` 再 `rename`。统一写完 `.tmp_latest` 后执行 `latest -> .old_latest`、`.tmp_latest -> latest`，最后清理 `.old_latest`；`--resume-auto` 在 `latest` 缺失时自动回退读取 `.old_latest`。
   - **护栏 C（终态才写收敛标记 + 末尾 `test -f` + 同脚本评测顺延）**：早停/平台期逻辑严禁在仍需继续训练的中间轮次提前写出 `converged/` 标记；PBS 脚本末尾统一加 `test -f ".../converged/..."`。若同一脚本串联“训练 + 评测”，进入评测前检查 `if [ "${SECONDS}" -ge 5400 ]; then exit 75; fi`，将评测安全交给下一棒完整运行。
   - **护栏 D（分棒命名区分队列视图与日志）**：用 `-N <job>_p1`、`_p2`、`_p3` 区分各棒（若有命令行 `-J` 子集覆盖，每一棒须保持一致）：
     ```bash
     cd /srv/scratch/$USER/<project>/logs
     S1_P1=$(qsub -N exp_s1_p1 ../code/pbs/01_stage1_2h.pbs)
     S1_P2=$(qsub -N exp_s1_p2 -W depend=afterany:${S1_P1} ../code/pbs/01_stage1_2h.pbs)
     S1_P3=$(qsub -N exp_s1_p3 -W depend=afterany:${S1_P2} ../code/pbs/01_stage1_2h.pbs)
     S2_P1=$(qsub -N exp_s2_p1 -W depend=afterok:${S1_P3} ../code/pbs/02_stage2_2h.pbs)
     ```
2. **核验数组作业依赖挂起状态（`H` vs `Q` 显示差异）**：
   - 带 `-t` 展开子任务的 `qstat -t -u $USER` 会把受依赖锁挂起的数组子任务仍显示为 `Q`；核验依赖锁是否生效必须用**不带 `-t`** 的 `qstat -u $USER` 或 `qstat -f "<JobID>[]"`，确认父数组为 `H` 且 `Hold_Types = s`（`u` 为用户挂起，`o` 为管理员/资源异常挂起）。
