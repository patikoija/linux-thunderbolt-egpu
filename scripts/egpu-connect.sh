#!/bin/bash
# egpu-connect.sh — Called by udev when Thunderbolt dock appears.
#
# Initializes an AMD Radeon eGPU connected via Thunderbolt by:
#   1. Finding the GPU on the PCI bus (with rescan fallback)
#   2. Discovering and programming the PCIe bridge chain (bus numbers, memory windows)
#   3. Programming GPU BARs from kernel resource assignments
#   4. Clearing the IOV register (false SR-IOV VF detection on RDNA4)
#   5. Loading amdgpu with Thunderbolt-safe options
#
# WHY THIS EXISTS:
# Thunderbolt power management can zero out PCIe bridge config registers
# (bus numbers, memory windows) after the initial kernel enumeration.
# When this happens, the GPU becomes invisible on the PCI bus and amdgpu
# can't load. This script re-programs the entire bridge chain from
# kernel sysfs data, then loads the driver.
#
# CUSTOMIZE THESE for your GPU:
#   AMD_GPU_ID   — lspci vendor:device for your GPU (lspci -nn | grep VGA)
#   AMD_AUDIO_ID — companion audio device (lspci -nn | grep Audio | grep AMD)
#   TB_ROOT      — Thunderbolt root port (see: lspci -tv, or check sysfs)
AMD_GPU_ID="1002:7590"
AMD_AUDIO_ID="1002:ab40"

log() { logger -t egpu-connect "$*"; }

log "TB dock appeared, initializing eGPU"

# Give the TB link time to fully establish PCIe tunnel
sleep 5

find_gpu() {
    lspci -d "$AMD_GPU_ID" -n 2>/dev/null | awk '{print $1}'
}

GPU_ADDR=$(find_gpu)

if [ -z "$GPU_ADDR" ]; then
    log "GPU not found on PCI bus, triggering rescan"
    echo 1 > /sys/bus/pci/rescan
    sleep 3
    GPU_ADDR=$(find_gpu)
fi

if [ -z "$GPU_ADDR" ]; then
    # CUSTOMIZE: This is the Thunderbolt root port on your machine.
    # Find yours with: lspci -tv (look for the TB controller's downstream port)
    # or: ls /sys/bus/thunderbolt/devices/ and trace the PCI path
    TB_ROOT="0000:00:07.1"
    if [ -d "/sys/bus/pci/devices/$TB_ROOT" ]; then
        log "Attempting TB root port rescan at $TB_ROOT"
        echo 1 > "/sys/bus/pci/devices/$TB_ROOT/rescan" 2>/dev/null
        sleep 3
        GPU_ADDR=$(find_gpu)
    fi
fi

if [ -z "$GPU_ADDR" ]; then
    log "ERROR: AMD GPU ($AMD_GPU_ID) not found after all attempts"
    exit 1
fi

log "Found GPU at $GPU_ADDR"
DEV_PATH="/sys/bus/pci/devices/0000:$GPU_ADDR"

# Check if amdgpu is already bound
if [ -d "$DEV_PATH/driver" ]; then
    DRIVER=$(basename "$(readlink "$DEV_PATH/driver")")
    if [ "$DRIVER" = "amdgpu" ]; then
        log "amdgpu already bound to $GPU_ADDR, nothing to do"
        exit 0
    fi
    log "GPU bound to unexpected driver: $DRIVER, unbinding"
    echo "0000:$GPU_ADDR" > "$DEV_PATH/driver/unbind" 2>/dev/null
    sleep 1
fi

# Prevent D3cold and auto-suspend on GPU
echo 0 > "$DEV_PATH/d3cold_allowed" 2>/dev/null
echo on > "$DEV_PATH/power/control" 2>/dev/null

