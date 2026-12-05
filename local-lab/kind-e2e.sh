#!/usr/bin/env bash
# LOCAL LAB: end-to-end test of 1-charts -> 2-argocd -> 3-app-of-apps on a throwaway kind cluster.
#
#   bash local-lab/kind-e2e.sh all          # full run
#   bash local-lab/kind-e2e.sh <phase>      # tools|cluster|robot|push|argocd|root|wait|images|functional
#   bash local-lab/kind-e2e.sh down         # delete the kind cluster
#
# Needs: Harbor from local-lab/install-harbor.sh (HARBOR_HOSTNAME=wsl-ip)
#        and charts downloaded once with 1-charts/pull.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; source "$ROOT/harbor.sh"
CLUSTER="${CLUSTER:-harbor-e2e}"
ARGO_CHART_VERSION="${ARGO_CHART_VERSION:-10.20.4}"
# LAB ONLY: fixed Argo CD admin password + UI always on https://localhost:$UI_PORT
ARGOCD_ADMIN_PASSWORD="${ARGOCD_ADMIN_PASSWORD:-123456}"
UI_PORT="${UI_PORT:-8443}"
ROBOT_FILE="$LAB_DIR/.robot-argocd.json"
K="kubectl --context kind-$CLUSTER"
step() { echo; echo "======== $* ========"; }
robot_field() { python3 -c "import json;print(json.load(open('$ROBOT_FILE'))['$1'])"; }
fill() { sed "s#HARBOR_HOST#$HARBOR_HOST#g" "$1"; }   # replace placeholder with lab Harbor

