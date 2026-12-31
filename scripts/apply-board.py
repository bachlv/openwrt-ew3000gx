#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""
Apply Ruijie RG-EW3000GX (single-FIP, ubi @ 0x680000) and/or
Ruijie RG-EW3000GX PRO (dual-FIP, ubi @ 0x880000) board support to an
official OpenWrt source tree using stable structural anchors instead of
line-numbered diffs.

Idempotent: safe to run repeatedly on the same OpenWrt checkout for one board,
the other board, or both boards together.
"""

from __future__ import annotations

import argparse
import dataclasses
import re
import shutil
import subprocess
import sys
from pathlib import Path


@dataclasses.dataclass(frozen=True)
class BoardSpec:
    slug: str
    compat: str
    device_id: str
    dts_filename: str
    filogic_mk_block: str
    required_dts_snippets: tuple[str, ...]
    required_mk_snippets: tuple[str, ...]


BOARDS: dict[str, BoardSpec] = {
    "rg-ew3000gx": BoardSpec(
        slug="rg-ew3000gx",
        compat="ruijie,rg-ew3000gx",
        device_id="ruijie_rg-ew3000gx",
        dts_filename="mt7981b-ruijie-rg-ew3000gx.dts",
        filogic_mk_block="""define Device/ruijie_rg-ew3000gx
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

""",
        required_dts_snippets=(
            'compatible = "ruijie,rg-ew3000gx", "mediatek,mt7981";',
            "reset-gpios = <&pio 39 GPIO_ACTIVE_HIGH>;",
            "mediatek,nmbm;",
            "mediatek,bmt-mtd-overridden-oobsize = <64>;",
            "reg = <0x580000 0x80000>;",
            "reg = <0x680000 0x7180000>;",
        ),
        required_mk_snippets=(
            "define Device/ruijie_rg-ew3000gx\n",
            "DEVICE_DTS := mt7981b-ruijie-rg-ew3000gx\n",
            "DEVICE_DTS_CONFIG := config@ruijie_ew3000gxi_gsw\n",
            "IMAGE_SIZE := 116224k\n",
            "TARGET_DEVICES += ruijie_rg-ew3000gx\n",
        ),
    ),
    "rg-ew3000gx-pro": BoardSpec(
        slug="rg-ew3000gx-pro",
        compat="ruijie,rg-ew3000gx-pro",
        device_id="ruijie_rg-ew3000gx-pro",
        dts_filename="mt7981b-ruijie-rg-ew3000gx-pro.dts",
        filogic_mk_block="""define Device/ruijie_rg-ew3000gx-pro
  DEVICE_VENDOR := Ruijie
  DEVICE_MODEL := RG-EW3000GX PRO
  DEVICE_DTS := mt7981b-ruijie-rg-ew3000gx-pro
  DEVICE_DTS_DIR := ../dts
  UBINIZE_OPTS := -E 5
  BLOCKSIZE := 128k
  PAGESIZE := 2048
  IMAGE_SIZE := 35328k
  KERNEL_IN_UBI := 1
  DEVICE_PACKAGES := kmod-mt7915e kmod-mt7981-firmware mt7981-wo-firmware
  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
endef
TARGET_DEVICES += ruijie_rg-ew3000gx-pro