# Wait for GPU config space
log "Waiting for GPU config space to become accessible"
for attempt in $(seq 1 60); do
    VENDOR=$(cat "$DEV_PATH/vendor" 2>/dev/null)
    if [ -n "$VENDOR" ] && [ "$VENDOR" != "0xffff" ] && [ "$VENDOR" = "0x1002" ]; then
        break
    fi
    if [ $((attempt % 15)) -eq 0 ]; then
        log "Still waiting (attempt $attempt/60, vendor='$VENDOR')"
    fi
    echo 0 > "$DEV_PATH/d3cold_allowed" 2>/dev/null
    echo on > "$DEV_PATH/power/control" 2>/dev/null
    sleep 1
done
VENDOR=$(cat "$DEV_PATH/vendor" 2>/dev/null)
if [ "$VENDOR" != "0x1002" ]; then
    log "ERROR: GPU config space not accessible after 60s (vendor='$VENDOR')"
    exit 1
fi
log "GPU config space accessible (vendor=$VENDOR)"

# ============================================================================
# BRIDGE CHAIN DISCOVERY
# Walk the sysfs device tree path to find all parent bridges.
# e.g. /sys/devices/pci0000:00/0000:00:07.1/0000:22:00.0/.../0000:26:00.0
# ============================================================================
DEV_REAL_PATH=$(readlink -f "$DEV_PATH")
log "Device path: $DEV_REAL_PATH"

BRIDGE_CHAIN=()
IFS='/' read -ra PATH_PARTS <<< "$DEV_REAL_PATH"
for part in "${PATH_PARTS[@]}"; do
    if [[ "$part" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]$ ]]; then
        if [ "$part" != "0000:$GPU_ADDR" ]; then
            BRIDGE_CHAIN+=("$part")
        fi
    fi
done

log "Bridge chain (${#BRIDGE_CHAIN[@]} bridges): ${BRIDGE_CHAIN[*]}"

