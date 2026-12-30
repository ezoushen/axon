#!/bin/bash
# View logs for containers on Application Server
# Runs from LOCAL MACHINE and SSHs to Application Server
# Product-agnostic version - uses axon.config.yml

set -e

# Colors
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# Use current working directory for PRODUCT_ROOT (where config/Dockerfile live)
PRODUCT_ROOT="${PROJECT_ROOT:-$PWD}"

# Default configuration file (use exported CONFIG_FILE if set, otherwise default)
CONFIG_FILE="${CONFIG_FILE:-${PRODUCT_ROOT}/axon.config.yml}"
ENVIRONMENT=""
LOGS_ALL=false
FOLLOW=false
LINES="50"
SINCE=""
LOG_SERVICE=""

# Early product type detection - scan for -c/--config before full parsing
# This preserves $@ for delegation to static handler if needed
next_is_config=""
for arg in "$@"; do
    if [ "$next_is_config" = "1" ]; then
        CONFIG_FILE="$arg"
        next_is_config=""
        break
    fi
    if [ "$arg" = "-c" ] || [ "$arg" = "--config" ]; then
        next_is_config="1"
    fi
done

# Make CONFIG_FILE absolute if relative
if [[ "$CONFIG_FILE" != /* ]]; then
    CONFIG_FILE="${PRODUCT_ROOT}/${CONFIG_FILE}"
fi

# Check product type and delegate to static handler if needed
if [ -f "$CONFIG_FILE" ]; then
    source "$MODULE_DIR/lib/config-parser.sh"
    PRODUCT_TYPE=$(get_product_type "$CONFIG_FILE" 2>/dev/null || echo "docker")

    if [ "$PRODUCT_TYPE" = "static" ]; then
        # Delegate to static site logs handler with intact $@
        exec "$MODULE_DIR/cmd/logs-static.sh" "$@"
    fi
fi

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -c|--config)
            CONFIG_FILE="$2"
            shift 2
            ;;
        --all)
            LOGS_ALL=true
            shift
            ;;
        --follow|-f)
            FOLLOW=true
            shift
            ;;
        -n|--lines|--tail)
            LINES="$2"
            shift 2
            ;;
        --since)
            SINCE="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 <environment> [service] [OPTIONS] or $0 --all [OPTIONS]"
            echo ""
            echo "View container logs for a specific environment or all environments."
            echo ""
            echo "OPTIONS:"
            echo "  -c, --config FILE    Specify config file (default: axon.config.yml)"
            echo "  --all                View logs for all environments"
            echo "  -f, --follow         Follow log output (stream in real-time)"
            echo "  -n, --lines N        Number of lines to show (default: 50)"
            echo "  --tail N             Same as --lines"
            echo "  --since DURATION     Show logs since duration (e.g., 1h, 30m)"
            echo "  -h, --help           Show this help message"
            echo ""
            echo "Arguments:"
            echo "  environment          Specific environment to check logs for"
            echo "  service              (optional) Sidecar service name (e.g. scheduler, worker)"
            echo ""
            echo "Examples:"
            echo "  $0 production                # Last 50 lines per main container"
            echo "  $0 production scheduler      # All retained scheduler containers"
            echo "  $0 --all                     # Logs from all environments"
            echo "  $0 staging --follow          # Follow logs in real-time"
            echo "  $0 production --lines 100    # Last 100 lines"
            echo "  $0 staging --since 1h        # Logs from last hour"
            echo "  $0 --all --lines 20          # Last 20 lines per main container"
            exit 0
            ;;
        -*)
            echo -e "${RED}Error: Unknown option: $1${NC}"
            echo "Use --help for usage information"
            exit 1
            ;;
        *)
            # Positional argument
            if [ -z "$ENVIRONMENT" ]; then
                ENVIRONMENT="$1"
            elif [ -z "$LOG_SERVICE" ]; then
                LOG_SERVICE="$1"
            else
                echo -e "${RED}Error: Too many positional arguments${NC}"
                echo "Use --help for usage information"
                exit 1
            fi
            shift
            ;;
    esac
done

# Validate required arguments
if [ "$LOGS_ALL" = false ] && [ -z "$ENVIRONMENT" ]; then
    echo -e "${RED}Error: Environment is required (or use --all to view all environments)${NC}"
    echo "Use --help for usage information"
    exit 1
fi

# Conflict check
if [ "$LOGS_ALL" = true ] && [ -n "$ENVIRONMENT" ]; then
    echo -e "${RED}Error: Cannot specify both --all and a specific environment${NC}"
    echo "Use --help for usage information"
    exit 1
fi

# Make CONFIG_FILE absolute path if it's relative
if [[ "$CONFIG_FILE" != /* ]]; then
    CONFIG_FILE="${PRODUCT_ROOT}/${CONFIG_FILE}"
fi

# Validate config file exists
if [ ! -f "$CONFIG_FILE" ]; then
    echo -e "${RED}Error: Config file not found: $CONFIG_FILE${NC}"
    exit 1
fi

# Source libraries
source "$MODULE_DIR/lib/config-parser.sh"
source "$MODULE_DIR/lib/defaults.sh"
source "$MODULE_DIR/lib/extra-services.sh"

# Load product name
PRODUCT_NAME=$(parse_yaml_key "product.name" "")

if [ -z "$PRODUCT_NAME" ]; then
    echo -e "${RED}Error: Product name not configured${NC}"
    exit 1
fi

# Get Application Server SSH details
APPLICATION_SERVER_HOST=$(expand_env_vars "$(parse_yaml_key ".servers.application.host" "")")
APPLICATION_SERVER_USER=$(expand_env_vars "$(parse_yaml_key ".servers.application.user" "")")
APPLICATION_SERVER_SSH_KEY=$(parse_yaml_key ".servers.application.ssh_key" "")
APPLICATION_SERVER_SSH_KEY="${APPLICATION_SERVER_SSH_KEY/#\~/$HOME}"

if [ -z "$APPLICATION_SERVER_HOST" ]; then
    echo -e "${RED}Error: Application Server host not configured${NC}"
    exit 1
fi

if [ ! -f "$APPLICATION_SERVER_SSH_KEY" ]; then
    echo -e "${RED}Error: SSH key not found: $APPLICATION_SERVER_SSH_KEY${NC}"
    exit 1
fi

APP_SERVER="${APPLICATION_SERVER_USER}@${APPLICATION_SERVER_HOST}"

# Match only configured deployments, including when a product name is a prefix
# of another product on the same server.
AVAILABLE_ENVS=$(get_configured_environments "$CONFIG_FILE")
if [ -z "$AVAILABLE_ENVS" ]; then
    echo "Error: No environments configured in $CONFIG_FILE" >&2
    exit 1
fi
if [ "$LOGS_ALL" = true ]; then
    LOG_ENVS="$AVAILABLE_ENVS"
    ENV_DISPLAY="All Environments"
elif [[ " $AVAILABLE_ENVS " == *" $ENVIRONMENT "* && "$ENVIRONMENT" != *[[:space:]]* ]]; then
    LOG_ENVS="$ENVIRONMENT"
    ENV_DISPLAY="$ENVIRONMENT"
else
    echo "Error: Unknown environment '$ENVIRONMENT'. Available environments: $AVAILABLE_ENVS" >&2
    exit 1
fi

read -r -a environments <<< "$LOG_ENVS"
for env in "${environments[@]}"; do
    validate_main_prefix "$PRODUCT_NAME-$env"
done

# SSH passes its command through a remote shell. Restrict values to Docker
# duration/timestamp and tail syntax. Container names are checked by the selector.
if [[ "$LOG_SERVICE" == *[!a-zA-Z0-9_.-]* ]]; then
    echo "Error: Invalid service name" >&2
    exit 1
fi
if [[ ! "$LINES" =~ ^([0-9]+|all)$ || "$SINCE" == *[!a-zA-Z0-9.:+-]* ]]; then
    echo "Error: Invalid --lines or --since argument" >&2
    exit 1
fi

echo -e "${BLUE}Container Logs - ${PRODUCT_NAME} (${ENV_DISPLAY}) on ${APP_SERVER}${NC}"
CONTAINER_LIST=$(ssh -n -i "$APPLICATION_SERVER_SSH_KEY" -- "$APP_SERVER" "docker ps -a --format '{{.Names}}'")
CONTAINERS=$(select_log_containers "$PRODUCT_NAME" "$LOG_ENVS" "$LOG_SERVICE" <<< "$CONTAINER_LIST")
if [ -z "$CONTAINERS" ]; then
    echo "No container found for $PRODUCT_NAME ($ENV_DISPLAY)${LOG_SERVICE:+ service $LOG_SERVICE}" >&2
    exit 1
fi

# Run the whole series over one connection. Stream both output channels live,
# and allocate a terminal for interactive follow so Ctrl+C reaches the readers.
ssh_args=(-i "$APPLICATION_SERVER_SSH_KEY")
if [ "$FOLLOW" = true ] && [ -t 0 ] && [ -t 1 ]; then
    ssh_args+=(-t)
fi
remote_script=$(cat <<'REMOTE'
set -o pipefail
follow=$1
args=(--tail "$2")
[ -z "$3" ] || args+=(--since "$3")
shift 3
failed=0
pids=()
for name in "$@"; do
    if [ "$follow" = true ]; then
        (
            docker logs -f "${args[@]}" "$name" </dev/null 2>&1 |
                while IFS= read -r line || [ -n "$line" ]; do
                    printf '[%s] %s\n' "$name" "$line"
                done
        ) &
        pids+=("$!")
    else
        printf '\nContainer: %s\n' "$name"
        docker logs "${args[@]}" "$name" </dev/null || failed=1
    fi
done
for pid in "${pids[@]}"; do
    wait "$pid" || failed=1
done
exit "$failed"
REMOTE
)
exec ssh "${ssh_args[@]}" -- "$APP_SERVER" "bash -s -- '$FOLLOW' '$LINES' '$SINCE' ${CONTAINERS//$'\n'/ } <<'AXON_LOGS'
$remote_script
AXON_LOGS"
