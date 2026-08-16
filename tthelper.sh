#!/bin/bash
set -eu

export DOCKER_BUILDKIT=1
IMAGE_REPO="mgagah21/ttmediabot"
IMAGE_TAG="${TTMB_TAG:-latest}"
IMAGE_NAME="${IMAGE_REPO}:${IMAGE_TAG}"
POT_PROVIDER_IMAGE="${TTMB_POT_IMAGE:-brainicism/bgutil-ytdlp-pot-provider:1.3.1-deno}"
POT_PROVIDER_CONTAINER="${TTMB_POT_CONTAINER:-ttmediabot-pot-provider}"
POT_PROVIDER_URL="${TTMB_POT_URL:-http://127.0.0.1:4416}"
POT_PROVIDER_BIND="${TTMB_POT_BIND:-127.0.0.1:4416:4416}"
POT_PROVIDER_ENABLED="${TTMB_POT_ENABLED:-0}"
POT_PROVIDER_ENV_EXPLICIT="${TTMB_POT_ENABLED+x}"
POT_PROVIDER_ENABLED_FILE=".pot-provider-enabled"
POT_PROVIDER_DISABLED_FILE=".pot-provider-disabled"
UPDATE_BUILDER_CONTAINER="${TTMB_UPDATE_CONTAINER:-ttmediabot-update-builder}"
TTMB_RUNTIME_CMD='rm -rf /tmp/* && pulseaudio --daemon --exit-idle-time=-1 >/tmp/ttmediabot-pulseaudio.stdout 2>/tmp/ttmediabot-pulseaudio.stderr || { cat /tmp/ttmediabot-pulseaudio.stderr; exit 1; } && sleep 2 && ./TTMediaBot.sh -c data/config.json --cache data/TTMediaBotCache.dat --log data/TTMediaBot.log'

command_exists() { command -v "$1" >/dev/null 2>&1; }

need_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run this script as root (use sudo)."
    exit 1
  fi
}

detect_os() {
  if [[ -f /etc/os-release ]]; then
    . /etc/os-release
    OS=$ID
  else
    echo "Unable to detect operating system."
    exit 1
  fi
}

install_docker() {
  if command_exists docker; then
    echo "Docker already installed."
    return
  fi
  echo "Installing Docker..."
  detect_os
  if [[ "$OS" == "debian" || "$OS" == "ubuntu" ]]; then
    apt-get update
    apt-get install -y ca-certificates curl gnupg lsb-release
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/${OS}/gpg" | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/${OS} \
      $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list >/dev/null
    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io
    systemctl enable docker
    systemctl start docker
    echo "Docker installed."
  else
    echo "Unsupported OS ($OS). Please install Docker manually."
    exit 1
  fi
}

ensure_docker_running() {
  if ! systemctl is-active --quiet docker; then
    echo "Starting Docker..."
    systemctl start docker
  fi
}

ensure_image_exists() {
  if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    echo "Image $IMAGE_NAME not found locally, pulling..."
    docker pull "$IMAGE_NAME"
  else
    echo "Image $IMAGE_NAME already available locally."
  fi
}

list_bot_container_names() {
  local NAME CONFIG_IMAGE
  while IFS= read -r NAME; do
    [[ -n "$NAME" ]] || continue
    CONFIG_IMAGE=$(docker container inspect --format '{{.Config.Image}}' "$NAME")
    if [[ "$CONFIG_IMAGE" == "$IMAGE_NAME" ]]; then
      printf '%s\n' "$NAME"
    fi
  done < <(docker ps -a --format '{{.Names}}')
}

get_image_id() {
  docker image inspect --format '{{.Id}}' "$1" 2>/dev/null || true
}

image_is_used_by_container() {
  local IMAGE_ID="$1"
  local CONTAINER_ID CONTAINER_IMAGE_ID
  while IFS= read -r CONTAINER_ID; do
    [[ -n "$CONTAINER_ID" ]] || continue
    CONTAINER_IMAGE_ID=$(docker container inspect --format '{{.Image}}' "$CONTAINER_ID")
    if [[ "$CONTAINER_IMAGE_ID" == "$IMAGE_ID" ]]; then
      return 0
    fi
  done < <(docker ps -aq)
  return 1
}

cleanup_replaced_image() {
  local OLD_IMAGE_ID="$1"
  local NEW_IMAGE_ID="$2"
  local DESCRIPTION="$3"

  if [[ -z "$OLD_IMAGE_ID" || "$OLD_IMAGE_ID" == "$NEW_IMAGE_ID" ]]; then
    return
  fi
  if image_is_used_by_container "$OLD_IMAGE_ID"; then
    echo "Keeping previous $DESCRIPTION image $OLD_IMAGE_ID because a container still uses it."
    return
  fi
  if docker image rm "$OLD_IMAGE_ID" >/dev/null; then
    echo "Removed unused previous $DESCRIPTION image $OLD_IMAGE_ID."
  else
    echo "Previous $DESCRIPTION image $OLD_IMAGE_ID is unused but could not be removed safely." >&2
  fi
}

