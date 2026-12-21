#!/usr/bin/env bats
# SPDX-License-Identifier: GPL-3.0-only

# shellcheck source=tests/helpers.bash
source "$BATS_TEST_DIRNAME/helpers.bash"

setup() {
    setup_fixture
    shield=$TEST_PROJECT/bin/gameshield
}

@test "one CLI scan applies limits after journaling and releases them before exit" {
    app app-steam-app42.scope
    app browser.scope
    export TEST_REQUIRE_JOURNAL=1
    run "$shield" run --once
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$TEST_SYSTEMCTL_INVENTORY")" -eq 1 ]
    [ "$(sed -n '1p' "$TEST_SYSTEMCTL_LOG")" = 'browser.scope CPUQuota=800% AllowedCPUs=16-23' ]
    [ "$(sed -n '2p' "$TEST_SYSTEMCTL_LOG")" = 'browser.scope CPUQuota= AllowedCPUs=' ]
    [ ! -e "$XDG_RUNTIME_DIR/gameshield/limited" ]
}

@test "sourcing with an argument leaves the CLI dormant" {
    run bash -c 'source "$1" run --once' bash "$shield"
    [ "$status" -eq 0 ]
    [ ! -e "$XDG_RUNTIME_DIR/gameshield" ]
}

@test "SIGKILL leaves limits recoverable even with invalid replacement configuration" {
    app app-steam-app42.scope
    app browser.scope
    "$shield" run > "$TEST_TMPDIR/daemon.log" 2>&1 &
    test_daemon_pid=$!
    wait_for_call 'browser.scope CPUQuota=800% AllowedCPUs=16-23'
    wait_for test -s "$XDG_RUNTIME_DIR/gameshield/status"
    kill -KILL "$test_daemon_pid"
    wait "$test_daemon_pid" 2>/dev/null || :
    test_daemon_pid=''
    [ -s "$XDG_RUNTIME_DIR/gameshield/limited" ]
    run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output != *'Game active:'* ]]
    export GAMESHIELD_PSI_LOW=20
    run "$shield" run --once
    [ "$status" -eq 1 ]
    [[ $output == *'released browser.scope'*'psi_low must be'* ]]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/browser.scope/CPUQuotaPerSecUSec")" = infinity ]
    [ -z "$(<"$TEST_SYSTEMCTL_UNITS/browser.scope/AllowedCPUs")" ]
    [ ! -e "$XDG_RUNTIME_DIR/gameshield/limited" ]
}

@test "startup after SIGKILL clears matching limits for restarted and stopped services" {
    app app-steam-app42.scope
    app browser.service
    app editor.service
    app stopped.service
    app unknown.service
    "$shield" run > "$TEST_TMPDIR/daemon.log" 2>&1 &
    test_daemon_pid=$!
    wait_for test -s "$XDG_RUNTIME_DIR/gameshield/status"
    kill -KILL "$test_daemon_pid"
    wait "$test_daemon_pid" 2>/dev/null || :
    test_daemon_pid=''

    local group="$GAMESHIELD_CGROUP$TEST_APP/browser.service"
    rm -r -- "$group"
    mkdir -- "$group"
    printf '800000 100000\n' > "$group/cpu.max"
    printf '16-23\n' > "$group/cpuset.cpus"
    printf '16-23 \n' > "$TEST_SYSTEMCTL_UNITS/browser.service/AllowedCPUs"
    "$BATS_TEST_DIRNAME/bin/systemctl" --user set-property --runtime -- editor.service CPUQuota=50%
    printf 'invalid\n' > "$TEST_SYSTEMCTL_UNITS/unknown.service/AllowedCPUs"
    rm -r -- "$GAMESHIELD_CGROUP$TEST_APP/stopped.service"
    printf '\n' > "$TEST_SYSTEMCTL_UNITS/stopped.service/ControlGroup"
    printf 'inactive\n' > "$TEST_SYSTEMCTL_UNITS/stopped.service/ActiveState"
    : > "$TEST_SYSTEMCTL_LOG"
    GAMESHIELD_PSI_LOW=20 run "$shield" run --once
    [ "$status" -eq 1 ]
    [[ $output == *'ownership changed for editor.service'* ]]
    [[ $output == *'ownership changed for unknown.service'* ]]
    grep -Fx 'browser.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    grep -Fx 'stopped.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 2 ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/browser.service/CPUQuotaPerSecUSec")" = infinity ]
    [ -z "$(<"$TEST_SYSTEMCTL_UNITS/browser.service/AllowedCPUs")" ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/stopped.service/CPUQuotaPerSecUSec")" = infinity ]
    [ -z "$(<"$TEST_SYSTEMCTL_UNITS/stopped.service/AllowedCPUs")" ]
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/editor.service/cpu.max")" = '50000 100000' ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/editor.service/AllowedCPUs")" = 16-23 ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/unknown.service/AllowedCPUs")" = invalid ]
    [ ! -e "$XDG_RUNTIME_DIR/gameshield/limited" ]
}

