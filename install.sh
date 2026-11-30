#!/usr/bin/env bash
# =============================================================================
#  Neutron Stack installer  -  ONE file, ONE command.
#
#  Sets up, on a fresh Debian/Ubuntu/Raspberry Pi OS or Fedora/RHEL machine:
#    nginx (:80)  ->  Grafana 11.1.3 (:3000, all networks)
#                 ->  /dm/  ->  Device Manager Flask app (:2999, localhost only)
#    + Telegraf, the "Device Manager" Grafana sidebar plugin, systemd services.
#
#  Usage (as root):
#      sudo ./install.sh                # install or update everything
#      sudo ./install.sh --auth-gate    # also require a Grafana login for /dm/
#      sudo ./install.sh --no-branding  # keep stock Grafana UI files
#      sudo ./install.sh --local-only   # Grafana :3000 only on this machine (default: all networks)
#  Re-running is safe: it updates instead of reinstalling.
# =============================================================================
set -Eeuo pipefail

# ---- settings (override with environment variables) --------------------------
DM_REPO="${DM_REPO:-https://github.com/PRIME08012004/Device_Manager.git}"
GF_REPO="${GF_REPO:-https://github.com/PRIME08012004/neutron-grafana.git}"
DM_BRANCH="${DM_BRANCH:-}"
GF_BRANCH="${GF_BRANCH:-}"
INSTALL_DIR="${INSTALL_DIR:-/opt/neutron}"
GRAFANA_VERSION="${GRAFANA_VERSION:-11.1.3}"
TELEGRAF_VERSION="${TELEGRAF_VERSION:-1.32.3}"
HTTP_PORT="${HTTP_PORT:-80}"
DM_PORT=2999
GRAFANA_PORT=3000
GRAFANA_BIND="${GRAFANA_BIND:-0.0.0.0}"   # 0.0.0.0 = reachable from any network; --local-only = 127.0.0.1
PLUGIN_ID="neutron-devicemanager-app"
NGINX_CONF="${NGINX_CONF:-/etc/nginx/conf.d/neutron.conf}"
AUTH_GATE=0
BRANDING=1

DM_DIR="$INSTALL_DIR/Device_Manager"
GF_DIR="$INSTALL_DIR/neutron-grafana"
GF_PUBLIC="/usr/share/grafana/public"
GF_INI="/etc/grafana/grafana.ini"
PLUGINS_DIR="/var/lib/grafana/plugins"

# ---- tiny helpers ------------------------------------------------------------
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'; else B=""; G=""; Y=""; R=""; N=""; fi
step() { echo; echo "${B}==> $*${N}"; }
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
die()  { echo "  ${R}✘ $*${N}" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
trap 'die "Failed at line $LINENO. Full log: /var/log/neutron-install.log"' ERR

usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

# ---- 0. preflight ------------------------------------------------------------
detect_platform() {
  case "$(uname -m)" in
    x86_64|amd64)  ARCH_DEB=amd64; ARCH_RPM=x86_64 ;;
    aarch64|arm64) ARCH_DEB=arm64; ARCH_RPM=aarch64 ;;
    *) die "Unsupported CPU: $(uname -m) (need x86_64 or arm64)" ;;
  esac
  if   have apt-get; then PM=apt
  elif have dnf;     then PM=dnf
  elif have yum;     then PM=yum
  else die "Need apt (Debian/Ubuntu) or dnf/yum (Fedora/RHEL)."; fi
  have systemctl || die "systemd is required."
  ok "Platform: $PM / $ARCH_DEB"
}

check_port() {
  # Stop early if something other than nginx already owns our public port.
  local line; line="$(ss -ltnpH "sport = :$HTTP_PORT" 2>/dev/null | head -n1 || true)"
  [[ -z "$line" ]] && return 0
  grep -q '"nginx"' <<<"$line" && return 0
  echo "  ${R}✘ Port $HTTP_PORT is already in use:${N}" >&2
  echo "    $line" >&2
  echo "    Either stop that program, or install on another port:" >&2
  echo "      sudo HTTP_PORT=8080 bash $0" >&2
  exit 1
}

