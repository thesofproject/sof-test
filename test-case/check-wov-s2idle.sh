#!/bin/bash

set -e

TOPDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=case-lib/lib.sh
source "$TOPDIR"/case-lib/lib.sh

OPT_NAME['l']='loop'                    OPT_DESC['l']='S2idle cycle count'
OPT_HAS_ARG['l']=1                      OPT_VAL['l']=3

OPT_NAME['S']='sleep'                   OPT_DESC['S']='RTC wake duration in seconds'
OPT_HAS_ARG['S']=1                      OPT_VAL['S']=15

OPT_NAME['p']='minimum-residency-percent' OPT_DESC['p']='minimum sleep time spent in S0i2.1'
OPT_HAS_ARG['p']=1                        OPT_VAL['p']=70

OPT_NAME['t']='tplg'                    OPT_DESC['t']='topology file'
OPT_HAS_ARG['t']=1                      OPT_VAL['t']="$TPLG"

func_opt_parse_option "$@"
func_lib_check_sudo
start_test
logger_disabled || func_lib_start_log_collect

tplg=${OPT_VAL['t']}
loop_count=${OPT_VAL['l']}
sleep_seconds=${OPT_VAL['S']}
minimum_percent=${OPT_VAL['p']}

[[ "$loop_count" =~ ^[1-9][0-9]*$ ]] || die "loop count must be a positive integer"
[[ "$sleep_seconds" =~ ^[1-9][0-9]*$ ]] || die "sleep duration must be a positive integer"
case "$minimum_percent" in
    ''|*[!0-9]*) die "minimum residency percent must be between 1 and 100" ;;
esac
minimum_percent=$((10#$minimum_percent))
(( minimum_percent >= 1 && minimum_percent <= 100 )) ||
    die "minimum residency percent must be between 1 and 100"

func_pipeline_export "$tplg" "kpb:any"
[[ "$PIPELINE_COUNT" == "1" ]] ||
    die "expected one WoV kpb pipeline in $tplg, found $PIPELINE_COUNT"

channel=$(func_pipeline_parse_value 0 ch_max)
rate=$(func_pipeline_parse_value 0 rate)
device=$(func_pipeline_parse_value 0 dev)
formats=$(func_pipeline_parse_value 0 fmts)
format=""
for candidate in $formats; do
    [[ "$candidate" == "S24_LE" ]] && continue
    format=$candidate
    break
done

[[ -n "$channel" && -n "$rate" && -n "$device" && -n "$format" ]] ||
    die "could not read a supported WoV capture format from $tplg"

run_wov_s2idle()
(
    local mem_sleep_file=/sys/power/mem_sleep
    local residency_file=/sys/kernel/debug/pmc_core/substate_residencies
    local original_mode capture_pid="" before after delta required

    cleanup()
    {
        if [[ -n "$capture_pid" ]]; then
            kill "$capture_pid" 2>/dev/null || true
            wait "$capture_pid" 2>/dev/null || true
        fi
        if [[ -n "$original_mode" && "$original_mode" != "s2idle" ]]; then
            printf '%s\n' "$original_mode" | sudo tee "$mem_sleep_file" >/dev/null || true
        fi
    }
    trap cleanup EXIT

    [[ -r "$mem_sleep_file" ]] || die "$mem_sleep_file is unavailable"
    grep -qw s2idle "$mem_sleep_file" || die "S2idle is not supported by this kernel"
    original_mode=$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$mem_sleep_file")
    [[ -n "$original_mode" ]] || die "could not determine the current suspend mode"

    sudo test -r "$residency_file" ||
        die "$residency_file is unavailable; PMC S0i2.1 residency counters are required"

    printf 's2idle\n' | sudo tee "$mem_sleep_file" >/dev/null
    dlogi "Selected S2idle (previous mode: $original_mode)"

    dlogi "Starting WoV capture on $device ($rate Hz, $channel channels, $format)"
    arecord -D "$device" -M -N -r "$rate" -c "$channel" -f "$format" -t raw /dev/null &
    capture_pid=$!
    sleep 3
    sof-process-state.sh "$capture_pid" || die "WoV capture process did not stay active"

    for iteration in $(seq 1 "$loop_count"); do
        before=$(sudo awk '$1 == "S0i2.1" { print $2; found = 1 } END { if (!found) exit 1 }' "$residency_file") ||
            die "S0i2.1 residency counter is missing"
        [[ "$before" =~ ^[0-9]+$ ]] || die "invalid S0i2.1 residency value: $before"

        dlogi "S2idle cycle $iteration/$loop_count with WoV capture active"
        "$TOPDIR"/test-case/check-suspend-resume.sh \
            -l 1 -T s2idle -S "$sleep_seconds" -w 0 -p "$capture_pid" ||
            die "S2idle suspend/resume failed on cycle $iteration"

        sof-process-state.sh "$capture_pid" || die "WoV capture process stopped during S2idle"
        after=$(sudo awk '$1 == "S0i2.1" { print $2; found = 1 } END { if (!found) exit 1 }' "$residency_file") ||
            die "S0i2.1 residency counter is missing after resume"
        [[ "$after" =~ ^[0-9]+$ ]] || die "invalid S0i2.1 residency value: $after"
        (( after >= before )) || die "S0i2.1 residency counter decreased"

        delta=$((after - before))
        required=$((sleep_seconds * 1000000 * minimum_percent / 100))
        dlogi "S0i2.1 residency increased by ${delta} us; minimum expected is ${required} us"
        (( delta >= required )) ||
            die "S0i2.1 residency was below ${minimum_percent}% of the ${sleep_seconds}s suspend interval"
    done
)

run_wov_s2idle
sof-kernel-log-check.sh "$KERNEL_CHECKPOINT" || die "Found kernel error during WoV S2idle test"
dlogi "PASS: WoV capture remained active and each S2idle cycle reached S0i2.1 residency"
