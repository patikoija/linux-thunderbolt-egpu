#!/usr/bin/env python3
"""
Clear the IOV_FUNC_IDENTIFIER register on an AMD GPU before amdgpu loads.

The amdgpu driver reads mmRCC_IOV_FUNC_IDENTIFIER (dword offset 0x00C5,
byte offset 0x314 from BAR5/rmmio) during early init via RREG32(0x00c5).
If bit 0 is set, the driver thinks the GPU is an SR-IOV Virtual Function
and enters an infinite mailbox loop trying to talk to a nonexistent hypervisor.

On Thunderbolt eGPUs, this register can return 0xFFFFFFFF (device not ready)
or an incorrect value on RDNA4 (Navi 44/48), triggering false VF detection.

This script reads the register and clears bit 0 if set, before the driver loads.

Usage:
  egpu-clear-iov-register.py <pci_address>           # fix mode (default)
  egpu-clear-iov-register.py --diag <pci_address>    # diagnostic: read both offsets

Exit codes:
  0 = success (no fixup needed, or fixup applied)
  1 = error (device not found, permission denied)
  2 = device inaccessible (0xFFFFFFFF)
  3 = register is read-only (write had no effect, kernel patch needed)
"""

import mmap
import os
import struct
import sys

# The CORRECT offset: RREG32(mmRCC_IOV_FUNC_IDENTIFIER) = RREG32(0x00C5)
# Kernel reads at dword offset 0xC5 = byte offset 0x314 from BAR5 (rmmio base)
IOV_DWORD_OFFSET = 0x00C5
IOV_BYTE_OFFSET = IOV_DWORD_OFFSET * 4  # 0x314

# Also read the mailbox ACK register for diagnostics
# xgpu_nv_peek_ack reads RREG8 at NV_MAIBOX_CONTROL_TRN_OFFSET_BYTE (0xE5E * 4 + 2 = 0x397A)
MAILBOX_ACK_BYTE_OFFSET = 0x0E5E * 4  # 0x3978 (dword), ACK byte is at +2

IOV_IS_VF_BIT = 0x1
IOV_ENABLE_BIT = 0x80000000
BAR5_RESOURCE = "resource5"
BAR5_SIZE = 0x80000  # 512KB


def log(msg):
    os.system(f'logger -t egpu-iov-fixup "{msg}"')
    print(msg)


def read_reg32(mm, byte_offset):
    raw = mm[byte_offset:byte_offset + 4]
    return struct.unpack('<I', raw)[0]


def write_reg32(mm, byte_offset, value):
    mm[byte_offset:byte_offset + 4] = struct.pack('<I', value)
    mm.flush()


