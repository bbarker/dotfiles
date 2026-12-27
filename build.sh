#!/bin/sh

# A failed Home Manager activation must fail the installer. Without this,
# shell commands such as a killed Nix build were followed by a misleading
# successful-looking completion and an empty user profile.
set -eu

###### Functions #######

desiredSystem() {
    OS="$1"
    ARCH="$2"
    case "$OS" in
        Linux)
            case "$ARCH" in
                i686) echo "i686-linux" ;;
                x86_64) echo "x86_64-linux" ;;
                aarch64) echo "aarch64-linux" ;;
                *) echo "Unsupported architecture: $ARCH for Linux" >&2; exit 1 ;;
            esac ;;
        Darwin)
            case "$ARCH" in
                x86_64) echo "x86_64-darwin" ;;
                aarch64) echo "aarch64-darwin" ;;
                *) echo "Unsupported architecture: $ARCH for Darwin" >&2; exit 1 ;;
            esac ;;
        *)
            echo "Unsupported OS: $OS" >&2; exit 1 ;;
    esac
}

sed_i() {
    pattern="$1"
    shift
    for target in "$@"; do
        if [ -f "$target" ]; then
            if [ "$OS" = "Darwin" ]; then
                sed -i '' "$pattern" "$target"
            else
                sed -i "$pattern" "$target"
            fi
        fi
    done
}

cpu_count() {
    count=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
    if [ -z "$count" ] && command -v sysctl >/dev/null 2>&1; then
        count=$(sysctl -n hw.ncpu 2>/dev/null || true)
    fi
    case "$count" in
        ''|*[!0-9]*|0) echo 1 ;;
        *) echo "$count" ;;
    esac
}

memory_kib() {
    if [ -r /proc/meminfo ]; then
        awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo
    elif command -v sysctl >/dev/null 2>&1; then
        bytes=$(sysctl -n hw.memsize 2>/dev/null || true)
        case "$bytes" in
            ''|*[!0-9]*) echo 2097152 ;;
            *) echo $((bytes / 1024)) ;;
        esac
    else
        # Conservative fallback when the host does not expose memory details.
        echo 2097152
    fi
}

nix_config_has() {
    printf '%s\n' "${NIX_CONFIG:-}" | grep -Eq "^[[:space:]]*$1[[:space:]]*="
}

configure_nix_parallelism() {
    cpus=$(cpu_count)
    mem_kib=$(memory_kib)

    # Budget roughly 2 GiB for each concurrent Nix build and cap concurrent
    # jobs at four to avoid excessive I/O and evaluator overhead.
    jobs=$((mem_kib / 2097152))
    [ "$jobs" -lt 1 ] && jobs=1
    [ "$jobs" -gt "$cpus" ] && jobs=$cpus
    [ "$jobs" -gt 4 ] && jobs=4

    # Divide CPUs and memory among those jobs. This keeps a 1 GiB Pi at 1/1,
    # while allowing larger machines to use multiple cores per build.
    cores_by_cpu=$((cpus / jobs))
    cores_by_mem=$((mem_kib / jobs / 1048576))
    [ "$cores_by_cpu" -lt 1 ] && cores_by_cpu=1
    [ "$cores_by_mem" -lt 1 ] && cores_by_mem=1
    cores=$cores_by_cpu
    [ "$cores" -gt "$cores_by_mem" ] && cores=$cores_by_mem

    if ! nix_config_has max-jobs; then
        NIX_CONFIG="${NIX_CONFIG:-}
max-jobs = $jobs"
    fi
    if ! nix_config_has cores; then
        NIX_CONFIG="${NIX_CONFIG:-}
cores = $cores"
    fi
    export NIX_CONFIG
    echo "Detected Nix defaults: max-jobs=$jobs, cores=$cores (${cpus} CPUs, $((mem_kib / 1024)) MiB RAM). Explicit NIX_CONFIG values take precedence."
}

########################

# Yellow when the terminal can render it; piped output and NO_COLOR stay plain.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    WARN_ON=$(printf '\033[1;33m')
    WARN_OFF=$(printf '\033[0m')
