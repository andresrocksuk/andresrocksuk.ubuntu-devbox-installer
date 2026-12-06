#!/usr/bin/env bash

# verify-container-versions.sh
# Runs inside the built test container and echoes the version of every
# configured tool using its respective CLI command. Exits non-zero if any
# expected tool is missing or fails to report its version.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG_NAME="${1:-${INSTALL_CONFIG:-full-install.yaml}}"

if [ -f "$CONFIG_NAME" ]; then
    CONFIG_FILE="$CONFIG_NAME"
elif [ -f "$SRC_DIR/config-profiles/$CONFIG_NAME" ]; then
    CONFIG_FILE="$SRC_DIR/config-profiles/$CONFIG_NAME"
else
    echo "❌ Configuration file not found: $CONFIG_NAME" >&2
    exit 1
fi

# Prevent docker-autostart from blocking 30s in unprivileged container checks
export SKIP_DOCKER_AUTOSTART=1
export USER="${USER:-$(id -un)}"

# Load installed tool environments into PATH
for profile_script in \
    /etc/profile.d/azure-cli-extensions.sh \
    /etc/profile.d/python-user-bin.sh \
    /etc/profile.d/nix.sh \
    "$HOME/.nix-profile/etc/profile.d/nix.sh" \
    /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh; do
    if [ -f "$profile_script" ]; then
        # shellcheck disable=SC1090
        source "$profile_script" 2>/dev/null || true
    fi
done

if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
    eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)" 2>/dev/null || true
fi

export PATH="$HOME/.nix-profile/bin:$HOME/.local/bin:$HOME/.fzf/bin:/usr/local/go/bin:/usr/local/bin:$PATH"

PASSED=0
FAILED=0
FAILED_TOOLS=()

echo "=================================================================="
echo "DevBox Container Tooling Version Verification"
echo "Profile: $CONFIG_FILE"
echo "User:    $(id -un) (uid=$(id -u))"
echo "Arch:    $(uname -m)"
echo "=================================================================="
echo ""

check_tool_version() {
    local label="$1"
    shift
    local display_cmd="$*"
    local output

    if output=$("$@" 2>&1); then
        local first_line
        first_line="$(printf '%s\n' "$output" | grep -v '^[[:space:]]*$' | head -n 1)"
        echo "✅ [PASS] ${label}"
        echo "   Command: ${display_cmd}"
        echo "   Version: ${first_line:-<empty output>}"
        PASSED=$((PASSED + 1))
    else
        echo "❌ [FAIL] ${label}"
        echo "   Command: ${display_cmd}"
        echo "   Error:   $(printf '%s\n' "$output" | head -n 3 | tr '\n' ' ')"
        FAILED=$((FAILED + 1))
        FAILED_TOOLS+=("$label")
    fi
}

if ! command -v yq >/dev/null 2>&1; then
    echo "❌ yq is not installed; cannot parse $CONFIG_FILE" >&2
    exit 1
fi

echo "--- APT Packages ---"
apt_count=$(yq eval '.apt_packages | length' "$CONFIG_FILE" 2>/dev/null || echo 0)
[ "$apt_count" = "null" ] && apt_count=0

for ((i = 0; i < apt_count; i++)); do
    pkg_name=$(yq eval ".apt_packages[$i].name" "$CONFIG_FILE")
    cmd_name=$(yq eval ".apt_packages[$i].command // .apt_packages[$i].name" "$CONFIG_FILE")

    case "$cmd_name" in
        go)
            check_tool_version "$pkg_name" go version
            ;;
        unzip)
            check_tool_version "$pkg_name" unzip -v
            ;;
        zip)
            check_tool_version "$pkg_name" zip -v
            ;;
        *)
            check_tool_version "$pkg_name" "$cmd_name" --version
            ;;
    esac
done

echo ""
echo "--- Custom Software ---"
custom_count=$(yq eval '.custom_software | length' "$CONFIG_FILE" 2>/dev/null || echo 0)
[ "$custom_count" = "null" ] && custom_count=0