pull_image() {
  local NEW_BOT_IMAGE_ID NEW_POT_IMAGE_ID OLD_IMAGE_ID CONTAINER_IMAGE_ID
  local -A OLD_BOT_IMAGE_IDS=()
  local -A OLD_POT_IMAGE_IDS=()
  OLD_IMAGE_ID=$(get_image_id "$IMAGE_NAME")
  if [[ -n "$OLD_IMAGE_ID" ]]; then
    OLD_BOT_IMAGE_IDS["$OLD_IMAGE_ID"]=1
  fi
  OLD_IMAGE_ID=$(get_image_id "$POT_PROVIDER_IMAGE")
  if [[ -n "$OLD_IMAGE_ID" ]]; then
    OLD_POT_IMAGE_IDS["$OLD_IMAGE_ID"]=1
  fi

  local -a BOT_NAMES=()
  local -A BOT_WAS_RUNNING=()
  local NAME
  mapfile -t BOT_NAMES < <(list_bot_container_names)
  for NAME in "${BOT_NAMES[@]}"; do
    BOT_WAS_RUNNING["$NAME"]=$(docker container inspect --format '{{.State.Running}}' "$NAME")
    CONTAINER_IMAGE_ID=$(docker container inspect --format '{{.Image}}' "$NAME")
    OLD_BOT_IMAGE_IDS["$CONTAINER_IMAGE_ID"]=1
  done

  local POT_NEEDED=0
  if pot_globally_enabled; then
    POT_NEEDED=1
  fi
  for NAME in "${BOT_NAMES[@]}"; do
    if pot_enabled_for_bot "./${NAME}"; then
      POT_NEEDED=1
      break
    fi
  done

  local POT_CAN_RECREATE=0
  local POT_WAS_RUNNING=false
  if [[ "$POT_NEEDED" -eq 1 ]] && docker container inspect "$POT_PROVIDER_CONTAINER" >/dev/null 2>&1; then
    local POT_CURRENT_IMAGE
    POT_CURRENT_IMAGE=$(docker container inspect --format '{{.Config.Image}}' "$POT_PROVIDER_CONTAINER")
    if [[ "$POT_CURRENT_IMAGE" == "$POT_PROVIDER_IMAGE" ]]; then
      POT_CAN_RECREATE=1
      POT_WAS_RUNNING=$(docker container inspect --format '{{.State.Running}}' "$POT_PROVIDER_CONTAINER")
      CONTAINER_IMAGE_ID=$(docker container inspect --format '{{.Image}}' "$POT_PROVIDER_CONTAINER")
      OLD_POT_IMAGE_IDS["$CONTAINER_IMAGE_ID"]=1
    else
      echo "Warning: '$POT_PROVIDER_CONTAINER' uses '$POT_CURRENT_IMAGE', so the helper will not replace it." >&2
    fi
  fi

  echo "Pulling image $IMAGE_NAME..."
  docker pull "$IMAGE_NAME"
  NEW_BOT_IMAGE_ID=$(get_image_id "$IMAGE_NAME")
  echo "Image $IMAGE_NAME is up to date."

  if [[ "$POT_NEEDED" -eq 1 ]]; then
    echo "Pulling PO Token Provider image $POT_PROVIDER_IMAGE..."
    docker pull "$POT_PROVIDER_IMAGE"
    NEW_POT_IMAGE_ID=$(get_image_id "$POT_PROVIDER_IMAGE")
    echo "PO Token Provider image $POT_PROVIDER_IMAGE is up to date."
    if [[ "$POT_CAN_RECREATE" -eq 1 ]]; then
      recreate_pot_provider "$POT_WAS_RUNNING" || return 1
    fi
    for OLD_IMAGE_ID in "${!OLD_POT_IMAGE_IDS[@]}"; do
      cleanup_replaced_image "$OLD_IMAGE_ID" "$NEW_POT_IMAGE_ID" "PO Token Provider"
    done
  else
    echo "PO Token Provider is disabled for all recreated bots; skipping its image pull and recreation."
  fi

  if [[ ${#BOT_NAMES[@]} -eq 0 ]]; then
    echo "No existing $IMAGE_NAME bot containers need to be recreated."
    for OLD_IMAGE_ID in "${!OLD_BOT_IMAGE_IDS[@]}"; do
      cleanup_replaced_image "$OLD_IMAGE_ID" "$NEW_BOT_IMAGE_ID" "TTMediaBot"
    done
    return
  fi

  local FAILURES=0
  for NAME in "${BOT_NAMES[@]}"; do
    if ! recreate_bot_container "$NAME" "${BOT_WAS_RUNNING[$NAME]}"; then
      ((FAILURES+=1))
    fi
  done

  for OLD_IMAGE_ID in "${!OLD_BOT_IMAGE_IDS[@]}"; do
    cleanup_replaced_image "$OLD_IMAGE_ID" "$NEW_BOT_IMAGE_ID" "TTMediaBot"
  done

  if [[ "$FAILURES" -ne 0 ]]; then
    echo "$FAILURES bot container(s) could not be recreated; their previous containers were restored when possible." >&2
    return 1
  fi
  echo "All bot containers now use the newly pulled image."
}

pot_globally_enabled() {
  case "${POT_PROVIDER_ENABLED,,}" in
    1|true|yes|on)
      return 0
      ;;
    0|false|no|off)
      return 1
      ;;
    *)
      echo "Invalid TTMB_POT_ENABLED value '$POT_PROVIDER_ENABLED'. Use 1/0, true/false, yes/no, or on/off." >&2
      exit 1
      ;;
  esac
}

