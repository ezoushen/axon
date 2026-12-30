#!/bin/bash
# AXON dry-run tests

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AXON_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/test-framework.sh"

TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
# Run the real dispatcher against recording stubs, so a broken dry run is
# reported instead of building or deploying anything.
cp "$AXON_DIR/axon" "$TEST_DIR/axon"
cp -R "$AXON_DIR/lib" "$TEST_DIR/lib"
cp "$AXON_DIR/config.example.yml" "$TEST_DIR/axon.config.yml"
sed 's|/tmp/axon-global.lock|"$HOME/lock"|g' "$AXON_DIR/lib/global-lock.sh" > "$TEST_DIR/lib/global-lock.sh"
for dir in cmd setup; do
    mkdir "$TEST_DIR/$dir"
    for script in "$AXON_DIR/$dir"/*.sh; do
        printf '#!/bin/bash\necho "%s $*" >> "$HOME/calls"\n' "${script##*/}" > "$TEST_DIR/$dir/${script##*/}"
        chmod +x "$TEST_DIR/$dir/${script##*/}"
    done
done
export HOME="$TEST_DIR"
cd "$TEST_DIR"

calls() {
    [ ! -f calls ] || cut -d' ' -f1 calls | tr '\n' ' '
}

test_no_command_executes() {
    local command output
    for command in "run production" "run production --skip-git" "run production --sha abc1234 --force" \
        "build production" "push production" "deploy production" "build-and-push production" \
        "restart production" "sync production" "delete production" "status production" \
        "health production" "logs production" "install" "uninstall"; do
        rm -f calls
        output=$(./axon $command --dry-run 2>&1 </dev/null) || return 1
        assert_equals "" "$(calls)" "'$command --dry-run' must not execute a script" || return 1
        assert_contains "$output" "Would execute" "'$command --dry-run' must show a preview" || return 1
        if [[ "$output" == *"ompleted"* ]]; then
            echo "    '$command --dry-run' claims that it completed something"
            return 1
        fi
    done
}

test_run_previews_every_step() {
    local output
    output=$(./axon run production --sha abc1234 --force --no-cache --timeout 120 --dry-run 2>&1)
    assert_contains "$output" "cmd/build.sh\" --config $PWD/axon.config.yml production abc1234 --no-cache" || return 1
    assert_contains "$output" "cmd/push.sh\" --config $PWD/axon.config.yml production abc1234" || return 1
    assert_contains "$output" "cmd/deploy.sh\" --config $PWD/axon.config.yml --force --timeout 120 production"
}

test_all_server_previews_keep_the_order() {
    local output
    output=$(./axon install --dry-run 2>&1 | grep -o 'setup-[a-z-]*' | tr '\n' ' ')
    assert_equals "setup-local-machine setup-application-server setup-system-server " "$output" || return 1
    output=$(./axon uninstall --force --dry-run 2>&1 | grep -o 'uninstall-.*' | tr '\n' ' ')
    assert_equals "uninstall-system-server.sh\" --config $PWD/axon.config.yml --force uninstall-application-server.sh\" --config $PWD/axon.config.yml --force uninstall-local-machine.sh\" --force " "$output"
}

expect_calls() {
    local command=$1
    local expected=$2
    rm -f calls
    ./axon $command >/dev/null 2>&1 </dev/null || return 1
    assert_equals "$expected" "$(calls)" "'$command' must execute every step in order"
}

test_commands_execute_without_the_flag() {
    expect_calls "run production" "build.sh push.sh deploy.sh " || return 1
    expect_calls "build-and-push production" "build.sh push.sh " || return 1
    expect_calls "install" "setup-local-machine.sh setup-application-server.sh setup-system-server.sh " || return 1
    expect_calls "uninstall" "uninstall-system-server.sh uninstall-application-server.sh uninstall-local-machine.sh "
}

test_run_passes_no_cache_to_the_build() {
    rm -f calls
    ./axon run production --no-cache >/dev/null 2>&1 || return 1
    assert_equals "build.sh --config $PWD/axon.config.yml production --no-cache" "$(sed -n 1p calls)" || return 1
    assert_equals 1 "$(grep -c -e --no-cache calls)" "only the build takes --no-cache"
}

test_timeout_reaches_the_deploy_step() {
    local command
    for command in run deploy; do
        rm -f calls
        ./axon $command production --timeout 120 >/dev/null 2>&1 || return 1
        assert_equals "deploy.sh --config $PWD/axon.config.yml --timeout 120 production" "$(grep -e --timeout calls)" "$command --timeout" || return 1
    done
}

test_dotenv_cannot_set_the_timeout() {
    local output
    printf '%s=5000\n' TIMEOUT HEALTH_TIMEOUT AXON_HEALTH_TIMEOUT > .env
    output=$(./axon deploy production --timeout 120 --dry-run 2>&1)
    assert_contains "$output" "axon.config.yml --timeout 120 production" || return 1
    output=$(./axon deploy production --dry-run 2>&1)
    rm .env
    if [[ "$output" == *--timeout* ]]; then return 1; fi
}

test_invalid_timeout_stops_before_the_build() {
    local value output
    for value in abc 0 -5 10s 1.5 ""; do
        rm -f calls
        if output=$(./axon run production --timeout "$value" 2>&1); then return 1; fi
        assert_contains "$output" "whole number of seconds" "--timeout '$value'" || return 1
        assert_equals "" "$(calls)" "--timeout '$value' must not start the pipeline" || return 1
    done
    if output=$(./axon deploy production --timeout 2>&1); then return 1; fi
    assert_contains "$output" "whole number of seconds" "--timeout without a value"
}

run_test "dry runs execute nothing and claim no success" test_no_command_executes
run_test "run previews every step" test_run_previews_every_step
run_test "previews for all servers keep the order" test_all_server_previews_keep_the_order
run_test "commands without the flag still execute" test_commands_execute_without_the_flag
run_test "run passes --no-cache to the build" test_run_passes_no_cache_to_the_build
run_test "--timeout reaches the deploy step" test_timeout_reaches_the_deploy_step
run_test "a project .env cannot set the timeout" test_dotenv_cannot_set_the_timeout
run_test "an invalid --timeout stops before the build" test_invalid_timeout_stops_before_the_build

print_summary
