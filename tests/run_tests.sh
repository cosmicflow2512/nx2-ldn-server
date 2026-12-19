#!/usr/bin/env bash
# Regression tests for the container add-ons (entrypoint.sh, extract_fw.py,
# instance_lock.py, serve_watch.py, firewall isolation).
# No Wi-Fi stick, no Switch 2, no real keys/firmware needed: upstream calls are stubbed.
# Firewall tests need root + iptables/ip6tables (CI runs this with sudo).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
PASS=0; FAIL=0
ok()   { echo "PASS  $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# ---------------------------------------------------------------- stubs
STUB="$T/app"; mkdir -p "$STUB"
cp "$ROOT"/app/extract_fw.py "$ROOT"/app/instance_lock.py "$ROOT"/app/serve_watch.py "$STUB/"
cat > "$STUB/nx2_pc_server.py" <<'PY'
# Stub of the upstream catalog loader: accepts a folder when every .cnmt has a .cnmt.nca
# and no file is named BAD*. Real SHA-256 checks are upstream's job.
from pathlib import Path
class _M:
    version = 0x5c01753c
    title_id = 0x0400000000000816
class _C:
    def __init__(s, d):
        files = [p.name for p in Path(d).iterdir()]
        if any(f.startswith("BAD") for f in files):
            raise ValueError("SHA-256 mismatch (stub)")
        s.files_by_id = {f: 1 for f in files if f.endswith(".nca")}
        s.metas_by_key = {(0x0400000000000816 if i == 0 else i, 1, 1): 1 for i, f in enumerate(sorted(files)) if f.endswith(".cnmt") and not f.endswith(".cnmt.nca")}
        s.sysupdate_meta = _M() if s.metas_by_key else None
def load_firmware_catalog(d, verify_sha256=True, exfat_only=False):
    return _C(d)
PY
cat > "$STUB/nx2_ldn_server.py" <<'PY'
import signal, sys, time
if "--self-test" in sys.argv: print("[PASS] stub self-test"); sys.exit(0)
if "--detect-iface" in sys.argv: print("wlan0"); sys.exit(0)
signal.signal(signal.SIGTERM, lambda *a: (print("stub server: SIGTERM -> cleanup"), sys.exit(0)))
print("LDN AP LIVE! (stub)", flush=True)
while True: time.sleep(0.2)
PY
cat > "$STUB/preflight.py" <<'PY'
import sys
print("stub preflight", " ".join(sys.argv[1:]))
sys.exit(0)
PY

mkzip() {  # $1=zip  $2..=member names (content = name)
    python3 - "$@" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_STORED)
for n in sys.argv[2:]:
    z.writestr("NX2_23_0_1/" + n, ("data-" + n) * 50)
z.close()
PY
}
GOOD=(a.cnmt a.cnmt.nca b.cnmt b.cnmt.nca c.nca d.nca)

# ---------------------------------------------------------------- extract_fw.py
echo "== extract_fw.py"
D="$T/x1"; mkdir -p "$D"; mkzip "$D/Switch2-Firmware.zip" "${GOOD[@]}"
python3 "$STUB/extract_fw.py" "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" >/dev/null; rc=$?
check "gueltiges ZIP wird entpackt (rc=0)" '[[ $rc -eq 0 ]]'
check "Marker .complete vorhanden" '[[ -f $D/firmwares/NX2_from_zip/.complete ]]'
check "kein tmp-Ordner uebrig" '[[ -z $(ls -A $D/firmwares | grep tmp) ]]'
python3 "$STUB/extract_fw.py" "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" | grep -q "nichts zu tun"
check "zweiter Lauf entpackt nicht erneut" '[[ $? -eq 0 ]]'

D="$T/x2"; mkdir -p "$D"; mkzip "$D/Switch2-Firmware.zip" "${GOOD[@]}"
python3 - "$D/Switch2-Firmware.zip" <<'PY'
import sys
p = sys.argv[1]; b = bytearray(open(p, "rb").read())
i = b.find(b"data-c.nca"); b[i + 5] ^= 0xFF   # flip a byte inside stored data -> CRC mismatch
open(p, "wb").write(b)
PY
python3 "$STUB/extract_fw.py" "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" >/dev/null; rc=$?
check "beschaedigtes ZIP (CRC) -> rc=1" '[[ $rc -eq 1 ]]'
check "beschaedigtes ZIP -> kein Zielordner" '[[ ! -e $D/firmwares/NX2_from_zip ]]'
check "beschaedigtes ZIP -> kein tmp-Ordner" '[[ -z $(ls -A $D/firmwares) ]]'

D="$T/x3"; mkdir -p "$D"; mkzip "$D/Switch2-Firmware.zip" a.cnmt a.cnmt.nca b.cnmt c.nca
python3 "$STUB/extract_fw.py" "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" >/dev/null; rc=$?
check "unvollstaendiges ZIP (.cnmt != .cnmt.nca) -> rc=1" '[[ $rc -eq 1 && ! -e $D/firmwares/NX2_from_zip ]]'

