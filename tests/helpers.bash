#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only

setup_fixture() {
    TEST_TMPDIR=${BATS_TEST_TMPDIR:-}
    TEST_OWNS_TMPDIR=0
    if [[ -z $TEST_TMPDIR ]]; then
        TEST_TMPDIR=$(mktemp -d "${BATS_TMPDIR:-/tmp}/gameshield.XXXXXX") || return 1
        TEST_OWNS_TMPDIR=1
    fi
    TEST_PROJECT=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
    export TEST_PROJECT
    export PATH="$BATS_TEST_DIRNAME/bin:$PATH"
    export GAMESHIELD_SYSFS="$TEST_TMPDIR/intel/sys"
    export GAMESHIELD_PROC="$TEST_TMPDIR/intel/proc"
    export GAMESHIELD_CGROUP="$TEST_TMPDIR/intel/cgroup"
    export XDG_CONFIG_HOME="$TEST_TMPDIR/config"
    export XDG_RUNTIME_DIR="$TEST_TMPDIR/runtime"
    export TEST_SYSTEMCTL_LOG="$TEST_TMPDIR/systemctl.log"
    export TEST_SYSTEMCTL_INVENTORY="$TEST_TMPDIR/inventory.log"
    export TEST_SYSTEMCTL_UNITS="$TEST_TMPDIR/units"
    unset GAMESHIELD_INTERVAL GAMESHIELD_BACKGROUND_CPUS GAMESHIELD_CPU_QUOTA
    unset GAMESHIELD_ADAPTIVE GAMESHIELD_PSI_INTERVAL GAMESHIELD_PSI_HIGH GAMESHIELD_PSI_LOW
    unset GAMESHIELD_QUOTA_MIN GAMESHIELD_GAME_PROCESSES GAMESHIELD_EXCLUDE
    TEST_APP="/user.slice/user-$UID.slice/user@$UID.service/app.slice"
    TEST_CPU="$GAMESHIELD_SYSFS/devices/system/cpu"
    cp -R "$BATS_TEST_DIRNAME/fixtures/intel" "$TEST_TMPDIR/intel"
    mkdir -p "$GAMESHIELD_CGROUP$TEST_APP" "$XDG_CONFIG_HOME/gameshield" "$XDG_RUNTIME_DIR" \
        "$TEST_SYSTEMCTL_UNITS" "$GAMESHIELD_PROC/self"
    printf '0::%s\n' "$TEST_APP" > "$GAMESHIELD_PROC/self/cgroup"
    cp "$GAMESHIELD_CGROUP/cgroup.controllers" "$GAMESHIELD_CGROUP${TEST_APP%/*}/cgroup.controllers"
    printf '%s\n' 'interval=5' 'background_cpus=' 'cpu_quota=' 'adaptive=yes' 'psi_interval=2' \
        'psi_high=10' 'psi_low=3' 'quota_min=100%' 'game_processes=' 'exclude=' \
        > "$XDG_CONFIG_HOME/gameshield/gameshield.conf"
    : > "$TEST_SYSTEMCTL_LOG"
    : > "$TEST_SYSTEMCTL_INVENTORY"
}

teardown() {
    if [[ -n ${test_daemon_pid:-} ]]; then
        kill -TERM "$test_daemon_pid" 2>/dev/null || :
        wait "$test_daemon_pid" 2>/dev/null || :
    fi
    if [[ ${TEST_OWNS_TMPDIR:-0} == 1 ]]; then
        rm -rf -- "$TEST_TMPDIR"
    fi
}

load_daemon() {
    # shellcheck source=bin/gameshield
    source "$TEST_PROJECT/bin/gameshield"
    prepare_runtime
    platform_version
    load_config
    configure_selection
}

set_topology() {
    local logical=$1 physical=$2 cpu core siblings
    rm -r "$GAMESHIELD_SYSFS/devices/cpu_atom" "$GAMESHIELD_SYSFS/devices/cpu_core"
    printf '0-%d\n' "$((logical - 1))" > "$TEST_CPU/online"
    cp "$TEST_CPU/online" "$TEST_CPU/present"
    for ((cpu=0; cpu<logical; cpu++)); do
        core=$((cpu % physical))
        siblings=$core
        if ((logical > physical)); then
            siblings+=",$((core + physical))"
        fi
        mkdir -p "$TEST_CPU/cpu$cpu/topology"
        printf '%s\n' "$siblings" > "$TEST_CPU/cpu$cpu/topology/thread_siblings_list"
    done
}

set_metric() {
    local attribute=$1 cpu=0 value entry
    shift
    for value in "$@"; do
        entry="$TEST_CPU/cpu$cpu/$attribute"
        mkdir -p "${entry%/*}"
        printf '%s\n' "$value" > "$entry"
        ((++cpu))
    done
}

app() {
    local group=$TEST_APP/$1 unit=${2:-${1##*/}} dir
    dir=$TEST_SYSTEMCTL_UNITS/$unit
    mkdir -p "$GAMESHIELD_CGROUP$group" "$dir"
    printf '%s\n' "$unit" > "$dir/Id"
    printf '%s\n' "$group" > "$dir/ControlGroup"
    printf 'loaded\n' > "$dir/LoadState"
    printf 'active\n' > "$dir/ActiveState"
    printf 'infinity\n' > "$dir/CPUQuotaPerSecUSec"
    printf '\n' > "$dir/AllowedCPUs"
}

remove_unit() {
    local dir=$TEST_SYSTEMCTL_UNITS/$1 group
    group=$(<"$dir/ControlGroup")
    rm -r -- "$dir" "$GAMESHIELD_CGROUP$group"
}

manual_game() {
    fixture_process 765 game "/session-fixture.scope"
    "$TEST_PROJECT/bin/gameshield" on --pid 765
}

pressure_tick() {
    next_psi=$SECONDS
    tick
}

fixture_process() {
    local pid=$1 name=$2 path=$3
    shift 3
    mkdir -p "$GAMESHIELD_PROC/$pid" "$GAMESHIELD_CGROUP$path"
    printf '%s\n' "$name" > "$GAMESHIELD_PROC/$pid/comm"
    printf '0::%s\n' "$path" > "$GAMESHIELD_PROC/$pid/cgroup"
    printf 'Uid:\t%d\t%d\t%d\t%d\n' "$UID" "$UID" "$UID" "$UID" > "$GAMESHIELD_PROC/$pid/status"
    printf '%s (%s) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1\n' "$pid" "$name" > "$GAMESHIELD_PROC/$pid/stat"
    printf '%s\0' "$@" > "$GAMESHIELD_PROC/$pid/environ"
}

set_pressure() {
    printf 'some avg10=%s avg60=0.00 avg300=0.00 total=0\n' "$2" > "$1"
}

wait_for() {
    local deadline=$((SECONDS + 60))
    until "$@"; do
        if ((SECONDS >= deadline)); then
            printf 'Timed out waiting for %s\n' "$*" >&2
            return 1
        fi
        sleep 0.05
    done
}

wait_for_call() {
    wait_for grep -Fxq -- "$*" "$TEST_SYSTEMCTL_LOG"
}
