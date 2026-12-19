#!/usr/bin/env python3
"""Pre-flight check for nx2-ldn-server (container add-on, not part of upstream).

Checks everything the upstream PC_SERVER needs before touching a Switch 2:
environment/privileges, Python deps, nl80211, Wi-Fi adapter caps, channel,
rfkill, interface conflicts, TCP ports, user files (keys / NX1 FW / NX2 FW),
and a real short LDN AP bring-up (beacon + Action frame + monitor VIF + teardown)
using the upstream LdnAccessPoint class. No Switch 2 is contacted.

Exit code: 0 = no FAIL, 1 = at least one FAIL.
"""
from __future__ import annotations

import argparse
import errno
import fcntl
import logging
import os
import re
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

RESULTS: list[tuple[str, str, str]] = []
IFACE_BUSY: list[str] = []
KNOWN_GOOD_DRIVERS = {
    "rtl8xxxu": "TL-WN823N v2/v3 (RTL8192EU), vom Autor getestet",
    "rtw88_8822bu": "RTL8822BU (z. B. Archer T3U Plus), im Thread bestaetigt (#259)",
    "rtw_8822bu": "RTL8822BU (rtw88, neuere Kernel-Benennung)",
    "mt76x2u": "MT7612U, laut Autor kompatibel",
    "mt7921u": "MT7921AU, laut Autor kompatibel",
    "ath9k_htc": "AR9271, laut README kompatibel",
}


def rec(status: str, name: str, detail: str = "") -> None:
    RESULTS.append((status, name, detail))
    print(f"[{status:<4}] {name}" + (f" -> {detail}" if detail else ""), flush=True)


def run(*args: str, timeout: float = 10.0) -> subprocess.CompletedProcess[str]:
    return subprocess.run(list(args), capture_output=True, text=True, timeout=timeout, check=False)


def read(p: str | Path) -> str:
    try:
        return Path(p).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


# ---------------------------------------------------------------- environment
def check_environment() -> None:
    print("\n=== 1. Umgebung / Rechte ===")
    rec("PASS" if os.geteuid() == 0 else "FAIL", "Root im Container", f"euid={os.geteuid()}")
    rec("INFO", "Kernel", os.uname().release)
    rec("INFO", "Python", sys.version.split()[0])

    for tool, args in (("iw", ("iw", "--version")), ("ip", ("ip", "-V"))):
        path = shutil.which(tool)
        if not path:
            rec("FAIL", f"Tool {tool}", "nicht installiert")
            continue
        out = run(*args)
        rec("PASS", f"Tool {tool}", (out.stdout or out.stderr).strip().splitlines()[0] if (out.stdout or out.stderr) else path)

    try:
        import cryptography
        from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
        from cryptography.hazmat.primitives.ciphers.aead import AESCCM

        key = secrets.token_bytes(16)
        nonce = secrets.token_bytes(13)
        ct = AESCCM(key, tag_length=8).encrypt(nonce, b"ldn-test", b"aad")
        assert AESCCM(key, tag_length=8).decrypt(nonce, ct, b"aad") == b"ldn-test"
        enc = Cipher(algorithms.AES(key), modes.ECB()).encryptor()
        enc.update(b"\x00" * 16)
        rec("PASS", "cryptography (AES-ECB/CTR, AES-CCM)", cryptography.__version__)
    except Exception as exc:  # noqa: BLE001
        rec("FAIL", "cryptography", repr(exc))

    w = os.access("/proc/sys/net/ipv6/conf/all/disable_ipv6", os.W_OK)
    rec("PASS" if w else "FAIL", "/proc/sys/net beschreibbar (--privileged)", "" if w else "Container mit --privileged starten")

    try:
        s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0003))
        s.close()
        rec("PASS", "AF_PACKET Raw-Socket (CAP_NET_RAW)")
    except OSError as exc:
        rec("FAIL", "AF_PACKET Raw-Socket (CAP_NET_RAW)", str(exc))

    ifaces = sorted(os.listdir("/sys/class/net")) if os.path.isdir("/sys/class/net") else []
    host_like = any(i in ifaces for i in ("br0", "bond0", "docker0")) or any(i.startswith(("veth", "vnet")) for i in ifaces)
    rec("PASS" if host_like else "WARN", "Host-Netzwerk (--net=host)",
        "Host-Interfaces sichtbar" if host_like else f"nur {ifaces} sichtbar -> evtl. kein --net=host")

    modules = read("/proc/modules")
    for mod in ("cfg80211", "mac80211"):
        rec("PASS" if re.search(rf"^{mod} ", modules, re.M) else "WARN", f"Kernelmodul {mod}",
            "geladen" if re.search(rf"^{mod} ", modules, re.M) else "nicht in /proc/modules (evtl. fest im Kernel)")

    try:
        from ldn_nl80211 import Nl80211Socket

        nl = Nl80211Socket()
        fam = nl.family_id
        nl.close()
        rec("PASS", "Generic Netlink: nl80211-Familie", f"family_id={fam}")
    except Exception as exc:  # noqa: BLE001
        rec("FAIL", "Generic Netlink: nl80211-Familie", f"{exc!r} -> cfg80211 fehlt oder kein Host-Netzwerk")

    # TUN/TAP (nur fuer --mode ap-tap)
    tap = "nx2chk-tap"
    try:
        fd = os.open("/dev/net/tun", os.O_RDWR)
        fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH", tap.encode(), 0x0002 | 0x1000))
        os.close(fd)
        run("ip", "link", "del", tap)
        rec("PASS", "/dev/net/tun + TAP anlegen (fuer LDN_MODE=ap-tap)")
    except OSError as exc:
        rec("WARN", "/dev/net/tun + TAP anlegen (fuer LDN_MODE=ap-tap)", f"{exc} (nur fuer Fallback-Modus noetig)")


