#!/bin/bash
# Exercise Docker platform detection and static packaging without a live SSH server.
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/test-framework.sh"
source "$SCRIPT_DIR/../lib/config-parser.sh"

setup_mocks
trap teardown_mocks EXIT
CONFIG_FILE="$MOCK_DIR/axon.config.yml"
export APPLICATION_SERVER_HOST=app APPLICATION_SERVER_USER=deploy
cat > "$CONFIG_FILE" <<'YAML'
product:
  type: docker
  name: platform-test
registry:
  provider: docker_hub
  docker_hub:
    namespace: example
environments:
  staging: {}
servers:
  application:
    host: "${APPLICATION_SERVER_HOST}.example.com"
    user: "${APPLICATION_SERVER_USER}"
    ssh_key: "~/.ssh/build key"
YAML

test_detect_arm64() {
    touch "$MOCK_DIR/Dockerfile"
    mock_command_with_capture ssh 0 "$MOCK_DIR/args" aarch64
    cat > "$MOCK_DIR/docker" <<'DOCKER'
#!/bin/bash
if [ "$1" = build ]; then echo "$@" > "$PROJECT_ROOT/build-args"; fi
DOCKER
    chmod +x "$MOCK_DIR/docker"

    PROJECT_ROOT="$MOCK_DIR" "$SCRIPT_DIR/../cmd/build.sh" staging --skip-git >/dev/null
    local args
    args=$(cat "$MOCK_DIR/args")
    assert_contains "$args" "$HOME/.ssh/build key"
    assert_contains "$args" "deploy@app.example.com uname -m"
    assert_contains "$args" "BatchMode=yes"
    if [[ "$args" == *StrictHostKeyChecking=no* ]]; then return 1; fi
    assert_contains "$(cat "$MOCK_DIR/build-args")" " --platform linux/arm64"
    if grep -q -e --no-cache "$MOCK_DIR/build-args"; then return 1; fi
}

test_no_cache() {
    # The argument order that axon run and axon build use.
    PROJECT_ROOT="$MOCK_DIR" "$SCRIPT_DIR/../cmd/build.sh" --config "$CONFIG_FILE" staging abc1234 --no-cache >/dev/null || return 1
    assert_contains "$(cat "$MOCK_DIR/build-args")" "^build --no-cache "
}

test_legacy_user() {
    local config="$MOCK_DIR/legacy.yml"
    sed 's/    user:.*/    ssh_user: legacy/' "$CONFIG_FILE" > "$config"
    mock_command_with_capture ssh 0 "$MOCK_DIR/legacy-args" x86_64
    assert_equals linux/amd64 "$(get_application_server_arch "$config" 2>&1)"
    assert_contains "$(cat "$MOCK_DIR/legacy-args")" "legacy@app.example.com uname -m"
}

test_missing_host() {
    unset APPLICATION_SERVER_HOST
    local config="$MOCK_DIR/missing.yml"
    sed 's/}.example.com/}/' "$CONFIG_FILE" > "$config"
    mock_command_with_capture ssh 0 "$MOCK_DIR/missing-args" aarch64
    assert_equals linux/amd64 "$(get_application_server_arch "$config" 2>"$MOCK_DIR/warnings")"
    assert_contains "$(cat "$MOCK_DIR/warnings")" "not configured"
    assert_file_not_exists "$MOCK_DIR/missing-args"
}

test_failed_probe() {
    mock_command ssh 1 aarch64
    local platform
    platform=$(get_application_server_arch "$CONFIG_FILE" 2>"$MOCK_DIR/warnings")
    assert_equals linux/amd64 "$platform"
    assert_contains "$(cat "$MOCK_DIR/warnings")" "Could not detect"
}

test_static_site() {
    local config="$MOCK_DIR/static.yml"
    printf 'product:\n  type: static\n' > "$config"
    mock_command_with_capture ssh 0 "$MOCK_DIR/static-args" aarch64
    assert_equals linux/amd64 "$(get_application_server_arch "$config" 2>&1)"
    assert_file_not_exists "$MOCK_DIR/static-args"
}

test_static_archive() {
    # Keep test builds out of /tmp/static-build-*, where push finds real releases.
    cp -R "$SCRIPT_DIR/../lib" "$MOCK_DIR/lib"
    ln -s "$SCRIPT_DIR/../cmd" "$MOCK_DIR/cmd"
    cat >> "$MOCK_DIR/lib/defaults.sh" <<'SH'
get_build_archive_path() { echo "$PROJECT_ROOT/site.tar.gz"; }
SH
    cat > "$MOCK_DIR/static.yml" <<'YAML'
product:
  name: archive-test
  type: static
environments:
  staging:
    build_command: "true"
    build_output_dir: dist
YAML
    local dist="$MOCK_DIR/dist" archive="$MOCK_DIR/site.tar.gz"
    mkdir -p "$dist/.well-known"
    echo html > "$dist/index.html"
    echo proof > "$dist/.well-known/token"
    touch "$dist/._index.html" "$dist/.well-known/._token"
    unset COPYFILE_DISABLE
    if [[ "$OSTYPE" == darwin* ]]; then
        xattr -w com.example.axon test "$dist/index.html"
    fi

    PROJECT_ROOT="$MOCK_DIR" "$MOCK_DIR/cmd/build.sh" --config static.yml staging --skip-git >/dev/null
    assert_equals html "$(tar -xOzf "$archive" ./index.html)"
    assert_equals proof "$(tar -xOzf "$archive" ./.well-known/token)"
    # macOS tar hides AppleDouble entries in listings. Check the raw headers too.
    if gzip -dc "$archive" | LC_ALL=C grep -aE '\._|\.xattr\.' >/dev/null; then
        echo "Static archive contains AppleDouble files or extended attribute headers"
        return 1
    fi
}

run_test "Detect ARM64 using the configured SSH user, host and key" test_detect_arm64
run_test "Pass --no-cache to docker build" test_no_cache
run_test "Keep supporting ssh_user in older build configs" test_legacy_user
run_test "Skip SSH if the host variable is unset" test_missing_host
run_test "Ignore stdout from a failed SSH probe and warn" test_failed_probe
run_test "Skip SSH for static sites" test_static_site
run_test "Package site files without AppleDouble files or extended attributes" test_static_archive
print_summary
