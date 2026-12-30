#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""
Apply Ruijie RG-EW3000GX (single-FIP, ubi @ 0x680000) board support to an
OpenWrt source tree using stable structural anchors instead of line-numbered diffs.

Idempotent: safe to run repeatedly on the same OpenWrt checkout.
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
from pathlib import Path

BOARD_COMPAT = "ruijie,rg-ew3000gx"
DEVICE_ID = "ruijie_rg-ew3000gx"
DTS_FILENAME = "mt7981b-ruijie-rg-ew3000gx.dts"

FILOGIC_MK_BLOCK = """define Device/ruijie_rg-ew3000gx
  DEVICE_VENDOR := Ruijie
  DEVICE_MODEL := RG-EW3000GX
  DEVICE_DTS := mt7981b-ruijie-rg-ew3000gx
  DEVICE_DTS_DIR := ../dts
  DEVICE_DTS_CONFIG := config@ruijie_ew3000gxi_gsw
  UBINIZE_OPTS := -E 5
  BLOCKSIZE := 128k
  PAGESIZE := 2048
  IMAGE_SIZE := 116224k
  KERNEL_IN_UBI := 1
  DEVICE_PACKAGES := kmod-mt7915e kmod-mt7981-firmware mt7981-wo-firmware
  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
endef
TARGET_DEVICES += ruijie_rg-ew3000gx

"""

LEDS_BLOCK = """ruijie,rg-ew3000gx)
\tucidef_set_led_netdev "wan" "WAN" "green:mesh" "wan" "link tx rx"
\t;;
"""

NETWORK_IFACE_BLOCK = """\truijie,rg-ew3000gx)
\t\tucidef_set_interfaces_lan_wan "lan1 lan2 lan3 lan4" wan
\t\t;;
"""


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def replace_once(text: str, pattern: str, replacement: str, desc: str) -> str:
    matches = list(re.finditer(pattern, text, flags=re.MULTILINE))
    if len(matches) != 1:
        die(f"{desc}: expected exactly 1 anchor match, found {len(matches)}")
    m = matches[0]
    return text[: m.start()] + m.expand(replacement) + text[m.end() :]


def extract_function_span(text: str, func_name: str, filepath: Path) -> tuple[int, int]:
    """Locate a top-level POSIX shell function block `func_name()\\n{ ... \\n}` or `func_name() { ... \\n}`."""
    pattern = re.compile(
        rf"^{re.escape(func_name)}\(\)\s*\n?\{{.*?\n\}}",
        flags=re.MULTILINE | re.DOTALL,
    )
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        die(f"{filepath}: expected 1 definition of {func_name}(), found {len(matches)}")
    return matches[0].start(), matches[0].end()


def verify_dts(dts_path: Path) -> None:
    content = dts_path.read_text(encoding="utf-8")
    required_snippets = [
        f'compatible = "{BOARD_COMPAT}", "mediatek,mt7981";',
        "reset-gpios = <&pio 39 GPIO_ACTIVE_HIGH>;",
        "mediatek,nmbm;",
        "mediatek,bmt-mtd-overridden-oobsize = <64>;",
        "reg = <0x680000 0x7180000>;",
    ]
    for snippet in required_snippets:
        if snippet not in content:
            die(f"DTS {dts_path} is missing required hardware definition: {snippet}")


