<p align="center">
  <img src="Packaging/AppIcon.svg" width="96" height="96" alt="KatanaBar Logo" />
</p>

<h1 align="center">KatanaBar</h1>

<p align="center">
  Native macOS menu bar monitor + AI agent scheduling skill for <strong>UNSW Katana HPC (OpenPBS 23.06)</strong>
</p>

<p align="center">
  <strong>English</strong> · <a href="README_ZH.md">简体中文</a>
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

**KatanaBar** bundles two pieces that work together out of the box:
1. **Native macOS Menu Bar App (`KatanaBar.app` + `katanabar` CLI)**: Zero remote installation or quota overhead. Uses a single read-only SSH call (`< 1s`) to track running/queued/dependency-held array jobs, real allocatable GPU counts across `<= 2h` cross-faculty and `12h` public pools, 14-day decayed Fairshare usage, storage quotas, and live log tails.
2. **AI Coding Agent Scheduling Skill (`skills/unsw-katana-hpc`)**: Compatible with Antigravity, Claude Code, Codex, and Cursor. Before drafting or submitting PBS jobs, your AI agent runs `katanabar --advisor` to pick fast GPUs (`H200`), keep `ncpus=4` to minimize Fairshare burn, automatically split long runs into `<= 2h` cross-faculty checkpoint relays when the `12h` pool is congested, and call `katanabar --refresh` right after `qsub`.

---

## Install with an AI Agent (Fastest)

If you use **Antigravity, Claude Code, Codex, or Cursor**, simply paste this prompt and let your agent set everything up for you:

```text
Install and configure https://github.com/Cui-Owen/KatanaBar for me: install KatanaBar.app, the katanabar CLI, and the unsw-katana-hpc scheduling skill, check my ~/.ssh/config for katana and kdm aliases, and verify katanabar --advisor works.
```

<details>
<summary><strong>Instructions for AI Agents (Auto-Install Protocol)</strong></summary>

When a user gives you this repository URL and asks you to install it, follow these 4 steps:

1. **Run the installer for the user's OS**
   - macOS (installs `KatanaBar.app` + `katanabar` CLI + `unsw-katana-hpc` skill):
     ```bash
     curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash
     ```
   - Linux / Windows / skill-only setup:
     ```bash
     curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash -s -- --skill-only
     ```
   - Pass `--from-source` if the user prefers building from source, or `--agents antigravity,agents,claude,cursor` to target specific skill directories (`auto` detects installed agent directories automatically).

