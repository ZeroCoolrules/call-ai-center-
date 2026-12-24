#!/usr/bin/env bash
# One-command setup for your own Linux VPS (Bluehost or any other host).
# Works on Ubuntu, Debian, AlmaLinux, Rocky Linux and CentOS Stream.
#
# Installs Docker and runs each part in its own container:
#   - Call AI Center            https://app.<your-domain>
#   - Private SMS Gateway       https://sms.<your-domain>   (optional)
#   - ChatGPT-style chat app    https://chat.<your-domain>  (optional)
#   - Ollama AI model on the server                          (optional)
#   - Caddy: free HTTPS certificates for all of them
#
# Usage (on the server, as root or with sudo):
#   curl -fsSL https://raw.githubusercontent.com/ZeroCoolrules/call-ai-center-/main/deploy/vps/install.sh | sudo bash
#
# Run it again any time to update. It keeps your settings; to change them,
# run it with RECONFIGURE=1.
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/ZeroCoolrules/call-ai-center-.git}"
REPO_BRANCH="${REPO_BRANCH:-main}"
APP_DIR="${APP_DIR:-/opt/call-ai-center}"
DEPLOY="$APP_DIR/deploy/vps"

step() { echo; echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Please run as root (or with sudo)."

has_tty() { (exec </dev/tty) 2>/dev/null; }
# Questions are read from the terminal even when the script is piped from curl.
# A variable already set in the environment (e.g. DOMAIN=x.com) is used as the
# default, so the script can also run without questions.
ask() { # ask VAR "Question" "default"
  local __var="$1" __q="$2" __def="${!1:-${3:-}}" __ans=""
  if has_tty; then
    read -rp "$__q${__def:+ [$__def]}: " __ans </dev/tty || true
  fi
  printf -v "$__var" '%s' "${__ans:-$__def}"
}
ask_secret() { # ask_secret VAR "Question"
  local __var="$1" __q="$2" __ans="${!1:-}"
  [[ -z "$__ans" ]] || return 0
  if has_tty; then
    read -rsp "$__q: " __ans </dev/tty || true
    echo
  fi
  printf -v "$__var" '%s' "$__ans"
}
yes_no() { # yes_no VAR "Question" y|n  -> exit status
  ask "$1" "$2 (y/n)" "$3"
  [[ "${!1}" =~ ^[Yy] ]]
}
rand() { openssl rand -hex "${1:-24}"; }

# Writes KEY='value' into an env file (quotes keep the value literal).
set_env() {
  local file="$1" key="$2" value="$3"
  [[ "$value" != *"'"* ]] || die "$key can't contain a single quote (')."
  touch "$file"
  grep -v "^${key}=" "$file" > "$file.tmp" || true
  printf "%s='%s'\n" "$key" "$value" >> "$file.tmp"
  mv "$file.tmp" "$file"
  chmod 600 "$file"
}
get_env() { # get_env FILE KEY
  [[ -f "$1" ]] || return 0
  grep -E "^$2=" "$1" | tail -n1 | cut -d= -f2- | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//'
}

# ── 1. System packages and Docker ────────────────────────────────────────────
step "Installing Docker and basic tools"
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y git curl ca-certificates openssl dnsutils
  if ! command -v docker >/dev/null; then
    curl -fsSL https://get.docker.com | sh
  fi
elif command -v dnf >/dev/null; then
  dnf install -y git curl ca-certificates openssl bind-utils dnf-plugins-core
  if ! command -v docker >/dev/null; then
    dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
    dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
else
  die "Unsupported Linux: this script needs apt (Ubuntu/Debian) or dnf (AlmaLinux/Rocky)."
fi
systemctl enable --now docker
docker compose version >/dev/null || die "Docker Compose plugin is missing."

# ── 2. Get the code ──────────────────────────────────────────────────────────
step "Downloading Call AI Center into $APP_DIR"
if [[ -d "$APP_DIR/.git" ]]; then
  git -C "$APP_DIR" fetch --quiet origin "$REPO_BRANCH"
  git -C "$APP_DIR" checkout --quiet "$REPO_BRANCH"
  git -C "$APP_DIR" pull --ff-only --quiet origin "$REPO_BRANCH"
else
  git clone --branch "$REPO_BRANCH" "$REPO_URL" "$APP_DIR"
fi
cd "$DEPLOY"
ENV="$DEPLOY/.env"          # settings for docker compose
APP_ENV="$DEPLOY/.env.app"  # settings for Call AI Center
CHAT_ENV="$DEPLOY/.env.chat"

# ── 3. Questions (first run, or RECONFIGURE=1) ───────────────────────────────
if [[ ! -f "$ENV" || "${RECONFIGURE:-0}" == "1" ]]; then
  step "A few questions"
  RAM_GB=$(awk '/MemTotal/ {printf "%d", $2/1024/1024 + 0.5}' /proc/meminfo)
  echo "This server has about ${RAM_GB} GB of RAM and these IP addresses:"
  hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | sed 's/^/   /' || true

  ask DOMAIN "Your domain (example: mybusiness.com)" "$(get_env "$ENV" DOMAIN)"
  [[ -n "$DOMAIN" ]] || die "A domain is needed for HTTPS."
  ask APP_DOMAIN "Address for the dashboard" "$(get_env "$ENV" APP_DOMAIN || true)"
  APP_DOMAIN="${APP_DOMAIN:-app.$DOMAIN}"
  ask BIND_IP "Which IP should these sites use? (0.0.0.0 = all of them)" "$(get_env "$ENV" BIND_IP || true)"
  BIND_IP="${BIND_IP:-0.0.0.0}"

  PROFILES=()
  echo
  echo "Private SMS gateway: your phone connects to YOUR server instead of the"
  echo "free sms-gate.app cloud, so customer texts never pass through anyone else."
  if yes_no WANT_SMS "Set up the private SMS gateway?" y; then
    PROFILES+=(sms)
    ask SMS_DOMAIN "Address for the SMS gateway" "sms.$DOMAIN"
  else
    SMS_DOMAIN=""
  fi

  echo
  echo "AI model. 1 = run it on this server with Ollama (private, free, needs ~8 GB RAM, slower)"
  echo "          2 = hosted service like Groq or OpenRouter (fast, cheap, needs an API key)"
  default_ai=2; (( RAM_GB >= 8 )) && default_ai=1
  ask AI_CHOICE "Choose 1 or 2" "$default_ai"
  LLM_API_KEY="${LLM_API_KEY:-}" LLM_BASE_URL="" LLM_MODEL="${LLM_MODEL:-}"
  if [[ "$AI_CHOICE" == "1" ]]; then
    (( RAM_GB >= 6 )) || echo "WARNING: ${RAM_GB} GB RAM is tight for Ollama. Replies may be very slow."
    PROFILES+=(ollama)
    ask LLM_MODEL "Model to download" "llama3.2"
    LLM_BASE_URL="http://ollama:11434/v1"
  else
    ask PROVIDER "Provider: groq, openrouter, or a full API address" "groq"
    case "$PROVIDER" in
      groq) LLM_BASE_URL="https://api.groq.com/openai/v1"; def_model="llama-3.1-8b-instant" ;;
      openrouter) LLM_BASE_URL="https://openrouter.ai/api/v1"; def_model="meta-llama/llama-3.1-8b-instruct" ;;
      *) LLM_BASE_URL="$PROVIDER"; def_model="" ;;
    esac
    ask LLM_MODEL "Model name" "$def_model"
    ask_secret LLM_API_KEY "API key (typing is hidden)"
  fi

  echo
  echo "Chat app: Open WebUI, a ChatGPT-style chat you can use from any browser or phone."
  if yes_no WANT_CHAT "Set up the chat app?" y; then
    PROFILES+=(chat)
    ask CHAT_DOMAIN "Address for the chat app" "chat.$DOMAIN"
  else
    CHAT_DOMAIN=""
  fi

  echo
  ask_secret DASHBOARD_PASSWORD "Choose a dashboard password (user \"admin\")"
  [[ -n "$DASHBOARD_PASSWORD" ]] || DASHBOARD_PASSWORD="$(get_env "$APP_ENV" ADMIN_PASSWORD)"
  [[ -n "$DASHBOARD_PASSWORD" ]] || die "A dashboard password is required: this app can send texts and make calls."

  # Compose settings. Passwords are made once and kept on later runs.
  set_env "$ENV" DOMAIN "$DOMAIN"
  set_env "$ENV" APP_DOMAIN "$APP_DOMAIN"
  set_env "$ENV" SMS_DOMAIN "$SMS_DOMAIN"
  set_env "$ENV" CHAT_DOMAIN "$CHAT_DOMAIN"
  set_env "$ENV" BIND_IP "$BIND_IP"
  set_env "$ENV" COMPOSE_PROFILES "$(IFS=,; echo "${PROFILES[*]:-}")"
  set_env "$ENV" OLLAMA_MODEL "$([[ " ${PROFILES[*]:-} " == *" ollama "* ]] && echo "$LLM_MODEL" || true)"
  [[ -n "$(get_env "$ENV" SMS_PRIVATE_TOKEN)" ]] || set_env "$ENV" SMS_PRIVATE_TOKEN "$(rand 16)"
  [[ -n "$(get_env "$ENV" SMS_DB_PASSWORD)" ]] || set_env "$ENV" SMS_DB_PASSWORD "$(rand)"
  [[ -n "$(get_env "$ENV" SMS_DB_ROOT_PASSWORD)" ]] || set_env "$ENV" SMS_DB_ROOT_PASSWORD "$(rand)"

  # App settings: start from the example the first time, keep your edits after.
  [[ -f "$APP_ENV" ]] || cp "$APP_DIR/.env.example" "$APP_ENV"
  set_env "$APP_ENV" PUBLIC_BASE_URL "https://$APP_DOMAIN"
  set_env "$APP_ENV" ADMIN_PASSWORD "$DASHBOARD_PASSWORD"
  set_env "$APP_ENV" LLM_BASE_URL "$LLM_BASE_URL"
  set_env "$APP_ENV" LLM_MODEL "$LLM_MODEL"
  [[ -z "$LLM_API_KEY" && "$AI_CHOICE" != "1" ]] || set_env "$APP_ENV" LLM_API_KEY "$LLM_API_KEY"
  if [[ -n "$SMS_DOMAIN" ]]; then
    # The app talks to the gateway inside Docker; the phone uses the https address.
    set_env "$APP_ENV" SMS_GATEWAY_URL "http://sms-gateway:3000/api/3rdparty/v1"
  elif [[ "$(get_env "$APP_ENV" SMS_GATEWAY_URL)" == http://sms-gateway* ]]; then
    set_env "$APP_ENV" SMS_GATEWAY_URL ""
  fi

  # Chat app settings.
  [[ -n "$(get_env "$CHAT_ENV" WEBUI_SECRET_KEY)" ]] || set_env "$CHAT_ENV" WEBUI_SECRET_KEY "$(rand)"
  if [[ " ${PROFILES[*]:-} " == *" ollama "* ]]; then
    set_env "$CHAT_ENV" OLLAMA_BASE_URL "http://ollama:11434"
    set_env "$CHAT_ENV" ENABLE_OLLAMA_API "true"
  else
    set_env "$CHAT_ENV" ENABLE_OLLAMA_API "false"
  fi
  if [[ -n "$LLM_API_KEY" ]]; then
    set_env "$CHAT_ENV" OPENAI_API_BASE_URL "$LLM_BASE_URL"
    set_env "$CHAT_ENV" OPENAI_API_KEY "$LLM_API_KEY"
  fi
fi
touch "$CHAT_ENV" && chmod 600 "$CHAT_ENV" "$ENV" "$APP_ENV"

APP_DOMAIN="$(get_env "$ENV" APP_DOMAIN)"
SMS_DOMAIN="$(get_env "$ENV" SMS_DOMAIN)"
CHAT_DOMAIN="$(get_env "$ENV" CHAT_DOMAIN)"
BIND_IP="$(get_env "$ENV" BIND_IP)"
PROFILES="$(get_env "$ENV" COMPOSE_PROFILES)"
OLLAMA_MODEL="$(get_env "$ENV" OLLAMA_MODEL)"

# ── 4. HTTPS routes ──────────────────────────────────────────────────────────
step "Writing the HTTPS settings (Caddyfile)"
{
  echo "# Made by install.sh — re-run it instead of editing this file."
  echo "$APP_DOMAIN {"
  echo "	reverse_proxy app:3000"
  echo "}"
  if [[ -n "$SMS_DOMAIN" ]]; then
    echo "$SMS_DOMAIN {"
    echo "	reverse_proxy sms-gateway:3000"
    echo "}"
  fi
  if [[ -n "$CHAT_DOMAIN" ]]; then
    echo "$CHAT_DOMAIN {"
    echo "	reverse_proxy chat:8080"
    echo "}"
  fi
} > "$DEPLOY/Caddyfile"

# ── 5. Firewall ──────────────────────────────────────────────────────────────
step "Opening web ports 80 and 443"
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 80/tcp; ufw allow 443/tcp; ufw allow 443/udp
elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-service=http --add-service=https
  firewall-cmd --reload
else
  echo "No active ufw/firewalld found; nothing to open. (Check your host's control panel firewall too.)"
fi

# ── 6. DNS check ─────────────────────────────────────────────────────────────
step "Checking that your addresses point at this server"
SERVER_IP="$BIND_IP"
[[ "$SERVER_IP" != "0.0.0.0" ]] || SERVER_IP="$(curl -fs4 https://api.ipify.org || true)"
DNS_OK=1
for host in "$APP_DOMAIN" "$SMS_DOMAIN" "$CHAT_DOMAIN"; do
  [[ -n "$host" ]] || continue
  resolved="$(dig +short A "$host" 2>/dev/null | tail -n1 || true)"
  if [[ "$resolved" == "$SERVER_IP" ]]; then
    echo "   OK   $host -> $resolved"
  else
    echo "   TODO $host -> ${resolved:-nothing yet} (should be $SERVER_IP)"
    DNS_OK=0
  fi
done

# ── 7. Start everything ──────────────────────────────────────────────────────
step "Building and starting the containers (first run takes a few minutes)"
docker compose up -d --build --remove-orphans

if [[ ",$PROFILES," == *",ollama,"* && -n "$OLLAMA_MODEL" ]]; then
  step "Downloading AI model: $OLLAMA_MODEL (this can take several minutes)"
  for _ in $(seq 1 30); do docker compose exec -T ollama ollama list >/dev/null 2>&1 && break; sleep 2; done
  docker compose exec -T ollama ollama pull "$OLLAMA_MODEL"
fi

step "Checking the app"
for _ in $(seq 1 30); do
  docker compose exec -T app node -e "fetch('http://localhost:3000/api/health').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))" 2>/dev/null && { echo "   App is running."; break; }
  sleep 2
done

# ── 8. Summary ───────────────────────────────────────────────────────────────
cat <<EOF

============================================================
 Done!

 Dashboard:   https://$APP_DOMAIN   (user "admin" + your password)
EOF
[[ -z "$CHAT_DOMAIN" ]] || cat <<EOF
 Chat app:    https://$CHAT_DOMAIN
              The FIRST account you create there becomes the admin.
              Create yours right away.
EOF
[[ -z "$SMS_DOMAIN" ]] || cat <<EOF

 Phone (SMS Gateway app): Settings → Cloud Server
   API URL:        https://$SMS_DOMAIN/api/mobile/v1
   Private token:  sudo grep SMS_PRIVATE_TOKEN $ENV
   Then Home → turn on Cloud server → tap "Offline" to connect.
   It shows a username and password. Put them in the app settings:
     sudo nano $APP_ENV   (SMS_GATEWAY_USER, SMS_GATEWAY_PASSWORD,
                           SMS_GATEWAY_SIGNING_KEY from Settings → Webhooks)
     then: cd $DEPLOY && sudo docker compose up -d
   Finally press "Connect" in the dashboard's AI Text Assistant → Setup.
EOF
cat <<EOF

 Twilio webhooks (if you use Twilio), HTTP POST:
   A message comes in:  https://$APP_DOMAIN/api/webhooks/twilio/sms
   A call comes in:     https://$APP_DOMAIN/api/webhooks/twilio/voice

 Useful commands (run in $DEPLOY):
   Logs:            sudo docker compose logs -f app
   Restart:         sudo docker compose restart
   Update:          re-run the install command
   Change answers:  RECONFIGURE=1 with the install command
   Back up:         sudo tar czf ~/call-ai-center-backup.tgz -C $DEPLOY data .env .env.app .env.chat
============================================================
EOF
if [[ "$DNS_OK" == "0" ]]; then
  cat <<EOF

 NOTE: some addresses don't point at this server yet. In your domain's DNS,
 add an "A" record for each TODO above with the value $SERVER_IP.
 HTTPS starts working by itself a few minutes after DNS updates.
EOF
fi