def open_bar5(pci_addr):
    dev_path = f"/sys/bus/pci/devices/{pci_addr}"
    resource = f"{dev_path}/{BAR5_RESOURCE}"

    if not os.path.exists(dev_path):
        log(f"ERROR: PCI device {pci_addr} not found")
        sys.exit(1)

    # Don't touch real VFs
    if os.path.exists(f"{dev_path}/physfn"):
        log(f"Device {pci_addr} is a real PCI VF (physfn exists), skipping")
        sys.exit(0)

    # Enable Mem+ if not already enabled
    os.system(f"setpci -s {pci_addr} COMMAND=0006:0006")

    if not os.path.exists(resource):
        log(f"ERROR: {resource} not found (BAR5 not assigned)")
        sys.exit(1)

    fd = os.open(resource, os.O_RDWR | os.O_SYNC)
    mm = mmap.mmap(fd, BAR5_SIZE, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
    return fd, mm


def diag_mode(pci_addr):
    """Read registers at multiple offsets for diagnostic purposes."""
    fd, mm = open_bar5(pci_addr)

    log(f"=== Diagnostic read for {pci_addr} ===")

    # The offset the kernel actually uses: RREG32(0x00C5)
    val_c5 = read_reg32(mm, 0x00C5 * 4)
    log(f"RREG32(0x00C5) [byte 0x0314]: 0x{val_c5:08x}  "
        f"{'<-- VF bit SET' if val_c5 & 1 else '(VF bit clear)'}  "
        f"{'ALL-ONES' if val_c5 == 0xFFFFFFFF else ''}")

    # The offset from previous (wrong) script: 0xDE5
    val_de5 = read_reg32(mm, 0x0DE5 * 4)
    log(f"RREG32(0x0DE5) [byte 0x3794]: 0x{val_de5:08x}  (old script offset, for comparison)")

    # Mailbox control register area
    val_mbx = read_reg32(mm, MAILBOX_ACK_BYTE_OFFSET)
    log(f"RREG32(0x0E5E) [byte 0x3978]: 0x{val_mbx:08x}  (mailbox control)")

    # Read a few more registers near 0xC5 for context
    for offset in [0xC3, 0xC4, 0xC5, 0xC6, 0xC7]:
        val = read_reg32(mm, offset * 4)
        marker = " <-- IOV_FUNC_ID" if offset == 0xC5 else ""
        log(f"  RREG32(0x{offset:04X}) = 0x{val:08x}{marker}")

    mm.close()
    os.close(fd)


def fix_mode(pci_addr):
    """Read IOV register and clear VF bit if set."""
    fd, mm = open_bar5(pci_addr)

    val = read_reg32(mm, IOV_BYTE_OFFSET)
    log(f"IOV_FUNC_IDENTIFIER at RREG32(0x{IOV_DWORD_OFFSET:04X}) "
        f"[byte 0x{IOV_BYTE_OFFSET:04x}]: 0x{val:08x}")

    if val == 0xFFFFFFFF:
        log("WARNING: Register reads 0xFFFFFFFF - device MMIO inaccessible")
        log("The PCIe link may not be ready or the BAR is not properly mapped")
        mm.close()
        os.close(fd)
        sys.exit(2)

    if val & IOV_IS_VF_BIT:
        log(f"VF bit (bit 0) is SET — this will cause amdgpu to enter SR-IOV VF mode")
        iov_enabled = "yes" if val & IOV_ENABLE_BIT else "no"
        log(f"IOV_ENABLE (bit 31): {iov_enabled}")
        log(f"PCI subsystem says this is NOT a VF — clearing the register")

        # Try writing 0 to clear VF indication
        write_reg32(mm, IOV_BYTE_OFFSET, 0)

        # Read back to verify
        val2 = read_reg32(mm, IOV_BYTE_OFFSET)
        log(f"After clearing: 0x{val2:08x}")

        if val2 & IOV_IS_VF_BIT:
            log("WARNING: VF bit still set after write — register may be read-only")
            # Try writing just the VF bit clear (preserve other bits)
            write_reg32(mm, IOV_BYTE_OFFSET, val & ~IOV_IS_VF_BIT & ~IOV_ENABLE_BIT)
            val3 = read_reg32(mm, IOV_BYTE_OFFSET)
            log(f"After selective clear: 0x{val3:08x}")

            if val3 & IOV_IS_VF_BIT:
                log("FAILED: Register is read-only, kernel module patch required")
                mm.close()
                os.close(fd)
                sys.exit(3)
            else:
                log("Selective clear worked — VF bit now clear")
        else:
            log("Successfully cleared VF bit — amdgpu should load correctly")
    else:
        log("VF bit is NOT set — no fixup needed, amdgpu should load fine")

    mm.close()
    os.close(fd)
    sys.exit(0)


def main():
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} [--diag] <pci_address>")
        print(f"  e.g. {sys.argv[0]} 0000:26:00.0")
        print(f"       {sys.argv[0]} --diag 0000:26:00.0")
        sys.exit(1)

    diag = False
    pci_addr = sys.argv[-1]

    if "--diag" in sys.argv:
        diag = True

    try:
        if diag:
            diag_mode(pci_addr)
        else:
            fix_mode(pci_addr)
    except PermissionError:
        log("ERROR: Permission denied — run as root")
        sys.exit(1)
    except Exception as e:
        log(f"ERROR: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
