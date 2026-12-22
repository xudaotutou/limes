import test from "node:test";
import assert from "node:assert/strict";
import {
  assertSafeDirectory,
  assertSeparateDirectories,
  daemonPathForWslPath,
  isPathInside,
  isUnsafeRoot,
  normalizePosixPath,
  parseWslUnc,
  windowsDriveToWslFallback,
} from "../lib/paths.mjs";

const roots = "/mnt/wsl/kiri/roots/Ubuntu-20.04";

test("Windows drive paths map to /mnt/<letter>", () => {
  assert.equal(windowsDriveToWslFallback("E:\\work\\limes\\build\\state"), "/mnt/e/work/limes/build/state");
  assert.equal(windowsDriveToWslFallback("C:\\"), "/mnt/c");
  assert.equal(windowsDriveToWslFallback("d:/a/b"), "/mnt/d/a/b");
});

test("WSL UNC paths carry a distro and a distro-internal path", () => {
  assert.deepEqual(parseWslUnc("\\\\wsl.localhost\\Ubuntu-20.04\\home\\you\\.limes"), {
    distro: "Ubuntu-20.04",
    wslPath: "/home/you/.limes",
  });
  assert.deepEqual(parseWslUnc("\\\\wsl$\\Ubuntu-20.04\\home\\you"), {
    distro: "Ubuntu-20.04",
    wslPath: "/home/you",
  });
  assert.equal(parseWslUnc("C:\\Users\\x"), null);
  assert.equal(parseWslUnc("/home/you"), null);
});

test("daemon-visible path for a WSL path uses the distro rootfs prefix", () => {
  assert.equal(
    daemonPathForWslPath("/home/you/.limes", roots),
    "/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes",
  );
  assert.equal(daemonPathForWslPath("/home/you/.limes/", roots), "/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes");
  // A Windows drive and an already host-visible path stay as they are.
  assert.equal(daemonPathForWslPath("/mnt/e/work/limes/build/state", roots), "/mnt/e/work/limes/build/state");
  assert.equal(
    daemonPathForWslPath("/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes", roots),
    "/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes",
  );
});

test("normalization and containment", () => {
  assert.equal(normalizePosixPath("/mnt/e/a/../b/"), "/mnt/e/b");
  assert.throws(() => normalizePosixPath("relative/path"), /absolute WSL path/);
  assert.equal(isPathInside("/mnt/e/state", "/mnt/e/state/sessions"), true);
  assert.equal(isPathInside("/mnt/e/state", "/mnt/e/state"), true);
  assert.equal(isPathInside("/mnt/e/state", "/mnt/e/state2"), false);
  assert.equal(isPathInside("/", "/mnt/e"), true);
});

test("filesystem roots and shared homes are refused as state/config", () => {
  for (const unsafe of ["/", "/mnt", "/mnt/e", "/home/you", roots, "/root", "/tmp", "/mnt/wsl/kiri/roots", "/mnt/c/Users/you", "/mnt/c/Users"]) {
    assert.equal(isUnsafeRoot(unsafe, roots), true, unsafe + " must be refused");
  }
  for (const safe of ["/mnt/e/work/limes/build/state", "/home/you/.limes", "/mnt/c/Users/you/.limes", "/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes"]) {
    assert.equal(isUnsafeRoot(safe, roots), false, safe + " must be allowed");
  }
  assert.throws(
    () => assertSafeDirectory({ label: "state directory", hostPath: "C:\\", daemonPath: "/mnt/c", rootsPrefix: roots }),
    /refusing to use the state directory/,
  );
  assert.doesNotThrow(() =>
    assertSafeDirectory({ label: "state directory", hostPath: "E:\\state", daemonPath: "/mnt/e/state", rootsPrefix: roots }),
  );
});

test("state and config must be separate, non-nested directories", () => {
  const base = {
    stateHost: "E:\\limes\\state",
    stateDaemon: "/mnt/e/limes/state",
    configHost: "E:\\limes\\config",
    configDaemon: "/mnt/e/limes/config",
  };
  assert.doesNotThrow(() => assertSeparateDirectories(base));
  assert.throws(
    () => assertSeparateDirectories({ ...base, configDaemon: "/mnt/e/limes/state" }),
    /same directory/,
  );
  assert.throws(
    () => assertSeparateDirectories({ ...base, configDaemon: "/mnt/e/limes/state/config" }),
    /inside the state directory/,
  );
  assert.throws(
    () => assertSeparateDirectories({ ...base, stateDaemon: "/mnt/e/limes/config/state" }),
    /inside the config directory/,
  );
  // Sibling prefixes that only share a string must not count as nesting.
  assert.doesNotThrow(() =>
    assertSeparateDirectories({ ...base, stateDaemon: "/mnt/e/limes/state", configDaemon: "/mnt/e/limes/state-config" }),
  );
});

test("config/secrets maps into the daemon-visible config directory", () => {
  // The launcher derives the secret-store bind as <config daemon path>/secrets; the map
  // keeps the config root and its nested secrets directory on the same daemon filesystem.
  const configDaemon = daemonPathForWslPath("/home/you/.config/limes", roots);
  assert.equal(configDaemon + "/secrets", "/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.config/limes/secrets");
  assert.equal(
    daemonPathForWslPath("/mnt/e/limes-config", roots) + "/secrets",
    "/mnt/e/limes-config/secrets",
  );
});
