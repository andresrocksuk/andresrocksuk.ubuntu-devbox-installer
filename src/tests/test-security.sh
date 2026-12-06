#!/bin/bash

# Security Test Script for WSL Ubuntu DevBox Installer
# Verifies input validation, injection rejection, SSRF checks, and path traversal defenses.

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UTILS_DIR="$SCRIPT_DIR/../utils"

TEMP_DIR="$(mktemp -d)"
export LOG_DIR="$TEMP_DIR/logs"
mkdir -p "$LOG_DIR"

cleanup() {
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

source "$UTILS_DIR/logger.sh"
source "$UTILS_DIR/security-helpers.sh"

TESTS_PASSED=0
TESTS_FAILED=0

assert_pass() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "✅ PASS: $description"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo "❌ FAIL: $description (expected success, got non-zero)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_fail() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "❌ FAIL: $description (expected rejection, got exit 0)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    else
        echo "✅ PASS: $description"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi
}

echo "=========================================="
echo "Security Testing for WSL DevBox Installer"
echo "=========================================="
echo ""

# Create a minimal fake temp install dir with a marker script so run-installation.sh
# actually reaches validate_config_args() and NEVER executes real installations.
FAKE_TEMP_INSTALL_DIR="$TEMP_DIR/fake-install"
FAKE_LOG_DIR="$TEMP_DIR/win-logs"
FAKE_SOURCE_DIR="$TEMP_DIR/source"
MARKER_FILE="$TEMP_DIR/pwned-marker"
mkdir -p "$FAKE_TEMP_INSTALL_DIR" "$FAKE_LOG_DIR" "$FAKE_SOURCE_DIR"

cat > "$FAKE_TEMP_INSTALL_DIR/install.sh" << 'EOF'
#!/usr/bin/env bash
echo "SHOULD_NOT_EXECUTE_ON_INVALID_ARGS"
exit 0
EOF
chmod +x "$FAKE_TEMP_INSTALL_DIR/install.sh"

echo "--- 1. run-installation.sh argument injection rejection ---"
assert_fail "Reject semicolon command injection in --config" \
    bash "$UTILS_DIR/run-installation.sh" "$FAKE_TEMP_INSTALL_DIR" "testrun1" "$FAKE_LOG_DIR" "$FAKE_SOURCE_DIR" \
    "--config 'file.yaml; touch $MARKER_FILE'"

assert_fail "Reject semicolon command injection in --sections" \
    bash "$UTILS_DIR/run-installation.sh" "$FAKE_TEMP_INSTALL_DIR" "testrun2" "$FAKE_LOG_DIR" "$FAKE_SOURCE_DIR" \
    "--sections 'prerequisites; touch $MARKER_FILE'"

assert_fail "Reject command substitution in --config URL" \
    bash "$UTILS_DIR/run-installation.sh" "$FAKE_TEMP_INSTALL_DIR" "testrun3" "$FAKE_LOG_DIR" "$FAKE_SOURCE_DIR" \
    "--config 'https://evil.example/\$(touch $MARKER_FILE)'"

assert_fail "Reject backtick command substitution in --config" \
    bash "$UTILS_DIR/run-installation.sh" "$FAKE_TEMP_INSTALL_DIR" "testrun4" "$FAKE_LOG_DIR" "$FAKE_SOURCE_DIR" \
    "--config '\`touch $MARKER_FILE\`'"

assert_fail "Reject unknown/malicious CLI flag in config args" \
    bash "$UTILS_DIR/run-installation.sh" "$FAKE_TEMP_INSTALL_DIR" "testrun5" "$FAKE_LOG_DIR" "$FAKE_SOURCE_DIR" \
    "--evil-flag value"

if [ -e "$MARKER_FILE" ]; then
    echo "❌ FAIL: Injection payload executed and created marker file!"
    TESTS_FAILED=$((TESTS_FAILED + 1))
else
    echo "✅ PASS: No injection payload executed"
    TESTS_PASSED=$((TESTS_PASSED + 1))
fi

echo ""
echo "--- 2. security-helpers.sh URL validation & SSRF protection ---"
assert_pass "Allow legitimate GitHub HTTPS URL" \
    validate_and_sanitize_url "https://github.com/andresrocksuk/andresrocksuk.ubuntu-devbox-installer"

assert_pass "Allow release URL with 1.10.x version in path (regression test)" \
    validate_and_sanitize_url "https://releases.hashicorp.com/terraform/1.10.5/terraform_1.10.5_linux_amd64.zip"

assert_fail "Reject javascript: scheme" \
    validate_and_sanitize_url "javascript:alert(1)"

assert_fail "Reject file:// scheme" \
    validate_and_sanitize_url "file:///etc/passwd"

assert_fail "Reject localhost SSRF URL" \
    validate_and_sanitize_url "http://localhost:8080/admin"

assert_fail "Reject 127.0.0.1 loopback SSRF URL" \
    validate_and_sanitize_url "http://127.0.0.1/secret"

assert_fail "Reject RFC1918 10.0.0.0/8 host SSRF URL" \
    validate_and_sanitize_url "http://10.0.0.1/internal"

assert_fail "Reject cloud metadata 169.254.169.254 SSRF URL" \
    validate_and_sanitize_url "http://169.254.169.254/latest/meta-data/"

assert_fail "Reject IPv6 loopback [::1] SSRF URL" \
    validate_and_sanitize_url "http://[::1]:8080/"

assert_fail "Reject URL containing shell metacharacters" \
    validate_and_sanitize_url 'https://example.com/a;rm -rf /'

assert_fail "Reject URL containing command substitution" \
    validate_and_sanitize_url 'https://example.com/$(whoami)'

echo ""
echo "--- 3. security-helpers.sh file path, command, and package validation ---"
assert_pass "Allow valid absolute file path" \
    validate_file_path "/usr/local/bin/tool" false

assert_fail "Reject relative path when allow_relative=false" \
    validate_file_path "relative/path" false

assert_pass "Allow valid relative path when allow_relative=true" \
    validate_file_path "custom-software/taskfile/install.sh" true

assert_fail "Reject directory traversal (../) in file path" \
    validate_file_path "/tmp/../etc/passwd" false

assert_fail "Reject shell metacharacters in file path" \
    validate_file_path "/tmp/file;whoami" false

assert_pass "Allow valid command name" \
    validate_command_name "docker-compose"

assert_fail "Reject shell injection in command name" \
    validate_command_name "docker;id"

assert_pass "Allow valid package name" \
    validate_package_name "golang-go"

assert_fail "Reject shell injection in package name" \
    validate_package_name "git && whoami"

echo ""
echo "--- 4. Secure temporary directory permissions ---"
secure_dir="$(create_secure_temp_dir "sectest")"
if [ -d "$secure_dir" ] && [ "$(stat -c '%a' "$secure_dir")" = "700" ]; then
    echo "✅ PASS: create_secure_temp_dir creates mode 700 directory"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "❌ FAIL: create_secure_temp_dir permissions mismatch"
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi
rm -rf "$secure_dir"

echo ""
echo "=========================================="
echo "Security Test Results: $TESTS_PASSED passed, $TESTS_FAILED failed"
echo "=========================================="

if [ "$TESTS_FAILED" -gt 0 ]; then
    exit 1
fi

exit 0