if [ ${#BRIDGE_CHAIN[@]} -lt 2 ]; then
    log "ERROR: Expected at least 2 bridges in chain, found ${#BRIDGE_CHAIN[@]}"
    exit 1
fi

# ============================================================================
# PROGRAM BRIDGE BUS NUMBERS, MEMORY WINDOWS, AND COMMAND REGISTERS
#
# Strategy: Skip the root port (index 0, already programmed by kernel).
# Program each subsequent bridge from top to bottom. After programming
# bridge N, the devices on bridge N's secondary bus become accessible,
# allowing us to program bridge N+1.
#
# Bus numbers are derived from the sysfs path: each bridge's secondary bus
# equals the bus number of the next device in the chain.
#
# Memory windows are read from sysfs resource files (kernel's planned
# assignments). Lines 15-16 in kernel 6.17 (PCI_BRIDGE_RESOURCES = 14).
# ============================================================================

# Build ordered list: bridges to program (skip root port at index 0)
# Also build secondary bus list from the BDF of the next device in chain
BRIDGES_TO_PROGRAM=()
BRIDGE_SEC_BUS=()
BRIDGE_SUB_BUS=()
GPU_BUS_HEX=$(echo "$GPU_ADDR" | cut -d: -f1)
GPU_BUS_DEC=$((16#$GPU_BUS_HEX))

for i in $(seq 1 $((${#BRIDGE_CHAIN[@]} - 1))); do
    bridge_bdf="${BRIDGE_CHAIN[$i]}"
    BRIDGES_TO_PROGRAM+=("$bridge_bdf")

    # Secondary bus = bus number of the next device in chain
    if [ $i -lt $((${#BRIDGE_CHAIN[@]} - 1)) ]; then
        next_bdf="${BRIDGE_CHAIN[$((i + 1))]}"
    else
        # Last bridge before GPU: secondary bus = GPU's bus
        next_bdf="0000:$GPU_ADDR"
    fi
    sec_hex=$(echo "$next_bdf" | cut -d: -f2)
    sec_dec=$((16#$sec_hex))
    BRIDGE_SEC_BUS+=($sec_dec)

    # Subordinate bus = GPU's bus (minimum needed, covers everything downstream)
    BRIDGE_SUB_BUS+=($GPU_BUS_DEC)
done

log "Bridges to program: ${BRIDGES_TO_PROGRAM[*]}"

# Function to read bridge memory window assignments from sysfs resource file.
# Returns via global vars: MEM_START, MEM_END, PREF_START, PREF_END
read_bridge_resources() {
    local bridge_bdf="$1"
    local res_file="/sys/bus/pci/devices/$bridge_bdf/resource"

    MEM_START=0; MEM_END=0; PREF_START=0; PREF_END=0

    if [ ! -f "$res_file" ]; then
        log "WARNING: No resource file for $bridge_bdf"
        return 1
    fi

    # Scan resource file for bridge memory windows by checking flags.
    # IORESOURCE_MEM = 0x200, IORESOURCE_PREFETCH = 0x2000
    local line_num=0
    while IFS= read -r line; do
        line_num=$((line_num + 1))
        local start end flags
        start=$(echo "$line" | awk '{print $1}')
        end=$(echo "$line" | awk '{print $2}')
        flags=$(echo "$line" | awk '{print $3}')

        [ "$start" = "0x0000000000000000" ] && continue
        [ -z "$flags" ] && continue

        local flags_dec=$((flags))
        local is_mem=$(( flags_dec & 0x200 ))
        local is_pref=$(( flags_dec & 0x2000 ))

        # Only look at lines >= 8 (skip device BARs 0-5 and ROM at line 7)
        [ $line_num -le 7 ] && continue

        if [ $is_mem -ne 0 ] && [ $is_pref -eq 0 ] && [ $MEM_START -eq 0 ]; then
            MEM_START=$((start))
            MEM_END=$((end))
        elif [ $is_mem -ne 0 ] && [ $is_pref -ne 0 ] && [ $PREF_START -eq 0 ]; then
            PREF_START=$((start))
            PREF_END=$((end))
        fi
    done < "$res_file"
    return 0
}

# Function to program a single bridge's config space
program_bridge() {
    local bridge_bdf="$1"
    local pri_bus="$2"
    local sec_bus="$3"
    local sub_bus="$4"

    log "Programming bridge $bridge_bdf (pri=$pri_bus sec=$sec_bus sub=$sub_bus)"

    # 1. Program bus numbers at config offset 0x18
    #    Byte 0 = primary bus, Byte 1 = secondary bus, Byte 2 = subordinate bus
    # PCI config 0x18 layout (little-endian dword):
    #   byte 0 (bits 0-7):   Primary Bus Number
    #   byte 1 (bits 8-15):  Secondary Bus Number
    #   byte 2 (bits 16-23): Subordinate Bus Number
    #   byte 3 (bits 24-31): Secondary Latency Timer (0)
    # setpci .L value: (lat<<24)|(sub<<16)|(sec<<8)|pri
    local bus_reg=$(printf "00%02x%02x%02x" $sub_bus $sec_bus $pri_bus)
    setpci -s "$bridge_bdf" 0x18.L="$bus_reg" 2>/dev/null
    log "  Bus numbers: 0x$bus_reg (pri=$pri_bus sec=$sec_bus sub=$sub_bus)"

    # 2. Enable Mem+ and BusMaster+ on this bridge (required before memory transactions work)
    setpci -s "$bridge_bdf" COMMAND=0006:0006 2>/dev/null

    # 3. Read resource assignments from sysfs
    read_bridge_resources "$bridge_bdf"

    # 4. Program non-prefetchable memory window
    if [ $MEM_START -ne 0 ]; then
        local mem_base_reg=$(( (MEM_START >> 16) & 0xFFF0 ))
        local mem_limit_reg=$(( (MEM_END >> 16) & 0xFFF0 ))
        local mem_combined=$(printf "%08x" $(( (mem_limit_reg << 16) | mem_base_reg )))
        setpci -s "$bridge_bdf" 0x20.L="$mem_combined" 2>/dev/null
        log "  Mem window: $(printf '0x%x-0x%x' $MEM_START $MEM_END) -> reg 0x$mem_combined"
    else
        log "  Mem window: none assigned"
    fi

    # 5. Program prefetchable memory window
    if [ $PREF_START -ne 0 ]; then
        local pref_base_lower=$(( (PREF_START >> 16) & 0xFFF0 ))
        local pref_limit_lower=$(( (PREF_END >> 16) & 0xFFF0 ))
        local pref_base_upper=$(( (PREF_START >> 32) & 0xFFFFFFFF ))
        local pref_limit_upper=$(( (PREF_END >> 32) & 0xFFFFFFFF ))

        # Set 64-bit type bit if upper bits are non-zero
        if [ $pref_base_upper -ne 0 ] || [ $pref_limit_upper -ne 0 ]; then
            pref_base_lower=$(( pref_base_lower | 1 ))
            pref_limit_lower=$(( pref_limit_lower | 1 ))
        fi

        local pref_combined=$(printf "%08x" $(( (pref_limit_lower << 16) | pref_base_lower )))
        local pub=$(printf "%08x" $pref_base_upper)
        local pul=$(printf "%08x" $pref_limit_upper)

        setpci -s "$bridge_bdf" 0x24.L="$pref_combined" 2>/dev/null
        setpci -s "$bridge_bdf" 0x28.L="$pub" 2>/dev/null
        setpci -s "$bridge_bdf" 0x2c.L="$pul" 2>/dev/null
        log "  Pref window: $(printf '0x%x-0x%x' $PREF_START $PREF_END) -> reg 0x$pref_combined upper=$pub-$pul"
    else
        log "  Pref window: none assigned"
    fi

    # 6. Re-enable Mem+ and BusMaster+ (in case programming cleared them)
    setpci -s "$bridge_bdf" COMMAND=0006:0006 2>/dev/null
}

# Program each bridge sequentially from root toward GPU
BRIDGE_COUNT=0
for i in $(seq 0 $((${#BRIDGES_TO_PROGRAM[@]} - 1))); do
    bridge_bdf="${BRIDGES_TO_PROGRAM[$i]}"
    sec_bus="${BRIDGE_SEC_BUS[$i]}"
    sub_bus="${BRIDGE_SUB_BUS[$i]}"

    # Derive primary bus from this bridge's own BDF
    pri_hex=$(echo "$bridge_bdf" | cut -d: -f2)
    pri_bus=$((16#$pri_hex))

    program_bridge "$bridge_bdf" "$pri_bus" "$sec_bus" "$sub_bus"
    BRIDGE_COUNT=$((BRIDGE_COUNT + 1))

    # After programming, verify the next device is accessible
    if [ $i -lt $((${#BRIDGES_TO_PROGRAM[@]} - 1)) ]; then
        next_bdf="${BRIDGES_TO_PROGRAM[$((i + 1))]}"
        sleep 0.2
        next_vendor=$(setpci -s "$next_bdf" 0x00.W 2>/dev/null)
        if [ "$next_vendor" = "ffff" ] || [ -z "$next_vendor" ]; then
            log "WARNING: Next bridge $next_bdf still reads 0xFFFF after programming $bridge_bdf, retrying..."
            sleep 1
            next_vendor=$(setpci -s "$next_bdf" 0x00.W 2>/dev/null)
            if [ "$next_vendor" = "ffff" ] || [ -z "$next_vendor" ]; then
                log "ERROR: Bridge $next_bdf inaccessible after programming $bridge_bdf"
                exit 1
            fi
        fi
        log "  Next bridge $next_bdf accessible (vendor=0x$next_vendor)"
    fi
done

log "Programmed $BRIDGE_COUNT bridge(s)"

# Also program the device's own BARs if needed (bridges may have their own BARs)
for bridge_bdf in "${BRIDGES_TO_PROGRAM[@]}"; do
    bridge_path="/sys/bus/pci/devices/$bridge_bdf"
    BAR_INDEX=0
    SKIP_NEXT=0
    while IFS= read -r res_line; do
        [ $BAR_INDEX -ge 2 ] && break  # Only first 2 BARs for bridges

        if [ $SKIP_NEXT -eq 1 ]; then
            SKIP_NEXT=0
            BAR_INDEX=$((BAR_INDEX + 1))
            continue
        fi

        res_start=$(echo "$res_line" | awk '{print $1}')
        res_flags=$(echo "$res_line" | awk '{print $3}')
        if [ "$res_start" = "0x0000000000000000" ]; then
            BAR_INDEX=$((BAR_INDEX + 1))
            continue
        fi

        local_start=$((res_start))
        BAR_OFFSETS=(0x10 0x14)
        offset=${BAR_OFFSETS[$BAR_INDEX]}
        current_hex=$(setpci -s "$bridge_bdf" "$offset.L" 2>/dev/null)
        current=$((16#$current_hex))
        type_bits=$((current & 0xF))
        addr_lower=$((local_start & 0xFFFFFFFF))
        expected=$(( (addr_lower & 0xFFFFFFF0) | type_bits ))

        if [ $current -ne $expected ]; then
            setpci -s "$bridge_bdf" "$offset.L=$(printf '%08x' $expected)" 2>/dev/null
            log "Bridge $bridge_bdf BAR$BAR_INDEX @ $offset: 0x$current_hex -> $(printf '0x%08x' $expected)"
        fi

        if [ $((type_bits & 0x4)) -ne 0 ]; then
            upper=$((local_start >> 32))
            upper_offset=$((offset + 4))
            upper_offset_hex=$(printf "0x%02x" $upper_offset)
            current_upper_hex=$(setpci -s "$bridge_bdf" "$upper_offset_hex.L" 2>/dev/null)
            current_upper=$((16#$current_upper_hex))
            if [ $current_upper -ne $upper ]; then
                setpci -s "$bridge_bdf" "$upper_offset_hex.L=$(printf '%08x' $upper)" 2>/dev/null
                log "Bridge $bridge_bdf BAR$BAR_INDEX upper @ $upper_offset_hex: 0x$current_upper_hex -> $(printf '0x%08x' $upper)"
            fi
            SKIP_NEXT=1
        fi
        BAR_INDEX=$((BAR_INDEX + 1))
    done < <(head -2 "$bridge_path/resource" 2>/dev/null)
done

# Enable Mem+ and BusMaster+ on the GPU
setpci -s "0000:$GPU_ADDR" COMMAND=0006:0006 2>/dev/null

# Program GPU BARs from kernel resource assignments
log "Programming GPU BARs"
BAR_OFFSETS=(0x10 0x14 0x18 0x1c 0x20 0x24)
BAR_INDEX=0
SKIP_NEXT=0
while IFS= read -r res_line; do
    [ $BAR_INDEX -ge 6 ] && break

    if [ $SKIP_NEXT -eq 1 ]; then
        SKIP_NEXT=0
        BAR_INDEX=$((BAR_INDEX + 1))
        continue
    fi

    res_start=$(echo "$res_line" | awk '{print $1}')

    if [ "$res_start" = "0x0000000000000000" ]; then
        BAR_INDEX=$((BAR_INDEX + 1))
        continue
    fi

    local_start=$((res_start))
    offset=${BAR_OFFSETS[$BAR_INDEX]}
    current_hex=$(setpci -s "0000:$GPU_ADDR" "$offset.L" 2>/dev/null)
    current=$((16#$current_hex))
    type_bits=$((current & 0xF))
    addr_lower=$((local_start & 0xFFFFFFFF))
    expected=$(( (addr_lower & 0xFFFFFFF0) | type_bits ))

    if [ $current -ne $expected ]; then
        setpci -s "0000:$GPU_ADDR" "$offset.L=$(printf '%08x' $expected)" 2>/dev/null
        log "  BAR$BAR_INDEX @ $offset: 0x$current_hex -> $(printf '0x%08x' $expected)"
    fi

    # 64-bit BAR: also program upper 32 bits
    if [ $((type_bits & 0x4)) -ne 0 ]; then
        upper=$((local_start >> 32))
        upper_offset=${BAR_OFFSETS[$((BAR_INDEX + 1))]}
        current_upper_hex=$(setpci -s "0000:$GPU_ADDR" "$upper_offset.L" 2>/dev/null)
        current_upper=$((16#$current_upper_hex))
        if [ $current_upper -ne $upper ]; then
            setpci -s "0000:$GPU_ADDR" "$upper_offset.L=$(printf '%08x' $upper)" 2>/dev/null
            log "  BAR$BAR_INDEX upper @ $upper_offset: 0x$current_upper_hex -> $(printf '0x%08x' $upper)"
        fi
        SKIP_NEXT=1
    fi

    BAR_INDEX=$((BAR_INDEX + 1))
done < "$DEV_PATH/resource"

# Verify MMIO is accessible
log "Verifying MMIO access"
IOV_FIXUP_SCRIPT="/usr/local/bin/egpu-clear-iov-register.py"
if [ -x "$IOV_FIXUP_SCRIPT" ]; then
    python3 "$IOV_FIXUP_SCRIPT" "0000:$GPU_ADDR"
    IOV_RC=$?
    if [ $IOV_RC -eq 2 ]; then
        log "ERROR: MMIO still inaccessible after programming"
        # Dump bridge state for debugging
        for bridge_bdf in "${BRIDGES_TO_PROGRAM[@]}"; do
            mem=$(setpci -s "$bridge_bdf" 0x20.L 2>/dev/null)
            pref=$(setpci -s "$bridge_bdf" 0x24.L 2>/dev/null)
            buses=$(setpci -s "$bridge_bdf" 0x18.L 2>/dev/null)
            cmd=$(setpci -s "$bridge_bdf" COMMAND 2>/dev/null)
            log "  DEBUG $bridge_bdf: buses=0x$buses mem=0x$mem pref=0x$pref cmd=0x$cmd"
        done
        exit 1
    elif [ $IOV_RC -eq 0 ]; then
        log "MMIO accessible, IOV register clean"
    fi
else
    log "WARNING: $IOV_FIXUP_SCRIPT not found, skipping MMIO verification"
fi

# Load the driver with Thunderbolt-safe options:
#   rebar=0       — disable Resizable BAR (TB can't provide 16GB address space)
#   runpm=0       — disable runtime PM (TB link instability on suspend)
#   dcdebugmask=0x800 — disable IPS in display controller (prevents DMCUB crash)
log "Loading amdgpu module"
modprobe amdgpu rebar=0 runpm=0 dcdebugmask=0x800

# Wait up to 30s for a DRM render node
for i in $(seq 1 30); do
    for card in /sys/class/drm/card[0-9]*; do
        CARD_VENDOR=$(cat "$card/device/vendor" 2>/dev/null)
        if [ "$CARD_VENDOR" = "0x1002" ]; then
            CARD_NAME=$(basename "$card")
            RENDER_NODE=""
            for rn in /dev/dri/renderD*; do
                RN_BASE=$(basename "$rn")
                RN_NUM=${RN_BASE#renderD}
                if [ -L "/sys/class/drm/$CARD_NAME/device" ] && [ -L "/sys/class/drm/renderD$RN_NUM/device" ]; then
                    CARD_DEV=$(readlink -f "/sys/class/drm/$CARD_NAME/device")
                    RN_DEV=$(readlink -f "/sys/class/drm/renderD$RN_NUM/device")
                    if [ "$CARD_DEV" = "$RN_DEV" ]; then
                        RENDER_NODE="$rn"
                        break
                    fi
                fi
            done
            log "GPU ready: $CARD_NAME ($GPU_ADDR), render node: ${RENDER_NODE:-unknown}"
            exit 0
        fi
    done
    sleep 1
done

log "WARNING: amdgpu loaded but no AMD DRM device appeared within 30s"
exit 1
