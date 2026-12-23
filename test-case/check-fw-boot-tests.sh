#!/bin/bash

##
## Case Name: check-fw-boot-tests
## Preconditions:
##    A separate SOF firmware build with CONFIG_SOF_BOOT_TEST_STANDALONE=y,
##    signed for the device under test and installed next to the normal
##    firmware: <fw dir without /community>/standalone/<fw name>-standalone.ri
##    (e.g. intel/sof-ipc4/nvl/standalone/sof-nvl-standalone.ri). Another
##    location can be given with -f.
##    cavstool.py (from the Zephyr tree, soc/intel/intel_adsp/tools) in PATH.
##    Intel DSP not behind a translating IOMMU (cavstool.py cannot create
##    IOMMU mappings for the DMA that loads the firmware).
##
## Description:
##    Runs the tests built in the SOF firmware with
##    CONFIG_SOF_BOOT_TEST_STANDALONE. This firmware runs the tests instead
##    of the normal SOF application and never sends FW_READY, so the Linux
##    driver cannot be used. The SOF driver is unloaded and cavstool.py
##    loads the firmware and captures the test output. cavstool.py is also
##    the "host" of the tests that need the host side of HDA DMA.
##    The SOF driver and the normal firmware are loaded again at the end.
##
## Case step:
##    1. check the preconditions, SKIP if not met
##    2. unload the SOF kernel modules
##    3. boot the standalone firmware with cavstool.py, capture the output
##    4. reload the SOF kernel modules
##    5. parse the output, see tools/sof-boot-test-result.py
## Expect result:
##    All test suites reported by the firmware pass
##

set -e

TOPDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=case-lib/lib.sh
source "${TOPDIR}"/case-lib/lib.sh

OPT_NAME['f']='fw-file'     OPT_DESC['f']='standalone test firmware (.ri), default: see Preconditions'
OPT_HAS_ARG['f']=1          OPT_VAL['f']=''

OPT_NAME['t']='timeout'     OPT_DESC['t']='seconds to wait for the tests to complete'
OPT_HAS_ARG['t']=1          OPT_VAL['t']=120

OPT_NAME['e']='expect'      OPT_DESC['e']='comma-separated list of test suites that must be present'
OPT_HAS_ARG['e']=1          OPT_VAL['e']=''

func_opt_parse_option "$@"

# The firmware does not use the SOF logging protocols and the SOF driver
# is not loaded: keep the framework from trying to collect SOF logs.
OPT_VAL['s']=0

fw_file=${OPT_VAL['f']}
timeout_s=${OPT_VAL['t']}
expect=${OPT_VAL['e']}

# Anything that makes the test not applicable is a SKIP, not a failure.

cavstool=$(command -v cavstool.py) ||
    skip_test 'cavstool.py not found in PATH'

