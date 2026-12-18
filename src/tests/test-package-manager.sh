#!/bin/bash

# test-package-manager.sh - Unit tests for apt/dpkg lock resilience in package-manager.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UTILS_DIR="$(cd "$SCRIPT_DIR/../utils" && pwd)"

TEST_DIR="$(mktemp -d)"
export LOG_DIR="$TEST_DIR/logs"
mkdir -p "$LOG_DIR"

cleanup() {
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

source "$UTILS_DIR/package-manager.sh"

TESTS_PASSED=0
TESTS_FAILED=0

run_test() {
    local name="$1"
    local fn="$2"
    echo "Running test: $name"
    if ( "$fn" ); then
        echo "✅ PASS: $name"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo "❌ FAIL: $name"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
    echo ""
}

# Test 1: Wall-clock jumps (date +%s leaping +8h) must NOT prematurely trigger force-release
test_wait_ignores_wall_clock_jumps() {
    local state_file="$TEST_DIR/t1_calls"
    local actions_file="$TEST_DIR/t1_actions"
    echo 0 > "$state_file"
    : > "$actions_file"

    APT_LOCK_POLL_INTERVAL=0
    APT_SYSTEMD_RUN_DIR="$TEST_DIR/systemd"
    mkdir -p "$APT_SYSTEMD_RUN_DIR"

    # Mock date +%s to jump forward +28800s (+8 hours) on every call
    date() {
        if [ "${1:-}" = "+%s" ]; then
            local c
            c=$(<"$state_file")
            echo $((1700000000 + c * 28800))
            return 0
        fi
        command date "$@"
    }

    sudo() {
        case "${1:-}" in
            fuser)
                local c
                c=$(<"$state_file")
                if [ "${2:-}" = "/var/lib/dpkg/lock" ]; then
                    c=$((c + 1))
                    echo "$c" > "$state_file"
                    # Held for first 3 checks, then released cleanly before monotonic timeout
                    if [ "$c" -le 3 ]; then
                        echo "4242"
                        return 0
                    fi
                fi
                return 1
                ;;
            kill|rm|systemctl|dpkg)
                echo "$*" >> "$actions_file"
                return 0
                ;;
            *)
                echo "$*" >> "$actions_file"
                return 0
                ;;
        esac
    }

    _wait_for_apt_locks 10

    if [ -s "$actions_file" ]; then
        echo "Unexpected recovery actions on wall-clock jump: $(cat "$actions_file")" >&2
        return 1
    fi
    return 0
}

# Test 2: Timeout stops background apt units, clears sibling lock holders across passes,
# does NOT remove lock files, and repairs dpkg non-interactively
test_timeout_clears_sibling_locks_and_repairs_dpkg() {
    local actions_file="$TEST_DIR/t2_actions"
    local killed_file="$TEST_DIR/t2_killed"
    : > "$actions_file"
    : > "$killed_file"

    APT_LOCK_POLL_INTERVAL=0
    APT_SYSTEMD_RUN_DIR="$TEST_DIR/systemd"
    mkdir -p "$APT_SYSTEMD_RUN_DIR"

    # Provide a stub systemctl in PATH so _stop_background_apt_services invokes it
    mkdir -p "$TEST_DIR/bin"
    printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/bin/systemctl"
    chmod +x "$TEST_DIR/bin/systemctl"
    PATH="$TEST_DIR/bin:$PATH"

    sudo() {
        case "${1:-}" in
            fuser)
                case "${2:-}" in
                    /var/lib/dpkg/lock-frontend)
                        if ! grep -qx "1250" "$killed_file"; then
                            echo "1250"
                            return 0
                        fi
                        return 1
                        ;;
                    /var/lib/dpkg/lock)
                        if ! grep -qx "3288" "$killed_file"; then
                            echo "3288"
                            return 0
                        fi
                        return 1
                        ;;
                    *)
                        return 1
                        ;;
                esac
                ;;
            kill)
                echo "$*" >> "$actions_file"
                # PID 1250 exits on TERM; child PID 3288 only exits on KILL
                if [ "${2:-}" = "-TERM" ] && [ "${3:-}" = "1250" ]; then
                    echo "1250" >> "$killed_file"
                elif [ "${2:-}" = "-KILL" ] && [ "${3:-}" = "3288" ]; then
                    echo "3288" >> "$killed_file"
                fi
                return 0
                ;;
            *)
                echo "$*" >> "$actions_file"
                return 0
                ;;
        esac
    }

    # Timeout=0 triggers immediate recovery path without sleeping
    _wait_for_apt_locks 0

    grep -q "systemctl stop apt-daily.service apt-daily-upgrade.service unattended-upgrades.service" "$actions_file"
    grep -q "kill -TERM 1250" "$actions_file"
    grep -q "kill -TERM 3288" "$actions_file"
    grep -q "kill -KILL 3288" "$actions_file"
    grep -q "dpkg --configure -a --force-confdef --force-confold" "$actions_file"
    if grep -q "^rm " "$actions_file"; then
        echo "Must not delete dpkg lock files: $(cat "$actions_file")" >&2
        return 1
    fi
    return 0
}

