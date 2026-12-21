# gameshield

gameshield is a systemd user daemon that limits background CPU use while you play. It puts other applications in your user manager's `app.slice` on a set of background CPUs and applies a CPU quota to each application unit. On a hybrid CPU this leaves the faster CPUs available to the game.

The daemon detects Steam game scopes and processes with Steam game IDs. You can also list process names or name a game process or unit manually. It protects game cgroups, its own cgroup and their ancestors. Steam, portals, audio services, OBS, Gamescope, common desktop shells and compositors, accessibility services and D-Bus are excluded by default along with their cgroup ancestors.

When the game ends or the daemon stops, gameshield clears its limits from units whose CPU limits still match its recovery journal, including after a service restarts. It skips units that already have a CPU mask or quota for the duration of the game session. It records affected units under `$XDG_RUNTIME_DIR/gameshield/limited` before applying limits. After an abrupt stop, startup checks the journal before reading configuration.

## Requirements

- Linux with a systemd user manager, a unified cgroup v2 hierarchy and the CPU controller
- Bash 4.4 or later, coreutils, `flock` from util-linux, `grep` and `systemctl`
- systemd 244 or later and cpuset delegation for CPU placement
- Kernel pressure stall information (PSI) for adaptive quota

**Limitations: requires systemd and cgroup v2; does not work on non-systemd distributions (Alpine, Void, Gentoo with OpenRC, and others).** Applications outside the user manager's `app.slice` are outside the scope of shielding. CPU quota is per unit, so separate background applications can each consume up to that quota.

## Install

Run from the source directory:

```sh
sudo make install
systemctl --user daemon-reload
systemctl --user enable --now gameshield.service
```

The service starts and stops with the systemd user graphical session. The default prefix is `/usr/local`. Package builds can stage files with `make install PREFIX=/usr DESTDIR=/path/to/staging`. The Makefile also accepts `BINDIR`, `MANDIR`, `SYSTEMD_USER_DIR` and `SYSCONFDIR`.

To remove a source installation, stop and disable the service with `systemctl --user disable --now gameshield.service`, then run `sudo make uninstall` with the same install paths. Uninstall removes the global configuration file only if it still matches the shipped default.

## Usage

| Command | Purpose |
| --- | --- |
| `gameshield status` | Show the CPU selection and starting quota. During daemon operation, also show game detection, protected and tracked units, mode, current quota and last PSI sample. |
| `gameshield doctor` | Check systemd, controllers, CPU topology, `app.slice` and PSI. |
| `gameshield on --pid PID` | Protect the current unit of a game process owned by your user. The request expires when the process exits. |
| `gameshield on --unit UNIT` | Protect an active user service, scope or slice, its subtree and its ancestors. The request expires when the unit becomes inactive. |
| `gameshield off` | Clear the manual request. Automatic game detection still applies. |
| `gameshield run` | Run the daemon in the foreground. The user service normally runs this command. |
| `gameshield run --once` | Run one scan and release its limits before exiting. |
| `gameshield release` | Retry cleanup of recorded limits after the daemon has stopped. The service also runs this after stopping. |

GameMode runs custom hooks when GameMode starts and ends. Use a named scope so the start hook can identify the game. [GameMode example configuration](https://github.com/FeralInteractive/gamemode/blob/master/example/gamemode.ini)

Set the installed path and scope name in the `[custom]` section of `gamemode.ini`.

```ini
[custom]
start=/usr/local/bin/gameshield on --unit gameshield-game.scope
end=/usr/local/bin/gameshield off
```

Launch the game in that scope. Use one game at a time with this fixed scope name.

```sh
systemd-run --user --scope --slice=app.slice --unit=gameshield-game.scope gamemoderun ./my-game
```

View daemon messages with `journalctl --user -u gameshield.service`.

## CPU selection and quota

gameshield selects from online CPUs allowed by the effective mask of `app.slice` and keeps available SMT siblings together. In order, it looks for Intel Atom/Core CPU lists, differing ARM CPU capacities, AMD X3D L3 cache sizes and two maximum-frequency groups on mixed Zen 5/5c systems. The last two checks require an AMD processor. On uniform hardware with more than four available physical cores, the game keeps up to eight cores and the background gets at least two, starting with the highest-numbered cores. Uniform hardware with four or fewer available physical cores uses quota alone. An explicit `background_cpus` list takes precedence over topology rules and must include an available CPU at startup.

The starting quota is 100% per selected background logical CPU, including in quota-only operation. If the selected group is empty, shielding uses the available share from the uniform rule as a quota. With four or fewer available physical cores that share is two physical cores where possible while leaving one for the game, with a one-CPU minimum. Placement is reevaluated when online CPUs or the effective mask of `app.slice` changes.

Adaptive mode drops the current quota to 70% when the game's CPU pressure exceeds `psi_high`. It raises the quota to 125% after three consecutive readings below `psi_low`, with a minimum increase of one percentage point and a cap at the starting quota. The daemon skips changes under 10%. It uses the highest available reading from the detected games. Games in application units and manually shielded slices under `app.slice` use those units' PSI files. Games in session scopes or other cgroups use system-wide CPU pressure. If the applicable PSI files are unavailable, the current quota stays fixed. Every PSI adjustment uses a fresh game and application scan. An unresolved game cgroup defers new limits and quota adjustments until the next scan.

## Configuration

Set `key=value` in `/etc/xdg/gameshield/gameshield.conf`, then override it in `${XDG_CONFIG_HOME:-~/.config}/gameshield/gameshield.conf` or with `GAMESHIELD_<UPPERCASE_KEY>` environment variables. A build with a custom `SYSCONFDIR` reads the global file from that directory. Blank lines and lines starting with `#` are ignored. Values are read literally, so omit shell quotes. Restart the user service after changing its configuration.

| Key | Default | Meaning |
| --- | --- | --- |
| `interval` | `5` | Maximum seconds between game and application scans. |
| `background_cpus` | Automatic | CPU list such as `16-23` or `0-3,8-11`. |
| `cpu_quota` | Automatic | Fixed quota per unit, such as `400%`. A fixed quota disables adaptation. |
| `adaptive` | `yes` | Enable adaptive quota with `yes` or disable it with `no`. |
| `psi_interval` | `2` | Seconds between pressure samples. |
| `psi_high` | `10` | Reduce quota above this CPU pressure percentage. |
| `psi_low` | `3` | Raise quota after three consecutive samples below this percentage. |
| `quota_min` | `100%` | Lower bound for adaptive quota, capped at the starting quota. |
| `game_processes` | Empty | Comma-separated, exact Linux `comm` names. |
| `exclude` | Empty | Additional extended regular expression for unit names. |

The quota settings accept integer percentages from 1 through 100 times the online CPU count at startup. For `game_processes`, use the exact name displayed by `cat /proc/PID/comm`. Linux truncates that field to 15 bytes, and gameshield warns about longer entries at startup.

## Troubleshooting

Run `gameshield doctor` from your user session. When it reports that cpuset is unavailable, the daemon uses CPU quota alone. To delegate cpuset, create `/etc/systemd/system/user@.service.d/delegate.conf` as an administrator:

```ini
[Service]
Delegate=cpu cpuset io memory pids
```

Run `sudo systemctl daemon-reload` and reboot so the user manager starts with the new delegation. Then check `gameshield doctor` again. If pressure is unavailable, check kernel PSI support and whether the kernel needs the `psi=1` boot parameter.

## Development

Run `make check` with ShellCheck and bats-core installed. The tests use fixture trees and a `systemctl` stub.

gameshield is licensed under GPL-3.0-only. See [LICENSE](LICENSE).
