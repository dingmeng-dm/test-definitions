#!/bin/sh
set -e

# RTC-testbench is a real-time traffic validation tool
# for converged Ethernet networks using TSN mechanisms.
# The evaluation app generates RT traffic, mirrors
# traffic and performs consistency and latency checks.
# PROFINET protocol is supported.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib

OUTPUT="$(pwd)/output"
RESULT_LOG="${OUTPUT}/result.txt"
PTP_LOG="${OUTPUT}/ptp_log.txt"
HISTOGRAM_FILE="${OUTPUT}/histogram.txt"

INTERFACE_NAME=""
REF_MAC=""
MIRROR_MAC=""
DURATION=60
usage() {
    echo "Usage: $0 [-r ref_mac -m mirror_mac -d duration(mins)]" 1>&2
    exit 1
}

# Function to check if a kernel config option is enabled
check_config() {
    local config=$1
    [ -z "${config}" ] && error_msg "Unknown config"
    if ! grep -q "^${config}=[ym]" /boot/config-$(uname -r); then
        error_msg "${config} is not enabled in the kernel config"
    fi
}

while getopts ":r:m:d:" opt; do
    case "${opt}" in
        r) REF_MAC="${OPTARG}" ;;
        m) MIRROR_MAC="${OPTARG}" ;;
        d) DURATION="${OPTARG}" ;;
        *) usage ;;
    esac
done

! check_root && error_msg "Please run this script as root."
create_out_dir "${OUTPUT}"

HOST=$(lava-role)
PEER_HOST=""
if [ "$HOST" = "mirror" ]; then
    PEER_HOST="reference"
elif [ "$HOST" = "reference" ]; then
    PEER_HOST="mirror"
else
    error_msg "Invalid HOST: $HOST. Expected 'mirror' or 'reference'"
fi

SELF_MAC="${REF_MAC}"
DST_MAC="${MIRROR_MAC}"
if [ "${HOST}" = "mirror" ]; then
    SELF_MAC="${MIRROR_MAC}"
    DST_MAC="${REF_MAC}"
fi

echo "--------------------------------------------------"
info_msg "uname -a: $(uname -a)"
info_msg "$(grep "cpu cores" /proc/cpuinfo | uniq)"
info_msg "nfs-server: $(cat /proc/cmdline | grep -oP 'nfsroot=\K[^:]+')"
info_msg "ip address show up:"
ip address show up
echo "--------------------------------------------------"

# todo : dhclient issue
if ! ps aux | grep dhclient | grep -q -v grep; then
    info_msg "[$HOST]  dhclient process restart:"
    dhclient -v
fi
info_msg " /etc/resolv.conf:"
cat /etc/resolv.conf
echo "--------------------------------------------------"

# Discover the network interface with the specified MAC
for interface in /sys/class/net/*; do
    ifname=$(basename "$interface")
    if [ -f "$interface/address" ]; then
        mac_addr=$(cat "$interface/address" 2>/dev/null)
        if [ "$mac_addr" = "$SELF_MAC" ]; then
            INTERFACE_NAME="$ifname"
            info_msg "[$HOST] Found $INTERFACE_NAME [$SELF_MAC]"
            break
        fi
    fi
done
[ -z "$INTERFACE_NAME" ] && error_msg "No NIC found with $SELF_MAC"
info_msg "[$HOST] Discovered: $INTERFACE_NAME MAC: $SELF_MAC."

info_msg "[$HOST] ---> Starting to check config..."
kernel_version=$(uname -r)
major_version=$(echo $kernel_version | cut -d '.' -f 1)
minor_version=$(echo $kernel_version | cut -d '.' -f 2)
if [ "$major_version" -gt 5 ] || \
   { [ "$major_version" -eq 5 ] && [ "$minor_version" -ge 12 ]; }; then
    info_msg "Kernel version is $kernel_version, which is >= v5.12"
else
    error_msg "Kernel version is $kernel_version, which is < v5.12"
fi

# Check essential directories
if [ ! -d "/var/log" ]; then
    error_msg "/var/log directory does not exist"
elif [ ! -d "/sys/fs/bpf" ]; then
    error_msg "/sys/fs/bpf directory does not exist"
fi

# Check required kernel configs
configs="CONFIG_PTP_1588_CLOCK CONFIG_BPF CONFIG_BPF_SYSCALL \
         CONFIG_XDP_SOCKETS CONFIG_NET_SCH_MQPRIO \
         CONFIG_NET_SCH_TAPRIO CONFIG_NET_SCH_ETF \
         CONFIG_NET_SCH_INGRESS CONFIG_NET_CLS_* \
         CONFIG_DEBUG_INFO CONFIG_DEBUG_INFO_BTF"
for config in $configs; do
    check_config $config
done

# Set PCIe ASPM policy to performance
#echo "performance" > /sys/module/pcie_aspm/parameters/policy
#if grep -q "performance" /sys/module/pcie_aspm/parameters/policy; then
#    info_msg "[$HOST] PCIe ASPM policy set to performance"
#else
    # do not exit
#    echo "Failed to set PCIe ASPM policy to performance"
#    cat /sys/module/pcie_aspm/parameters/policy
    #error_msg "Failed to set PCIe ASPM policy to performance"
#fi

# Set CPU scaling governor to performance
find /sys/devices/system/cpu/ -name scaling_governor \
    -exec sh -c 'echo performance | tee {} > /dev/null' \;
if grep -q "performance" /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; then
    info_msg "[$HOST] CPU scaling governor set to performance"
else
    error_msg "Failed to set CPU scaling governor to performance"
fi

# Ignore machine check corrected errors (CE)
find /sys/devices/system/machinecheck/machinecheck*/ -name ignore_ce \
    -exec sh -c 'echo 1| tee {} > /dev/null' \;
