# kind (Kubernetes IN Docker) - quick explainer for this lab

> Context: prod = Rancher-managed RKE2/K3s. Local = kind on WSL2 (Ubuntu, Docker 29), used to test
> Argo CD + Harbor (OCI Helm charts) deploying External Secrets Operator and Sealed Secrets.
> Reference: https://kind.sigs.k8s.io/

## 1. What kind is and how it works

- Each Kubernetes **node is a Docker container** (image `kindest/node:<k8s-version>`) that runs systemd, **containerd** and the **kubelet** inside it.
- kind bootstraps the cluster with **kubeadm** (control-plane first, then workers join). Default CNI is `kindnetd`, default storage is `local-path-provisioner`.
- Pods run as containers *inside* the node container (nested containerd), so the node has its **own image store**, separate from your host Docker images.
- All node containers sit on a Docker network called **`kind`**.
- `kind create cluster --name lab` merges a kubeconfig entry and sets the context **`kind-lab`** (default cluster name `kind` gives `kind-kind`).

## 2. kind vs the alternatives

| Tool | What it is | Best for |
|---|---|---|
| **kind** | Upstream kubeadm K8s in Docker containers | CI, throwaway e2e tests, testing against exact upstream K8s versions |
| **k3d** | K3s in Docker containers | Fast local clusters that behave like your **K3s** prod (Traefik, ServiceLB, SQLite/etcd) |
| **minikube** | VM or container driver, many add-ons | Single-dev laptop clusters, add-on driven demos |
| **RKE2/K3s** | Real distributions on hosts/VMs | Production; local only if you need near-prod parity |

**Why kind for this lab:** fast create/delete (about a minute), declarative config, pinned K8s version, multi-node on one host, ideal for "does Argo CD sync ESO/Sealed Secrets from Harbor charts?" tests.

**What kind does NOT represent from Rancher prod:**
- No Rancher agent / cattle-cluster-agent, no Rancher projects, RBAC or Fleet.
- No RKE2 defaults: secrets encryption at rest, CIS hardening profile, Canal/Calico/Cilium CNI, bundled ingress-nginx, PSA config.
- No real `LoadBalancer` (Services stay `<pending>` unless you add MetalLB or `cloud-provider-kind`); access via `extraPortMappings`, NodePort or `kubectl port-forward`.
- Single host: "multi-node" shares one kernel, disk and network; no real HA or failure domains.

## 3. Networking gotchas (important for Harbor)

**`localhost` is not your WSL host.** Inside a node (and inside a pod) `localhost` is that container. A Harbor running on the WSL host at `localhost:8080` is unreachable as `localhost` from the cluster.

Options to reach a host-side registry:
- Use the WSL VM IP (`hostname -I`) or the `kind` network gateway, and make Harbor listen on it.
- Better: run the registry as a container and **attach it to the `kind` network** so nodes resolve it by name:
  `docker network connect kind <harbor-or-registry-container>`

**Two different "pullers" - configure both:**

| Who pulls | What | How it is configured |
|---|---|---|
| containerd on each node | Container images | `/etc/containerd/certs.d/<host>/hosts.toml` + node-level auth |
| Argo CD repo-server (a pod) | OCI Helm charts | Argo CD repository secret (`enableOCI`, creds, `insecure`/CA); uses pod DNS, ignores containerd config |

**containerd registry config (current kind guidance).** containerd reads per-registry dirs under `/etc/containerd/certs.d`. Node images from kind v0.27.0+ enable this already; for older images add:

```yaml
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry]
    config_path = "/etc/containerd/certs.d"
```

Then in each node, `/etc/containerd/certs.d/localhost:5001/hosts.toml` (plain-HTTP registry example from the kind docs):

```toml
[host."http://kind-registry:5000"]
```

Pod specs keep using `localhost:5001/...`; containerd reroutes it. Plain HTTP works via the `http://` scheme; for self-signed HTTPS (typical Harbor), mount the CA and add `ca = "/path/ca.crt"` (or `skip_verify = true` for a lab only).

**Registry auth:**
- `imagePullSecrets` - standard, portable, kind needs nothing special. Mirrors prod.
- Node-level: mount a Docker `config.json` at `/var/lib/kubelet/config.json` via `extraMounts`. It must contain inline `auths` (no `credsStore`/`credHelpers` - helpers don't exist in the node).
- **`kind load docker-image`** - skip the registry for images entirely (does not help Argo CD fetch charts).

## 4. Everyday commands

`kind-lab.yaml` (1 control plane + 2 workers, ingress port mapped):

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: lab
nodes:
- role: control-plane
  image: kindest/node:v1.33.1   # pin; match a version in `kind` release notes
  extraPortMappings:
  - containerPort: 30443
    hostPort: 8443
- role: worker
- role: worker
```

```bash
kind create cluster --config kind-lab.yaml      # create
kind get clusters                               # list clusters
kind get nodes --name lab                       # list node containers
kubectl config use-context kind-lab             # switch context
kubectl get nodes -o wide
kind get kubeconfig --name lab > lab.kubeconfig # standalone kubeconfig
kind load docker-image myimg:dev --name lab     # side-load an image to all nodes
docker exec -it lab-control-plane crictl images # inspect node image store
kind export logs ./kind-logs --name lab         # collect node/kubelet/containerd logs
kind delete cluster --name lab                  # delete
```

Pin the `image:` to one listed in the release notes of your installed `kind` version (`kind version`).

## 5. WSL2 resource tips

- **Memory:** WSL2 defaults to ~50% of host RAM. Set limits in `%UserProfile%\.wslconfig` (e.g. `memory=8GB`, `processors=4`) and `wsl --shutdown` to apply. Argo CD + ESO + Sealed Secrets + Harbor want roughly 6-8 GB.
- **inotify limits** ("too many open files", common with multi-node):
  `sudo sysctl fs.inotify.max_user_watches=524288 fs.inotify.max_user_instances=512` (persist in `/etc/sysctl.conf`).
- **cgroups:** some WSL2 kernels fail with cgroup errors on create; kind does not officially support WSL, so fixes are community-driven.
- **Disk:** delete unused clusters, then `docker system prune` / `docker image prune`. Evictions or `Unable to connect to the server: EOF` often mean the disk is full.
- **Treat clusters as disposable.** After `wsl --shutdown`, Windows reboot or Docker restart, node containers can come back with new IPs and multi-node clusters may not recover. Keep everything in Git (Argo CD apps, kind config, a bootstrap script) and just recreate.
- **Sealed Secrets caveat:** a recreated cluster gets a **new controller key**, so old SealedSecrets won't decrypt. Back up and restore the key for repeatable tests, or reseal.
