# OpenWrt for Ruijie Reyee RG-EW3000GX

[![Build OpenWrt](https://github.com/bachlv/openwrt-ew3000gx/actions/workflows/build.yml/badge.svg)](https://github.com/bachlv/openwrt-ew3000gx/actions/workflows/build.yml)
[![Latest Release](https://img.shields.io/github/v/release/bachlv/openwrt-ew3000gx)](https://github.com/bachlv/openwrt-ew3000gx/releases)
[![License: GPL-2.0-only](https://img.shields.io/badge/License-GPL--2.0--only-blue.svg)](LICENSE)

Board support, Device Tree Source (DTS), automated GitHub Actions firmware builds (tracking the latest stable OpenWrt release), and a step-by-step UART flashing guide for the **Ruijie Reyee RG-EW3000GX** (**single-FIP, `ubi @ 0x680000` variant**).

> [!WARNING]
> **Hardware Compatibility — Read Before Flashing**
>
> This firmware is **ONLY** for the **Ruijie Reyee RG-EW3000GX** hardware revision with a **single `FIP` partition** and **`ubi` starting at `0x680000`** (`size 0x7180000`) on a **Winbond W25N01KV 128 MiB SPI-NAND**.
>
> It is **NOT** compatible with:
> - **RG-EW3000GX PRO** (different PCB / hardware)
> - **Dual-FIP / dual-firmware** revisions (e.g. `FIP_bak` or `firmware` / `firmware1` layouts)
>
> Always verify your router's exact partition table over UART before writing anything to flash (see [Verify Partition Layout](#step-3-interrupt-u-boot-and-verify-partition-layout)). Flashing onto an incompatible variant can brick your device.

---

## Hardware Specifications

| Component | Details |
| --- | --- |
| **Model** | Ruijie Reyee RG-EW3000GX (single-FIP, `ubi @ 0x680000`) |
| **SoC** | MediaTek MT7981B (Filogic 820, dual-core ARM Cortex-A53 @ 1.3 GHz) |
| **Ethernet Switch** | MediaTek MT7531AE (2500base-x CPU port; reset `GPIO 39` `GBE_RESET`, IRQ `GPIO 38`) |
| **Ethernet Ports** | 5× Gigabit Ethernet (1× WAN + 4× LAN: `wan`, `lan1`–`lan4`) |
| **RAM** | 256 MiB DDR3 (`0x40000000`, size `0x10000000`) |
| **Flash** | Winbond W25N01KV 128 MiB SPI-NAND (2048 B page, 128 KiB block, NMBM 64 B OOB) |
| **Wi-Fi** | AX3000 Wi-Fi 6 (MT7981B + internal FEM MT7976C, 5 external antennas, 2.4 GHz 2×2 + 5 GHz 2×2 160 MHz; open-source `mt76`) |
| **Buttons** | Reset (`GPIO 1`, active-low), Mesh (`GPIO 0`, active-low) |
| **LEDs** | Status Green (`GPIO 6`, active-low: boot/running), Status Red (`GPIO 13`, active-low: failsafe/upgrade), Mesh Green (`GPIO 5`, active-low: WAN link/tx/rx) |
| **UART Serial** | 3.3V TTL, `115200 8N1` (`uart0`) |
| **MAC Allocation** | Base `ethaddr` read from `product_info` (`mtd4`); WAN = `+0`, LAN = `+1`, 2.4 GHz (`phy0`) = `+2`, 5 GHz (`phy1`) = `+3` |

Example MAC derivation (using RFC 7042 documentation addresses): if `product_info` contains `ethaddr=00:00:5E:00:53:01`, OpenWrt assigns WAN `00:00:5E:00:53:01`, LAN `00:00:5E:00:53:02`, `phy0` (2.4 GHz) `00:00:5E:00:53:03`, and `phy1` (5 GHz) `00:00:5E:00:53:04`.

### MTD Partition Table

| MTD | Label | Offset | Size | Flags | Purpose |
| --- | --- | --- | --- | --- | --- |
| `mtd0` | `BL2` | `0x000000` | `0x100000` (1 MiB) | Read-only | Stock MediaTek preloader (untouched) |
| `mtd1` | `u-boot-env` | `0x100000` | `0x080000` (512 KiB) | Read-write | Stock U-Boot environment (untouched) |
| `mtd2` | `Factory` | `0x180000` | `0x200000` (2 MiB) | Read-only | Unique Wi-Fi EEPROM calibration (`0x0`–`0x1000`) |
| `mtd3` | `FIP` | `0x380000` | `0x200000` (2 MiB) | Read-only | Stock ATF BL31 + U-Boot (untouched) |
| `mtd4` | `product_info` | `0x580000` | `0x080000` (512 KiB) | Read-only | Device metadata & ASCII `ethaddr` MAC |
| `mtd5` | `kdump` | `0x600000` | `0x080000` (512 KiB) | Read-only | Stock crash dump region |
| `mtd6` | `ubi` | `0x680000` | `0x7180000` (~113.5 MiB) | Read-write | OpenWrt kernel + rootfs + overlay (UBI) |

---

## Flashing Guide (Stock ReyeeOS to OpenWrt)

Stock `BL2` and `FIP` (U-Boot) are **never overwritten**. You only need UART serial once for the initial install; all future OpenWrt upgrades work directly via `sysupgrade` or LuCI.

### What You Need

- A **3.3V USB-to-TTL UART adapter** (e.g. CP2102, FT232RL, or CH340G set to **3.3V**) and jumper wires
- An Ethernet cable connecting your PC to one of the router's **LAN** ports (`lan1`–`lan4`)
- A TFTP server on your PC (e.g. `tftpd64` on Windows, `dnsmasq` / `atftpd` on Linux, or Python TFTP server)
- Serial terminal software (`screen`, `minicom`, `picocom`, or PuTTY)

### Step 1: Download Prebuilt Firmware

Download the latest release assets from [GitHub Releases](https://github.com/bachlv/openwrt-ew3000gx/releases) (or from a workflow run in [Actions](https://github.com/bachlv/openwrt-ew3000gx/actions)):

- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-initramfs-kernel.bin` (RAM-boot image)
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-squashfs-sysupgrade.bin` (permanent flash image)
- `SHA256SUMS`

Verify checksums before proceeding:

```sh
sha256sum -c SHA256SUMS
```

### Step 2: Connect UART Serial

> [!CAUTION]
> **NEVER connect the VCC / 3.3V / 5V pin** on your USB-TTL adapter to the router! Power the router using its own DC power adapter only, and connect **GND**, **TX**, and **RX** exclusively. Connecting VCC can damage the SoC or your adapter.

1. Open the router enclosure and locate the 4-pin UART header on the PCB (typically labeled `GND`, `TX`, `RX`, `3V3`/`VCC`).
2. Wire your **3.3V** USB-TTL adapter with TX/RX crossed:
   - Adapter **GND** → Router **GND**
   - Adapter **RX** → Router **TX**
   - Adapter **TX** → Router **RX**
   - Adapter **VCC** → **Do NOT connect**
3. Open a serial console at **`115200 8N1`** (no flow control):
   ```sh
   # Linux
   picocom -b 115200 /dev/ttyUSB0
   # macOS
   screen /dev/cu.usbserial-* 115200
   ```

### Step 3: Interrupt U-Boot and Verify Partition Layout

1. Connect your PC's Ethernet port to a **LAN** port on the router and assign your PC a static IPv4 address:
   - IP address: `192.168.1.2`
   - Netmask: `255.255.255.0` (`/24`)
2. Start your TFTP server serving the directory that contains `openwrt-*-ruijie_rg-ew3000gx-initramfs-kernel.bin` (for convenience, you may copy/rename it in the TFTP directory to `ew3000gx-initramfs.bin`).
3. Power on the router while watching the serial console. Interrupt the boot menu / press a key when prompted to drop to the **`MT7981>`** U-Boot prompt.
4. **Verify your hardware variant before doing anything else**:
   ```text
   MT7981> mtdparts
   MT7981> printenv
   ```
   Confirm in the U-Boot boot log / `mtdparts` output that:
   - SPI-NAND is **128 MiB** (e.g. Winbond W25N01KV) with NMBM active
   - There is a **single `FIP`** partition (`0x380000`, size `0x200000`)
   - `ubi` starts at **`0x680000`** with size **`0x7180000`**
   - If your partition layout differs (dual `FIP`, `firmware`/`firmware1`, or different `ubi` offset), **STOP** — do not flash this firmware.

### Step 4: RAM-Boot OpenWrt Initramfs (Zero Flash Writes)

From the `MT7981>` prompt, set the network addresses and load the initramfs image purely into RAM:

```text
MT7981> setenv ipaddr 192.168.1.1
MT7981> setenv serverip 192.168.1.2
MT7981> tftpboot 0x46000000 ew3000gx-initramfs.bin
MT7981> bootm 0x46000000
```

OpenWrt will boot from RAM in ~20 seconds without modifying your flash. Verify the partition layout from the serial console or SSH (`ssh root@192.168.1.1`):

```sh
cat /proc/mtd
```

Expected output:

```text
dev:    size   erasesize  name
mtd0: 00100000 00020000 "BL2"
mtd1: 00080000 00020000 "u-boot-env"
mtd2: 00200000 00020000 "Factory"
mtd3: 00200000 00020000 "FIP"
mtd4: 00080000 00020000 "product_info"
mtd5: 00080000 00020000 "kdump"
mtd6: 07180000 00020000 "ubi"
```

Also verify `dmesg | grep -iE 'nmbm|mt7531|mt798x'` shows NMBM attached cleanly, the MT7531 switch initialized without GPIO conflicts, and Wi-Fi (`mt798x-wmac`) probed cleanly.

### Step 5: Mandatory Full Stock Flash Backup (Before Flashing!)

> [!IMPORTANT]
> **Back up EVERY partition (`mtd0` through `mtd6`) to your PC before running `sysupgrade`.**
> `mtd2` (`Factory`) contains your unit's unique Wi-Fi RF calibration EEPROM, and `mtd4` (`product_info`) contains your unit's MAC address. They cannot be recreated from another router.

Run on your **PC** (while the router is running the RAM-booted initramfs at `192.168.1.1`):

```sh
mkdir -p ew3000gx-stock-backup && cd ew3000gx-stock-backup

for entry in \
  "mtd0:BL2" \
  "mtd1:u-boot-env" \
  "mtd2:Factory" \
  "mtd3:FIP" \
  "mtd4:product_info" \
  "mtd5:kdump" \
  "mtd6:ubi"; do
  dev="${entry%%:*}"
  name="${entry##*:}"
  echo "Backing up /dev/${dev} (${name})..."
  ssh root@192.168.1.1 "cat /dev/${dev}ro" > "${dev}-${name}.bin"
done

ls -lh *.bin
sha256sum *.bin > SHA256SUMS.backup
```

Verify that every file is non-empty and matches the expected size (`mtd0` = 1 MiB, `mtd1` = 512 KiB, `mtd2` = 2 MiB, `mtd3` = 2 MiB, `mtd4` = 512 KiB, `mtd5` = 512 KiB, `mtd6` = ~113.5 MiB), and keep this backup in a safe place off the router.

### Step 6: Permanently Flash OpenWrt (`sysupgrade`)

Copy the `squashfs-sysupgrade.bin` image to `/tmp/` on the router and flash it:

```sh
# On your PC:
scp -O openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-squashfs-sysupgrade.bin \
  root@192.168.1.1:/tmp/sysupgrade.bin

# On the router (via SSH or serial):
sha256sum /tmp/sysupgrade.bin
sysupgrade -n /tmp/sysupgrade.bin
```

*(Alternatively, open `https://192.168.1.1` in your browser while in initramfs and flash via **System → Backup / Flash Firmware → Flash image**, unchecking "Keep settings".)*

The router will write OpenWrt to `ubi` (`mtd6`), leave stock `BL2`, `u-boot-env`, `Factory`, `FIP`, `product_info`, and `kdump` untouched, and reboot into permanent OpenWrt.

Once installed, you can disconnect UART and reassemble the case. All future OpenWrt upgrades use normal `sysupgrade` or LuCI.

### Step 7: Post-Flash First-Boot Setup

1. Change your PC's Ethernet interface back to **DHCP** (automatic IP).
2. Connect to LuCI at **`https://192.168.1.1`** (accept the self-signed HTTPS certificate) or via `ssh root@192.168.1.1`.
3. **Set a strong `root` password** immediately (**System → Administration**, or `passwd` over SSH).
4. **Configure Wi-Fi Country Code before enabling Wi-Fi**:
   - Go to **Network → Wireless** → Edit each radio (`radio0` 2.4 GHz and `radio1` 5 GHz) → **Advanced Settings → Country Code** → select your country.
   - Setting the country code is required before enabling 5 GHz high-power, 160 MHz width, or DFS channels.
   - Configure your SSID, select **WPA2-PSK/WPA3-SAE Mixed Mode** (or **WPA3-SAE**), set a passphrase, and enable both radios.

### Step 8: Recovery, Failsafe Mode, and Restoring Stock ReyeeOS

#### OpenWrt Failsafe Mode
If you lock yourself out of OpenWrt configuration:
1. Set your PC static IP to `192.168.1.2/24` on a LAN port.
2. Power on the router and press the **Reset** button repeatedly as soon as the status LED starts blinking rapidly (or press `f` + `Enter` on UART when prompted).
3. SSH into `root@192.168.1.1` (no password in failsafe), then run `mount_root` to repair config or `firstboot -y && reboot` to reset to defaults.

#### Re-booting Initramfs Over UART/TFTP
Because stock U-Boot in `FIP` is never modified, you can always repeat [Step 4](#step-4-ram-boot-openwrt-initramfs-zero-flash-writes) to TFTP-boot OpenWrt initramfs and re-flash `sysupgrade.bin`.

#### Restoring Stock ReyeeOS from Backup
1. RAM-boot OpenWrt initramfs using [Step 4](#step-4-ram-boot-openwrt-initramfs-zero-flash-writes).
2. Transfer your backed-up `mtd6-ubi.bin` to the router (note: `/tmp` is in RAM, and the router has 256 MiB RAM, so streaming directly over SSH avoids running out of tmpfs):
   ```sh
   # On your PC — verify your backup checksum first:
   sha256sum -c SHA256SUMS.backup

   # Detach UBI on mtd6, then stream stock mtd6-ubi.bin directly to flash:
   ssh root@192.168.1.1 "ubidetach -m 6 2>/dev/null || true; mtd erase ubi"
   cat mtd6-ubi.bin | ssh root@192.168.1.1 "mtd write - ubi"
   ssh root@192.168.1.1 "reboot"
   ```
   Do **not** write `BL2`, `Factory`, `FIP`, or `product_info` unless they were damaged; stock `BL2`/`FIP` are already intact.

---

## Automated Builds & Building Locally

### GitHub Actions Workflow

[`.github/workflows/build.yml`](.github/workflows/build.yml) automatically builds and verifies firmware against the latest stable OpenWrt release tag:

- **Weekly schedule** (Mondays 04:00 UTC): resolves the newest stable OpenWrt tag (excluding `-rc` pre-releases) and builds + publishes a GitHub Release (`openwrt-vXX.YY.Z`) only if that release does not exist yet.
- **Manual run** (`workflow_dispatch`): choose `openwrt_version` (default `latest`, or a specific tag/branch like `v25.12.7`) and toggle `publish_release`.
- **Push to `main`**: runs a verification build and uploads workflow artifacts whenever `dts/`, `scripts/`, `config.seed`, or the workflow change.
- **Self-verifying CI**: after compiling, the workflow checks `dumpimage -l`, verifies `CONFIG_RD_XZ=y` inside `kernel-1`, verifies XZ magic bytes on `initrd-1`, decompiles the embedded DTB to assert GPIO 39 `GBE_RESET`, `mediatek,bmt-mtd-overridden-oobsize = <64>`, and `ubi @ 0x680000`, and publishes `SHA256SUMS`.

> [!NOTE]
> **Kernel Vermagic Note**: Firmware built from source by GitHub Actions (or locally) has a build-specific kernel vermagic, so installing additional `kmod-*` packages from upstream `downloads.openwrt.org` will fail vermagic checks. To include extra kernel modules, add them to [`config.seed`](config.seed) and rebuild. (If you require 100% upstream `kmod-*` repository vermagic compatibility, assemble the sysupgrade image using the official OpenWrt `mediatek/filogic` ImageBuilder with the compiled `mt7981b-ruijie-rg-ew3000gx.dtb` and patched base-files overlay.)

### Building Locally

Prerequisites: a Linux x86_64 host with standard [OpenWrt build dependencies](https://openwrt.org/docs/guide-developer/toolchain/install-buildsystem) and Python 3.

```sh
git clone https://github.com/bachlv/openwrt-ew3000gx.git
cd openwrt-ew3000gx

# Pick the latest stable OpenWrt tag (or set e.g. OPENWRT_TAG=v25.12.7)
OPENWRT_TAG="$(git ls-remote --tags --refs https://github.com/openwrt/openwrt.git 'v[0-9]*.[0-9]*.[0-9]*' \
  | awk -F/ '{print $NF}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)"

git clone --depth 1 --branch "$OPENWRT_TAG" https://github.com/openwrt/openwrt.git openwrt
cd openwrt
./scripts/feeds update -a
./scripts/feeds install -a

# Apply DTS and board integration (idempotent, anchor-based)
python3 ../scripts/apply-board.py .

# Configure and build
cp ../config.seed .config
make defconfig
make download -j8
make -j"$(nproc)"
```

Built images will be in `openwrt/bin/targets/mediatek/filogic/`:
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-initramfs-kernel.bin`
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-squashfs-sysupgrade.bin`
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx.manifest`

---

## Technical Notes

Key hardware-verified fixes included in [`dts/mt7981b-ruijie-rg-ew3000gx.dts`](dts/mt7981b-ruijie-rg-ew3000gx.dts), [`scripts/apply-board.py`](scripts/apply-board.py), and [`config.seed`](config.seed):

1. **MT7531 Switch Reset GPIO 39 (`GBE_RESET`) instead of GPIO 54 (`WF_HB8`)**:
   In Linux 6.12+, `mt7981b.dtsi` assigns `pinctrl-0 = <&wifi_dbdc_pins>` (`wf0_mode1`, pins 40–56 including pin 54 = `WF_HB8`) to `wifi@18000000`. Assigning GPIO 54 to `switch@1f` triggers a `pinctrl_moore` pin conflict and causes `mt798x-wmac` to time out or panic on probe. Stock U-Boot's FDT uses `reset-gpios = <&pio 39 GPIO_ACTIVE_HIGH>` (`0x27`, `GBE_RESET`), matching upstream MT7981B + MT7531 OpenWrt boards and freeing pin 54 for Wi-Fi.
2. **NMBM 64-Byte OOB Override (`mediatek,bmt-mtd-overridden-oobsize = <64>`)**:
   The Winbond W25N01KV SPI-NAND exposes 96-byte OOB to Linux, whereas stock MediaTek U-Boot initializes its NMBM mapping table using a 64-byte spare size. Setting `mediatek,nmbm;` and `mediatek,bmt-mtd-overridden-oobsize = <64>;` ensures Linux attaches cleanly to stock NMBM without geometry mismatch.
3. **Separate XZ-Compressed Initramfs (`CONFIG_RD_XZ=y`)**:
   MediaTek Filogic FIT images package a separate `initrd-1` ramdisk node. Setting `CONFIG_TARGET_ROOTFS_INITRAMFS_SEPARATE=y` and `CONFIG_TARGET_INITRAMFS_COMPRESSION_XZ=y` in `config.seed` compresses `initrd-1` with `xz --check=crc32` and enables `CONFIG_RD_XZ=y` in the initramfs kernel so `bootm 0x46000000` boots cleanly.
4. **FIT Configuration Name (`config@ruijie_ew3000gxi_gsw`)**:
   Defined via `DEVICE_DTS_CONFIG := config@ruijie_ew3000gxi_gsw` in `filogic.mk` to match stock Ruijie U-Boot expectations.
5. **No `/etc/fw_env.config`**:
   `/etc/fw_env.config` is intentionally omitted so OpenWrt's `99_fwenv-store-ethaddr.sh` does not modify stock `u-boot-env`. Any benign preinit log line (`Cannot parse config file /etc/fw_env.config`) is harmless.

---

## Repository Layout

```text
.
├── .github/workflows/build.yml       # Automated OpenWrt build, verification & release workflow
├── dts/mt7981b-ruijie-rg-ew3000gx.dts # Verified Linux/OpenWrt Device Tree Source
├── scripts/apply-board.py            # Resilient, idempotent OpenWrt board patcher
├── config.seed                       # OpenWrt build configuration (LuCI+TLS, WPA3, mt76, XZ initramfs)
├── LICENSE                           # GPL-2.0-only
└── README.md                         # Hardware specs, flashing guide & technical notes
```

## License

Licensed under the [GNU General Public License v2.0 only](LICENSE) (`GPL-2.0-only`). The DTS file is dual-licensed `(GPL-2.0 OR MIT)` matching upstream OpenWrt / Linux kernel conventions.
