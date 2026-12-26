// Python-free, dependency-free C helpers for the session reader: the three things
// MoonBit's core/x packages do not expose on native Unix:
//   - liveness of the host pid (kill(pid, 0) + /proc/<pid>/cmdline, like crates/session);
//   - delivering SIGUSR1 for a soft stop;
//   - flock(2) on <session>/.lock to answer is_running.
// The limes_session_test_* helpers exist only for the package's whitebox tests: a
// held lock, and a dummy host process with argv[0] = "limes" that dies on SIGUSR1.
// They contain no policy; all decisions and messages live in the MoonBit code.

#include "moonbit.h"

#ifdef _WIN32
// Windows build of the console: the host process model (`limes run`), flock locks and
// SIGUSR1 soft stop are Unix-only. The reader still parses session directories, so the
// native hooks keep their symbols and report "not running"/unsupported; the Unix-only
// behavior is covered by tests gated on non-Windows.
#include <errno.h>
#include <string.h>

MOONBIT_FFI_EXPORT int32_t limes_session_host_is_live(int32_t pid) {
  (void)pid;
  return 0;
}

MOONBIT_FFI_EXPORT int32_t limes_session_send_sigusr1(int32_t pid) {
  (void)pid;
  return ENOSYS;
}

MOONBIT_FFI_EXPORT moonbit_bytes_t limes_session_strerror(int32_t err) {
  const char *msg = strerror((int)err);
  size_t len = strlen(msg);
  moonbit_bytes_t bytes = moonbit_make_bytes((int32_t)len, 0);
  memcpy(bytes, msg, len);
  return bytes;
}

MOONBIT_FFI_EXPORT int32_t limes_session_lock_is_held(moonbit_bytes_t path) {
  (void)path;
  return 0;
}

MOONBIT_FFI_EXPORT int32_t limes_session_test_hold_lock(moonbit_bytes_t path) {
  (void)path;
  return -ENOSYS;
}

MOONBIT_FFI_EXPORT void limes_session_test_release_lock(int32_t fd) {
  (void)fd;
}

MOONBIT_FFI_EXPORT int32_t limes_session_test_spawn_dummy_host(void) {
  return -ENOSYS;
}

MOONBIT_FFI_EXPORT int32_t limes_session_test_wait_ready(int32_t pid) {
  (void)pid;
  return -1;
}

MOONBIT_FFI_EXPORT int32_t limes_session_test_wait_for_signal(int32_t pid) {
  (void)pid;
  return -1;
}

MOONBIT_FFI_EXPORT int32_t limes_session_test_symlink(
  moonbit_bytes_t target,
  moonbit_bytes_t link
) {
  (void)target;
  (void)link;
  return -ENOSYS;
}

MOONBIT_FFI_EXPORT int32_t limes_session_test_spawn_plain_sleep(void) {
  return -ENOSYS;
}

MOONBIT_FFI_EXPORT int32_t limes_session_test_is_alive(int32_t pid) {
  (void)pid;
  return 0;
}

MOONBIT_FFI_EXPORT void limes_session_test_sleep_ms(int32_t ms) {
  (void)ms;
}

MOONBIT_FFI_EXPORT void limes_session_test_kill_and_reap(int32_t pid) {
  (void)pid;
}

#else

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/// Is `pid` alive and still the limes process that published it?
///
/// `kill(pid, 0)` alone is not enough: a crashed run leaves host.pid behind and the
/// kernel reuses pids. /proc/<pid>/cmdline is the cheapest proof and needs no privilege;
/// when procfs is absent, liveness is all that is available and that is what we report.
MOONBIT_FFI_EXPORT int32_t limes_session_host_is_live(int32_t pid) {
  if (pid <= 0) {
    return 0;
  }
  if (kill((pid_t)pid, 0) != 0) {
    return 0;
  }
  char path[64];
  snprintf(path, sizeof(path), "/proc/%d/cmdline", (int)pid);
  FILE *f = fopen(path, "rb");
  if (f == NULL) {
    return 1;
  }
  char buf[4096];
  size_t n = fread(buf, 1, sizeof(buf) - 1, f);
  fclose(f);
  buf[n] = '\0';
  // argv[0] ends at the first NUL. Rust does Path::new(argv0).file_name(), i.e. the
  // component after the last '/', then checks it contains "limes".
  size_t len = strlen(buf);
  while (len > 0 && buf[len - 1] == '/') {
    buf[--len] = '\0';
  }
  const char *slash = strrchr(buf, '/');
  const char *base = slash != NULL ? slash + 1 : buf;
  return strstr(base, "limes") != NULL ? 1 : 0;
}

/// Deliver SIGUSR1 to `pid`. Returns 0 on success, or the errno on failure.
MOONBIT_FFI_EXPORT int32_t limes_session_send_sigusr1(int32_t pid) {
  if (kill((pid_t)pid, SIGUSR1) != 0) {
    return errno;
  }
  return 0;
}

/// strerror(errno) as UTF-8 bytes, so the error message reads like Rust's.
MOONBIT_FFI_EXPORT moonbit_bytes_t limes_session_strerror(int32_t err) {
  const char *msg = strerror((int)err);
  size_t len = strlen(msg);
  moonbit_bytes_t bytes = moonbit_make_bytes((int32_t)len, 0);
  memcpy(bytes, msg, len);
  return bytes;
}

