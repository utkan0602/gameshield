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
    app browser.scope
    printf '0-3\n' > "$TEST_SYSTEMCTL_UNITS/pinned.scope/AllowedCPUs"
    printf '500ms\n' > "$TEST_SYSTEMCTL_UNITS/capped.scope/CPUQuotaPerSecUSec"
    manual_game
    load_daemon
    tick > "$TEST_TMPDIR/tick.log" 2>&1
    [ "$(<"$TEST_SYSTEMCTL_UNITS/pinned.scope/AllowedCPUs")" = 0-3 ]
    [ "$(<"$TEST_SYSTEMCTL_UNITS/capped.scope/CPUQuotaPerSecUSec")" = 500ms ]
    printf '\n' > "$TEST_SYSTEMCTL_UNITS/pinned.scope/AllowedCPUs"
    printf 'infinity\n' > "$TEST_SYSTEMCTL_UNITS/capped.scope/CPUQuotaPerSecUSec"
    tick >> "$TEST_TMPDIR/tick.log" 2>&1
    [ "$(grep -c 'because it already has CPU limits' "$TEST_TMPDIR/tick.log")" -eq 2 ]
    [ "$(wc -l < "$TEST_SYSTEMCTL_LOG")" -eq 1 ]
    "$shield" off
    tick
    manual_game
    tick
    grep -Fx 'capped.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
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
    manual_game
    load_daemon
    tick
    grep -Fx 'browser.scope AllowedCPUs=' "$TEST_SYSTEMCTL_LOG"
    grep -Fx 'editor.scope CPUQuota=800% AllowedCPUs=16-23' "$TEST_SYSTEMCTL_LOG"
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