else
    WARN_ON=""
    WARN_OFF=""
fi

warn_yellow() {
    printf '%s%s%s\n' "$WARN_ON" "$1" "$WARN_OFF"
}

# Inputs that cut a release almost daily. The checked-in lock deliberately
# freezes heavy inputs such as nixpkgs, but freezing these too leaves Claude
# Code weeks behind upstream, so refresh just them on every build.
FAST_MOVING_INPUTS="claude-code codex-cli-nix llm-agents"

refresh_fast_moving_inputs() {
    for fast_input in $FAST_MOVING_INPUTS; do
        # Nix 2.19 takes the input as a positional argument; older releases
        # only understand --update-input.
        if nix --extra-experimental-features "nix-command flakes" flake update "$fast_input" 2>/dev/null \
            || nix --extra-experimental-features "nix-command flakes" flake lock --update-input "$fast_input"; then
            echo "Refreshed fast-moving flake input: $fast_input"
        else
            echo "Warning: could not refresh flake input '$fast_input'; keeping the locked revision." >&2
        fi
    done
}

REPO_DIR=$(dirname -- "$0")
REPO_DIR=$(cd "$REPO_DIR" && pwd)
cd "$REPO_DIR" || { echo "couldn't cd to repository directory" >&2; exit 1; }
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git pull || echo "Warning: git pull failed, continuing..."
fi

OS="$(uname -s)"
ARCH_NAME="$(uname -m)"
if [ "$ARCH_NAME" = "arm64" ] && [ "$OS" = "Darwin" ]; then
    ARCH_NAME="aarch64"
fi
HOSTNAME="$(hostname)"
CURRENT_USER="${USER:-$(id -un)}"
CURRENT_HOME="${HOME:-/home/$CURRENT_USER}"

# Reuse a lock captured for this machine when one is available. This is
# especially important on a Raspberry Pi: resolving every input again can be
# slow, memory-intensive, and needlessly depends on GitHub being reachable.
LOCK_FILE="$REPO_DIR/flake_locks/flake-$ARCH_NAME-$OS-$HOSTNAME.lock"

# Say so before the build starts, rather than leaving the user to wonder why a
# package they expected to move stayed put.
if [ "${UPDATE_FLAKE_INPUTS:-0}" != "1" ] \
    && { [ -f "$LOCK_FILE" ] || [ -f "$CURRENT_HOME/.config/home-manager/flake.lock" ]; }; then
    warn_yellow "Warning: this build reuses the checked-in flake lock."
    warn_yellow "         nixpkgs, home-manager and most other inputs stay pinned at their"
    warn_yellow "         recorded revisions, so their packages will NOT be updated."
    if [ "${REFRESH_FAST_INPUTS:-1}" = "1" ]; then
        warn_yellow "         Only fast-moving inputs are refreshed: $FAST_MOVING_INPUTS"
    fi
    warn_yellow "         Run 'UPDATE_FLAKE_INPUTS=1 ./build.sh' to update every input."
fi

# Copy configuration files into user's home directory
cp -R .config "$HOME/"

# Ensure nix.conf exists and has experimental features enabled
NIX_CONF_DIR="$HOME/.config/nix"
NIX_CONF_FILE="$NIX_CONF_DIR/nix.conf"
mkdir -p "$NIX_CONF_DIR"
if [ -f "$NIX_CONF_FILE" ]; then
    echo "Found nix.conf"
    if ! grep -q "experimental-features" "$NIX_CONF_FILE"; then
        echo "experimental-features = nix-command flakes configurable-impure-env" >> "$NIX_CONF_FILE"
    fi
else
    echo "nix.conf not found; creating default."
    echo "experimental-features = nix-command flakes configurable-impure-env" > "$NIX_CONF_FILE"
fi

HOME_NIX_FILE="home-$ARCH_NAME-$OS-$HOSTNAME.nix"
HOME_NIX_FILE_PATH="$HOME/.config/home-manager/$HOME_NIX_FILE"
echo "Looking for $HOME_NIX_FILE_PATH"
if [ -f "$HOME_NIX_FILE_PATH" ]; then
    echo "Found $HOME_NIX_FILE"
    mv "$HOME_NIX_FILE_PATH" "$HOME/.config/home-manager/home.nix"