""",
        required_dts_snippets=(
            'compatible = "ruijie,rg-ew3000gx-pro", "mediatek,mt7981";',
            "reset-gpios = <&pio 39 GPIO_ACTIVE_HIGH>;",
            "mediatek,nmbm;",
            "mediatek,bmt-mtd-overridden-oobsize = <64>;",
            'label = "FIP2";',
            "reg = <0x780000 0x80000>;",
            "reg = <0x880000 0x2280000>;",
            'label = "firmware2";',
            'label = "backup";',
        ),
        required_mk_snippets=(
            "define Device/ruijie_rg-ew3000gx-pro\n",
            "DEVICE_DTS := mt7981b-ruijie-rg-ew3000gx-pro\n",
            "IMAGE_SIZE := 35328k\n",
            "TARGET_DEVICES += ruijie_rg-ew3000gx-pro\n",
        ),
    ),
}

BOARD_ORDER = ("rg-ew3000gx", "rg-ew3000gx-pro")


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def has_case_entry(text: str, compat: str) -> bool:
    """Match an exact POSIX sh case pattern entry (avoiding prefix collisions like rg-ew3000gx vs rg-ew3000gx-pro)."""
    return bool(re.search(rf"^[ \t]*{re.escape(compat)}(?:\)|\|\\)$", text, flags=re.MULTILINE))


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


def verify_dts(dts_path: Path, board: BoardSpec) -> None:
    content = dts_path.read_text(encoding="utf-8")
    for snippet in board.required_dts_snippets:
        if snippet not in content:
            die(f"DTS {dts_path} is missing required hardware definition: {snippet}")


def patch_01_leds(path: Path, boards: list[BoardSpec], dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    changed = False

    for board in boards:
        if has_case_entry(text, board.compat):
            if 'ucidef_set_led_netdev "wan" "WAN" "green:mesh" "wan" "link tx rx"' not in text:
                die(f"{path}: {board.compat} already present but LED definition differs")
            continue

        block = (
            f"{board.compat})\n"
            '\tucidef_set_led_netdev "wan" "WAN" "green:mesh" "wan" "link tx rx"\n'
            "\t;;\n"
        )
        text = replace_once(
            text,
            r"^esac\n\nboard_config_flush",
            block + "esac\n\nboard_config_flush",
            f"{path} ({board.slug}: before esac)",
        )
        changed = True

    if changed and not dry_run:
        path.write_text(text, encoding="utf-8")
    return "patched" if changed else "already applied"


def patch_02_network(path: Path, boards: list[BoardSpec], dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    changed = False

    # 1. mediatek_setup_interfaces()
    start, end = extract_function_span(text, "mediatek_setup_interfaces", path)
    iface_fn = text[start:end]
    for board in boards:
        if not has_case_entry(iface_fn, board.compat):
            block = (
                f"\t{board.compat})\n"
                '\t\tucidef_set_interfaces_lan_wan "lan1 lan2 lan3 lan4" wan\n'
                "\t\t;;\n"
            )
            iface_fn = replace_once(
                iface_fn,
                r'^(\t\*\)\n\t\tucidef_set_interfaces_lan_wan "lan1 lan2 lan3 lan4" wan\n\t\t;;)',
                block + r"\1",
                f"{path} ({board.slug}: mediatek_setup_interfaces default arm)",
            )
            changed = True
    text = text[:start] + iface_fn + text[end:]

    # 2. mediatek_setup_macs()
    start, end = extract_function_span(text, "mediatek_setup_macs", path)
    macs_fn = text[start:end]
    for board in boards:
        if not has_case_entry(macs_fn, board.compat):
            if "mtd_get_mac_ascii product_info ethaddr" not in macs_fn:
                die(f"{path}: ruijie,rg-x60-pro MAC helper (mtd_get_mac_ascii product_info ethaddr) not found")
            macs_fn = replace_once(
                macs_fn,
                r"^(\truijie,rg-x60-pro(?:\)|\|\\))$",
                f"\t{board.compat}|\\\n\\1",
                f"{path} ({board.slug}: mediatek_setup_macs ruijie,rg-x60-pro anchor)",
            )
            changed = True
    text = text[:start] + macs_fn + text[end:]

    if changed and not dry_run:
        path.write_text(text, encoding="utf-8")
    return "patched" if changed else "already applied"


def patch_11_fix_wifi_mac(path: Path, boards: list[BoardSpec], dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    changed = False

    if "mtd_get_mac_ascii product_info ethaddr" not in text:
        die(f"{path}: expected ruijie,rg-x60-pro product_info MAC extraction not found")

    for board in boards:
        if has_case_entry(text, board.compat):
            continue
        text = replace_once(
            text,
            r"^(\truijie,rg-x60-pro(?:\)|\|\\))$",
            f"\t{board.compat}|\\\n\\1",
            f"{path} ({board.slug}: ruijie,rg-x60-pro anchor)",
        )
        changed = True

    if changed and not dry_run:
        path.write_text(text, encoding="utf-8")
    return "patched" if changed else "already applied"


def patch_platform_sh(path: Path, boards: list[BoardSpec], dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    start, end = extract_function_span(text, "platform_do_upgrade", path)
    fn_text = text[start:end]
    changed = False

    for board in boards:
        if has_case_entry(fn_text, board.compat):
            continue
        fn_text = replace_once(
            fn_text,
            r'^(\t[^\n\t]+)\)\n(\t\tCI_UBIPART="ubi"\n\t\tnand_do_upgrade "\$1"\n\t\t;;)$',
            rf"\1|\\" + f"\n\t{board.compat})\n" + r"\2",
            f"{path} ({board.slug}: platform_do_upgrade CI_UBIPART=ubi arm)",
        )
        changed = True

    if changed:
        text = text[:start] + fn_text + text[end:]
        if not dry_run:
            path.write_text(text, encoding="utf-8")
    return "patched" if changed else "already applied"


def patch_filogic_mk(path: Path, boards: list[BoardSpec], dry_run: bool) -> str:
    text = path.read_text(encoding="utf-8")
    changed = False

    for board in boards:
        has_def = bool(re.search(rf"^define Device/{re.escape(board.device_id)}$", text, flags=re.MULTILINE))
        has_target = bool(re.search(rf"^TARGET_DEVICES \+= {re.escape(board.device_id)}$", text, flags=re.MULTILINE))
        if has_def:
            if not has_target:
                die(f"{path}: Device/{board.device_id} exists without TARGET_DEVICES += {board.device_id}")
            continue
        text = replace_once(
            text,
            r"^(define Device/ruijie_rg-x60-pro)$",
            board.filogic_mk_block + r"\1",
            f"{path} ({board.slug}: Device/ruijie_rg-x60-pro anchor)",
        )
        changed = True

    if changed and not dry_run:
        path.write_text(text, encoding="utf-8")
    return "patched" if changed else "already applied"


def verify_shell_syntax(paths: list[Path]) -> None:
    sh = shutil.which("sh")
    if not sh:
        return
    for path in paths:
        res = subprocess.run([sh, "-n", str(path)], capture_output=True, text=True)
        if res.returncode != 0:
            die(f"Shell syntax check failed for {path}:\n{res.stderr}")


def verify_applied(openwrt_dir: Path, boards: list[BoardSpec]) -> None:
    f_leds = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/01_leds"
    f_net = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/02_network"
    f_wifi = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/hotplug.d/ieee80211/11_fix_wifi_mac"
    f_plat = openwrt_dir / "target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh"
    f_mk = openwrt_dir / "target/linux/mediatek/image/filogic.mk"

    leds_text = f_leds.read_text(encoding="utf-8")
    net_text = f_net.read_text(encoding="utf-8")
    wifi_text = f_wifi.read_text(encoding="utf-8")
    plat_text = f_plat.read_text(encoding="utf-8")
    mk_text = f_mk.read_text(encoding="utf-8")

    iface_s, iface_e = extract_function_span(net_text, "mediatek_setup_interfaces", f_net)
    macs_s, macs_e = extract_function_span(net_text, "mediatek_setup_macs", f_net)
    plat_s, plat_e = extract_function_span(plat_text, "platform_do_upgrade", f_plat)

    for board in boards:
        dts_dst = openwrt_dir / "target/linux/mediatek/dts" / board.dts_filename
        verify_dts(dts_dst, board)

        if not has_case_entry(leds_text, board.compat):
            die(f"Post-patch verification failed: {f_leds} missing {board.compat}")
        if not has_case_entry(net_text[iface_s:iface_e], board.compat):
            die(f"Post-patch verification failed: {f_net} mediatek_setup_interfaces missing {board.compat}")
        if not has_case_entry(net_text[macs_s:macs_e], board.compat):
            die(f"Post-patch verification failed: {f_net} mediatek_setup_macs missing {board.compat}")
        if not has_case_entry(wifi_text, board.compat):
            die(f"Post-patch verification failed: {f_wifi} missing {board.compat}")
        if not has_case_entry(plat_text[plat_s:plat_e], board.compat):
            die(f"Post-patch verification failed: {f_plat} platform_do_upgrade missing {board.compat}")
        for snippet in board.required_mk_snippets:
            if snippet not in mk_text:
                die(f"Post-patch verification failed: {f_mk} missing {snippet!r}")

    verify_shell_syntax([f_leds, f_net, f_wifi, f_plat])


def main() -> None:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Apply Ruijie RG-EW3000GX / RG-EW3000GX PRO board support into an OpenWrt checkout."
    )
    parser.add_argument(
        "openwrt_dir",
        type=Path,
        help="Path to the OpenWrt source tree root",
    )
    parser.add_argument(
        "--board",
        choices=("all", *BOARD_ORDER),
        default="all",
        help="Board(s) to apply (default: all)",
    )
    parser.add_argument(
        "--dts-dir",
        type=Path,
        default=repo_root / "dts",
        help="Directory containing board DTS files (default: <repo>/dts)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate anchors without modifying files",
    )
    args = parser.parse_args()

    openwrt_dir = args.openwrt_dir.resolve()
    dts_src_dir = args.dts_dir.resolve()
    selected = [BOARDS[b] for b in (BOARD_ORDER if args.board == "all" else (args.board,))]

    for board in selected:
        dts_src = dts_src_dir / board.dts_filename
        if not dts_src.is_file():
            die(f"DTS source file not found: {dts_src}")
        verify_dts(dts_src, board)

    dts_dst_dir = openwrt_dir / "target/linux/mediatek/dts"
    f_leds = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/01_leds"
    f_net = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/board.d/02_network"
    f_wifi = openwrt_dir / "target/linux/mediatek/filogic/base-files/etc/hotplug.d/ieee80211/11_fix_wifi_mac"
    f_plat = openwrt_dir / "target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh"
    f_mk = openwrt_dir / "target/linux/mediatek/image/filogic.mk"

    for required in [dts_dst_dir, f_leds, f_net, f_wifi, f_plat, f_mk]:
        if not required.exists():
            die(f"Expected OpenWrt path not found: {required}")

    for board in selected:
        dts_src = dts_src_dir / board.dts_filename
        dts_dst = dts_dst_dir / board.dts_filename
        if not args.dry_run:
            shutil.copy2(dts_src, dts_dst)
        print(f"[{'dry-run' if args.dry_run else 'copied'}] {dts_dst.relative_to(openwrt_dir)}")

    results = [
        (f_leds, patch_01_leds(f_leds, selected, args.dry_run)),
        (f_net, patch_02_network(f_net, selected, args.dry_run)),
        (f_wifi, patch_11_fix_wifi_mac(f_wifi, selected, args.dry_run)),
        (f_plat, patch_platform_sh(f_plat, selected, args.dry_run)),
        (f_mk, patch_filogic_mk(f_mk, selected, args.dry_run)),
    ]
    for path, status in results:
        tag = f"dry-run:{status}" if args.dry_run else status
        print(f"[{tag}] {path.relative_to(openwrt_dir)}")

    board_names = ", ".join(b.slug for b in selected)
    if not args.dry_run:
        verify_applied(openwrt_dir, selected)
        print(f"OK: Board files applied and verified ({board_names}).")
    else:
        print(f"OK: Dry-run succeeded; all anchors matched cleanly ({board_names}).")


if __name__ == "__main__":
    main()
