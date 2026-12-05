#!/usr/bin/env bash
# STEP 1b (registry side): push downloaded upstream charts and images to Harbor,
# keeping the upstream path (only the registry host changes):
#   charts -> <harbor>/<harbor path from charts.lst>/<name>:<version>
#   images -> <harbor>/<path without registry>:<tag>   e.g. <harbor>/bitnami/sealed-secrets-controller:0.41.2
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; source "$HERE/../harbor.sh"
IMAGES_TAR="${IMAGES_TAR:-$LAB_DIR/images.tar}"

for p in $(harbor_projects); do harbor_project "$p"; done
harbor_login docker

grep -vE '^\s*(#|$)' "$HERE/charts.lst" | while read -r name src ver dest; do
  helm push "$HERE/downloaded/$name-$ver.tgz" "oci://$HARBOR_HOST/$dest" "${HELM_HTTP[@]}" 2>&1 | grep Pushed
done

docker load -q -i "$IMAGES_TAR" >/dev/null
while read -r img; do
  dst="$DOCKER_HOST_NAME/$(strip_registry "$img")"
  docker tag "$img" "$dst" && docker push -q "$dst" >/dev/null && echo "Pushed: $dst"
done < "$HERE/images.txt"