else
    echo "Custom config not found; using default home.nix."
fi

DESIRED_SYSTEM=$(desiredSystem "${OS}" "${ARCH_NAME}")
sed_i "s/SYSTEM_PLACEHOLDER/${DESIRED_SYSTEM}/g" "${HOME}/.config/home-manager/flake.nix" "${HOME}/.config/home-manager/home-common.nix"
echo "Substitution complete. The Nix system is now set to ${DESIRED_SYSTEM}."

# Match the NixOS release: GPU programs from an older nixpkgs cannot load the
# system's Mesa.
DESIRED_VERSION="26.11"
sed_i "s/NIX_VERSION_PLACEHOLDER/${DESIRED_VERSION}/g" "${HOME}/.config/home-manager/flake.nix"
echo "Substitution complete. The Nix version is now set to ${DESIRED_VERSION}."

# Adapt username and home directory for current user
sed_i "s/USER_PLACEHOLDER/${CURRENT_USER}/g; s/\"bbarker\"/\"${CURRENT_USER}\"/g" "${HOME}/.config/home-manager/flake.nix" "${HOME}/.config/home-manager/home.nix"
sed_i "s|HOME_DIR_PLACEHOLDER|${CURRENT_HOME}|g; s|/home/bbarker|${CURRENT_HOME}|g; s|/Users/bbarker|${CURRENT_HOME}|g" "${HOME}/.config/home-manager/home.nix"

case "$OS" in
    Linux*)
        NU_CONF_DIR="$HOME/.config/nushell"
        ;;
    Darwin*)
        NU_CONF_DIR="$HOME/Library/Application Support/nushell"
        ;;        
    *)
        echo "Unsupported operating system: $OS"
        exit 1
        ;;
