#!/usr/bin/env bash
set -uo pipefail

DATA="${DATA_DIR:-/data}"
APP="${APP_DIR:-/app}/nx2_ldn_server.py"

log() { echo "[entrypoint] $*"; }

# ---------------------------------------------------------------------------
# Netz-Isolation (NET_ISOLATE=1, Standard): Die Switch 2 darf ueber den Stick
# nur TCP 55555/55556 auf diesem Host erreichen. Kein Forwarding ins LAN/Internet,
# keine anderen Host-Dienste. Eigene Ketten NX2_IN/NX2_OUT/NX2_FWD, beim Beenden
# wieder entfernt. Gleiches iptables-Backend wie der Host (legacy oder nft).
# ---------------------------------------------------------------------------
IPT=""
ISO_IFACES=()

pick_iptables() {
    if [[ -n "${IPT_BACKEND:-}" ]]; then
        IPT="iptables-${IPT_BACKEND}"
    else
        local nl nn
        nl=$(iptables-legacy -S 2>/dev/null | wc -l)
        nn=$(iptables-nft -S 2>/dev/null | wc -l)
        # Das Backend mit den meisten Regeln ist das, das der Host (Docker/libvirt) benutzt.
        if [[ "$nl" -gt "$nn" ]]; then IPT="iptables-legacy"; else IPT="iptables-nft"; fi
    fi
    command -v "$IPT" >/dev/null 2>&1 && "$IPT" -S INPUT >/dev/null 2>&1
}

isolate_down() {
    [[ -n "$IPT" ]] || return 0
    local base ch
    for base in INPUT OUTPUT FORWARD; do
        case "$base" in INPUT) ch=NX2_IN ;; OUTPUT) ch=NX2_OUT ;; FORWARD) ch=NX2_FWD ;; esac
        while "$IPT" -D "$base" -j "$ch" 2>/dev/null; do :; done
        "$IPT" -F "$ch" 2>/dev/null
        "$IPT" -X "$ch" 2>/dev/null
    done
    return 0
}

isolate_up() {
    # $@ = Interfaces, die abgeschottet werden (Stick + ldn_mon + ldn-tap)
    ISO_IFACES=("$@")
    pick_iptables || { log "FEHLER: iptables nicht nutzbar (Backend ${IPT:-?})."; return 1; }
    isolate_down
    local ch i
    for ch in NX2_IN NX2_OUT NX2_FWD; do "$IPT" -N "$ch" || return 1; done
    for i in "${ISO_IFACES[@]}"; do
        "$IPT" -A NX2_IN  -i "$i" -p tcp --dport 55555 -j ACCEPT || return 1
        "$IPT" -A NX2_IN  -i "$i" -p tcp --dport 55556 -j ACCEPT || return 1
        "$IPT" -A NX2_IN  -i "$i" -p icmp -j ACCEPT || return 1
        "$IPT" -A NX2_IN  -i "$i" -j DROP || return 1
        "$IPT" -A NX2_OUT -o "$i" -p tcp --sport 55555 -j ACCEPT || return 1
        "$IPT" -A NX2_OUT -o "$i" -p tcp --sport 55556 -j ACCEPT || return 1
        "$IPT" -A NX2_OUT -o "$i" -p icmp -j ACCEPT || return 1
        "$IPT" -A NX2_OUT -o "$i" -j DROP || return 1
        "$IPT" -A NX2_FWD -i "$i" -j DROP || return 1
        "$IPT" -A NX2_FWD -o "$i" -j DROP || return 1
    done
    "$IPT" -I INPUT 1 -j NX2_IN   || return 1
    "$IPT" -I OUTPUT 1 -j NX2_OUT || return 1
    "$IPT" -I FORWARD 1 -j NX2_FWD || return 1
    log "Netz-Isolation AKTIV ($IPT) fuer ${ISO_IFACES[*]}: nur TCP 55555/55556 (+ICMP lokal) zum Host, kein Forwarding (LAN/Internet gesperrt)."
}

