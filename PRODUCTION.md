# Production rollout (on-prem, existing Argo CD + Harbor, no scripts)

This guide assumes you **already have** Argo CD, Harbor and the target clusters. It uses plain `helm`,
`docker` and `kubectl` commands. The scripts in this repo are only for the local lab.

**Harbor layout rule:** every chart and image keeps its upstream path. Only the registry host changes,
and the first path segment becomes the Harbor project.
```
ghcr.io/external-secrets/external-secrets:v2.15.0   ->  harbor.corp/external-secrets/external-secrets:v2.15.0
docker.io/bitnami/sealed-secrets-controller:0.41.2  ->  harbor.corp/bitnami/sealed-secrets-controller:0.41.2
```
In the examples below, replace `harbor.corp` with your Harbor host.

---

## 1. What you need

### Helm charts
| Chart | Version | Upstream | Harbor (push target → final ref) | Harbor project |
|---|---|---|---|---|
| `external-secrets` | `2.15.0` | `oci://ghcr.io/external-secrets/charts/external-secrets` | `oci://harbor.corp/external-secrets/charts` → `.../charts/external-secrets:2.15.0` | `external-secrets` |
| `sealed-secrets` | `2.22.0` | `https://bitnami.github.io/sealed-secrets` (Helm repo) | `oci://harbor.corp/bitnami` → `.../bitnami/sealed-secrets:2.22.0` | `bitnami` |
| `app-of-apps` | `1.0.0` | this repo, [3-app-of-apps/app-of-apps](3-app-of-apps/app-of-apps) | `oci://harbor.corp/platform` → `.../platform/app-of-apps:1.0.0` | `platform` |

`sealed-secrets` comes from a classic Helm repo with no OCI path. It goes under `bitnami`, the
org that publishes it.

### Container images
| Image | Harbor | Harbor project |
|---|---|---|
| `ghcr.io/external-secrets/external-secrets:v2.15.0` | `harbor.corp/external-secrets/external-secrets:v2.15.0` | `external-secrets` |
| `docker.io/bitnami/sealed-secrets-controller:0.41.2` | `harbor.corp/bitnami/sealed-secrets-controller:0.41.2` | `bitnami` |

The ESO controller, webhook and cert-controller all use the same image.

### CLI
| File | From |
|---|---|
| `kubeseal-0.41.2-linux-amd64.tar.gz` | `https://github.com/bitnami/sealed-secrets/releases/download/v0.41.2/kubeseal-0.41.2-linux-amd64.tar.gz` |

### From this repo
| Path | Why |
|---|---|
| `3-app-of-apps/app-of-apps/` | the chart that holds the ApplicationSets |
| `3-app-of-apps/root-app.yaml` | the one Application you apply |
| `2-argocd/harbor-repo-secret.yaml` | Argo CD credentials, one secret for each Harbor chart repo |

You don't need `2-argocd/argocd-values.yaml`, `1-charts/`, `local-lab/`, or any `*.sh` file.

---

## 2. Download (internet side)
Needs `helm` ≥ 3.8 and `docker`.
```bash
mkdir bundle && cd bundle
helm pull oci://ghcr.io/external-secrets/charts/external-secrets --version 2.15.0
helm pull sealed-secrets --repo https://bitnami.github.io/sealed-secrets --version 2.22.0

docker pull ghcr.io/external-secrets/external-secrets:v2.15.0
docker pull docker.io/bitnami/sealed-secrets-controller:0.41.2
docker save -o images.tar \
  ghcr.io/external-secrets/external-secrets:v2.15.0 \
  docker.io/bitnami/sealed-secrets-controller:0.41.2

curl -fLO https://github.com/bitnami/sealed-secrets/releases/download/v0.41.2/kubeseal-0.41.2-linux-amd64.tar.gz
cp -r /path/to/k8s-secrets-platform .
sha256sum *.tgz *.tar *.tar.gz > SHA256SUMS
```
Copy the whole `bundle/` folder across.

> **CPU architecture:** `docker pull` fetches only the platform of the machine running it. If the prod nodes
> use a different one, add `--platform linux/arm64` (or whatever they run), or copy with `skopeo copy --all`.

---

## 3. Harbor setup (once)
- Create the **private** projects `external-secrets`, `bitnami` and `platform` if they don't exist.
- **Push robot:** push + pull on those three projects. You use it in step 4.
- **Pull robot:** pull only on those three projects. Argo CD and the cluster nodes use it.

---

## 4. Push to Harbor (on-prem side)
```bash
cd bundle && sha256sum -c SHA256SUMS
H=harbor.corp
helm registry login $H -u 'robot$push'
docker login $H -u 'robot$push'

# charts (helm push appends the chart name: .../charts/external-secrets, .../bitnami/sealed-secrets)
helm push external-secrets-2.15.0.tgz oci://$H/external-secrets/charts
helm push sealed-secrets-2.22.0.tgz   oci://$H/bitnami

# images
docker load -i images.tar
docker tag  ghcr.io/external-secrets/external-secrets:v2.15.0  $H/external-secrets/external-secrets:v2.15.0
docker tag  docker.io/bitnami/sealed-secrets-controller:0.41.2 $H/bitnami/sealed-secrets-controller:0.41.2
docker push $H/external-secrets/external-secrets:v2.15.0
docker push $H/bitnami/sealed-secrets-controller:0.41.2
```

