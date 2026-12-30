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
    local command
    for command in "run production" "run production --skip-git" "run production --sha abc1234 --force" \
        "build production" "push production" "deploy production" "build-and-push production" \
        "restart production" "sync production" "delete production" "status production" \
        "health production" "logs production" "install" "uninstall"; do
        rm -f calls
        ./axon $command --dry-run >/dev/null 2>&1 </dev/null || return 1
        assert_equals "" "$(calls)" "'$command --dry-run' must not execute a script" || return 1
    done
}

test_run_previews_every_step() {
    local output
    output=$(./axon run production --sha abc1234 --force --dry-run 2>&1)
    assert_contains "$output" "cmd/build.sh\" --config $PWD/axon.config.yml production abc1234" || return 1
    assert_contains "$output" "cmd/push.sh\" --config $PWD/axon.config.yml production abc1234" || return 1
    assert_contains "$output" "cmd/deploy.sh\" --config $PWD/axon.config.yml --force production" || return 1
    if [[ "$output" == *"ompleted"* ]]; then return 1; fi
}

test_run_executes_without_the_flag() {
    rm -f calls
    ./axon run production >/dev/null 2>&1 || return 1
    assert_equals "build.sh push.sh deploy.sh " "$(calls)" "a real run must execute every step in order"
}

run_test "no command executes a script in a dry run" test_no_command_executes
run_test "run previews every step and claims no success" test_run_previews_every_step
run_test "run without the flag still executes" test_run_executes_without_the_flag

print_summary
