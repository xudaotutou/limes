#!/bin/sh
# The deployment files are code: they name environment variables the runtime reads, and the
# two containers have to agree on the handshake that lets a one-shot session finish. These
# checks keep the manifests in step with the runtime, without needing Docker, a cluster, or a
# network — the manifests themselves were exercised against podman when they were written
# (docs/deploy.md says how).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
COMPOSE=$ROOT/deploy/compose.yaml
K8S=$ROOT/deploy/kubernetes.yaml
NP=$ROOT/deploy/networkpolicy.yaml
SECRET=$ROOT/deploy/secret.yaml
CONSOLE=$ROOT/deploy/console.yaml
CONSOLE_SECRET=$ROOT/deploy/console-secret.example.yaml
DEPLOY_DOC=$ROOT/docs/deploy.md
# The Kustomize install path (deploy/kustomization.yaml + k8s/overlays/): see the section
# near the end for why the base sits at deploy/ and the overlays live outside it.
K8S_BASE=$ROOT/deploy/kustomization.yaml
K8S_README=$ROOT/k8s/README.md
K8S_IC=$ROOT/k8s/overlays/magpie-in-cluster/kustomization.yaml
K8S_EXT=$ROOT/k8s/overlays/magpie-external/kustomization.yaml
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

[ -f "$COMPOSE" ] || { echo "missing $COMPOSE" >&2; exit 1; }
[ -f "$K8S" ] || { echo "missing $K8S" >&2; exit 1; }
[ -f "$SECRET" ] || { echo "missing $SECRET" >&2; exit 1; }
[ -f "$CONSOLE" ] || { echo "missing $CONSOLE" >&2; exit 1; }
[ -f "$CONSOLE_SECRET" ] || { echo "missing $CONSOLE_SECRET" >&2; exit 1; }
[ -f "$DEPLOY_DOC" ] || { echo "missing $DEPLOY_DOC" >&2; exit 1; }

has() { # file label pattern
  if grep -qE -- "$3" "$1"; then ok "$2"; else bad "$2 (no match for: $3 in $(basename "$1"))"; fi
}
hasnt() {
  if grep -qE -- "$3" "$1"; then bad "$2 (found: $3)"; else ok "$2"; fi
}
block() { # file start end  -> the text between two section headings
  awk -v start="$2" -v end="$3" '$0 ~ start {f=1} $0 ~ end {f=0} f' "$1"
}

# ---- compose: the key is in the gateway, never in the agent -------------------------
gateway=$(block "$COMPOSE" '^  gateway:' '^  agent:')
agent=$(block "$COMPOSE" '^  agent:' '^volumes:')

if printf '%s' "$gateway" | grep -qE 'LIMES_API_KEY:'; then
  ok "compose: the gateway holds the provider key"
else
  bad "compose: the gateway has no LIMES_API_KEY"
fi
if printf '%s' "$agent" | grep -qE 'LIMES_API_KEY:'; then
  bad "compose: the agent container is given the provider key"
else
  ok "compose: the agent container is given no provider key"
fi
if printf '%s' "$agent" | grep -qE 'LIMES_LLM_PROXY: "1"'; then
  ok "compose: the agent runs keyless against the gateway"
else
  bad "compose: the agent is not in keyless mode"
fi
if printf '%s' "$agent" | grep -qE 'network_mode: "service:gateway"'; then
  ok "compose: the agent shares the gateway's network namespace"
else
  bad "compose: the agent does not share the gateway's network namespace"
fi

# ---- compose: the handshake that ends a one-shot session ----------------------------
if printf '%s' "$gateway" | grep -qE 'LIMES_GATEWAY_EXIT_FILE: /session/agent\.done'; then
  ok "compose: the gateway watches for the session's done file"
else
  bad "compose: the gateway does not watch for the done file"
fi
if printf '%s' "$agent" | grep -qE 'LIMES_DONE_FILE: /session/agent\.done'; then
  ok "compose: the agent writes the same done file"
else
  bad "compose: the agent does not write the done file"
fi
if printf '%s' "$gateway" | grep -qE -- '- session:/session' &&
   printf '%s' "$agent" | grep -qE -- '- session:/session'; then
  ok "compose: both containers mount the handshake volume"
