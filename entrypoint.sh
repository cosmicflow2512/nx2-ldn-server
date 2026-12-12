#!/usr/bin/env bash
set -uo pipefail

DATA="${DATA_DIR:-/data}"
APP="${APP_DIR:-/app}/nx2_ldn_server.py"

log() { echo "[entrypoint] $*"; }

check_env() {
    log "Kernel: $(uname -r)"
    if [[ ! -d /sys/class/net ]]; then
        log "FEHLER: /sys/class/net fehlt."
    fi
    local found=0
    for d in /sys/class/net/*; do
        if [[ -d "$d/phy80211" ]]; then
            found=1
            local drv="unknown"
            [[ -e "$d/device/driver" ]] && drv="$(basename "$(readlink -f "$d/device/driver")")"
            log "WLAN-Interface: $(basename "$d") | phy=$(cat "$d/phy80211/name") | driver=${drv}"
        fi
    done
    if [[ "$found" -eq 0 ]]; then
        log "Kein WLAN-Interface sichtbar. Container braucht --net=host, und der Host-Kernel muss den Stick-Treiber laden (z. B. rtw88_8822bu)."
    fi
    [[ -c /dev/net/tun ]] || log "Hinweis: /dev/net/tun fehlt (nur fuer LDN_MODE=ap-tap noetig)."
    [[ -w /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] || log "Hinweis: /proc/sys ist read-only -> Container mit --privileged starten."
}

resolve_files() {
    PROD_KEYS=""
    for f in "$DATA/prod.keys" "$DATA/keys/prod.keys"; do
        [[ -f "$f" ]] && { PROD_KEYS="$f"; break; }
    done

    NX1_FW=""
    for f in "$DATA/NX1_FW" "$DATA/NX1_FW.zip"; do
        [[ -e "$f" ]] && { NX1_FW="$f"; break; }
    done
    if [[ -z "$NX1_FW" ]]; then
        shopt -s nullglob nocaseglob
        for f in "$DATA"/*switch1*firmware*.zip "$DATA"/*nx1*.zip "$DATA"/Firmware*.zip; do
            [[ "${f,,}" == *switch2* || "${f,,}" == *nx2* ]] && continue
            NX1_FW="$f"; break
        done
        shopt -u nullglob nocaseglob
    fi

    FW_DIR=""
    find_fw_dirs() {
        local out=()
        [[ -d "$DATA/firmwares" ]] || { echo ""; return; }
        for d in "$DATA"/firmwares/*/; do
            [[ -d "$d" ]] || continue
            ls "$d"*.cnmt >/dev/null 2>&1 && out+=("${d%/}")
        done
        printf '%s\n' "${out[@]}"
    }
    mapfile -t candidates < <(find_fw_dirs | sed '/^$/d')
    if [[ "${#candidates[@]}" -eq 0 ]]; then
        local nx2zip=""
        shopt -s nullglob nocaseglob
        for f in "$DATA"/*switch2*firmware*.zip "$DATA"/*nx2*firmware*.zip "$DATA"/NX2*.zip; do nx2zip="$f"; break; done
        shopt -u nullglob nocaseglob
        if [[ -n "$nx2zip" ]]; then
            log "Switch-2-Firmware-ZIP gefunden: $(basename "$nx2zip") -> entpacke nach $DATA/firmwares/NX2_from_zip (einmalig)"
            python3 - "$nx2zip" "$DATA/firmwares/NX2_from_zip" <<'PY'
import sys, zipfile, os, shutil
src, dst = sys.argv[1], sys.argv[2]
os.makedirs(dst, exist_ok=True)
n = 0
with zipfile.ZipFile(src) as zf:
    for info in zf.infolist():
        if info.is_dir():
            continue
        name = os.path.basename(info.filename)
        if not (name.endswith(".nca") or name.endswith(".cnmt")):
            continue
        target = os.path.join(dst, name)
        if os.path.exists(target) and os.path.getsize(target) == info.file_size:
            continue
        with zf.open(info) as fi, open(target + ".part", "wb") as fo:
            shutil.copyfileobj(fi, fo, 1 << 20)
        os.replace(target + ".part", target)
        n += 1
files = os.listdir(dst)
print(f"[entrypoint] entpackt: {n} neu | im Ordner: {sum(f.endswith('.cnmt') and not f.endswith('.cnmt.nca') for f in files)} .cnmt, "
      f"{sum(f.endswith('.cnmt.nca') for f in files)} .cnmt.nca, {sum(f.endswith('.nca') and not f.endswith('.cnmt.nca') for f in files)} .nca")
PY
            mapfile -t candidates < <(find_fw_dirs | sed '/^$/d')
            [[ "${#candidates[@]}" -eq 0 ]] && log "ZIP enthaelt keine .cnmt-Dateien -> Switch-2-Firmware unvollstaendig (erwartet 150 .cnmt + 150 .cnmt.nca + 149 .nca)"
        fi
    fi
    if [[ "${#candidates[@]}" -eq 1 ]]; then
        FW_DIR="${candidates[0]}"
    elif [[ "${#candidates[@]}" -gt 1 ]]; then
        log "Mehrere Firmware-Ordner in $DATA/firmwares gefunden: ${candidates[*]}"
        log "Lass nur einen Ordner liegen oder setze EXTRA_ARGS=--fw-dir /data/firmwares/<ordner>."
    fi

    local missing=0
    [[ -n "$PROD_KEYS" ]] || { log "FEHLT: $DATA/prod.keys"; missing=1; }
    [[ -n "$NX1_FW" ]]    || { log "FEHLT: Switch-1-Firmware ($DATA/NX1_FW/, NX1_FW.zip, *Switch1*Firmware*.zip oder Firmware*.zip)"; missing=1; }
    if [[ -z "$FW_DIR" && "$EXTRA_ARGS" != *"--fw-dir"* ]]; then
        log "FEHLT: Switch-2-Firmware ($DATA/firmwares/<ordner>/ oder *Switch2*Firmware*.zip)"
        missing=1
    fi
    return "$missing"
}

build_args() {
    ARGS=(--prod-keys "$PROD_KEYS" --nx1-fw "$NX1_FW" --log-file "$DATA/nx2_ldn_server.log")
    [[ -n "$FW_DIR" ]] && ARGS+=(--fw-dir "$FW_DIR")
}

check_env

case "${MODE}" in
    check)
        log "MODE=check -> kompletter Vorab-Test (Umgebung, Treiber, Stick, Kanal, Ports, Dateien, LDN-AP live). Die Switch 2 wird NICHT kontaktiert."
        resolve_files || true
        log "Dateien: prod.keys=${PROD_KEYS:-FEHLT} | NX1=${NX1_FW:-FEHLT} | NX2=${FW_DIR:-FEHLT}"
        CHK=(--iface "$IFACE" --channel "$CHANNEL" --hold "${CHECK_HOLD:-5}" --report "$DATA/preflight_report.txt")
        [[ -n "$PROD_KEYS" ]] && CHK+=(--prod-keys "$PROD_KEYS")
        [[ -n "$NX1_FW" ]]    && CHK+=(--nx1-fw "$NX1_FW")
        [[ -n "$FW_DIR" ]]    && CHK+=(--fw-dir "$FW_DIR")
        python3 "${APP_DIR:-/app}/preflight.py" "${CHK[@]}"
        rc=$?
        if [[ "$rc" -eq 0 && -n "$PROD_KEYS" && -n "$NX1_FW" && -n "$FW_DIR" ]]; then
            log "Vorab-Test OK -> zusaetzlich Upstream-Selftest (Keys, Katalog, LDN-Krypto, LCS+nim E2E lokal)"
            python3 "$APP" --self-test --prod-keys "$PROD_KEYS" --nx1-fw "$NX1_FW" --fw-dir "$FW_DIR" --no-log-file
            rc=$?
            [[ "$rc" -eq 0 ]] && log "Upstream-Selftest PASS" || log "Upstream-Selftest FAIL (rc=$rc)"
        fi
        log "Report: $DATA/preflight_report.txt"
        [[ "$rc" -eq 0 ]] && log "ALLES OK -> MODE=serve setzen und Container neu starten." || log "NICHT BEREIT (rc=$rc)."
        exit "$rc"
        ;;
    list)
        log "MODE=list -> WLAN-Adapter pruefen (AP / monitor / CONTROL_PORT_OVER_NL80211)"
        python3 "$APP" --list-ifaces
        rc=$?
        log "Fertig (rc=$rc). Kompletter Test: MODE=check. Update: MODE=serve."
        exit "$rc"
        ;;
    selftest)
        log "MODE=selftest -> Offline-Test: Keys, Switch-1-Firmware, Switch-2-Firmware (SHA-256), LDN-Krypto. Kein WLAN noetig."
        resolve_files || exit 2
        build_args
        # shellcheck disable=SC2086
        exec python3 "$APP" --self-test "${ARGS[@]}" ${EXTRA_ARGS}
        ;;
    serve)
        log "MODE=serve -> LDN-Server starten"
        resolve_files || exit 2
        log "Dateien: prod.keys=$PROD_KEYS | NX1=$NX1_FW | NX2=$FW_DIR"
        build_args
        ARGS+=(--iface "$IFACE" --channel "$CHANNEL" --mode "$LDN_MODE")
        [[ -n "$CARRIER_TID" ]] && ARGS+=(--carrier-tid "$CARRIER_TID")
        [[ -n "$CARRIER_VER" ]] && ARGS+=(--carrier-ver "$CARRIER_VER")
        [[ -n "$HAS_EXFAT" ]]   && ARGS+=(--has-exfat "$HAS_EXFAT")
        [[ "$DRY_RUN" == "1" ]] && ARGS+=(--dry-run)
        [[ "$VERBOSE" == "1" ]] && ARGS+=(-v)
        log "Argumente: ${ARGS[*]} ${EXTRA_ARGS}"
        # shellcheck disable=SC2086
        exec python3 -u "$APP" "${ARGS[@]}" ${EXTRA_ARGS}
        ;;
    shell)
        exec bash
        ;;
    *)
        log "Unbekannter MODE='${MODE}'. Erlaubt: check | list | selftest | serve | shell"
        exit 1
        ;;
esac