for ((i = 0; i < custom_count; i++)); do
    sw_name=$(yq eval ".custom_software[$i].name" "$CONFIG_FILE")
    ver_cmd=$(yq eval ".custom_software[$i].version_command // \"\"" "$CONFIG_FILE")
    ver_flag=$(yq eval ".custom_software[$i].version_flag // \"--version\"" "$CONFIG_FILE")

    case "$sw_name" in
        oh-my-zsh)
            if [ -d "$HOME/.oh-my-zsh" ]; then
                omz_rev=$(git -C "$HOME/.oh-my-zsh" rev-parse --short HEAD 2>/dev/null || echo "installed")
                echo "✅ [PASS] oh-my-zsh"
                echo "   Command: test -d ~/.oh-my-zsh && git -C ~/.oh-my-zsh rev-parse --short HEAD"
                echo "   Version: $omz_rev"
                PASSED=$((PASSED + 1))
            else
                echo "❌ [FAIL] oh-my-zsh ($HOME/.oh-my-zsh not found)"
                FAILED=$((FAILED + 1))
                FAILED_TOOLS+=("oh-my-zsh")
            fi
            ;;
        azure-devops-cli)
            check_tool_version "azure-devops-cli" az extension show --name azure-devops --query version -o tsv
            ;;
        nodejs-lts)
            check_tool_version "nodejs-lts (node)" node --version
            check_tool_version "nodejs-lts (npm)" npm --version
            ;;
        homebrew)
            if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
                check_tool_version "homebrew" /home/linuxbrew/.linuxbrew/bin/brew --version
            else
                check_tool_version "homebrew" brew --version
            fi
            ;;
        bat)
            if command -v bat >/dev/null 2>&1; then
                check_tool_version "bat" bat --version
            else
                check_tool_version "bat" batcat --version
            fi
            ;;
        docker-compose)
            check_tool_version "docker-compose" docker-compose version
            ;;
        k9s)
            check_tool_version "k9s" k9s version -s
            ;;
        tfsec)
            tfsec_ver=$(tfsec --version 2>&1 | grep -Eo 'v?[0-9]+\.[0-9]+\.[0-9]+' | tail -n 1 || true)
            if [ -n "$tfsec_ver" ]; then
                echo "✅ [PASS] tfsec"
                echo "   Command: tfsec --version"
                echo "   Version: $tfsec_ver"
                PASSED=$((PASSED + 1))
            else
                check_tool_version "tfsec" tfsec --version
            fi
            ;;
        *)
            if [ -n "$ver_cmd" ] && [ "$ver_cmd" != "null" ]; then
                # Split multi-word version flags safely (e.g. "version --client")
                read -r -a flag_parts <<< "$ver_flag"
                check_tool_version "$sw_name" "$ver_cmd" "${flag_parts[@]}"
            else
                check_tool_version "$sw_name" "$sw_name" --version
            fi
            ;;
    esac
done

echo ""
echo "--- System Python Packages ---"
sys_py_count=$(yq eval '.system_python_packages | length' "$CONFIG_FILE" 2>/dev/null || echo 0)
[ "$sys_py_count" = "null" ] && sys_py_count=0

for ((i = 0; i < sys_py_count; i++)); do
    py_name=$(yq eval ".system_python_packages[$i].name" "$CONFIG_FILE")
    check_tool_version "$py_name (system python)" "$py_name" --version
done

echo ""
echo "--- PowerShell Modules ---"
pwsh_count=$(yq eval '.powershell_modules | length' "$CONFIG_FILE" 2>/dev/null || echo 0)
[ "$pwsh_count" = "null" ] && pwsh_count=0

for ((i = 0; i < pwsh_count; i++)); do
    mod_name=$(yq eval ".powershell_modules[$i].name" "$CONFIG_FILE")
    mod_ver=$(DEVBOX_CHECK_MOD="$mod_name" pwsh -NoProfile -NonInteractive -Command \
        '(Get-Module -ListAvailable -Name $env:DEVBOX_CHECK_MOD | Select-Object -First 1).Version.ToString()' 2>/dev/null || true)
    if [ -n "$mod_ver" ]; then
        echo "✅ [PASS] PowerShell module: $mod_name"
        echo "   Command: pwsh -NoProfile -Command \"(Get-Module -ListAvailable -Name $mod_name | Select-Object -First 1).Version.ToString()\""
        echo "   Version: $mod_ver"
        PASSED=$((PASSED + 1))
    else
        echo "❌ [FAIL] PowerShell module: $mod_name (not found)"
        FAILED=$((FAILED + 1))
        FAILED_TOOLS+=("pwsh:$mod_name")
    fi
done

echo ""
echo "--- Nix Packages ---"
nix_count=$(yq eval '.nix_packages | length' "$CONFIG_FILE" 2>/dev/null || echo 0)
[ "$nix_count" = "null" ] && nix_count=0

if [ "$nix_count" -gt 0 ]; then
    check_tool_version "nix (profile list)" nix --extra-experimental-features "nix-command flakes" profile list
    local_flake_enabled=$(yq eval '.nix_packages[] | select(.flake.enabled == true and .flake.type == "local") | .flake.path' "$CONFIG_FILE" 2>/dev/null | head -n 1 || true)
    if [ "$local_flake_enabled" = "install.flake.nix" ]; then
        check_tool_version "nix flake: hello" hello --version
        check_tool_version "nix flake: figlet" figlet -v
    fi
fi

echo ""
echo "=================================================================="
echo "Verification Summary: ${PASSED} passed, ${FAILED} failed"
echo "=================================================================="

if [ "$FAILED" -gt 0 ]; then
    echo "Failed tools: ${FAILED_TOOLS[*]}" >&2
    exit 1
fi

exit 0