if grep -q "1" /sys/devices/system/machinecheck/machinecheck*/ignore_ce; then
    info_msg "[$HOST] Machine check CE set to ignore"
else
    error_msg "Failed to set machine check corrected errors (CE) to ignore"
fi

# Set KSM to aggressive merging
echo 2 > /sys/kernel/mm/ksm/run
if grep -q "2" /sys/kernel/mm/ksm/run; then
    info_msg "[$HOST] KSM set to aggressive merging"
else
    error_msg "Failed to set KSM to aggressive merging"
fi
info_msg "All checks passed successfully."
echo "-----------------------------------------------------"

# Apt install dependencies, build and run RTC-testbench application
info_msg "[$HOST] ---> Starting to apt install packages..."
#apt-get update >/dev/null
#apt-get install -y \
#    pciutils build-essential clang llvm cmake pkg-config \
#    libbpf-dev libyaml-dev libc6-dev rt-tests ethtool iproute2 \
#    iperf3 linuxptp libxdp-dev libssl-dev git libmosquitto-dev \
#    rsyslog gnuplot bc wget tar >/dev/null

info_msg "[$HOST] ---> Starting to git clone RTC-Testbench..."
git config --global http.sslVerify false
#git clone -q https://github.com/Linutronix/RTC-Testbench.git RTC-Testbench
git clone -q https://gitee.com/dm20220725/RTC-Testbench.git RTC-Testbench

cd RTC-Testbench
git checkout -q v5.4

# Run linuxptp
info_msg "[$HOST] ---> Starting to run ptp..."
# Copy gPTP configuration and replace <DST_MAC>
cp ../gPTP.cfg /etc/gPTP.cfg
sed -i "s|<DST_MAC>|${DST_MAC}|g" /etc/gPTP.cfg
cd scripts
info_msg "[$HOST] gPTP.cfg content:"
cat /etc/gPTP.cfg
echo "-----------------------------------------------------"
lava-sync ptp-ready
chmod +x ptp.sh
./ptp.sh "${INTERFACE_NAME}"

# Check if phc2sys is running
if ps -ef | grep "phc2sys" | grep -v grep > /dev/null; then
    info_msg "[$HOST] phc2sys started."
else
    error_msg "phc2sys not started"
fi

# Check ptp results
info_msg "[$HOST] wait for 30 secs to let ptp stabilize..."
timeout 30 journalctl -f > "${PTP_LOG}" 2>&1 || true
info_msg "[$HOST] ptp results(phc offset should around +-40):"
tail -n 10 "${PTP_LOG}"
echo "---------------------------------------------------"
cd ..

# Run flow_cml to generate traffic and validate config
info_msg "[$HOST] ---> Starting to run flow_cml..."
chmod +x tests/profinet/flow_cml.sh
cd tests/profinet
./flow_cml.sh "${INTERFACE_NAME}"
tc qdisc list dev $INTERFACE_NAME
echo "---------------------------------------------------"

info_msg "[$HOST] ---> Starting to build RTC-Testbench..."
cd ../../
mkdir -p build
cd build

info_msg "[$HOST] ---> Running cmake for rtc-test-bench..."
cmake -DCMAKE_BUILD_TYPE=Release ..

# set file timestamp to solve "has modification time in the future" warnings
# becasue no nfs time sync, which causes unnecessary noise in the logs.
FUTURE_TIME_STRING=$(date -d "-2 hour" +"%Y-%m-%d %H:%M:%S")
find .. -exec touch -d "${FUTURE_TIME_STRING}" {} \;

info_msg "[$HOST] ---> Running make for rtc-test-bench..."
make -j`nproc`
info_msg "[$HOST] ---> Running make xdp_kern_profinet_vid100..."
make -j`nproc` xdp_kern_profinet_vid100

