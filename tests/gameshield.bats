#!/usr/bin/env bats
# SPDX-License-Identifier: GPL-3.0-only

# shellcheck source=tests/helpers.bash
source "$BATS_TEST_DIRNAME/helpers.bash"

setup() {
    setup_fixture
}

@test "Intel hybrid wins and selects the online Atom CPUs" {
    printf '0-22\n' > "$TEST_CPU/online"
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: Intel hybrid'* ]]
    [[ $output == *'Background CPUs: 16-22'* ]]
    [[ $output == *'Starting CPU quota per unit: 700%'* ]]
}

@test "uniform CPUs keep SMT siblings together and reserve two physical cores" {
    set_topology 16 8
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: uniform cores'* ]]
    [[ $output == *'Background CPUs: 6-7,14-15'* ]]
}

@test "uniform CPUs leave at most eight physical cores for the game" {
    set_topology 24 12
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'Background CPUs: 8-11,20-23'* ]]
}

@test "four physical cores use quota only" {
    set_topology 8 4
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'Background CPUs: none'* ]]
    [[ $output == *'AllowedCPUs: quota only'* ]]
    [[ $output == *'Starting CPU quota per unit: 400%'* ]]
}

@test "a single physical core with SMT uses a one-CPU quota" {
    set_topology 2 1
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'Background CPUs: none'* ]]
    [[ $output == *'Starting CPU quota per unit: 100%'* ]]
}

@test "ARM capacity selects the lowest tier" {
    set_topology 6 6
    set_metric cpu_capacity 256 512 256 1024 512 1024
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: ARM big.LITTLE'* ]]
    [[ $output == *'Background CPUs: 0,2'* ]]
}

@test "AMD X3D selects the CPUs with smaller L3" {
    set_topology 6 6
    printf 'vendor_id : AuthenticAMD\n' > "$GAMESHIELD_PROC/cpuinfo"
    set_metric cache/index3/size 96M 98304K 96M 32768K 32M 32M
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: AMD X3D'* ]]
    [[ $output == *'Background CPUs: 3-5'* ]]
}

@test "mixed Zen 5 and 5c selects the lower maximum frequency group" {
    set_topology 6 6
    printf 'vendor_id : AuthenticAMD\n' > "$GAMESHIELD_PROC/cpuinfo"
    set_metric cpufreq/cpuinfo_max_freq 5000000 5000000 5000000 3700000 3700000 3700000
    run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: mixed Zen 5/5c'* ]]
    [[ $output == *'Background CPUs: 3-5'* ]]
}

@test "a CPU override removes offline CPUs and includes online SMT siblings" {
    set_topology 16 8
    GAMESHIELD_BACKGROUND_CPUS=2,5,20 run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 0 ]
    [[ $output == *'CPU split: configuration override'* ]]
    [[ $output == *'Background CPUs: 2,5,10,13'* ]]
}

@test "a nested Steam game activates shields and limits escaped application units" {
    app 'app-group.slice/app-steam-app123.scope'
    app 'app-group.slice/app-browser\x2dprofile.scope'
    app 'editor.service'
    load_daemon
    tick
    grep -Fx 'app-browser\x2dprofile.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    grep -Fx 'editor.service CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    [ "$(grep -Fc 'app-steam-app123.scope' "$TEST_SYSTEMCTL_LOG")" -eq 0 ]
    [ -s "$state_file" ]
    remove_unit app-steam-app123.scope
    tick
    grep -Fx 'editor.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ ! -e "$state_file" ]
}

@test "only nonzero Steam environment IDs trigger shielding" {
    app browser.scope
    app launcher.service
    fixture_process 123 launcher "$TEST_APP/launcher.service" SteamAppId=000 Other=SteamAppId=3
    load_daemon
    tick
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
    fixture_process 123 launcher "$TEST_APP/launcher.service" SteamAppId=42
    tick
    grep -Fx 'browser.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    [ "$(grep -Fc launcher.service "$TEST_SYSTEMCTL_LOG")" -eq 0 ]
    fixture_process 123 launcher "$TEST_APP/launcher.service" SteamGameId=12345
    tick
    [ "$active" -eq 1 ]
}

@test "a configured comm protects its unit and previously limited ancestors" {
    export GAMESHIELD_GAME_PROCESSES=' racing, platformer '
    app parent.service
    mkdir -p "$GAMESHIELD_CGROUP$TEST_APP/parent.service/game.scope/tasks"
    app background.service
    manual_game
    load_daemon
    tick
    grep -Fx 'parent.service CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    "$TEST_PROJECT/bin/gameshield" off
    fixture_process 123 racing "$TEST_APP/parent.service/game.scope/tasks"
    tick
    grep -Fx 'parent.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ "$(grep -Fc 'background.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG")" -eq 0 ]
    [ "$active" -eq 1 ]
}