else
  bad "compose: the handshake volume is not mounted by both containers"
fi

# ---- compose: hardening is not optional ---------------------------------------------
for pattern in 'cap_drop: \["ALL"\]' 'no-new-privileges:true' 'read_only: true'; do
  n=$(grep -cE -- "$pattern" "$COMPOSE" || true)
  if [ "$n" = "2" ]; then
    ok "compose: both services set ${pattern%%:*}"
  else
    bad "compose: ${pattern%%:*} is set on $n service(s), not 2"
  fi
done

# ---- kubernetes: same pairing, same handshake ---------------------------------------
if grep -qE 'valueFrom:' "$K8S" && grep -qE 'secretKeyRef:' "$K8S"; then
  ok "kubernetes: the gateway reads the key from a Secret"
else
  bad "kubernetes: the gateway does not read the key from a Secret"
fi
if grep -qE 'sk-[A-Za-z0-9]' "$K8S"; then
  bad "kubernetes: a literal key is in the manifest"
else
  ok "kubernetes: no literal key in the manifest"
fi
if grep -qE 'LIMES_LLM_PROXY' "$K8S"; then
  ok "kubernetes: the agent runs keyless against the gateway"
else
  bad "kubernetes: the agent is not in keyless mode"
fi
n=$(grep -cE 'LIMES_DONE_FILE|LIMES_GATEWAY_EXIT_FILE' "$K8S" || true)
if [ "$n" = "2" ]; then
  ok "kubernetes: the done-file handshake is on both containers"
else
  bad "kubernetes: the done-file handshake appears $n time(s), expected 2"
fi
n=$(grep -cE 'mountPath: /session' "$K8S" || true)
if [ "$n" = "2" ]; then
  ok "kubernetes: both containers mount the handshake volume"
else
  bad "kubernetes: /session is mounted $n time(s), expected 2"
fi
n=$(grep -cE 'name: session' "$K8S" || true)
if [ "$n" -ge 3 ]; then
  ok "kubernetes: the handshake volume is declared and mounted"
else
  bad "kubernetes: the session volume is declared $n time(s), expected a declaration and two mounts"
fi
n=$(grep -cE 'drop: \["ALL"\]' "$K8S" || true)
if [ "$n" = "2" ]; then
  ok "kubernetes: both containers drop every capability"
else
  bad "kubernetes: capabilities are dropped $n time(s), expected 2"
fi
if grep -qE '^[[:space:]]*automountServiceAccountToken:[[:space:]]*false' "$K8S"; then
  ok "kubernetes: the Pod does not automount a service-account token"
else
  bad "kubernetes: automountServiceAccountToken: false is not set on the Pod"
fi

# ---- networkpolicy: an opt-in egress policy for a real cluster ----------------------
# deploy/networkpolicy.yaml is applied separately (podman play kube ignores it), and it is
# the only thing that keeps a command from reaching cluster-internal services or the cloud
# metadata service. Keep it selecting the same Pod the manifest creates.
if [ -f "$NP" ] && grep -qE '^kind: NetworkPolicy' "$NP" && grep -qE '^[[:space:]]*app: limes[[:space:]]*$' "$NP"; then
  ok "networkpolicy: a NetworkPolicy selects the app: limes Pod"
else
  bad "networkpolicy: deploy/networkpolicy.yaml is missing or does not select app: limes"
fi
if [ -f "$NP" ] && grep -qE '^[[:space:]]*-[[:space:]]*169\.254\.169\.254/32' "$NP"; then
  ok "networkpolicy: the cloud metadata service is excluded from egress"
else
  bad "networkpolicy: 169.254.169.254/32 is not excluded from egress"
fi

# ---- the secret template must stay a template ---------------------------------------
if grep -qE 'REPLACE_ME' "$SECRET"; then
  ok "the secret template still asks for the key"
else
  bad "the secret template no longer has a placeholder"
fi
if grep -qE 'sk-[A-Za-z0-9]{8}' "$SECRET"; then
  bad "the secret template contains something that looks like a key"
else
  ok "the secret template contains no key"
fi