pot_enabled_for_bot() {
  local BOT_DIR="$1"
  if [[ -n "$POT_PROVIDER_ENV_EXPLICIT" ]]; then
    pot_globally_enabled
    return
  fi
  if [[ -f "$BOT_DIR/$POT_PROVIDER_DISABLED_FILE" ]]; then
    return 1
  fi
  if [[ -f "$BOT_DIR/$POT_PROVIDER_ENABLED_FILE" ]]; then
    return 0
  fi
  pot_globally_enabled
}

ensure_pot_provider_image_exists() {
  if ! docker image inspect "$POT_PROVIDER_IMAGE" >/dev/null 2>&1; then
    echo "PO Token Provider image $POT_PROVIDER_IMAGE not found locally, pulling..."
    docker pull "$POT_PROVIDER_IMAGE"
  fi
}

create_pot_provider_container() {
  local START_CONTAINER="${1:-true}"
  local -a PROVIDER_ARGS=(
    --name "$POT_PROVIDER_CONTAINER"
    --init
    --restart unless-stopped
    --label "io.ttmediabot.component=pot-provider"
    -p "$POT_PROVIDER_BIND"
    "$POT_PROVIDER_IMAGE"
  )

  if [[ "$START_CONTAINER" == "true" ]]; then
    docker run -d "${PROVIDER_ARGS[@]}" >/dev/null
  else
    docker create "${PROVIDER_ARGS[@]}" >/dev/null
  fi
}

ensure_pot_provider() {
  ensure_pot_provider_image_exists

  if docker container inspect "$POT_PROVIDER_CONTAINER" >/dev/null 2>&1; then
    local CURRENT_IMAGE
    CURRENT_IMAGE=$(docker container inspect --format '{{.Config.Image}}' "$POT_PROVIDER_CONTAINER")
    if [[ "$CURRENT_IMAGE" != "$POT_PROVIDER_IMAGE" ]]; then
      echo "Container name '$POT_PROVIDER_CONTAINER' is already used by image '$CURRENT_IMAGE'." >&2
      echo "Set TTMB_POT_CONTAINER to another name or remove the conflicting container." >&2
      return 1
    fi

    if [[ "$(docker container inspect --format '{{.State.Running}}' "$POT_PROVIDER_CONTAINER")" != "true" ]]; then
      echo "Starting shared PO Token Provider container '$POT_PROVIDER_CONTAINER'..."
      docker start "$POT_PROVIDER_CONTAINER" >/dev/null
    else
      echo "Shared PO Token Provider container '$POT_PROVIDER_CONTAINER' is already running."
    fi
    return
  fi

  echo "Creating shared PO Token Provider container '$POT_PROVIDER_CONTAINER'..."
  if ! create_pot_provider_container true; then
    echo "Unable to create the PO Token Provider. Check whether $POT_PROVIDER_BIND is already in use." >&2
    return 1
  fi
  echo "Shared PO Token Provider is available at $POT_PROVIDER_URL."
}

recreate_pot_provider() {
  local WAS_RUNNING="$1"
  local BACKUP_CONTAINER="${POT_PROVIDER_CONTAINER}-ttmb-pull-backup"

  if docker container inspect "$BACKUP_CONTAINER" >/dev/null 2>&1; then
    echo "Cannot recreate the PO Token Provider because backup name '$BACKUP_CONTAINER' already exists." >&2
    return 1
  fi

  echo "Recreating shared PO Token Provider with the newly pulled image..."
  if [[ "$WAS_RUNNING" == "true" ]]; then
    docker stop "$POT_PROVIDER_CONTAINER" >/dev/null || return 1
  fi
  if ! docker rename "$POT_PROVIDER_CONTAINER" "$BACKUP_CONTAINER"; then
    if [[ "$WAS_RUNNING" == "true" ]]; then
      docker start "$POT_PROVIDER_CONTAINER" >/dev/null || true
    fi
    return 1
  fi

  if create_pot_provider_container "$WAS_RUNNING"; then
    if ! docker rm -f "$BACKUP_CONTAINER" >/dev/null; then
      echo "Provider was recreated, but backup container '$BACKUP_CONTAINER' could not be removed." >&2
      return 1
    fi
    echo "Shared PO Token Provider recreated successfully."
    return
  fi

  echo "Provider recreation failed; restoring the previous container." >&2
  docker rm -f "$POT_PROVIDER_CONTAINER" >/dev/null 2>&1 || true
  docker rename "$BACKUP_CONTAINER" "$POT_PROVIDER_CONTAINER"
  if [[ "$WAS_RUNNING" == "true" ]]; then
    docker start "$POT_PROVIDER_CONTAINER" >/dev/null
  fi
  return 1
}

