#!/usr/bin/env bats
# SPDX-License-Identifier: GPL-3.0-only

# shellcheck source=tests/helpers.bash
source "$BATS_TEST_DIRNAME/helpers.bash"

setup() {
    setup_fixture
    shield=$TEST_PROJECT/bin/gameshield
}

@test "manual mode requires a target and expires when its PID disappears" {
    run "$shield" on
    [ "$status" -eq 2 ]
    [[ $output == *'--pid PID|--unit UNIT'* ]]
    app game.scope
    app browser.scope
    fixture_process 123 game "$TEST_APP/game.scope"
    "$shield" on --pid 123
    load_daemon
    tick
    grep -Fx 'browser.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    run grep -F 'game.scope ' "$TEST_SYSTEMCTL_LOG"
    [ "$status" -eq 1 ]
    rm -r -- "$GAMESHIELD_PROC/123"
    tick
    [ ! -e "$runtime/manual" ]
    [ ! -e "$state_file" ]
}

@test "manual unit is resolved again and expires once inactive" {
    app game.scope
    app browser.scope
    "$shield" on --unit game.scope
    load_daemon
    tick
    run grep -F 'game.scope ' "$TEST_SYSTEMCTL_LOG"
    [ "$status" -eq 1 ]
    printf 'inactive\n' > "$TEST_SYSTEMCTL_UNITS/game.scope/ActiveState"
    tick
    [ ! -e "$runtime/manual" ]
    [ ! -e "$state_file" ]
}

@test "manual shielding of a slice protects its children" {
    app app-game.slice
    app app-game.slice/client.scope
    app browser.scope
    "$shield" on --unit app-game.slice
    load_daemon
    tick
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    grep -Fx 'browser.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    grep -Fx '  app-game.slice' "$status_file"
    grep -Fx '  client.scope' "$status_file"
}

@test "manual slice shielding samples its own pressure inside app.slice" {
    app app-game.slice
    app app-game.slice/client.scope
    app browser.scope
    local pressure="$GAMESHIELD_CGROUP$TEST_APP/app-game.slice/cpu.pressure"
    set_pressure "$pressure" 2.00
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 35.00
    "$shield" on --unit app-game.slice
    load_daemon
    tick
    grep -Fx 'Last CPU pressure: 2.00%' "$status_file"
    set_pressure "$pressure" 20.00
    pressure_tick
    grep -Fx 'Last CPU pressure: 20.00%' "$status_file"
    grep -Fx 'browser.scope CPUQuota=560%' "$TEST_SYSTEMCTL_LOG"
}

@test "a legacy manual flag expires without enabling shielding" {
    app browser.scope
    load_daemon
    : > "$runtime/manual"
    tick
    [ ! -e "$runtime/manual" ]
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
}

@test "manual PID does not transfer to a new process reusing the PID" {
    app browser.scope
    manual_game
    sed -i 's/1$/2/' "$GAMESHIELD_PROC/765/stat"
    load_daemon
    tick
    [ ! -e "$runtime/manual" ]
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
}

@test "manual PID targets reject and expire zombie and dead processes" {
    app browser.scope
    load_daemon
    local state
    for state in Z X; do
        manual_game
        tick
        [ -s "$state_file" ]
        sed -i "s/) S /) $state /" "$GAMESHIELD_PROC/765/stat"
        tick
        [ ! -e "$runtime/manual" ]
        [ ! -e "$state_file" ]
        run "$shield" on --pid 765
        [ "$status" -eq 1 ]
        [[ $output == *'live process'* ]]
        [ ! -e "$runtime/manual" ]
    done
}

@test "an unresolved matching PID blocks new limits and pressure adjustments" {
    app browser.scope
    fixture_process 123 game /session-test.scope
    rm "$GAMESHIELD_PROC/123/cgroup"
    GAMESHIELD_GAME_PROCESSES=game load_daemon
    tick
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
    fixture_process 123 game /session-test.scope
    tick
    app new.scope
    rm "$GAMESHIELD_PROC/123/cgroup"
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 25.00
    pressure_tick
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    [ "${applied[browser.scope]}" -eq 800 ]
    fixture_process 123 game /session-test.scope
    pressure_tick
    grep -Fx 'new.scope CPUQuota=560% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
}

