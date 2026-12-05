#!/usr/bin/env bash
set -euo pipefail

REPO="${KATANABAR_REPO:-Cui-Owen/KatanaBar}"
APP_NAME="KatanaBar"
SKILL_NAME="unsw-katana-hpc"

APP_DIR="/Applications"
BIN_DIR="${HOME}/.local/bin"
SKILL_ONLY=0
NO_SKILL=0
FROM_SOURCE=0
AGENTS_SPEC="auto"

usage() {
    cat <<'EOF'
KatanaBar + UNSW Katana HPC Skill Installer

Usage:
  bash install.sh [options]
  curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash
  curl -fsSL https://raw.githubusercontent.com/Cui-Owen/KatanaBar/main/install.sh | bash -s -- --skill-only

Options:
  --from-source         Build KatanaBar.app locally with Swift instead of downloading a Release
  --skill-only          Install only the unsw-katana-hpc AI agent skill (works on macOS/Linux)
  --no-skill            Install only KatanaBar.app and the katanabar CLI symlink
  --agents <list>       Target agent skill dirs: auto (default), all, or comma-separated
                        subset of: antigravity, agents, claude, cursor
  --app-dir <path>      Destination directory for KatanaBar.app (default: /Applications)
  --bin-dir <path>      Destination directory for the katanabar CLI symlink (default: ~/.local/bin)
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --from-source)  FROM_SOURCE=1; shift ;;
        --skill-only)   SKILL_ONLY=1; shift ;;
        --no-skill)     NO_SKILL=1; shift ;;
        --agents)       AGENTS_SPEC="${2:-auto}"; shift 2 ;;
        --app-dir)      APP_DIR="${2:-/Applications}"; shift 2 ;;
        --bin-dir)      BIN_DIR="${2:-${HOME}/.local/bin}"; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        *)              echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

# Detect whether we are running from inside a local clone of KatanaBar
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

LOCAL_REPO=""
if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/Package.swift" && -d "${SCRIPT_DIR}/skills/${SKILL_NAME}" ]]; then
    LOCAL_REPO="${SCRIPT_DIR}"
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

download_repo_archive() {
    if [[ -n "${LOCAL_REPO}" ]]; then
        return 0
    fi
    echo "Fetching ${REPO} (main)..."
    curl -fsSL "https://github.com/${REPO}/archive/refs/heads/main.tar.gz" -o "${TMP_DIR}/repo.tar.gz"
    tar -xzf "${TMP_DIR}/repo.tar.gz" -C "${TMP_DIR}"
    LOCAL_REPO="$(find "${TMP_DIR}" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
}

install_macos_app() {
    if [[ "$(uname -s)" != "Darwin" ]]; then
        echo "Note: KatanaBar.app is macOS-only. Skipping desktop app installation on $(uname -s)."
        return 0
    fi

    local src_app=""

    if [[ "${FROM_SOURCE}" -eq 0 ]]; then
        local release_url="https://github.com/${REPO}/releases/latest/download/${APP_NAME}-macos-arm64.zip"
        echo "[1/3] Downloading latest prebuilt ${APP_NAME} release..."
        if curl -fsSL "${release_url}" -o "${TMP_DIR}/${APP_NAME}.zip" 2>/dev/null; then
            ditto -xk "${TMP_DIR}/${APP_NAME}.zip" "${TMP_DIR}/unpacked"
            if [[ -d "${TMP_DIR}/unpacked/${APP_NAME}.app" ]]; then
                src_app="${TMP_DIR}/unpacked/${APP_NAME}.app"
            fi
        else
            echo "No prebuilt release archive found yet; falling back to local source build..."
            FROM_SOURCE=1
        fi
    fi

    if [[ "${FROM_SOURCE}" -eq 1 || -z "${src_app}" ]]; then
        download_repo_archive
        if [[ -d "${LOCAL_REPO}/dist/${APP_NAME}.app" && "${FROM_SOURCE}" -eq 0 ]]; then
            src_app="${LOCAL_REPO}/dist/${APP_NAME}.app"
        else
            echo "[1/3] Building ${APP_NAME}.app from source..."
            bash "${LOCAL_REPO}/Packaging/build_app.sh"
            src_app="${LOCAL_REPO}/dist/${APP_NAME}.app"
        fi
    fi

    echo "[2/3] Installing ${APP_NAME}.app into ${APP_DIR}..."
    mkdir -p "${APP_DIR}" "${BIN_DIR}"
    local dest_app="${APP_DIR}/${APP_NAME}.app"

    # Stop any running instance cleanly before replacing the bundle
    pkill -x "${APP_NAME}" 2>/dev/null || true
    sleep 0.3

    rm -rf "${dest_app}"
    ditto "${src_app}" "${dest_app}"
    xattr -dr com.apple.quarantine "${dest_app}" 2>/dev/null || true

    ln -sf "${dest_app}/Contents/MacOS/${APP_NAME}" "${BIN_DIR}/katanabar"
    echo "  App installed: ${dest_app}"
    echo "  CLI linked:    ${BIN_DIR}/katanabar"

    if [[ ":${PATH}:" != *":${BIN_DIR}:"* ]]; then
        echo ""
        echo "  Add ${BIN_DIR} to your PATH (e.g. in ~/.zshrc):"
        echo "    export PATH=\"${BIN_DIR}:\$PATH\""
    fi
}