/// Is the session lock held by a live host?
///
/// A lock file is held for the length of a run, so asking the kernel about it is what
/// "live" means. LOCK_NB: success means nobody holds it (idle); failure means the host
/// is live. Closing the descriptor releases whatever we took. A missing or unopenable
/// file is "not running", exactly like the Rust reader.
MOONBIT_FFI_EXPORT int32_t limes_session_lock_is_held(moonbit_bytes_t path) {
  int fd = open((const char *)path, O_RDONLY);
  if (fd < 0) {
    return 0;
  }
  int rc = flock(fd, LOCK_EX | LOCK_NB);
  int held = rc != 0 ? 1 : 0;
  close(fd);
  return held;
}

// ---------------------------------------------------------------------------------------
// Test-only helpers. Reached through *_wbtest.mbt only.
// ---------------------------------------------------------------------------------------

/// Take an exclusive non-blocking flock on `path`; returns the fd, or -errno.
MOONBIT_FFI_EXPORT int32_t limes_session_test_hold_lock(moonbit_bytes_t path) {
  int fd = open((const char *)path, O_RDWR | O_CREAT, 0600);
  if (fd < 0) {
    return -errno;
  }
  if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
    int err = errno;
    close(fd);
    return -err;
  }
  return (int32_t)fd;
}

/// Release a lock taken by limes_session_test_hold_lock.
MOONBIT_FFI_EXPORT void limes_session_test_release_lock(int32_t fd) {
  if (fd >= 0) {
    flock(fd, LOCK_UN);
    close(fd);
  }
}

/// Spawn /bin/sleep 60 with argv[0] = "limes", so it looks like a limes host to the
/// /proc check and its default SIGUSR1 action terminates it. Returns the child pid or
/// -errno.
MOONBIT_FFI_EXPORT int32_t limes_session_test_spawn_dummy_host(void) {
  pid_t pid = fork();
  if (pid < 0) {
    return -errno;
  }
  if (pid == 0) {
    char *argv[] = { "limes", "60", NULL };
    execv("/bin/sleep", argv);
    _exit(127);
  }
  return (int32_t)pid;
}

/// Wait until `pid` is visible as a limes process (or has died). Returns 1 when ready,
/// 0 on timeout (the child is killed and reaped), -1 when it died before exec.
MOONBIT_FFI_EXPORT int32_t limes_session_test_wait_ready(int32_t pid) {
  for (int waited = 0; waited < 5000; waited += 5) {
    int status = 0;
    pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
    if (r == (pid_t)pid) {
      return -1;
    }
    if (r < 0) {
      return -1;
    }
    if (limes_session_host_is_live(pid)) {
      return 1;
    }
    usleep(5000);
  }
  kill((pid_t)pid, SIGKILL);
  waitpid((pid_t)pid, NULL, 0);
  return 0;
}

/// Wait up to 5s for `pid` to terminate. Returns 1 when it died from a signal, -1 when
/// it exited normally, 0 on timeout (the child is killed and reaped). On a signal
/// result the child has been reaped.
MOONBIT_FFI_EXPORT int32_t limes_session_test_wait_for_signal(int32_t pid) {
  for (int waited = 0; waited < 5000; waited += 20) {
    int status = 0;
    pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
    if (r == (pid_t)pid) {
      if (WIFSIGNALED(status)) {
        return 1;
      }
      return -1;
    }
    if (r < 0) {
      return -2;
    }
    usleep(20000);
  }
  kill((pid_t)pid, SIGKILL);
  waitpid((pid_t)pid, NULL, 0);
  return 0;
}

/// Test-only: symlink(target, link); returns 0 or -errno.
MOONBIT_FFI_EXPORT int32_t limes_session_test_symlink(
  moonbit_bytes_t target,
  moonbit_bytes_t link
) {
  if (symlink((const char *)target, (const char *)link) != 0) {
    return -errno;
  }
  return 0;
}

/// Test-only: spawn /bin/sleep 60 as itself (argv[0] = "/bin/sleep"): a live process
/// that is not a limes host, to prove the pid-reuse check refuses to signal it.
MOONBIT_FFI_EXPORT int32_t limes_session_test_spawn_plain_sleep(void) {
  pid_t pid = fork();
  if (pid < 0) {
    return -errno;
  }
  if (pid == 0) {
    char *argv[] = { "/bin/sleep", "60", NULL };
    execv("/bin/sleep", argv);
    _exit(127);
  }
  return (int32_t)pid;
}

/// Test-only: is \p pid still alive (not yet reaped)?
MOONBIT_FFI_EXPORT int32_t limes_session_test_is_alive(int32_t pid) {
  return kill((pid_t)pid, 0) == 0 ? 1 : 0;
}

/// Test-only: sleep milliseconds (so a freshly spawned helper can finish execve).
MOONBIT_FFI_EXPORT void limes_session_test_sleep_ms(int32_t ms) {
  if (ms > 0) {
    usleep((useconds_t)ms * 1000);
  }
}

/// Test-only: SIGKILL and reap a helper child.
MOONBIT_FFI_EXPORT void limes_session_test_kill_and_reap(int32_t pid) {
  if (pid > 0) {
    kill((pid_t)pid, SIGKILL);
    waitpid((pid_t)pid, NULL, 0);
  }
}

#endif