2. **Check `~/.ssh/config` (never guess the user's zID)**
   - Verify whether `Host katana` (`katana.restech.unsw.edu.au`) and `Host kdm` (`kdm.restech.unsw.edu.au`) are already configured.
   - If missing, ask the user for their UNSW zID (e.g. `z1234567`), add both entries with confirmation, and guide them to run `ssh-copy-id katana`.

3. **Ensure `~/.local/bin` is on `PATH`, launch, and verify (macOS)**
   - If `~/.local/bin` is not in `PATH`, advise adding `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc`.
   - Launch and verify:
     ```bash
     open /Applications/KatanaBar.app
     ~/.local/bin/katanabar --advisor
     ```

4. **Keep optional local GPU workstation disabled by default**
   - Leave the local GPU server companion off (default) unless the user explicitly asks to connect a secondary Linux/WSL2 GPU workstation and deploy `wgq`.

</details>

---

## Manual 5-Minute Quick Start

### 1. Configure Passwordless SSH for Katana

Add `katana` and `kdm` (data transfer / package install node) to `~/.ssh/config`:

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

If you haven't uploaded your SSH key yet:

```bash
ssh-copy-id katana
```

### 2. One-Line Install (App + CLI + AI Skill)

```bash
curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash
```

This installer automatically:
- Downloads the latest prebuilt `KatanaBar.app` into `/Applications/` and clears the macOS quarantine attribute (falls back to a local Swift build if no release exists or `--from-source` is passed);
- Links `~/.local/bin/katanabar` to the app CLI;
- Installs `skills/unsw-katana-hpc` into detected AI agent skill directories (Antigravity, `~/.agents`, Claude Code, Cursor).

Other install modes:

```bash
# Install only the AI scheduling skill (Linux / Windows / headless users)
curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash -s -- --skill-only

# Clone and build locally from source
git clone https://github.com/Cui-Owen/KatanaBar.git
cd KatanaBar
bash install.sh --from-source
```

> **macOS Gatekeeper note:** Open-source releases are ad-hoc signed. If you manually unzip a release archive instead of using `install.sh`, run:
> ```bash
> xattr -dr com.apple.quarantine /Applications/KatanaBar.app
> ```

### 3. Launch & Verify

```bash
open /Applications/KatanaBar.app
katanabar --advisor
```

### 4. Example AI Prompt After Installing

In Antigravity, Claude Code, Codex, or Cursor, simply ask:

> "Submit these 12 evaluation runs to UNSW Katana using the `unsw-katana-hpc` strategy so they finish fast while minimizing Fairshare usage."

The agent will automatically inspect cluster headroom with `katanabar --advisor`, select optimal GPU pools and `ncpus=4:mem=32gb` array/relay templates, submit via `qsub`, and trigger `katanabar --refresh`.

<p align="center">
  <img src="docs/images/cli-agent-workflow.png" width="100%" alt="katanabar --advisor CLI and AI Coding Agent Workflow" />
</p>

---

## Highlights

- **Zero Cluster Footprint**: Purely local macOS app using your existing `~/.ssh/config`; writes nothing to `$HOME` or `/srv/scratch`; gracefully falls back to offline cached snapshots when off-campus.
- **Accurate Array & Pipeline Tracking**: Parses `Hold_Types` to separate true dependency holds (`H`) from queued (`Q`) array subjobs, chains `afterany`/`afterok` multi-leg pipelines, and surfaces scheduler `estimated.start_time` and target vnodes.
- **Dual GPU Pool Headroom (`<= 2h` vs `12h`)**: Side-by-side counts for `H200`, `H100`, `A100`, `L40S`, `RP6000`, and `V100` verified against `>= 4` free CPUs and `>= 31 GiB` free RAM per GPU (excluding reserved/offline nodes), with one-click copy of recommended `#PBS -l` headers.
- **14-Day Decayed Fairshare Ledger**: Tracks `resources_used.fs_usage` (`walltime_minutes * ncpus`) with a 3.5-day rolling half-life in `~/Library/Application Support/KatanaBar/fs_usage_ledger.json`.
- **Quotas, Live Log Tail & Native Notifications**: Monitors `$HOME` (`15 GB`) and `/srv/scratch/$USER` (`128 GB`), previews `.live.log` / `.o*` tails, and notifies on start (`Q -> R`), completion (`Exit 0`), checkpoint handoff (`Exit 75`), or failures. Automatically adapts to English or Simplified Chinese system locales.
- **Optional Local GPU Server Companion (Off by Default)**: If you also run a local Linux/WSL2 GPU workstation, enable it in Settings and optionally deploy the bundled stdlib-only sequential queue script [`Plugins/wgq`](Plugins/wgq).

---

## CLI Reference

```bash
katanabar --advisor         # Instant pre-submission summary (reuses <=90s local cache)
katanabar --advisor --live  # Force live SSH refresh
katanabar --advisor-json    # Machine-readable JSON output for scripts/agents
katanabar --refresh         # Wake the menu bar app to refresh right after qsub/qdel
```

---

## Building From Source

Requires macOS 14+ (Apple Silicon) and Swift 6 (Xcode or Command Line Tools). Icon generation uses `rsvg-convert` if available and falls back automatically to a zero-dependency native Swift CoreGraphics renderer.

```bash
bash Packaging/build_app.sh
open dist/KatanaBar.app
```

---

## Support

If KatanaBar saves you queue wait time or helps you grab H200s faster, consider buying me a coffee:

<a href="https://buymeacoffee.com/knatman">
  <img src="https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDC00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=111214" alt="Buy Me a Coffee" />
</a>

## License

[MIT License](LICENSE)
