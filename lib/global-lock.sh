#!/bin/bash
# One exclusive lock for every state-changing AXON command on this host.

axon_command_mutates() {
    local command=$1
    shift

    # Early-exit handlers parse their own arguments. Only the first option
    # after their subcommand is unambiguously a help flag.
    case "$command" in
        context|config|env)
            case "${2:-}" in -h|--help) return 1 ;; esac
            ;;
    esac

    case "$command" in
        status|logs|health)
            return 1
            ;;
        config)
            case "${1:-}" in
                ""|validate) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        context)
            case "${1:-}" in
                ""|list|ls|current|show|validate) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        env)
            [ -n "${1:-}" ]
            ;;
        *)
            # Valid current and future top-level commands fail safe to locked.
            return 0
            ;;
    esac
}

# Hold fd 9 in the dispatcher for its lifetime, including all pipeline steps.
axon_acquire_global_lock() {
    local lock_file=$1
    local status=0

    # The fixed path is in a sticky, shared directory. Do not follow links
    # or open another user's file, a FIFO or a device.
    if [ ! -e "$lock_file" ] && [ ! -L "$lock_file" ]; then
        (umask 077; set -C; : > "$lock_file") 2>/dev/null || true
    fi
    if [ -L "$lock_file" ] || [ ! -f "$lock_file" ] || [ ! -O "$lock_file" ]; then
        echo "Error: Unsafe or unavailable AXON lock file: $lock_file" >&2
        return 1
    fi
    exec 9>>"$lock_file" || return 1
    if command -v flock >/dev/null 2>&1; then
        flock -n 9 || status=$?
        [ "$status" -ne 1 ] || status=75
    elif command -v lockf >/dev/null 2>&1; then
        lockf -s -t 0 9 || status=$?
    else
        echo "Error: AXON requires flock (Linux) or lockf (macOS) for mutating commands" >&2
        status=1
    fi

    if [ "$status" -ne 0 ]; then
        exec 9>&-
        if [ "$status" -eq 75 ]; then
            echo "Error: Another AXON mutating operation is already running on this machine" >&2
        fi
        return "$status"
    fi
}

axon_lock_if_mutating() {
    if axon_command_mutates "$@"; then
        axon_acquire_global_lock /tmp/axon-global.lock
    fi
}