# Test 3: safe_apt_update and safe_apt_install pass native DPkg::Lock::Timeout to apt-get
test_safe_apt_passes_dpkg_lock_timeout() {
    local apt_calls="$TEST_DIR/t3_apt_calls"
    : > "$apt_calls"

    APT_LOCK_WAIT_TIMEOUT=90

    sudo() {
        if [ "${1:-}" = "fuser" ]; then
            return 1
        fi
        echo "$*" >> "$apt_calls"
        return 0
    }

    safe_apt_update
    safe_apt_install zsh jq

    grep -q -- "-E apt-get -o DPkg::Lock::Timeout=90 update -qq" "$apt_calls"
    grep -q -- "-E apt-get -o DPkg::Lock::Timeout=90 install -y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold zsh jq" "$apt_calls"
    return 0
}

# Test 4: parse_github_release_tag and parse_github_release_asset_url handle both compact and pretty JSON
test_parse_github_release_json() {
    local compact_json='{"tag_name":"v1.13.12","assets":[{"name":"tofu_1.13.12_linux_amd64.zip","browser_download_url":"https://github.com/opentofu/opentofu/releases/download/v1.13.12/tofu_1.13.12_linux_amd64.zip"},{"name":"tofu_1.13.12_linux_arm64.zip","browser_download_url":"https://github.com/opentofu/opentofu/releases/download/v1.13.12/tofu_1.13.12_linux_arm64.zip"}],"body":"### SECURITY ADVISORIES:\r\n- Resolved CVE"}'
    local pretty_json
    pretty_json=$(cat <<'EOF'
{
  "tag_name": "v1.13.12",
  "assets": [
    {
      "name": "tofu_1.13.12_linux_amd64.zip",
      "browser_download_url": "https://github.com/opentofu/opentofu/releases/download/v1.13.12/tofu_1.13.12_linux_amd64.zip"
    }
  ],
  "body": "### SECURITY ADVISORIES:\r\n- Resolved CVE"
}
EOF
)

    local tag url
    tag=$(parse_github_release_tag "$compact_json")
    url=$(parse_github_release_asset_url "$compact_json" 'tofu_.*_linux_amd64\.zip$')
    [ "$tag" = "v1.13.12" ] || return 1
    [ "$url" = "https://github.com/opentofu/opentofu/releases/download/v1.13.12/tofu_1.13.12_linux_amd64.zip" ] || return 1

    tag=$(parse_github_release_tag "$pretty_json")
    url=$(parse_github_release_asset_url "$pretty_json" 'tofu_.*_linux_amd64\.zip$')
    [ "$tag" = "v1.13.12" ] || return 1
    [ "$url" = "https://github.com/opentofu/opentofu/releases/download/v1.13.12/tofu_1.13.12_linux_amd64.zip" ] || return 1

    # Also verify fallback regex parser when jq is unavailable
    command_exists() {
        [ "$1" != "jq" ] && command -v "$1" >/dev/null 2>&1
    }
    tag=$(parse_github_release_tag "$compact_json")
    url=$(parse_github_release_asset_url "$compact_json" 'tofu_.*_linux_amd64\.zip$')
    [ "$tag" = "v1.13.12" ] || return 1
    [ "$url" = "https://github.com/opentofu/opentofu/releases/download/v1.13.12/tofu_1.13.12_linux_amd64.zip" ] || return 1
    return 0
}

echo "===================================="
echo "Package Manager Lock Resilience Tests"
echo "===================================="

run_test "Wall-clock jumps do not trigger premature lock timeout" test_wait_ignores_wall_clock_jumps
run_test "Timeout stops apt-daily, clears sibling locks, and repairs dpkg" test_timeout_clears_sibling_locks_and_repairs_dpkg
run_test "safe_apt_update/install pass DPkg::Lock::Timeout to apt-get" test_safe_apt_passes_dpkg_lock_timeout
run_test "GitHub release JSON parser handles compact and pretty JSON" test_parse_github_release_json

echo "===================================="
echo "Results: $TESTS_PASSED passed, $TESTS_FAILED failed"
echo "===================================="

[ "$TESTS_FAILED" -eq 0 ]