configure_bot_pot() {
  local NAME="$1"
  local ACTION="$2"
  if [[ -z "$NAME" || -z "$ACTION" ]]; then
    echo "Usage: sudo $0 pot <folder_name> <on|off|status>"
    exit 1
  fi

  local BOT_DIR="./${NAME}"
  local ENABLED_FILE="$BOT_DIR/$POT_PROVIDER_ENABLED_FILE"
  local DISABLED_FILE="$BOT_DIR/$POT_PROVIDER_DISABLED_FILE"
  if [[ ! -d "$BOT_DIR" ]]; then
    echo "Folder '$BOT_DIR' not found."
    exit 1
  fi

  case "${ACTION,,}" in
    on)
      rm -f -- "$DISABLED_FILE"
      touch "$ENABLED_FILE"
      echo "PO Token Provider enabled for '$NAME'."
      ;;
    off)
      rm -f -- "$ENABLED_FILE"
      touch "$DISABLED_FILE"
      echo "PO Token Provider disabled for '$NAME'."
      ;;
    status)
      if pot_enabled_for_bot "$BOT_DIR"; then
        echo "PO Token Provider is enabled for '$NAME'."
      else
        echo "PO Token Provider is disabled for '$NAME'."
      fi
      return
      ;;
    *)
      echo "Unknown PO Token Provider action '$ACTION'. Use on, off, or status." >&2
      exit 1
      ;;
  esac

  if docker container inspect "$NAME" >/dev/null 2>&1; then
    echo "Recreate the bot container to apply this setting:"
    echo "  sudo $0 stop $NAME"
    echo "  sudo $0 run $NAME"
  fi
}

pot_provider_status() {
  if ! docker container inspect "$POT_PROVIDER_CONTAINER" >/dev/null 2>&1; then
    echo "Shared PO Token Provider container '$POT_PROVIDER_CONTAINER' does not exist."
    return
  fi
  docker ps -a --filter "name=^/${POT_PROVIDER_CONTAINER}$" \
    --format "table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}"
}

pot_provider_logs() {
  if ! docker container inspect "$POT_PROVIDER_CONTAINER" >/dev/null 2>&1; then
    echo "Shared PO Token Provider container '$POT_PROVIDER_CONTAINER' does not exist." >&2
    exit 1
  fi
  docker logs -f "$POT_PROVIDER_CONTAINER"
}

create_bot_dir() {
  local BOT_NAME NICKNAME GENDER HOSTNAME TCP_PORT UDP_PORT USERNAME PASSWORD CHANNEL CHANNEL_PASSWORD
  read -rp "New bot folder (container name): " BOT_NAME
  if [[ -z "${BOT_NAME}" ]]; then
    echo "Bot name cannot be empty."; exit 1
  fi
  local BOT_DIR="./${BOT_NAME}"
  if [[ -d "$BOT_DIR" ]]; then
    echo "Error: directory '$BOT_DIR' already exists."; exit 1
  fi
  # Defer mkdir until after inputs

  read -rp "Nickname (e.g. TTMediaBot): " NICKNAME
  read -rp "Gender (m/f/n): " GENDER
  read -rp "TeamTalk hostname (default: localhost): " HOSTNAME; HOSTNAME=${HOSTNAME:-localhost}
  read -rp "TCP port (default: 10333): " TCP_PORT; TCP_PORT=${TCP_PORT:-10333}
  read -rp "UDP port (default: 10333): " UDP_PORT; UDP_PORT=${UDP_PORT:-10333}
  read -rp "Username (optional): " USERNAME
  read -rp "Password (optional): " PASSWORD
  read -rp "Channel (default: /): " CHANNEL; CHANNEL=${CHANNEL:-/}
  read -rp "Channel password (optional): " CHANNEL_PASSWORD

  echo "Paste your cookies below (Press CTRL+D to save):"
  # Capture cookies into a variable first to ensure we don't create files if user aborts
  local COOKIES_CONTENT
  COOKIES_CONTENT=$(cat)

  # Now create directory and files
  mkdir -p "$BOT_DIR"

  cat > "$BOT_DIR/config.json" <<EOL
{
    "config_version": 1,
    "general": {
        "language": "en",
        "send_channel_messages": false,
        "cache_file_name": "TTMediaBotCache.dat",
        "blocked_commands": [],
        "delete_uploaded_files_after": 300,
        "time_format": "%H:%M",
        "start_commands": []
    },
    "sound_devices": {
        "output_device": 1,
        "input_device": 5
    },
    "player": {
        "default_volume": 50,
        "max_volume": 100,
        "volume_fading": true,
        "volume_fading_interval": 0.025,
        "seek_step": 5,
        "player_options": {}
    },
    "teamtalk": {
        "hostname": "${HOSTNAME}",
        "tcp_port": ${TCP_PORT},
        "udp_port": ${UDP_PORT},
        "encrypted": false,
        "nickname": "${NICKNAME}",
        "status": "",
        "gender": "${GENDER}",
        "username": "${USERNAME}",
        "password": "${PASSWORD}",
        "channel": "${CHANNEL}",
        "channel_password": "${CHANNEL_PASSWORD}",
        "license_name": "",
        "license_key": "",
        "reconnection_attempts": -1,
        "reconnection_timeout": 10,
        "users": {
            "admins": [
                "admin"
            ],
            "banned_users": []
        },
        "event_handling": {
            "load_event_handlers": false,
            "event_handlers_file_name": "event_handlers.py"
        }
    },
    "services": {
        "default_service": "yt",
        "vk": {
            "enabled": true,
            "token": ""
        },
        "yam": {
            "enabled": true,
            "token": ""
        },
        "yt": {
            "enabled": true,
            "cookiefile_path": "/home/ttbot/data/cookies.txt"
        }
    },
    "logger": {
        "log": true,
        "level": "INFO",
        "format": "%(levelname)s [%(asctime)s]: %(message)s in %(threadName)s file: %(filename)s line %(lineno)d function %(funcName)s",
        "mode": "FILE",
        "file_name": "TTMediaBot.log",
        "max_file_size": 0,
        "backup_count": 0
    },
    "shortening": {
        "shorten_links": false,
        "service": "clckru",
        "service_params": {}
    }
}
EOL

  echo "$COOKIES_CONTENT" > "$BOT_DIR/cookies.txt"

  echo "Bot folder created at: $BOT_DIR"
  echo "Run it with: sudo $0 run ${BOT_NAME}"
}

