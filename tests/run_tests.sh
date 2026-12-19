#!/usr/bin/env bash
# Regression tests for the container add-ons (entrypoint.sh, extract_fw.py, validate_fw.py,
# nx2_probe.py, serve_watch.py, preflight.py, instance_lock.py, firewall isolation).
# Uses the REAL upstream catalog loader (nx2_pc_server.py) on synthetic firmware in the
# real on-disk format (tests/mkfw.py). Stubbed: the LDN server itself (no Wi-Fi, no Switch 2).
# Firewall / serve tests need root + iptables-nft (CI runs this with sudo).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
PASS=0; FAIL=0
ok()   { echo "PASS  $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }
MKFW="python3 $ROOT/tests/mkfw.py"

# ---------------------------------------------------------------- test app dir
STUB="$T/app"; mkdir -p "$STUB"
cp "$ROOT"/app/{extract_fw.py,validate_fw.py,instance_lock.py,serve_watch.py,nx2_probe.py,preflight.py,nx2_pc_server.py,nx1_keys.py,ldn_nl80211.py,lcs_host.py,iface_state.py} "$STUB/"
cp "$ROOT/tests/stub_ldn_server.py" "$STUB/nx2_ldn_server.py"
cp "$ROOT/app/nx2_ldn_server.py" "$STUB/nx2_ldn_server_upstream.py"
cp "$ROOT/app/args_guard.py" "$STUB/"
mkdir -p "$T/stubpf"; cp "$STUB"/* "$T/stubpf/"
# App-Dir mit "freiem" Interface fuer Ablaeufe ueber den Entrypoint (kein echter Stick im Test)
FREE="$T/appfree"; mkdir -p "$FREE"; cp "$STUB"/* "$FREE/"
printf 'import sys; print("[iface] stub: frei"); sys.exit(0)\n' > "$FREE/iface_state.py"
cat > "$T/stubpf/preflight.py" <<'PY'
import sys; print("stub preflight", " ".join(sys.argv[1:])); sys.exit(0)
PY
zipdir() {  # $1=folder $2=zip
    python3 - "$1" "$2" <<'PY'
import sys, zipfile, os
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(dst, "w", zipfile.ZIP_STORED) as z:
    for n in sorted(os.listdir(src)):
        z.write(os.path.join(src, n), "NX2_23_0_1/" + n)
PY
}
mkbase() { mkdir -p "$1"; touch "$1/prod.keys"; python3 -c "import zipfile;zipfile.ZipFile('$1/Switch1-Firmware 23.0.1.zip','w').writestr('x.nca','x')"; }

# ---------------------------------------------------------------- validate_fw.py
echo "== validate_fw.py (Vollstaendigkeit)"
V="python3 $STUB/validate_fw.py"
$MKFW "$T/v/ok";                          $V "$T/v/ok"   >/dev/null; check "vollstaendiges Paket -> rc=0" '[[ $? -eq 0 ]]'
$MKFW "$T/v/dc" --drop-content 1;         $V "$T/v/dc"   >/dev/null; rc=$?
check "referenzierte Content-NCA fehlt -> rc=1" '[[ $rc -eq 1 ]]'
python3 -c "import sys;sys.path.insert(0,'$STUB');from nx2_pc_server import load_firmware_catalog as L;from pathlib import Path;L(Path('$T/v/dc'))" 2>/dev/null
check "  (Upstream-Loader allein akzeptiert dieses Paket - Luecke bestaetigt)" '[[ $? -eq 0 ]]'
$MKFW "$T/v/dm" --drop-meta-nca 2;        $V "$T/v/dm"   >/dev/null; check "Meta-NCA zu einer .cnmt fehlt -> rc=1" '[[ $? -eq 1 ]]'
$MKFW "$T/v/bs" --bad-size 0;             $V "$T/v/bs"   >/dev/null; check "Groesse passt nicht zur CNMT -> rc=1" '[[ $? -eq 1 ]]'
$MKFW "$T/v/or" --orphan;                 out=$($V "$T/v/or"); rc=$?
check "verwaiste Content-NCA -> WARN, rc=0" '[[ $rc -eq 0 ]] && grep -q "WARN" <<<"$out"'
$MKFW "$T/v/tm" --truncate-meta 4;       $V "$T/v/tm"   >/dev/null; check "abgeschnittene SystemUpdate-Metatabelle -> rc=1" '[[ $? -eq 1 ]]'
$MKFW "$T/v/la" --list-absent 0x040000000000084e; out=$($V "$T/v/la"); rc=$?
check "vom SystemUpdate gelistet, nicht im Paket -> nur INFO (rc=0)" '[[ $rc -eq 0 ]] && grep -q "INFO: 1 vom SystemUpdate" <<<"$out"'

# ---------------------------------------------------------------- extract_fw.py
echo "== extract_fw.py"
X="python3 $STUB/extract_fw.py"
D="$T/x1"; mkdir -p "$D"; zipdir "$T/v/ok" "$D/Switch2-Firmware.zip"
$X "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" >/dev/null; rc=$?
check "gueltiges ZIP -> rc=0, Marker, kein tmp" '[[ $rc -eq 0 && -f $D/firmwares/NX2_from_zip/.complete && -z $(ls -A $D/firmwares | grep -v NX2_from_zip) ]]'
$X "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" | grep -q "nichts zu tun"
check "zweiter Lauf entpackt nicht erneut" '[[ $? -eq 0 ]]'
# gleicher Name, gleiche Groesse, gleiche mtime, anderer Inhalt -> erkannt (SHA-256 statt Metadaten)
python3 - "$D/Switch2-Firmware.zip" <<'PY'
import sys, os, zipfile
p = sys.argv[1]; st = os.stat(p); b = bytearray(open(p, "rb").read())
z = zipfile.ZipFile(p); info = z.infolist()[-1]; z.close()
off = info.header_offset + 30 + len(info.filename.encode()) + len(info.extra)
b[off] ^= 0x01; open(p, "wb").write(b); os.utime(p, (st.st_atime, st.st_mtime))
PY
out=$($X "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip"); rc=$?
check "ZIP-Inhalt geaendert (gleiche Groesse/mtime) -> erkannt, CRC-Fehler, rc=1" '[[ $rc -eq 1 ]] && ! grep -q "nichts zu tun" <<<"$out"'
check "  alter, vollstaendiger Ordner bleibt unveraendert" '[[ -f $D/firmwares/NX2_from_zip/.complete ]]'

D="$T/x2"; mkdir -p "$D"; zipdir "$T/v/dc" "$D/Switch2-Firmware.zip"
$X "$D/Switch2-Firmware.zip" "$D/firmwares/NX2_from_zip" >/dev/null; rc=$?
check "ZIP mit fehlender referenzierter NCA -> rc=1, kein Ordner" '[[ $rc -eq 1 && ! -e $D/firmwares/NX2_from_zip ]]'
check "  kein tmp-Ordner uebrig" '[[ -z $(ls -A $D/firmwares) ]]'

out=$(python3 - "$STUB" "$T/sw" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1]); import extract_fw as E
from pathlib import Path
base = Path(sys.argv[2]); tgt = base / "NX2_from_zip"; tmp = base / ".tmp"
tgt.mkdir(parents=True); (tgt / "old").write_text("old"); tmp.mkdir(); (tmp / "new").write_text("new")
real = os.rename; calls = {"n": 0}
def bad(a, b):
    calls["n"] += 1
    if calls["n"] == 2: raise OSError("simulierter rename-Fehler")
    return real(a, b)
E.os.rename = bad
try: E.swap_in(tmp, tgt)
except OSError: pass
E.os.rename = real
print("restored" if (tgt / "old").exists() else "lost")
PY
)
check "Fehler beim finalen Austausch -> alter Ordner wiederhergestellt" '[[ $out == *restored ]]'

D="$T/x3"; mkdir -p "$D"; zipdir "$T/v/ok" "$D/A.zip"; $MKFW "$T/v/six" --titles 5; zipdir "$T/v/six" "$D/B.zip"
out=$(python3 - "$STUB" "$D" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1]); d = sys.argv[2]
import validate_fw, extract_fw as E
real = validate_fw.validate
def swapping(*a, **k):
    os.replace(f"{d}/B.zip", f"{d}/A.zip")      # ZIP waehrend der Validierung ersetzt (neue Datei)
    return real(*a, **k)
validate_fw.validate = swapping
sys.argv = ["extract_fw.py", f"{d}/A.zip", f"{d}/fw/NX2_from_zip"]
print("RC", E.main())
PY
)
check "ZIP waehrend der Validierung ersetzt -> rc=1, kein Marker" '[[ $(tail -1 <<<"$out") == "RC 1" && ! -e $D/fw/NX2_from_zip/.complete ]] && grep -q "ersetzt" <<<"$out"'

D="$T/x4"; mkdir -p "$D"; zipdir "$T/v/ok" "$D/A.zip"; $MKFW "$T/v/seven" --titles 6; zipdir "$T/v/seven" "$D/B.zip"
$X "$D/A.zip" "$D/fw/NX2_from_zip" >/dev/null
out=$(python3 - "$STUB" "$D" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1]); d = sys.argv[2]
import extract_fw as E
real = E._hash_fileobj
def swapping(f):
    h = real(f)
    os.replace(f"{d}/B.zip", f"{d}/A.zip")     # waehrend der Cache-Pruefung ersetzt
    return h
E._hash_fileobj = swapping
sys.argv = ["extract_fw.py", f"{d}/A.zip", f"{d}/fw/NX2_from_zip"]
print("RC", E.main())
PY
)
check "ZIP-Wechsel waehrend positivem Cache-Treffer -> rc=1, kein 'nichts zu tun'" '[[ $(tail -1 <<<"$out") == "RC 1" ]] && ! grep -q "nichts zu tun" <<<"$out"'

# ---------------------------------------------------------------- iface_state.py
echo "== iface_state.py (Interface frei? ausfallsicher)"
ifs() {  # $1=python dict of fake outputs -> prints reasons count
    python3 - "$STUB" "$1" <<'PY'
import sys, ast, subprocess; sys.path.insert(0, sys.argv[1])
from iface_state import busy_reasons
spec = ast.literal_eval(sys.argv[2])
def runner(*a):
    key = "info" if a[:2] == ("iw", "dev") and a[-1] == "info" else "link" if a[:2] == ("iw", "dev") else "addr"
    rc, out = spec.get(key, (0, ""))
    return subprocess.CompletedProcess(a, rc, out, "")
r, t = busy_reasons("wlan0", runner=runner)
print(len(r))
PY
}
FREEI='"info":(0,"Interface wlan0\n\ttype managed\n"),"link":(0,"Not connected.\n")'
J() { printf '(0,%s)' "$(python3 -c 'import json,sys;print(repr(json.dumps([{"ifname":"wlan0","addr_info":[{"local":a} for a in sys.argv[1:]]}])))' "$@")"; }
check "managed, nicht verbunden, nur fe80 -> frei" '[[ $(ifs "{$FREEI,\"addr\":$(J fe80::1)}") == 0 ]]'
check "keine Adressen (leere Liste) -> frei" '[[ $(ifs "{$FREEI,\"addr\":$(J)}") == 0 ]]'
check "unbekannter Typ -> belegt/unklar" '[[ $(ifs "{\"info\":(0,\"Interface wlan0\"),\"link\":(0,\"Not connected.\"),\"addr\":$(J)}") -ge 1 ]]'
check "Typ AP -> belegt" '[[ $(ifs "{\"info\":(0,\"type AP\"),\"link\":(0,\"Not connected.\"),\"addr\":$(J)}") -ge 1 ]]'
check "iw dev info fehlgeschlagen -> unklar" '[[ $(ifs "{\"info\":(1,\"\"),\"link\":(0,\"Not connected.\"),\"addr\":$(J)}") -ge 1 ]]'
check "iw dev link fehlgeschlagen -> unklar" '[[ $(ifs "{\"info\":(0,\"type managed\"),\"link\":(1,\"\"),\"addr\":$(J)}") -ge 1 ]]'
check "ip addr fehlgeschlagen -> unklar" '[[ $(ifs "{$FREEI,\"addr\":(1,\"\")}") -ge 1 ]]'
check "ip addr erfolgreich, aber unlesbare Ausgabe -> unklar" '[[ $(ifs "{$FREEI,\"addr\":(0,\"3: wlan0    inet \")}") -ge 1 ]]'
NOADDR=$(printf '(0,%s)' "$(python3 -c 'import json;print(repr(json.dumps([{"ifname":"wlan0","addr_info":[{"family":"inet"}]}])))')")
check "ip addr erfolgreich, Eintrag ohne Adresse -> unklar" '[[ $(ifs "{$FREEI,\"addr\":$NOADDR}") -ge 1 ]]'
check "ip -j: oberste Ebene {} -> unklar" '[[ $(ifs "{$FREEI,\"addr\":(0,\"{}\")}") -ge 1 ]]'
check "ip -j: [{}] ohne addr_info -> unklar" '[[ $(ifs "{$FREEI,\"addr\":(0,\"[{}]\")}") -ge 1 ]]'
check "ip -j: [{\"addr_info\":[]}] -> frei" '[[ $(ifs "{$FREEI,\"addr\":$(J)}") == 0 ]]'
check "169.254.x + 192.168.x gleichzeitig -> belegt" '[[ $(ifs "{$FREEI,\"addr\":$(J 169.254.1.1 192.168.3.4)}") -ge 1 ]]'
check "globale IPv6 -> belegt" '[[ $(ifs "{$FREEI,\"addr\":$(J 2001:db8::5)}") -ge 1 ]]'

# ---------------------------------------------------------------- args_guard.py
echo "== args_guard.py (verwaltete Optionen in EXTRA_ARGS)"
ag() { local -a ex; read -r -d '' -a ex <<<"$1"
       python3 "$STUB/args_guard.py" --extra-count "${#ex[@]}" iface=wlan0 fw_dir=/d/fw channel=1 mode=ap -- \
       --prod-keys /k --nx1-fw /n --log-file /l --fw-dir /d/fw --iface wlan0 --channel 1 --mode ap "${ex[@]}" >/dev/null 2>&1; echo $?; }
check "EXTRA_ARGS leer -> ok" '[[ $(ag "") == 0 ]]'
check "harmlose Option (--nickname X) -> ok" '[[ $(ag "--nickname X") == 0 ]]'
check "--manual -> abgelehnt (keine interaktive Eingabe im Container)" '[[ $(ag "--manual") == 2 ]]'
check "mehrzeilig: zweite Zeile mit --iface wird erkannt" '[[ $(ag $'"'"'--nickname Test\n--iface wlan9'"'"') == 2 ]]'
for x in "--iface wlan1" "--if wlan1" "--iface=wlan1" "--iface wlan0" "--fw-dir /x" "--fw /x" "--chan 6" "--prod-keys /y" "--no-hash-verify" "--self-test" "--bogus"; do
    check "EXTRA_ARGS '$x' -> Konfigurationsfehler" '[[ $(ag "$x") == 2 ]]'
done

# ---------------------------------------------------------------- resolve_files
echo "== resolve_files (entrypoint.sh)"
res() { ( export DATA_DIR="$1" APP_DIR="$STUB" ENTRYPOINT_SOURCE_ONLY=1 EXTRA_ARGS="${EXTRA_ARGS:-}"
          source "$ROOT/entrypoint.sh"; resolve_files >/dev/null 2>&1; echo "rc=$? nx2=$NX2_DIR" ); }

D="$T/r1"; mkbase "$D"; zipdir "$T/v/ok" "$D/Switch2-Firmware.23.0.1.zip"
mkdir -p "$D/firmwares/NX2_from_zip"; echo partial > "$D/firmwares/NX2_from_zip/aa.cnmt"
out=$(res "$D")
check "abgebrochene Extraktion (ohne Marker) wird ersetzt" '[[ $out == "rc=0 nx2=$D/firmwares/NX2_from_zip" && -f $D/firmwares/NX2_from_zip/.complete ]]'
zipdir "$T/v/dc" "$D/Switch2-Firmware.23.0.1.zip"
out=$(res "$D")
check "defektes neues ZIP + altes Paket -> Fehler, KEIN Rueckfall" '[[ $out == "rc=1 nx2=" ]]'

D="$T/r2"; mkbase "$D"; zipdir "$T/v/ok" "$D/Switch2-Firmware-a.zip"; cp "$D/Switch2-Firmware-a.zip" "$D/Switch2-Firmware-b.zip"
check "mehrere Firmware-ZIPs -> Fehler" '[[ $(res "$D") == "rc=1 nx2=" ]]'

D="$T/r3"; mkbase "$D"; mkdir -p "$D/firmwares"; cp -r "$T/v/ok" "$D/firmwares/A"; cp -r "$T/v/ok" "$D/firmwares/B"
check "mehrere Firmware-Ordner -> Fehler" '[[ $(res "$D") == "rc=1 nx2=" ]]'
check "FW_DIR waehlt Ordner" '[[ $(FW_DIR=firmwares/B res "$D") == "rc=0 nx2=$D/firmwares/B" ]]'
check "FW_DIR ohne .cnmt -> Fehler" '[[ $(FW_DIR=firmwares/NOPE res "$D") == "rc=1 nx2=" ]]'
check "--fw-dir in EXTRA_ARGS -> abgelehnt" '[[ $(EXTRA_ARGS="--fw-dir /x" res "$D") == rc=1* ]]'
D="$T/r4"; mkbase "$D"; mkdir -p "$D/firmwares"; cp -r "$T/v/dc" "$D/firmwares/A"
check "selbst angelegter, unvollstaendiger Ordner -> Fehler" '[[ $(res "$D") == "rc=1 nx2=" ]]'
D="$T/r5"; mkbase "$D"; rm "$D/prod.keys"; mkdir -p "$D/firmwares"; cp -r "$T/v/ok" "$D/firmwares/A"
check "fehlende prod.keys -> rc!=0" '[[ $(res "$D") == rc=1* ]]'
D="$T/r6"; mkdir -p "$D/firmwares"; touch "$D/prod.keys"; cp -r "$T/v/ok" "$D/firmwares/A"
check "fehlende Switch-1-Firmware -> rc!=0" '[[ $(res "$D") == rc=1* ]]'
D="$T/r7"; mkbase "$D"
check "fehlende Switch-2-Firmware -> rc!=0" '[[ $(res "$D") == "rc=1 nx2=" ]]'

# ---------------------------------------------------------------- MODE=check
echo "== MODE=check (Exit-Codes, Report)"
runcheck() { DATA_DIR="$1" APP_DIR="$T/stubpf" MODE=check NET_ISOLATE=0 IFACE=auto CHANNEL=1 EXTRA_ARGS="" FW_DIR="${FW_DIR:-}" STUB_SELFTEST_RC="${STUB_SELFTEST_RC:-0}" bash "$ROOT/entrypoint.sh" 2>&1; }
out=$(runcheck "$T/r7"); rc=$?
check "ohne Switch-2-Firmware -> rc!=0, kein ALLES OK" '[[ $rc -ne 0 ]] && ! grep -q "ALLES OK" <<<"$out"'
out=$(runcheck "$T/r4"); rc=$?
check "unvollstaendiges Paket -> rc!=0, kein ALLES OK" '[[ $rc -ne 0 ]] && ! grep -q "ALLES OK" <<<"$out"'
out=$(FW_DIR=firmwares/A runcheck "$T/r3"); rc=$?
check "vollstaendig + FW_DIR -> rc=0, Selftest, ALLES OK" '[[ $rc -eq 0 ]] && grep -q "Upstream-Selftest PASS" <<<"$out" && grep -q "ALLES OK" <<<"$out"'
check "  Report enthaelt Endergebnis" 'grep -q "\[ERGEBNIS\] ALLES OK" "$T/r3/preflight_report.txt"'
out=$(FW_DIR=firmwares/A STUB_SELFTEST_RC=3 runcheck "$T/r3"); rc=$?
check "Selftest-Fehler -> rc!=0 und im Report" '[[ $rc -ne 0 ]] && grep -q "\[FAIL\] Upstream-Selftest" "$T/r3/preflight_report.txt" && grep -q "NICHT BEREIT" "$T/r3/preflight_report.txt"'
check "  fehlgeschlagener Selftest NICHT zusaetzlich als 'nicht ausgefuehrt' gemeldet" 'grep -q "ausgefuehrt und fehlgeschlagen" "$T/r3/preflight_report.txt" && ! grep -q "NICHT AUSGEFUEHRT" "$T/r3/preflight_report.txt"'
out=$(runcheck "$T/r4"); rc=$?
check "  Selftest bei vorherigem FAIL: 'NICHT AUSGEFUEHRT'" 'grep -q "NICHT AUSGEFUEHRT" "$T/r4/preflight_report.txt"'

# ---------------------------------------------------------------- preflight: belegtes Interface
echo "== preflight.py (belegtes Interface)"
out=$(python3 - "$STUB" <<'PY'
import sys; sys.path.insert(0, sys.argv[1])
import preflight as P
import nx2_ldn_server as S
class A: ifname="wlan0"; phy="phy0"; driver="rtw88_8822bu"; mac="x"; has_ap=has_monitor=has_ctrl_port=True; score=1
S.discover_wireless_interfaces = lambda: [A()]
class R:
    def __init__(s, out="", rc=0): s.stdout=out; s.stderr=""; s.returncode=rc
def fake_run(*a, **k):
    if a[:2] == ("iw", "dev") and a[-1] == "link": return R("Connected to 11:22:33:44:55:66")
    if a[:2] == ("iw", "dev") and a[-1] == "info": return R("type managed")
    if a[:2] == ("iw", "phy"): return R("Supported interface modes:\n * AP\n * monitor\nCONTROL_PORT_OVER_NL80211\n* 2412.0 MHz [1] (20.0 dBm)")
    return R("")
P.run = fake_run
P.check_environment = lambda: None; P.check_ports = lambda: None
P.check_files = lambda *a, **k: None
called = []
P.check_live_ap = lambda *a, **k: called.append(a)
sys.argv = ["preflight.py"]
rc = P.main()
print("LIVE_CALLED" if called else "LIVE_SKIPPED", rc)
PY
)
check "verbundenes WLAN-Interface -> Live-AP-Test NICHT ausgefuehrt, rc=1" '[[ $(tail -1 <<<"$out") == "LIVE_SKIPPED 1" ]]'

# ---------------------------------------------------------------- MODE=probe
echo "== MODE=probe (Ergebnisse, Exit-Codes, Report)"
P="$T/p"; mkdir -p "$P"
$MKFW "$P/v11"
$MKFW "$P/v12" --with 0x040000000000084e
probe() {  # $1=scenario json  $2=fw dir  [$3=carrier tid]
    PRC=0
    POUT=$(cd "$T" && PROBE_SCENARIO="$1" PROBE_REPORT="$T/probe.json" STUB_RX="$T/rx" \
        python3 "$STUB/serve_watch.py" --probe --fw-dir "$2" ${3:+--carrier-tid $3} 2>&1) || PRC=$?
}
SU='["meta","0400000000000816",1543599420,3],["content_first_meta"]'
SUB='["meta","0100000000000800",1543599420,1]'
probe "[$SU,$SUB,[\"progress\",800000000]]" "$P/v11"
check "alle angeforderten Metas vorhanden -> PROBE_OK, Exit 0" '[[ $PRC -eq 0 ]] && grep -q "PROBE_OK" <<<"$POUT"'
check "  keine Aussage 'Variation 11 reicht', Hinweis keine Garantie" '! grep -qi "Variation 11 reicht" <<<"$POUT" && grep -q "keine Garantie" <<<"$POUT"'
check "  probe_report.json mit Ergebnis, Exit-Code, Anzahl Metas" 'python3 -c "import json;d=json.load(open(\"$T/probe.json\"));assert d[\"result\"]==\"PROBE_OK\" and d[\"exit_code\"]==0 and d[\"metas_requested\"]==2 and d[\"full_install_tested\"] is False"'
probe "[$SU,$SUB,[\"content_first_real\"]]" "$P/v11"
check "erste echte Firmware-Datei angefragt -> PROBE_OK, Datei NICHT gesendet" '[[ $PRC -eq 0 ]] && [[ $(cat $T/rx) -lt 600 ]]'
probe "[$SU,[\"meta\",\"040000000000084e\",1543599420,1]]" "$P/v11"
check "084e angefordert, fehlt -> PROBE_MISSING_META, Exit 10, Thread-Hinweis" '[[ $PRC -eq 10 ]] && grep -q "PROBE_MISSING_META" <<<"$POUT" && grep -q "GBAtemp" <<<"$POUT"'
probe "[$SU,[\"meta\",\"040000000000084e\",1543599420,1],[\"progress\",1]]" "$P/v12"
check "084e angefordert und im Paket -> PROBE_OK, kein 'Variation 11'" '[[ $PRC -eq 0 ]] && ! grep -qi "Variation 11 reicht" <<<"$POUT"'
probe "[$SU,[\"meta\",\"0100000000009999\",1543599420,1]]" "$P/v11"
check "unbekannte fehlende ID -> Exit 10, neutral (kein TTS-Hinweis)" '[[ $PRC -eq 10 ]] && ! grep -q "Sprachausgabe" <<<"$POUT"'
probe "[[\"progress\",5]]" "$P/v11"
check "UpdateProgress ohne Metas -> PROBE_INCONCLUSIVE, Exit 12" '[[ $PRC -eq 12 ]]'
probe "[$SU,[\"close\"]]" "$P/v11"
check "Verbindungsabbruch -> PROBE_INCONCLUSIVE, Exit 12" '[[ $PRC -eq 12 ]]'
probe "[$SU,[\"content\",\"ffffffffffffffffffffffffffffffff\"]]" "$P/v11"
check "angeforderter Content fehlt -> Exit 11" '[[ $PRC -eq 11 ]]'
probe "[[\"content_first_real\"]]" "$P/v11"
check "Firmware-Datei ohne vorherige Metas -> PROBE_INCONCLUSIVE, Exit 12" '[[ $PRC -eq 12 ]]'
probe "[$SU,[\"meta\",\"0100000000000800\",1,1],[\"progress\",1]]" "$P/v11"
check "abweichende Meta-Version -> Exit 12 + im Report dokumentiert" '[[ $PRC -eq 12 ]] && python3 -c "import json;d=json.load(open(\"$T/probe.json\"));assert d[\"version_mismatches\"][0][\"requested\"]==\"0x00000001\""'
probe "[$SU,[\"garbage\"]]" "$P/v11"
check "Protokollfehler -> PROBE_SESSION_ERROR, Exit 13" '[[ $PRC -eq 13 ]]'
probe "[$SU,$SUB,[\"progress\",1]]" "$P/v11" 0x0100C3601518C000
check "alternativer Carrier wird angezeigt (Civ VII)" 'grep -q "Civilization VII" <<<"$POUT" && ! grep -q "Mario Kart" <<<"$POUT"'
check "Startbanner ohne pauschale Variation-12-Ablehnung" '! grep -q "lehnen es ab" <<<"$POUT" && grep -q "kompatibel sein" <<<"$POUT"'

echo "== Probe-Report-Lebenszyklus / Belegung vor AP-Start (Entrypoint)"
envp() { env DATA_DIR="$1" APP_DIR="$2" NET_ISOLATE=0 IFACE=auto CHANNEL=1 LDN_MODE=ap EXTRA_ARGS="" CARRIER_TID="" CARRIER_VER="" \
         HAS_EXFAT="" DRY_RUN=0 VERBOSE=0 FW_DIR="" MODE="$3" PROBE_SCENARIO="${4:-}" STUB_RX="$T/rx" bash "$ROOT/entrypoint.sh" > "$T/ep.log" 2>&1; }
D="$T/pr1"; mkbase "$D"
echo '{"run_id":"alt","status":"FINISHED","result":"PROBE_OK","exit_code":0}' > "$D/probe_report.json"
envp "$D" "$STUB" probe; rc=$?
check "Startfehler (Firmware fehlt) -> Exit 2, alter PROBE_OK-Report ersetzt durch START_ERROR" '[[ $rc -eq 2 ]] && python3 -c "import json;d=json.load(open(\"$D/probe_report.json\"));assert d[\"status\"]==\"START_ERROR\" and d[\"run_id\"]!=\"alt\" and d[\"exit_code\"]==2"'
D="$T/pr2"; mkbase "$D"; mkdir -p "$D/firmwares"; cp -r "$T/v/ok" "$D/firmwares/A"
envp "$D" "$STUB" probe; rc=$?
check "belegtes/unklares Interface unmittelbar vor probe -> Exit 5, kein AP-Start" '[[ $rc -eq 5 ]] && grep -q "kein AP-Start" "$T/ep.log" && ! grep -q "LDN AP LIVE" "$T/ep.log"'
check "  Report: START_ERROR mit Grund WLAN-Interface" 'python3 -c "import json;d=json.load(open(\"$D/probe_report.json\"));assert d[\"status\"]==\"START_ERROR\" and \"WLAN\" in d[\"reason\"]"'
envp "$D" "$STUB" serve; rc=$?
check "belegtes/unklares Interface unmittelbar vor serve -> Exit 5" '[[ $rc -eq 5 ]] && ! grep -q "LDN AP LIVE" "$T/ep.log"'

echo "== Probe-Report: Schreibfehler, Absturz, Reste"
D="$T/pr3"; mkbase "$D"; mkdir -p "$D/firmwares"; cp -r "$T/v/ok" "$D/firmwares/A"
mkdir "$D/probe_report.json"                       # Report-Pfad nicht als Datei schreibbar
envp "$D" "$FREE" probe "[$SU,$SUB,[\"progress\",1]]"; rc=$?
check "RUNNING nicht schreibbar -> Exit 14, Probe startet nicht" '[[ $rc -eq 14 ]] && ! grep -q "LDN AP LIVE" "$T/ep.log"'
rmdir "$D/probe_report.json"
out=$(cd "$T" && PROBE_REPORT="$T/rep_fail.json" python3 - "$STUB" <<'PY'
import sys, os; sys.path.insert(0, sys.argv[1])
import nx2_probe as P
P.os.replace = lambda *a: (_ for _ in ()).throw(OSError("simulierter replace-Fehler"))
P.threading.Timer = lambda *a, **k: type("T", (), {"start": lambda s: None})()
P._result("PROBE_OK", "test", ["x"])
print("CODE", P.STATE["code"], P.STATE["result"], "tmp_left=" + str(any(n.startswith("rep_fail.json.tmp") for n in os.listdir("."))))
PY
)
check "abschliessender os.replace-Fehler -> PROBE_REPORT_ERROR (14), keine tmp-Reste" '[[ $(tail -1 <<<"$out") == "CODE 14 PROBE_REPORT_ERROR tmp_left=False" ]]'
# SIGKILL waehrend des JSON-Schreibens
R="$T/kill"; mkdir -p "$R"
echo '{"run_id":"r1","status":"RUNNING"}' > "$R/probe_report.json"
( cd "$R" && PROBE_REPORT="$R/probe_report.json" PROBE_RUN_ID=r1 python3 - "$STUB" <<'PY'
import sys, os, signal; sys.path.insert(0, sys.argv[1])
import nx2_probe as P
from pathlib import Path
def half(self, data, encoding=None):
    with open(self, "w") as f:
        f.write(data[: len(data) // 2]); f.flush()
    os.kill(os.getpid(), signal.SIGKILL)
Path.write_text = half
P._result("PROBE_OK", "test", ["x"])
PY
) ; krc=$?
check "SIGKILL waehrend Schreiben: Prozess rc=137" '[[ $krc -eq 137 ]]'
check "  Haupt-Report bleibt gueltiges JSON (RUNNING), tmp-Datei liegt daneben" 'python3 -c "import json;assert json.load(open(\"$R/probe_report.json\"))[\"status\"]==\"RUNNING\"" && ls "$R" | grep -q "probe_report.json.tmp-"'
out=$( (export ENTRYPOINT_SOURCE_ONLY=1 APP_DIR="$STUB" MODE=probe PROBE_REPORT="$R/probe_report.json" PROBE_RUN_ID=r1 LOCK_HELD=1 RUNNING_WRITTEN=1 PROBE_LAUNCHED=1
         bash -c "source $ROOT/entrypoint.sh; on_exit 137"); echo "rc=$?")
check "  EXIT-Trap danach: ABORTED mit Exit 137" 'python3 -c "import json;d=json.load(open(\"$R/probe_report.json\"));assert d[\"status\"]==\"ABORTED\" and d[\"exit_code\"]==137"'
echo '{"run_id":"r2","status":"RUNNING"}' > "$R/probe_report.json"
out=$( (export ENTRYPOINT_SOURCE_ONLY=1 APP_DIR="$STUB" MODE=probe PROBE_REPORT="$R/probe_report.json" PROBE_RUN_ID=r2 LOCK_HELD=1 RUNNING_WRITTEN=1 PROBE_LAUNCHED=1
         bash -c "source $ROOT/entrypoint.sh; on_exit 0"); echo "rc=$?")
check "RUNNING bei rc=0 -> kein 'ABORTED mit 0': Exit 14 + Report 14" '[[ $(tail -1 <<<"$out") == rc=14 ]] && python3 -c "import json;d=json.load(open(\"$R/probe_report.json\"));assert d[\"status\"]==\"ABORTED\" and d[\"exit_code\"]==14"'
D="$T/pr4"; mkbase "$D"; touch "$D/probe_report.json.tmp-999"
envp "$D" "$STUB" probe
check "verwaiste tmp-Report-Dateien beim naechsten Start (unter Sperre) entfernt" '! ls "$D" | grep -q "probe_report.json.tmp-"'
D="$T/pr5"; mkbase "$D"; mkdir -p "$D/firmwares"; cp -r "$T/v/ok" "$D/firmwares/A"
EXTRA_ARGS_SAVE=1; envx() { env DATA_DIR="$1" APP_DIR="$FREE" NET_ISOLATE=0 IFACE=auto CHANNEL=1 LDN_MODE=ap EXTRA_ARGS="$2" CARRIER_TID="" CARRIER_VER="" \
         HAS_EXFAT="" DRY_RUN=0 VERBOSE=0 FW_DIR="" MODE="$3" PROBE_SCENARIO="[$SU,$SUB,[\"progress\",1]]" STUB_RX="$T/rx" bash "$ROOT/entrypoint.sh" > "$T/ep.log" 2>&1; }
envx "$D" "--if wlan9" serve; rc=$?
check "serve mit widerspruechlichem Interface in EXTRA_ARGS -> Exit 2 vor AP-Start" '[[ $rc -eq 2 ]] && grep -q "Konfiguration widerspruechlich" "$T/ep.log" && ! grep -q "LDN AP LIVE" "$T/ep.log"'
envx "$D" "--iface=wlan9" probe; rc=$?
check "probe mit --iface=... in EXTRA_ARGS -> Exit 2, Report START_ERROR" '[[ $rc -eq 2 ]] && python3 -c "import json;d=json.load(open(\"$D/probe_report.json\"));assert d[\"status\"]==\"START_ERROR\" and \"EXTRA_ARGS\" in d[\"reason\"]"'
envx "$D" "--nickname Test" probe; rc=$?
check "probe mit harmloser EXTRA_ARGS-Option laeuft normal (Exit 0)" '[[ $rc -eq 0 ]]'
envx "$D" $'--nickname Test\n--sniff-diag' probe; rc=$?
check "mehrzeilige EXTRA_ARGS: Server erhaelt ALLE geprueften Tokens" '[[ $rc -eq 0 ]] && grep -q "stub argv:.*--nickname Test.*--sniff-diag" "$T/ep.log"'
envx "$D" "--manual" serve; rc=$?
check "serve mit --manual -> Exit 2 vor AP-Start" '[[ $rc -eq 2 ]] && ! grep -q "LDN AP LIVE" "$T/ep.log"'
STUB_SELF_KILL=1 envx "$D" "" probe; rc=$?
check "SIGKILL des Probe-Prozesses ueber vollen Prozessbaum -> Container-Exit 137" '[[ $rc -eq 137 ]]'
check "  Report: ABORTED mit 137 (nicht 247)" 'python3 -c "import json;d=json.load(open(\"$D/probe_report.json\"));assert d[\"status\"]==\"ABORTED\" and d[\"exit_code\"]==137"'
STUB_KILL_AFTER_RESULT=1 envx "$D" "" probe; rc=$?
check "SIGKILL NACH gespeichertem Ergebnis -> Exit 137, Ergebnis bleibt (Variante A)" '[[ $rc -eq 137 ]] && python3 -c "import json;d=json.load(open(\"$D/probe_report.json\"));assert d[\"status\"]==\"FINISHED\" and d[\"result\"]==\"PROBE_OK\" and d[\"exit_code\"]==0 and d[\"process_exit_code\"]==137 and d[\"shutdown_clean\"] is False"'
envx "$D" "" probe; rc=$?
check "sauberes Ende -> shutdown_clean true, process_exit_code = exit_code" '[[ $rc -eq 0 ]] && python3 -c "import json;d=json.load(open(\"$D/probe_report.json\"));assert d[\"shutdown_clean\"] is True and d[\"process_exit_code\"]==0"'
mkdir -p "$T/repdir/probe_report.json"
out=$(cd "$T" && PROBE_SCENARIO="[$SU,$SUB,[\"progress\",1]]" PROBE_REPORT="$T/repdir/probe_report.json" STUB_RX="$T/rx" \
      python3 "$STUB/serve_watch.py" --probe --fw-dir "$D/firmwares/A" 2>&1); rc=$?
blk=$(sed -n '/ERGEBNIS PRUEFMODUS/,$p' <<<"$out")
check "Report-Fehler: Exit 14, Abschlussblock nennt PROBE_REPORT_ERROR + urspruengliches Ergebnis" '[[ $rc -eq 14 ]] && grep -q "Technischer Status: PROBE_REPORT_ERROR" <<<"$blk" && grep -q "Urspruengliches Pruefergebnis: PROBE_OK" <<<"$blk" && ! grep -q "PROBE_OK (Exit-Code 0)" <<<"$blk"'
envs_st() { env DATA_DIR="$1" APP_DIR="$STUB" MODE=selftest EXTRA_ARGS="$2" FW_DIR="" STUB_SELFTEST_SILENT="${3:-0}" bash "$ROOT/entrypoint.sh" > "$T/st.log" 2>&1; }
envs_st "$D" "--help"; rc=$?
check "MODE=selftest mit EXTRA_ARGS (--help) -> Exit 2, kein Scheinerfolg" '[[ $rc -eq 2 ]]'
envs_st "$D" "" 1; rc=$?
check "MODE=selftest ohne PASS-Zeile -> nicht bestanden (rc!=0)" '[[ $rc -ne 0 ]]'
envs_st "$D" ""; rc=$?
check "MODE=selftest regulaer -> rc=0" '[[ $rc -eq 0 ]] && grep -q "\[PASS\]" "$T/st.log"'

# ---------------------------------------------------------------- instance lock
echo "== Instanz-Sperre"
python3 "$STUB/instance_lock.py" > "$T/lock1" & L1=$!
sleep 0.5
out=$(FW_DIR=firmwares/A runcheck "$T/r3"); rc=$?
check "zweite Instanz -> Exit 4 (BUSY)" '[[ $rc -eq 4 ]] && grep -q "andere nx2-ldn-server-Instanz" <<<"$out"'
kill $L1 2>/dev/null; wait $L1 2>/dev/null; sleep 0.3
out=$(FW_DIR=firmwares/A runcheck "$T/r3"); rc=$?
check "Sperre nach Ende der ersten Instanz frei" '[[ $rc -eq 0 ]]'
out=$(python3 - "$STUB" <<'PY'
import sys, errno; sys.path.insert(0, sys.argv[1])
import instance_lock as L
class S:
    def __init__(s, *a): pass
    def bind(s, n): raise OSError(errno.EPERM, "nicht erlaubt")
L.socket.socket = S
print(L.main())
PY
)
check "technischer Fehler der Sperre -> ERROR (Exit 2), nicht BUSY" '[[ $(head -1 <<<"$out") == ERROR* && $(tail -1 <<<"$out") == 2 ]]'

# ---------------------------------------------------------------- firewall + serve/probe (root)
if [[ "$(id -u)" -eq 0 ]] && command -v iptables-nft >/dev/null && iptables-nft -S INPUT >/dev/null 2>&1; then
    echo "== Firewall (IPv4 + IPv6, eigene Ketten)"
    fw() { ( export ENTRYPOINT_SOURCE_ONLY=1 APP_DIR="$STUB" IPT_BACKEND=nft; bash -c "source $ROOT/entrypoint.sh; $1" ) 2>&1; }
    iptables-nft -N NX2_ffffff_IN; iptables-nft -I INPUT 1 -j NX2_ffffff_IN
    iptables-nft -N NX2_CUSTOM
    out=$(fw 'isolate_up testif0 && isolate_verify && echo UP_OK; isolate_down')
    check "isolate_up + verify (IPv4)" 'grep -q UP_OK <<<"$out"'
    check "isolate_down entfernt nur eigene Ketten" 'iptables-nft -S | grep -q "^-N NX2_ffffff_IN"'
    out6=$(fw 'pick_iptables() { IPT=iptables-nft; IP6T=ip6tables-nft; V6=1; return 0; }; isolate_up testif0 && isolate_verify && echo V6_OK; isolate_down; ip6tables-nft -S | grep -c "^-N ${CH_PREFIX}_"')
    check "IPv6-Regeln gesetzt, verifiziert und entfernt" 'grep -q V6_OK <<<"$out6" && [[ $(tail -1 <<<"$out6") == 0 ]]'
    fw 'cleanup_stale' >/dev/null
    check "cleanup_stale entfernt Kette eines abgestuerzten Laufs" '! iptables-nft -S | grep -q "^-N NX2_ffffff_IN"'
    check "cleanup_stale laesst fremde NX2_-Kette (NX2_CUSTOM) stehen" 'iptables-nft -S | grep -q "^-N NX2_CUSTOM"'
    iptables-nft -X NX2_CUSTOM

    echo "== MODE=serve / MODE=probe ueber entrypoint (SIGTERM, Exit-Codes, Aufraeumen)"
    D="$T/s1"; mkbase "$D"; mkdir -p "$D/firmwares"; cp -r "$T/v/ok" "$D/firmwares/A"
    envs=(DATA_DIR="$D" APP_DIR="$STUB" NET_ISOLATE=1 IPT_BACKEND=nft IFACE=auto CHANNEL=1 LDN_MODE=ap
          EXTRA_ARGS="" CARRIER_TID="" CARRIER_VER="" HAS_EXFAT="" DRY_RUN=0 VERBOSE=0 FW_DIR="")
    ( env "${envs[@]}" APP_DIR="$FREE" MODE=serve bash "$ROOT/entrypoint.sh" > "$T/serve.log" 2>&1 ) & SP=$!
    for _ in $(seq 1 60); do grep -q "LDN AP LIVE" "$T/serve.log" && break; sleep 0.25; done
    during=$(iptables-nft -S | grep -c "^-N NX2_")
    kill -TERM $SP; wait $SP; rc=$?
    check "serve: Isolation aktiv waehrend Lauf" '[[ $during -ge 3 ]]'
    check "serve: SIGTERM -> rc=0, Kindprozess beendet" '[[ $rc -eq 0 ]] && grep -q "stub server: SIGTERM" "$T/serve.log"'
    check "serve: Isolation nach Stop entfernt" '[[ $(iptables-nft -S | grep -c "^-N NX2_") -eq 0 ]]'
    for spec in "0|[$SU,$SUB,[\"progress\",1]]|PROBE_OK" \
                "10|[$SU,[\"meta\",\"040000000000084e\",1543599420,1]]|PROBE_MISSING_META" \
                "11|[$SU,[\"content\",\"ffffffffffffffffffffffffffffffff\"]]|PROBE_MISSING_CONTENT" \
                "12|[$SU,[\"close\"]]|PROBE_INCONCLUSIVE" \
                "13|[$SU,[\"garbage\"]]|PROBE_SESSION_ERROR"; do
        IFS='|' read -r want scen res <<<"$spec"
        rm -f "$D/probe_report.json"
        env "${envs[@]}" APP_DIR="$FREE" MODE=probe PROBE_SCENARIO="$scen" STUB_RX="$T/rx" bash "$ROOT/entrypoint.sh" > "$T/probe.log" 2>&1; rc=$?
        check "probe ueber Entrypoint: $res -> Container-Exit $want, Report FINISHED" '[[ $rc -eq $want ]] && python3 -c "import json;d=json.load(open(\"$D/probe_report.json\"));assert d[\"result\"]==\"$res\" and d[\"exit_code\"]==$want and d[\"status\"]==\"FINISHED\" and d[\"run_id\"]"'
    done
    check "probe: Isolation nach allen Laeufen entfernt" '[[ $(iptables-nft -S | grep -c "^-N NX2_") -eq 0 ]]'
else
    echo "SKIP  Firewall-/serve-/probe-entrypoint-Tests (nicht root oder kein iptables-nft)"
fi

[[ -n "${KEEP:-}" ]] || rm -rf "$T"; [[ -n "${KEEP:-}" ]] && echo "kept $T"
echo
echo "Ergebnis: PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