# ---- console: no template Secret in the applyable manifest ---------------------------
# `kubectl apply -f deploy/console.yaml` runs on every upgrade. The console token is a real
# credential, so the manifest must only reference the existing Secret: a Secret object in
# that file could overwrite a real token with a placeholder.
if grep -qE '^[[:space:]]*kind:[[:space:]]*Secret([[:space:]]|$)' "$CONSOLE"; then
  bad "console: deploy/console.yaml defines a Secret (apply could overwrite a real token)"
else
  ok "console: deploy/console.yaml defines no Secret"
fi
if grep -qE 'REPLACE_ME' "$CONSOLE"; then
  bad "console: deploy/console.yaml still carries a REPLACE_ME placeholder"
else
  ok "console: deploy/console.yaml has no placeholder token"
fi
if grep -qE 'secretKeyRef:' "$CONSOLE" &&
   grep -qE '^[[:space:]]*name: limes-console-token[[:space:]]*$' "$CONSOLE" &&
   grep -qE '^[[:space:]]*key: token[[:space:]]*$' "$CONSOLE"; then
  ok "console: the manifest references the existing limes-console-token Secret (key: token)"
else
  bad "console: the manifest does not reference the existing limes-console-token Secret"
fi
if grep -qE '^kind:[[:space:]]*Secret([[:space:]]|$)' "$CONSOLE_SECRET" &&
   grep -qE '^[[:space:]]*name: limes-console-token[[:space:]]*$' "$CONSOLE_SECRET"; then
  ok "console secret example: defines the limes-console-token Secret"
else
  bad "console secret example: does not define the limes-console-token Secret"
fi
if grep -qE 'REPLACE_ME' "$CONSOLE_SECRET" &&
   ! grep -qE 'sk-[A-Za-z0-9]{8}' "$CONSOLE_SECRET"; then
  ok "console secret example: is a placeholder, not a token"
else
  bad "console secret example: is missing a placeholder or contains something key-like"
fi

# ---- console: the new launcher endpoint knobs stay documented comments ---------------
if grep -qE '^[[:space:]]*#[[:space:]]*[-{].*name: LIMES_LAUNCHER_API_BASE' "$CONSOLE"; then
  ok "console: LIMES_LAUNCHER_API_BASE is a commented example"
else
  bad "console: LIMES_LAUNCHER_API_BASE is not documented as a commented example"
fi
if grep -qE '^[[:space:]]*#[[:space:]]*[-{].*name: LIMES_LAUNCHER_API_STYLE' "$CONSOLE" &&
   grep -qE 'openai.*anthropic.*auto|auto.*anthropic.*openai' "$CONSOLE"; then
  ok "console: LIMES_LAUNCHER_API_STYLE is a commented example naming openai|anthropic|auto"
else
  bad "console: LIMES_LAUNCHER_API_STYLE is missing or does not name openai|anthropic|auto"
fi

# ---- the provider key has one canonical data key: provider-key ----------------------
# The console launcher reads launcher::KEY_SECRET_FIELD (`provider-key`); the standalone Pod
# and the templates must use the same field, so one Secret serves both.
if grep -qE '^[[:space:]]*provider-key:[[:space:]]*"REPLACE_ME"' "$SECRET"; then
  ok "secret template: uses the provider-key data key"
else
  bad "secret template: does not use the provider-key data key"
fi
if grep -qE '^[[:space:]]*key: provider-key[[:space:]]*$' "$K8S"; then
  ok "kubernetes: secretKeyRef.key is provider-key"
else
  bad "kubernetes: secretKeyRef.key is not provider-key"
fi
if grep -qE 'provider-key' "$DEPLOY_DOC"; then
  ok "docs: the deployment doc uses provider-key"
else
  bad "docs: the deployment doc does not use provider-key"
fi
if grep -qE 'api-key' "$SECRET" "$K8S" "$CONSOLE" "$DEPLOY_DOC"; then
  bad "provider key: a scoped manifest or doc still says api-key"
else
  ok "provider key: only provider-key is used in the manifests and deploy doc"
fi

# ---- Kubernetes docs: context, ordering, Magpie and Pod loopback ---------------------
if grep -qE 'kubectl --context' "$DEPLOY_DOC"; then
  ok "docs: kubectl --context is documented"
else
  bad "docs: kubectl --context is not documented"
