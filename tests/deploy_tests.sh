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
# The single-node session-storage component the overlays include, and the validated Kiri
# single-node design it has to stay in step with (same claim/PV names, host paths and mounts).
K8S_COMPONENT_DIR=$ROOT/k8s/components/session-storage-single-node
K8S_COMPONENT=$K8S_COMPONENT_DIR/kustomization.yaml
K8S_STORAGE=$K8S_COMPONENT_DIR/session-storage.yaml
K8S_CONSOLE_PATCH=$K8S_COMPONENT_DIR/console-patch.yaml
KIRI_SESSION_STORAGE=$ROOT/deploy/console-k3s-single-node.yaml
KIRI_CONSOLE_PATCH=$ROOT/deploy/console-k3s-console-patch.yaml
KIRI_STORAGE_SCRIPT=$ROOT/scripts/kiri-session-storage.ps1
KIRI_DOC=$ROOT/docs/kiri-console-deploy.md
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

[ -f "$COMPOSE" ] || { echo "missing $COMPOSE" >&2; exit 1; }
[ -f "$K8S" ] || { echo "missing $K8S" >&2; exit 1; }
[ -f "$SECRET" ] || { echo "missing $SECRET" >&2; exit 1; }
[ -f "$CONSOLE" ] || { echo "missing $CONSOLE" >&2; exit 1; }
[ -f "$CONSOLE_SECRET" ] || { echo "missing $CONSOLE_SECRET" >&2; exit 1; }
[ -f "$DEPLOY_DOC" ] || { echo "missing $DEPLOY_DOC" >&2; exit 1; }

TMP=$(mktemp -d) || { echo "mktemp failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

# Markdown assertions are about the documented facts, not where the source wraps: normalize
# whitespace in the docs once and use those copies for phrase checks (line-order checks below
# keep reading the original files). `has` does the same for its .md arguments.
flat() { tr '\n' ' ' < "$1" | tr -s '[:space:]' ' '; }
DEPLOY_FLAT=$TMP/deploy.flat
K8S_FLAT=$TMP/k8s.flat
KIRI_FLAT=$TMP/kiri.flat
flat "$DEPLOY_DOC" > "$DEPLOY_FLAT"
flat "$K8S_README" > "$K8S_FLAT"
flat "$KIRI_DOC" > "$KIRI_FLAT"

has() { # file label pattern
  case "$1" in
    *.md) if flat "$1" | grep -qE -- "$3"; then ok "$2"; else bad "$2 (no match for: $3 in $(basename "$1"))"; fi ;;
    *) if grep -qE -- "$3" "$1"; then ok "$2"; else bad "$2 (no match for: $3 in $(basename "$1"))"; fi ;;
  esac
}
hasnt() {
  case "$1" in
    *.md) if flat "$1" | grep -qE -- "$3"; then bad "$2 (found: $3)"; else ok "$2"; fi ;;
    *) if grep -qE -- "$3" "$1"; then bad "$2 (found: $3)"; else ok "$2"; fi ;;
  esac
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

# ---- console: the human channel stays an opt-in commented example --------------------
# Canonical console.yaml must not enable the human claim by default: a k8s install without
# the limes-human-channels claim would leave the console mounting a PVC that does not exist.
if grep -qE '^[[:space:]]*#[[:space:]]*[-{].*name: LIMES_LAUNCHER_HUMAN_PVC' "$CONSOLE" &&
   grep -qF '# - { name: LIMES_LAUNCHER_HUMAN_PVC, value: "limes-human-channels" }' "$CONSOLE" &&
   grep -qF '# - { name: human-channels, mountPath: /state/human }' "$CONSOLE" &&
   grep -qE '^[[:space:]]*#[[:space:]]*claimName: limes-human-channels[[:space:]]*$' "$CONSOLE"; then
  ok "console: LIMES_LAUNCHER_HUMAN_PVC, the /state/human mount and the claim volume are commented examples"
else
  bad "console: the human channel env, /state/human mount or claim volume is not a commented example"
fi
if grep -qE '^[[:space:]]*-[[:space:]]*\{[[:space:]]*name:[[:space:]]*LIMES_LAUNCHER_HUMAN_PVC' "$CONSOLE" ||
   grep -qE '^[[:space:]]*-[[:space:]]*\{[[:space:]]*name:[[:space:]]*human-channels' "$CONSOLE"; then
  bad "console: deploy/console.yaml enables the human channel by default (claim may not exist)"
else
  ok "console: deploy/console.yaml leaves the human channel disabled by default"
fi

# ---- console: file sources stay an opt-in commented example --------------------------
# The default manifest must not enable the session-records mounts: K8s file sources need the
# shared claim (LIMES_LAUNCHER_STATE_PVC + the two mounts), and deploying without it must
# keep GET /api/host at files:false rather than mount a claim that may not exist.
if grep -qF '# - { name: session-records, mountPath: /state/workspaces, subPath: workspaces }' "$CONSOLE" &&
   grep -qF '# - { name: session-records, mountPath: /state/ephemeral, subPath: ephemeral }' "$CONSOLE" &&
   grep -qE '^[[:space:]]*#[[:space:]]*claimName: limes-session-records[[:space:]]*$' "$CONSOLE" &&
   grep -qF 'LIMES_LAUNCHER_STATE_PVC is also the file-source switch' "$CONSOLE" &&
   ! grep -qE '^[[:space:]]*-[[:space:]]*\{[[:space:]]*name:[[:space:]]*session-records' "$CONSOLE" &&
   ! grep -qE '^[[:space:]]*-[[:space:]]*name:[[:space:]]*session-records[[:space:]]*$' "$CONSOLE"; then
  ok "console: file-source mounts (/state/workspaces, /state/ephemeral), the shared claim and the requirement are commented examples, disabled by default"
else
  bad "console: deploy/console.yaml enables the session-records file-source mounts by default or no longer documents them as commented examples"
fi

# ---- console: the console secret store is a dedicated PVC, wired despite the RO root ---
# The console owns secret values in its own store (LIMES_CONSOLE_SECRETS_DIR, one 0600 file
# per secret outside $LIMES_HOME). With readOnlyRootFilesystem the default <home>.secrets is
# unwritable, so the manifest must mount a dedicated RWO PVC at /config/secrets and point the
# env at it. The manifest also documents the provider-key vs console-lease coupling: setting
# both internal URL/token automatically enables provider leasing and ignores a configured key
# source with a startup warning. The Kiri and Kustomize storage patches only add their own
# env/mounts/volumes and must not override or duplicate this store.
if grep -qF -- '- { name: LIMES_CONSOLE_SECRETS_DIR, value: "/config/secrets" }' "$CONSOLE" &&
   grep -qF -- '- { name: console-secrets, mountPath: /config/secrets }' "$CONSOLE" &&
   grep -qF -- 'claimName: limes-console-secrets' "$CONSOLE" &&
   grep -qE '^[[:space:]]*name:[[:space:]]*limes-console-secrets[[:space:]]*$' "$CONSOLE" &&
   grep -qE '^[[:space:]]*readOnlyRootFilesystem:[[:space:]]*true[[:space:]]*$' "$CONSOLE"; then
  ok "console: secret store is a dedicated limes-console-secrets PVC at /config/secrets (LIMES_CONSOLE_SECRETS_DIR), with readOnlyRootFilesystem kept true"