# ---------------------------------------------------------------- adapter
def parse_phy_info(text: str) -> dict:
    modes: set[str] = set()
    freqs: dict[int, str] = {}
    in_modes = False
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("Supported interface modes:"):
            in_modes = True
            continue
        if in_modes:
            if s.startswith("*"):
                modes.add(s.lstrip("* ").strip())
                continue
            in_modes = False
        m = re.match(r"\*\s+(\d+)(?:\.\d+)?\s+MHz\s+\[(\d+)\](.*)", s)
        if m:
            freqs[int(m.group(1))] = m.group(3).strip()
    combos = ""
    m = re.search(r"valid interface combinations:(.*?)(?:\n\t\S|\Z)", text, re.S)
    if m:
        combos = " ".join(m.group(1).split())
    return {
        "modes": modes,
        "freqs": freqs,
        "ctrl_port": "CONTROL_PORT_OVER_NL80211" in text,
        "combos": combos,
    }


def check_adapter(iface_req: str, channel: int) -> str | None:
    print("\n=== 2. WLAN-Adapter / Treiber ===")
    from nx2_ldn_server import discover_wireless_interfaces
    from ldn_nl80211 import CHANNELS

    adapters = discover_wireless_interfaces()
    if not adapters:
        rec("FAIL", "WLAN-Interface vorhanden",
            "keins unter /sys/class/net/*/phy80211 -> Treiber im Host-Kernel fehlt / Stick nicht erkannt")
        usb = Path("/sys/bus/usb/devices")
        if usb.is_dir():
            for d in sorted(usb.iterdir()):
                vid, pid = read(d / "idVendor"), read(d / "idProduct")
                if vid in ("2357", "0bda", "0e8d", "148f", "0cf3"):
                    rec("INFO", "USB-WLAN-Geraet gesehen", f"{vid}:{pid} {read(d / 'product')} (kein Treiber gebunden?)")
        return None

    for a in adapters:
        rec("INFO", f"Interface {a.ifname}", f"phy={a.phy} driver={a.driver} mac={a.mac} AP={a.has_ap} MON={a.has_monitor} CTRL={a.has_ctrl_port}")

    if iface_req == "auto":
        usable = [a for a in adapters if a.score >= 0]
        if not usable:
            rec("FAIL", "Kompatibler Adapter (AP + monitor + CONTROL_PORT_OVER_NL80211)", "keiner")
            return None
        ad = max(usable, key=lambda a: (a.score, a.ifname))
    else:
        match = [a for a in adapters if a.ifname == iface_req]
        if not match:
            rec("FAIL", f"Interface {iface_req}", "existiert nicht")
            return None
        ad = match[0]
    rec("PASS", "Gewaehltes Interface", ad.ifname)

    dev = Path(f"/sys/class/net/{ad.ifname}/device")
    usbdir = dev.resolve().parent if dev.exists() else None
    if usbdir and (usbdir / "idVendor").exists():
        rec("INFO", "USB-ID", f"{read(usbdir / 'idVendor')}:{read(usbdir / 'idProduct')} {read(usbdir / 'manufacturer')} {read(usbdir / 'product')} speed={read(usbdir / 'speed')}Mbit/s")
    if ad.driver in KNOWN_GOOD_DRIVERS:
        rec("PASS", "Treiber", f"{ad.driver}: {KNOWN_GOOD_DRIVERS[ad.driver]}")
    elif ad.driver == "iwlwifi":
        rec("WARN", "Treiber", "iwlwifi: laut Autor vermeiden (verwirft LDN/AP-Frames)")
    else:
        rec("WARN", "Treiber", f"{ad.driver}: im Thread nicht bestaetigt")

    info = run("iw", "phy", ad.phy, "info").stdout
    caps = parse_phy_info(info)
    rec("PASS" if "AP" in caps["modes"] else "FAIL", "Modus AP")
    rec("PASS" if "monitor" in caps["modes"] else "FAIL", "Modus monitor")
    rec("PASS" if caps["ctrl_port"] else "FAIL", "CONTROL_PORT_OVER_NL80211")
    if caps["combos"]:
        has_combo = "AP" in caps["combos"] and "monitor" in caps["combos"]
        rec("PASS" if has_combo else "WARN", "Interface-Kombination AP + monitor", caps["combos"][:160])
    else:
        rec("WARN", "Interface-Kombination AP + monitor", "keine Angabe von iw (Funktionstest entscheidet)")

    freq = CHANNELS[channel]
    flags = caps["freqs"].get(freq)
    if flags is None:
        rec("FAIL", f"Kanal {channel} ({freq} MHz)", "vom Adapter nicht unterstuetzt")
    elif "disabled" in flags or "no IR" in flags or "radar" in flags:
        rec("FAIL", f"Kanal {channel} ({freq} MHz)", f"eingeschraenkt: {flags} -> Regdomain pruefen")
    else:
        rec("PASS", f"Kanal {channel} ({freq} MHz)", flags or "frei")
    reg = run("iw", "reg", "get").stdout
    m = re.search(r"country (\S+):", reg)
    rec("INFO", "Regdomain", m.group(1) if m else "unbekannt")

    rfk = Path("/sys/class/rfkill")
    blocked = []
    if rfk.is_dir():
        for r in rfk.iterdir():
            if read(r / "type") == "wlan" and (read(r / "soft") == "1" or read(r / "hard") == "1"):
                blocked.append(f"{read(r / 'name')} soft={read(r / 'soft')} hard={read(r / 'hard')}")
    rec("FAIL" if blocked else "PASS", "rfkill", ", ".join(blocked) if blocked else "nicht blockiert")

    devinfo = run("iw", "dev", ad.ifname, "info").stdout
    m = re.search(r"type (\S+)", devinfo)
    rec("INFO", "Aktueller Interface-Typ", m.group(1) if m else "?")
    link = run("iw", "dev", ad.ifname, "link").stdout
    itype = m.group(1) if m else "?"
    if "Connected to" in link:
        IFACE_BUSY.append("mit einem WLAN verbunden")
    if itype not in ("managed", "?"):
        IFACE_BUSY.append(f"Typ {itype} (laeuft evtl. ein anderer AP/Server?)")
    addr = run("ip", "-4", "-o", "addr", "show", "dev", ad.ifname).stdout.strip()
    if addr and "169.254." not in addr:
        IFACE_BUSY.append(f"IPv4 {addr.split()[3]} (vom Host verwaltet, z. B. Unraid-Netzwerkeinstellungen)")
    if IFACE_BUSY:
        rec("FAIL", "Interface frei", "; ".join(IFACE_BUSY) + " -> Live-Test wird NICHT ausgefuehrt")
    else:
        rec("PASS", "Interface frei", "managed, nicht verbunden, keine Host-IP")
    stale = [n for n in ("ldn_mon", "ldn-tap") if os.path.exists(f"/sys/class/net/{n}")]
    if stale:
        for n in stale:
            run("ip", "link", "del", n)
        rec("WARN", "Altlasten", f"{stale} von frueherem Lauf entfernt")
    return ad.ifname