fi
if grep -qE '127\.0\.0\.1`? inside a (session )?Pod is' "$DEPLOY_DOC"; then
  ok "docs: 127.0.0.1 inside a Pod is explained as the Pod itself"
else
  bad "docs: 127.0.0.1 inside a Pod is not explained as the Pod itself"
fi
if grep -qE 'magpie\.<namespace>\.svc\.cluster\.local' "$DEPLOY_DOC" &&
   grep -qE 'outside URL|outside the cluster' "$DEPLOY_DOC"; then
  ok "docs: Magpie in-cluster Service DNS vs outside URL is documented"
else
  bad "docs: Magpie in-cluster Service DNS vs outside URL is not documented"
fi
ns_line=$(grep -n 'create namespace limes' "$DEPLOY_DOC" | head -1 | cut -d: -f1 || true)
secret_line=$(grep -n 'create secret generic limes-console-token' "$DEPLOY_DOC" | head -1 | cut -d: -f1 || true)
apply_line=$(grep -n 'apply -f deploy/console\.yaml' "$DEPLOY_DOC" | head -1 | cut -d: -f1 || true)
if [ -n "$ns_line" ] && [ -n "$secret_line" ] && [ -n "$apply_line" ] &&
   [ "$ns_line" -lt "$secret_line" ] && [ "$secret_line" -lt "$apply_line" ]; then
  ok "docs: the console Kubernetes sequence creates the namespace and token Secret before apply"
else
  bad "docs: the console Kubernetes sequence does not show namespace/Secret before apply"
fi

# ---- the session record is memory, not evidence -------------------------------------
# The hash chain makes an edit visible, it does not prevent one. A doc or manifest that
# claims the record cannot be rewritten describes a product this repository does not ship,
# so catch that sentence in the places a person copies a deployment from.
hits=$(grep -nE 'cannot (edit|rewrite)[^.]*record' \
  "$ROOT/README.md" "$COMPOSE" "$K8S" "$ROOT/deploy/container/Containerfile" 2>/dev/null \
  | sed "s|^$ROOT/||" || true)