# Same device lookup as in cavstool.py
dsp_uevent=$(grep -iEl 'PCI_CLASS=40(10|38)0' /sys/bus/pci/devices/*/uevent | head -n 1) ||
    true
test -n "$dsp_uevent" || skip_test 'No Intel DSP PCI device found'
dsp_pci_dir=$(dirname "$dsp_uevent")
dsp_pci_id=$(basename "$dsp_pci_dir")

if iommu_group=$(readlink "$dsp_pci_dir"/iommu_group); then
    iommu_type=$(cat /sys/kernel/iommu_groups/"$(basename "$iommu_group")"/type)
    case "$iommu_type" in
        identity*|passthrough*) ;; # DMA addresses are not translated
        *) skip_test "$dsp_pci_id is in IOMMU group type '$iommu_type', cavstool.py needs 'identity' (e.g. intel_iommu=off)";;
    esac
fi

func_lib_check_sudo 'unloading modules and loading firmware'

start_test

if [ -z "$fw_file" ]; then
    fw_rel=$(fw_relfilepath) || die 'Cannot find out the path of the normal firmware'
    fw_dir=$(dirname "$fw_rel")
    fw_dir=${fw_dir%/community}
    fw_dir=${fw_dir%/intel-signed}
    fw_dir=${fw_dir%/dbgkey}
    fw_name=$(basename "$fw_rel" .ri)
    fw_file=/lib/firmware/$fw_dir/standalone/$fw_name-standalone.ri
fi
test -r "$fw_file" ||
    skip_test "Standalone test firmware $fw_file not found, see the Preconditions"

cavstool_log=$LOG_ROOT/fw-boot-tests.txt
cavstool_pattern="^[^ ]*python[0-9.]* $cavstool $fw_file"
cavstool_pid=''
driver_removed=0

# cavstool.py runs as root and the sudo() wrapper runs it from a subshell,
# so $! is not the PID of cavstool.py. Find it by its command line. The
# pattern must not match the sudo processes: sudo may put the terminal in
# raw mode and cannot restore it if it is killed.
cavstool_running()
{
    pgrep -f "$cavstool_pattern" > /dev/null
}

stop_cavstool()
{
    test -n "$cavstool_pid" || return 0
    # cavstool.py never exits on its own. SIGINT does not work, it is
    # ignored in background jobs of non-interactive shells.
    if cavstool_running; then
        sudo pkill -TERM -f "$cavstool_pattern" || true
        sleep 1
        ! cavstool_running || sudo pkill -KILL -f "$cavstool_pattern" || true
    fi
    wait "$cavstool_pid" 2>/dev/null || true
    cavstool_pid=''
}

# Idempotent, also called from the EXIT trap. Never leave the DUT without
# the SOF driver, whatever happened in the test.
restore_driver()
{
    stop_cavstool
    test "$driver_removed" -eq 1 || return 0
    driver_removed=0

    # Look only at the messages of the driver reload
    setup_kernel_check_point
    dlogi 'Loading the SOF kernel modules again'
    "$TOPDIR"/tools/kmod/sof_insert.sh || {
        dloge 'sof_insert.sh failed'
        return 1
    }
    poll_wait_for 1 30 sof_firmware_boot_complete --since=@"$KERNEL_CHECKPOINT" || {
        dloge 'The normal firmware did not boot after reloading the SOF driver'
        return 1
    }
}

# start_test() installed func_exit_handler(), restore the driver before it
# shellcheck disable=SC2154 # $rc is assigned in the trap command itself
trap 'rc=$?; restore_driver || rc=1; func_exit_handler $rc' EXIT SIGTERM

dlogi "Standalone test firmware: $fw_file"

# The unload and the DSP reset are expected to log things that the
# post-test kernel log check would report. Only the messages after the
# reload are of interest, see restore_driver().
dlogi 'Unloading the SOF kernel modules'
driver_removed=1
# sof_remove.sh fails also if unrelated, unused modules cannot be removed.
# What matters here is that the driver is unbound from the DSP.
PATH="$TOPDIR/tools/kmod:$PATH" sof_remove.sh ||
    dlogw 'sof_remove.sh failed, checking if the DSP is still bound to a driver'
test ! -e "$dsp_pci_dir"/driver ||
    die "$dsp_pci_id is still bound to $(basename "$(readlink "$dsp_pci_dir"/driver)")"

dlogi "Booting the firmware with $cavstool, output in $cavstool_log"
sudo "$cavstool" "$fw_file" > "$cavstool_log" 2>&1 &
cavstool_pid=$!

# cavstool.py does not exit when the firmware is done. Wait for the end
# marker of the tests, a dead cavstool.py or the timeout.
result_line='^PROJECT EXECUTION'
waited=0
while ! grep -q "$result_line" "$cavstool_log"; do
    # Allow some time for sudo and python to start
    if [ "$waited" -ge 5 ] && ! cavstool_running; then
        dloge 'cavstool.py exited before the tests completed'
        break
    fi
    if [ "$waited" -ge "$timeout_s" ]; then
        dloge "Tests did not complete in ${timeout_s}s"
        break
    fi
    sleep 1
    : $((waited++))
done
dlogi "Waited ${waited}s"

stop_cavstool
restore_driver

nlines=$(wc -l < "$cavstool_log")
dlogi "Captured $nlines lines from the firmware"

if ! grep -q 'FW alive' "$cavstool_log"; then
    tail -n 20 "$cavstool_log"
    die 'The firmware did not start. Is it signed for this device?'
fi

# Failures are listed on stderr
"$TOPDIR"/tools/sof-boot-test-result.py ${expect:+--expect "$expect"} "$cavstool_log" || {
    dloge 'Firmware tests failed, see the end of the log:'
    tail -n 30 "$cavstool_log"
    die "Firmware tests failed, full output in $cavstool_log"
}

dlogi 'All firmware tests passed'