download() {  # download <url> <dest>
  curl -fL --retry 3 --retry-delay 2 -sS -o "$2" "$1" || die "Download failed: $1"
}

# ---- 1. system packages ------------------------------------------------------
install_packages() {
  step "Installing system packages"
  if [[ $PM == apt ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y -qq
    apt-get install -y -qq nginx git curl ca-certificates python3 python3-venv python3-pip rsync util-linux unzip
  else
    "$PM" install -y -q nginx git curl ca-certificates python3 python3-pip rsync util-linux unzip
  fi
  ok "nginx, git, python3, rsync installed"
}

install_telegraf() {
  step "Telegraf"
  if have telegraf; then ok "already installed ($(command -v telegraf))"; return; fi
  local tmp; tmp="$(mktemp -d)"
  if [[ $PM == apt ]]; then
    download "https://dl.influxdata.com/telegraf/releases/telegraf_${TELEGRAF_VERSION}-1_${ARCH_DEB}.deb" "$tmp/t.deb"
    apt-get install -y -qq "$tmp/t.deb"
  else
    download "https://dl.influxdata.com/telegraf/releases/telegraf-${TELEGRAF_VERSION}-1.${ARCH_RPM}.rpm" "$tmp/t.rpm"
    "$PM" install -y -q "$tmp/t.rpm"
  fi
  rm -rf "$tmp"
  # Device Manager creates its own telegraf-<name>.service units; the stock one would just fight them.
  systemctl disable --now telegraf >/dev/null 2>&1 || true
  [[ -x /usr/bin/telegraf ]] || warn "telegraf is not at /usr/bin/telegraf, but Device Manager expects that path"
  ok "Telegraf ${TELEGRAF_VERSION} installed"
}

install_grafana() {
  step "Grafana ${GRAFANA_VERSION}"
  if have grafana-server && grafana-server -v 2>/dev/null | grep -q "$GRAFANA_VERSION"; then
    ok "already installed"; GRAFANA_MATCH=1; return
  fi
  if have grafana-server; then
    warn "A different Grafana version is installed; leaving it alone and skipping UI overlay."
    GRAFANA_MATCH=0; return
  fi
  local tmp; tmp="$(mktemp -d)"
  if [[ $PM == apt ]]; then
    download "https://dl.grafana.com/oss/release/grafana_${GRAFANA_VERSION}_${ARCH_DEB}.deb" "$tmp/g.deb"
    apt-get install -y -qq "$tmp/g.deb"
  else
    download "https://dl.grafana.com/oss/release/grafana-${GRAFANA_VERSION}-1.${ARCH_RPM}.rpm" "$tmp/g.rpm"
    "$PM" install -y -q "$tmp/g.rpm"
  fi
  rm -rf "$tmp"
  GRAFANA_MATCH=1
  ok "Grafana ${GRAFANA_VERSION} installed"
}

# ---- 2. the two repositories -------------------------------------------------
sync_repo() {  # sync_repo <url> <dir> <branch>
  local url="$1" dir="$2" branch="$3"
  if [[ -d "$dir/.git" ]]; then
    git -C "$dir" pull --ff-only -q || warn "Could not fast-forward $dir (local changes?). Keeping current version."
  else
    mkdir -p "$(dirname "$dir")"
    git clone --depth 1 ${branch:+--branch "$branch"} -q "$url" "$dir"
  fi
  ok "$(basename "$dir") @ $(git -C "$dir" rev-parse --short HEAD)"
}

fetch_repos() {
  step "Fetching code"
  sync_repo "$DM_REPO" "$DM_DIR" "$DM_BRANCH"
  sync_repo "$GF_REPO" "$GF_DIR" "$GF_BRANCH"
}

# ---- 3. Device Manager (Flask) -----------------------------------------------
setup_device_manager() {
  step "Device Manager"
  # NOTE: the repo has a committed venv/ built for another machine. We ignore it and use .venv (git-ignored).
  python3 -m venv "$DM_DIR/.venv"
  "$DM_DIR/.venv/bin/pip" install -q --upgrade pip
  "$DM_DIR/.venv/bin/pip" install -q -r "$DM_DIR/requirements.txt"
  ok "Python environment ready"

  # Small launcher so the app binds to localhost only; nginx is the only public door.
  mkdir -p "$INSTALL_DIR/bin"
  cat > "$INSTALL_DIR/bin/run_device_manager.py" <<PY
import os, sys
os.chdir("$DM_DIR"); sys.path.insert(0, "$DM_DIR")
from app import app
app.run(host="127.0.0.1", port=$DM_PORT, debug=False, threaded=True)
PY
  cat > /etc/systemd/system/neutron-device-manager.service <<UNIT
[Unit]
Description=Neutron Device Manager (Flask)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$DM_DIR
ExecStart=$DM_DIR/.venv/bin/python $INSTALL_DIR/bin/run_device_manager.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  ok "systemd service neutron-device-manager written"
}

# ---- 4. Grafana customisation ------------------------------------------------
install_plugin() {
  step "Grafana plugin + config"
  local zip dest="$PLUGINS_DIR/$PLUGIN_ID"
  zip="$(ls -1 "$GF_DIR"/${PLUGIN_ID}-*.zip 2>/dev/null | sort | tail -n1 || true)"
  rm -rf "$dest"; mkdir -p "$dest"
  if [[ -n "$zip" ]]; then
    # The zip was made on Windows (backslash paths), so extract with a tiny normaliser.
    python3 - "$zip" "$dest" <<'PY'
import os, sys, zipfile
src, dest = sys.argv[1:3]
with zipfile.ZipFile(src) as z:
    for info in z.infolist():
        name = info.filename.replace("\\", "/").lstrip("/")
        if not name or name.endswith("/") or ".." in name.split("/"):
            continue
        target = os.path.join(dest, name)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with z.open(info) as s, open(target, "wb") as d:
            d.write(s.read())
PY
  elif [[ -d "$GF_DIR/device-manager-plugin/dist" ]]; then
    cp -a "$GF_DIR/device-manager-plugin/dist/." "$dest/"
  else
    die "Plugin zip not found in $GF_DIR"
  fi
  [[ -f "$dest/plugin.json" && -f "$dest/module.js" ]] || die "Plugin extracted incorrectly ($dest)"
  chown -R grafana:grafana "$dest"
  ok "Plugin installed to $dest"

  # Optional: the customised Grafana UI files (only when the binary matches the version they were built for).
  if (( BRANDING )) && [[ "${GRAFANA_MATCH:-0}" == 1 ]]; then
    [[ -d "$GF_PUBLIC.orig" ]] || cp -a "$GF_PUBLIC" "$GF_PUBLIC.orig"
    rsync -a --exclude .git --exclude .gitignore --exclude device-manager-plugin \
          --exclude '*.zip' --exclude agents.md "$GF_DIR/" "$GF_PUBLIC/"
    ok "Neutron UI files applied (stock copy kept at $GF_PUBLIC.orig)"
  else
    warn "Skipping custom UI overlay"
  fi

  # grafana.ini: idempotent marker block
  [[ -f "$GF_INI" ]] || die "$GF_INI not found"
  sed -i '/^# >>> neutron-stack >>>/,/^# <<< neutron-stack <<</d' "$GF_INI"
  # Keep any unsigned plugins the machine already allows (e.g. grafana-oncall-app); later duplicate keys would override them.
  local cur unsigned="$PLUGIN_ID"
  cur="$(sed -n -E 's/^[[:space:]]*allow_loading_unsigned_plugins[[:space:]]*=[[:space:]]*([^;#]*[^;#[:space:]]).*$/\1/p' "$GF_INI" | head -n1)"
  if [[ -n "$cur" && ",$cur," != *",$PLUGIN_ID,"* ]]; then unsigned="$cur,$PLUGIN_ID"; fi
  cat >> "$GF_INI" <<INI
# >>> neutron-stack >>>
[server]
http_addr = $GRAFANA_BIND
http_port = $GRAFANA_PORT

[plugins]
allow_loading_unsigned_plugins = $unsigned

[navigation.app_sections]
$PLUGIN_ID = dashboards/browse
# <<< neutron-stack <<<
INI

  # Auto-enable the plugin (otherwise someone must click Administration -> Plugins -> Enable)
  mkdir -p /etc/grafana/provisioning/plugins
  cat > /etc/grafana/provisioning/plugins/neutron.yaml <<YAML
apiVersion: 1
apps:
  - type: $PLUGIN_ID
    org_id: 1
    disabled: false
YAML
  ok "grafana.ini + plugin provisioning written"
}

# ---- 5. nginx ----------------------------------------------------------------
write_nginx() {
  step "nginx reverse proxy"
  local auth_loc="" auth_use=""
  if (( AUTH_GATE )); then
    auth_loc='
    # Ask Grafana "is this browser logged in?" before letting anyone near /dm/
    location = /_grafana_auth {
        internal;
        proxy_pass http://127.0.0.1:@GF@/api/user;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header Host $http_host;
    }
    location @dm_login { return 302 /login?redirect_to=/a/@PLUGIN@/main; }'
    auth_use='
        auth_request /_grafana_auth;
        error_page 401 = @dm_login;'
  fi

  mkdir -p "$(dirname "$NGINX_CONF")"
  cat > "$NGINX_CONF" <<'NGINX'
# Managed by install.sh - re-running the installer overwrites this file.
map $http_upgrade $connection_upgrade { default upgrade; '' close; }

server {
    listen @HTTP@ default_server;
    server_name _;
    client_max_body_size 50m;        # MIB uploads
@AUTH_LOC@

    # Device Manager (Flask) lives under /dm/ and is shown inside Grafana by the plugin iframe
    location = /dm { return 301 /dm/; }
    location /dm/ {@AUTH_USE@
        proxy_pass http://127.0.0.1:@DM@/;      # trailing slash strips the /dm/ prefix
        proxy_set_header Host              $http_host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Prefix /dm;   # Flask ProxyFix(x_prefix=1) reads this
        proxy_read_timeout 120s;                   # telegraf config tests can take ~25s
        add_header X-Frame-Options SAMEORIGIN always;
    }

    # Everything else is Grafana (incl. websocket for Grafana Live)
    location / {
        proxy_pass http://127.0.0.1:@GF@;
        proxy_set_header Host              $http_host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade           $http_upgrade;
        proxy_set_header Connection        $connection_upgrade;
    }
}
NGINX
  # fill in placeholders (done with python so multi-line blocks and $vars are safe)
  python3 - "$NGINX_CONF" "$HTTP_PORT" "$DM_PORT" "$GRAFANA_PORT" "$PLUGIN_ID" "$auth_loc" "$auth_use" <<'PY'
import sys
path, http, dm, gf, plugin, auth_loc, auth_use = sys.argv[1:8]
s = open(path).read()
s = s.replace("@AUTH_LOC@", auth_loc).replace("@AUTH_USE@", auth_use)
for k, v in {"@HTTP@": http, "@DM@": dm, "@GF@": gf, "@PLUGIN@": plugin}.items():
    s = s.replace(k, v)
open(path, "w").write(s)
PY
  # Debian ships a default site that also claims port 80 as default_server
  rm -f /etc/nginx/sites-enabled/default
  nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx config test failed"; }
  ok "nginx config written to $NGINX_CONF and validated"
}

# ---- 6. firewall / SELinux (Fedora/RHEL only, best effort) -------------------
open_system_policy() {
  local open_gf=0; [[ "$GRAFANA_BIND" == "0.0.0.0" ]] && open_gf=1
  # Ubuntu/Debian: ufw (only touched if it is already active)
  if have ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${HTTP_PORT}/tcp" >/dev/null
    if (( open_gf )); then ufw allow "${GRAFANA_PORT}/tcp" >/dev/null; fi
    ok "ufw: opened port ${HTTP_PORT}$( ((open_gf)) && echo " and ${GRAFANA_PORT}")"
  fi
  if [[ $PM == apt ]]; then return 0; fi
  # Fedora/RHEL: SELinux + firewalld
  if have getenforce && [[ "$(getenforce)" == Enforcing ]] && have setsebool; then
    setsebool -P httpd_can_network_connect 1 && ok "SELinux: nginx may proxy to local ports"
  fi
  if have firewall-cmd && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="${HTTP_PORT}/tcp" >/dev/null
    if (( open_gf )); then firewall-cmd --permanent --add-port="${GRAFANA_PORT}/tcp" >/dev/null; fi
    firewall-cmd --reload >/dev/null
    ok "firewalld: ports opened"
  fi
}

# ---- 7. start + verify -------------------------------------------------------
wait_http() {  # wait_http <url> <seconds>
  local i; for ((i = 0; i < $2; i++)); do
    curl -fsS -o /dev/null "$1" 2>/dev/null && return 0; sleep 1
  done; return 1
}

start_and_verify() {
  step "Starting services"
  systemctl daemon-reload
  systemctl enable --now nginx grafana-server neutron-device-manager >/dev/null 2>&1
  systemctl restart grafana-server neutron-device-manager
  systemctl reload nginx 2>/dev/null || systemctl restart nginx

  wait_http "http://127.0.0.1:$GRAFANA_PORT/api/health" 40 && ok "Grafana is up"            || warn "Grafana not answering yet (journalctl -u grafana-server)"
  wait_http "http://127.0.0.1:$DM_PORT/api/license"     20 && ok "Device Manager is up"     || warn "Device Manager not answering (journalctl -u neutron-device-manager)"
  wait_http "http://127.0.0.1:$HTTP_PORT/dm/api/license" 10 && ok "nginx -> /dm/ proxy works" || warn "nginx /dm/ proxy check failed"

  local ip; ip="$(hostname -I 2>/dev/null | awk '{print $1}')"; ip="${ip:-localhost}"
  local port_part=""; [[ "$HTTP_PORT" != 80 ]] && port_part=":$HTTP_PORT"
  echo
  echo "${B}${G}Done.${N}  Open:  ${B}http://${ip}${port_part}/${N}"
  if [[ "$GRAFANA_BIND" == "0.0.0.0" ]]; then
    echo "  Grafana directly:           http://${ip}:${GRAFANA_PORT}/   (Grafana only; Device Manager needs the address above)"
  fi
  echo "  Grafana login (first time): admin / admin  (you will be asked to change it)"
  echo "  Device Manager:             sidebar -> Dashboards -> Device Manager   (or http://${ip}${port_part}/dm/)"
  echo "  License:                    plug in the NEU159 USB; the page activates it automatically"
  echo "  Update later:               sudo $INSTALL_DIR/install.sh   (re-running is safe)"
}

main() {
  for a in "$@"; do
    case "$a" in
      --auth-gate)   AUTH_GATE=1 ;;
      --no-branding) BRANDING=0 ;;
      --local-only)  GRAFANA_BIND=127.0.0.1 ;;
      -h|--help)     usage ;;
      *) die "Unknown option: $a" ;;
    esac
  done
  [[ $EUID -eq 0 ]] || die "Run as root:  sudo $0"
  mkdir -p "$INSTALL_DIR"; cp -f "$0" "$INSTALL_DIR/install.sh" 2>/dev/null || true
  exec > >(tee -a /var/log/neutron-install.log) 2>&1

  detect_platform
  check_port
  install_packages
  install_telegraf
  install_grafana
  fetch_repos
  setup_device_manager
  install_plugin
  write_nginx
  open_system_policy
  start_and_verify
}

# Run only when executed (not when sourced for testing)
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi