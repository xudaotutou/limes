// Errors carry a process exit code so the CLI can distinguish "not running" from
// "could not ask". They are thrown by helpers and printed once at the top level.

export class LauncherError extends Error {
  constructor(message, options = {}) {
    super(message);
    this.name = options.name ?? "LauncherError";
    this.exitCode = options.exitCode ?? 2;
    if (options.cause !== undefined) this.cause = options.cause;
  }
}

export class UsageError extends LauncherError {
  constructor(message) {
    super(message);
    this.name = "UsageError";
    this.exitCode = 2;
  }
}

export class DockerApiError extends LauncherError {
  constructor(action, status, bodyText) {
    let detail = String(bodyText ?? "").trim();
    try {
      const parsed = JSON.parse(detail);
      if (parsed && typeof parsed.message === "string") detail = parsed.message;
    } catch {
      // Not JSON (or an empty body): keep the raw text.
    }
    if (detail.length > 600) detail = detail.slice(0, 600) + "\u2026";
    super(`Docker API: ${action} failed with HTTP ${status}${detail ? ": " + detail : ""}`);
    this.name = "DockerApiError";
    this.status = status;
  }
}