# Configure test YAMLs, replace placeholders with actual values
YAML_FILE="${HOST}"_vid100_cml.yaml
APPLICATION="${HOST}"
cp ../../template_vid100.yaml "${YAML_FILE}"
sed -i "s|<INTERFACE_NAME>|${INTERFACE_NAME}|g" "${YAML_FILE}"
sed -i "s|<DST_MAC>|${DST_MAC}|g" "${YAML_FILE}"
STATS_FILE=/var/log/rtc-result.log

# Run RTC-testbench application
lava-sync app-ready-to-run
info_msg "[$HOST] ---> Starting to run RTC-Testbench for $DURATION minutes..."
./$APPLICATION -c "${YAML_FILE}" > "${RESULT_LOG}" 2>&1 &
APP_PID=$!

# Check results and determine pass/fail based on application output and exit code
if [ "${HOST}" = "mirror" ]; then
    lava-wait reference-exit
    reference_exit_code=$(cat /tmp/lava_multi_node_cache.txt | cut -d = -f 2)
    if [ "$reference_exit_code" -eq 0 ]; then
        info_msg "[$HOST] Test pass within timeout."
        echo rtctestbench pass >> "${RESULT_LOG}"
    else
        echo "[$HOST] Collect ptp results for 30 secs:"
        timeout 30 journalctl -f || true
        echo rtctestbench fail >> "${RESULT_LOG}"
        error_msg "[$HOST] Failed due to reference exit with ${reference_exit_code}."
    fi
else
    # Monitor reference, exit when duration is reached or if reference exits unexpectedly
    # or if outliers/errors are detected in the stats file.
    # The reference side will determine pass/fail and exit,
    # the mirror side will just monitor and report results.
    (
        TIMEOUT_SECONDS=$((DURATION * 60))
        START_TIME=$(date +%s)
        while true; do
            CURRENT_TIME=$(date +%s)
            ELAPSED_TIME=$((CURRENT_TIME - START_TIME))
            # Check if timeout reached
            if [ "$ELAPSED_TIME" -ge "$TIMEOUT_SECONDS" ]; then
                lava-send $HOST-exit code=0
                kill -9 $APP_PID || true
                echo rtctestbench pass >> "${RESULT_LOG}"
                exit 124
            fi
            # Check if the application process is still running
            if ! ps -p "${APP_PID}" > /dev/null 2>&1; then
                lava-send $HOST-exit code=111
                echo "[$HOST] Application process exited unexpectedly."
                echo rtctestbench fail >> "${RESULT_LOG}"
                exit 111
            fi
            if [ -f "${STATS_FILE}" ]; then
                if grep -E -q "TsnHighRttOutliers=[^0]" "${STATS_FILE}" || \
                   grep -E -q "TsnHighOnewayOutliers=[^0]" "${STATS_FILE}"; then
                    lava-send $HOST-exit code=102
                    kill -9 $APP_PID || true
                    echo "[$HOST] Detected TsnHighOutliers > 0, test failed."
                    echo "[$HOST] Collect ptp results for 30 secs:"
                    timeout 30 journalctl -f || true
                    echo rtctestbench fail >> "${RESULT_LOG}"
                    echo "${RESULT_LOG}" content:
                    cat "${RESULT_LOG}"
                    echo "---------------------------------------------------"
                    exit 102
                fi
            fi
            sleep 5
        done
    ) &
    wait $! || MONITOR_EXIT_CODE=$?
    MONITOR_EXIT_CODE=${MONITOR_EXIT_CODE:-0}

    # Collect results and determine pass/fail based on application output and exit code
    info_msg " ---> Starting to collect test results..."
    info_msg "[$HOST] Last lines of ${STATS_FILE}:"
    tail -n 5 "${STATS_FILE}"

    # Wait for histogram.txt to be generated, with a max wait time.
    echo "[$HOST] Waiting for histogram.txt to be generated..."
    MAX_WAIT=40
    WAIT_COUNT=0
    while [ $WAIT_COUNT -lt $MAX_WAIT ]; do
        sleep 5
        WAIT_COUNT=$((WAIT_COUNT + 1))
        if [ -f "${OUTPUT}/histogram.txt" ]; then
            cp histogram.txt "${HISTOGRAM_FILE}"
            info_msg "[$HOST] Last lines of histogram.txt:"
            tail -n 2 "${OUTPUT}/histogram.txt"
            break
        fi
    done

    if [ "$MONITOR_EXIT_CODE" -eq 124 ]; then
        info_msg "[$HOST] Test pass within timeout."
    else
        error_msg "[$HOST] Failed(${MONITOR_EXIT_CODE}) before timeout."
    fi
fi
