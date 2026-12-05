# Shared Harbor settings, sourced by every script. Override any of these via env.
#   Lab defaults: Harbor on http://<WSL IP>:8080, admin password in ~/harbor-lab/.harbor-admin
#   Real Harbor:  HARBOR_HOST=harbor.corp PLAIN_HTTP=0 HARBOR_USER='robot$ci' HARBOR_PASS=...
export PATH="$HOME/.local/bin:$PATH"
LAB_DIR="${LAB_DIR:-$HOME/harbor-lab}"
HARBOR_HOST="${HARBOR_HOST:-$(hostname -I | cut -d' ' -f1):8080}"
HARBOR_USER="${HARBOR_USER:-admin}"
HARBOR_PASS="${HARBOR_PASS:-$(cat "$LAB_DIR/.harbor-admin" 2>/dev/null || true)}"
PLAIN_HTTP="${PLAIN_HTTP:-1}"

# Harbor layout: everything keeps its upstream path, only the registry host changes.
#   ghcr.io/external-secrets/external-secrets:v2.15.0 -> HARBOR/external-secrets/external-secrets:v2.15.0
#   the first path segment is the Harbor project (external-secrets, bitnami, ...)
#   upstream charts: Harbor path is the 4th column of 1-charts/charts.lst
APP_REPO="${APP_REPO:-platform}"   # where our own app-of-apps chart goes (HARBOR/platform/app-of-apps)

# ghcr.io/x/y:tag -> x/y:tag ; docker.io/x/y -> x/y ; redis:7 -> library/redis:7
strip_registry() {
  local ref="$1" first="${1%%/*}"
  if [[ $ref != */* ]]; then echo "library/$ref"
  elif [[ $first == *.* || $first == *:* || $first == localhost ]]; then echo "${ref#*/}"
  else echo "$ref"; fi
}

# every Harbor project this platform uses (first path segment of every chart/image + APP_REPO)
harbor_projects() {
  local here; here="$(dirname "${BASH_SOURCE[0]}")/1-charts"
  { echo "${APP_REPO%%/*}"
    grep -vE '^\s*(#|$)' "$here/charts.lst" | awk '{print $4}' | cut -d/ -f1
    [ -f "$here/images.txt" ] && while read -r i; do strip_registry "$i" | cut -d/ -f1; done < "$here/images.txt"
  } | sort -u
}

if [ "$PLAIN_HTTP" = 1 ]; then SCHEME=http; HELM_HTTP=(--plain-http); else SCHEME=https; HELM_HTTP=(); fi
# Docker only allows plain-http registries on localhost without daemon config (needs sudo),
# so in the lab docker pushes via localhost:<port>. Same Harbor, same image paths.
if [ "$PLAIN_HTTP" = 1 ]; then DOCKER_HOST_NAME="localhost:${HARBOR_HOST##*:}"; else DOCKER_HOST_NAME="$HARBOR_HOST"; fi

harbor_project() {   # create project if missing
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' -u "$HARBOR_USER:$HARBOR_PASS" \
    -H 'Content-Type: application/json' -X POST "$SCHEME://$HARBOR_HOST/api/v2.0/projects" \
    -d "{\"project_name\":\"$1\",\"metadata\":{\"public\":\"false\"}}")
  case $code in 201) echo ">> created Harbor project $1";; 409) ;;
    *) echo "!! creating Harbor project $1 failed (HTTP $code)"; return 1;; esac
}

harbor_login() {
  echo "$HARBOR_PASS" | helm registry login "$HARBOR_HOST" "${HELM_HTTP[@]}" -u "$HARBOR_USER" --password-stdin >/dev/null 2>&1
  if [ "${1:-}" = docker ]; then
    echo "$HARBOR_PASS" | docker login "$DOCKER_HOST_NAME" -u "$HARBOR_USER" --password-stdin >/dev/null 2>&1
  fi
}
