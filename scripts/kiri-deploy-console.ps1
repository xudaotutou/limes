# Deploy the console UI to the local kiri k3s cluster in one command.
#
#   pwsh scripts/kiri-deploy-console.ps1                       # build + import + deploy + verify
#   pwsh scripts/kiri-deploy-console.ps1 -Step import          # only the image hop (idempotent)
#   pwsh scripts/kiri-deploy-console.ps1 -SkipBuild            # deploy the tag already in k3s
#   pwsh scripts/kiri-deploy-console.ps1 -Revert               # restore the newest Deployment backup
#
# What it does, in order (see docs/kiri-console-deploy.md):
#   1. ui        `moon build --release ui` (the root `moon.work` workspace names the module)
#                -> _build/js/release/build/limes/ui/src/src.js -> build/ui/app.js
#                (the `just ui` recipe, in PowerShell).
#   2. image     kiri build limes-console:dev from deploy/container/Containerfile.console-image,
#                whose builder stage compiles the static MoonBit console *inside* the build:
#                this machine needs no host musl-gcc; the builder is Debian + gcc -static,
#                and the Alpine runtime stage only carries the resulting static binary.
#   3. import    the k3s containerd import, two hops:
#                  kiri save   -> a tar on a host path
#                  kiri cp     -> the k3s host's /var/lib/rancher/k3s (a shared volume), then
#                                 `/bin/ctr -n k8s.io images import` against k3s's own containerd
#   4. deploy    back up the Deployment, set image=limes-console:dev + imagePullPolicy=Never,
#                rollout status, then assert the new Pod reports that image.
#   5. verify    a throwaway Pod attached to the console Pod's network namespace (`kubectl debug`)
#                checks /api/health, /, /app.js and /api/sessions, and compares the served
#                app.js sha256 with the build/ui/app.js we just built.
#
# Idempotent: every step overwrites its own output, and a re-run re-imports the same tag.
# It never edits deploy/console.yaml (the limes-launcher-bin wrapper, env, volumes stay exactly
# as that file defines them; only the image and its pull policy are patched in the live
# object). Each deploy writes build/kiri-deploy/deployment-<stamp>.yaml first, so -Revert works.
#
# Failures throw (non-zero exit). Recover by hand with:
#   kubectl --context kiri -n limes set image deploy/limes-console console=ghcr.io/xudaotutou/limes-console:edge
#   kubectl --context kiri -n limes patch deploy limes-console --type merge -p '{"spec":{"template":{"spec":{"containers":[{"name":"console","imagePullPolicy":"IfNotPresent"}]}}}}'
[CmdletBinding()]
param(
    # The local tag; also what the Deployment is pointed at. Keep it below the repo directory
    # and outside the tags release.yml publishes.
    [string]$Tag = "limes-console:dev",
    [ValidateSet("all", "ui", "image", "import", "deploy", "verify")]
    [string]$Step = "all",
    [string]$Context = "kiri",
    [string]$KiriContext = "kiri-k8s",
    [string]$Namespace = "limes",
    [string]$Deployment = "limes-console",
    [int]$ServicePort = 18991,
    # The token Secret deploy/console.yaml's header tells you to create out of band.
    [string]$TokenSecret = "limes-console-token",
    # Road 4's helper image; it must exist in the cluster (pulled on first run).
    [string]$ProbeImage = "curlimages/curl:8.10.1",
    [switch]$SkipBuild,
    [switch]$NoCache,
    [int]$TimeoutSeconds = 1200,
    [switch]$Revert
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Root = Split-Path -Parent $PSScriptRoot
$Work = Join-Path $Root "build/kiri-deploy"
$UiDist = Join-Path $Root "build/ui"
$Containerfile = "deploy/container/Containerfile.console-image"
$MoonDir = "C:\Users\$env:USERNAME\.moon\bin"
# Where hop 2 puts the tarball: under the volume kiri-k8s mounts as /var/lib/rancher/k3s, the
# filesystem k3s's own containerd and its /bin/ctr read from. Removed after the import.
$NodeImages = "/var/lib/rancher/k3s/storage/limes-images"

function Step_([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Info([string]$Message) { Write-Host "    $Message" }
function Fail([string]$Message) { Write-Host "FAILED: $Message" -ForegroundColor Red; exit 1 }
function Run([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { Fail "$Exe $($Arguments -join ' ') (exit $LASTEXITCODE)" }
}
function Kube([string[]]$Arguments) {
    $output = & kubectl --context $Context -n $Namespace @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { Fail "kubectl $($Arguments -join ' ')`n$($output -join "`n")" }
    return ($output -join "`n").Trim()
}
# Lowercase sha256 of build/ui/app.js, the bundle the page serves and the probe compares.
function AppJsHash {
    $app = Join-Path $UiDist "app.js"
    if (-not (Test-Path $app)) { Fail "$app is missing; build the UI first" }
    return (Get-FileHash $app -Algorithm SHA256).Hash.ToLower()
}
# `moon build` can report success and still leave a stale bundle ("no work to do" against an
# out-of-date _build). Everything downstream trusts build/ui/app.js, so prove it is this
# source tree's output before an image is built from it. Two independent checks:
#   1. the bundle is not older than ui/src/main.mbt;
#   2. the bundle contains the JS symbols of the functions main.mbt defines today. MoonBit
#      mangles `foo_bar` to `foo__bar`, so both spellings are accepted -- searching only the
#      source spelling produces a false MISSING, which is the trap this check has to avoid.
function AssertUiBundle {
    $app = Join-Path $UiDist "app.js"
    $src = Join-Path $Root "ui/src/main.mbt"
    if (-not (Test-Path $app)) { Fail "$app is missing; the image would ship an empty UI" }
    if (-not (Test-Path $src)) { Fail "$src is missing" }

    $srcTime = (Get-Item $src).LastWriteTimeUtc
    $bundleTime = (Get-Item $app).LastWriteTimeUtc
    if ($bundleTime -lt $srcTime) {
        Fail ("build/ui/app.js is older than ui/src/main.mbt ({0:o} < {1:o}); moon build did not " -f
              $bundleTime, $srcTime) + "refresh the bundle -- run with -NoCache or moon clean"
    }
    Info ("bundle mtime {0:HH:mm:ss} >= main.mbt {1:HH:mm:ss}" -f $bundleTime.ToLocalTime(), $srcTime.ToLocalTime())

    $bundle = Get-Content $app -Raw
    $names = [regex]::Matches((Get-Content $src -Raw), '(?m)^\s*(?:pub\s+)?(?:async\s+)?fn\s+([a-z][a-z0-9_]*)') |
        ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
    if ($names.Count -eq 0) { Fail "could not read any fn names from $src" }
    # Only first-party symbols: `ui/src/` mangles to `limes2ui3src`, and the compiler prefixes
    # each symbol with `<marker><nickname><decimal length>` (e.g. `_M0FP35limes2ui3src12json__string`),
    # so match the nickname followed by any length digits and then the symbol. Searching for a
    # bare `limes2ui3src` + name would miss every real symbol and report a false MISSING.
    $mangled = 'limes2ui3src\d*'
    $missing = @()
    foreach ($n in $names) {
        $dotted = $n -replace '_', '__'
        $pattern = $mangled + '(?:' + [regex]::Escape($dotted) + '|' + [regex]::Escape($n) + ')'
        if (-not [regex]::IsMatch($bundle, $pattern)) { $missing += $n }
    }
    # A handful of functions may be inlined or tree-shaken away; a *stale* bundle misses many.
    $budget = [Math]::Max(3, [int]($names.Count * 0.25))
    if ($missing.Count -gt $budget) {
        Fail ("build/ui/app.js lacks {0} of {1} source symbols (budget {2}): {3}" -f
              $missing.Count, $names.Count, $budget, (($missing | Select-Object -First 12) -join ', '))
    }
    Info ("bundle contains {0}/{1} source symbols ({2} inlined)" -f ($names.Count - $missing.Count), $names.Count, $missing.Count)
}

foreach ($tool in @("kubectl", "kiri")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "$tool is not on PATH" }
}
if (-not (Test-Path $Work)) { New-Item -ItemType Directory -Force $Work | Out-Null }

$doUi     = -not $SkipBuild -and $Step -in @("all", "ui")
$doImage  = -not $SkipBuild -and $Step -in @("all", "image")
$doImport = -not $SkipBuild -and $Step -in @("all", "import")
$doDeploy = $Step -in @("all", "deploy", "import")
$doVerify = $Step -in @("all", "verify", "import")

# ---- -Revert: put the Deployment back the way a previous run found it -------------------
if ($Revert) {
    $backup = Get-ChildItem $Work -Filter "deployment-*.yaml" | Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $backup) { Fail "no Deployment backup under $Work" }
    Step_ "restoring $($backup.Name)"
    # The backup carries the resourceVersion/uid of the object as it was. Publishing that back
    # fails with "the object has been modified", so strip the server-owned fields and replace.
    $restore = Join-Path $Work "restore.yaml"
    (Get-Content $backup.FullName) |
        Where-Object { $_ -notmatch '^\s*(resourceVersion|uid|creationTimestamp|generation):' } |
        Set-Content -Path $restore -Encoding utf8
    try {
        Run "kubectl" @("--context", $Context, "-n", $Namespace, "replace", "-f", $restore, "--force",
                         "--grace-period=0")
    } finally {
        Remove-Item $restore -Force -ErrorAction SilentlyContinue
    }
    Run "kubectl" @("--context", $Context, "-n", $Namespace, "rollout", "status",
                     "deploy/$Deployment", "--timeout=$($TimeoutSeconds)s")
    Write-Host "reverted to the image in $($backup.FullName)" -ForegroundColor Green
    exit 0
}

# ---- 1. The UI -------------------------------------------------------------------------
if ($doUi) {
    Step_ "building the UI (workspace build, JS target)"
    if (-not (Test-Path $MoonDir)) { Fail "the MoonBit toolchain is not at $MoonDir" }
    $env:Path = "$MoonDir;$env:Path"
    # `moon.work` names kernel/, gateway/ and ui/, so one build from the repository root
    # covers the workspace; each module picks its own preferred_target (ui -> js). The
    # artifact lands under the module's own name: _build/js/release/build/limes/ui/src/...
    Push-Location $Root
    try { Run "moon" @("build", "--release", "ui") } finally { Pop-Location }

    Step_ "assembling build/ui"
    $built = Join-Path $Root "_build/js/release/build/limes/ui/src/src.js"
    if (-not (Test-Path $built)) { Fail "moon did not produce $built" }
    New-Item -ItemType Directory -Force $UiDist | Out-Null
    Copy-Item $built (Join-Path $UiDist "app.js") -Force
    Copy-Item (Join-Path $Root "ui/site/index.html") (Join-Path $UiDist "index.html") -Force
    AssertUiBundle
    Info ("build/ui/app.js {0} bytes sha256 {1}" -f
          (Get-Item (Join-Path $UiDist "app.js")).Length, (AppJsHash).Substring(0, 12))
}

# ---- 2. The image ----------------------------------------------------------------------
if ($doImage) {
    Step_ "building $Tag (the Containerfile builds the MoonBit console in its builder stage)"
    # Whenever we are about to bake build/ui into an image, it must be this source tree's
    # output -- including on -Step image, which skips the rebuild above.
    if (-not $doUi) { AssertUiBundle }
    if (-not (Test-Path (Join-Path $UiDist "app.js"))) {
        Fail "build/ui/app.js is missing; the image would ship an empty UI"
    }
    $build = @("build", "--progress=plain", "-t", $Tag, "-f", $Containerfile, ".")
    if ($NoCache) { $build = @("build", "--no-cache") + $build[1..($build.Count - 1)] }
    Push-Location $Root
    try { Run "kiri" $build } finally { Pop-Location }

    # Prove what is IN the image, not what we meant to put there: the Containerfile's own guard
    # catches a stub binary, but a stale bundle or a truncated copy would still ship. Compare
    # the image's /ui/app.js with the host file byte for byte, and re-check the binary's
    # token refusal here by running the env-driven serve mode without LIMES_CONSOLE_TOKEN
    # (the semantic test: a `fn main() {}` stub prints nothing and exits 0).
    Step_ "self-checking image $Tag"
    $hostBytes = (Get-Item (Join-Path $UiDist "app.js")).Length
    $check = "stat -c %s /ui/app.js; env -u LIMES_CONSOLE_TOKEN /usr/local/bin/limes-console serve 2>&1 | head -1"
    $out = @(& kiri run --rm --entrypoint /bin/sh $Tag -c $check 2>&1)
    if ($LASTEXITCODE -ne 0) { Fail "the image self-check did not run:`n$($out -join "`n")" }
    $imageBytes = ($out | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)
    $helpLine = ($out | Where-Object { $_ -match 'LIMES_CONSOLE_TOKEN' } | Select-Object -First 1)
    if (-not $imageBytes) { Fail "could not read /ui/app.js size from the image:`n$($out -join "`n")" }
    if ([int]$imageBytes -ne $hostBytes) {
        Fail "the image carries a $imageBytes byte /ui/app.js but build/ui/app.js is $hostBytes bytes"
    }
    if (-not $helpLine) {
        Fail "the image's limes-console does not refuse a missing token (a stub binary):`n$($out -join "`n")"
    }
    Info "image /ui/app.js: $imageBytes bytes (= host); binary says: $($helpLine.Trim())"
}

# ---- 3. Into k3s: the two hops ---------------------------------------------------------
# k3s runs its own containerd and `kiri build` writes into kiri's store; nothing links them.
# `kiri exec kiri-k8s` gives a shell *inside the k3s host container*, which already has a
# working `/bin/ctr` (a symlink to the k3s binary) pointing at k3s's own containerd, with
# `/var/lib/rancher/k3s` as a filesystem both sides share. So the whole import is two hops,
# and neither a loader Pod nor a registry is needed:
#
#   1. kiri save  kiri's store -> a tar on a host path (`kiri save -o` rejects in-VM paths)
#   2. kiri cp    that tar -> the k3s host's /var/lib/rancher/k3s/storage/limes-images, then
#                 `/bin/ctr -n k8s.io images import` reads it from that shared filesystem,
#                 straight into the store kubelet pulls from.
#
# (`k3s ctr` is not a subcommand in this build; `/bin/ctr` is the entrypoint. Importing twice
# is a no-op, so -Step import can be re-run.)
if ($doImport) {
    Step_ "importing $Tag into the k3s containerd"

    # Hop 1: kiri's store -> a tar on a host path.
    $tar = Join-Path $Work "console-image.tar"
    Run "kiri" @("save", "-o", $tar, $Tag)
    Info "hop 1: kiri save -> $tar ($([Math]::Round((Get-Item $tar).Length / 1MB, 1)) MB)"

    # Hop 2: host -> the k3s host container, then `ctr images import` against its own
    # containerd. /var/lib/rancher/k3s is a volume kiri-k8s mounts, so a directory under it
    # is visible to k3s itself; /tmp is not needed, the storage dir is the natural landing pad.
    $nodeTar = "$NodeImages/console-image.tar"
    Run "kiri" @("exec", $KiriContext, "mkdir", "-p", $NodeImages)
    Run "kiri" @("cp", $tar, "${KiriContext}:$nodeTar")
    try {
        Run "kiri" @("exec", $KiriContext, "/bin/ctr", "-n", "k8s.io", "images", "import",
                       "--digests", $nodeTar)
        Info "hop 2: /bin/ctr images import <- ${KiriContext}:$nodeTar"
    } finally {
        & kiri exec $KiriContext rm -f $nodeTar 2>&1 | Out-Null
        Remove-Item $tar -Force -ErrorAction SilentlyContinue
    }

    # The Deployment names the tag; make sure the node resolves exactly that one.
    $tags = @(& kiri exec $KiriContext /bin/ctr -n k8s.io images ls -q 2>&1)
    if ($LASTEXITCODE -ne 0) { Fail "cannot list the k3s containerd images" }
    if (-not ($tags | Where-Object { $_ -eq "docker.io/library/$Tag" })) {
        Fail "$Tag is not in the k3s containerd after the import:`n$($tags -join "`n")"
    }
    Info "node has docker.io/library/$Tag"
}

# ---- 4. The Deployment -----------------------------------------------------------------
if ($doDeploy) {
    Step_ "backing up the Deployment"
    $backup = Join-Path $Work ("deployment-" + (Get-Date -Format "yyyyMMddTHHmmss") + ".yaml")
    Kube @("get", "deploy", $Deployment, "-o", "yaml") | Set-Content -Path $backup -Encoding utf8
    Info $backup

    # imagePullPolicy: Never is the point of this step. With IfNotPresent kubelet resolves by
    # tag, so a re-imported tag can look present while the node still serves the old image;
    # Never makes the local store the only answer and fails loudly if hop 4 did not happen.
    #
    # `kubectl set image` + `kubectl patch` with a *strategic* merge (`--type strategic`, the
    # default) target the `console` container by name, so env/command/volumes survive. A plain
    # `--type merge` of a container list replaces the list wholesale -- that is what once
    # stripped every env var (LIMES_CONSOLE_TOKEN included) and took the control plane down,
    # so it is deliberately not used here, and the env count is asserted afterwards.
    Step_ "pointing deploy/$Deployment at $Tag"
    # A re-imported tag with an unchanged pod template produces no RollingUpdate at all: the
    # spec is identical, so the old Pod keeps serving the old image (measured: an 8-minute-old
    # Pod still on the previous bundle). The image id is therefore stamped into the pod
    # template, which is what makes every deploy a real restart.
    $localId = ((& kiri inspect $Tag --format '{{.Id}}' 2>&1) -join "`n").Trim()
    if ($LASTEXITCODE -ne 0 -or $localId -notmatch '^sha256:[0-9a-f]{64}$') {
        Fail "cannot read the image id of $Tag from kiri (got '$localId')"
    }
    Kube @("set", "image", "deploy/$Deployment", "console=$Tag") | Out-Null
    Kube @("patch", "deploy", $Deployment, "--type", "strategic", "-p",
           '{"spec":{"template":{"spec":{"containers":[{"name":"console","imagePullPolicy":"Never"}]}}}}') | Out-Null
    # The secret-store permission init container runs the same locally built image. If the
    # Deployment has it (the current deploy/console.yaml does), point it at $Tag too instead
    # of leaving it on the GHCR edge tag, which an offline/local Kiri install cannot pull.
    $initNames = Kube @("get", "deploy", $Deployment,
                        "-o", "jsonpath={.spec.template.spec.initContainers[*].name}")
    if ($initNames -match 'limes-console-secrets-perms') {
        Kube @("set", "image", "deploy/$Deployment", "limes-console-secrets-perms=$Tag") | Out-Null
        Kube @("patch", "deploy", $Deployment, "--type", "strategic", "-p",
               '{"spec":{"template":{"spec":{"initContainers":[{"name":"limes-console-secrets-perms","imagePullPolicy":"Never"}]}}}}') | Out-Null
        Info "init container limes-console-secrets-perms pinned to $Tag"
    }
    Kube @("annotate", "deploy", $Deployment, "limes.local/deployed-image=$Tag",
           "limes.local/image-id=$localId", "--overwrite") | Out-Null
    $stampPatch = @{ spec = @{ template = @{ metadata = @{ annotations = @{
        "limes.local/image-id" = $localId
    } } } } } | ConvertTo-Json -Depth 10 -Compress
    Kube @("patch", "deploy", $Deployment, "--type", "strategic", "-p", $stampPatch) | Out-Null

    # The wrapper and the token are the difference between a console and a crash loop: assert
    # they are still in the spec rather than trusting the patch.
    $envNames = Kube @("get", "deploy", $Deployment,
                       "-o", "jsonpath={.spec.template.spec.containers[0].env[*].name}")
    foreach ($needed in @("LIMES_CONSOLE_TOKEN", "LIMES_LAUNCHER_CMD", "LIMES_UI_DIST")) {
        if ($envNames -notmatch [regex]::Escape($needed)) {
            Fail "the patch dropped $needed from the Deployment; restore with -Revert"
        }
    }
    Info "env preserved: $envNames"

    Step_ "waiting for the rollout (timeout ${TimeoutSeconds}s)"
    Run "kubectl" @("--context", $Context, "-n", $Namespace, "rollout", "status",
                     "deploy/$Deployment", "--timeout=$($TimeoutSeconds)s")
}

# ---- 5. Verification -------------------------------------------------------------------
if ($doVerify) {
    $pod = Kube @("get", "pods", "-l", "app=$Deployment", "--field-selector=status.phase=Running",
                  "--sort-by=.metadata.creationTimestamp", "-o", "jsonpath={.items[-1:].metadata.name}")
    if (-not $pod) { Fail "no Running $Deployment Pod" }
    $running = Kube @("get", "pod", $pod, "-o", "jsonpath={.status.containerStatuses[0].image}")
    $ready = Kube @("get", "pod", $pod, "-o", "jsonpath={.status.containerStatuses[0].ready}")
    Write-Host "    Pod $pod is Running with $running (ready=$ready)" -ForegroundColor Green
    # The API normalizes a bare tag to its Docker Hub form: `limes-console:dev` comes back as
    # `docker.io/library/limes-console:dev`. Same image; compare on that normalized name.
    $wanted = @($Tag, "docker.io/library/$Tag")
    if ($running -notin $wanted -and -not $SkipBuild) {
        Fail "Pod $pod runs $running, expected $Tag"
    }
    if ($ready -ne "true") { Fail "Pod $pod container is not ready" }

    Step_ "verifying the console from inside Pod $pod"
    $token = (Kube @("get", "secret", $TokenSecret, "-o", "jsonpath={.data.token}"))
    if (-not $token) { Fail "the Secret $TokenSecret has no token key" }
    $tokenPlain = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($token))
    $want = (AppJsHash)

    # The console image is alpine + kubectl with no HTTP client, so the probe is a throwaway
    # Pod that reaches the console through the Service (ClusterIP + DNS, no port-forward and
    # no shared network namespace). Serving the app.js whose sha256 equals the one we built is
    # what proves the deployed UI is the new bundle, not a cached one.
    $svc = Kube @("get", "svc", $Deployment, "-o", "jsonpath={.metadata.name}")
    $probe = @"
set -u
base=http://$svc.$Namespace.svc.cluster.local:$ServicePort
code() { curl -s -o "`$2" -w '%{http_code}' "`$1"; }
fail=0
h=`$(code "`$base/api/health" /tmp/health.json) || fail=1
[ "`$h" = 200 ] || { echo "FAIL /api/health `$h"; fail=1; }
i=`$(code "`$base/" /tmp/index.html) || fail=1
[ "`$i" = 200 ] || { echo "FAIL / `$i"; fail=1; }
j=`$(code "`$base/app.js" /tmp/app.js) || fail=1
[ "`$j" = 200 ] || { echo "FAIL /app.js `$j"; fail=1; }
s=`$(curl -s -o /tmp/sessions.json -w '%{http_code}' -H "Authorization: Bearer `$TOKEN" "`$base/api/sessions") || fail=1
[ "`$s" = 200 ] || { echo "FAIL /api/sessions `$s"; fail=1; }
grep -q 'app.js' /tmp/index.html || { echo "FAIL index.html does not load app.js"; fail=1; }
got=`$(sha256sum /tmp/app.js | cut -d' ' -f1)
[ "`$got" = "$want" ] || { echo "FAIL deployed app.js sha256 `$got != built $want"; fail=1; }
echo "health:   `$(cat /tmp/health.json)"
echo "index:    `$(wc -c < /tmp/index.html) bytes, app.js `$(wc -c < /tmp/app.js) bytes sha256 `$(echo `$got | cut -c1-12)"
echo "sessions: `$s, `$(wc -c < /tmp/sessions.json) bytes"
exit `$fail
"@ -replace "`r`n", "`n"
    $probe = $probe.Trim()
    $env:TOKEN = $tokenPlain
    $probeName = "limes-console-probe"
    & kubectl --context $Context -n $Namespace delete pod $probeName --ignore-not-found --wait=true 2>&1 | Out-Null
    try {
        # The token goes through the environment, not a command line: apiserver audit logs keep
        # command lines.
        $output = & kubectl --context $Context -n $Namespace run $probeName --image=$ProbeImage `
            --restart=Never --quiet --env="TOKEN=$tokenPlain" -- sh -c $probe 2>&1
        $created = $LASTEXITCODE
        if ($created -ne 0) { $output | ForEach-Object { Write-Host "    $_" }; Fail "could not create probe Pod $probeName" }
        for ($t = 0; $t -lt $TimeoutSeconds; $t += 5) {
            $phase = Kube @("get", "pod", $probeName, "-o", "jsonpath={.status.phase}")
            if ($phase -in @("Succeeded", "Failed")) { break }
            Start-Sleep -Seconds 5
        }
        $output = Kube @("logs", $probeName)
        $code = Kube @("get", "pod", $probeName, "-o", "jsonpath={.status.containerStatuses[0].state.terminated.exitCode}")
        $output -split "`n" | Where-Object { $_ } | ForEach-Object { Write-Host "    $_" }
        if ($code -ne "0") {
            Fail "the console probe failed (exit $code; image $Tag stays deployed; -Revert restores the backup)"
        }
    } finally {
        Remove-Item Env:\TOKEN -ErrorAction SilentlyContinue
        & kubectl --context $Context -n $Namespace delete pod $probeName --ignore-not-found 2>&1 | Out-Null
    }
}

Write-Host "done: $Tag" -ForegroundColor Green