---

## 5. Edit and push `app-of-apps`
Edit these files in `k8s-secrets-platform/`:

| File | Change |
|---|---|
| `3-app-of-apps/app-of-apps/applicationsets/*.yaml` | Replace `HARBOR_HOST` with `harbor.corp` |
| same files | **Change `- clusters: {}` to a label selector.** `{}` deploys to *every* cluster Argo CD manages, including `in-cluster`. Example: `- clusters: {selector: {matchLabels: {external-secrets: enabled}}}` |
| same files | Delete the `harbor-pull` lines if the nodes authenticate to Harbor themselves (step 6a) |
| `3-app-of-apps/root-app.yaml` | Replace `HARBOR_HOST` with `harbor.corp` |
| `2-argocd/harbor-repo-secret.yaml` | Replace `HARBOR_HOST`, then set the pull robot username and password in all 3 blocks. **Don't commit real credentials** |

```bash
sed -i 's#HARBOR_HOST#harbor.corp#g' 3-app-of-apps/app-of-apps/applicationsets/*.yaml \
  3-app-of-apps/root-app.yaml 2-argocd/harbor-repo-secret.yaml
helm package 3-app-of-apps/app-of-apps                   # -> app-of-apps-1.0.0.tgz
helm push app-of-apps-1.0.0.tgz oci://$H/platform
```

---

## 6. Prepare Argo CD and the clusters

### Argo CD (existing)
- You need **v2.8 or later** (`goTemplate`, `helm.valuesObject`).
- The files use namespace `argocd`. If yours is different, change `metadata.namespace` in
  `root-app.yaml`, `harbor-repo-secret.yaml` and both ApplicationSets.
- **Harbor credentials:** `kubectl apply -f 2-argocd/harbor-repo-secret.yaml`. It holds one repository secret
  for each Harbor chart repo: `platform`, `external-secrets/charts` and `bitnami`. All three use the same
  pull robot. When you add another upstream chart repo later, copy one block and change `name` and `url`.
- If Harbor uses an internal CA, Argo CD must trust it:
  ```bash
  kubectl -n argocd patch cm argocd-tls-certs-cm --type merge \
    -p "{\"data\":{\"harbor.corp\":\"$(sed ':a;N;$!ba;s/\n/\\n/g' corp-ca.pem)\"}}"
  ```
- The apps use AppProject `default`. If yours is locked down, allow Harbor as a source
  and the target clusters and namespaces as destinations.

### Target clusters: let nodes pull from Harbor (choose one)
**a) Node-level auth (recommended on RKE2/Rancher):** add this to `/etc/rancher/rke2/registries.yaml` on every node, then restart rke2.
```yaml
configs:
  "harbor.corp":
    auth: { username: "robot$pull", password: "..." }
    tls:  { ca_file: /etc/ssl/certs/corp-ca.pem }
```
**b) `harbor-pull` imagePullSecret:** create it before the first sync.
```bash
kubectl create ns external-secrets
for ns in external-secrets kube-system; do
  kubectl -n $ns create secret docker-registry harbor-pull \
    --docker-server=harbor.corp --docker-username='robot$pull' --docker-password='...'
done
```

### Conflicts
- If ESO or Sealed Secrets is already installed on a target cluster, remove it first or leave that cluster unlabelled.
- If you replace an existing Sealed Secrets controller, **copy its sealing key over first**.
  Otherwise SealedSecrets that already exist can't be decrypted.

---

## 7. Deploy
```bash
kubectl apply -f 3-app-of-apps/root-app.yaml
argocd cluster set <cluster> --label external-secrets=enabled --label sealed-secrets=enabled
```
To give people the kubeseal CLI: `tar -xzf kubeseal-0.41.2-linux-amd64.tar.gz kubeseal && sudo install kubeseal /usr/local/bin/`

## 8. Verify
```bash
kubectl -n argocd get applications     # secrets-root, <cluster>-external-secrets, <cluster>-sealed-secrets: Synced Healthy
# on a target cluster:
kubectl -n external-secrets get pods -o jsonpath='{..image}' | tr ' ' '\n' | sort -u   # harbor.corp/external-secrets/...
kubectl -n kube-system get deploy sealed-secrets-controller
kubeseal --fetch-cert >/dev/null && echo kubeseal OK
```

---

## 9. Day 2
- **Back up the Sealed Secrets key on every cluster**, and keep the backup out of Git:
  `kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-key-<cluster>.yaml`
- **ESO needs a backend.** Create a `ClusterSecretStore` for Vault, CyberArk or whatever you use.
- **Change an ApplicationSet:** bump `version` in `app-of-apps/Chart.yaml` and `targetRevision` in `root-app.yaml`,
  then run `helm package` + `helm push` (step 5) and `kubectl apply -f root-app.yaml`.
- **Upgrade ESO or Sealed Secrets:** download and push the new chart and image versions (steps 2 and 4,
  same Harbor paths). Then change `targetRevision` in the ApplicationSet and do the step above.
  Check upstream release notes for CRD changes first.
- **Add another upstream chart:** apply the same rule. For example `oci://registry-1.docker.io/bitnamicharts/redis`
  goes to `oci://harbor.corp/bitnamicharts`, and `docker.io/bitnami/redis:x` goes to `harbor.corp/bitnami/redis:x`.