install_skill_to() {
    local target_root="$1"
    local label="$2"
    local src_skill="${LOCAL_REPO}/skills/${SKILL_NAME}"
    local dst_skill="${target_root}/${SKILL_NAME}"

    mkdir -p "${target_root}"
    rm -rf "${dst_skill}"
    cp -R "${src_skill}" "${dst_skill}"
    echo "  Installed skill (${label}): ${dst_skill}"
}

install_skills() {
    download_repo_archive
    echo "[3/3] Installing ${SKILL_NAME} AI agent skill..."

    local installed_count=0
    local targets=()

    if [[ "${AGENTS_SPEC}" == "all" ]]; then
        targets=("antigravity" "agents" "claude" "cursor")
    elif [[ "${AGENTS_SPEC}" == "auto" ]]; then
        [[ -d "${HOME}/.gemini/config" || -d "${HOME}/.gemini/antigravity" ]] && targets+=("antigravity")
        [[ -d "${HOME}/.agents" ]] && targets+=("agents")
        [[ -d "${HOME}/.claude" ]] && targets+=("claude")
        [[ -d "${HOME}/.cursor" ]] && targets+=("cursor")
        if [[ ${#targets[@]} -eq 0 ]]; then
            targets=("agents")
        fi
    else
        IFS=',' read -r -a targets <<< "${AGENTS_SPEC}"
    fi

    for t in "${targets[@]}"; do
        case "${t}" in
            antigravity)
                install_skill_to "${HOME}/.gemini/config/skills" "Antigravity"
                installed_count=$((installed_count + 1))
                ;;
            agents|codex)
                install_skill_to "${HOME}/.agents/skills" "Standard ~/.agents (Codex/Antigravity/OpenCode)"
                installed_count=$((installed_count + 1))
                ;;
            claude)
                install_skill_to "${HOME}/.claude/skills" "Claude Code"
                installed_count=$((installed_count + 1))
                ;;
            cursor)
                install_skill_to "${HOME}/.cursor/skills" "Cursor"
                installed_count=$((installed_count + 1))
                ;;
            *)
                echo "  Warning: unknown agent target '${t}', skipping." >&2
                ;;
        esac
    done

    if [[ "${installed_count}" -eq 0 ]]; then
        echo "  No agent skill directories were updated."
    fi
}

if [[ "${SKILL_ONLY}" -eq 0 ]]; then
    install_macos_app
fi

if [[ "${NO_SKILL}" -eq 0 ]]; then
    install_skills
fi

echo ""
echo "Installation complete!"
if [[ "${SKILL_ONLY}" -eq 0 && "$(uname -s)" == "Darwin" ]]; then
    echo "Next steps:"
    echo "  1. Ensure ~/.ssh/config has passwordless aliases for 'katana' and 'kdm'."
    echo "  2. Launch the menu bar app:  open \"${APP_DIR}/${APP_NAME}.app\""
    echo "  3. Test CLI integration:     \"${BIN_DIR}/katanabar\" --advisor"
fi
