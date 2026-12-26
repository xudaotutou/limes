# Give the console and its session Pods one shared, persistent place to keep session records.
#
#   pwsh scripts/kiri-session-storage.ps1           # create the host dirs, apply, wait
#   pwsh scripts/kiri-session-storage.ps1 -Check    # only report the current state
#   pwsh scripts/kiri-session-storage.ps1 -Remove   # delete the overlay objects (keeps the data)
#
# Why a script and not just `kubectl apply`
#   hostPath volumes are NOT chowned by `fsGroup` the way a local-path claim is: the kubelet
#   mounts them as they are on the node. Both writers run as uid 1000 (the console Deployment
#   and every session Pod), so the three host directories must already be writable by 1000
#   before the first mount, or the console starts but every session fails to write its record,
#   the ledger is not collected, and the human inbox cannot be written.
#   The directory also lives on the k3s node, which is a kiri container on this machine, so
#   creating it means going through `kiri exec`.
#
# See deploy/console-k3s-single-node.yaml for the design and its single-node boundary.
[CmdletBinding()]
param(
    [string]$Context = "kiri",
    [string]$KiriContext = "kiri-k8s",
    [string]$Namespace = "limes",
    [string]$Overlay = "deploy/console-k3s-single-node.yaml",
    # The console's half: a strategic-merge patch, applied with `kubectl patch`.
    [string]$ConsolePatch = "deploy/console-k3s-console-patch.yaml",
    # The three host directories, as the PVs name them.
    [string[]]$HostDirs = @(
        "/var/lib/limes/session-records",
        "/var/lib/limes/usage-ledger",
        "/var/lib/limes/human-channels"
    ),
    # Every writer runs as this uid (deploy/console.yaml: runAsUser 1000).
    [string]$Owner = "1000",
    [int]$TimeoutSeconds = 300,
    [switch]$Check,
    [switch]$Remove
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
$Root = Split-Path -Parent $PSScriptRoot

function Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Info([string]$Message) { Write-Host "    $Message" }
function Fail([string]$Message) { Write-Host "FAILED: $Message" -ForegroundColor Red; exit 1 }

foreach ($tool in @("kubectl", "kiri")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "$tool is not on PATH" }
}
$OverlayPath = Join-Path $Root $Overlay
if (-not (Test-Path $OverlayPath)) { Fail "missing $OverlayPath" }
$PatchPath = Join-Path $Root $ConsolePatch
if (-not (Test-Path $PatchPath)) { Fail "missing $PatchPath" }
if ($HostDirs.Count -lt 3) {
    Fail "HostDirs must name the three host directories (session records, usage ledger, human channels)"
}

# ---- -Remove: drop the overlay objects, leave the data on the node ----------------------
if ($Remove) {
    Step "removing the overlay objects (the host directories and their data are kept)"
    & kubectl --context $Context -n $Namespace delete -f $OverlayPath --ignore-not-found
    if ($LASTEXITCODE -ne 0) { Fail "kubectl delete failed" }
    & kubectl --context $Context delete pv limes-session-records limes-usage-ledger limes-human-channels --ignore-not-found
    Write-Host "kept: $($HostDirs -join ', ') on $KiriContext" -ForegroundColor Yellow
    Write-Host "restore the console with: pwsh scripts/kiri-deploy-console.ps1" -ForegroundColor Yellow
    exit 0
}