# ---------------------------------------------------------------- ports
def check_ports() -> None:
    print("\n=== 3. Ports ===")
    for port in (55555, 55556):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("0.0.0.0", port))
            rec("PASS", f"TCP {port} frei")
        except OSError as exc:
            rec("FAIL", f"TCP {port} frei", f"{exc} -> anderer Prozess/Container belegt den Port")
        finally:
            s.close()


# ---------------------------------------------------------------- files
def check_files(prod_keys: str, nx1_fw: str, fw_dir: str, required: bool = False):
    print("\n=== 4. Dateien (Keys / Firmware) ===")
    sec = None
    if not (prod_keys and nx1_fw):
        rec("FAIL" if required else "WARN", "Keys/NX1_FW", "nicht vorhanden -> Datei-Checks uebersprungen, Funktionstest mit Zufalls-Keys")
    else:
        try:
            from nx1_keys import extract_all_nx1_secrets, load_prod_keys

            keys = load_prod_keys(Path(prod_keys))
            mk = sorted(k for k in keys if re.fullmatch(r"master_key_[0-9a-f]{2}", k))
            rec("INFO", "prod.keys", f"{len(keys)} Keys, hoechster master_key: {mk[-1] if mk else 'keiner'}")
            sec = extract_all_nx1_secrets(Path(prod_keys), Path(nx1_fw))
            rec("PASS", "Secrets aus prod.keys + NX1_FW extrahiert", "HMAC-Key, LCS-Passphrase, LDN-Keys")
        except Exception as exc:  # noqa: BLE001
            rec("FAIL", "Secrets aus prod.keys + NX1_FW", f"{exc} -> prod.keys passt nicht zu NX1_FW oder zu alt (Lockpick_RCM_PRO)")
    if not fw_dir:
        rec("FAIL" if required else "WARN", "Switch-2-Firmware", "nicht vorhanden -> uebersprungen")
        return sec
    try:
        from nx2_pc_server import load_firmware_catalog

        t0 = time.time()
        cat = load_firmware_catalog(Path(fw_dir), verify_sha256=True, exfat_only=False)
        total = sum(f.size for f in cat.files_by_id.values()) / (1024 * 1024)
        sys_meta = cat.sysupdate_meta
        rec("PASS", "Switch-2-Firmware SHA-256", f"{len(cat.files_by_id)} NCAs, {len(cat.metas_by_key)} Metas, {total:.1f} MB, {time.time() - t0:.0f}s")
        if sys_meta is None:
            rec("FAIL", "SystemUpdate-Meta", "fehlt")
        else:
            rec("PASS", "SystemUpdate-Meta", f"0x{sys_meta.title_id:016x} v0x{sys_meta.version:08x} has_exfat={cat.has_exfat}")
        from validate_fw import validate

        res = validate(Path(fw_dir), verify_sha256=True)
        if res.ok:
            rec("PASS", "Firmware-Vollstaendigkeit", f"{res.content_present}/{res.content_refs} referenzierte Content-NCAs vorhanden, Groesse + SHA-256 passend, jede .cnmt mit .cnmt.nca")
        else:
            rec("FAIL", "Firmware-Vollstaendigkeit", f"{len(res.errors)} Fehler, z. B.: " + " | ".join(res.errors[:3]))
        for w in res.warnings:
            rec("WARN", "Firmware-Plausibilitaet", w)
        if len(cat.files_by_id) != 299 or len(cat.metas_by_key) != 150:
            rec("INFO", "Paketgroesse", f"{len(cat.files_by_id)} NCAs / {len(cat.metas_by_key)} Metas (bekanntes 23.0.1-Standardpaket: 299 / 150) - nur Plausibilitaet")
        tids = {k[0] for k in cat.metas_by_key}
        has84e = 0x040000000000084E in tids
        rec("INFO", "Paketinhalt 0x040000000000084e", ("enthalten" if has84e else "nicht enthalten")
            + " - ob eine Konsole dieses Paket anfordert, haengt von der Konsole ab und zeigt nur MODE=probe")
        if res.submetas_absent:
            rec("INFO", "Vom SystemUpdate gelistet, nicht im Paket",
                ", ".join(f"0x{t:016x}" for t, _v, _ty in res.submetas_absent[:10]) + (" ..." if len(res.submetas_absent) > 10 else ""))
    except Exception as exc:  # noqa: BLE001
        rec("FAIL", "Switch-2-Firmware", str(exc))
    return sec