@test "game exit clears matching limits after a background service restarts" {
    app app-steam-app42.scope
    app browser.service
    load_daemon
    tick
    grep -Fx 'browser.service CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"

    local group="$GAMESHIELD_CGROUP$TEST_APP/browser.service"
    [ "$(<"$state_file")" = $'browser.service\t1\t800 16-23 - - set' ]
    rm -r -- "$group"
    mkdir -- "$group"
    printf '800000 100000\n' > "$group/cpu.max"
    printf '16-23\n' > "$group/cpuset.cpus"
    remove_unit app-steam-app42.scope
    tick
    grep -Fx 'browser.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.service/cpu.max")" = 'max 100000' ]
    [ -z "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.service/cpuset.cpus")" ]
    [ ! -e "$state_file" ]
}

@test "a noncontiguous CPU mask allows quota adjustment and release" {
    app browser.scope
    manual_game
    export GAMESHIELD_BACKGROUND_CPUS=0-3,8-11
    load_daemon
    tick
    grep -Fx 'browser.scope CPUQuota=800% AllowedCPUs=0-3,8-11' "$TEST_SYSTEMCTL_LOG"

    printf '0-3  8-11 \n' > "$TEST_SYSTEMCTL_UNITS/browser.scope/AllowedCPUs"
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 20.00
    pressure_tick
    grep -Fx 'browser.scope CPUQuota=560%' "$TEST_SYSTEMCTL_LOG"
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.scope/cpuset.cpus")" = 0-3,8-11 ]
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.scope/cpu.max")" = '560000 100000' ]

    "$shield" off
    tick
    grep -Fx 'browser.scope CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.scope/cpu.max")" = 'max 100000' ]
    [ -z "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.scope/cpuset.cpus")" ]
    [ ! -e "$state_file" ]
}

@test "TERM makes three attempts and release recovers the surviving journal" {
    app app-steam-app42.scope
    app browser.scope
    TEST_FAIL_RESET=browser.scope "$shield" run > "$TEST_TMPDIR/daemon.log" 2>&1 &
    test_daemon_pid=$!
    wait_for_call 'browser.scope CPUQuota=800% AllowedCPUs=16-23'
    kill -TERM "$test_daemon_pid"
    local result=0
    wait "$test_daemon_pid" || result=$?
    test_daemon_pid=''
    [ "$result" -eq 1 ]
    [ "$(grep -Fxc 'browser.scope CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG")" -eq 3 ]
    [ -s "$XDG_RUNTIME_DIR/gameshield/limited" ]
    run "$shield" release
    [ "$status" -eq 0 ]
    [ ! -e "$XDG_RUNTIME_DIR/gameshield/limited" ]
}

@test "INT releases limits before exiting successfully" {
    app app-steam-app42.scope
    app browser.scope
    local watchdog_fifo="$TEST_TMPDIR/watchdog"
    mkfifo "$watchdog_fifo"
    # Bash starts background jobs with SIGINT ignored. Reset it for the daemon.
    env --default-signal=INT "$shield" run \
        > "$TEST_TMPDIR/daemon.log" 2>&1 3>&- &
    test_daemon_pid=$!
    (
        # Open the FIFO read/write so Bash can block without a writer or a sleep child.
        if ! read -r -t 60 _ && kill -0 "$test_daemon_pid" 2>/dev/null; then
            kill -KILL "$test_daemon_pid" 2>/dev/null || :
        fi
    ) <> "$watchdog_fifo" 3>&- &
    local watchdog_pid=$!
    local result=0
    wait_for_call 'browser.scope CPUQuota=800% AllowedCPUs=16-23' || result=$?
    if ((result == 0)); then
        kill -INT "$test_daemon_pid" || result=$?
    fi
    wait "$test_daemon_pid" || result=$?
    test_daemon_pid=''
    kill -TERM "$watchdog_pid" 2>/dev/null || :
    wait "$watchdog_pid" 2>/dev/null || :
    [ "$result" -eq 0 ]
    grep -Fx 'browser.scope CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ ! -e "$XDG_RUNTIME_DIR/gameshield/limited" ]
}

