#!/usr/bin/env bash
# Lab Harbor on WSL (HTTP on localhost:8080, no sudo needed).
# For production use HTTPS with a real/internal CA certificate.
set -euo pipefail

HARBOR_VERSION="${HARBOR_VERSION:-v2.15.5}"
HELM_VERSION="${HELM_VERSION:-v4.3.2}"
HARBOR_PORT="${HARBOR_PORT:-8080}"
# Name clients use to reach Harbor. Harbor puts it in its auth (token) URL, so it must
# resolve from every client. For kind tests use the WSL IP (hostname -I | cut -d' ' -f1).
HARBOR_HOSTNAME="${HARBOR_HOSTNAME:-localhost}"
[ "$HARBOR_HOSTNAME" = wsl-ip ] && HARBOR_HOSTNAME="$(hostname -I | cut -d' ' -f1)"
LAB_DIR="${LAB_DIR:-$HOME/harbor-lab}"
BIN_DIR="$HOME/.local/bin"

mkdir -p "$LAB_DIR" "$BIN_DIR"
cd "$LAB_DIR"

# --- helm (user-local install) ---
if ! command -v helm >/dev/null 2>&1 && [ ! -x "$BIN_DIR/helm" ]; then
  echo ">> installing helm $HELM_VERSION to $BIN_DIR"
  curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" -o helm.tgz
  tar -xzf helm.tgz linux-amd64/helm
  mv linux-amd64/helm "$BIN_DIR/helm" && rm -rf linux-amd64 helm.tgz
fi

# --- harbor online installer ---
if [ ! -d harbor ]; then
  echo ">> downloading Harbor $HARBOR_VERSION online installer"
  curl -fsSL "https://github.com/goharbor/harbor/releases/download/${HARBOR_VERSION}/harbor-online-installer-${HARBOR_VERSION}.tgz" -o harbor.tgz
  tar -xzf harbor.tgz && rm harbor.tgz
fi

cd harbor

# admin password: generated once, kept in $LAB_DIR/.harbor-admin (chmod 600)
if [ ! -f "$LAB_DIR/.harbor-admin" ]; then
  # Harbor requires upper+lower+digit
  printf 'Hb%s9' "$(openssl rand -hex 9)" > "$LAB_DIR/.harbor-admin"
  chmod 600 "$LAB_DIR/.harbor-admin"
fi
ADMIN_PASS="$(cat "$LAB_DIR/.harbor-admin")"

# build harbor.yml from the template: http only, localhost, data under $LAB_DIR
python3 - "$HARBOR_PORT" "$ADMIN_PASS" "$LAB_DIR/data" "$HARBOR_HOSTNAME" <<'PY'
import sys, re
port, pw, data, hostname = sys.argv[1:]
src = open("harbor.yml.tmpl").read().splitlines()
out, in_https = [], False
for line in src:
    if re.match(r"^https:", line):
        in_https = True
    elif in_https and line and not line.startswith((" ", "#")):
        in_https = False
    if in_https:
        out.append("#" + line); continue
    if re.match(r"^hostname:", line):            line = f"hostname: {hostname}"
    elif re.match(r"^  port: 80$", line):        line = f"  port: {port}"
    elif re.match(r"^harbor_admin_password:", line): line = f"harbor_admin_password: {pw}"
    elif re.match(r"^data_volume:", line):       line = f"data_volume: {data}"
    out.append(line)
open("harbor.yml", "w").write("\n".join(out) + "\n")
PY

mkdir -p "$LAB_DIR/data"
echo ">> generating Harbor config (prepare)"
./prepare
# prepare runs as root inside a container; without sudo, compose (as this user)
# can't read the generated env files. Lab-only fix: make config readable via docker.
docker run --rm -v "$PWD/common:/c" busybox chmod -R a+rX /c
echo ">> starting Harbor"
docker compose up -d

echo
echo "Harbor is up: http://${HARBOR_HOSTNAME}:${HARBOR_PORT}  (user: admin, password in $LAB_DIR/.harbor-admin)"