else
  bad "console: deploy/console.yaml does not wire the dedicated limes-console-secrets PVC, /config/secrets mount and LIMES_CONSOLE_SECRETS_DIR (or dropped readOnlyRootFilesystem)"
fi
if awk '
  /^[[:space:]]*initContainers:[[:space:]]*$/ { f=1; next }
  f && /^[[:space:]]*containers:[[:space:]]*$/ { exit }
  f { print }
' "$CONSOLE" | grep -qF -- 'chown 1000:1000 /config/secrets' &&
   awk '
  /^[[:space:]]*initContainers:[[:space:]]*$/ { f=1; next }
  f && /^[[:space:]]*containers:[[:space:]]*$/ { exit }
  f { print }
' "$CONSOLE" | grep -qF -- 'chmod 0700 /config/secrets' &&
   awk '
  /^[[:space:]]*initContainers:[[:space:]]*$/ { f=1; next }
  f && /^[[:space:]]*containers:[[:space:]]*$/ { exit }
  f { print }
' "$CONSOLE" | grep -qF -- 'mountPath: /config/secrets' &&
   awk '
  /^[[:space:]]*initContainers:[[:space:]]*$/ { f=1; next }
  f && /^[[:space:]]*containers:[[:space:]]*$/ { exit }
  f { print }
' "$CONSOLE" | grep -qF -- 'name: limes-console-secrets-perms'; then
  ok "console: the limes-console-secrets-perms init container owns the secret-store volume for uid 1000 (chown 1000:1000 + chmod 0700) before the non-root console starts"
else
  bad "console: deploy/console.yaml lacks the limes-console-secrets-perms init container (PVC roots are root-owned; ensure_secrets_dir cannot chmod a foreign directory)"
