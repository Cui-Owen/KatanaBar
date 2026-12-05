<p align="center">
  <img src="Packaging/AppIcon.svg" width="96" height="96" alt="KatanaBar Logo" />
</p>

<h1 align="center">KatanaBar</h1>

<p align="center">
  面向 <strong>UNSW Katana HPC（OpenPBS 23.06）</strong> 的原生 macOS 菜单栏监控应用 + AI 编程助手调度 Skill
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <a href="https://buymeacoffee.com/knatman">
    <img src="https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDC00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=111214" alt="Buy Me a Coffee" />
  </a>
</p>

<p align="center">
  <img src="docs/images/hero-overview.png" width="100%" alt="KatanaBar Menu Bar Overview, Relay Pipelines, and Dual-Pool GPU Headroom" />
</p>

---

**KatanaBar** 把两件事合二为一：
1. **原生 macOS 菜单栏面板（`KatanaBar.app` + `katanabar` CLI）**：纯本地零侵入运行，单次只读 SSH（`< 1s`）实时汇总运行/排队/依赖挂起状态、全校 `≤2h` 与 `12h` 双池真实可用 GPU 余量、14 天衰减公平分（Fairshare）账单、存储配额与尾部日志。
2. **配套 AI Agent 调度策略（`skills/unsw-katana-hpc`）**：支持 Antigravity、Claude Code、Codex、Cursor 等主流 AI 编码助手。装好后，AI 在帮你写 PBS 脚本和交作业前会自动调用 `katanabar --advisor`，按 Katana 规则优先抢快卡（`H200`）、压低 `ncpus=4` 省公平分、拥堵时自动切 `2h` 跨院借卡多棒接力，并在交单后用 `katanabar --refresh` 立即刷新菜单栏。

---

## 让 AI 助手一键帮你装（最省事）

如果你正在用 **Antigravity、Claude Code、Codex、Cursor** 等 AI 编程助手，直接把下面这句话发给它即可，不用手动敲命令：

```text
帮我安装并配置 https://github.com/Cui-Owen/KatanaBar ：装好 KatanaBar 菜单栏应用、katanabar 命令行和 unsw-katana-hpc 调度 skill，检查 ~/.ssh/config 里的 katana / kdm 免密配置，并验证 katanabar --advisor 可用。
```

<details>
<summary><strong>AI Agent 自动安装指引（供 Agent 读取执行）</strong></summary>

当你（AI Agent）收到用户贴来的本仓库链接并被要求安装时，按以下 4 步依次执行：

1. **按系统执行一键安装脚本**
   - macOS（装 App + CLI + Skill）：
     ```bash
     curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash
     ```
   - Linux / Windows / 仅需要调度 Skill（无菜单栏）：
     ```bash
     curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash -s -- --skill-only
     ```
   - 若用户要求从源码编译，给脚本加 `--from-source`；若需指定装到某类 Agent 目录，可加 `--agents antigravity,agents,claude,cursor`（默认 `auto` 自动探测本机目录）。

2. **检查 `~/.ssh/config`（切勿臆测用户 zID）**
   - 检查 `~/.ssh/config` 是否已配置 `Host katana`（`katana.restech.unsw.edu.au`）和 `Host kdm`（`kdm.restech.unsw.edu.au`）。
   - 若缺失，先向用户询问其 UNSW zID（如 `z1234567`），经确认后再追加配置，并引导其执行 `ssh-copy-id katana` 完成免密认证。

3. **确保 `PATH` 包含 `~/.local/bin` 并启动验证（macOS）**
   - 若 `~/.local/bin` 不在当前 shell 的 `PATH` 中，提示用户在 `~/.zshrc` 加入 `export PATH="$HOME/.local/bin:$PATH"`。
   - 启动应用并验收联通性：
     ```bash
     open /Applications/KatanaBar.app
     ~/.local/bin/katanabar --advisor
     ```

4. **可选本地显卡服务器保持默认关闭**
   - 除非用户主动说明自己还有一台局域网 Linux/WSL2 显卡服务器，否则保持设置中的本地 GPU 面板为默认关闭状态，无需额外配置 `wgq`。

</details>

---

## 手动 5 分钟快速上手

### 1. 配置 Katana 免密 SSH

确保本机 `~/.ssh/config` 已配置 `katana` 与 `kdm`（数据与装包专用节点）别名：

```sshconfig
Host katana
    HostName katana.restech.unsw.edu.au
    User <your_zid>
    IdentityFile ~/.ssh/id_ed25519

Host kdm
    HostName kdm.restech.unsw.edu.au
    User <your_zid>
    IdentityFile ~/.ssh/id_ed25519
```

如尚未部署公钥，在终端执行一次：

```bash
ssh-copy-id katana
```

### 2. 一键安装 App + CLI + AI Skill

```bash
curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash
```

脚本会自动完成：
- 下载最新预编译 `KatanaBar.app` 到 `/Applications/` 并清除 macOS Quarantine 标记（若尚未发布 Release 或传入 `--from-source`，则自动本地源码编译）；
- 创建 `~/.local/bin/katanabar` 命令行软链；
- 自动检测本机已安装的 AI 助手目录（Antigravity / `~/.agents` / Claude Code / Cursor），安装 `unsw-katana-hpc` skill。

