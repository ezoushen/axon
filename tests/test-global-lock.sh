#!/bin/bash
# AXON global mutation lock tests

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AXON_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/test-framework.sh"
source "$AXON_DIR/lib/global-lock.sh"

TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
LOCK_FILE="$TEST_DIR/lock"
# Exercise the real dispatcher without taking the operator's machine-wide lock.
cp "$AXON_DIR/axon" "$TEST_DIR/axon"
cp -R "$AXON_DIR/lib" "$TEST_DIR/lib"
sed 's|/tmp/axon-global.lock|"$HOME/lock"|g' "$AXON_DIR/lib/global-lock.sh" > "$TEST_DIR/lib/global-lock.sh"
ln -s "$AXON_DIR/cmd" "$TEST_DIR/cmd"
ln -s "$AXON_DIR/config.example.yml" "$TEST_DIR/config.example.yml"
export HOME="$TEST_DIR"
cd "$TEST_DIR"

test_dispatcher() {
    axon_acquire_global_lock "$LOCK_FILE"
    local status=0
    ./axon context list >/dev/null
    ./axon deploy production --help >/dev/null
    ./axon config init --help >/dev/null
    [ ! -e "$HOME/.axon" ] || return 1

    AXON_GLOBAL_LOCK_HELD=1 ./axon config init --file blocked.yml >/dev/null 2>&1 || status=$?
    assert_equals 75 "$status" "inherited flags must not bypass the lock" || return 1
    [ ! -e blocked.yml ] || return 1
    status=0
    ./axon config init --file --help >/dev/null 2>&1 || status=$?
    assert_equals 75 "$status" "a filename is not a help request" || return 1
    [ ! -e ./--help ]
}

test_mutating_commands_are_classified() {
    local command
    for command in build push deploy run build-and-push restart sync delete install uninstall; do
        axon_command_mutates "$command" production || return 1
    done
    axon_command_mutates future-write-command || return 1
    axon_command_mutates config init || return 1
    axon_command_mutates env edit production || return 1

    local subcommand
    for subcommand in add use export import remove rm; do
        axon_command_mutates context "$subcommand" demo || return 1
    done
}

test_read_only_commands_do_not_lock() {
    local command
    for command in status logs health; do
        if axon_command_mutates "$command" production; then return 1; fi
    done
    if axon_command_mutates config validate; then return 1; fi
    local subcommand
    for subcommand in list ls current show validate; do
        if axon_command_mutates context "$subcommand" demo; then return 1; fi
    done
}

test_dotenv_cannot_change_command() {
    axon_acquire_global_lock "$LOCK_FILE"
    echo COMMAND=sync > .env.axon
    local output
    output=$(./axon -c config.example.yml logs production --dry-run 2>&1)
    rm .env.axon
    assert_contains "$output" "cmd/logs.sh"
}

test_context_storage() {
    ./axon context list >/dev/null
    [ ! -e "$HOME/.axon" ] || return 1
    ./axon context add demo config.example.yml >/dev/null
    [ -s "$HOME/.axon/contexts/demo.yml" ] && [ -s "$HOME/.axon/config" ]
}

test_unsafe_lock_file() {
    ln -s "$LOCK_FILE" "$TEST_DIR/link"
    if axon_acquire_global_lock "$TEST_DIR/link" 2>/dev/null; then return 1; fi
}

test_contending_mutation_is_rejected() {
    axon_acquire_global_lock "$LOCK_FILE"
    local status=0
    ./axon deploy production --dry-run >/dev/null 2>&1 || status=$?
    assert_equals 75 "$status" "dry runs also take the lock"
}

test_command_status_is_preserved() {
    local status=0
    ./axon deploy production >/dev/null 2>&1 || status=$?
    assert_equals 1 "$status" "missing configuration should still fail"
}

test_lock_releases_after_holder_crash() {
    local status=0
    (bash -c 'source "$1"; axon_acquire_global_lock "$2" || exit 1; kill -9 $$' \
        _ "$AXON_DIR/lib/global-lock.sh" "$LOCK_FILE"; exit $?) 2>/dev/null || status=$?
    assert_equals 137 "$status" "the holder must have acquired the lock before SIGKILL"
    axon_acquire_global_lock "$LOCK_FILE"
}

run_test "dispatcher blocks writes but allows reads and help" test_dispatcher
run_test "mutating commands are classified" test_mutating_commands_are_classified
run_test "read-only commands do not lock" test_read_only_commands_do_not_lock
run_test "dotenv cannot replace a command after lock classification" test_dotenv_cannot_change_command
run_test "read-only context calls leave storage alone until first save" test_context_storage
run_test "refuse symlink lock files" test_unsafe_lock_file
run_test "contending mutation is rejected" test_contending_mutation_is_rejected
run_test "command exit status is preserved" test_command_status_is_preserved
run_test "holder crash releases lock" test_lock_releases_after_holder_crash

print_summary
