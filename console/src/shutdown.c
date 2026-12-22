/*
 * Shutdown signal shim for the MoonBit console.
 *
 * The MoonBit async runtime's global cancellation signal handler did not deliver
 * SIGTERM reliably on Linux in the installed toolchain (a worker/sigwait thread
 * ended up with an empty signal mask, so SIGTERM killed the process with 143).
 * This tiny handler only records that a shutdown was requested; the MoonBit
 * watcher cancels the server task group and lets MoonBack drain connections.
 * SIGUSR1 for the host soft-stop lives in the session package, not here.
 */
#ifdef _WIN32
#include <windows.h>

static volatile LONG limes_shutdown_requested_flag = 0;

static BOOL WINAPI limes_console_ctrl_handler(DWORD ctrl_type) {
  if (ctrl_type == CTRL_C_EVENT || ctrl_type == CTRL_BREAK_EVENT ||
      ctrl_type == CTRL_CLOSE_EVENT || ctrl_type == CTRL_SHUTDOWN_EVENT) {
    InterlockedExchange(&limes_shutdown_requested_flag, 1);
    return TRUE;
  }
  return FALSE;
}

void limes_console_install_shutdown_signals(void) {
  SetConsoleCtrlHandler(limes_console_ctrl_handler, TRUE);
}

int limes_console_process_id(void) {
  return (int)GetCurrentProcessId();
}

int limes_console_shutdown_requested(void) {
  return InterlockedCompareExchange(&limes_shutdown_requested_flag, 0, 0) != 0;
}
#else
#include <signal.h>
#include <unistd.h>

static volatile sig_atomic_t limes_shutdown_requested_flag = 0;

static void limes_console_signal_handler(int signal_number) {
  (void)signal_number;
  limes_shutdown_requested_flag = 1;
}

void limes_console_install_shutdown_signals(void) {
  struct sigaction action;
  action.sa_handler = limes_console_signal_handler;
  sigemptyset(&action.sa_mask);
  action.sa_flags = 0;
  sigaction(SIGINT, &action, 0);
  sigaction(SIGTERM, &action, 0);
  /* A closed stdout/pipe must not kill the control plane while it is draining. */
  signal(SIGPIPE, SIG_IGN);
}

int limes_console_shutdown_requested(void) {
  return limes_shutdown_requested_flag != 0;
}

int limes_console_process_id(void) {
  return (int)getpid();
}
#endif
