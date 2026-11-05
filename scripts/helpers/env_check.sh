#!/bin/bash

#########################################
## DO NOT EXECUTE THIS SCRIPT DIRECTLY ##
#########################################

# Asks the operator a yes/no question. Defaults to "no".
_env_ask_approval() {
    local answer
    read -r -p "$1 [y/N]: " answer
    [[ "${answer,,}" == "y" || "${answer,,}" == "yes" ]]
}

# Runs a command with sudo unless already root
_env_sudo() {
    if [ "$EUID" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

# Ensures uv is installed. Install methods are tried from safest to least safe
# (apt -> pipx -> curl script) and EVERY method requires operator approval.
ensure_uv() {
    # pipx and the uv install script both place binaries in ~/.local/bin
    export PATH="$HOME/.local/bin:$PATH"

    command -v uv &>/dev/null && return 0

    echo "❌  uv is not installed. It manages the Python version and dependencies."

    # 1) apt (preferred: signed packages, updated by the system)
    if command -v apt-get &>/dev/null; then
        local apt_candidate
        apt_candidate=$(apt-cache policy uv 2>/dev/null | awk '/Candidate:/ {print $2}')
        if [ -n "$apt_candidate" ] && [ "$apt_candidate" != "(none)" ]; then
            if _env_ask_approval "📦  Install uv ($apt_candidate) with 'sudo apt-get install uv'?"; then
                _env_sudo apt-get install -y uv
                command -v uv &>/dev/null && return 0
                echo "⚠️  apt install did not provide uv."
            fi
        else
            echo "ℹ️  uv is not available from the apt repositories of this system."
        fi
    fi

    # 2) pipx
    if command -v pipx &>/dev/null; then
        if _env_ask_approval "📦  Install uv with 'pipx install uv'?"; then
            pipx install uv
            command -v uv &>/dev/null && return 0
            echo "⚠️  pipx install did not provide uv."
        fi
    else
        echo "ℹ️  pipx is not installed, skipping the pipx option."
    fi

    # 3) official install script (last resort: runs a remote script)
    if command -v curl &>/dev/null; then
        echo "⚠️  The last option downloads and runs a script from https://astral.sh/uv/install.sh"
        echo "    directly in your shell. Only continue if you trust this."
        if _env_ask_approval "🌐  Install uv with 'curl -LsSf https://astral.sh/uv/install.sh | sh'?"; then
            curl -LsSf https://astral.sh/uv/install.sh | sh
            command -v uv &>/dev/null && return 0
            echo "⚠️  The install script did not provide uv."
        fi
    else
        echo "ℹ️  curl is not installed, skipping the install script option."
    fi

    echo "☠️  uv is required but could not be installed. Install it manually"
    echo "    (https://docs.astral.sh/uv/getting-started/installation/) and re-run."
    exit 1
}

# Creates/updates the virtual environment from pyproject.toml + uv.lock and
# activates it. `uv sync` recreates the venv whenever its interpreter is
# missing or no longer matches the project's Python requirement, so the
# environment is always brought up to date.
# Dev tools (pytest, mypy, ...) are only installed when GWS_DEV is set.
#
# Usage: activate_venv [skip_sync]
#   skip_sync  "true" to only activate an already existing venv without
#              syncing (used by tmux panes started after the first sync).
#              Falls back to a full sync when no venv exists yet.
activate_venv() {
    if [ "${1:-false}" = "true" ] && [ -f "$DIR/.venv/bin/activate" ]; then
        echo "⚙️  Activating virtual environment..."
        source "$DIR/.venv/bin/activate"
        return 0
    fi

    ensure_uv

    # A venv not created by uv (e.g. legacy `python3 -m venv`) has no "uv ="
    # entry in pyvenv.cfg; rebuild it so uv owns it.
    if [ -f "$DIR/.venv/pyvenv.cfg" ] && ! grep -q '^uv = ' "$DIR/.venv/pyvenv.cfg"; then
        echo "♻️  Existing virtual environment was not created by uv. Rebuilding it..."
        rm -rf "${DIR:?}/.venv"
    fi

    echo "⚙️  Syncing virtual environment..."
    local sync_args=(--locked --project "$DIR")
    [ -z "${GWS_DEV:-}" ] && sync_args+=(--no-dev)

    if ! uv sync "${sync_args[@]}"; then
        echo "☠️  Failed to sync the virtual environment."
        exit 1
    fi

    echo "⚙️  Activating virtual environment..."
    source "$DIR/.venv/bin/activate"
}
