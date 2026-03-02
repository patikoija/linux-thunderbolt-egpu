# Linux Thunderbolt eGPU Management Toolkit

Auto-connect, safe disconnect, and hot-unplug protection for AMD GPUs connected via Thunderbolt on Linux.

## What This Solves

Using an eGPU over Thunderbolt on Linux has several problems that this toolkit addresses:

1. **PCIe bridge registers get zeroed** — Thunderbolt power management can wipe the bus numbers, memory windows, and BARs of the PCIe bridges between your CPU and GPU. The kernel enumerates them at boot, but TB can silently clear them later. `egpu-connect.sh` re-programs the entire bridge chain from kernel sysfs data.

2. **Hot-unplug = hard lock** — If you yank the Thunderbolt cable while amdgpu is loaded, the kernel tries to access MMIO registers on a device that no longer exists. This hangs the CPU. `egpu-safe-eject` gracefully unloads the driver and removes the PCIe device before you disconnect.

3. **amdgpu blocks boot** — If amdgpu auto-loads during early boot while the GPU is in D3cold over Thunderbolt, the SMU communication loop spins forever. The modprobe blacklist prevents this; the connect script loads the driver on-demand after the TB link is ready.

4. **False SR-IOV VF detection** — On RDNA 4 GPUs, the IOV_FUNC_IDENTIFIER register can read back garbage over Thunderbolt, causing amdgpu to think it's a virtual function and enter an infinite mailbox loop. `egpu-clear-iov-register.py` clears this before the driver loads.

## Components

| File | Purpose |
|------|---------|
| `scripts/egpu-connect.sh` | Bridge programming + driver load (called by udev) |
| `scripts/egpu-disconnect.sh` | Driver unload + PCIe device removal |
| `scripts/egpu-safe-eject` | User-facing eject with safety checks + desktop notifications |
| `scripts/egpu-clear-iov-register.py` | Clear false SR-IOV VF bit via MMIO |
| `udev/99-egpu-thunderbolt.rules` | Auto-connect on dock plug, cleanup on unplug |
| `triggerhappy/egpu-eject.conf` | Physical button binding for safe eject |
| `modprobe/blacklist-egpu.conf` | Prevent amdgpu from auto-loading at boot |
| `install.sh` | Copy everything into place |

## Installation

```bash
git clone https://github.com/patikoija/linux-thunderbolt-egpu.git
cd linux-thunderbolt-egpu
sudo ./install.sh
```

