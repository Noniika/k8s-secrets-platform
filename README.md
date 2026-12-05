# k8s secrets platform: ESO + Sealed Secrets via Argo CD, Harbor only

Everything (charts **and** images) comes from Harbor. The internet is touched in exactly one place:
`1-charts/pull.sh`, which mirrors upstream into Harbor. After that, every deploy uses Harbor only.
Work through the folders in order:

```
1-charts/            STEP 1 - mirror upstream charts + images into Harbor (only internet step)
  charts.lst           what to pull (name, upstream source, pinned version, Harbor path)
  pull.sh              download charts -> downloaded/, images -> ~/harbor-lab/images.tar
  push.sh              push charts + images to Harbor under their upstream paths
  downloaded/          the pulled chart .tgz files
  images.txt           images those charts use (generated)

2-argocd/            STEP 2 - install Argo CD itself
  argocd-values.yaml   Argo CD Helm values (Harbor images)
  harbor-repo-secret.yaml  Argo CD repo secrets, one per <harbor> chart repo

3-app-of-apps/       STEP 3 - what Argo CD deploys
  root-app.yaml        the ROOT Application (only thing you kubectl apply)
  app-of-apps/         chart pushed to <harbor>/platform, holds the ApplicationSets
    applicationsets/
      external-secrets.yaml   ApplicationSet: clusters generator + upstream chart + Harbor overrides
      sealed-secrets.yaml     ApplicationSet: clusters generator + upstream chart + Harbor overrides
  build-push.sh        package app-of-apps -> <harbor>/platform

harbor.sh            shared Harbor settings (host, user, http/https) used by all scripts
local-lab/           LOCAL TESTING ONLY - not part of the platform
  install-harbor.sh    Harbor in WSL (http, no sudo)
  kind-e2e.sh          runs steps 1-3 on a throwaway kind cluster and checks the result
  KIND.md              what kind is
```

## How it fits together
```
root-app (Application)                       kubectl apply once
  └─ <harbor>/platform/app-of-apps           chart = the ApplicationSets
       ├─ ApplicationSet external-secrets    clusters generator -> <cluster>-external-secrets
       │    └─ <harbor>/external-secrets/charts/external-secrets (upstream) + valuesObject overrides
       └─ ApplicationSet sealed-secrets      clusters generator -> <cluster>-sealed-secrets
            └─ <harbor>/bitnami/sealed-secrets (upstream) + valuesObject overrides
all pods pull images from <harbor>/<upstream path>, e.g. <harbor>/bitnami/sealed-secrets-controller
```

## What the ApplicationSets override (everything else = upstream defaults)
| Chart | Value | Why |
|---|---|---|
| external-secrets | `image.repository`, `webhook.image.repository`, `certController.image.repository` | images from Harbor |
| external-secrets | `global.imagePullSecrets: [harbor-pull]` | Harbor projects are private |
| sealed-secrets | `image.registry`, `image.repository` | image from Harbor |
| sealed-secrets | `image.pullSecrets: [harbor-pull]` | Harbor projects are private |
| sealed-secrets | `fullnameOverride: sealed-secrets-controller` | the name `kubeseal` expects by default |

## Harbor projects
Everything keeps its upstream path; only the registry host changes. The first path segment is the Harbor project.
| Upstream | Harbor |
|---|---|
| `oci://ghcr.io/external-secrets/charts/external-secrets` | `<harbor>/external-secrets/charts/external-secrets` |
| `https://bitnami.github.io/sealed-secrets` (chart `sealed-secrets`) | `<harbor>/bitnami/sealed-secrets` |
| `https://argoproj.github.io/argo-helm` (chart `argo-cd`, lab only) | `<harbor>/argoproj/argo-cd` |
| `ghcr.io/external-secrets/external-secrets` | `<harbor>/external-secrets/external-secrets` |
| `docker.io/bitnami/sealed-secrets-controller` | `<harbor>/bitnami/sealed-secrets-controller` |
| `quay.io/argoproj/argocd`, `ghcr.io/dexidp/dex`, `ecr-public.aws.com/docker/library/redis` (lab only) | `<harbor>/argoproj/argocd`, `<harbor>/dexidp/dex`, `<harbor>/docker/library/redis` |
| our app-of-apps chart | `<harbor>/platform/app-of-apps` |

Projects are created (private) by the scripts: `external-secrets`, `bitnami`, `platform` (+ `argoproj`, `dexidp`, `docker` for the lab Argo CD).

## Run it against a real Harbor
```bash
export HARBOR_HOST=harbor.corp PLAIN_HTTP=0 HARBOR_USER='robot$ci' HARBOR_PASS=...
bash 1-charts/pull.sh              # internet side
bash 1-charts/push.sh
bash 3-app-of-apps/build-push.sh   # fills HARBOR_HOST in the ApplicationSets
```
Then in the Argo CD cluster (replace `HARBOR_HOST` in the files first):
```bash
helm install argocd oci://$HARBOR_HOST/argoproj/argo-cd --version 10.20.4 \
  -n argocd --create-namespace -f 2-argocd/argocd-values.yaml
kubectl apply -f 2-argocd/harbor-repo-secret.yaml     # pull-only robot creds, one secret per chart repo
kubectl apply -f 3-app-of-apps/root-app.yaml
```
Register your Rancher clusters in Argo CD; each ApplicationSet installs its chart on every
cluster matched by its clusters generator (edit the selector to target labelled clusters).

## Local lab (WSL)
```bash
HARBOR_HOSTNAME=wsl-ip bash local-lab/install-harbor.sh   # once
bash 1-charts/pull.sh                                     # once
bash local-lab/kind-e2e.sh all      # robot, push, Argo CD, root app, checks
bash local-lab/kind-e2e.sh down     # delete the cluster
```
Checks: root + both apps Synced/Healthy, every pod image is from Harbor, an ExternalSecret
produces a Secret, and a kubeseal'd SealedSecret is decrypted into a Secret.

Argo CD UI (lab): always on **https://localhost:8443** while the cluster runs (kind maps it to the
Argo CD NodePort, no port-forward needed). User `admin`, password `123456`.
Both are lab-only settings in `local-lab/kind-e2e.sh` (`ARGOCD_ADMIN_PASSWORD`, `UI_PORT`); `2-argocd/` for
real clusters keeps Argo CD's random initial password and a ClusterIP service.

## Change or upgrade something
Argo CD only sees a change to app-of-apps when its chart **version** changes.
- **Any change in `applicationsets/`** (values, cluster selector, chart version): bump
  `3-app-of-apps/app-of-apps/Chart.yaml` version + `targetRevision` in `root-app.yaml`, run `3-app-of-apps/build-push.sh`.
- **New upstream version:** edit `1-charts/charts.lst`, run pull -> push, then change `targetRevision`
  in that ApplicationSet and do the step above.
- **New secret type:** add the upstream chart to `charts.lst` (with its Harbor path) and a new file in `applicationsets/`.

## Production
See [PRODUCTION.md](PRODUCTION.md) for rolling out to an existing on-prem Argo CD + Harbor without scripts: exact chart/image list, Harbor paths, manual commands.

## Notes
- Sealed Secrets upstream repo moved to `https://bitnami.github.io/sealed-secrets` (old bitnami-labs URL is 404).
- `harbor-pull` imagePullSecret must exist in `argocd`, `external-secrets`, `kube-system` on every cluster
  (or remove it from the values and give nodes Harbor auth via RKE2 `registries.yaml`).
- Harbor over HTTP is lab-only. Use HTTPS + your CA in real clusters.
