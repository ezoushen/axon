#!/bin/bash
# Exercise the CLI and both sides of its SSH boundary against a local Docker fixture.
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AXON_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/test-framework.sh"
setup_mocks
trap teardown_mocks EXIT
export HOME="$MOCK_DIR"
cd "$MOCK_DIR"
touch key
cat > axon.config.yml <<EOF
product: {name: app.test, type: docker}
environments: {prod: {}, staging: {}}
servers:
  application: {host: app.example.com, user: deploy, ssh_key: "$MOCK_DIR/key"}
EOF
cat > ssh <<'EOF'
#!/bin/bash
# As with SSH, run the remote command in a new shell with the caller's stdin.
exec bash -c "${!#}"
EOF
cat > docker <<'EOF'
#!/bin/bash
case "$1" in
    ps) cat "$HOME/names"; exit "${PS_STATUS:-0}" ;;
    logs)
        cat >/dev/null
        name=${!#}
        echo "$*" >> "$HOME/calls"
        if [ "$OVERLAP" = true ]; then
            touch "$HOME/start-$name"
            for ((i=0; i<100; i++)); do
                set -- "$HOME"/start-*
                [ "$#" -eq 2 ] && break
                sleep 0.02
            done
            [ "$#" -eq 2 ] || exit 3
        fi
        echo stdout
        echo stderr >&2
        [ "$name" != "$FAIL_NAME" ] ;;
    *) exit 2 ;;
esac
EOF
chmod +x ssh docker
cat > names <<'EOF'
app.test-staging-1700000001
app.test-prod-1700000002
app.test-prod-1700000000
app.test-prod-svc-job-1700000001
app.test-prod-svc-job-fast-1700000002
app.test-prod-east-1700000003
appXtest-prod-1700000004
app.test-web-prod-1700000005
EOF

run_logs() {
    : > calls
    "$AXON_DIR/axon" logs "$@" > output 2>&1
}

test_snapshot() {
    run_logs prod --lines 12 --since 1h
    assert_equals "app.test-prod-1700000002
app.test-prod-1700000000" "$(awk '{print $NF}' calls)"
    grep -qF -- '--tail 12' calls
    grep -qF -- '--since 1h' calls
    assert_contains "$(cat output)" "stderr"
}

test_all() {
    run_logs --all
    assert_equals "app.test-prod-1700000002
app.test-staging-1700000001
app.test-prod-1700000000" "$(awk '{print $NF}' calls)"
}

test_service() {
    run_logs prod job
    assert_equals "app.test-prod-svc-job-1700000001" "$(awk '{print $NF}' calls)"
    if run_logs prod absent; then return 1; fi
    [ ! -s calls ]
}

test_follow() {
    OVERLAP=true run_logs prod -f
    assert_equals 2 "$(grep -c -e ' -f ' -e ' --follow ' calls)"
    grep -qF '[app.test-prod-1700000000] stdout' output
    grep -qF '[app.test-prod-1700000002] stderr' output
}

test_failure() {
    local flag
    for flag in --follow --lines; do
        local args=("$flag")
        if [ "$flag" = --lines ]; then args+=(10); fi
        if FAIL_NAME=app.test-prod-1700000002 run_logs prod "${args[@]}"; then return 1; fi
        assert_equals 2 "$(wc -l < calls | tr -d ' ')"
    done
    if PS_STATUS=9 run_logs prod; then return 1; fi
    [ ! -s calls ]
}

test_dotenv_target() {
    printf '%s\n' ENVIRONMENT=staging LOGS_ALL=true LOG_SERVICE=job > .env.axon
    run_logs prod
    rm .env.axon
    assert_equals "app.test-prod-1700000002
app.test-prod-1700000000" "$(awk '{print $NF}' calls)"
}

test_ambiguous_environment() {
    sed 's/prod: {}/prod-svc-job: {}/' axon.config.yml > ambiguous.yml
    : > calls
    if "$AXON_DIR/axon" -c ambiguous.yml logs --all > output 2>&1; then return 1; fi
    grep -qF -- '-svc-' output
    [ ! -s calls ]
}

test_static_options() {
    sed 's/type: docker/type: static/' axon.config.yml > static.yml
    if "$AXON_DIR/axon" -c static.yml logs --all --lines '2 extra' > output 2>&1; then return 1; fi
    grep -qF -- '--lines must be' output
}

test_unsafe_args() {
    if run_logs prod --all; then return 1; fi
    if run_logs prod --lines '3 extra'; then return 1; fi
    if run_logs prod --since '1h extra'; then return 1; fi
    [ ! -s calls ]
}

run_test "snapshot includes each exact match and stderr" test_snapshot
run_test "all configured environments are ordered by timestamp" test_all
run_test "sidecar names must match exactly" test_service
run_test "follow streams concurrently with labels" test_follow
run_test "inventory and individual log errors reach the caller" test_failure
run_test "dotenv cannot override the requested log target" test_dotenv_target
run_test "ambiguous main and sidecar names are rejected" test_ambiguous_environment
run_test "static log delegation validates line count" test_static_options
run_test "reject conflicting flags and malformed log options" test_unsafe_args
print_summary
