// Path rules for the Windows host -> WSL -> Kiri daemon chain.
//
// There are three views of a directory:
//   * hostPath:    what the operator typed (C:\\... or /home/you/...)
//   * distroPath:  the path inside the chosen WSL distro (used for mkdir and checks)
//   * daemonPath:  what the Kiri daemon sees when it creates a bind mount.
//
// Kiri's daemon mounts every Windows drive at /mnt/<letter>, and exposes each WSL
// distro's rootfs at /mnt/wsl/kiri/roots/<distro>. A distro path such as
// /home/you/.limes therefore reaches the daemon as
// /mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes, never as /home/you/.limes.

import path from "node:path";
import { LauncherError, UsageError } from "./errors.mjs";

export function normalizePosixPath(value) {
  if (typeof value !== "string" || !value.startsWith("/")) {
    throw new UsageError(`expected an absolute WSL path, got ${JSON.stringify(value)}`);
  }
  let p = path.posix.normalize(value);
  if (p.length > 1) p = p.replace(/\/+$/, "");
  return p;
}

export function isWindowsDrivePath(value) {
  return /^[A-Za-z]:[\\/]/.test(value);
}

export function windowsDriveToWslFallback(value) {
  const match = /^([A-Za-z]):[\\/](.*)$/.exec(value);
  if (!match) throw new UsageError(`expected a Windows drive path, got ${JSON.stringify(value)}`);
  const rest = match[2].replaceAll("\\", "/").replace(/^\/+|\/+$/g, "");
  return "/mnt/" + match[1].toLowerCase() + (rest ? "/" + rest : "");
}

// \\wsl.localhost\<distro>\... and the older \\wsl$\<distro>\... spelling.
export function parseWslUnc(value) {
  const match = /^\\\\(?:wsl\.localhost|wsl\$)\\([^\\]+)(?:\\(.*))?$/i.exec(value);
  if (!match) return null;
  const rest = (match[2] ?? "").replaceAll("\\", "/");
  return { distro: match[1], wslPath: normalizePosixPath("/" + rest) };
}

// Map a path as seen inside the chosen WSL distro to the path Kiri's daemon sees.
export function daemonPathForWslPath(wslPath, rootsPrefix) {
  const p = normalizePosixPath(wslPath);
  if (/^\/mnt\/[A-Za-z](?:\/|$)/.test(p)) return p; // a Windows drive, shared by the daemon
  if (/^\/mnt\/wsl\/kiri\/roots\/[^/]+(?:\/|$)/.test(p)) return p; // already daemon-visible
  const roots = normalizePosixPath(rootsPrefix);
  if (p === "/") return roots;
  return normalizePosixPath(roots + p);
}

export function isPathInside(parent, child) {
  const p = normalizePosixPath(parent);
  const c = normalizePosixPath(child);
  if (c === p) return true;
  return c.startsWith(p === "/" ? "/" : p + "/");
}

// Directories that must never be bind-mounted as /state or /config: a whole
// filesystem, a drive root, a shared home, or a distro rootfs root.
export function isUnsafeRoot(p, rootsPrefix) {
  const norm = normalizePosixPath(p);
  const roots = normalizePosixPath(rootsPrefix);
  const exact = new Set([
    "/",
    "/mnt",
    "/mnt/wsl",
    "/mnt/wsl/kiri",
    "/mnt/wsl/kiri/roots",
    roots,
    "/home",
    "/root",
    "/tmp",
  ]);
  if (exact.has(norm)) return true;
  return (
    /^\/mnt\/[A-Za-z]$/.test(norm) ||
    /^\/home\/[^/]+$/.test(norm) ||
    /^\/mnt\/wsl\/kiri\/roots\/[^/]+$/.test(norm) ||
    /^\/mnt\/[A-Za-z]\/Users(?:\/[^/]+)?$/.test(norm)
  );
}

export function assertSafeDirectory({ label, hostPath, daemonPath, rootsPrefix }) {
  if (isUnsafeRoot(daemonPath, rootsPrefix)) {
    throw new LauncherError(
      `refusing to use the ${label} "${hostPath}": it maps to ${daemonPath}, which is a filesystem root, drive root, distro rootfs or shared home directory. Choose a dedicated directory (state: %USERPROFILE%\\.limes; config: %APPDATA%\\limes).`,
    );
  }
}

export function assertSeparateDirectories({ stateHost, stateDaemon, configHost, configDaemon }) {
  const state = normalizePosixPath(stateDaemon);
  const config = normalizePosixPath(configDaemon);
  if (state === config) {
    throw new LauncherError(
      `the state directory and the config directory are the same directory (${stateHost} -> ${state}). Keep provider.key outside LIMES_HOME: the state bind must never expose the key directory.`,
    );
  }
  if (isPathInside(state, config)) {
    throw new LauncherError(
      `the config directory ${configHost} is inside the state directory ${stateHost} (config -> ${config}, state -> ${state}). provider.key would be inside the console's /state mount and in the session state binds. Keep the key directory outside the state directory (defaults: %APPDATA%\\limes and %USERPROFILE%\\.limes).`,
    );
  }
  if (isPathInside(config, state)) {
    throw new LauncherError(
      `the state directory ${stateHost} is inside the config directory ${configHost}. /config is mounted read-only, so the console could not write /state. Use two separate directories.`,
    );
  }
}

export function providerKeyHostPath(hostPath) {
  if (isWindowsDrivePath(hostPath)) return path.win32.join(hostPath, "provider.key");
  if (/^\\\\/.test(hostPath)) return path.win32.join(hostPath, "provider.key");
  return path.posix.join(hostPath, "provider.key");
}