@test "the first tick publishes protected ancestors tracked units and game pressure" {
    app app-games.slice/app-steam-app42.scope
    app browser.scope
    set_pressure "$GAMESHIELD_CGROUP$TEST_APP/app-games.slice/app-steam-app42.scope/cpu.pressure" 14.20
    load_daemon
    claim_run_lock
    tick
    run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output == *'Current CPU quota per unit: 800%'*'Last CPU pressure: 14.20%'* ]]
    [[ $output == *$'Protected units:\n  app-games.slice\n  app-steam-app42.scope\n  app.slice\n'* ]]
    [[ $output == *$'Tracked units:\n  browser.scope' ]]

    sort() { return 0; }
    publish_status
    run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output == *$'\n  app-steam-app42.scope\n'* ]]
    [[ $output == *$'Tracked units:\n  browser.scope' ]]
}

@test "a new background scope is limited on the next tick when another unit exits during inventory" {
    export GAMESHIELD_INTERVAL=2
    app app-steam-app42.scope
    app browser.scope
    load_daemon
    tick
    app app-bgload902.scope
    app exiting.scope
    local group="$GAMESHIELD_CGROUP$TEST_APP/app-bgload902.scope"
    printf 'max 100000\n' > "$group/cpu.max"
    fixture_process 902 stress-ng "$TEST_APP/app-bgload902.scope"
    export TEST_EXIT_DURING_SCAN=exiting.scope
    tick
    [ "$(<"$group/cpu.max")" = '800000 100000' ]
    [ "$(<"$group/cpuset.cpus")" = 16-23 ]
    [[ ${tracked[app-bgload902.scope]} == 1 ]]
    run grep -F 'exiting.scope ' "$TEST_SYSTEMCTL_LOG"
    [ "$status" -eq 1 ]
}

@test "status shows the live source protected units and current pressure-adjusted quota" {
    # Keep the first reduced quota observable under sustained high pressure.
    # shellcheck disable=SC2030  # per-test environment, each @test is a subshell
    export GAMESHIELD_PSI_INTERVAL=1 GAMESHIELD_QUOTA_MIN=560%
    app app-steam-app42.scope
    app browser.scope
    set_pressure "$GAMESHIELD_CGROUP$TEST_APP/app-steam-app42.scope/cpu.pressure" 14.20
    "$shield" run > "$TEST_TMPDIR/daemon.log" 2>&1 &
    test_daemon_pid=$!
    wait_for_call 'browser.scope CPUQuota=560%'
    wait_for grep -Fxsq 'Current CPU quota per unit: 560%' "$XDG_RUNTIME_DIR/gameshield/status"
    run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output == *'Starting CPU quota per unit: 800%'* ]]
    [[ $output == *'Game active: yes'*'Game source: steam'* ]]
    [[ $output == *'Mode: CPU placement and quota'* ]]
    [[ $output == *'Current CPU quota per unit: 560%'*'Last CPU pressure: 14.20%'* ]]
    [[ $output == *'Protected units:'*$'  app-steam-app42.scope\n'* ]]
    run "$shield" release
    [ "$status" -ne 0 ]
    [[ $output == *'another daemon is already running'* ]]
}

@test "an effective app.slice mask changes placement and is refreshed during the game" {
    app app-steam-app42.scope
    app browser.scope
    printf '0-19\n' > "$GAMESHIELD_CGROUP$TEST_APP/cpuset.cpus.effective"
    load_daemon
    tick
    grep -Fx 'browser.scope CPUQuota=400% AllowedCPUs=16-19' "$TEST_SYSTEMCTL_LOG"
    printf '0-15\n' > "$GAMESHIELD_CGROUP$TEST_APP/cpuset.cpus.effective"
    tick > "$TEST_TMPDIR/tick.log" 2>&1
    grep -F 'the selected background group has no available CPUs' "$TEST_TMPDIR/tick.log"
    grep -Fx 'browser.scope CPUQuota=800%' "$TEST_SYSTEMCTL_LOG"
    printf '0-23\n' > "$GAMESHIELD_CGROUP$TEST_APP/cpuset.cpus.effective"
    printf '0-21\n' > "$TEST_CPU/online"
    tick
    grep -Fx 'browser.scope CPUQuota=600% AllowedCPUs=16-21' "$TEST_SYSTEMCTL_LOG"
}

@test "startup rejects an empty background override intersection" {
    printf '0-15\n' > "$GAMESHIELD_CGROUP$TEST_APP/cpuset.cpus.effective"
    GAMESHIELD_BACKGROUND_CPUS=16-23 run "$shield" run --once
    [ "$status" -eq 1 ]
    [[ $output == *'background_cpus contains no available CPUs'* ]]
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
}