update_cookies() {
  local NAME="$1"
  if [[ -z "$NAME" ]]; then echo "Usage: sudo $0 cks <folder_name>"; exit 1; fi
  local BOT_DIR="./${NAME}"
  if [[ ! -d "$BOT_DIR" ]]; then echo "Folder '$BOT_DIR' not found."; exit 1; fi

  echo "Updating cookies for '$NAME'."
  echo "Paste your NEW cookies below (Press CTRL+D to save):"
  local COOKIES_CONTENT
  COOKIES_CONTENT=$(cat)
  
  if [[ -z "$COOKIES_CONTENT" ]]; then
      echo "No cookies provided. Aborting."
      return
  fi

  echo "$COOKIES_CONTENT" > "$BOT_DIR/cookies.txt"
  echo "Cookies updated in $BOT_DIR/cookies.txt"
}

update_all_cookies() {
  echo "Updating cookies for ALL containers using image $IMAGE_NAME."
  echo "This will replace cookies.txt in all bot folders."
  echo "Paste your NEW cookies below (Press CTRL+D to save):"
  local COOKIES_CONTENT
  COOKIES_CONTENT=$(cat)

  if [[ -z "$COOKIES_CONTENT" ]]; then
      echo "No cookies provided. Aborting."
      return
  fi
  
  # Find all containers from this image
  local CONTAINERS
  CONTAINERS=$(list_bot_container_names)

  if [[ -z "$CONTAINERS" ]]; then
      echo "No containers found."
      return
  fi

  local COUNT=0
  for NAME in $CONTAINERS; do
      local BOT_DIR="./${NAME}"
      if [[ -d "$BOT_DIR" ]]; then
          echo "$COOKIES_CONTENT" > "$BOT_DIR/cookies.txt"
          echo "Updated cookies for $NAME"
          ((COUNT++))
      else
          echo "Warning: Container $NAME found but folder $BOT_DIR does not exist locally. Skipping."
      fi
  done
  echo "Updated cookies for $COUNT bots."
}

build_updated_image() {
  if docker container inspect "$UPDATE_BUILDER_CONTAINER" >/dev/null 2>&1; then
    echo "Cannot update because temporary builder container '$UPDATE_BUILDER_CONTAINER' already exists." >&2
    echo "Inspect and remove it before retrying." >&2
    return 1
  fi

  echo "Creating temporary dependency-update container..."
  docker create \
    --name "$UPDATE_BUILDER_CONTAINER" \
    --user ttbot \
    "$IMAGE_NAME" \
    sh -c 'python -m pip install --no-cache-dir --user --upgrade -r requirements.txt' >/dev/null || return 1

  echo "Updating dependencies once inside '$UPDATE_BUILDER_CONTAINER'..."
  docker start -a "$UPDATE_BUILDER_CONTAINER" || true

  local BUILDER_STATE
  BUILDER_STATE=$(docker container inspect --format '{{.State.Status}}:{{.State.ExitCode}}' "$UPDATE_BUILDER_CONTAINER")
  if [[ "$BUILDER_STATE" != "exited:0" ]]; then
    echo "Dependency update failed with state '$BUILDER_STATE'. Removing temporary builder." >&2
    docker rm -f "$UPDATE_BUILDER_CONTAINER" >/dev/null || true
    return 1
  fi

  echo "Committing updated dependencies into image $IMAGE_NAME..."
  if ! docker commit "$UPDATE_BUILDER_CONTAINER" "$IMAGE_NAME" >/dev/null; then
    docker rm -f "$UPDATE_BUILDER_CONTAINER" >/dev/null || true
    return 1
  fi

  if ! docker rm -f "$UPDATE_BUILDER_CONTAINER" >/dev/null; then
    echo "Updated image was created, but temporary builder '$UPDATE_BUILDER_CONTAINER' could not be removed." >&2
    return 1
  fi
  echo "Temporary update container removed."
}