@test "pressure writes never use the targets of a previous scan" {
    app app-steam-app42.scope
    app browser.scope
    app background.scope
    set_pressure "$GAMESHIELD_CGROUP$TEST_APP/app-steam-app42.scope/cpu.pressure" 20.00
    GAMESHIELD_GAME_PROCESSES=game load_daemon
    tick
    fixture_process 123 game "$TEST_APP/browser.scope"
    pressure_tick
    grep -Fx 'browser.scope CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    run grep -Fx 'browser.scope CPUQuota=560%' "$TEST_SYSTEMCTL_LOG"
    [ "$status" -eq 1 ]
    grep -Fx 'background.scope CPUQuota=560%' "$TEST_SYSTEMCTL_LOG"
}

@test "a failed inventory does not release or update existing targets" {
    app browser.scope
    manual_game
    load_daemon
    tick
    export TEST_FAIL_SHOW=1
    pressure_tick
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    [ -s "$state_file" ]
}

@test "desktop exclusions protect their ancestors and the daemon protects its own ancestors" {
    local unit
    app desktop.service
    app 'desktop.service/app-gnome-gnome\x2dshell-111.scope'
    app terminal.scope
    mkdir -p "$GAMESHIELD_CGROUP$TEST_APP/terminal.scope/daemon"
    printf '0::%s\n' "$TEST_APP/terminal.scope/daemon" > "$GAMESHIELD_PROC/self/cgroup"
    for unit in mutter plasmashell kwin sway hyprland wayfire river labwc weston xfce4-session \
        xfwm4 cinnamon mate-session budgie lxqt-session Xwayland xdg-desktop-portal-gtk at-spi2-registryd dbus-broker dbus; do
        app "$unit.service"
    done
    app browser.scope
    manual_game
    load_daemon
    tick
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    grep -Fx 'browser.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
}

@test "canonical Id disambiguates the same cgroup leaf in different subtrees" {
    app '__worker.service' _worker.service
    app 'first.slice/worker.scope' worker.scope
    app 'second.slice/worker.scope' other-worker.scope
    mkdir -p "$GAMESHIELD_CGROUP$TEST_APP/__worker.service/delegated.slice/worker.scope"
    manual_game
    load_daemon
    tick
    [ "$(wc -l < "$TEST_SYSTEMCTL_INVENTORY")" -eq 1 ]
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 3 ]
    grep -Fx '_worker.service CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    grep -Fx 'worker.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    grep -Fx 'other-worker.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
    run systemctl --user set-property --runtime -- __worker.service CPUQuota=50%
    [ "$status" -ne 0 ]
}

@test "another user's Steam environment and comm are ignored" {
    app browser.scope
    app game.scope
    fixture_process 123 game "$TEST_APP/game.scope" SteamAppId=42
    printf 'Uid:\t%d\t%d\t%d\t%d\n' "$((UID+1))" "$((UID+1))" "$((UID+1))" "$((UID+1))" > "$GAMESHIELD_PROC/123/status"
    GAMESHIELD_GAME_PROCESSES=game load_daemon
    tick
    [ "$active" -eq 0 ]
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
}

@test "a non-app game uses system pressure even if its session scope has pressure" {
    app game.scope
    app browser.scope
    fixture_process 123 game /session-test.scope
    set_pressure "$GAMESHIELD_CGROUP/session-test.scope/cpu.pressure" 1.00
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 22.00
    GAMESHIELD_GAME_PROCESSES=game load_daemon
    tick
    pressure_tick
    [ "$last_pressure" = 22.00 ]
    [ "$quota" -eq 560 ]
}

@test "a pre-limited unit stays skipped for the game session" {
    app pinned.scope
    app capped.scope
    app unknown.scope
    app browser.scope
    printf '0-3\n' > "$TEST_SYSTEMCTL_UNITS/pinned.scope/AllowedCPUs"
    printf '500ms\n' > "$TEST_SYSTEMCTL_UNITS/capped.scope/CPUQuotaPerSecUSec"
    printf 'invalid\n' > "$TEST_SYSTEMCTL_UNITS/unknown.scope/AllowedCPUs"
    manual_game
    load_daemon
    tick > "$TEST_TMPDIR/tick.log" 2>&1
    [ "$(<"$TEST_SYSTEMCTL_UNITS/pinned.scope/AllowedCPUs")" = 0-3 ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/capped.scope/CPUQuotaPerSecUSec")" = 500ms ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/unknown.scope/AllowedCPUs")" = invalid ]
    printf '\n' > "$TEST_SYSTEMCTL_UNITS/pinned.scope/AllowedCPUs"
    printf 'infinity\n' > "$TEST_SYSTEMCTL_UNITS/capped.scope/CPUQuotaPerSecUSec"
    printf '\n' > "$TEST_SYSTEMCTL_UNITS/unknown.scope/AllowedCPUs"
    tick >> "$TEST_TMPDIR/tick.log" 2>&1
    [ "$(grep -c 'because it already has CPU limits' "$TEST_TMPDIR/tick.log")" -eq 3 ]
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    "$shield" off
    tick
    manual_game
    tick
    grep -Fx 'capped.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
}