# Prueft, ob die Regeln wirklich ganz oben in INPUT/OUTPUT/FORWARD haengen.
isolate_verify() {
    local base ch
    for base in INPUT OUTPUT FORWARD; do
        case "$base" in INPUT) ch=NX2_IN ;; OUTPUT) ch=NX2_OUT ;; FORWARD) ch=NX2_FWD ;; esac
        "$IPT" -S "$base" | sed -n 2p | grep -qx -- "-A $base -j $ch" || { log "FEHLER: $ch steht nicht an Position 1 in $base."; return 1; }
    done
    "$IPT" -S NX2_FWD | grep -q -- "-i ${ISO_IFACES[0]} -j DROP" || { log "FEHLER: Forward-DROP fuer ${ISO_IFACES[0]} fehlt."; return 1; }
    return 0
}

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
        if [[ "${NET_ISOLATE:-1}" == "1" ]]; then
            # Gleiche Regeln wie bei serve kurz setzen, pruefen, wieder entfernen.
            if isolate_up nx2-check-dummy && isolate_verify; then
                log "PASS Netz-Isolation: $IPT funktioniert (Forward-DROP + nur 55555/55556 zum Host)."
            else
                log "FAIL Netz-Isolation: Regeln lassen sich nicht setzen -> MODE=serve wuerde abbrechen."
                rc=1
            fi
            isolate_down
            log "Hinweis Host: ip_forward=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null) | FORWARD-Policy: $("${IPT:-iptables-nft}" -S FORWARD 2>/dev/null | head -1)"
        else
            log "WARN Netz-Isolation deaktiviert (NET_ISOLATE=0)."
        fi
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
        SERVE_IFACE="$IFACE"
        if [[ "$SERVE_IFACE" == "auto" ]]; then
            SERVE_IFACE="$(python3 "$APP" --detect-iface)" || { log "FEHLER: kein passender WLAN-Stick gefunden (MODE=list zeigt Details)."; exit 2; }
            log "Auto-Interface: $SERVE_IFACE"
        fi
        build_args
        ARGS+=(--iface "$SERVE_IFACE" --channel "$CHANNEL" --mode "$LDN_MODE")
        [[ -n "$CARRIER_TID" ]] && ARGS+=(--carrier-tid "$CARRIER_TID")
        [[ -n "$CARRIER_VER" ]] && ARGS+=(--carrier-ver "$CARRIER_VER")
        [[ -n "$HAS_EXFAT" ]]   && ARGS+=(--has-exfat "$HAS_EXFAT")
        [[ "$DRY_RUN" == "1" ]] && ARGS+=(--dry-run)
        [[ "$VERBOSE" == "1" ]] && ARGS+=(-v)
        log "Argumente: ${ARGS[*]} ${EXTRA_ARGS}"
        if [[ "${NET_ISOLATE:-1}" == "1" ]]; then
            if ! isolate_up "$SERVE_IFACE" ldn_mon ldn-tap || ! isolate_verify; then
                isolate_down
                log "ABBRUCH: Netz-Isolation konnte nicht gesetzt werden -> Server startet NICHT (fail-closed)."
                log "Nur wenn du das Risiko bewusst traegst: NET_ISOLATE=0."
                exit 3
            fi
        else
            log "WARNUNG: NET_ISOLATE=0 -> keine Firewall. Der Host leitet Pakete vom Stick evtl. ins LAN weiter (ip_forward)."
        fi
        # Python als Kindprozess, damit die Regeln nach dem Stop wieder entfernt werden.
        # shellcheck disable=SC2086
        python3 -u "$APP" "${ARGS[@]}" ${EXTRA_ARGS} &
        CHILD=$!
        trap 'kill -TERM "$CHILD" 2>/dev/null' TERM INT
        wait "$CHILD"; rc=$?
        while kill -0 "$CHILD" 2>/dev/null; do wait "$CHILD"; rc=$?; done
        isolate_down
        [[ "${NET_ISOLATE:-1}" == "1" ]] && log "Netz-Isolation entfernt."
        log "Server beendet (rc=$rc)."
        exit "$rc"
        ;;
    probe)
        log "MODE=probe -> Switch 2 auslesen (Variation, Firmware, exFAT). KEIN Update: Verbindung endet direkt nach dem Beitritt, kein nim-Server auf 55556."
        resolve_files || true
        [[ -n "$PROD_KEYS" && -n "$NX1_FW" ]] || { log "FEHLT: prod.keys und Switch-1-Firmware werden fuer die LDN-Schluessel gebraucht."; exit 2; }
        SERVE_IFACE="$IFACE"
        if [[ "$SERVE_IFACE" == "auto" ]]; then
            SERVE_IFACE="$(python3 "$APP" --detect-iface)" || { log "FEHLER: kein passender WLAN-Stick gefunden (MODE=list zeigt Details)."; exit 2; }
            log "Auto-Interface: $SERVE_IFACE"
        fi
        PARGS=(--iface "$SERVE_IFACE" --channel "$CHANNEL" --mode "$LDN_MODE" --prod-keys "$PROD_KEYS" --nx1-fw "$NX1_FW" --report "$DATA/probe_report.txt")
        [[ -n "$CARRIER_TID" ]] && PARGS+=(--carrier-tid "$CARRIER_TID")
        [[ -n "$CARRIER_VER" ]] && PARGS+=(--carrier-ver "$CARRIER_VER")
        [[ "$VERBOSE" == "1" ]] && PARGS+=(-v)
        if [[ "${NET_ISOLATE:-1}" == "1" ]]; then
            if ! isolate_up "$SERVE_IFACE" ldn_mon ldn-tap || ! isolate_verify; then
                isolate_down; log "ABBRUCH: Netz-Isolation konnte nicht gesetzt werden (fail-closed)."; exit 3
            fi
        fi
        python3 -u "${APP_DIR:-/app}/var_probe.py" "${PARGS[@]}" &
        CHILD=$!
        trap 'kill -TERM "$CHILD" 2>/dev/null' TERM INT
        wait "$CHILD"; rc=$?
        while kill -0 "$CHILD" 2>/dev/null; do wait "$CHILD"; rc=$?; done
        isolate_down
        [[ "$rc" -eq 0 ]] && log "Probe fertig -> $DATA/probe_report.txt" || log "Probe ohne Ergebnis (rc=$rc)."
        exit "$rc"
        ;;
    shell)
        exec bash
        ;;
    *)
        log "Unbekannter MODE='${MODE}'. Erlaubt: check | probe | list | selftest | serve | shell"
        exit 1
        ;;
esac