D="$T/x4"; mkdir -p "$D"; mkzip "$D/Switch2-Firmware.zip" "${GOOD[@]}" BADx.nca
python3 "$STUB/extract_fw.py" "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" >/dev/null; rc=$?
check "SHA-256-Fehler (Katalog) -> rc=1, nichts uebernommen" '[[ $rc -eq 1 && ! -e $D/firmwares/NX2_from_zip ]]'

# ---------------------------------------------------------------- resolve_files
echo "== resolve_files (entrypoint.sh)"
res() {  # $1=data dir, env passthrough; prints NX2_DIR and rc
    ( export DATA_DIR="$1" APP_DIR="$STUB" ENTRYPOINT_SOURCE_ONLY=1 EXTRA_ARGS="${EXTRA_ARGS:-}"
      source "$ROOT/entrypoint.sh"; resolve_files >/dev/null 2>&1; echo "rc=$? nx2=$NX2_DIR" )
}
mkbase() { mkdir -p "$1"; touch "$1/prod.keys"; python3 -c "import zipfile;zipfile.ZipFile('$1/Switch1-Firmware 23.0.1.zip','w').writestr('x.nca','x')"; }

D="$T/r1"; mkbase "$D"; mkzip "$D/Switch2-Firmware.23.0.1.zip" "${GOOD[@]}"
mkdir -p "$D/firmwares/NX2_from_zip"; echo partial > "$D/firmwares/NX2_from_zip/a.cnmt"   # abgebrochene Extraktion (alt)
out=$(res "$D")
check "abgebrochene Extraktion wird verworfen und neu entpackt" '[[ $out == "rc=0 nx2=$D/firmwares/NX2_from_zip" && -f $D/firmwares/NX2_from_zip/.complete && -f $D/firmwares/NX2_from_zip/c.nca ]]'

D="$T/r2"; mkbase "$D"; mkdir -p "$D/firmwares/A" "$D/firmwares/B"; touch "$D/firmwares/A/x.cnmt" "$D/firmwares/B/y.cnmt"
out=$(res "$D")
check "mehrere Firmware-Ordner -> Fehler (rc!=0, keine Wahl)" '[[ $out == "rc=1 nx2=" ]]'
out=$(FW_DIR=firmwares/B res "$D")
check "explizit gesetztes FW_DIR wird verwendet" '[[ $out == "rc=0 nx2=$D/firmwares/B" ]]'
out=$(FW_DIR=firmwares/NOPE res "$D")
check "FW_DIR ohne .cnmt -> Fehler" '[[ $out == "rc=1 nx2=" ]]'
out=$(EXTRA_ARGS="--fw-dir /data/x" res "$D")
check "--fw-dir in EXTRA_ARGS wird abgelehnt" '[[ $out == rc=1* ]]'

D="$T/r3"; mkbase "$D"; rm "$D/prod.keys"; mkdir -p "$D/firmwares/A"; touch "$D/firmwares/A/x.cnmt"
check "fehlende prod.keys -> rc!=0" '[[ $(res "$D") == rc=1* ]]'
D="$T/r4"; mkdir -p "$D/firmwares/A"; touch "$D/prod.keys" "$D/firmwares/A/x.cnmt"
check "fehlende Switch-1-Firmware -> rc!=0" '[[ $(res "$D") == rc=1* ]]'
D="$T/r5"; mkbase "$D"
check "fehlende Switch-2-Firmware -> rc!=0" '[[ $(res "$D") == "rc=1 nx2=" ]]'

# ---------------------------------------------------------------- MODE=check exit codes
echo "== MODE=check (Exit-Codes, kein falsches ALLES OK)"
runcheck() { DATA_DIR="$1" APP_DIR="$STUB" MODE=check NET_ISOLATE=0 IFACE=auto CHANNEL=1 EXTRA_ARGS="" FW_DIR="${FW_DIR:-}" bash "$ROOT/entrypoint.sh" 2>&1; }
out=$(runcheck "$T/r5"); rc=$?
check "check ohne Switch-2-Firmware -> rc!=0" '[[ $rc -ne 0 ]]'
check "check ohne Switch-2-Firmware -> kein 'ALLES OK'" '! grep -q "ALLES OK" <<<"$out"'
out=$(runcheck "$T/r2"); rc=$?
check "check mit mehreren Ordnern -> rc!=0, kein 'ALLES OK'" '[[ $rc -ne 0 ]] && ! grep -q "ALLES OK" <<<"$out"'
out=$(FW_DIR=firmwares/A runcheck "$T/r2"); rc=$?
check "check mit FW_DIR -> rc=0 und Selftest gelaufen" '[[ $rc -eq 0 ]] && grep -q "Upstream-Selftest PASS" <<<"$out" && grep -q "ALLES OK" <<<"$out"'