@test "L3 and frequency differences do not activate AMD rules on other vendors" {
    set_topology 6 6
    printf 'vendor_id : GenuineIntel\n' > "$GAMESHIELD_PROC/cpuinfo"
    set_metric cache/index3/size 96M 96M 96M 32M 32M 32M
    set_metric cpufreq/cpuinfo_max_freq 5000000 5000000 5000000 3700000 3700000 3700000
    run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: uniform cores'*'Background CPUs: 4-5'* ]]
}

@test "four physical cores can be split by heterogeneous topology or by configuration" {
    set_topology 4 4
    set_metric cpu_capacity 256 256 256 1024
    run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: ARM big.LITTLE'*'Background CPUs: 0-2'* ]]
    GAMESHIELD_BACKGROUND_CPUS=3 run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: configuration override'*'Background CPUs: 3'* ]]
}

@test "offline little cores do not cause other cores to be selected in their place" {
    set_topology 8 8
    set_metric cpu_capacity 256 256 1024 1024 1024 1024 1024 1024
    app app-steam-app42.scope
    app browser.scope
    load_daemon
    tick
    grep -Fx 'browser.scope CPUQuota=200% AllowedCPUs=0-1' "$TEST_SYSTEMCTL_LOG"
    printf '2-7\n' > "$TEST_CPU/online"
    tick
    [ "$split_rule" = 'ARM big.LITTLE' ]
    [ -z "$session_mask" ]
    grep -Fx 'browser.scope CPUQuota=200%' "$TEST_SYSTEMCTL_LOG"
}

@test "comm length is checked in bytes" {
    export GAMESHIELD_GAME_PROCESSES='éééééééé'
    run "$shield" run --once
    [ "$status" -eq 0 ]
    [[ $output == *'exceeds 15 bytes'*'/proc/PID/comm'* ]]
}

@test "quota config accepts valid boundaries and rejects values above online capacity" {
    # shellcheck disable=SC2031  # per-test environment, each @test is a subshell
    export GAMESHIELD_CPU_QUOTA=2400% GAMESHIELD_QUOTA_MIN=1%
    run "$shield" status
    [ "$status" -eq 0 ]
    [[ $output == *'Starting CPU quota per unit: 2400%'* ]]
    export GAMESHIELD_CPU_QUOTA=2401%
    run "$shield" run --once
    [ "$status" -eq 1 ]
    [[ $output == *'cpu_quota must be an integer percentage from 1 to 2400'* ]]
    export GAMESHIELD_CPU_QUOTA=1 GAMESHIELD_QUOTA_MIN=0
    run "$shield" run --once
    [ "$status" -eq 1 ]
    [[ $output == *'quota_min must be an integer percentage from 1 to 2400'* ]]
    export GAMESHIELD_QUOTA_MIN=99999999%
    run "$shield" run --once
    [ "$status" -eq 1 ]
    [[ $output == *'quota_min must be an integer percentage from 1 to 2400'* ]]
}

@test "systemd 243 keeps the selected starting quota and never sends AllowedCPUs" {
    export TEST_SYSTEMD_VERSION=243
    app app-steam-app42.scope
    app browser.scope
    run "$shield" doctor
    [ "$status" -eq 0 ]
    [[ $output == *'AllowedCPUs requires systemd 244 or later'* ]]
    "$shield" run --once
    grep -Fx 'browser.scope CPUQuota=800%' "$TEST_SYSTEMCTL_LOG"
    grep -Fx 'browser.scope CPUQuota=' "$TEST_SYSTEMCTL_LOG"
    run grep -F AllowedCPUs "$TEST_SYSTEMCTL_LOG"
    [ "$status" -eq 1 ]
}

@test "an older user manager is detected even after the binary has been upgraded" {
    export TEST_MANAGER_VERSION=243
    app app-steam-app42.scope
    app browser.scope
    run "$shield" doctor
    [ "$status" -eq 0 ]
    [[ $output == *'AllowedCPUs requires systemd 244 or later'* ]]
    "$shield" run --once
    grep -Fx 'browser.scope CPUQuota=800%' "$TEST_SYSTEMCTL_LOG"
    run grep -F AllowedCPUs "$TEST_SYSTEMCTL_LOG"
    [ "$status" -eq 1 ]
}