@test "external quota and mask changes relinquish ownership during adaptation" {
    app browser.scope
    app editor.scope
    manual_game
    load_daemon
    tick
    "$BATS_TEST_DIRNAME/bin/systemctl" --user set-property --runtime -- browser.scope CPUQuota=50%
    printf '0-3\n' > "$GAMESHIELD_CGROUP$TEST_APP/editor.scope/cpuset.cpus"
    : > "$TEST_SYSTEMCTL_LOG"
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 20.00
    pressure_tick
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.scope/cpu.max")" = '50000 100000' ]
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/editor.scope/cpuset.cpus")" = 0-3 ]
    [ "${#tracked[@]}" -eq 0 ]
    [ "${#applied[@]}" -eq 0 ]
    [ "${#applied_mask[@]}" -eq 0 ]
    [ "${#ownership[@]}" -eq 0 ]
    [ ! -e "$state_file" ]
    local status_text
    status_text=$(<"$status_file")
    [[ $status_text != *browser.scope* && $status_text != *editor.scope* ]]

    # Even if another tool restores the old values, gameshield has relinquished ownership.
    "$BATS_TEST_DIRNAME/bin/systemctl" --user set-property --runtime -- browser.scope CPUQuota=800%
    printf '16-23\n' > "$GAMESHIELD_CGROUP$TEST_APP/editor.scope/cpuset.cpus"
    : > "$TEST_SYSTEMCTL_LOG"
    tick
    "$shield" off
    tick
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.scope/cpu.max")" = '800000 100000' ]
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/editor.scope/cpuset.cpus")" = 16-23 ]
    [ ! -e "$state_file" ]
}

@test "a unit disappearing after inventory is forgotten when adjusting its quota" {
    app browser.scope
    manual_game
    load_daemon
    tick
    remove_unit browser.scope
    # shellcheck disable=SC2030  # per-test state, each @test is a subshell
    quota=560
    # Call directly rather than through run so the daemon state stays in this shell.
    if adjust_unit_quota browser.scope; then
        false
    fi
    [ "${#tracked[@]}" -eq 0 ]
    [ "${#applied[@]}" -eq 0 ]
    [ "${#applied_mask[@]}" -eq 0 ]
    [ "${#ownership[@]}" -eq 0 ]
    [ ! -e "$state_file" ]
}

@test "quota_percent parses systemd durations into integral percentages" {
    load_daemon
    local value expected
    while IFS='|' read -r value expected; do
        run quota_percent "$value"
        [ "$status" -eq 0 ]
        [ "$output" = "$expected" ]
    done <<'EOF'
10ms|1
500ms|50
1s|100
2.500000s|250
2.500s|250
1min|6000
1min 1.500000s|6150
infinity|0
EOF
    for value in 125us 0s abc; do
        run quota_percent "$value"
        [ "$status" -eq 1 ]
    done
}

@test "read_unit_limits normalizes systemd CPU masks and marks invalid masks unknown" {
    app browser.scope
    load_daemon
    local value expected manager_quota manager_mask path
    while IFS='|' read -r value expected; do
        printf '%s\n' "$value" > "$TEST_SYSTEMCTL_UNITS/browser.scope/AllowedCPUs"
        read_unit_limits browser.scope
        [ "$manager_mask" = "$expected" ]
        [ "$manager_quota" = infinity ]
        [ "$path" = "$TEST_APP/browser.scope" ]
    done <<'EOF'
0-1 3|0-1,3
0-3 |0-3
0  2|0,2
|none
invalid|unknown
EOF
}

@test "ownership verification leaves the caller's cgroup path intact" {
    app browser.service
    manual_game
    load_daemon
    tick
    local path="$TEST_APP/browser.service"
    printf '\n' > "$TEST_SYSTEMCTL_UNITS/browser.service/ControlGroup"
    verify_ownership browser.service
    [ "$path" = "$TEST_APP/browser.service" ]
}

