# KatanaBar

面向 UNSW Katana HPC（OpenPBS 23.06）的本地 macOS 顶部菜单栏原生监控应用（Swift 6 + SwiftUI `MenuBarExtra`，支持中/英双语系统界面自动适配）。

## 功能概览

- **零集群侵入与免配额占用**：纯本地运行，复用本机 `~/.ssh/config` 中的免密别名（默认 `katana`），通过单次只读 SSH 请求在 `< 1s` 内聚合全部状态，不在远程 `$HOME` 或 `/srv/scratch` 写入任何文件。
- **顶部菜单栏实时摘要**：支持模板剪影图标与在跑分片（`R`）、排队分片（`Q`）、挂起阶段（`H`）、最早预计开跑时刻或 `H200` 空闲卡数显示；断开校园网或 VPN 时自动切换为离线缓存快照。
- **排期定位与多棒接力拓扑**：
  - 自动解析 `Hold_Types` 修正 OpenPBS 23.06 数组子任务将依赖挂起（`H`）显示为 `Q` 的混淆。
  - 自动根据 `depend=afterany/afterok` 将多棒切片续训与跨阶段流水线串联为可交互步骤链。
  - 对排队作业直接展示调度器预估的最晚开跑时间（`estimated.start_time`）、目标节点（`estimated.exec_vnode`）、有效等待时长（`eligible_time`）及所属队列全局积压水位。
- **双显卡池实时余量对比**：并排展示 `<= 2h` 全校跨院借卡池与 `12h` 公共池的 `H200`、`H100`、`A100`、`L40S`、`RP6000`、`V100` 空闲卡数与物理节点明细。
- **配额监控与实时日志预览**：常驻监控 `$HOME`（`15 GB`）与 `/srv/scratch/$USER`（`128 GB`）硬配额水位，内置 `.live.log` / `.o*` 尾部实时查看器。
- **原生系统通知与多语言适配**：任务上卡开跑（`Q -> R`）、完成退出（`Exit 0`）、切片换棒存档（`Exit 75`）或异常退出时推送 macOS 原生通知；内置简体中文与英文（`zh-Hans` / `en`）本地化资源。

## 环境要求与配置

在 `~/.ssh/config` 中配置好集群登录节点的免密连接别名（默认使用 `katana`，亦可在应用设置面板内修改）：

```sshconfig
Host katana
    HostName katana.restech.unsw.edu.au
    User <your_zid>
    IdentityFile ~/.ssh/id_ed25519
```

## 构建与运行

```bash
git clone https://github.com/Cui-Owen/KatanaBar.git
cd KatanaBar
bash Packaging/build_app.sh

# 直接启动菜单栏应用
open dist/KatanaBar.app

# （可选）安装至应用程序目录，便于 Spotlight 启动或加入登录项
cp -R dist/KatanaBar.app /Applications/
```

## 命令行实时连通性核验

可使用内置 `--status` 参数在终端直接输出一次实时采集与拓扑解析结果：

```bash
./dist/KatanaBar.app/Contents/MacOS/KatanaBar --status
```
