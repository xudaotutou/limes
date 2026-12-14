# Installing Limes with Kustomize (K3s / Magpie)

A one-command install of the console control plane and the runtime image its launcher uses,
for a K3s cluster whose model endpoint is Magpie. It replaces editing
`deploy/console.yaml` by hand: the overlay sets the images and the model endpoint, and no
Secret or key is ever written into a file.

```sh
# after the Namespace and the two Secrets below exist:
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster
```

`<context>` is the cluster in your kubeconfig. Pass it on every command (or pick it once with
`kubectl config use-context`) so the Secrets and the install land in the same cluster.

## Layout

| path | what it is |
|---|---|
| [`deploy/kustomization.yaml`](../deploy/kustomization.yaml) | the base: `deploy/kubernetes.yaml` (minimal session Pod) and `deploy/console.yaml` (control plane), referenced, not copied. `kubectl apply -k deploy` applies both as-is; a manual `kubectl apply -f` keeps working. |
| [`k8s/overlays/magpie-in-cluster/`](overlays/magpie-in-cluster/kustomization.yaml) | the install when Magpie is a Service in this cluster: endpoint = Service DNS. |
| [`k8s/overlays/magpie-external/`](overlays/magpie-external/kustomization.yaml) | the install when Magpie is outside the cluster: endpoint = public HTTPS URL (a placeholder to edit), plus the egress notes. |

```sh
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster   # Magpie is a Service here
kubectl --context <context> apply -k k8s/overlays/magpie-external     # Magpie is a public URL
```

The overlays live outside `deploy/` on purpose. Kustomize refuses to load a *file* from
outside the kustomization directory (`LoadRestrictionsRootOnly`), so a base in a
subdirectory could not reference the two canonical manifests without copying them; and
loading `deploy/` as a resource from a kustomization *inside* `deploy/` is rejected as a
cycle. Keeping the base at `deploy/` and the overlays in `k8s/` is what makes plain
`kubectl apply -k` work with one copy of each manifest.

## Before the apply: the Namespace and the two Secrets

The console and the session Pods need two credentials, and neither is part of any
kustomization here (there is no `Secret` object and no `secretGenerator` in `deploy/` or
`k8s/`, so re-applying can never overwrite a real token or key). Create them first, in this
order:

```sh
# 1. the namespace the console and the install use
kubectl --context <context> create namespace limes        # ignore AlreadyExists on a re-run

# 2. the console's bearer token (data key: token) — the browser asks for it once
kubectl --context <context> -n limes create secret generic limes-console-token \
  --from-literal=token="$(openssl rand -hex 32)"

# 3. the provider key every session gateway reads (data key: provider-key)
kubectl --context <context> -n limes create secret generic limes-credentials \
  --from-file=provider-key=/secure/limes-provider-key

# 4. the install
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster
```

A missing Secret does not fail this command: it leaves the console Pod in
`CreateContainerConfigError` (or a session Pod in the same state), which is why the order
matters. `limes-credentials` is only referenced — the console hands the Secret *name* to
each session Pod's gateway, it never reads the key.

## In-cluster Magpie vs outside

| | in-cluster overlay | external overlay |
|---|---|---|
| `LIMES_LAUNCHER_API_BASE` | `http://magpie.limes.svc.cluster.local:3425/v1` — the Service DNS a session Pod resolves. Service name `magpie`, port `3425`, namespace `limes`; edit it if yours differ. | `https://magpie.example.com/v1` — a placeholder; replace it with the public endpoint. |
| `LIMES_LAUNCHER_API_STYLE` | `openai` | `openai` |
| network | cluster-internal, no egress needed for Magpie | session Pods need DNS and HTTPS (443) to the public endpoint; its certificate must validate in the Pod (the image ships `ca-certificates`) |
| TLS | none (Service traffic) | terminate at Magpie / the endpoint; a self-signed certificate is not trusted by default |

`openai` is explicit in both overlays. Magpie speaks the OpenAI API; `anthropic` is accepted
and `auto` infers the style from an Anthropic-shaped URL, but an explicit style cannot be
guessed wrong. These are launcher settings: the console copies them into every session
gateway container, and the console itself never calls Magpie.

Do not use `127.0.0.1` for Magpie. Inside a Pod that address is the Pod itself — the agent's
gateway sidecar, at `http://127.0.0.1:18990/v1` in the session Pod — never the node or your
workstation.

### Egress

`deploy/networkpolicy.yaml` is opt-in and separate from the install (apply it with
`kubectl apply -f deploy/networkpolicy.yaml`). For an external Magpie:

- its public address is allowed by the policy's public-address egress; DNS must stay
  allowed (the policy keeps it);