def patch_01_leds(path: Path, dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    if f"{BOARD_COMPAT})" in text:
        if 'ucidef_set_led_netdev "wan" "WAN" "green:mesh" "wan" "link tx rx"' not in text:
            die(f"{path}: {BOARD_COMPAT} already present but LED definition differs")
        return "already applied"

    new_text = replace_once(
        text,
        r"^esac\n\nboard_config_flush",
        LEDS_BLOCK + "esac\n\nboard_config_flush",
        f"{path} (before esac)",
    )
    if not dry_run:
        path.write_text(new_text, encoding="utf-8")
    return "patched"


def patch_02_network(path: Path, dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    changed = False

    # 1. mediatek_setup_interfaces()
    start, end = extract_function_span(text, "mediatek_setup_interfaces", path)
    iface_fn = text[start:end]
    if BOARD_COMPAT not in iface_fn:
        iface_fn = replace_once(
            iface_fn,
            r'^(\t\*\)\n\t\tucidef_set_interfaces_lan_wan "lan1 lan2 lan3 lan4" wan\n\t\t;;)',
            NETWORK_IFACE_BLOCK + r"\1",
            f"{path} (mediatek_setup_interfaces default arm)",
        )
        text = text[:start] + iface_fn + text[end:]
        changed = True

    # 2. mediatek_setup_macs()
    start, end = extract_function_span(text, "mediatek_setup_macs", path)
    macs_fn = text[start:end]
    if BOARD_COMPAT not in macs_fn:
        if "mtd_get_mac_ascii product_info ethaddr" not in macs_fn:
            die(f"{path}: ruijie,rg-x60-pro MAC helper (mtd_get_mac_ascii product_info ethaddr) not found")
        macs_fn = replace_once(
            macs_fn,
            r"^(\truijie,rg-x60-pro(?:\)|\|\\))$",
            "\truijie,rg-ew3000gx|\\\n\\1",
            f"{path} (mediatek_setup_macs ruijie,rg-x60-pro anchor)",
        )
        text = text[:start] + macs_fn + text[end:]
        changed = True

    if changed and not dry_run:
        path.write_text(text, encoding="utf-8")
    return "patched" if changed else "already applied"


def patch_11_fix_wifi_mac(path: Path, dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    if BOARD_COMPAT in text:
        return "already applied"

    if "mtd_get_mac_ascii product_info ethaddr" not in text:
        die(f"{path}: expected ruijie,rg-x60-pro product_info MAC extraction not found")

    new_text = replace_once(
        text,
        r"^(\truijie,rg-x60-pro(?:\)|\|\\))$",
        "\truijie,rg-ew3000gx|\\\n\\1",
        f"{path} (ruijie,rg-x60-pro anchor)",
    )
    if not dry_run:
        path.write_text(new_text, encoding="utf-8")
    return "patched"


def patch_platform_sh(path: Path, dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    start, end = extract_function_span(text, "platform_do_upgrade", path)
    fn_text = text[start:end]
    if BOARD_COMPAT in fn_text:
        return "already applied"

    fn_text = replace_once(
        fn_text,
        r'^(\t[^\n\t]+)\)\n(\t\tCI_UBIPART="ubi"\n\t\tnand_do_upgrade "\$1"\n\t\t;;)$',
        r"\1|\\" + "\n\truijie,rg-ew3000gx)\n" + r"\2",
        f"{path} (platform_do_upgrade CI_UBIPART=ubi arm)",
    )
    text = text[:start] + fn_text + text[end:]
    if not dry_run:
        path.write_text(text, encoding="utf-8")
    return "patched"


def patch_filogic_mk(path: Path, dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    if f"define Device/{DEVICE_ID}" in text:
        if f"TARGET_DEVICES += {DEVICE_ID}" not in text:
            die(f"{path}: Device/{DEVICE_ID} exists without TARGET_DEVICES += {DEVICE_ID}")
        return "already applied"

    new_text = replace_once(
        text,
        r"^(define Device/ruijie_rg-x60-pro)$",
        FILOGIC_MK_BLOCK + r"\1",
        f"{path} (Device/ruijie_rg-x60-pro anchor)",
    )
    if not dry_run:
        path.write_text(new_text, encoding="utf-8")
    return "patched"


def verify_shell_syntax(paths: list[Path]) -> None:
    sh = shutil.which("sh")
    if not sh:
        return
    for path in paths:
        res = subprocess.run([sh, "-n", str(path)], capture_output=True, text=True)
        if res.returncode != 0:
            die(f"Shell syntax check failed for {path}:\n{res.stderr}")


def verify_applied(openwrt_dir: Path) -> None:
    dts_dst = openwrt_dir / "target/linux/mediatek/dts" / DTS_FILENAME
    verify_dts(dts_dst)

    checks = [
        (openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/01_leds", [
            f"{BOARD_COMPAT})",
            'ucidef_set_led_netdev "wan" "WAN" "green:mesh" "wan" "link tx rx"',
        ]),
        (openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/02_network", [
            f"{BOARD_COMPAT})",
            f"{BOARD_COMPAT}|\\",
        ]),
        (openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/hotplug.d/ieee80211/11_fix_wifi_mac", [
            f"{BOARD_COMPAT}|\\",
        ]),
        (openwrt_dir / "target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh", [
            f"{BOARD_COMPAT})",
            'CI_UBIPART="ubi"',
        ]),
        (openwrt_dir / "target/linux/mediatek/image/filogic.mk", [
            f"define Device/{DEVICE_ID}",
            "DEVICE_DTS_CONFIG := config@ruijie_ew3000gxi_gsw",
            f"TARGET_DEVICES += {DEVICE_ID}",
        ]),
    ]
    for path, snippets in checks:
        content = path.read_text(encoding="utf-8")
        for s in snippets:
            if s not in content:
                die(f"Post-patch verification failed: {path} missing {s!r}")

    verify_shell_syntax([
        openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/01_leds",
        openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/02_network",
        openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/hotplug.d/ieee80211/11_fix_wifi_mac",
        openwrt_dir / "target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh",
    ])


def main() -> None:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Apply Ruijie RG-EW3000GX board support into an OpenWrt checkout."
    )
    parser.add_argument(
        "openwrt_dir",
        type=Path,
        help="Path to the OpenWrt source tree root",
    )
    parser.add_argument(
        "--dts",
        type=Path,
        default=repo_root / "dts" / DTS_FILENAME,
        help=f"Path to {DTS_FILENAME} (default: <repo>/dts/{DTS_FILENAME})",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate anchors without modifying files",
    )
    args = parser.parse_args()

    openwrt_dir = args.openwrt_dir.resolve()
    dts_src = args.dts.resolve()

    if not dts_src.is_file():
        die(f"DTS source file not found: {dts_src}")
    verify_dts(dts_src)

    dts_dir = openwrt_dir / "target/linux/mediatek/dts"
    f_leds = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/01_leds"
    f_net = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/02_network"
    f_wifi = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/hotplug.d/ieee80211/11_fix_wifi_mac"
    f_plat = openwrt_dir / "target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh"
    f_mk = openwrt_dir / "target/linux/mediatek/image/filogic.mk"

    for required in [dts_dir, f_leds, f_net, f_wifi, f_plat, f_mk]:
        if not required.exists():
            die(f"Expected OpenWrt path not found: {required}")

    dts_dst = dts_dir / DTS_FILENAME
    if not args.dry_run:
        shutil.copy2(dts_src, dts_dst)
    print(f"[{'dry-run' if args.dry_run else 'copied'}] {dts_dst.relative_to(openwrt_dir)}")

    results = [
        (f_leds, patch_01_leds(f_leds, args.dry_run)),
        (f_net, patch_02_network(f_net, args.dry_run)),
        (f_wifi, patch_11_fix_wifi_mac(f_wifi, args.dry_run)),
        (f_plat, patch_platform_sh(f_plat, args.dry_run)),
        (f_mk, patch_filogic_mk(f_mk, args.dry_run)),
    ]
    for path, status in results:
        tag = f"dry-run:{status}" if args.dry_run else status
        print(f"[{tag}] {path.relative_to(openwrt_dir)}")

    if not args.dry_run:
        verify_applied(openwrt_dir)
        print("OK: All Ruijie RG-EW3000GX board files applied and verified.")
    else:
        print("OK: Dry-run succeeded; all anchors matched cleanly.")


if __name__ == "__main__":
    main()