# ---------------------------------------------------------------- live AP
def check_live_ap(ifname: str, channel: int, mode: str, sec, hold: float) -> None:
    print(f"\n=== 5. Funktionstest: LDN-AP live (mode={mode}, {hold:.0f}s) ===")
    from ldn_nl80211 import LdnAccessPoint
    from lcs_host import build_lcs_advertise_data
    from nx1_keys import Nx1Secrets

    if sec is None:
        sec = Nx1Secrets(*(secrets.token_bytes(n) for n in (32, 16, 16, 16, 32, 16, 16, 16)))
    ap = LdnAccessPoint(ifname=ifname, channel=channel, secrets_obj=sec,
                        application_data=build_lcs_advertise_data(nickname="NX2CHECK"), mode=mode)
    started = False
    try:
        ap.start()
        started = True
        rec("PASS", f"[{mode}] SET_INTERFACE AP + START_AP + CCMP-Key + Frame-Registrierung")
        t = re.search(r"type (\S+)", run("iw", "dev", ifname, "info").stdout)
        rec("PASS" if t and t.group(1) == "AP" else "FAIL", f"[{mode}] Interface im AP-Modus", t.group(1) if t else "?")
        mon = os.path.exists("/sys/class/net/ldn_mon")
        rec("PASS" if mon else "FAIL", f"[{mode}] Monitor-VIF ldn_mon parallel zum AP")
        if mode == "ap-tap":
            rec("PASS" if os.path.exists("/sys/class/net/ldn-tap") else "FAIL", f"[{mode}] TAP ldn-tap")
        ap._send_advertisement()  # noqa: SLF001
        if ap._action_via_monitor and mode == "ap":  # noqa: SLF001
            rec("WARN", f"[{mode}] Action-Frame-TX", "NL80211_CMD_FRAME abgelehnt -> Fallback ueber Monitor (funktioniert, aber langsamer)")
        else:
            rec("PASS", f"[{mode}] Action-Frame-TX (LDN-Advertisement)", "via monitor" if ap._action_via_monitor else "via nl80211")  # noqa: SLF001
        end = time.time() + hold
        sent = 1
        while time.time() < end:
            time.sleep(0.1)
            ap._send_advertisement()  # noqa: SLF001
            sent += 1
        rec("PASS", f"[{mode}] Advertisements gesendet", f"{sent} in {hold:.0f}s ohne Fehler")
    except Exception as exc:  # noqa: BLE001
        rec("FAIL", f"[{mode}] AP-Start", f"{exc!r}")
    finally:
        try:
            ap.stop()
        except Exception as exc:  # noqa: BLE001
            rec("WARN", f"[{mode}] AP-Stop", repr(exc))
        for n in ("ldn_mon", "ldn-tap"):
            if os.path.exists(f"/sys/class/net/{n}"):
                run("ip", "link", "del", n)
        t = re.search(r"type (\S+)", run("iw", "dev", ifname, "info").stdout)
        if started:
            rec("PASS" if t and t.group(1) == "managed" else "WARN", f"[{mode}] Aufraeumen", f"Interface wieder {t.group(1) if t else '?'}")


