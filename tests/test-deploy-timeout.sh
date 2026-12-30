#!/bin/bash
# AXON deploy --timeout tests: the real deploy.sh against a local stand-in server

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AXON_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/test-framework.sh"

export FAKE
FAKE=$(mktemp -d)
trap 'rm -rf "$FAKE"' EXIT
export HOME="$FAKE" PROJECT_ROOT="$FAKE" PATH="$FAKE/bin:$PATH"
mkdir -p "$FAKE/bin" "$FAKE/app" "$FAKE/etc/nginx/axon.d/upstreams" "$FAKE/etc/nginx/axon.d/sites"
touch "$FAKE/key" "$FAKE/app/.env"
printf 'include /etc/nginx/axon.d/%s/*.conf;\n' upstreams sites | sed "s|/etc/nginx|$FAKE/etc/nginx|" > "$FAKE/etc/nginx/nginx.conf"

# Run "remote" commands here, with the remote paths redirected into the test directory.
cat > "$FAKE/bin/ssh" <<'SH'
#!/bin/bash
while [ $# -gt 0 ]; do
    case "$1" in
        -O) exit 0 ;;
        -i|-o) shift 2 ;;
        *) break ;;
    esac
done
shift
redirect() { sed "s|/etc/nginx|$FAKE/etc/nginx|g; s|/tmp/timeout-test|$FAKE/timeout-test|g"; }
command=$(echo "$*" | redirect)
case "$command" in
    bash*) redirect | bash -c "$command" ;;
    *) bash -c "$command" </dev/null ;;
esac
SH
# Usage: scp -i <key> <file> <host>:/tmp/<name>
printf '#!/bin/bash\ncp "$3" "$FAKE/${4##*/}"\n' > "$FAKE/bin/scp"
# The container reports healthy from check number HEALTHY_AT.
cat > "$FAKE/bin/docker" <<'SH'
#!/bin/bash
echo "$*" >> "$FAKE/calls"
case "$1" in
    ps) [ ! -f "$FAKE/running" ] || cat "$FAKE/running" ;;
    run) echo "$*" | sed 's/.*--name \([^ ]*\).*/\1/' > "$FAKE/running" ;;
    port) echo 0.0.0.0:30500 ;;
    inspect)
        if [ "$(grep -c ^inspect "$FAKE/calls")" -ge "$HEALTHY_AT" ]; then echo healthy; else echo starting; fi
        ;;
esac
SH
cat > "$FAKE/bin/decomposerize" <<'SH'
#!/bin/bash
sed -n 's/.*container_name: *"*\([^" ]*\).*/docker run --name \1 image/p'
SH
printf '#!/bin/bash\nexec "$@"\n' > "$FAKE/bin/sudo"
printf '#!/bin/bash\necho active\n' > "$FAKE/bin/systemctl"
printf '#!/bin/bash\necho "test is successful"\n' > "$FAKE/bin/nginx"
chmod +x "$FAKE"/bin/*

# Usage: deploy <healthy-at-check> <max-retries> [deploy.sh options]
deploy() {
    export HEALTHY_AT=$1
    cat > "$FAKE/axon.config.yml" <<YAML
product: {name: timeout-test, type: docker}
registry:
  provider: docker_hub
  docker_hub: {username: example, access_token: none, namespace: example}
servers:
  system: {host: system.invalid, user: deploy, ssh_key: $FAKE/key}
  application: {host: app.invalid, user: deploy, ssh_key: $FAKE/key}
environments:
  staging: {env_path: $FAKE/app/.env, domain: staging.example.com}
health_check: {max_retries: $2, retry_interval: 1}
docker: {container_port: 3000, network_name: test}
YAML
    rm -f "$FAKE/calls" "$FAKE/running"
    shift 2
    "$AXON_DIR/cmd/deploy.sh" --config "$FAKE/axon.config.yml" "$@" staging > "$FAKE/output" 2>&1 </dev/null
}

test_config_limits_the_attempts() {
    if deploy 4 2; then return 1; fi
    assert_contains "$(cat "$FAKE/output")" "healthy after 2 attempts" || return 1
    assert_contains "$(cat "$FAKE/calls")" "^stop timeout-test-staging-"
}

test_timeout_extends_the_wait() {
    deploy 4 2 --timeout 20 || { tail -5 "$FAKE/output"; return 1; }
    assert_contains "$(cat "$FAKE/output")" "Health check passed" || return 1
    assert_contains "$(cat "$FAKE/output")" "Deployment completed successfully"
}

test_timeout_shortens_the_wait() {
    local start=$SECONDS
    if deploy 1000 60 --timeout 2; then return 1; fi
    [ $((SECONDS - start)) -lt 20 ] || return 1
    assert_contains "$(cat "$FAKE/output")" "healthy after 2 seconds" || return 1
    assert_contains "$(cat "$FAKE/calls")" "^stop timeout-test-staging-"
}

run_test "without --timeout the config limits the attempts" test_config_limits_the_attempts
run_test "--timeout can wait longer than the config" test_timeout_extends_the_wait
run_test "--timeout can give up earlier than the config" test_timeout_shortens_the_wait

print_summary