@test "manual on and off apply and release the limits" {
    app browser.scope
    manual_game
    load_daemon
    tick
    grep -Fx 'browser.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    "$TEST_PROJECT/bin/gameshield" off
    tick
    grep -Fx 'browser.scope CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ ! -e "$runtime/manual" ]
}

@test "default and user regex exclusions leave matching units alone" {
    export GAMESHIELD_EXCLUDE='^notes[.]service$'
    local unit
    for unit in app-steam.scope xdg-desktop-portal.service portal.service pipewire.service \
        wireplumber.service pulseaudio.service app-com.obsproject.Studio.scope gamescope.service \
        plasma-plasmashell.service kwin_wayland.service org.gnome.Shell.service \
        org.gnome-shell.service mutter.service gameshield.service notes.service obsidian.scope; do
        app "$unit"
    done
    manual_game
    load_daemon
    tick
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    grep -Fx 'obsidian.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"

    GAMESHIELD_EXCLUDE='[' run "$TEST_PROJECT/bin/gameshield" status
    [ "$status" -eq 1 ]
    [[ $output == *'exclude must be a valid extended regular expression'* ]]
}

@test "daemon startup restores stale state and TERM releases active limits" {
    app browser.service
    app old.scope
    manual_game
    printf 'old.scope\t1\n' > "$XDG_RUNTIME_DIR/gameshield/limited"
    "$TEST_PROJECT/bin/gameshield" run > "$TEST_TMPDIR/daemon.log" 2>&1 &
    test_daemon_pid=$!
    wait_for_call 'browser.service CPUQuota=800% AllowedCPUs=16-23'
    [ "$(head -n 1 "$TEST_SYSTEMCTL_LOG")" = 'old.scope CPUQuota= AllowedCPUs=' ]
    run "$TEST_PROJECT/bin/gameshield" run
    [ "$status" -ne 0 ]
    [[ $output == *'another daemon is already running'* ]]
    kill -TERM "$test_daemon_pid"
    wait "$test_daemon_pid"
    test_daemon_pid=''
    grep -Fx 'browser.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ ! -e "$XDG_RUNTIME_DIR/gameshield/limited" ]
}

@test "a failed reset remains journaled and is retried" {
    app browser.service
    manual_game
    load_daemon
    tick
    "$TEST_PROJECT/bin/gameshield" off
    export TEST_FAIL_RESET=browser.service
    tick
    [ -s "$state_file" ]
    unset TEST_FAIL_RESET
    tick
    [ ! -e "$state_file" ]
    [ "$(grep -Fxc 'browser.service CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG")" -eq 2 ]
}

@test "vanished units are removed from the journal if systemd confirms they are gone" {
    load_daemon
    printf 'old.scope\t1\n' > "$state_file"
    load_state
    release_all
    [ ! -e "$state_file" ]
}

@test "without cpuset delegation only quota is applied and released" {
    set_topology 6 6
    set_metric cpu_capacity 256 256 256 1024 1024 1024
    printf 'cpu memory pids\n' > "$GAMESHIELD_CGROUP${TEST_APP%/*}/cgroup.controllers"
    app app-steam-app123.scope
    app browser.scope
    load_daemon
    run "$TEST_PROJECT/bin/gameshield" doctor
    [ "$status" -eq 0 ]
    [[ $output == *'Delegate=cpu cpuset io memory pids'* ]]
    tick
    grep -Fx 'browser.scope CPUQuota=300%' "$TEST_SYSTEMCTL_LOG"
    remove_unit app-steam-app123.scope
    tick
    grep -Fx 'browser.scope CPUQuota=' "$TEST_SYSTEMCTL_LOG"
    [ "$(grep -Fc AllowedCPUs "$TEST_SYSTEMCTL_LOG")" -eq 0 ]
}

@test "high game PSI lowers quota while hysteresis and three lows control recovery" {
    app app-steam-app123.scope
    app app-steam-app456.scope
    app browser.scope
    local pressure="$GAMESHIELD_CGROUP$TEST_APP/app-steam-app123.scope/cpu.pressure"
    local other="$GAMESHIELD_CGROUP$TEST_APP/app-steam-app456.scope/cpu.pressure"
    set_pressure "$pressure" 14.20
    set_pressure "$other" 1.00
    load_daemon
    tick
    pressure_tick
    [ "$quota" -eq 560 ]
    grep -Fx 'browser.scope CPUQuota=560%' "$TEST_SYSTEMCTL_LOG"
    set_pressure "$pressure" 2.99
    pressure_tick
    pressure_tick
    set_pressure "$pressure" 3.00
    pressure_tick
    set_pressure "$pressure" 2.99
    pressure_tick
    pressure_tick
    [ "$quota" -eq 560 ]
    pressure_tick
    [ "$quota" -eq 700 ]
    grep -Fx 'browser.scope CPUQuota=700%' "$TEST_SYSTEMCTL_LOG"
}