Then customize for your hardware (see [Customization](#customization)) and configure [boot parameters](#boot-parameters).

## Boot Parameters

Add these to `GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub`, then run `sudo update-grub`:

```
iommu=pt pcie_aspm=off cma=512M pci=assign-busses,hpbussize=32,hpmemsize=512M,hpiosize=16K amdgpu.runpm=0 amdgpu.gpu_recovery=0 amdgpu.lockup_timeout=60000 dcdebugmask=0x800 split_lock_detect=off
```

### Parameter Reference

| Parameter | Why |
|-----------|-----|
| `iommu=pt` | IOMMU passthrough mode. Required for Thunderbolt PCIe tunneling to work correctly. |
| `pcie_aspm=off` | Disable Active State Power Management. Prevents PCIe link power-state transitions that fail over Thunderbolt. |
| `cma=512M` | Reserve 512MB contiguous memory for large BAR allocations. |
| `pci=assign-busses,hpbussize=32,hpmemsize=512M,hpiosize=16K` | Pre-allocate hotplug resources. Without this, the kernel may not reserve enough bus numbers or memory space for the TB-attached GPU. |
| `amdgpu.runpm=0` | Disable runtime power management for amdgpu. TB link can't reliably handle GPU power state transitions. |
| `amdgpu.gpu_recovery=0` | **Critical.** Disable GPU reset. GPU reset over Thunderbolt fails catastrophically — the PCIe hot-reset doesn't work through TB bridges, leaving the link in a bad state where any MMIO access hangs the CPU. |
| `amdgpu.lockup_timeout=60000` | Give the GPU 60 seconds to recover from transient stalls before declaring a timeout. Default (10s) is too aggressive for TB latency. |
| `dcdebugmask=0x800` | Disable IPS (Idle Power Save) in the display controller. Prevents DMCUB firmware crash on Navi 48 / DCN 4.0.1. |
| `split_lock_detect=off` | Disable split-lock detection traps. Windows game threads under Proton trigger these constantly, causing performance issues and log spam. |

### amdgpu Module Load Options

These are passed by `egpu-connect.sh` when loading the driver:

| Option | Why |
|--------|-----|
| `rebar=0` | Disable Resizable BAR. Thunderbolt can't provide the 16GB+ address space that ReBAR requests. |
| `runpm=0` | Also passed at module load (belt-and-suspenders with the boot parameter). |
| `dcdebugmask=0x800` | Also at module load to ensure IPS stays disabled. |

## Customization

### GPU PCI IDs

The default PCI IDs are for an AMD Radeon RX 9070 XT (RDNA 4):
- GPU: `1002:7590`
- Audio: `1002:ab40`

Find yours:
```bash
lspci -nn | grep -i vga     # GPU vendor:device
lspci -nn | grep -i audio | grep -i amd   # Audio companion
```

Update `AMD_GPU_ID` and `AMD_AUDIO_ID` in:
- `scripts/egpu-connect.sh`
- `scripts/egpu-disconnect.sh`
- `scripts/egpu-safe-eject`

### Thunderbolt Root Port

The default TB root port is `0000:00:07.1`. Find yours:
```bash
lspci -tv   # Look for the Thunderbolt controller's downstream port
# Or trace from sysfs:
ls /sys/bus/thunderbolt/devices/
readlink -f /sys/bus/pci/devices/0000:YOUR_GPU_ADDR
```

Update `TB_ROOT` in `scripts/egpu-connect.sh`.

### Dock Name and TB Route

Find your dock's Thunderbolt device name:
```bash
cat /sys/bus/thunderbolt/devices/*/device_name
```

Find your dock's TB route:
```bash
ls /sys/bus/thunderbolt/devices/
# Look for entries like "0-3" (domain-port)
```

Update in `udev/99-egpu-thunderbolt.rules`:
- `ATTR{device_name}=="YOUR_DOCK_NAME"` on the add rule
- `KERNEL=="YOUR_ROUTE"` on the remove rule

### Physical Eject Button

If your laptop/dock has a programmable button, find its key name:
```bash
thd --dump /dev/input/event*
# Press the button and note the key name
```

Update `KEY_PROG2` in `triggerhappy/egpu-eject.conf`.

## How It Works

### Connect Flow (dock plugged in)

1. Thunderbolt subsystem detects dock → udev fires `egpu-connect.sh`
2. Script waits for TB link to stabilize (5s)
3. Finds GPU on PCI bus (with rescan fallback)
4. Discovers the PCIe bridge chain from sysfs device path
5. Programs each bridge sequentially (bus numbers → memory windows → command registers)
6. Programs GPU BARs from kernel resource assignments
7. Clears IOV register if needed (false SR-IOV VF detection)
8. Loads amdgpu with TB-safe options
9. Waits for DRM render node to appear

### Safe Eject Flow (user disconnecting)

1. User presses physical button / runs `egpu-safe-eject`
2. Checks for active displays on GPU (warns if found)
3. Checks if amdgpu is in use by applications
4. Calls `egpu-disconnect.sh`:
   - Unloads amdgpu module
   - Removes PCIe devices from kernel device tree
5. Desktop notification: "Safe to disconnect"

### Why Hot-Unplug Crashes

When you physically disconnect a Thunderbolt device, the PCIe bus segment vanishes instantly. If the kernel (or any userspace process via mmap'd BARs) tries to read an MMIO register on the now-absent device, the CPU issues a PCIe memory read transaction that never completes. On x86, this results in a **Machine Check Exception** or an unrecoverable CPU hang — the core that issued the read simply stops.

This is not an amdgpu bug. It's fundamental to how PCIe works: MMIO reads to non-existent devices have undefined behavior. The safe-eject script prevents this by removing the device from the kernel's view before the cable is pulled.

## Known RDNA 4 (GFX12) Bugs

If you're using an RDNA 4 GPU (RX 9070 series), be aware of these issues:

1. **HiZ/HiS hardware bug** — Random GPU hangs during 3D rendering. Mesa 25.0.2+ has a workaround (BOTTOM_OF_PIPE_TS after draws). Nuclear option: `RADV_PERFTEST=nohiz` disables HiZ entirely.

2. **DXVK GPL broken on RDNA 4** — `VK_EXT_graphics_pipeline_library` causes shader compilation issues. Fix: create a DXVK config with `dxvk.enableGraphicsPipelineLibrary = False`.

3. **Ring reset fails on GFX12** — Firmware can't recover from hung shaders. This is why `gpu_recovery=0` is mandatory — letting the driver attempt a reset over Thunderbolt causes a cascade failure.

4. **TB eGPU + GPU reset = cascade failure** — GPU reset requires PCIe hot-reset, which doesn't work through Thunderbolt bridges. The failed reset leaves the PCIe link corrupted, and subsequent MMIO accesses hang the CPU.

5. **Game exit crash** (open bug) — Vulkan teardown on game exit can stall the GFX ring, triggering DMCUB errors and cascading timeouts. The system survives (thanks to `gpu_recovery=0`) but the display is lost, requiring a reboot.

## Tested Hardware

- **GPU**: RDNA 4 AMD Radeon via Thunderbolt 4/5 dock
- **Dock**: Thunderbolt 5 dock with PCIe tunneling
- **Laptop**: Intel-based laptop with Thunderbolt 4
- **Kernel**: 6.17.x
- **Mesa**: 25.2.x+
- **Desktop**: KDE Plasma 6

The bridge programming approach should work with any Thunderbolt-attached PCIe GPU. The IOV fixup and RDNA 4-specific workarounds are AMD-specific.

## Dependencies

- `setpci` / `lspci` (pciutils)
- `python3` (for IOV register script)
- `triggerhappy` (optional, for physical button)
- `notify-send` (optional, for desktop notifications)

## License

MIT