@test "adaptive quota recovers from 1 percent in steps of at least one" {
    app browser.scope
    manual_game
    export GAMESHIELD_QUOTA_MIN=1%
    load_daemon
    local sample expected
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 20.00
    tick
    # shellcheck disable=SC2031  # per-test state, each @test is a subshell
    for ((sample=0; sample<24 && quota>1; sample++)); do
        pressure_tick
    done
    # shellcheck disable=SC2031  # per-test state, each @test is a subshell
    [ "$quota" -eq 1 ]
    set_pressure "$GAMESHIELD_PROC/pressure/cpu" 1.00
    # shellcheck disable=SC2031  # per-test state, each @test is a subshell
    for expected in 2 3 4; do
        pressure_tick
        pressure_tick
        pressure_tick
        [ "$quota" -eq "$expected" ]
        grep -Fx "browser.scope CPUQuota=$expected%" "$TEST_SYSTEMCTL_LOG"
    done
    run "$shield" release
    [ "$status" -eq 0 ]
    grep -Fx 'browser.scope CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    [ ! -e "$state_file" ]
}
@test "successful resets reconcile a stale state file even with no remaining tracked units" {
    app browser.scope
    manual_game
    load_daemon
    tick
    "$shield" off
    # The daemon calls this override when it removes the journal.
    # shellcheck disable=SC2317,SC2329
    rm() {
        [[ ${!#} != "$state_file" ]] || return 1
        command rm "$@"
    }
    tick
    [ "${#tracked[@]}" -eq 0 ]
    [ "$state_dirty" -eq 1 ]
    [ -s "$state_file" ]
    unset -f rm
    tick
    [ "$state_dirty" -eq 0 ]
    [ ! -e "$state_file" ]
    run "$shield" run --once
    [ "$status" -eq 0 ]
    [ "$(grep -Fxc 'browser.scope CPUQuota= AllowedCPUs=' "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
}

@test "a failed journal write prevents apply until the next successful tick" {
    app browser.scope
    manual_game
    load_daemon
    mkdir "$state_file"
    tick
    [ "$state_dirty" -eq 1 ]
    [ ! -s "$TEST_SYSTEMCTL_LOG" ]
    rmdir "$state_file"
    tick
    grep -Fx 'browser.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
}

@test "an ineffective cpuset falls back to quota while other units keep placement" {
    app browser.scope
    app editor.scope
    export TEST_INEFFECTIVE_MASK=browser.scope
    export GAMESHIELD_BACKGROUND_CPUS=0-3,8-11
    manual_game
    load_daemon
    tick
    grep -Fx 'browser.scope AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    grep -Fx 'editor.scope CPUQuota=800% AllowedCPUs=0-3,8-11' "$TEST_SYSTEMCTL_LOG"
    [ "${tracked[browser.scope]}" -eq 0 ]
    [ "$(<"$GAMESHIELD_CGROUP$TEST_APP/browser.scope/cpu.max")" = '800000 100000' ]
    "$shield" off
    tick
    grep -Fx 'browser.scope CPUQuota=' "$TEST_SYSTEMCTL_LOG"
}

@test "a successful reply with an ineffective reset keeps the journal for repair" {
    app browser.scope
    manual_game
    load_daemon
    tick
    "$shield" off
    export TEST_INEFFECTIVE_RESET=browser.scope
    tick
    [ -s "$state_file" ]
    run "$shield" release
    [ "$status" -eq 1 ]
    [ -s "$state_file" ]
    unset TEST_INEFFECTIVE_RESET
    tick
    [ ! -e "$state_file" ]
}

@test "partial apply is rolled back and a partial reset stays journaled" {
    app browser.scope
    manual_game
    load_daemon
    export TEST_PARTIAL_APPLY=browser.scope
    tick
    [ "$(<"$TEST_SYSTEMCTL_UNITS/browser.scope/CPUQuotaPerSecUSec")" = infinity ]
    [ ! -e "$state_file" ]
    unset TEST_PARTIAL_APPLY
    tick
    [ -s "$state_file" ]
    export TEST_PARTIAL_RESET=browser.scope
    "$shield" off
    tick
    [ "$(<"$TEST_SYSTEMCTL_UNITS/browser.scope/AllowedCPUs")" = 16-23 ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/browser.scope/CPUQuotaPerSecUSec")" = infinity ]
    [ -s "$state_file" ]
    unset TEST_PARTIAL_RESET
    tick
    [ ! -e "$state_file" ]
    [ -z "$(<"$TEST_SYSTEMCTL_UNITS/browser.scope/AllowedCPUs")" ]
}