# ---------------------------------------------------------------- instance lock
echo "== Instanz-Sperre"
python3 "$STUB/instance_lock.py" > "$T/lock1" & L1=$!
sleep 0.5
out=$(runcheck "$T/r2"); rc=$?
check "zweite Instanz bricht ab (rc=4)" '[[ $rc -eq 4 ]] && grep -q "andere nx2-ldn-server-Instanz" <<<"$out"'
kill $L1 2>/dev/null; wait $L1 2>/dev/null
sleep 0.3
out=$(FW_DIR=firmwares/A runcheck "$T/r2"); rc=$?
check "nach Ende der ersten Instanz laeuft die naechste (Sperre freigegeben)" '[[ $rc -eq 0 ]]'

# ---------------------------------------------------------------- firewall (root)
if [[ "$(id -u)" -eq 0 ]] && command -v iptables-nft >/dev/null && iptables-nft -S INPUT >/dev/null 2>&1; then
    echo "== Firewall (IPv4 + IPv6, eigene Ketten)"
    fw() { ( export ENTRYPOINT_SOURCE_ONLY=1 APP_DIR="$STUB" IPT_BACKEND=nft; source "$ROOT/entrypoint.sh"; "$@" ) ; }
    # fremde Kette einer "anderen Instanz" anlegen
    iptables-nft -N NX2_ffffff_IN; iptables-nft -I INPUT 1 -j NX2_ffffff_IN
    out=$(fw bash -c 'source '"$ROOT"'/entrypoint.sh; isolate_up testif0 && isolate_verify && echo UP_OK; iptables-nft -S | grep -c "^-N ${CH_PREFIX}_"; isolate_down; iptables-nft -S | grep -c "^-N ${CH_PREFIX}_" ' 2>&1)
    check "isolate_up + verify (IPv4)" 'grep -q UP_OK <<<"$out"'
    check "isolate_down entfernt nur eigene Ketten" 'iptables-nft -S | grep -q "^-N NX2_ffffff_IN"'
    # IPv6-Regeln: if_inet6 vortaeuschen ist nicht moeglich; direkt mit V6=1 pruefen
    # IPv6 kann im Testsystem im Kernel aus sein: pick_iptables ueberschreiben, damit ip6tables sicher mitlaeuft
    out6=$(fw bash -c 'source '"$ROOT"'/entrypoint.sh
        pick_iptables() { IPT=iptables-nft; IP6T=ip6tables-nft; V6=1; return 0; }
        isolate_up testif0 && isolate_verify && echo V6_OK
        ip6tables-nft -S INPUT | sed -n 2p; isolate_down; ip6tables-nft -S | grep -c "^-N ${CH_PREFIX}_"' 2>&1)
    check "IPv6-Regeln (ip6tables) gesetzt und verifiziert" 'grep -q V6_OK <<<"$out6"'
    check "IPv6-Regeln nach isolate_down entfernt" '[[ $(tail -1 <<<"$out6") == 0 ]]'
    # stale cleanup mit Sperre
    out=$(fw bash -c 'source '"$ROOT"'/entrypoint.sh; cleanup_stale' 2>&1)
    check "cleanup_stale entfernt Ketten abgestuerzter Laeufe" '! iptables-nft -S | grep -q "^-N NX2_ffffff_IN"'

    echo "== MODE=serve: SIGTERM, Aufraeumen, Exit-Code"
    D="$T/s1"; mkbase "$D"; mkdir -p "$D/firmwares/A"; touch "$D/firmwares/A/x.cnmt"
    ( DATA_DIR="$D" APP_DIR="$STUB" MODE=serve NET_ISOLATE=1 IPT_BACKEND=nft IFACE=auto CHANNEL=1 LDN_MODE=ap \
      EXTRA_ARGS="" CARRIER_TID="" CARRIER_VER="" HAS_EXFAT="" DRY_RUN=0 VERBOSE=0 FW_DIR="" \
      bash "$ROOT/entrypoint.sh" > "$T/serve.log" 2>&1 ) & SP=$!
    for _ in $(seq 1 40); do grep -q "LDN AP LIVE" "$T/serve.log" && break; sleep 0.25; done
    during=$(iptables-nft -S | grep -c "^-N NX2_")
    kill -TERM $SP; wait $SP; rc=$?
    check "serve setzt Isolation (Ketten vorhanden waehrend Lauf)" '[[ $during -ge 3 ]]'
    check "serve beendet sich nach SIGTERM mit rc=0" '[[ $rc -eq 0 ]]'
    check "Server-Kindprozess bekam SIGTERM" 'grep -q "stub server: SIGTERM" "$T/serve.log"'
    check "Isolation nach Stop entfernt" '[[ $(iptables-nft -S | grep -c "^-N NX2_") -eq 0 ]]'
else
    echo "SKIP  Firewall-/serve-Tests (nicht root oder kein iptables-nft)"
fi

rm -rf "$T"
echo
echo "Ergebnis: PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