tools() {
  step "tools: kind, kubectl, kubeseal -> ~/.local/bin"
  mkdir -p "$HOME/.local/bin"; cd "$HOME/.local/bin"
  latest() { curl -fsSL "https://api.github.com/repos/$1/releases/latest" | python3 -c 'import json,sys;print(json.load(sys.stdin)["tag_name"])'; }
  command -v kind >/dev/null || { v=$(latest kubernetes-sigs/kind); curl -fsSLo kind "https://kind.sigs.k8s.io/dl/$v/kind-linux-amd64"; chmod +x kind; }
  command -v kubectl >/dev/null || { v=$(curl -fsSL https://dl.k8s.io/release/stable.txt); curl -fsSLo kubectl "https://dl.k8s.io/release/$v/bin/linux/amd64/kubectl"; chmod +x kubectl; }
  command -v kubeseal >/dev/null || { v=$(latest bitnami/sealed-secrets); curl -fsSL "https://github.com/bitnami/sealed-secrets/releases/download/$v/kubeseal-${v#v}-linux-amd64.tar.gz" | tar -xz kubeseal; }
  cd "$ROOT"; kind version
}

cluster() {
  step "cluster: kind '$CLUSTER', containerd told Harbor $HARBOR_HOST is plain HTTP"
  # host port $UI_PORT -> node port 30443 (Argo CD UI), so no port-forward is needed
  kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || cat <<EOF | kind create cluster --name "$CLUSTER" --config=-
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30443
        hostPort: $UI_PORT
EOF
  for n in $(kind get nodes --name "$CLUSTER"); do
    docker exec "$n" mkdir -p "/etc/containerd/certs.d/$HARBOR_HOST"
    printf 'server = "http://%s"\n[host."http://%s"]\n  capabilities = ["pull", "resolve"]\n' "$HARBOR_HOST" "$HARBOR_HOST" \
      | docker exec -i "$n" tee "/etc/containerd/certs.d/$HARBOR_HOST/hosts.toml" >/dev/null
  done
  $K wait --for=condition=Ready nodes --all --timeout=120s
}

robot() {
  step "robot: pull-only Harbor account for the cluster (all platform projects)"
  local api="$SCHEME://$HARBOR_HOST/api/v2.0" perm='"access":[{"resource":"repository","action":"pull"}]' p perms=""
  for p in $(harbor_projects); do
    harbor_project "$p"; perms+="${perms:+,}{\"kind\":\"project\",\"namespace\":\"$p\",$perm}"
  done
  id=$(curl -fsS -u "$HARBOR_USER:$HARBOR_PASS" "$api/robots?q=name%3Dargocd" | python3 -c 'import json,sys;r=json.load(sys.stdin);print(r[0]["id"] if r else "")')
  [ -n "$id" ] && curl -fsS -u "$HARBOR_USER:$HARBOR_PASS" -X DELETE "$api/robots/$id"
  curl -fsS -u "$HARBOR_USER:$HARBOR_PASS" -H 'Content-Type: application/json' -X POST "$api/robots" -d "{
    \"name\":\"argocd\",\"level\":\"system\",\"duration\":-1,\"disable\":false,\"permissions\":[$perms]}" \
    | (umask 077; cat > "$ROBOT_FILE")
  echo "robot $(robot_field name) created (secret in $ROBOT_FILE)"
}

push() {
  step "1-charts/push.sh  (upstream charts + images -> Harbor)"
  bash "$ROOT/1-charts/push.sh"
  step "3-app-of-apps/build-push.sh  (ApplicationSets chart -> Harbor/$APP_REPO)"
  bash "$ROOT/3-app-of-apps/build-push.sh"
}

argocd() {
  step "2-argocd: Argo CD from Harbor + Harbor repo secret"
  local user pass; user=$(robot_field name); pass=$(robot_field secret)
  for ns in argocd external-secrets kube-system; do
    $K create namespace "$ns" --dry-run=client -o yaml | $K apply -f - >/dev/null
    $K -n "$ns" create secret docker-registry harbor-pull --docker-server="$HARBOR_HOST" \
      --docker-username="$user" --docker-password="$pass" --dry-run=client -o yaml | $K apply -f - >/dev/null
  done
  fill "$ROOT/2-argocd/argocd-values.yaml" > /tmp/argo-values.yaml
  # lab-only extras: NodePort UI (mapped to localhost:$UI_PORT) + fixed admin password (bcrypt)
  local hash; hash=$(docker run --rm "$DOCKER_HOST_NAME/argoproj/argocd:v3.6.4" \
    argocd account bcrypt --password "$ARGOCD_ADMIN_PASSWORD")
  cat > /tmp/argo-lab.yaml <<EOF
server:
  service:
    type: NodePort
    nodePortHttps: 30443
configs:
  secret:
    argocdServerAdminPassword: '$hash'
EOF
  harbor_login
  helm --kube-context "kind-$CLUSTER" upgrade --install argocd "oci://$HARBOR_HOST/argoproj/argo-cd" \
    --version "$ARGO_CHART_VERSION" "${HELM_HTTP[@]}" -n argocd -f /tmp/argo-values.yaml -f /tmp/argo-lab.yaml \
    --wait --timeout 10m | head -4
  $K -n argocd delete secret argocd-initial-admin-secret --ignore-not-found >/dev/null
  # = 2-argocd/harbor-repo-secret.yaml filled with the robot creds (+ http for the lab):
  # one repository secret per Harbor chart repo (our app-of-apps + each upstream path in charts.lst)
  $K -n argocd delete secret harbor-charts harbor-creds --ignore-not-found >/dev/null   # older layouts
  $K -n argocd delete secret -l argocd.argoproj.io/secret-type=repository --ignore-not-found >/dev/null
  local r n
  for r in "$APP_REPO" $(grep -vE '^\s*(#|$)' "$ROOT/1-charts/charts.lst" | awk '{print $4}' | sort -u); do
    n="harbor-${r//\//-}"
    $K -n argocd create secret generic "$n" --from-literal=type=helm --from-literal=name="$n" \
      --from-literal=url="$HARBOR_HOST/$r" --from-literal=enableOCI=true --from-literal=insecureOCIForceHttp=true \
      --from-literal=username="$user" --from-literal=password="$pass" \
      --dry-run=client -o yaml | $K apply -f - >/dev/null
    $K -n argocd label secret "$n" argocd.argoproj.io/secret-type=repository --overwrite >/dev/null
    echo "repo secret $n -> $HARBOR_HOST/$r"
  done
}

root() {
  step "3-app-of-apps: root Application -> ApplicationSets -> apps"
  fill "$ROOT/3-app-of-apps/root-app.yaml" | $K apply -f -
}

wait_apps() {
  step "wait: Argo CD apps Synced/Healthy"
  local out n ok
  for i in $(seq 1 60); do
    out=$($K -n argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status --no-headers 2>/dev/null || true)
    n=$(echo "$out" | grep -c . || true); ok=$(echo "$out" | grep -c 'Synced *Healthy' || true)
    if [ "$n" -ge 3 ] && [ "$n" = "$ok" ]; then   # root + one app per secret type
      echo "$out"; echo "ApplicationSets:"; $K -n argocd get applicationsets --no-headers | sed 's/^/   /'; return 0; fi
    sleep 10
  done
  echo "$out"; $K -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}: {.status.conditions}{"\n"}{end}'; return 1
}

images() {
  step "images: every running image must come from Harbor"
  { for ns in argocd external-secrets; do
      $K get pods -n $ns -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}'; done
    $K get pods -n kube-system -l app.kubernetes.io/name=sealed-secrets -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}'
  } | sort -u | while read -r i; do
    if [[ $i == "$HARBOR_HOST"/* ]]; then echo "   ok   $i"; else echo "   FAIL $i"; exit 1; fi
  done
}

functional() {
  step "functional: ExternalSecret -> Secret, SealedSecret -> Secret"
  cat <<'EOF' | $K apply -f - >/dev/null 2>&1
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata: {name: fake}
spec:
  provider:
    fake:
      data:
        - key: /demo/db
          value: hello-from-eso
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: demo, namespace: default}
spec:
  refreshInterval: 1m
  secretStoreRef: {kind: ClusterSecretStore, name: fake}
  target: {name: demo-eso}
  data:
    - secretKey: password
      remoteRef: {key: /demo/db}
EOF
  for i in $(seq 1 30); do $K get secret demo-eso >/dev/null 2>&1 && break; sleep 2; done
  v=$($K get secret demo-eso -o jsonpath='{.data.password}' | base64 -d)
  [ "$v" = hello-from-eso ] && echo "   ok   ESO created Secret demo-eso" || { echo "   FAIL ESO"; exit 1; }

  $K create secret generic demo-sealed --from-literal=password=hello-from-sealed --dry-run=client -o yaml \
    | kubeseal --context "kind-$CLUSTER" --controller-namespace kube-system -o yaml > /tmp/demo-sealed.yaml
  ! grep -q hello-from-sealed /tmp/demo-sealed.yaml && echo "   ok   SealedSecret is encrypted (safe for Git)"
  $K apply -f /tmp/demo-sealed.yaml >/dev/null
  for i in $(seq 1 30); do $K get secret demo-sealed >/dev/null 2>&1 && break; sleep 2; done
  v=$($K get secret demo-sealed -o jsonpath='{.data.password}' | base64 -d)
  [ "$v" = hello-from-sealed ] && echo "   ok   controller decrypted Secret demo-sealed" || { echo "   FAIL sealed"; exit 1; }
}

down() { kind delete cluster --name "$CLUSTER"; }

case "${1:-all}" in
  tools) tools;; cluster) cluster;; robot) robot;; push) push;; argocd) argocd;; root) root;;
  wait) wait_apps;; images) images;; functional) functional;; down) down;;
  all) tools; cluster; robot; push; argocd; root; wait_apps; images; functional
       echo; echo "E2E PASSED (Harbor $HARBOR_HOST). Delete the cluster: bash local-lab/kind-e2e.sh down"
       echo "Argo CD UI: https://localhost:$UI_PORT  (user admin, password from ARGOCD_ADMIN_PASSWORD, default in this script)";;
  *) echo "usage: $0 all|tools|cluster|robot|push|argocd|root|wait|images|functional|down"; exit 1;;
esac