# ---- 1. One node only ------------------------------------------------------------------
# hostPath pins the data to a single node: a session Pod elsewhere would see an empty
# directory and the console would lose the record again. Refuse rather than half-work.
Step "checking the cluster is single-node"
$nodes = @(& kubectl --context $Context get nodes --no-headers 2>&1 | Where-Object { $_ -match '\S' })
if ($nodes.Count -ne 1) {
    Fail "this overlay is for a single-node cluster; found $($nodes.Count) nodes:`n$($nodes -join "`n")"
}
Info ($nodes[0].Trim())

# ---- 2. The host directories ----------------------------------------------------------
# `install -d` is idempotent and sets owner/mode even when the directory already exists, which
# plain `mkdir -p` does not. 0777 because the console's read side and every session Pod's
# write side share one directory and the mode is what actually grants access (hostPath
# ignores fsGroup).
Step "preparing the host directories on $KiriContext"
foreach ($dir in $HostDirs) {
    if (-not $Check) {
        & kiri exec $KiriContext install -d -o $Owner -g $Owner -m 0777 $dir
        if ($LASTEXITCODE -ne 0) { Fail "could not create $dir on $KiriContext" }
    }
    # Numeric ids: the node's busybox `stat` cannot resolve names, and the ids are what matter.
    $listing = ((& kiri exec $KiriContext stat -c "%u:%g %a %n" $dir 2>&1) -join "`n").Trim()
    if ($LASTEXITCODE -ne 0) { Fail "$dir is missing on $KiriContext (run without -Check)" }
    Info $listing
    if ($listing -notmatch "^${Owner}:${Owner}\s+(\d*[0-7]?[2357])\s") {
        Fail "$dir is not owned by $Owner with an other-writable mode (got: $listing)"
    }
}

# ---- 3. The claims and the overlay ----------------------------------------------------
# Read-only mode stops after the report; nothing below changes the cluster.
if ($Check) {
    Step "current claims"
    & kubectl --context $Context -n $Namespace get pvc `
        limes-session-records limes-usage-ledger limes-human-channels 2>&1 |
        ForEach-Object { Write-Host "    $_" }
    Step "current launcher variables"
    $envLines = @(& kubectl --context $Context -n $Namespace get deploy limes-console `
            -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' 2>&1)
    foreach ($name in @("LIMES_LAUNCHER_STATE_PVC", "LIMES_LAUNCHER_AUDIT_PVC", "LIMES_LAUNCHER_HUMAN_PVC")) {
        $line = $envLines | Where-Object { $_ -match "^$([regex]::Escape($name))=" } | Select-Object -First 1
        if ($line) { Write-Host "    $line" } else { Write-Host "    $name is not set" }
    }
    exit 0
}

Step "applying $Overlay"
& kubectl --context $Context apply -f $OverlayPath
if ($LASTEXITCODE -ne 0) { Fail "kubectl apply -f $Overlay failed" }

# The claims must be Bound before the console restarts, otherwise the Pod sticks in
# ContainerCreating and the rollout never finishes.
Step "waiting for the claims to bind (timeout ${TimeoutSeconds}s)"
foreach ($claim in @("limes-session-records", "limes-usage-ledger", "limes-human-channels")) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $phase = (& kubectl --context $Context -n $Namespace get pvc $claim -o jsonpath='{.status.phase}' 2>&1)
        if ($phase -eq "Bound") { Info "$claim Bound"; break }
        if ((Get-Date) -gt $deadline) {
            & kubectl --context $Context -n $Namespace describe pvc $claim 2>&1 | ForEach-Object { Write-Host "    $_" }
            Fail "$claim did not bind within ${TimeoutSeconds}s (phase '$phase')"
        }
        Start-Sleep -Seconds 2
    }
}

Step "pointing deploy/limes-console at the shared claims"
& kubectl --context $Context -n $Namespace patch deploy limes-console --type strategic --patch-file $PatchPath
if ($LASTEXITCODE -ne 0) { Fail "kubectl patch deploy/limes-console failed" }

Step "waiting for the console rollout (timeout ${TimeoutSeconds}s)"
& kubectl --context $Context -n $Namespace rollout status deploy/limes-console --timeout="$($TimeoutSeconds)s"
if ($LASTEXITCODE -ne 0) { Fail "the console rollout did not finish" }

