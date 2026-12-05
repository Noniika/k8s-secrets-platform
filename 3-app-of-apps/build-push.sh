#!/usr/bin/env bash
# STEP 3: package the app-of-apps chart (the ApplicationSets) and push it to <harbor>/$APP_REPO (default platform).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; source "$HERE/../harbor.sh"

harbor_project "${APP_REPO%%/*}"; harbor_login
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -r "$HERE/app-of-apps" "$work/"
sed -i "s#HARBOR_HOST#$HARBOR_HOST#g" "$work"/app-of-apps/applicationsets/*.yaml
helm template x "$work/app-of-apps" | grep -E '^kind:|^  name:' | paste - - | sed 's/^/   /'
pkg=$(helm package "$work/app-of-apps" -d "$work" | sed 's/.*: //')
helm push "$pkg" "oci://$HARBOR_HOST/$APP_REPO" "${HELM_HTTP[@]}" 2>&1 | grep Pushed