- if Magpie is on a **private** network, add its CIDR to the policy's `except` list or the
  session loses its model — a private-range endpoint is blocked by the default policy;
- enforcement is the CNI's. K3s' default flannel does not enforce `NetworkPolicy` at all;
- the policy selects `app: limes`, which is the standalone Pod in `deploy/kubernetes.yaml`.
  Session Pods the console launches carry `app.kubernetes.io/name: limes` and are **not**
  selected — the install has no per-session egress policy of its own.

## Changing the install

Everything an operator edits is in the overlay's `kustomization.yaml`:

- **Images.** The `images:` block pins `ghcr.io/xudaotutou/limes:edge` (runtime) and
  `ghcr.io/xudaotutou/limes-console:edge` (console). Pin a release with `newTag: 0.17.0` or
  `digest: sha256:...`, or use a mirror with `newName`. Keep two values in step: the applied
  console image, and `LIMES_LAUNCHER_IMAGE` in the console patch, which is the string the
  console copies into each session Pod (kustomize's `images:` transformer does not rewrite an
  env value). Both overlays set it; change them together.
- **Model endpoint.** `LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE` in the same
  patch, as above.
- **Namespace.** The base installs into `limes`. Kustomize can move namespaced objects but
  does not rename a cluster-scoped `Namespace` object, so a different name is two steps. Create
  `k8s/overlays/my-namespace/kustomization.yaml`:

  ```yaml
  apiVersion: kustomize.config.k8s.io/v1beta1
  kind: Kustomization
  namespace: limes-prod
  resources:
    - ../magpie-in-cluster      # or ../magpie-external
    - namespace.yaml
  patches:
    - target: { kind: Namespace, name: limes }
      patch: |-
        apiVersion: v1
        kind: Namespace
        metadata:
          name: limes
        $patch: delete
  ```

  with `namespace.yaml` holding `Namespace/limes-prod`, and change the namespace inside
  `LIMES_LAUNCHER_API_BASE` to match. Then
  `kubectl --context <context> apply -k k8s/overlays/my-namespace`. Create the two Secrets in
  the new namespace.

## What gets installed, and what does not

Installed by an overlay: `Namespace/limes`, `ServiceAccount/limes-console`,
`Role`/`RoleBinding` (create/get/delete Pods in this namespace only, no access to Secrets),
`PersistentVolumeClaim/limes-console-state` (1Gi `ReadWriteOnce` — `launches.jsonl`, the
console audit log and disposable workspace copies), `Deployment/limes-console` (one replica,
`ClusterIP` `Service` on port 18991).

Not installed: the two Secrets (created above), and the **one-off session Pod**
`deploy/kubernetes.yaml` describes. The base carries it on purpose — `kubectl apply -k deploy`
is a way to run exactly one task — and the overlays delete it with a `$patch: delete` so an
install never starts (and bills) a sample session. The console starts sessions instead, one
Pod per `POST /api/sessions`.

`Deployment/limes-console` is the only way in: the Service is `ClusterIP` and the console has
no TLS. Port-forward for a one-off, or terminate TLS in your proxy in front of it:

```sh
kubectl --context <context> -n limes port-forward svc/limes-console 18991:18991
```

The browser asks for the token once and keeps it in `sessionStorage`. The console is
single-replica by design: `launches.jsonl` is a local append-only file on the PVC.

The standalone Pod, when you do want one (the image must be reachable; the overlay's
`images:` values do not apply here):

```sh
kubectl --context <context> apply -f deploy/kubernetes.yaml    # or: kubectl apply -k deploy
kubectl --context <context> logs -f limes-session -c agent
```

## Upgrades and removal

Re-applying an overlay is the upgrade: the Deployment restarts on a changed console image,
the PVC (and therefore `launches.jsonl`) is kept, and the Secrets are untouched because no
kustomization defines them. Session Pods already launched keep running.

```sh
kubectl --context <context> delete -k k8s/overlays/magpie-in-cluster
```

removes everything the overlay installed **including the PVC and the `limes` Namespace**:
`launches.jsonl`, the console audit log and the disposable workspaces go with it, and every
session Pod in the namespace is deleted. Copy `/state` out first if the record matters.

## Checking it here

The overlays are plain kustomize and build without a cluster:

```sh
kubectl kustomize k8s/overlays/magpie-in-cluster >/dev/null
kubectl kustomize k8s/overlays/magpie-external   >/dev/null
```

`sh tests/deploy_tests.sh` keeps this tree wired to the manifests offline (images, endpoint
env, base references, no Secret objects), and `docs/deploy.md` has the wider Kubernetes
story. Nothing in this repository has been applied to a real K3s cluster from this
environment: the YAML is build-validated only, so verify the DNS name, the token Secret and
Magpie's reachability on your cluster.