# ---- 4. Prove both sides see the same directory ---------------------------------------
# The console must list exactly what the session Pod wrote. A file placed on the node appears
# in the console's /state/sessions, which is the whole contract; nothing is created here that
# a session would not create itself, and it is removed again.
Step "proving the console sees the shared directory"
# The probe must exercise the *real* path a session record takes: a session Pod mounts the
# claim at its /state, so it writes <claim>/sessions/<id>. The console must therefore list that
# exact id at /state/sessions. Writing a file at the claim root would pass even when the mount
# lands one level too high -- which is the bug this check exists to catch.
$consoleDir = "/state/sessions"
$probe = "limes-share-probe-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))"
$claimDir = "$($HostDirs[0])/sessions"
& kiri exec $KiriContext sh -c "mkdir -p '$claimDir/$probe' && chown -R '${Owner}:${Owner}' '$claimDir/$probe'"
if ($LASTEXITCODE -ne 0) { Fail "could not write a probe record on the node" }
try {
    $seen = (& kubectl --context $Context -n $Namespace exec deploy/limes-console -- ls $consoleDir 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) { Fail "cannot list ${consoleDir} in the console:`n$seen" }
    if ($seen -notmatch [regex]::Escape($probe)) {
        Fail ("the console does not see ${consoleDir}; a record at the node's $claimDir is not " +
              "visible. It lists:`n$seen")
    }
    # The path the API actually joins: $LIMES_HOME/sessions/<id> must be the record directory.
    & kubectl --context $Context -n $Namespace exec deploy/limes-console -- test -d "$consoleDir/$probe" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "$consoleDir/$probe is not a directory in the console" }
    Info "console's $consoleDir/$probe resolves to the node's $claimDir/$probe"
} finally {
    & kiri exec $KiriContext rm -rf "$claimDir/$probe" 2>&1 | Out-Null
}

# The human channel is the claim root: the console writes <home>/human/<session>/inbox.jsonl
# and each session Pod reads the same claim at /human with subPath: <session>. Prove the
# console's /state/human is the node's /var/lib/limes/human-channels and is writable by uid 1000.
$humanConsoleDir = "/state/human"
$humanProbe = "limes-human-probe-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))"
$humanClaimRoot = $HostDirs[2]
& kiri exec $KiriContext sh -c "mkdir -p '$humanClaimRoot/$humanProbe' && chown -R '${Owner}:${Owner}' '$humanClaimRoot/$humanProbe'"
if ($LASTEXITCODE -ne 0) { Fail "could not create a human channel probe directory on the node" }
try {
    $seen = (& kubectl --context $Context -n $Namespace exec deploy/limes-console -- ls $humanConsoleDir 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) { Fail "cannot list ${humanConsoleDir} in the console:`n$seen" }
    if ($seen -notmatch [regex]::Escape($humanProbe)) {
        Fail ("the console does not see ${humanConsoleDir}; a directory at the node's " +
              "$humanClaimRoot is not visible. It lists:`n$seen")
    }
    & kubectl --context $Context -n $Namespace exec deploy/limes-console -- test -d "$humanConsoleDir/$humanProbe" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "$humanConsoleDir/$humanProbe is not a directory in the console" }
    Info "console's $humanConsoleDir/$humanProbe resolves to the node's $humanClaimRoot/$humanProbe"
} finally {
    & kiri exec $KiriContext rm -rf "$humanClaimRoot/$humanProbe" 2>&1 | Out-Null
}

# Both writers must be able to *create* a session directory here, not merely read: the console
# writes launches.jsonl and the session Pod creates the record. Run as uid 1000 from inside the
# console, which is the stricter of the two.
& kubectl --context $Context -n $Namespace exec deploy/limes-console -- sh -c "mkdir -p $consoleDir/.write-probe && rmdir $consoleDir/.write-probe" 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "uid 1000 cannot create a directory under ${consoleDir}" }
Info "uid 1000 can create session directories under $consoleDir"

& kubectl --context $Context -n $Namespace exec deploy/limes-console -- sh -c "mkdir -p $humanConsoleDir/.write-probe && rmdir $humanConsoleDir/.write-probe" 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "uid 1000 cannot create a human channel directory under ${humanConsoleDir}" }
Info "uid 1000 can create human channel session directories under $humanConsoleDir"

Write-Host "session records, usage ledger and human channels are shared and persistent (single-node)" -ForegroundColor Green
