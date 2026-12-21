# Changelog

## Unreleased

- Verify CPU limit ownership before recovery, including after a service restarts, and reject unsafe runtime directories and files.
- Recover quotas below 4%, sample pressure from manually protected slices, and expire dead PID targets.
- Validate installation paths and preserve modified global configuration on install and uninstall.

## 0.1.0

- Detect Steam games and configured process names, with PID and unit targets for manual shielding.
- Select background CPUs from Linux CPU topology and adjust the background quota using CPU pressure.
- Preserve pre-existing application limits and retry cleanup after a crash or service stop.
- Provide a graphical-session service, live status, diagnostics, a single-scan command and staged installation.