@test "missing game PSI stays fixed and doctor warns if PSI is unavailable" {
    app app-steam-app123.scope
    app browser.scope
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 45.00
    load_daemon
    tick
    pressure_tick
    [ "$quota" -eq 800 ]
    rm "$GAMESHIELD_PROC/pressure/cpu"
    run "$TEST_PROJECT/bin/gameshield" doctor
    [ "$status" -eq 0 ]
    [[ $output == *'WARN CPU pressure (PSI) is unavailable'* ]]
}

@test "fixed quota ignores pressure" {
    app browser.scope
    manual_game
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 20.00
    GAMESHIELD_CPU_QUOTA=250% load_daemon
    tick
    pressure_tick
    [ "$quota" -eq 250 ]
    grep -Fx 'browser.scope CPUQuota=250% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
}

@test "disabled adaptation ignores pressure" {
    app browser.scope
    manual_game
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 20.00
    GAMESHIELD_ADAPTIVE=no load_daemon
    tick
    pressure_tick
    [ "$quota" -eq 800 ]
}

@test "system-wide PSI respects the floor the ceiling and a ten percent minimum change" {
    export GAMESHIELD_QUOTA_MIN=500%
    app browser.scope
    manual_game
    load_daemon
    tick
    local pressure="$GAMESHIELD_PROC/pressure/cpu"
    set_pressure "$pressure" 15.00
    pressure_tick
    pressure_tick
    pressure_tick
    [ "$quota" -eq 500 ]
    set_pressure "$pressure" 0.01
    pressure_tick
    pressure_tick
    pressure_tick
    [ "$quota" -eq 625 ]
    pressure_tick
    pressure_tick
    pressure_tick
    [ "$quota" -eq 781 ]
    pressure_tick
    pressure_tick
    pressure_tick
    [ "$quota" -eq 781 ]
    quota=700
    pressure_tick
    pressure_tick
    pressure_tick
    [ "$quota" -eq 800 ]
    [ "$(grep -Fxc 'browser.scope CPUQuota=500%' "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    [ "$(grep -Fxc 'browser.scope CPUQuota=800%' "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
}

@test "missing cgroup v2 makes run and doctor fail" {
    rm "$GAMESHIELD_CGROUP/cgroup.controllers"
    run "$TEST_PROJECT/bin/gameshield" run
    [ "$status" -ne 0 ]
    [[ $output == *'cgroup v2 is required'* ]]
    run "$TEST_PROJECT/bin/gameshield" doctor
    [ "$status" -ne 0 ]
    [[ $output == *'FAIL cgroup v2 is unavailable'* ]]
}

@test "missing systemd makes run and doctor fail" {
    export TEST_NO_SYSTEMD=1 TEST_NO_MANAGER=1
    run "$TEST_PROJECT/bin/gameshield" run
    [ "$status" -ne 0 ]
    [[ $output == *'systemd is required'* ]]
    run "$TEST_PROJECT/bin/gameshield" doctor
    [ "$status" -ne 0 ]
    [[ $output == *'FAIL systemd is unavailable'* ]]
    [[ $output == *'FAIL systemd user manager is unreachable'* ]]
}

@test "configuration reads comments, never executes values and honors environment overrides" {
    local config_file="$XDG_CONFIG_HOME/gameshield/gameshield.conf"
    local marker="$TEST_TMPDIR/never-run"
    printf '%s\n' '  # comment' '' '  background_cpus = 4-7  ' 'cpu_quota = 200%' \
        'unknown_key=42' "game_processes=\$(touch '$marker')" >> "$config_file"
    run "$TEST_PROJECT/bin/gameshield" status
    [ ! -e "$marker" ]
    [ "$status" -eq 0 ]
    [[ $output == *"unknown key 'unknown_key'"* ]]
    [[ $output == *'Background CPUs: 4-7'* ]]
    [[ $output == *'Starting CPU quota per unit: 200%'* ]]
    GAMESHIELD_BACKGROUND_CPUS=2 GAMESHIELD_CPU_QUOTA=150% run "$TEST_PROJECT/bin/gameshield" status
    [ ! -e "$marker" ]
    [ "$status" -eq 0 ]
    [[ $output == *'Background CPUs: 2'* ]]
    [[ $output == *'Starting CPU quota per unit: 150%'* ]]
}