if [ -n "$hits" ]; then
  while IFS= read -r hit; do
    file=${hit%%:*}
    rest=${hit#*:}
    line=${rest%%:*}
    bad "$file:$line: claims the session record cannot be rewritten — the chain makes an edit visible, it does not prevent one"
  done <<EOF
$hits
EOF
else
  ok "no deployment doc claims the session record cannot be rewritten"
fi

# ---- kustomize: base references both canonical manifests, overlays are the K3s install ---
# deploy/kustomization.yaml is the base for a kustomize reason, not tidiness: the default
# LoadRestrictionsRootOnly refuses `resources: [../../kubernetes.yaml]` from a base under
# deploy/k8s/, and a kustomization inside deploy/ that loads deploy/ is rejected as a cycle.
# The base therefore sits at deploy/ (both manifests are inside its root) and the overlays
# live outside it, in k8s/overlays/, so plain `kubectl apply -k` loads them with no extra
# flag. Moving either half back breaks the install command, so pin the shape here.
for f in "$K8S_BASE" "$K8S_README" "$K8S_IC" "$K8S_EXT"; do
  if [ -f "$f" ]; then ok "kustomize: ${f#"$ROOT"/} exists"; else bad "kustomize: missing ${f#"$ROOT"/}"; fi
done

has "$K8S_BASE" "kustomize base: references deploy/kubernetes.yaml" '^[[:space:]]*-[[:space:]]*kubernetes\.yaml[[:space:]]*$'
has "$K8S_BASE" "kustomize base: references deploy/console.yaml" '^[[:space:]]*-[[:space:]]*console\.yaml[[:space:]]*$'
hasnt "$K8S_BASE" "kustomize base: holds no resource of its own (no copied manifest)" '^kind:[[:space:]]*(Pod|Namespace|Deployment|Service)'
has "$K8S_BASE" "kustomize base: installs into the limes namespace" '^namespace:[[:space:]]*limes[[:space:]]*$'
has "$K8S_BASE" "kustomize base: explains the deploy/ root (kustomize load restriction)" 'LoadRestrictionsRootOnly'

for overlay in "$K8S_IC" "$K8S_EXT"; do
  overlay_name=$(basename "$(dirname "$overlay")")
  has "$overlay" "kustomize $overlay_name: includes the deploy/ base" '^[[:space:]]*-[[:space:]]*\.\./\.\./\.\./deploy[[:space:]]*$'
  has "$overlay" "kustomize $overlay_name: runtime image is ghcr.io/xudaotutou/limes" '^[[:space:]]*-[[:space:]]*name:[[:space:]]*ghcr\.io/xudaotutou/limes[[:space:]]*$'
  has "$overlay" "kustomize $overlay_name: console image is ghcr.io/xudaotutou/limes-console" '^[[:space:]]*-[[:space:]]*name:[[:space:]]*ghcr\.io/xudaotutou/limes-console[[:space:]]*$'
  n=$(grep -cE '^[[:space:]]*newTag:[[:space:]]*edge[[:space:]]*$' "$overlay" || true)
  if [ "$n" = "2" ]; then
    ok "kustomize $overlay_name: both images pin the edge tag"
  else
    bad "kustomize $overlay_name: newTag: edge appears $n time(s), expected 2"
  fi
  if grep -qE 'name: LIMES_LAUNCHER_IMAGE' "$overlay" &&
     grep -qE 'value: "ghcr\.io/xudaotutou/limes:edge"' "$overlay"; then
    ok "kustomize $overlay_name: LIMES_LAUNCHER_IMAGE matches the runtime image"
  else
    bad "kustomize $overlay_name: LIMES_LAUNCHER_IMAGE is missing or does not match the runtime image"
  fi
  if grep -qE 'name: LIMES_LAUNCHER_API_STYLE' "$overlay" &&
     grep -qE 'value: "openai"' "$overlay"; then
    ok "kustomize $overlay_name: LIMES_LAUNCHER_API_STYLE is an explicit openai"
  else
    bad "kustomize $overlay_name: LIMES_LAUNCHER_API_STYLE is missing or is not the explicit openai style"
  fi
  if grep -qE 'name: limes-session' "$overlay" && grep -qE '\$patch: delete' "$overlay"; then
    ok "kustomize $overlay_name: removes the one-off session Pod from the install"
  else
    bad "kustomize $overlay_name: the one-off session Pod is not removed (apply would start a session)"
  fi
done

has "$K8S_IC" "kustomize in-cluster: endpoint is the Magpie Service DNS" 'value: "http://magpie\.limes\.svc\.cluster\.local:3425/v1"'
hasnt "$K8S_IC" "kustomize in-cluster: does not fall back to an outside URL" 'magpie\.example\.com'
has "$K8S_EXT" "kustomize external: endpoint is the https placeholder" 'value: "https://magpie\.example\.com/v1"'
has "$K8S_EXT" "kustomize external: the egress consequence is documented" '[Ee]gress'

# A Secret created by apply would overwrite the real token/key with a placeholder on every
# upgrade. The install must only reference the two Secrets created out of band.
secret_hits=$(cat "$K8S_BASE" "$ROOT"/k8s/overlays/*/kustomization.yaml 2>/dev/null \
  | grep -v '^[[:space:]]*#' \
  | grep -E '^kind:[[:space:]]*Secret|secretGenerator|REPLACE_ME|sk-[A-Za-z0-9]{8}' || true)
if [ -n "$secret_hits" ]; then
  bad "kustomize: the install defines or generates a Secret (apply could overwrite a real token/key)"
else
  ok "kustomize: no Secret object, secretGenerator or placeholder key in the install"
fi

# ---- the operator walkthrough: Secrets before the install, both endpoints named ----------
has "$K8S_README" "k8s README: in-cluster install command" 'apply -k k8s/overlays/magpie-in-cluster'
has "$K8S_README" "k8s README: external install command" 'apply -k k8s/overlays/magpie-external'
has "$K8S_README" "k8s README: Magpie in-cluster Service DNS" 'magpie\.limes\.svc\.cluster\.local:3425/v1'
has "$K8S_README" "k8s README: outside URL placeholder" 'magpie\.example\.com/v1'
has "$K8S_README" "k8s README: external egress is documented" '[Ee]gress'
has "$K8S_README" "k8s README: image override is documented" 'newTag'
has "$K8S_README" "k8s README: namespace override is documented" 'Namespace`? object'
r_ns=$(grep -n 'create namespace limes' "$K8S_README" | head -1 | cut -d: -f1)
r_tok=$(grep -n 'create secret generic limes-console-token' "$K8S_README" | head -1 | cut -d: -f1)
r_cred=$(grep -n 'create secret generic limes-credentials' "$K8S_README" | head -1 | cut -d: -f1)
r_apply=$(grep -n 'apply -k k8s/overlays/magpie-in-cluster' "$K8S_README" | tail -1 | cut -d: -f1)
if [ -n "$r_ns" ] && [ -n "$r_tok" ] && [ -n "$r_cred" ] && [ -n "$r_apply" ] &&
   [ "$r_ns" -lt "$r_tok" ] && [ "$r_tok" -lt "$r_cred" ] && [ "$r_cred" -lt "$r_apply" ]; then
  ok "k8s README: namespace and both Secrets are created before the install command"
else
  bad "k8s README: the prerequisite order (namespace, token, credentials, install) is not shown"
fi

has "$DEPLOY_DOC" "docs: the kustomize install command is documented" 'apply -k k8s/overlays/magpie-in-cluster'
has "$DEPLOY_DOC" "docs: the external overlay command is documented" 'apply -k k8s/overlays/magpie-external'
has "$DEPLOY_DOC" "docs: the Kustomize README is linked" 'k8s/README\.md'
has "$DEPLOY_DOC" "docs: in-cluster Magpie DNS for the install" 'magpie\.limes\.svc\.cluster\.local:3425/v1'
has "$DEPLOY_DOC" "docs: external Magpie placeholder for the install" 'magpie\.example\.com/v1'
d_ns=$(grep -n 'create namespace limes' "$DEPLOY_DOC" | tail -1 | cut -d: -f1)
d_cred=$(grep -n 'create secret generic limes-credentials' "$DEPLOY_DOC" | tail -1 | cut -d: -f1)
d_apply=$(grep -n 'apply -k k8s/overlays/magpie-in-cluster' "$DEPLOY_DOC" | head -1 | cut -d: -f1)
if [ -n "$d_ns" ] && [ -n "$d_cred" ] && [ -n "$d_apply" ] &&
   [ "$d_ns" -lt "$d_cred" ] && [ "$d_cred" -lt "$d_apply" ]; then
  ok "docs: the kustomize sequence creates the namespace and Secrets before apply -k"
else
  bad "docs: the kustomize sequence does not show the namespace and Secrets before apply -k"
fi

# The loader is the thing that must accept the layout: claim-free, offline when kubectl or
# kustomize is present, and skipped (one stable line) when neither is installed, so the
# check count does not depend on the machine.
if command -v kubectl >/dev/null 2>&1 && kubectl kustomize --help >/dev/null 2>&1; then
  if kubectl kustomize "$ROOT/deploy" >/dev/null 2>&1 &&
     kubectl kustomize "$(dirname "$K8S_IC")" >/dev/null 2>&1 &&
     kubectl kustomize "$(dirname "$K8S_EXT")" >/dev/null 2>&1; then
    ok "kustomize: base and both overlays build with kubectl kustomize (kubectl apply -k's loader)"
  else
    bad "kustomize: the base or an overlay does not build with kubectl kustomize"
  fi
elif command -v kustomize >/dev/null 2>&1; then
  if kustomize build --load-restrictor=LoadRestrictionsRootOnly "$ROOT/deploy" >/dev/null 2>&1 &&
     kustomize build --load-restrictor=LoadRestrictionsRootOnly "$(dirname "$K8S_IC")" >/dev/null 2>&1 &&
     kustomize build --load-restrictor=LoadRestrictionsRootOnly "$(dirname "$K8S_EXT")" >/dev/null 2>&1; then
    ok "kustomize: base and both overlays build with the kustomize CLI"
  else
    bad "kustomize: the base or an overlay does not build with the kustomize CLI"
  fi
else
  ok "kustomize: build check skipped (no kubectl or kustomize on PATH)"
fi

if [ "$fails" -eq 0 ]; then echo "all deploy checks passed"; else echo "$fails deploy check(s) failed"; exit 1; fi