fi
key_env_block=$(awk '
  /name: LIMES_LAUNCHER_KEY_SECRET/ { f=1 }
  f { print; n++ }
  n >= 7 { exit }
' "$CONSOLE")
if printf '%s\n' "$key_env_block" | grep -qF -- 'secretKeyRef' &&
   printf '%s\n' "$key_env_block" | grep -qF -- 'name: limes-credentials' &&
   printf '%s\n' "$key_env_block" | grep -qF -- 'key: provider-key' &&
   printf '%s\n' "$key_env_block" | grep -qF -- 'optional: true' &&
   ! grep -qF -- '- { name: LIMES_LAUNCHER_KEY_SECRET, value: "limes-credentials" }' "$CONSOLE"; then
  ok "console: the provider-key Secret is an optional secretKeyRef, so a lease-only install needs no limes-credentials Secret and lacks the env (no CreateContainerConfigError)"
else
  bad "console: LIMES_LAUNCHER_KEY_SECRET must be an optional secretKeyRef to limes-credentials/provider-key so lease-only installs work without the Secret"
fi
secret_pvc_block=$(awk '
  /^[[:space:]]*name:[[:space:]]*limes-console-secrets[[:space:]]*$/ { f=1; next }
  f && /^---[[:space:]]*$/ { exit }
  f { print }
' "$CONSOLE")
if printf '%s\n' "$secret_pvc_block" | grep -qF -- 'accessModes: ["ReadWriteOnce"]' &&
   printf '%s\n' "$secret_pvc_block" | grep -qF -- 'storage: 1Gi'; then
  ok "console: limes-console-secrets PVC is ReadWriteOnce 1Gi (same local-path style as limes-console-state)"
else
  bad "console: limes-console-secrets PVC is not a ReadWriteOnce 1Gi claim"
fi
if grep -qE 'LIMES_CONSOLE_SECRETS_DIR|console-secrets|/config/secrets' "$K8S_CONSOLE_PATCH" "$KIRI_CONSOLE_PATCH"; then
  bad "console: a single-node storage patch touches the console secret store (base env/mount/volume wiring must survive unchanged)"
else
  ok "console: the Kustomize and Kiri single-node storage patches do not override or duplicate the base console secret-store env/mount/volume"
fi
if grep -qF 'automatically enables provider leasing' "$CONSOLE" &&
   grep -qF 'LIMES_LAUNCHER_MCP_INTERNAL_URL' "$CONSOLE" &&
   grep -qF 'LIMES_MCP_INTERNAL_TOKEN' "$CONSOLE" &&
   grep -qF 'warns once' "$CONSOLE" &&
   grep -qF 'ignored' "$CONSOLE"; then
  ok "console: manifest documents the MCP internal URL/token -> provider-lease coupling and the ignored-key-source warning"
else
  bad "console: manifest does not document the MCP internal URL/token provider-lease coupling and ignored-key-source warning"
fi
if grep -qF '<home>.secrets' "$CONSOLE" &&
   grep -qF 'limes-console-secrets' "$CONSOLE" &&
   grep -qE 'Back (this PVC|the store) up together with console\.db' "$CONSOLE"; then
  ok "console: manifest documents the unwritable default <home>.secrets and backing up the secret-store PVC with console.db"
else
  bad "console: manifest does not document the default <home>.secrets or backing up the secret-store PVC with console.db"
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
if grep -qE 'provider-key' "$DEPLOY_FLAT"; then
  ok "docs: the deployment doc uses provider-key"
else
  bad "docs: the deployment doc does not use provider-key"
fi
if grep -qE 'api-key' "$SECRET" "$K8S" "$CONSOLE" "$DEPLOY_FLAT"; then
  bad "provider key: a scoped manifest or doc still says api-key"
else
  ok "provider key: only provider-key is used in the manifests and deploy doc"
fi

# ---- Kubernetes docs: context, ordering, Magpie and Pod loopback ---------------------
if grep -qE 'kubectl --context' "$DEPLOY_FLAT"; then
  ok "docs: kubectl --context is documented"
else
  bad "docs: kubectl --context is not documented"
fi
if grep -qE '127\.0\.0\.1`? inside a (session )?Pod is' "$DEPLOY_FLAT"; then
  ok "docs: 127.0.0.1 inside a Pod is explained as the Pod itself"
else
  bad "docs: 127.0.0.1 inside a Pod is not explained as the Pod itself"
fi
if grep -qE 'magpie\.<namespace>\.svc\.cluster\.local' "$DEPLOY_FLAT" &&
   grep -qE 'outside URL|outside the cluster' "$DEPLOY_FLAT"; then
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
  has "$overlay" "kustomize $overlay_name: includes the session-storage component" '^[[:space:]]*-[[:space:]]*\.\./\.\./components/session-storage-single-node[[:space:]]*$'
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
secret_hits=$(cat "$K8S_BASE" "$ROOT"/k8s/overlays/*/kustomization.yaml \
    "$ROOT"/k8s/components/*/*.yaml 2>/dev/null \
  | grep -v '^[[:space:]]*#' \
  | grep -E '^kind:[[:space:]]*Secret|secretGenerator|REPLACE_ME|sk-[A-Za-z0-9]{8}' || true)
if [ -n "$secret_hits" ]; then
  bad "kustomize: the install defines or generates a Secret (apply could overwrite a real token/key)"
else
  ok "kustomize: no Secret object, secretGenerator or placeholder key in the install"
fi

# ---- kustomize storage: shared session records and usage ledger ----------------------------
# Both overlays include k8s/components/session-storage-single-node so the console and its
# session Pods mount the same claims (session records, usage ledger, human channels). The
# component cannot reference the Kiri files: kustomize's root-only loader rejects files
# outside the component directory. Its two data files therefore mirror the validated Kiri
# design verbatim, and these checks keep them identical.
for f in "$K8S_COMPONENT" "$K8S_STORAGE" "$K8S_CONSOLE_PATCH"; do
  if [ -f "$f" ]; then ok "kustomize storage: ${f#"$ROOT"/} exists"; else bad "kustomize storage: missing ${f#"$ROOT"/}"; fi
done

for claim in limes-session-records limes-usage-ledger limes-human-channels; do
  n=$(grep -cE "^[[:space:]]*name:[[:space:]]*${claim}[[:space:]]*$" "$K8S_STORAGE" 2>/dev/null || true)
  if [ "$n" = "2" ]; then
    ok "kustomize storage: PV and PVC are both named $claim"
  else
    bad "kustomize storage: $claim appears as a name $n time(s), expected 2 (PV + PVC)"
  fi
done

if grep -qE '^[[:space:]]*path:[[:space:]]*/var/lib/limes/session-records[[:space:]]*$' "$K8S_STORAGE" &&
   grep -qE '^[[:space:]]*path:[[:space:]]*/var/lib/limes/usage-ledger[[:space:]]*$' "$K8S_STORAGE" &&
   grep -qE '^[[:space:]]*path:[[:space:]]*/var/lib/limes/human-channels[[:space:]]*$' "$K8S_STORAGE" &&
   [ "$(grep -cE '^[[:space:]]*accessModes:[[:space:]]*\["ReadWriteMany"\][[:space:]]*$' "$K8S_STORAGE" 2>/dev/null || true)" = "6" ] &&
   [ "$(grep -cE '^[[:space:]]*persistentVolumeReclaimPolicy:[[:space:]]*Retain[[:space:]]*$' "$K8S_STORAGE" 2>/dev/null || true)" = "3" ] &&
   [ "$(grep -cE '^[[:space:]]*storageClassName:[[:space:]]*""[[:space:]]*$' "$K8S_STORAGE" 2>/dev/null || true)" = "6" ]; then
  ok "kustomize storage: three hostPath PVs are ReadWriteMany Retain and claims opt out of the default StorageClass"
else
  bad "kustomize storage: the static hostPath PV/PVC shape (three paths, ReadWriteMany, Retain, storageClassName \"\") is incomplete"
fi

grep -vE '^[[:space:]]*(#|$)' "$KIRI_SESSION_STORAGE" > "$TMP/kiri-storage.data" 2>/dev/null || true
grep -vE '^[[:space:]]*(#|$)' "$K8S_STORAGE" > "$TMP/component-storage.data" 2>/dev/null || true
if [ -s "$TMP/kiri-storage.data" ] && [ -s "$TMP/component-storage.data" ] &&
   diff -u "$TMP/kiri-storage.data" "$TMP/component-storage.data" > "$TMP/storage.diff"; then
  ok "kustomize storage: PV/PVC data matches the validated Kiri single-node design"
else
  bad "kustomize storage: PV/PVC data drifted from deploy/console-k3s-single-node.yaml"
fi

if grep -qF 'name: LIMES_LAUNCHER_STATE_PVC, value: "limes-session-records"' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'name: LIMES_LAUNCHER_AUDIT_PVC, value: "limes-usage-ledger"' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'name: LIMES_LAUNCHER_HUMAN_PVC, value: "limes-human-channels"' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'name: LIMES_AUDIT_FILE, value: "/state/audit/usage.jsonl"' "$K8S_CONSOLE_PATCH"; then
  ok "kustomize storage: console patch sets all three launcher PVC variables and LIMES_AUDIT_FILE"
else
  bad "kustomize storage: the console patch does not set LIMES_LAUNCHER_STATE_PVC, LIMES_LAUNCHER_AUDIT_PVC, LIMES_LAUNCHER_HUMAN_PVC and LIMES_AUDIT_FILE"
fi
if grep -qF 'name: session-records, mountPath: /state/sessions, subPath: sessions' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'name: session-records, mountPath: /state/workspaces, subPath: workspaces' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'name: session-records, mountPath: /state/ephemeral, subPath: ephemeral' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'name: usage-ledger, mountPath: /state/audit' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'name: human-channels, mountPath: /state/human }' "$K8S_CONSOLE_PATCH" &&
   ! grep -qE 'human-channels.*subPath' "$K8S_CONSOLE_PATCH"; then
  ok "kustomize storage: console patch mounts session-records at /state/sessions (subPath sessions), /state/workspaces (subPath workspaces) and /state/ephemeral (subPath ephemeral), usage-ledger at /state/audit and the human claim root at /state/human (no subPath)"
else
  bad "kustomize storage: the console patch does not mount session-records at /state/sessions, /state/workspaces and /state/ephemeral (matching subPaths), usage-ledger at /state/audit and human-channels at /state/human (claim root)"
fi
if grep -qF 'claimName: limes-session-records' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'claimName: limes-usage-ledger' "$K8S_CONSOLE_PATCH" &&
   grep -qF 'claimName: limes-human-channels' "$K8S_CONSOLE_PATCH"; then
  ok "kustomize storage: console patch declares all three claim volumes"
else
  bad "kustomize storage: the console patch does not declare the limes-session-records, limes-usage-ledger and limes-human-channels volumes"
fi

grep -vE '^[[:space:]]*(#|$)' "$KIRI_CONSOLE_PATCH" > "$TMP/kiri-console-patch.data" 2>/dev/null || true
grep -vE '^[[:space:]]*(#|$)' "$K8S_CONSOLE_PATCH" > "$TMP/component-console-patch.data" 2>/dev/null || true
if [ -s "$TMP/kiri-console-patch.data" ] && [ -s "$TMP/component-console-patch.data" ] &&
   diff -u "$TMP/kiri-console-patch.data" "$TMP/component-console-patch.data" > "$TMP/console-patch.diff"; then
  ok "kustomize storage: console patch data matches the validated Kiri patch"
else
  bad "kustomize storage: console patch data drifted from deploy/console-k3s-console-patch.yaml"
fi

# ---- Kiri console deploy script: local tag also covers the secret-perms init container ---
if grep -qF 'limes-console-secrets-perms=$Tag' "$ROOT/scripts/kiri-deploy-console.ps1" &&
   grep -qF '"name":"limes-console-secrets-perms","imagePullPolicy":"Never"' "$ROOT/scripts/kiri-deploy-console.ps1" &&
   grep -qF 'initContainers[*].name' "$ROOT/scripts/kiri-deploy-console.ps1"; then
  ok "kiri deploy script: pins the secret-perms init container to the same local tag and Never pull policy"
else
  bad "kiri deploy script: the secret-perms init container image/pull policy is not pinned to the local tag"
fi

# ---- Kiri storage script and doc: all three host dirs and claims -------------------------
for f in "$KIRI_STORAGE_SCRIPT" "$KIRI_DOC"; do
  if [ -f "$f" ]; then ok "kiri storage: ${f#"$ROOT"/} exists"; else bad "kiri storage: missing ${f#"$ROOT"/}"; fi
done
if grep -qF '"/var/lib/limes/human-channels"' "$KIRI_STORAGE_SCRIPT" &&
   grep -qF '"/var/lib/limes/session-records"' "$KIRI_STORAGE_SCRIPT" &&
   grep -qF '"/var/lib/limes/usage-ledger"' "$KIRI_STORAGE_SCRIPT" &&
   grep -qF 'delete pv limes-session-records limes-usage-ledger limes-human-channels' "$KIRI_STORAGE_SCRIPT" &&
   grep -qF 'limes-session-records limes-usage-ledger limes-human-channels 2>&1' "$KIRI_STORAGE_SCRIPT" &&
   grep -qF 'foreach ($claim in @("limes-session-records", "limes-usage-ledger", "limes-human-channels"))' "$KIRI_STORAGE_SCRIPT" &&
   grep -qF 'LIMES_LAUNCHER_HUMAN_PVC' "$KIRI_STORAGE_SCRIPT" &&
   grep -qF '/state/human' "$KIRI_STORAGE_SCRIPT"; then
  ok "kiri storage script: creates, checks, waits for and probes the human-channel host dir and claim"
else
  bad "kiri storage script: the human-channel host dir, claim check/wait/bind or console mount check is missing"
fi
if grep -qF 'limes-human-channels' "$KIRI_FLAT" &&
   grep -qF '/var/lib/limes/human-channels' "$KIRI_FLAT" &&
   grep -qF 'LIMES_LAUNCHER_HUMAN_PVC' "$KIRI_FLAT" &&
   grep -qF '/state/human' "$KIRI_FLAT" &&
   grep -qF 'subPath: <session>' "$KIRI_FLAT" &&
   grep -qF '/human/inbox.jsonl' "$KIRI_FLAT" &&
   grep -qF 'message API still refuses' "$KIRI_FLAT" &&
   grep -qF 'UI disables messaging' "$KIRI_FLAT" &&
   grep -qF 'scripts/kiri-session-storage.ps1' "$KIRI_FLAT"; then
  ok "kiri doc: documents the three claims, human mount shapes, host dir and fail-closed messaging"
else
  bad "kiri doc: the human-channel claim, mount shape, host dir or fail-closed messaging is not documented"
fi

# ---- the operator walkthrough: Secrets before the install, both endpoints named ----------
has "$K8S_README" "k8s README: in-cluster install command" 'apply -k k8s/overlays/magpie-in-cluster'
has "$K8S_README" "k8s README: external install command" 'apply -k k8s/overlays/magpie-external'
has "$K8S_README" "k8s README: Magpie in-cluster Service DNS" 'magpie\.limes\.svc\.cluster\.local:3425/v1'
has "$K8S_README" "k8s README: outside URL placeholder" 'magpie\.example\.com/v1'
has "$K8S_README" "k8s README: external egress is documented" '[Ee]gress'
has "$K8S_README" "k8s README: image override is documented" 'newTag'
has "$K8S_README" "k8s README: namespace override is documented" 'Namespace`? object'
if grep -qF 'Single-node only' "$K8S_FLAT" &&
   grep -qE 'multi-node' "$K8S_FLAT" &&
   grep -qF 'ReadWriteMany' "$K8S_FLAT" &&
   grep -qF 'scripts/kiri-session-storage.ps1' "$K8S_FLAT"; then
  ok "k8s README: documents the single-node hostPath boundary, the multi-node RWX replacement and the Kiri path"
else
  bad "k8s README: the single-node boundary, multi-node RWX replacement or Kiri path is not documented"
fi
if grep -qE 'install -d -o 1000 -g 1000 -m 0777' "$K8S_FLAT" &&
   grep -qF 'fsGroup' "$K8S_FLAT" &&
   grep -qE 'fail to write' "$K8S_FLAT"; then
  ok "k8s README: the one-time host-directory step and the fsGroup/session-write failure are documented"
else
  bad "k8s README: the host-directory step or its failure mode is not documented"
fi
if grep -qF '/var/lib/limes/human-channels' "$K8S_FLAT" &&
   grep -qF 'LIMES_LAUNCHER_HUMAN_PVC' "$K8S_FLAT" &&
   grep -qF '/state/human' "$K8S_FLAT" &&
   grep -qF 'subPath: <session>' "$K8S_FLAT" &&
   grep -qF '/human/inbox.jsonl' "$K8S_FLAT" &&
   grep -qF 'writable by the console' "$K8S_FLAT" &&
   grep -qF 'message API still refuses' "$K8S_FLAT" &&
   grep -qF 'UI disables messaging' "$K8S_FLAT"; then
  ok "k8s README: documents the human-channel claim, uid 1000/readable-by-Pod requirement, mount shapes and fail-closed messaging"
else
  bad "k8s README: the human-channel claim, uid 1000/readable-by-Pod requirement, mount shapes or fail-closed messaging is not documented"
fi
if grep -qF 'Retain' "$K8S_FLAT" &&
   grep -qF 'survive on the node' "$K8S_FLAT" &&
   grep -qF 'not a security boundary' "$K8S_FLAT" &&
   grep -qF 'not a backup' "$K8S_FLAT"; then
  ok "k8s README: Retain, hostPath data surviving removal, and the security/backup limits are documented"
else
  bad "k8s README: Retain, surviving hostPath data or the security/backup limits are not documented"
fi
r_dir=$(grep -n 'install -d -o 1000 -g 1000 -m 0777' "$K8S_README" | head -1 | cut -d: -f1)
r_ns=$(grep -n 'create namespace limes' "$K8S_README" | head -1 | cut -d: -f1)
r_tok=$(grep -n 'create secret generic limes-console-token' "$K8S_README" | head -1 | cut -d: -f1)
r_cred=$(grep -n 'create secret generic limes-credentials' "$K8S_README" | head -1 | cut -d: -f1)
r_apply=$(grep -n 'apply -k k8s/overlays/magpie-in-cluster' "$K8S_README" | tail -1 | cut -d: -f1)
if [ -n "$r_dir" ] && [ -n "$r_ns" ] && [ -n "$r_tok" ] && [ -n "$r_cred" ] && [ -n "$r_apply" ] &&
   [ "$r_dir" -lt "$r_ns" ] && [ "$r_ns" -lt "$r_tok" ] &&
   [ "$r_tok" -lt "$r_cred" ] && [ "$r_cred" -lt "$r_apply" ]; then
  ok "k8s README: host directories, namespace and both Secrets are created before the install command"
else
  bad "k8s README: the prerequisite order (host directories, namespace, token, credentials, install) is not shown"
fi

has "$DEPLOY_DOC" "docs: the kustomize install command is documented" 'apply -k k8s/overlays/magpie-in-cluster'
has "$DEPLOY_DOC" "docs: the external overlay command is documented" 'apply -k k8s/overlays/magpie-external'
has "$DEPLOY_DOC" "docs: the Kustomize README is linked" 'k8s/README\.md'
has "$DEPLOY_DOC" "docs: in-cluster Magpie DNS for the install" 'magpie\.limes\.svc\.cluster\.local:3425/v1'
has "$DEPLOY_DOC" "docs: external Magpie placeholder for the install" 'magpie\.example\.com/v1'
if grep -qF 'k8s/components/session-storage-single-node' "$DEPLOY_FLAT" &&
   grep -qF 'Single-node only' "$DEPLOY_FLAT" &&
   grep -qF 'ReadWriteMany' "$DEPLOY_FLAT" &&
   grep -qF 'hostPath' "$DEPLOY_FLAT"; then
  ok "docs: the Kustomize section documents the session-storage component and its single-node hostPath boundary"
else
  bad "docs: the Kustomize section does not document the session-storage component or its single-node hostPath boundary"
fi
if grep -qF 'limes-human-channels' "$DEPLOY_FLAT" &&
   grep -qF 'LIMES_LAUNCHER_HUMAN_PVC' "$DEPLOY_FLAT" &&
   grep -qF '/state/human' "$DEPLOY_FLAT" &&
   grep -qF 'subPath: <session>' "$DEPLOY_FLAT" &&
   grep -qF '/human/inbox.jsonl' "$DEPLOY_FLAT" &&
   grep -qF 'writable by console uid 1000' "$DEPLOY_FLAT" &&
   grep -qF 'message API still refuses' "$DEPLOY_FLAT" &&
   grep -qF 'UI disables messaging' "$DEPLOY_FLAT"; then
  ok "docs: the Kustomize section documents the human claim, its mount shapes and fail-closed messaging"
else
  bad "docs: the Kustomize section does not document the human claim, its mount shapes and fail-closed messaging"
fi
d_dir=$(grep -n 'install -d -o 1000 -g 1000 -m 0777' "$DEPLOY_DOC" | head -1 | cut -d: -f1)
d_ns=$(grep -n 'create namespace limes' "$DEPLOY_DOC" | tail -1 | cut -d: -f1)
d_cred=$(grep -n 'create secret generic limes-credentials' "$DEPLOY_DOC" | tail -1 | cut -d: -f1)
d_apply=$(grep -n 'apply -k k8s/overlays/magpie-in-cluster' "$DEPLOY_DOC" | head -1 | cut -d: -f1)
if [ -n "$d_dir" ] && [ -n "$d_ns" ] && [ -n "$d_cred" ] && [ -n "$d_apply" ] &&
   [ "$d_dir" -lt "$d_ns" ] && [ "$d_ns" -lt "$d_cred" ] && [ "$d_cred" -lt "$d_apply" ]; then
  ok "docs: the kustomize sequence creates host directories, the namespace and Secrets before apply -k"
else
  bad "docs: the kustomize sequence does not show host directories, the namespace and Secrets before apply -k"
fi

# ---- kustomize rendered output: what kubectl apply -k would actually send ----------------
# The static checks above pin the files; these render base and both overlays with the same
# loader the install uses and assert the objects kubectl would receive. Each rendered check
# prints one line whether the build runs or is skipped (no kubectl or kustomize on PATH), so
# the check count does not depend on the machine.

render_doc() { # rendered-file kind metadata-name -> one YAML document
  awk -v kind="$2" -v name="$3" '
    function flush() {
      if (doc ~ ("(^|\n)kind: " kind "(\n|$)") &&
          (name == "" || doc ~ ("\n  name: " name "(\n|$)"))) {
        printf "%s", doc
      }
      doc = ""
    }
    /^---$/ { flush(); next }
    { doc = doc $0 "\n" }
    END { flush() }
  ' "$1"
}

env_block() { # file -> the active env: list of the console Deployment/container
  awk '
    /^[[:space:]]*env:[[:space:]]*$/ {
      inenv=1; match($0, /^[[:space:]]*/); base=RLENGTH; next
    }
    inenv {
      if ($0 ~ /^[[:space:]]*$/) next
      match($0, /^[[:space:]]*/); ind=RLENGTH
      if (ind <= base && $0 !~ /^[[:space:]]*-/) { inenv=0; next }
      print
    }
  ' "$1"
}

env_names() { # env-list on stdin -> one variable name per line
  awk '
    /^[[:space:]]*-[[:space:]]*\{[[:space:]]*name:[[:space:]]*/ {
      s=$0; sub(/^.*\{[[:space:]]*name:[[:space:]]*/, "", s); sub(/[^A-Za-z0-9_].*$/, "", s); print s; next
    }
    /^[[:space:]]*-[[:space:]]*name:[[:space:]]*/ {
      s=$0; sub(/^.*name:[[:space:]]*/, "", s); sub(/[^A-Za-z0-9_].*$/, "", s); print s
    }
  '
}

env_pairs() { # env-list on stdin -> name|literal-value per line (empty for valueFrom)
  awk '
    /^[[:space:]]*-[[:space:]]*name:[[:space:]]*/ {
      if (name != "") print name "|" val
      s=$0; sub(/^.*name:[[:space:]]*/, "", s); sub(/[^A-Za-z0-9_].*$/, "", s); name=s; val=""; next
    }
    /^[[:space:]]*value:[[:space:]]*/ {
      s=$0; sub(/^[[:space:]]*value:[[:space:]]*/, "", s); val=s; next
    }
    END { if (name != "") print name "|" val }
  '
}

mount_block() { # file -> the active volumeMounts: list
  awk '
    /^[[:space:]]*volumeMounts:[[:space:]]*$/ {
      inv=1; match($0, /^[[:space:]]*/); base=RLENGTH; next
    }
    inv {
      if ($0 ~ /^[[:space:]]*$/) next
      match($0, /^[[:space:]]*/); ind=RLENGTH
      if (ind <= base && $0 !~ /^[[:space:]]*-/) { inv=0; next }
      print
    }
  ' "$1"
}

mount_entries() { # volumeMounts list on stdin -> mountPath|name|subPath per entry
  awk '
    function emit() { if (mp != "" || nm != "") print mp "|" nm "|" sp }
    /^[[:space:]]*-[[:space:]]/ {
      emit(); mp=""; nm=""; sp=""; s=$0
      sub(/^[[:space:]]*-[[:space:]]*/, "", s)
      if (s ~ /^mountPath:/) { sub(/^mountPath:[[:space:]]*/, "", s); mp=s; next }
      if (s ~ /^name:/) { sub(/^name:[[:space:]]*/, "", s); nm=s; next }
      if (s ~ /^subPath:/) { sub(/^subPath:[[:space:]]*/, "", s); sp=s; next }
      next
    }
    /^[[:space:]]*mountPath:[[:space:]]*/ { s=$0; sub(/^[[:space:]]*mountPath:[[:space:]]*/, "", s); mp=s; next }
    /^[[:space:]]*name:[[:space:]]*/ { s=$0; sub(/^[[:space:]]*name:[[:space:]]*/, "", s); nm=s; next }
    /^[[:space:]]*subPath:[[:space:]]*/ { s=$0; sub(/^[[:space:]]*subPath:[[:space:]]*/, "", s); sp=s; next }
    END { emit() }
  '
}

vol_block() { # file -> the active volumes: list
  awk '
    /^[[:space:]]*volumes:[[:space:]]*$/ {
      inv=1; match($0, /^[[:space:]]*/); base=RLENGTH; next
    }
    inv {
      if ($0 ~ /^[[:space:]]*$/) next
      match($0, /^[[:space:]]*/); ind=RLENGTH
      if (ind <= base && $0 !~ /^[[:space:]]*-/) { inv=0; next }
      print
    }
  ' "$1"
}

vol_pairs() { # volumes list on stdin -> name|claimName per entry (empty for emptyDir)
  awk '
    function emit() { if (nm != "") print nm "|" claim }
    /^[[:space:]]*-[[:space:]]/ {
      emit(); nm=""; claim=""; s=$0
      if (match(s, /name:[[:space:]]*[A-Za-z0-9_.-]+/)) {
        n=substr(s, RSTART, RLENGTH); sub(/^name:[[:space:]]*/, "", n); nm=n
      }
      next
    }
    /^[[:space:]]*name:[[:space:]]*/ {
      s=$0; sub(/^[[:space:]]*name:[[:space:]]*/, "", s); nm=s; next
    }
    /^[[:space:]]*claimName:[[:space:]]*/ {
      s=$0; sub(/^[[:space:]]*claimName:[[:space:]]*/, "", s); claim=s; next
    }
    END { emit() }
  '
}

rendered_fail=0
rendered_bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); rendered_fail=1; }

check_rendered_pv() { # render label name host-path storage
  rf=$1; label=$2; name=$3; path=$4; storage=$5
  doc=$(render_doc "$rf" PersistentVolume "$name")
  if [ -z "$doc" ]; then
    rendered_bad "kustomize rendered $label: PersistentVolume/$name is missing"
    return 0
  fi
  printf '%s\n' "$doc" > "$TMP/pv-$label-$name"
  for pattern in \
    "kind: PersistentVolume" \
    "name: $name" \
    "storage: $storage" \
    "persistentVolumeReclaimPolicy: Retain" \
    "storageClassName: \"\"" \
    "path: $path" \
    "type: DirectoryOrCreate" \
    "- ReadWriteMany"
  do
    grep -qF -- "$pattern" "$TMP/pv-$label-$name" ||
      rendered_bad "kustomize rendered $label: PersistentVolume/$name lacks '$pattern'"
  done
}

check_rendered_pvc() { # render label name storage
  rf=$1; label=$2; name=$3; storage=$4
  doc=$(render_doc "$rf" PersistentVolumeClaim "$name")
  if [ -z "$doc" ]; then
    rendered_bad "kustomize rendered $label: PersistentVolumeClaim/$name is missing"
    return 0
  fi
  printf '%s\n' "$doc" > "$TMP/pvc-$label-$name"
  for pattern in \
    "kind: PersistentVolumeClaim" \
    "name: $name" \
    "namespace: limes" \
    "storage: $storage" \
    "storageClassName: \"\"" \
    "volumeName: $name" \
    "- ReadWriteMany"
  do
    grep -qF -- "$pattern" "$TMP/pvc-$label-$name" ||
      rendered_bad "kustomize rendered $label: PersistentVolumeClaim/$name lacks '$pattern'"
  done
}

check_rendered_console_pvc() { # render label name storage access-mode
  rf=$1; label=$2; name=$3; storage=$4; access=$5
  doc=$(render_doc "$rf" PersistentVolumeClaim "$name")
  if [ -z "$doc" ]; then
    rendered_bad "kustomize rendered $label: PersistentVolumeClaim/$name is missing"
    return 0
  fi
  printf '%s\n' "$doc" > "$TMP/pvc-console-$label-$name"
  for pattern in \
    "kind: PersistentVolumeClaim" \
    "name: $name" \
    "namespace: limes" \
    "storage: $storage" \
    "- $access"
  do
    grep -qF -- "$pattern" "$TMP/pvc-console-$label-$name" ||
      rendered_bad "kustomize rendered $label: PersistentVolumeClaim/$name lacks '$pattern'"
  done
}

check_rendered_overlay() { # render expected-api-base label
  rf=$1; expected_base=$2; label=$3
  console_doc="$TMP/console-$label.yaml"
  render_doc "$rf" Deployment limes-console > "$console_doc"
  if [ ! -s "$console_doc" ]; then
    rendered_bad "kustomize rendered $label: Deployment/limes-console is missing"
    return 0
  fi

  env_block "$console_doc" | env_pairs > "$TMP/env-pairs-$label"
  env_block "$console_doc" | env_names > "$TMP/env-names-$label"
  for pair in \
    "LIMES_LAUNCHER_STATE_PVC|limes-session-records" \
    "LIMES_LAUNCHER_AUDIT_PVC|limes-usage-ledger" \
    "LIMES_LAUNCHER_HUMAN_PVC|limes-human-channels" \
    "LIMES_AUDIT_FILE|/state/audit/usage.jsonl" \
    "LIMES_CONSOLE_SECRETS_DIR|/config/secrets" \
    "LIMES_LAUNCHER_API_BASE|$expected_base" \
    "LIMES_LAUNCHER_API_STYLE|openai" \
    "LIMES_LAUNCHER_IMAGE|ghcr.io/xudaotutou/limes:edge"
  do
    grep -qxF -- "$pair" "$TMP/env-pairs-$label" ||
      rendered_bad "kustomize rendered $label: console Deployment env is missing $pair"
  done
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    grep -qxF -- "$name" "$TMP/env-names-$label" ||
      rendered_bad "kustomize rendered $label: console Deployment dropped original env var $name"
  done < "$TMP/original-env-names"
  dups=$(sort "$TMP/env-names-$label" | uniq -d || true)
  if [ -n "$dups" ]; then
    rendered_bad "kustomize rendered $label: duplicate env var(s) on the console Deployment: $dups"
  fi

  mount_block "$console_doc" | mount_entries > "$TMP/mounts-$label"
  for mount in \
    "/state/sessions|session-records|sessions" \
    "/state/workspaces|session-records|workspaces" \
    "/state/ephemeral|session-records|ephemeral" \
    "/state/audit|usage-ledger|" \
    "/state/human|human-channels|" \
    "/config/secrets|console-secrets|" \
    "/state|state|" \
    "/tmp|tmp|"
  do
    grep -qxF -- "$mount" "$TMP/mounts-$label" ||
      rendered_bad "kustomize rendered $label: volumeMount is missing $mount (mountPath|name|subPath)"
  done
  vol_block "$console_doc" | vol_pairs > "$TMP/volumes-$label"
  for volume in \
    "session-records|limes-session-records" \
    "usage-ledger|limes-usage-ledger" \
    "human-channels|limes-human-channels" \
    "console-secrets|limes-console-secrets" \
    "state|limes-console-state" \
    "tmp|"
  do
    grep -qxF -- "$volume" "$TMP/volumes-$label" ||
      rendered_bad "kustomize rendered $label: volume is missing $volume (name|claimName)"
  done

  check_rendered_pv "$rf" "$label" limes-session-records /var/lib/limes/session-records 10Gi
  check_rendered_pv "$rf" "$label" limes-usage-ledger /var/lib/limes/usage-ledger 1Gi
  check_rendered_pv "$rf" "$label" limes-human-channels /var/lib/limes/human-channels 1Gi
  check_rendered_pvc "$rf" "$label" limes-session-records 10Gi
  check_rendered_pvc "$rf" "$label" limes-usage-ledger 1Gi
  check_rendered_pvc "$rf" "$label" limes-human-channels 1Gi
  check_rendered_console_pvc "$rf" "$label" limes-console-secrets 1Gi ReadWriteOnce
}

# The loader is the thing that must accept the layout: claim-free and offline when kubectl or
# kustomize is present. Every check below prints one stable line in the skipped branch too.
RENDER_TOOL=
if command -v kubectl >/dev/null 2>&1 && kubectl kustomize --help >/dev/null 2>&1; then
  RENDER_TOOL=kubectl
elif command -v kustomize >/dev/null 2>&1; then
  RENDER_TOOL=kustomize
fi

render_kustomize() { # dir out
  if [ "$RENDER_TOOL" = kubectl ]; then
    kubectl kustomize "$1" > "$2"
  else
    kustomize build --load-restrictor=LoadRestrictionsRootOnly "$1" > "$2"
  fi
}

if [ -n "$RENDER_TOOL" ]; then
  build_ok=1
  render_kustomize "$ROOT/deploy" "$TMP/base.yaml" || build_ok=0
  render_kustomize "$(dirname "$K8S_IC")" "$TMP/in-cluster.yaml" || build_ok=0
  render_kustomize "$(dirname "$K8S_EXT")" "$TMP/external.yaml" || build_ok=0
  if [ "$build_ok" -eq 1 ]; then
    if [ "$RENDER_TOOL" = kubectl ]; then
      ok "kustomize: base and both overlays build with kubectl kustomize (kubectl apply -k's loader)"
    else
      ok "kustomize: base and both overlays build with the kustomize CLI"
    fi
  else
    if [ "$RENDER_TOOL" = kubectl ]; then
      bad "kustomize: the base or an overlay does not build with kubectl kustomize"
    else
      bad "kustomize: the base or an overlay does not build with the kustomize CLI"
    fi
  fi

  if [ "$build_ok" -eq 1 ]; then
    env_block "$CONSOLE" | env_names > "$TMP/original-env-names"
    if [ ! -s "$TMP/original-env-names" ]; then
      rendered_bad "kustomize rendered: could not extract the original console env vars from deploy/console.yaml"
    fi
    check_rendered_overlay "$TMP/in-cluster.yaml" "http://magpie.limes.svc.cluster.local:3425/v1" in-cluster
    check_rendered_overlay "$TMP/external.yaml" "https://magpie.example.com/v1" external
    if [ "$rendered_fail" -eq 0 ]; then
      ok "kustomize rendered: both overlays carry all three PV/PVC pairs, the console secret-store PVC/env/mount/volume and the console env/mounts/volumes, keeping every original env var"
    fi

    rendered_secret=$(grep -nE '^kind:[[:space:]]*Secret([[:space:]]|$)|secretGenerator|sk-[A-Za-z0-9]{8}' \
      "$TMP/in-cluster.yaml" "$TMP/external.yaml" || true)
    rendered_pod=$(grep -nE '^kind:[[:space:]]*Pod([[:space:]]|$)' \
      "$TMP/in-cluster.yaml" "$TMP/external.yaml" || true)
    if [ -n "$rendered_secret" ] || [ -n "$rendered_pod" ]; then
      [ -n "$rendered_secret" ] && bad "kustomize rendered: a Secret, secretGenerator or key material is present"
      [ -n "$rendered_pod" ] && bad "kustomize rendered: the one-off session Pod was not removed"
    else
      ok "kustomize rendered: both overlays contain no Secret, no secretGenerator and no session Pod"
    fi
  else
    bad "kustomize rendered: overlays could not be rendered for the storage assertions"
    bad "kustomize rendered: overlays could not be rendered for the no-Secret/no-Pod assertions"
  fi
else
  ok "kustomize: build check skipped (no kubectl or kustomize on PATH)"
  ok "kustomize rendered: storage assertions skipped (no kubectl or kustomize on PATH)"
  ok "kustomize rendered: no-Secret/no-Pod assertions skipped (no kubectl or kustomize on PATH)"
fi

# ---- Phase 1 tool sedimentation: optional toolhost example + console env/README -----------
# The toolhost is operator-provisioned and the example uses the local `limes-toolhost:dev` tag
# (release also publishes `ghcr.io/xudaotutou/limes-toolhost`), so its manifests are an
# applyable example outside the Kustomize base (the base must never reference it), mounting
# the console's own state PVC read-only at /tools/active. The console gets commented env
# examples and the K8s README documents the mount, env, reserved names and single-node limit.
TOOLHOST_EXAMPLE="$ROOT/deploy/toolhost-k8s.example.yaml"
if [ -f "$TOOLHOST_EXAMPLE" ] &&
   grep -qF 'name: limes-toolhost' "$TOOLHOST_EXAMPLE" &&
   grep -qF -- '--tools-dir' "$TOOLHOST_EXAMPLE" &&
   grep -qF -- '- /tools/active' "$TOOLHOST_EXAMPLE" &&
   grep -qF -- '--listen' "$TOOLHOST_EXAMPLE" &&
   grep -qF -- '- 0.0.0.0:19876' "$TOOLHOST_EXAMPLE"; then
  ok "toolhost example: deploy/toolhost-k8s.example.yaml runs limes-toolhost serve --tools-dir /tools/active --listen 0.0.0.0:19876"
else
  bad "toolhost example: deploy/toolhost-k8s.example.yaml is missing or does not run serve --tools-dir /tools/active --listen 0.0.0.0:19876"
fi
if grep -qF 'claimName: limes-console-state' "$TOOLHOST_EXAMPLE" &&
   grep -qF 'readOnly: true' "$TOOLHOST_EXAMPLE" &&
   grep -qF 'mountPath: /tools/active' "$TOOLHOST_EXAMPLE" &&
   grep -qF 'automountServiceAccountToken: false' "$TOOLHOST_EXAMPLE" &&
   grep -qF 'image: limes-toolhost:dev' "$TOOLHOST_EXAMPLE"; then
  ok "toolhost example: mounts the console state claim read-only at /tools/active, runs the operator-built image, and needs no ServiceAccount token"
else
  bad "toolhost example: does not mount limes-console-state read-only at /tools/active (or lacks the operator-built image/no-SA-token settings)"
fi
if ! grep -qE '^kind:[[:space:]]*Secret([[:space:]]|$)|secretGenerator|REPLACE_ME|sk-[A-Za-z0-9]{8}' "$TOOLHOST_EXAMPLE"; then
  ok "toolhost example: defines no Secret, secretGenerator or placeholder key (the toolhost needs none)"
else
  bad "toolhost example: defines a Secret, secretGenerator or placeholder key"
fi
if ! grep -qF 'toolhost-k8s.example.yaml' "$ROOT/deploy/kustomization.yaml"; then
  ok "toolhost example: is not part of the Kustomize base (operator-applied, not installed by default)"
else
  bad "toolhost example: was added to the Kustomize base (the image is not released)"
fi
for var in LIMES_TOOLHOST_URL LIMES_TOOL_AUTO_GLOBAL LIMES_TOOL_PROPOSALS; do
  if grep -qE "^[[:space:]]*#[[:space:]]*[-{].*name: $var" "$CONSOLE"; then
    ok "console: $var is a documented commented example"
  else
    bad "console: $var is not a documented commented example in deploy/console.yaml"
  fi
done
if grep -qF 'LIMES_LAUNCHER_MCP_INTERNAL_URL' "$CONSOLE" &&
   grep -qF 'LIMES_MCP_INTERNAL_TOKEN' "$CONSOLE" &&
   grep -qF 'tools/active' "$CONSOLE" &&
   grep -qF 'tools/candidates' "$CONSOLE" &&
   grep -qF 'limes-toolhost' "$CONSOLE"; then
  ok "console: documents the limes_control internal URL/token pair, the tools/ artifacts and the operator toolhost"
else
  bad "console: does not document the limes_control internal URL/token pair, tools/ artifacts or the operator toolhost"
fi
if grep -qF 'deploy/toolhost-k8s.example.yaml' "$K8S_FLAT" &&
   grep -qF 'serve --tools-dir /tools/active --listen 0.0.0.0:19876' "$K8S_FLAT" &&
   grep -qF 'LIMES_TOOLHOST_URL' "$K8S_FLAT" &&
   grep -qF 'LIMES_TOOL_AUTO_GLOBAL' "$K8S_FLAT" &&
   grep -qF 'LIMES_TOOL_PROPOSALS' "$K8S_FLAT"; then
  ok "k8s README: documents the toolhost example/mount, LIMES_TOOLHOST_URL, LIMES_TOOL_AUTO_GLOBAL and LIMES_TOOL_PROPOSALS"
else
  bad "k8s README: does not document the toolhost example/mount and the tool-sedimentation env"
fi
if grep -qF 'limes-toolhost:dev' "$K8S_FLAT" &&
   grep -qF 'limes_con' "$K8S_FLAT" &&
   grep -qF 'read-only' "$K8S_FLAT" &&
   grep -qF 'LIMES_LAUNCHER_MCP_INTERNAL_URL' "$K8S_FLAT" &&
   grep -qF 'reserved' "$K8S_FLAT" &&
   grep -qF 'schema v6' "$K8S_FLAT"; then
  ok "k8s README: documents the toolhost image, the read-only mount, the internal URL/token pair, reserved names and schema v6"
else
  bad "k8s README: missing the toolhost image, read-only mount, internal URL/token pair, reserved names or schema v6"
fi

# ---- console: the local host bridge stays local-only (K8s keeps host_bridge:null) -----
# P2 (ADR 0034): the bridge is started only by the local host entries (`limes-console start`
# on Linux, tools/limes-launcher `up` on Windows), which pass LIMES_HOST_BRIDGE_URL/_TOKEN
# to the console container; K8s/remote consoles have no bridge and GET /api/host returns
# host_bridge:null. The token is per-start and loopback-only, so no manifest may enable these
# variables (documented comments in deploy/console.yaml are fine).
bridge_env_hits=""
for f in "$CONSOLE" "$K8S" "$KIRI_CONSOLE_PATCH" "$K8S_CONSOLE_PATCH" "$COMPOSE"; do
  [ -f "$f" ] || continue
  if grep -nE 'LIMES_HOST_BRIDGE_(URL|TOKEN)' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' >/dev/null 2>&1; then
    bridge_env_hits="$bridge_env_hits $(basename "$f")"
  fi
done
if [ -z "$bridge_env_hits" ]; then
  ok "deploy: no Kubernetes/Compose console manifest sets LIMES_HOST_BRIDGE_URL/_TOKEN (host bridge is local-only)"
else
  bad "deploy: manifests enable the local-only host bridge env:$bridge_env_hits"
fi
if grep -qF 'LIMES_HOST_BRIDGE_URL' "$CONSOLE" &&
   grep -qF 'LIMES_HOST_BRIDGE_TOKEN' "$CONSOLE" &&
   grep -qF 'host_bridge:null' "$CONSOLE" &&
   grep -qF 'Local host bridge (P2' "$CONSOLE"; then
  ok "console: deploy/console.yaml documents the local-only host bridge (K8s keeps host_bridge:null)"
else
  bad "console: deploy/console.yaml no longer documents the local-only host bridge"
fi

if [ "$fails" -eq 0 ]; then echo "all deploy checks passed"; else echo "$fails deploy check(s) failed"; exit 1; fi