其他安装方式：

```bash
# 仅安装 AI 调度 Skill（Linux / Windows / 不需要菜单栏的用户）
curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash -s -- --skill-only

# 从本地源码克隆并编译安装
git clone https://github.com/Cui-Owen/KatanaBar.git
cd KatanaBar
bash install.sh --from-source
```

> **macOS Gatekeeper 说明**：开源发布包采用 ad-hoc 签名。若从 GitHub Releases 手动下载 `.zip` 解压后首次打开被拦截，请执行：
> ```bash
> xattr -dr com.apple.quarantine /Applications/KatanaBar.app
> ```

### 3. 启动并验证

```bash
# 启动顶部菜单栏应用
open /Applications/KatanaBar.app

# 验证命令行交单态势摘要（供终端与 AI Agent 调用）
katanabar --advisor
```

### 4. 装完后怎么用上“聪明调度策略”？

在 Antigravity / Claude Code / Codex / Cursor 里直接对 AI 说：

> “帮我把这批 12 个评测实验提交到 Katana 上跑，用 `unsw-katana-hpc` 的策略尽量快点出结果，同时省点公平分。”

AI 会自动：
1. 运行 `katanabar --advisor` 检查 `/srv/scratch` 配额、当前 14 天公平分档位以及 `≤2h` / `12h` 各型号真实可分配 GPU 数；
2. 生成带 `ncpus=4:mem=32gb`、单卡数组分片（`-J`）与断点接力（`afterany`）的 PBS 脚本并提交；
3. 交单后调用 `katanabar --refresh`，顶部菜单栏立刻显示最新队列与预计开跑时间。

<p align="center">
  <img src="docs/images/cli-agent-workflow.png" width="100%" alt="katanabar --advisor CLI and AI Coding Agent Workflow" />
</p>

---

## 核心功能

- **零集群侵入与免配额占用**：纯本地运行，不向远程 `$HOME` 或 `/srv/scratch` 写入任何监控代理文件；断网或离开校园网/VPN 时自动显示离线缓存快照。
- **排期定位与多棒接力拓扑**：
  - 解析 `Hold_Types`，修正 OpenPBS 23.06 数组子任务把依赖挂起（`H`）误标为 `Q` 的显示问题；
  - 自动按 `depend=afterany/afterok` 把多棒切片续训与跨阶段流水线串成可交互步骤链；
  - 展示排队作业的调度器预估开跑时间（`estimated.start_time`）、目标节点、有效等待时长与队列积压。
- **双显卡池真实可分配余量对比**：并排对比 `≤2h` 全校跨院借卡池与 `12h` 公共池的 `H200` / `H100` / `A100` / `L40S` / `RP6000` / `V100` 可用卡数（同步校验节点剩余 `>= 4` CPU 且 `>= 31 GiB` 内存，剔除 `resv` 预留节点），支持一键复制推荐 `#PBS -l` 资源头。
- **14 天滚动公平分账本**：采集并按 3.5 天半衰期计算 `resources_used.fs_usage`（`运行分钟 × ncpus`），本地归档至 `~/Library/Application Support/KatanaBar/fs_usage_ledger.json`。
- **配额监控与日志尾部预览**：常驻监控 `$HOME`（`15 GB`）与 `/srv/scratch/$USER`（`128 GB`）配额，内置 `.live.log` / `.o*` 实时尾看。
- **原生通知与中英双语界面**：作业开跑（`Q -> R`）、完成（`Exit 0`）、限时换棒（`Exit 75`）或异常退出时推送 macOS 原生通知；界面自动跟随系统语言切换简体中文 / 英文。
- **可选扩展：局域网本地 GPU 服务器协同（默认关闭）**：若你另有本地 Linux / WSL2 显卡工作站，可在应用“设置”中开启本地服务器面板，并一键部署内置的零依赖单卡队列脚本 [`Plugins/wgq`](Plugins/wgq)。

---

## 命令行接口

```bash
katanabar --advisor         # 毫秒级读取交单态势摘要（90s 内复用本地快照）
katanabar --advisor --live  # 绕过缓存强制实时 SSH 刷新
katanabar --advisor-json    # 输出结构化 JSON 供脚本或 Agent 解析
katanabar --refresh         # 交单/撤单后立即唤醒顶部菜单栏刷新
```

---

## 本地开发与自行打包

环境要求：macOS 14+（Apple Silicon）、Swift 6 工具链（Xcode 或 Command Line Tools）。图标生成优先使用 `rsvg-convert`（可选），未安装时自动回退至零依赖原生 Swift CoreGraphics 渲染。

```bash
bash Packaging/build_app.sh
open dist/KatanaBar.app
```

---

## 赞助支持

如果 KatanaBar 帮你在 Katana 上少排了不少队、更快抢到 H200，欢迎请我喝杯咖啡：

<a href="https://buymeacoffee.com/knatman">
  <img src="https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDC00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=111214" alt="Buy Me a Coffee" />
</a>

## License

[MIT License](LICENSE)