esac
mkdir -p "$NU_CONF_DIR"
if [ -d "nu_config" ]; then
    cp nu_config/*.nu "$NU_CONF_DIR/"
fi

# Update flake inputs
cd "$HOME/.config/home-manager/" || { echo "couldn't cd to home-manager config dir"; exit 1; }
# Keep evaluation and activation within the host's CPU and memory budget.
configure_nix_parallelism
if [ -f "$LOCK_FILE" ]; then
    cp "$LOCK_FILE" ./flake.lock
    echo "Using checked-in flake lock: $LOCK_FILE"
fi

if [ "${UPDATE_FLAKE_INPUTS:-0}" = "1" ] || [ ! -f ./flake.lock ]; then
    if ! nix --extra-experimental-features "nix-command flakes" flake update; then
        if [ -f ./flake.lock ]; then
            echo "Warning: flake update failed; continuing with the existing lock file..." >&2
        else
            echo "Error: flake update failed and no lock file is available." >&2
            exit 1
        fi
    fi
else
    echo "Skipping flake update; using the checked-in lock (see the warning above)."
    if [ "${REFRESH_FAST_INPUTS:-1}" = "1" ]; then
        refresh_fast_moving_inputs
    fi
fi
cd "$REPO_DIR" || { echo "couldn't cd to REPO_DIR"; exit 1; }

if command -v home-manager >/dev/null 2>&1; then
    echo "home-manager is available in the PATH; switching."
    # --impure required for nixGL (GPU support on non-NixOS)
    home-manager --extra-experimental-features "nix-command flakes" switch --flake "$HOME/.config/home-manager#${CURRENT_USER}" -b backup --impure
else
    echo "home-manager is not available in the PATH; bootstrapping via flake."
    # --impure required for nixGL (GPU support on non-NixOS)
    nix --extra-experimental-features "nix-command flakes" run "github:nix-community/home-manager/release-${DESIRED_VERSION}" -- switch --flake "$HOME/.config/home-manager#${CURRENT_USER}" -b backup --impure
fi

mkdir -p "$REPO_DIR/flake_locks"
if [ -f "$HOME/.config/home-manager/flake.lock" ]; then
    cp "$HOME/.config/home-manager/flake.lock" "$REPO_DIR/flake_locks/flake-$ARCH_NAME-$OS-$HOSTNAME.lock"
fi

# Ensure Nix/Home-Manager profile binaries are in PATH for subsequent steps
for p in "$HOME/.nix-profile/bin" "/etc/profiles/per-user/$CURRENT_USER/bin" "/nix/var/nix/profiles/default/bin" "$HOME/.local/state/nix/profiles/profile/bin" "$HOME/.local/state/nix/profiles/home-manager/bin"; do
    if [ -d "$p" ]; then
        case ":$PATH:" in
            *":$p:"*) ;;
            *) PATH="$p:$PATH" ;;
        esac
    fi
done
export PATH
# shellcheck disable=SC1091
if [ -f "$HOME/.nix-profile/etc/profile.d/nix.sh" ]; then
    set +u
    . "$HOME/.nix-profile/etc/profile.d/nix.sh"
    set -u
elif [ -f "/nix/var/nix/profiles/default/etc/profile.d/nix.sh" ]; then
    set +u
    . "/nix/var/nix/profiles/default/etc/profile.d/nix.sh"
    set -u
fi
# shellcheck disable=SC1091
if [ -f "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh" ]; then
    set +u
    . "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh"
    set -u
fi

# Optional: Install helix grammars (non-blocking, headless)
export GIT_TERMINAL_PROMPT=0
if [ "$OS" = "Linux" ] && [ "$ARCH_NAME" = "aarch64" ]; then
    echo "Skipping optional Helix bulk grammar fetch on Raspberry Pi."
elif command -v hx >/dev/null 2>&1; then
    echo "Fetching and building Helix grammars (optional)..."
    hx --grammar fetch 2>/dev/null || true
    if command -v clang >/dev/null 2>&1 || command -v gcc >/dev/null 2>&1; then
        hx --grammar build 2>/dev/null || true
    elif command -v nix-shell >/dev/null 2>&1; then
        nix-shell -p clang --run "hx --grammar build" 2>/dev/null || true
    fi
elif command -v nix-shell >/dev/null 2>&1; then
    echo "Attempting Helix grammar fetch via nix-shell (optional)..."
    nix-shell -p helix clang --run "hx --grammar fetch && hx --grammar build" 2>/dev/null || true
fi

COB_QUERY_SRC="$HOME/.config/helix/runtime/grammars/sources/cobweb/queries"
COB_QUERY_DIR="$HOME/.config/helix/runtime/queries/cobweb"
if [ -d "$COB_QUERY_SRC" ]; then
    mkdir -p "$COB_QUERY_DIR"
    cp -r "$COB_QUERY_SRC/." "$COB_QUERY_DIR/" 2>/dev/null || true
fi

# Deploy Zed config: merge base settings with machine-local overrides
ZED_DEST="$HOME/.config/zed"
mkdir -p "$ZED_DEST"
if [ -d ".config/zed" ]; then
    cp -R .config/zed/. "$ZED_DEST/"
fi
ZED_BASE="$ZED_DEST/settings.json"
ZED_LOCAL="$ZED_DEST/settings.local.json"
if [ -f "$ZED_LOCAL" ] && [ -f "$ZED_BASE" ]; then
    if command -v jq >/dev/null 2>&1; then
        jq -s '.[0] * .[1]' "$ZED_BASE" "$ZED_LOCAL" > "$ZED_DEST/settings.json.tmp" && mv "$ZED_DEST/settings.json.tmp" "$ZED_BASE"
    elif command -v nix-shell >/dev/null 2>&1; then
        nix-shell -p jq --run "jq -s '.[0] * .[1]' '$ZED_BASE' '$ZED_LOCAL' > '$ZED_DEST/settings.json.tmp'" && mv "$ZED_DEST/settings.json.tmp" "$ZED_BASE"
    fi
fi

if command -v shellcheck >/dev/null 2>&1; then
    shellcheck build.sh
elif command -v nix-shell >/dev/null 2>&1; then
    nix-shell -p shellcheck --run "shellcheck build.sh"
fi

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git status
fi