update_containers() {
  local TARGET="${1:---all}"
  local -a BOT_NAMES=()
  local -A BOT_WAS_RUNNING=()
  local -A OLD_IMAGE_IDS=()
  local NAME CONFIG_IMAGE CONTAINER_IMAGE_ID OLD_IMAGE_ID NEW_IMAGE_ID

  if [[ "$TARGET" == "--all" ]]; then
    mapfile -t BOT_NAMES < <(list_bot_container_names)
  elif [[ "$TARGET" == --* ]]; then
    echo "Unknown update option '$TARGET'. Use --all or a container name." >&2
    return 1
  else
    if ! docker container inspect "$TARGET" >/dev/null 2>&1; then
      echo "Container '$TARGET' does not exist." >&2
      return 1
    fi
    CONFIG_IMAGE=$(docker container inspect --format '{{.Config.Image}}' "$TARGET")
    if [[ "$CONFIG_IMAGE" != "$IMAGE_NAME" ]]; then
      echo "Container '$TARGET' does not use managed image $IMAGE_NAME." >&2
      return 1
    fi
    BOT_NAMES=("$TARGET")
  fi

  if [[ ${#BOT_NAMES[@]} -eq 0 ]]; then
    echo "No $IMAGE_NAME bot containers found to update."
    return
  fi

  for NAME in "${BOT_NAMES[@]}"; do
    BOT_WAS_RUNNING["$NAME"]=$(docker container inspect --format '{{.State.Running}}' "$NAME")
    CONTAINER_IMAGE_ID=$(docker container inspect --format '{{.Image}}' "$NAME")
    OLD_IMAGE_IDS["$CONTAINER_IMAGE_ID"]=1
  done

  ensure_image_exists || return 1
  OLD_IMAGE_ID=$(get_image_id "$IMAGE_NAME")
  if [[ -n "$OLD_IMAGE_ID" ]]; then
    OLD_IMAGE_IDS["$OLD_IMAGE_ID"]=1
  fi

  build_updated_image || return 1
  NEW_IMAGE_ID=$(get_image_id "$IMAGE_NAME")
  if [[ -z "$NEW_IMAGE_ID" || "$NEW_IMAGE_ID" == "$OLD_IMAGE_ID" ]]; then
    echo "Updated image was not created correctly; existing containers were left unchanged." >&2
    return 1
  fi

  local FAILURES=0
  for NAME in "${BOT_NAMES[@]}"; do
    if ! recreate_bot_container "$NAME" "${BOT_WAS_RUNNING[$NAME]}"; then
      ((FAILURES+=1))
    fi
  done

  for OLD_IMAGE_ID in "${!OLD_IMAGE_IDS[@]}"; do
    cleanup_replaced_image "$OLD_IMAGE_ID" "$NEW_IMAGE_ID" "TTMediaBot"
  done

  if [[ "$FAILURES" -ne 0 ]]; then
    echo "$FAILURES bot container(s) could not be recreated; previous containers were restored when possible." >&2
    return 1
  fi

  if [[ "$TARGET" == "--all" ]]; then
    echo "Updated image created and all bot containers recreated successfully."
  else
    echo "Updated image created and bot container '$TARGET' recreated successfully."
  fi
}

run_bot_from_dir() {
  local DIR="$1"
  local START_CONTAINER="${2:-true}"
  if [[ -z "$DIR" ]]; then
    echo "Usage: sudo $0 run <folder_name>"
    return 1
  fi
  local BOT_DIR="./${DIR}"
  if [[ ! -d "$BOT_DIR" ]]; then
    echo "Folder '$BOT_DIR' not found (it must be next to this script)."
    return 1
  fi
  ensure_image_exists || return 1

  local NAME
  NAME="$(basename "$DIR")"

  local -a DOCKER_LIMITS=()
  if [[ -f "$BOT_DIR/limit.txt" ]]; then
    read -r -a DOCKER_LIMITS < "$BOT_DIR/limit.txt"
    echo "Applying resource limits: ${DOCKER_LIMITS[*]}"
  fi

  local -a RUNTIME_ENV=(
    -e "TTMEDIABOT_MPV_AO=pulse"
    -e "TTMEDIABOT_SUPPRESS_NATIVE_AUDIO_STDERR=1"
  )

  if pot_enabled_for_bot "$BOT_DIR"; then
    if [[ "$START_CONTAINER" == "true" ]]; then
      ensure_pot_provider || return 1
    fi
    RUNTIME_ENV+=(
      -e "TTMEDIABOT_YTDLP_POT_PROVIDER_URL=$POT_PROVIDER_URL"
    )
    echo "PO Token Provider enabled for '$NAME': $POT_PROVIDER_URL"
  else
    RUNTIME_ENV+=(
      -e "YTDLP_NO_PLUGINS=1"
    )
    echo "PO Token Provider disabled for '$NAME'; yt-dlp plugins will not be loaded."
  fi

  docker run --rm --network host -v "${BOT_DIR}:/home/ttbot/data" --user root "$IMAGE_NAME" \
    chown -R ttbot:ttbot /home/ttbot/data || return 1

  local -a BOT_CONTAINER_ARGS=(
    --name "$NAME"
    --network host
    --restart unless-stopped
    --label "io.ttmediabot.component=bot"
    "${DOCKER_LIMITS[@]}"
    -v "${BOT_DIR}:/home/ttbot/data"
    "${RUNTIME_ENV[@]}"
    "$IMAGE_NAME"
    sh -c "$TTMB_RUNTIME_CMD"
  )

  if [[ "$START_CONTAINER" == "true" ]]; then
    docker run -d "${BOT_CONTAINER_ARGS[@]}" >/dev/null || return 1
    echo "Container '$NAME' started with host networking, using data dir: $BOT_DIR"
  else
    docker create "${BOT_CONTAINER_ARGS[@]}" >/dev/null || return 1
    echo "Container '$NAME' recreated in stopped state, using data dir: $BOT_DIR"
  fi
}

recreate_bot_container() {
  local NAME="$1"
  local WAS_RUNNING="$2"
  local BOT_DIR="./${NAME}"
  local BACKUP_CONTAINER="${NAME}-ttmb-pull-backup"

  if [[ ! -d "$BOT_DIR" ]]; then
    echo "Cannot recreate '$NAME': folder '$BOT_DIR' is missing. The existing container was left unchanged." >&2
    return 1
  fi
  if docker container inspect "$BACKUP_CONTAINER" >/dev/null 2>&1; then
    echo "Cannot recreate '$NAME': backup container '$BACKUP_CONTAINER' already exists." >&2
    return 1
  fi

  echo "Recreating bot container '$NAME' with the newly pulled image..."
  if [[ "$WAS_RUNNING" == "true" ]]; then
    docker stop "$NAME" >/dev/null || return 1
  fi
  if ! docker rename "$NAME" "$BACKUP_CONTAINER"; then
    if [[ "$WAS_RUNNING" == "true" ]]; then
      docker start "$NAME" >/dev/null || true
    fi
    return 1
  fi

  if run_bot_from_dir "$NAME" "$WAS_RUNNING"; then
    if ! docker rm -f "$BACKUP_CONTAINER" >/dev/null; then
      echo "Bot '$NAME' uses the new image, but backup container '$BACKUP_CONTAINER' could not be removed." >&2
      return 1
    fi
    echo "Bot container '$NAME' recreated successfully."
    return
  fi

  echo "Recreation of '$NAME' failed; restoring the previous container." >&2
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker rename "$BACKUP_CONTAINER" "$NAME"
  if [[ "$WAS_RUNNING" == "true" ]]; then
    docker start "$NAME" >/dev/null
  fi
  return 1
}

stop_bot() {
  local NAME="$1"
  if [[ -z "$NAME" ]]; then echo "Usage: sudo $0 stop <container_name>"; exit 1; fi
  docker rm -f "$NAME" || true
  echo "Stopped (and removed) container: $NAME"
}

logs_bot() {
  local NAME="$1"
  if [[ -z "$NAME" ]]; then echo "Usage: sudo $0 logs <container_name>"; exit 1; fi
  docker logs -f "$NAME"
}

limit_bot() {
  local NAME="$1"
  if [[ -z "$NAME" ]]; then echo "Usage: sudo $0 limit <folder_name>"; exit 1; fi
  local BOT_DIR="./${NAME}"
  if [[ ! -d "$BOT_DIR" ]]; then echo "Folder '$BOT_DIR' not found."; exit 1; fi

  local CPU_LIMIT MEM_LIMIT
  read -rp "Enter CPU limit (e.g., 0.5 for half core, or empty to unset): " CPU_LIMIT
  read -rp "Enter Memory limit (e.g., 512m, 1g, or empty to unset): " MEM_LIMIT

  local LIMITS=""
  if [[ -n "$CPU_LIMIT" ]]; then
    LIMITS+="--cpus=${CPU_LIMIT} "
  fi
  if [[ -n "$MEM_LIMIT" ]]; then
    # If the user entered only numbers (e.g. 512), append 'm' (e.g. 512m).
    if [[ "$MEM_LIMIT" =~ ^[0-9]+$ ]]; then
      MEM_LIMIT="${MEM_LIMIT}m"
    fi
    LIMITS+="--memory=${MEM_LIMIT} "
  fi

  # Trim trailing space
  LIMITS=$(echo "$LIMITS" | xargs)

  if [[ -n "$LIMITS" ]]; then
    echo "$LIMITS" > "$BOT_DIR/limit.txt"
    echo "Limits saved to $BOT_DIR/limit.txt: $LIMITS"
  else
    if [[ -f "$BOT_DIR/limit.txt" ]]; then
      rm "$BOT_DIR/limit.txt"
      echo "Limits cleared (limit.txt removed)."
    else
      echo "No limits specified and no existing limit file to remove."
    fi
  fi
}

list_bot_dirs() {
  echo "Bot folders next to this script:"
  find . -maxdepth 1 -type d ! -name '.*' ! -name 'docker' -printf "%f\n" | tail -n +2
}

list_bot_containers() {
  echo "Containers using image $IMAGE_NAME:"
  local -a CONTAINERS=()
  local NAME
  mapfile -t CONTAINERS < <(list_bot_container_names)
  if [[ ${#CONTAINERS[@]} -eq 0 ]]; then
    echo "No containers found."
    return
  fi
  for NAME in "${CONTAINERS[@]}"; do
    docker ps -a --filter "name=^/${NAME}$" --format "{{.Names}}\t{{.Status}}\t{{.CreatedAt}}"
  done
}

need_root
install_docker
ensure_docker_running

CMD="${1:-}"
case "${CMD}" in
  new)
    create_bot_dir
    ;;
  run)
    shift || true
    run_bot_from_dir "${1:-}"
    ;;
  stop)
    shift || true
    stop_bot "${1:-}"
    ;;
  logs)
    shift || true
    logs_bot "${1:-}"
    ;;
  ls)
    list_bot_dirs
    ;;
  pull)
    pull_image
    ;;
  ps)
    list_bot_containers
    ;;
  cks)
    shift || true
    update_cookies "${1:-}"
    ;;
  cks-all)
    update_all_cookies
    ;;
  update)
    shift || true
    update_containers "${1:---all}"
    ;;
  limit)
    shift || true
    limit_bot "${1:-}"
    ;;
  pot)
    shift || true
    configure_bot_pot "${1:-}" "${2:-}"
    ;;
  pot-status)
    pot_provider_status
    ;;
  pot-logs)
    pot_provider_logs
    ;;
  *)
    cat <<USAGE
