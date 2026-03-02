#!/bin/bash
# egpu-disconnect.sh — Gracefully tears down the AMD eGPU.
# Called by egpu-safe-eject (user hotkey) or by udev on dock removal.
#
# CUSTOMIZE THESE for your GPU:
#   AMD_GPU_ID   — lspci vendor:device for your GPU (lspci -nn | grep VGA)
#   AMD_AUDIO_ID — companion audio device (lspci -nn | grep Audio | grep AMD)
AMD_GPU_ID="1002:7590"
AMD_AUDIO_ID="1002:ab40"

log() { logger -t egpu-disconnect "$*"; }

log "Starting eGPU teardown"

# Find GPU and audio companion by vendor:device ID
GPU_ADDR=$(lspci -Dd "$AMD_GPU_ID" -n 2>/dev/null | awk '{print $1}')
AUDIO_ADDR=$(lspci -Dd "$AMD_AUDIO_ID" -n 2>/dev/null | awk '{print $1}')

# Unload amdgpu (modprobe -r handles reverse dependency order)
if lsmod | grep -q "^amdgpu "; then
    log "Unloading amdgpu module"
    if ! modprobe -r amdgpu 2>/dev/null; then
        log "WARNING: amdgpu in use, cannot unload cleanly"
        # Try harder — unbind from PCI device first
        if [ -n "$GPU_ADDR" ] && [ -d "/sys/bus/pci/devices/0000:$GPU_ADDR/driver" ]; then
            log "Attempting driver unbind for $GPU_ADDR"
            echo "0000:$GPU_ADDR" > /sys/bus/pci/drivers/amdgpu/unbind 2>/dev/null
            sleep 1
            modprobe -r amdgpu 2>/dev/null
        fi
    fi
fi

# Remove PCIe devices from kernel's device tree (audio first, then GPU)
for addr in "$AUDIO_ADDR" "$GPU_ADDR"; do
    if [ -n "$addr" ] && [ -d "/sys/bus/pci/devices/0000:$addr" ]; then
        log "Removing PCIe device 0000:$addr"
        echo 1 > "/sys/bus/pci/devices/0000:$addr/remove" 2>/dev/null
    fi
done

log "eGPU teardown complete"