@test "staged install binds to graphical session and supports spaced paths" {
    command -v make >/dev/null || skip "make is unavailable"
    local root="$TEST_TMPDIR/stage" unit
    make -C "$TEST_PROJECT" install "DESTDIR=$root" PREFIX=/usr 'BINDIR=/opt/Game Shield/bin' \
        "SYSCONFDIR=$TEST_TMPDIR/System Config"
    unit=$root/usr/lib/systemd/user/gameshield.service
    grep -Fx 'PartOf=graphical-session.target' "$unit"
    grep -Fx 'After=graphical-session.target' "$unit"
    grep -Fx 'WantedBy=graphical-session.target' "$unit"
    grep -Fx 'Type=simple' "$unit"
    grep -Fx 'Restart=on-failure' "$unit"
    grep -Fx 'ExecStart="/opt/Game Shield/bin/gameshield" run' "$unit"
    grep -Fx 'ExecStopPost="/opt/Game Shield/bin/gameshield" release' "$unit"
    local config_relative="$TEST_TMPDIR/System Config/xdg/gameshield/gameshield.conf"
    [ -f "$root$config_relative" ]
    mkdir -p "${config_relative%/*}"
    printf 'background_cpus=3-4\n' > "$config_relative"
    rm "$XDG_CONFIG_HOME/gameshield/gameshield.conf"
    run "$root/opt/Game Shield/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'configuration override'*'Background CPUs: 3-4'* ]]
}

@test "install and uninstall reject unsafe staging and installation paths" {
    local root="$TEST_TMPDIR/stage" setting target
    for target in install uninstall; do
        for setting in DESTDIR=stage PREFIX=usr BINDIR= MANDIR=/usr/../man \
            SYSTEMD_USER_DIR=/usr/lib/.. SYSCONFDIR=etc; do
            run make -C "$TEST_PROJECT" "$target" "DESTDIR=$root" "$setting"
            [ "$status" -ne 0 ]
            [[ $output == *"${setting%%=*} must be an absolute path without a .. component"* ]]
        done
    done
    [ ! -e "$root" ]
}

@test "staged install and uninstall preserve modified configuration and remove a shipped copy" {
    local root="$TEST_TMPDIR/stage" config_file
    local -a stage=("DESTDIR=$root" PREFIX=/usr SYSCONFDIR=/etc)
    config_file=$root/etc/xdg/gameshield/gameshield.conf
    make -C "$TEST_PROJECT" install "${stage[@]}"
    cmp "$TEST_PROJECT/data/gameshield.conf" "$config_file"
    make -C "$TEST_PROJECT" uninstall "${stage[@]}"
    [ ! -e "$config_file" ]

    make -C "$TEST_PROJECT" install "${stage[@]}"
    printf '\n' >> "$config_file"
    cp "$config_file" "$TEST_TMPDIR/modified.conf"
    run make -C "$TEST_PROJECT" install "${stage[@]}"
    [ "$status" -eq 0 ]
    [[ $output == *'Preserving existing configuration'* ]]
    cmp "$TEST_TMPDIR/modified.conf" "$config_file"
    run make -C "$TEST_PROJECT" uninstall "${stage[@]}"
    [ "$status" -eq 0 ]
    [[ $output == *'Preserving existing configuration'* ]]
    cmp "$TEST_TMPDIR/modified.conf" "$config_file"
    [ ! -e "$root/usr/bin/gameshield" ]
}

@test "runtime commands reject a symlink or a directory with group or other access" {
    local dir="$XDG_RUNTIME_DIR/gameshield" target="$TEST_TMPDIR/runtime-target"
    mkdir -m 700 "$target"
    ln -s "$target" "$dir"
    run "$shield" run --once
    [ "$status" -eq 1 ]
    [[ $output == *'unsafe runtime directory'* ]]
    [ ! -e "$target/lock" ]
    rm "$dir"

    local mode
    for mode in 710 704; do
        mkdir -m "$mode" "$dir"
        run "$shield" on --unit game.scope
        [ "$status" -eq 1 ]
        [[ $output == *'unsafe runtime directory'* ]]
        [ ! -e "$dir/manual.lock" ]
        rmdir "$dir"
    done
}

@test "runtime commands reject symlinked lock and state files including dangling links" {
    local dir="$XDG_RUNTIME_DIR/gameshield" victim="$TEST_TMPDIR/victim" file
    mkdir -m 700 "$dir"
    printf 'untouched\n' > "$victim"
    for file in limited manual lock manual.lock extra.lock; do
        ln -s "$victim" "$dir/$file"
        run "$shield" release
        [ "$status" -eq 1 ]
        [[ $output == *"unsafe runtime file $dir/$file"* ]]
        [ "$(<"$victim")" = untouched ]
        rm "$dir/$file"
    done
    ln -s "$TEST_TMPDIR/missing" "$dir/manual.lock"
    run "$shield" off
    [ "$status" -eq 1 ]
    [[ $output == *'unsafe runtime file'* ]]
    [ ! -e "$TEST_TMPDIR/missing" ]
}