Usage:
  sudo $0 new              Create a new bot folder (config.json + cookies.txt)
  sudo $0 run <folder>     Run container using folder (next to this script), container name = folder
  sudo $0 stop <name>      Stop & remove container by name
  sudo $0 logs <name>      Tail logs from container
  sudo $0 ls               List bot folders adjacent to this script
  sudo $0 pull             Pull images and force-recreate existing managed containers
  sudo $0 ps               List containers using image $IMAGE_NAME
  sudo $0 limit <folder>   Set resource limits (CPU/Memory) for a bot folder
  sudo $0 cks <folder>     Update cookies.txt for a specific bot folder
  sudo $0 cks-all          Update cookies.txt for ALL bot folders (bulk update)
  sudo $0 update [--all|<name>]
                            Build one updated image, then recreate all or one bot
  sudo $0 pot <folder> <on|off|status>
                       Configure PO Token Provider for one bot (default: off)
  sudo $0 pot-status       Show the shared PO Token Provider container status
  sudo $0 pot-logs         Tail logs from the shared PO Token Provider

Env:
  TTMB_TAG            Override image tag (default: $IMAGE_TAG)
  TTMB_POT_ENABLED    Override provider for this command: 1/0 (default: 0/off)
  TTMB_POT_IMAGE      Override provider image (default: $POT_PROVIDER_IMAGE)
  TTMB_POT_CONTAINER  Override provider container name (default: $POT_PROVIDER_CONTAINER)
  TTMB_POT_URL        URL passed to TTMediaBot (default: $POT_PROVIDER_URL)
  TTMB_POT_BIND       Docker port binding (default: $POT_PROVIDER_BIND)
  TTMB_UPDATE_CONTAINER
                       Override temporary update container (default: $UPDATE_BUILDER_CONTAINER)

Examples:
  sudo $0 pull
  sudo $0 new
  sudo $0 run ttbot
  sudo $0 logs ttbot
  sudo $0 update --all
  sudo $0 update ttbot
  sudo $0 pot standardbot on
  sudo $0 stop standardbot && sudo $0 run standardbot
  sudo TTMB_POT_ENABLED=1 $0 run standardbot
  sudo TTMB_TAG=v19.0 $0 run mybot
USAGE
    ;;
esac
