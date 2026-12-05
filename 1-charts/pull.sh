#!/usr/bin/env bash
# STEP 1a (internet side): download upstream charts + the images they use.
#   charts -> 1-charts/downloaded/*.tgz
#   images -> 1-charts/images.txt (list) and $LAB_DIR/images.tar (big, kept out of OneDrive)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; source "$HERE/../harbor.sh"
OUT="$HERE/downloaded"; IMAGES_TAR="${IMAGES_TAR:-$LAB_DIR/images.tar}"
mkdir -p "$OUT" "$(dirname "$IMAGES_TAR")"
: > "$HERE/images.txt"

grep -vE '^\s*(#|$)' "$HERE/charts.lst" | while read -r name src ver _dest; do
  echo ">> chart $name $ver"
  if [[ $src == oci://* ]]; then helm pull "$src" --version "$ver" -d "$OUT"
  else helm pull "$name" --repo "$src" --version "$ver" -d "$OUT"; fi
  helm template probe "$OUT/$name-$ver.tgz" -n probe 2>/dev/null \
    | sed -nE 's/^[[:space:]]*(- )?image:[[:space:]]*["'\'']?([^"'\'' ]+).*/\2/p' >> "$HERE/images.txt"
done
sort -u -o "$HERE/images.txt" "$HERE/images.txt"

echo ">> images:"; sed 's/^/   /' "$HERE/images.txt"
while read -r img; do docker pull -q "$img" >/dev/null; done < "$HERE/images.txt"
docker save -o "$IMAGES_TAR" $(cat "$HERE/images.txt")
echo "done: charts in $OUT, images in $IMAGES_TAR ($(du -h "$IMAGES_TAR" | cut -f1))"