# ---------------------------------------------------------------- main
def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--iface", default="auto")
    p.add_argument("--channel", type=int, default=1)
    p.add_argument("--prod-keys", default="")
    p.add_argument("--nx1-fw", default="")
    p.add_argument("--fw-dir", default="")
    p.add_argument("--hold", type=float, default=5.0)
    p.add_argument("--skip-live", action="store_true")
    p.add_argument("--report", default="")
    p.add_argument("--require-files", action="store_true", help="fehlende Keys/Firmware = FAIL statt WARN")
    a = p.parse_args()
    logging.basicConfig(level=logging.INFO, format="        %(levelname)s %(message)s")

    check_environment()
    ifname = check_adapter(a.iface, a.channel)
    check_ports()
    sec = check_files(a.prod_keys, a.nx1_fw, a.fw_dir, required=a.require_files)
    fails_before_live = any(s == "FAIL" for s, _, _ in RESULTS)
    if a.skip_live:
        rec("INFO", "Funktionstest", "uebersprungen (--skip-live)")
    elif ifname is None:
        rec("FAIL", "Funktionstest", "kein nutzbares Interface")
    elif IFACE_BUSY:
        rec("FAIL", "Funktionstest", "uebersprungen: Interface ist belegt (siehe 'Interface frei')")
    else:
        check_live_ap(ifname, a.channel, "ap", sec, a.hold)
        if os.path.exists("/dev/net/tun"):
            check_live_ap(ifname, a.channel, "ap-tap", sec, min(a.hold, 3.0))
    _ = fails_before_live

    fails = [r for r in RESULTS if r[0] == "FAIL"]
    warns = [r for r in RESULTS if r[0] == "WARN"]
    print("\n=== Ergebnis ===")
    print(f"PASS={sum(1 for r in RESULTS if r[0] == 'PASS')}  WARN={len(warns)}  FAIL={len(fails)}")
    for s, n, d in fails + warns:
        print(f"  [{s}] {n}" + (f" -> {d}" if d else ""))
    print("Preflight ohne FAIL" if not fails else "NICHT BEREIT - FAIL-Punkte beheben")
    if a.report:
        try:
            with open(a.report, "w", encoding="utf-8") as f:
                for s, n, d in RESULTS:
                    f.write(f"[{s}] {n}" + (f" -> {d}" if d else "") + "\n")
        except OSError as exc:
            print(f"Report nicht schreibbar: {exc}")
    return 1 if fails else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except OSError as exc:
        if exc.errno == errno.EPERM:
            print("EPERM -> Container mit --privileged und --net=host starten")
        raise
