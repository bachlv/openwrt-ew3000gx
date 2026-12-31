# OpenWrt for Ruijie Reyee RG-EW3000GX & RG-EW3000GX PRO

[![Build OpenWrt](https://github.com/bachlv/openwrt-ew3000gx/actions/workflows/build.yml/badge.svg)](https://github.com/bachlv/openwrt-ew3000gx/actions/workflows/build.yml)
[![Latest Release](https://img.shields.io/github/v/release/bachlv/openwrt-ew3000gx)](https://github.com/bachlv/openwrt-ew3000gx/releases)
[![License: GPL-2.0-only](https://img.shields.io/badge/License-GPL--2.0--only-blue.svg)](LICENSE)

Official-OpenWrt board support (`openwrt-25.12` / latest stable release), verified Device Tree Sources (DTS), static reference patches, an idempotent anchor-based patcher, automated GitHub Actions firmware builds, and a complete UART flashing & recovery guide for both:

- **Ruijie Reyee RG-EW3000GX** — single-FIP layout (`ubi @ 0x680000`, `size 0x7180000`)
- **Ruijie Reyee RG-EW3000GX PRO** — dual-FIP / dual-firmware layout (`ubi @ 0x880000`, `size 0x2280000`)

> [!WARNING]
> **Hardware Compatibility — Do NOT Cross-Flash!**
>
> Although both models share the MediaTek MT7981B + MT7531AE platform and Winbond W25N01KV 128 MiB SPI-NAND, their flash partition layouts and RF front-ends are **not** interchangeable:
>
> - **`ruijie_rg-ew3000gx`**: ONLY for the standard **RG-EW3000GX** with a **single `FIP`** (`0x380000`), `product_info @ 0x580000`, and `ubi @ 0x680000` (`0x7180000`).
> - **`ruijie_rg-ew3000gx-pro`**: ONLY for the **RG-EW3000GX PRO** with **dual FIP (`FIP` + `FIP2`)**, `product_info @ 0x780000`, and slot 1 `firmware`/`ubi @ 0x880000` (`0x2280000`), plus `firmware2` and `backup`.
>
> Always verify your exact `mtdparts` layout over UART before writing anything to flash (see [Step 3](#step-3-interrupt-u-boot-verify-partition-layout-and-pro-dual-image-guard)). Flashing the wrong variant can brick your router.

---

## Model Comparison & Hardware Specifications

### Shared Hardware

| Component | Details |
| --- | --- |
| **SoC** | MediaTek MT7981B (Filogic 820, dual-core ARM Cortex-A53 @ 1.3 GHz) |
| **Ethernet Switch** | MediaTek MT7531AE (`2500base-x` CPU port; reset `GPIO 39` `GBE_RESET`, IRQ `GPIO 38`) |
| **Ethernet Ports** | 5× Gigabit Ethernet (1× WAN + 4× LAN: `wan`, `lan1`–`lan4`) |
| **RAM** | 256 MiB DDR3 (`0x40000000`, size `0x10000000`) |
| **Flash** | Winbond W25N01KV 128 MiB SPI-NAND (2048 B page, 128 KiB block, NMBM 64 B OOB) |
| **Buttons** | Reset (`GPIO 1`, active-low), Mesh (`GPIO 0`, active-low) |
| **LEDs** | Status Green (`GPIO 6`, active-low: boot/running), Status Red (`GPIO 13`, active-low: failsafe/upgrade), Mesh Green (`GPIO 5`, active-low: WAN link/tx/rx) |
| **UART Serial** | 3.3V TTL, `115200 8N1` (`uart0`) |
| **Wi-Fi Driver** | Open-source `mt76` (`kmod-mt7915e`, `kmod-mt7981-firmware`, `mt7981-wo-firmware`) |
| **MAC Allocation** | Base `ethaddr` read from `product_info`; WAN = `+0`, LAN = `+1`, 2.4 GHz (`phy0`) = `+2`, 5 GHz (`phy1`) = `+3` |

Example MAC derivation (using RFC 7042 documentation addresses): if `product_info` contains `ethaddr=00:00:5E:00:53:01`, OpenWrt assigns WAN `00:00:5E:00:53:01`, LAN `00:00:5E:00:53:02`, `phy0` (2.4 GHz) `00:00:5E:00:53:03`, and `phy1` (5 GHz) `00:00:5E:00:53:04`.

### Key Differences (RG-EW3000GX vs RG-EW3000GX PRO)

| Feature | RG-EW3000GX (Standard) | RG-EW3000GX PRO |
| --- | --- | --- |
| **OpenWrt Device Profile** | `ruijie_rg-ew3000gx` | `ruijie_rg-ew3000gx-pro` |
| **DT Compatible** | `ruijie,rg-ew3000gx` | `ruijie,rg-ew3000gx-pro` |
| **RF Front-End (Wi-Fi 6 AX3000)** | Internal FEM (`MT7976C`), 5 external antennas | **5× external FEMs** (higher TX power / sensitivity), 5 external antennas |
| **Bootloader Layout** | Single `FIP` (`0x380000`) | Dual `FIP` (`FIP @ 0x380000`, `FIP2 @ 0x580000`) |
| **Stock Firmware Slots** | Single `ubi` (`0x680000`) | Dual-image `firmware` + `firmware2` + `backup` |
| **`product_info` Partition** | `mtd4` @ `0x580000` (512 KiB) | `mtd5` @ `0x780000` (512 KiB) |
| **OpenWrt `ubi` Partition** | `mtd6` @ `0x680000`, size `0x7180000` (~113.5 MiB) | `mtd7` @ `0x880000`, size `0x2280000` (~34.5 MiB / 35328 KiB) |
| **U-Boot `u-boot-env` in DTS** | `mtd1` @ `0x100000` | `mtd1` @ `0x100000` (`read-only`) |
| **FIT Default Configuration** | `config@ruijie_ew3000gxi_gsw` | `config-1` |
| **Dual-Image U-Boot Guard** | Not needed | Requires `ap_upgrade=0` & `ap_upgrade_max=99999999` in U-Boot env |

### MTD Partition Tables

#### Ruijie RG-EW3000GX (Single-FIP — 7 Partitions)

| MTD | Label | Offset | Size | Flags | Purpose |
| --- | --- | --- | --- | --- | --- |
| `mtd0` | `BL2` | `0x000000` | `0x100000` (1 MiB) | Read-only | Stock MediaTek preloader (untouched) |
| `mtd1` | `u-boot-env` | `0x100000` | `0x080000` (512 KiB) | Read-write | Stock U-Boot environment (untouched) |
| `mtd2` | `Factory` | `0x180000` | `0x200000` (2 MiB) | Read-only | Unique Wi-Fi EEPROM calibration (`0x0`–`0x1000`) |
| `mtd3` | `FIP` | `0x380000` | `0x200000` (2 MiB) | Read-only | Stock ATF BL31 + U-Boot (untouched) |
| `mtd4` | `product_info` | `0x580000` | `0x080000` (512 KiB) | Read-only | Device metadata & ASCII `ethaddr` MAC |
| `mtd5` | `kdump` | `0x600000` | `0x080000` (512 KiB) | Read-only | Stock crash dump region |
| `mtd6` | `ubi` | `0x680000` | `0x7180000` (~113.5 MiB) | Read-write | OpenWrt kernel + rootfs + overlay (UBI) |

#### Ruijie RG-EW3000GX PRO (Dual-FIP / Dual-Firmware — 10 Partitions)

| MTD | Label (OpenWrt) | Stock U-Boot Name | Offset | Size | Flags | Purpose |
| --- | --- | --- | --- | --- | --- | --- |
| `mtd0` | `BL2` | `bl2` | `0x000000` | `0x100000` (1 MiB) | Read-only | Stock MediaTek preloader (untouched) |
| `mtd1` | `u-boot-env` | `u-boot-env` | `0x100000` | `0x080000` (512 KiB) | Read-only | Stock U-Boot environment (set `ap_upgrade_max` in U-Boot) |
| `mtd2` | `Factory` | `factory` | `0x180000` | `0x200000` (2 MiB) | Read-only | Unique Wi-Fi EEPROM calibration (`0x0`–`0x1000`) |
| `mtd3` | `FIP` | `fip` | `0x380000` | `0x200000` (2 MiB) | Read-only | Primary ATF BL31 + U-Boot (untouched) |
| `mtd4` | `FIP2` | `fip2` | `0x580000` | `0x200000` (2 MiB) | Read-only | Secondary ATF BL31 + U-Boot (untouched) |
| `mtd5` | `product_info` | `product_info` | `0x780000` | `0x080000` (512 KiB) | Read-only | Device metadata & ASCII `ethaddr` MAC |
| `mtd6` | `kdump` | `kdump` | `0x800000` | `0x080000` (512 KiB) | Read-only | Stock crash dump region |
| `mtd7` | `ubi` | `firmware` | `0x880000` | `0x2280000` (~34.5 MiB) | Read-write | OpenWrt kernel + rootfs + overlay (UBI slot 1) |
| `mtd8` | `firmware2` | `firmware2` | `0x2b00000` | `0x2280000` (~34.5 MiB) | Read-only | Stock ReyeeOS slot 2 (preserved read-only) |
| `mtd9` | `backup` | `backup` | `0x4d80000` | `0x2a80000` (~42.5 MiB) | Read-only | Stock backup region (preserved read-only) |

---

## Flashing Guide (Stock ReyeeOS to OpenWrt)

Stock `BL2` and `FIP` (and `FIP2` / `firmware2` / `backup` on PRO) are **never overwritten**. You only need UART serial once for the initial install; all future OpenWrt upgrades work directly via `sysupgrade` or LuCI.

### What You Need

- A **3.3V USB-to-TTL UART adapter** (e.g. CP2102, FT232RL, or CH340G set to **3.3V**) and jumper wires
- An Ethernet cable connecting your PC to one of the router's **LAN** ports (`lan1`–`lan4`)
- A TFTP server on your PC (e.g. `tftpd64` on Windows, `dnsmasq` / `atftpd` on Linux, or a Python TFTP server)
- Serial terminal software (`screen`, `minicom`, `picocom`, or PuTTY)

### Step 1: Download Prebuilt Firmware for Your Exact Model

Download the matching release assets from [GitHub Releases](https://github.com/bachlv/openwrt-ew3000gx/releases) (or from a workflow run in [Actions](https://github.com/bachlv/openwrt-ew3000gx/actions)):

- **Standard RG-EW3000GX**:
  - `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-initramfs-kernel.bin`
  - `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-squashfs-sysupgrade.bin`
  - `SHA256SUMS-rg-ew3000gx` (or `SHA256SUMS`)
- **RG-EW3000GX PRO**:
  - `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-pro-initramfs-kernel.bin`
  - `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-pro-squashfs-sysupgrade.bin`
  - `SHA256SUMS-rg-ew3000gx-pro` (or `SHA256SUMS`)

Verify checksums before proceeding:

```sh
sha256sum -c SHA256SUMS-rg-ew3000gx      # for standard RG-EW3000GX
# or
sha256sum -c SHA256SUMS-rg-ew3000gx-pro  # for RG-EW3000GX PRO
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

### Step 3: Interrupt U-Boot, Verify Partition Layout, and (PRO) Dual-Image Guard

1. Connect your PC's Ethernet port to a **LAN** port on the router and assign your PC a static IPv4 address:
   - IP address: `192.168.1.2`
   - Netmask: `255.255.255.0` (`/24`)
2. Start your TFTP server serving your chosen initramfs image (for convenience, copy/rename it in your TFTP root to `initramfs.bin`).
3. Power on the router while watching the serial console. Interrupt autoboot / select the U-Boot console option when prompted to drop to the **`MT7981>`** prompt.
4. **Verify your exact hardware variant before doing anything else**:
   ```text
   MT7981> mtdparts
   MT7981> printenv
   ```
   Match your output to one of the two supported layouts:
   - **Standard RG-EW3000GX**: single `FIP` (`0x380000`, 2 MiB), `product_info @ 0x580000`, and `ubi @ 0x680000` (`0x7180000`).
   - **RG-EW3000GX PRO**: dual FIP (`fip` + `fip2`) and dual firmware:
     ```text
     nmbm0:1024k(bl2),512k(u-boot-env),2048k(factory),2048k(fip),2048k(fip2),512k(product_info),512k(kdump),35328k(firmware),35328k(firmware2),43520k(backup)
     ```
   - If your router's partition layout does **not** match either table, **STOP** — do not flash either image.

5. **RG-EW3000GX PRO ONLY — Disable Dual-Image Boot-Counter Fallback (`ap_upgrade_max`)**:
   On the PRO, stock U-Boot runs `ap_upgrade_check` + `mtkboardboot` (`ubi_boot_from_dual_image`). Each reboot increments `ap_upgrade` in `u-boot-env`, and stock ReyeeOS normally resets `ap_upgrade=0` after boot. Because OpenWrt intentionally leaves `u-boot-env` read-only and untouched, U-Boot would eventually exceed `ap_upgrade_max` and fall back to stock ReyeeOS in `firmware2`.

   Prevent fallback once from the `MT7981>` prompt (PRO only):
   ```text
   MT7981> setenv ap_upgrade 0
   MT7981> setenv ap_upgrade_max 99999999
   MT7981> saveenv
   MT7981> printenv ap_upgrade ap_upgrade_max
   ```
   *(You can optionally test `bootcmd` / `mtkboardboot` behavior after flashing, and `firmware2` remains untouched as a read-only stock fallback if you ever lower `ap_upgrade_max` again.)*

### Step 4: RAM-Boot OpenWrt Initramfs (Zero Flash Writes)

From the `MT7981>` prompt, load the matching initramfs image purely into RAM:

```text
MT7981> setenv ipaddr 192.168.1.1
MT7981> setenv serverip 192.168.1.2
MT7981> tftpboot 0x46000000 initramfs.bin
MT7981> bootm 0x46000000
```

OpenWrt boots from RAM in ~20 seconds without writing to flash. Verify the MTD table from serial or SSH (`ssh root@192.168.1.1`):

```sh
cat /proc/mtd
```

- **Expected on Standard RG-EW3000GX**:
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
- **Expected on RG-EW3000GX PRO**:
  ```text
  dev:    size   erasesize  name
  mtd0: 00100000 00020000 "BL2"
  mtd1: 00080000 00020000 "u-boot-env"
  mtd2: 00200000 00020000 "Factory"
  mtd3: 00200000 00020000 "FIP"
  mtd4: 00200000 00020000 "FIP2"
  mtd5: 00080000 00020000 "product_info"
  mtd6: 00080000 00020000 "kdump"
  mtd7: 02280000 00020000 "ubi"
  mtd8: 02280000 00020000 "firmware2"
  mtd9: 02a80000 00020000 "backup"
  ```

Also check `dmesg | grep -iE 'nmbm|mt7531|mt798x'` to confirm NMBM attached cleanly, the MT7531 switch initialized with zero GPIO conflicts, and Wi-Fi (`mt798x-wmac`) probed cleanly.

### Step 5: Mandatory Full Stock Flash Backup (Before Flashing!)

> [!IMPORTANT]
> **Back up EVERY MTD partition to your PC before running `sysupgrade`.**
> `Factory` (`mtd2`) holds your router's unique Wi-Fi RF calibration EEPROM, and `product_info` (`mtd4` on standard / `mtd5` on PRO) holds your unit's MAC address and serial metadata. They cannot be recreated from another device.

Run the matching backup loop on your **PC** while the router is running the RAM-booted initramfs at `192.168.1.1`:

#### Standard RG-EW3000GX (`mtd0`–`mtd6`)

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

#### RG-EW3000GX PRO (`mtd0`–`mtd9`)

```sh
mkdir -p ew3000gx-pro-stock-backup && cd ew3000gx-pro-stock-backup

for entry in \
  "mtd0:bl2" \
  "mtd1:u-boot-env" \
  "mtd2:factory" \
  "mtd3:fip" \
  "mtd4:fip2" \
  "mtd5:product_info" \
  "mtd6:kdump" \
  "mtd7:firmware" \
  "mtd8:firmware2" \
  "mtd9:backup"; do
  dev="${entry%%:*}"
  name="${entry##*:}"
  echo "Backing up /dev/${dev} (${name})..."
  ssh root@192.168.1.1 "cat /dev/${dev}ro" > "${dev}-${name}.bin"
done

ls -lh *.bin
sha256sum *.bin > SHA256SUMS.backup
```

Confirm every `.bin` file is non-empty and matches its partition size from `/proc/mtd`, and store this backup safely off the router.

### Step 6: Permanently Flash OpenWrt (`sysupgrade`)

Copy the matching `squashfs-sysupgrade.bin` image to `/tmp/` on the router and flash it:

```sh
# On your PC (use the image matching your exact model!):
scp -O openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx*-squashfs-sysupgrade.bin \
  root@192.168.1.1:/tmp/sysupgrade.bin

# On the router (via SSH or serial):
sha256sum /tmp/sysupgrade.bin
sysupgrade -n /tmp/sysupgrade.bin
```

*(Alternatively, open `https://192.168.1.1` in your browser while in initramfs and flash via **System → Backup / Flash Firmware → Flash image**, unchecking "Keep settings".)*

`sysupgrade` validates the board compatible string (`ruijie,rg-ew3000gx` or `ruijie,rg-ew3000gx-pro`) before writing to `CI_UBIPART="ubi"` (`mtd6` on standard, `mtd7` on PRO), leaving all bootloader, calibration, and (on PRO) `firmware2`/`backup` partitions untouched. On reboot, stock U-Boot (`mtkboardboot` on PRO) boots OpenWrt directly from flash.

Once verified, disconnect UART and reassemble the enclosure. Future OpenWrt upgrades use normal `sysupgrade` or LuCI.

### Step 7: Post-Flash First-Boot Setup

1. Switch your PC's Ethernet interface back to **DHCP** (automatic IP).
2. Connect to LuCI at **`https://192.168.1.1`** (accept the self-signed HTTPS certificate) or via `ssh root@192.168.1.1`.
3. **Set a strong `root` password** immediately (**System → Administration**, or `passwd` over SSH).
4. **Configure Wi-Fi Country Code before enabling Wi-Fi**:
   - Go to **Network → Wireless** → Edit each radio (`radio0` 2.4 GHz and `radio1` 5 GHz) → **Advanced Settings → Country Code** → select your country.
   - Setting the country code is required before enabling 5 GHz high-power, 160 MHz channel width, or DFS channels.
   - Configure your SSID, select **WPA2-PSK/WPA3-SAE Mixed Mode** (or **WPA3-SAE**), set a passphrase, and enable both radios.

### Step 8: Recovery, Failsafe Mode, and Restoring Stock ReyeeOS

#### OpenWrt Failsafe Mode
If you lock yourself out of OpenWrt configuration:
1. Set your PC static IP to `192.168.1.2/24` on a LAN port.
2. Power on the router and press the **Reset** button repeatedly as soon as the status LED blinks rapidly (or press `f` + `Enter` on UART when prompted).
3. SSH into `root@192.168.1.1` (no password in failsafe), then run `mount_root` to repair config or `firstboot -y && reboot` to reset to defaults.

#### Re-booting Initramfs Over UART/TFTP
Because stock U-Boot in `FIP` is never modified, you can always repeat [Step 4](#step-4-ram-boot-openwrt-initramfs-zero-flash-writes) to TFTP-boot OpenWrt initramfs and re-flash `sysupgrade.bin`.

#### Restoring Stock ReyeeOS from Backup
1. RAM-boot the matching OpenWrt initramfs using [Step 4](#step-4-ram-boot-openwrt-initramfs-zero-flash-writes).
2. Stream your backed-up stock UBI image directly to flash over SSH (avoids filling the 256 MiB RAM tmpfs):

   - **Standard RG-EW3000GX (`mtd6`)**:
     ```sh
     sha256sum -c SHA256SUMS.backup
     ssh root@192.168.1.1 "ubidetach -m 6 2>/dev/null || true; mtd erase ubi"
     cat mtd6-ubi.bin | ssh root@192.168.1.1 "mtd write - ubi"
     ssh root@192.168.1.1 "reboot"
     ```
   - **RG-EW3000GX PRO (`mtd7`)**:
     ```sh
     sha256sum -c SHA256SUMS.backup
     ssh root@192.168.1.1 "ubidetach -m 7 2>/dev/null || true; mtd erase ubi"
     cat mtd7-firmware.bin | ssh root@192.168.1.1 "mtd write - ubi"
     ssh root@192.168.1.1 "reboot"
     ```
     *(On PRO, `firmware2` in `mtd8` also still contains stock ReyeeOS untouched. After restoring stock firmware to `mtd7`, you may optionally restore the default `ap_upgrade_max` value in U-Boot if desired.)*

   Do **not** write `BL2`, `Factory`, `FIP`, `FIP2`, or `product_info` unless they were damaged; stock bootloaders and calibration remain intact.

---

## Automated Builds & Building Locally

### GitHub Actions Workflow (Official OpenWrt ImageBuilder)

[`.github/workflows/build.yml`](.github/workflows/build.yml) runs [`scripts/build-imagebuilder.sh`](scripts/build-imagebuilder.sh) to build and verify firmware for **both** `rg-ew3000gx` and `rg-ew3000gx-pro` in **~2–3 minutes** using OpenWrt's **official prebuilt `mediatek/filogic` ImageBuilder**:

- **Official `apk add kmod-*` vermagic compatibility**: By reusing OpenWrt's official prebuilt `Image`, `Image-initramfs` (`CONFIG_RD_XZ=y`), and signed `.apk` packages while compiling only our board `.dts` → `.dtb` (`cpp` + `dtc`) and wiring board support files, prebuilt CI and Release images preserve the exact upstream kernel vermagic. Installing extra `kmod-*` packages directly from `downloads.openwrt.org` works out of the box with `apk add kmod-*`.
- **Weekly schedule** (Mondays 04:00 UTC): resolves the newest published stable OpenWrt release (excluding `-rc` pre-releases) and builds + publishes a unified GitHub Release (`openwrt-vXX.YY.Z`) for both models if that release does not exist yet.
- **Manual run** (`workflow_dispatch`): choose `openwrt_version` (default `latest`, or e.g. `25.12.7` / `v25.12.7`), `target` (`all` [default], `rg-ew3000gx`, or `rg-ew3000gx-pro`), optional `extra_packages` (pre-filled with 802.11s/`batman-adv` mesh packages; clear it to build stock firmware), and `publish_release` (stock builds only; automatically skipped when `extra_packages` is non-empty so GitHub Releases remain 100% stock).
- **Push to `main`**: runs a full verification build for both boards whenever `dts/`, `configs/`, `patches/`, `scripts/`, or the workflow change.
- **Self-verifying CI**: validates `dumpimage -l` on both initramfs and sysupgrade FIT images, checks board-specific FIT configs (`config@ruijie_ew3000gxi_gsw` vs `config-1`), asserts `CONFIG_RD_XZ=y` and `mediatek,bmt-mtd-overridden-oobsize` inside `kernel-1`, checks XZ CRC32 (`dict=8MiB`) on `initrd-1`, verifies byte-identical DTBs between initramfs and sysupgrade, decompiles the DTB to assert GPIO 39 `GBE_RESET` (no GPIO 54 conflict), NMBM 64-byte OOB, and every MTD partition offset/size/label/read-only flag, verifies board scripts (`01_leds`, `02_network`, `11_fix_wifi_mac`, `platform.sh` with `CI_UBIPART="ubi"`) inside both squashfs and initrd rootfs, checks `CONTROL` / `fwtool` metadata, and verifies the official kernel vermagic and package manifest.

### Building Locally

#### Option 1: Official OpenWrt ImageBuilder (Recommended — ~2–3 min, preserves `apk add kmod-*` vermagic)

Prerequisites: a Linux `x86_64` host with `curl`, `tar`, `zstd`, `xz-utils`, `cpio`, `git`, `python3`, `patch`, `cpp`, `device-tree-compiler`, `u-boot-tools`, `squashfs-tools`, `make`, `rsync`, `file`, and `gawk`.

```sh
git clone https://github.com/bachlv/openwrt-ew3000gx.git
cd openwrt-ew3000gx

# Build & verify both models against the latest published OpenWrt release (or pass --version 25.12.7)
bash scripts/build-imagebuilder.sh --version latest --board all

# Or build a single variant:
# bash scripts/build-imagebuilder.sh --version 25.12.7 --board rg-ew3000gx
# bash scripts/build-imagebuilder.sh --version 25.12.7 --board rg-ew3000gx-pro
```

Verified outputs are written to `out/` (`*-initramfs-kernel.bin`, `*-squashfs-sysupgrade.bin`, `*.manifest`, and `SHA256SUMS*`).

#### Building with Custom Packages (e.g. 802.11s / `batman-adv` Mesh OTA)

Push, scheduled builds, and GitHub Releases always stay 100% stock. To bake extra OpenWrt packages directly into both `initramfs-kernel.bin` and `squashfs-sysupgrade.bin` (for example, so 802.11s / `batman-adv` mesh nodes retain mesh + roaming packages across `sysupgrade` OTA upgrades):

- **Via GitHub Actions**: open **Actions → Build OpenWrt for Ruijie RG-EW3000GX / PRO → Run workflow**, choose `openwrt_version` and `target`, and review or edit **`extra_packages`** (pre-filled by default with):
  ```text
  kmod-batman-adv batctl-default luci-proto-batman-adv usteer luci-app-usteer
  ```
  *(Clear the `extra_packages` field to run a manual stock build or publish a stock GitHub Release. Prefix a package with `-` to remove a default package, e.g. `-wpad-mbedtls wpad-mesh-mbedtls`.)*
  Custom `extra_packages` runs upload firmware, `.manifest`, and `SHA256SUMS` as workflow run **Artifacts** and automatically skip GitHub Release publishing so stock Releases are never overwritten.

- **Locally via `scripts/build-imagebuilder.sh`**: pass `--extra-packages` (or set the `EXTRA_PACKAGES` environment variable):
  ```sh
  bash scripts/build-imagebuilder.sh \
    --version latest \
    --board all \
    --extra-packages "kmod-batman-adv batctl-default luci-proto-batman-adv usteer luci-app-usteer"
  ```

#### Option 2: Full-Source Compilation (for Custom Kernel Configs or Upstreaming)

Prerequisites: a Linux `x86_64` host with standard [OpenWrt build dependencies](https://openwrt.org/docs/guide-developer/toolchain/install-buildsystem) and Python 3.

> [!NOTE]
> Full-source builds produce a build-specific kernel vermagic, so upstream `kmod-*` packages from `downloads.openwrt.org` will not match. Add any extra `kmod-*` packages directly to [`configs/rg-ew3000gx.seed`](configs/rg-ew3000gx.seed) / [`configs/rg-ew3000gx-pro.seed`](configs/rg-ew3000gx-pro.seed) before compiling, or use Option 1 (ImageBuilder) above.

##### Method A: Anchor-Based Apply Script (works across `v25.12.7`, `openwrt-25.12`, and `main`)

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

# Apply board support for both models (or pass --board rg-ew3000gx / --board rg-ew3000gx-pro)
python3 ../scripts/apply-board.py . --board all

# Choose your target seed:
#   ../configs/rg-ew3000gx.seed      (standard RG-EW3000GX)
#   ../configs/rg-ew3000gx-pro.seed  (RG-EW3000GX PRO)
cp ../configs/rg-ew3000gx-pro.seed .config
make defconfig
make download -j8
make -j"$(nproc)"
```

##### Method B: Static Reference Patches (Pinned to OpenWrt `v25.12.7`)

Static unified diffs against official OpenWrt `v25.12.7` are also provided in [`patches/`](patches/) for auditing or direct `git apply`:

```sh
git clone --depth 1 --branch v25.12.7 https://github.com/openwrt/openwrt.git openwrt
cd openwrt

# Copy DTS file(s) and apply the matching static patch:
cp ../dts/mt7981b-ruijie-rg-ew3000gx*.dts target/linux/mediatek/dts/
git apply ../patches/openwrt-25.12.7-ruijie-rg-ew3000gx-all.patch
# (Or apply single-board patches: openwrt-25.12.7-ruijie-rg-ew3000gx.patch / openwrt-25.12.7-ruijie-rg-ew3000gx-pro.patch)
```

Built images appear in `openwrt/bin/targets/mediatek/filogic/`:
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-initramfs-kernel.bin`
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-squashfs-sysupgrade.bin`
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-pro-initramfs-kernel.bin`
- `openwrt-*-mediatek-filogic-ruijie_rg-ew3000gx-pro-squashfs-sysupgrade.bin`

---

## Technical Notes

Key hardware-verified fixes shared across [`dts/`](dts/), [`scripts/apply-board.py`](scripts/apply-board.py), [`patches/`](patches/), and [`configs/`](configs/):

1. **MT7531 Switch Reset GPIO 39 (`GBE_RESET`) instead of GPIO 54 (`WF_HB8`)**:
   In Linux 6.12+, `mt7981b.dtsi` assigns `pinctrl-0 = <&wifi_dbdc_pins>` (`wf0_mode1`, pins 40–56 including pin 54 = `WF_HB8`) to `wifi@18000000`. Assigning GPIO 54 to `switch@1f` causes a `pinctrl_moore` conflict and breaks `mt798x-wmac` probe. Both standard and PRO stock U-Boot FDTs use `reset-gpios = <&pio 39 GPIO_ACTIVE_HIGH>` (`0x27`, `GBE_RESET`), eliminating the conflict cleanly.
2. **NMBM 64-Byte OOB Override (`mediatek,bmt-mtd-overridden-oobsize = <64>`)**:
   The Winbond W25N01KV SPI-NAND exposes 96-byte OOB to Linux, whereas stock MediaTek U-Boot initializes NMBM with a 64-byte spare size. Setting `mediatek,nmbm;` and `mediatek,bmt-mtd-overridden-oobsize = <64>;` ensures Linux attaches cleanly to stock NMBM without geometry mismatch.
3. **PRO `ubi` Partition Label (`partition@880000`) & `CI_UBIPART="ubi"`**:
   Stock PRO U-Boot calls the primary firmware slot `firmware` (`0x880000`, `0x2280000`). Labeling it `ubi` in the OpenWrt DTS triggers OpenWrt's UBI auto-attach instead of `mtdsplit_fit`, while `CI_UBIPART="ubi"` in `platform.sh` targets slot 1 cleanly during `sysupgrade`. All other partitions (`BL2`, `u-boot-env`, `Factory`, `FIP`, `FIP2`, `product_info`, `kdump`, `firmware2`, `backup`) are marked `read-only` in the PRO DTS for maximum safety.
4. **Separate XZ-Compressed Initramfs (`CONFIG_RD_XZ=y`)**:
   MediaTek Filogic FIT images package a separate `initrd-1` ramdisk node. Setting `CONFIG_TARGET_ROOTFS_INITRAMFS_SEPARATE=y` and `CONFIG_TARGET_INITRAMFS_COMPRESSION_XZ=y` compresses `initrd-1` with XZ (`--check=crc32`) and enables `CONFIG_RD_XZ=y` in the initramfs kernel so `bootm 0x46000000` boots reliably.
5. **Board-Specific FIT Configuration Names**:
   - Standard `rg-ew3000gx` sets `DEVICE_DTS_CONFIG := config@ruijie_ew3000gxi_gsw` matching its stock U-Boot FIT config expectation.
   - `rg-ew3000gx-pro` uses the standard OpenWrt default `config-1`, verified live with stock PRO U-Boot `mtkboardboot` and `bootm 0x46000000`.
6. **No `/etc/fw_env.config`**:
   `/etc/fw_env.config` is intentionally omitted so OpenWrt's `99_fwenv-store-ethaddr.sh` does not modify stock `u-boot-env`. Any benign preinit log line (`Cannot parse config file /etc/fw_env.config`) is harmless.

---

## Repository Layout

```text
.
├── .github/workflows/build.yml                        # ImageBuilder CI build, verification & release workflow
├── configs/
│   ├── rg-ew3000gx.seed                               # Full-source OpenWrt config seed for RG-EW3000GX
│   └── rg-ew3000gx-pro.seed                           # Full-source OpenWrt config seed for RG-EW3000GX PRO
├── dts/
│   ├── mt7981b-ruijie-rg-ew3000gx.dts                 # Verified DTS for RG-EW3000GX (single-FIP, ubi @ 0x680000)
│   └── mt7981b-ruijie-rg-ew3000gx-pro.dts             # Verified DTS for RG-EW3000GX PRO (dual-FIP, ubi @ 0x880000)
├── patches/
│   ├── openwrt-25.12.7-ruijie-rg-ew3000gx.patch       # Static reference patch for RG-EW3000GX (OpenWrt v25.12.7)
│   ├── openwrt-25.12.7-ruijie-rg-ew3000gx-pro.patch   # Static reference patch for RG-EW3000GX PRO (OpenWrt v25.12.7)
│   └── openwrt-25.12.7-ruijie-rg-ew3000gx-all.patch   # Combined static reference patch for both models (OpenWrt v25.12.7)
├── scripts/
│   ├── apply-board.py                                 # Resilient, idempotent OpenWrt board patcher (--board all|rg-ew3000gx|rg-ew3000gx-pro)
│   └── build-imagebuilder.sh                          # Official OpenWrt ImageBuilder build & strict verification script
├── LICENSE                                            # GPL-2.0-only
└── README.md                                          # Hardware specs, flashing & recovery guide, technical notes
```

## License

Licensed under the [GNU General Public License v2.0 only](LICENSE) (`GPL-2.0-only`). The DTS files are dual-licensed `(GPL-2.0 OR MIT)` matching upstream OpenWrt / Linux kernel conventions.
