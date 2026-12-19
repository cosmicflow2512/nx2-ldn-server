#!/usr/bin/env bash
set -uo pipefail

DATA="${DATA_DIR:-/data}"
APP="${APP_DIR:-/app}/nx2_ldn_server.py"

log() { echo "[entrypoint] $*"; }

# ---------------------------------------------------------------------------
# Netz-Isolation (NET_ISOLATE=1, Standard): Die Switch 2 darf ueber den Stick
# nur TCP 55555/55556 auf diesem Host erreichen. Kein Forwarding ins LAN/Internet,
# keine anderen Host-Dienste. IPv4 (iptables) und IPv6 (ip6tables), gleiches
# Backend wie der Host (legacy oder nft).
# Jede Instanz hat eigene Ketten (NX2_<id>_IN/_OUT/_FWD) und entfernt nur diese.
# Parallele Instanzen verhindert die Instanz-Sperre (acquire_lock); alte Ketten
# abgestuerzter Laeufe raeumt nur der Inhaber der Sperre weg.
# ---------------------------------------------------------------------------
INST_ID="$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
CH_PREFIX="NX2_${INST_ID}"
IPT=""
IP6T=""
V6=0
ISO_IFACES=()

acquire_lock() {
    coproc LOCKP { exec python3 -u "${APP_DIR:-/app}/instance_lock.py"; }
    local line=""
    read -r -t 10 line <&"${LOCKP[0]}" || true
    if [[ "$line" != "LOCKED" ]]; then
        log "ABBRUCH: Eine andere nx2-ldn-server-Instanz laeuft bereits auf diesem Host (check/probe/serve teilen sich Stick und Firewall)."
        exit 4
    fi
    log "Instanz-Sperre gesetzt (id=$INST_ID)."
}

pick_iptables() {
    local be
    if [[ -n "${IPT_BACKEND:-}" ]]; then
        be="$IPT_BACKEND"
    else
        local nl nn
        nl=$(iptables-legacy -S 2>/dev/null | wc -l)
        nn=$(iptables-nft -S 2>/dev/null | wc -l)
        # Das Backend mit den meisten Regeln ist das, das der Host (Docker/libvirt) benutzt.
        if [[ "$nl" -gt "$nn" ]]; then be=legacy; else be=nft; fi
    fi
    IPT="iptables-$be"
    IP6T="ip6tables-$be"
    command -v "$IPT" >/dev/null 2>&1 && "$IPT" -S INPUT >/dev/null 2>&1 || return 1
    if [[ -e /proc/net/if_inet6 ]]; then
        V6=1
        command -v "$IP6T" >/dev/null 2>&1 && "$IP6T" -S INPUT >/dev/null 2>&1 || { log "FEHLER: IPv6 ist aktiv, aber $IP6T nicht nutzbar."; return 1; }
    else
        V6=0
    fi
    return 0
}

fw_tools() { echo "$IPT"; [[ "$V6" == "1" ]] && echo "$IP6T"; return 0; }

_drop_chain() {  # $1=tool $2=chain
    local base
    for base in INPUT OUTPUT FORWARD; do
        while "$1" -D "$base" -j "$2" 2>/dev/null; do :; done
    done
    "$1" -F "$2" 2>/dev/null
    "$1" -X "$2" 2>/dev/null
    return 0
}

isolate_down() {
    [[ -n "$IPT" ]] || return 0
    local t sfx
    for t in $(fw_tools); do
        for sfx in IN OUT FWD; do _drop_chain "$t" "${CH_PREFIX}_${sfx}"; done
    done
    return 0
}

# Nur mit gehaltener Instanz-Sperre aufrufen: entfernt NX2_*-Ketten frueherer,
# abgebrochener Laeufe (inkl. alter Namen NX2_IN/NX2_OUT/NX2_FWD).
cleanup_stale() {
    pick_iptables || return 0
    local t ch n=0
    for t in $(fw_tools); do
        while read -r ch; do
            [[ "$ch" == ${CH_PREFIX}_* ]] && continue
            _drop_chain "$t" "$ch"; n=$((n+1))
        done < <("$t" -S 2>/dev/null | awk '$1=="-N" && $2 ~ /^NX2_/ {print $2}')
    done
    [[ "$n" -gt 0 ]] && log "Alte Firewall-Ketten frueherer Laeufe entfernt: $n"
    return 0
}

isolate_up() {
    # $@ = Interfaces, die abgeschottet werden (Stick + ldn_mon + ldn-tap)
    ISO_IFACES=("$@")
    pick_iptables || { log "FEHLER: iptables nicht nutzbar (Backend ${IPT:-?})."; return 1; }
    isolate_down
    local t i icmp IN="${CH_PREFIX}_IN" OUT="${CH_PREFIX}_OUT" FWD="${CH_PREFIX}_FWD"
    for t in $(fw_tools); do
        if [[ "$t" == ip6tables-* ]]; then icmp=ipv6-icmp; else icmp=icmp; fi
        for ch in "$IN" "$OUT" "$FWD"; do "$t" -N "$ch" || return 1; done
        for i in "${ISO_IFACES[@]}"; do
            "$t" -A "$IN"  -i "$i" -p tcp --dport 55555 -j ACCEPT || return 1
            "$t" -A "$IN"  -i "$i" -p tcp --dport 55556 -j ACCEPT || return 1
            "$t" -A "$IN"  -i "$i" -p "$icmp" -j ACCEPT || return 1
            "$t" -A "$IN"  -i "$i" -j DROP || return 1
            "$t" -A "$OUT" -o "$i" -p tcp --sport 55555 -j ACCEPT || return 1
            "$t" -A "$OUT" -o "$i" -p tcp --sport 55556 -j ACCEPT || return 1
            "$t" -A "$OUT" -o "$i" -p "$icmp" -j ACCEPT || return 1
            "$t" -A "$OUT" -o "$i" -j DROP || return 1
            "$t" -A "$FWD" -i "$i" -j DROP || return 1
            "$t" -A "$FWD" -o "$i" -j DROP || return 1
        done
        "$t" -I INPUT 1 -j "$IN"    || return 1
        "$t" -I OUTPUT 1 -j "$OUT"  || return 1
        "$t" -I FORWARD 1 -j "$FWD" || return 1
    done
    log "Netz-Isolation AKTIV ($IPT$([[ "$V6" == 1 ]] && echo " + $IP6T" || echo ", IPv6 im Kernel aus")) fuer ${ISO_IFACES[*]}: nur TCP 55555/55556 (+ICMP) zum Host, kein Forwarding."
}

# Prueft, ob die Regeln wirklich ganz oben in INPUT/OUTPUT/FORWARD haengen (IPv4 und IPv6).
isolate_verify() {
    local t base sfx
    for t in $(fw_tools); do
        for base in INPUT OUTPUT FORWARD; do
            case "$base" in INPUT) sfx=IN ;; OUTPUT) sfx=OUT ;; FORWARD) sfx=FWD ;; esac
            "$t" -S "$base" | sed -n 2p | grep -qx -- "-A $base -j ${CH_PREFIX}_${sfx}" || { log "FEHLER ($t): ${CH_PREFIX}_${sfx} steht nicht an Position 1 in $base."; return 1; }
        done
        "$t" -S "${CH_PREFIX}_FWD" | grep -q -- "-i ${ISO_IFACES[0]} -j DROP" || { log "FEHLER ($t): Forward-DROP fuer ${ISO_IFACES[0]} fehlt."; return 1; }
    done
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

    NX2_DIR=""
    if [[ "$EXTRA_ARGS" == *"--fw-dir"* ]]; then
        log "FEHLER: --fw-dir bitte nicht in EXTRA_ARGS, sondern als Variable FW_DIR setzen (gilt dann fuer alle Modi)."
        return 1
    fi
    if [[ -n "${FW_DIR:-}" ]]; then
        local d="$FW_DIR"
        [[ "$d" == /* ]] || d="$DATA/$d"
        if [[ -d "$d" ]] && ls "$d"/*.cnmt >/dev/null 2>&1; then
            NX2_DIR="$d"
        else
            log "FEHLER: FW_DIR=$FW_DIR existiert nicht oder enthaelt keine .cnmt-Dateien."
        fi
    else
        find_fw_dirs() {
            local d
            [[ -d "$DATA/firmwares" ]] || return 0
            for d in "$DATA"/firmwares/*/; do
                [[ -d "$d" ]] || continue
                d="${d%/}"
                # Automatisch entpackte Ordner zaehlen nur mit .complete-Marker.
                [[ "$(basename "$d")" == "NX2_from_zip" && ! -f "$d/.complete" ]] && continue
                ls "$d"/*.cnmt >/dev/null 2>&1 && echo "$d"
            done
        }
        local nx2zip=""
        shopt -s nullglob nocaseglob
        for f in "$DATA"/*switch2*firmware*.zip "$DATA"/*nx2*firmware*.zip "$DATA"/NX2*.zip; do nx2zip="$f"; break; done
        shopt -u nullglob nocaseglob
        mapfile -t candidates < <(find_fw_dirs)
        # ZIP vorhanden und noch kein (vollstaendiger, zum ZIP passender) NX2_from_zip -> transaktional entpacken
        if [[ -n "$nx2zip" ]]; then
            local only_zipdir=1 c
            for c in "${candidates[@]}"; do [[ "$(basename "$c")" != "NX2_from_zip" ]] && only_zipdir=0; done
            if [[ "$only_zipdir" == 1 ]]; then
                log "Switch-2-Firmware-ZIP: $(basename "$nx2zip") -> pruefe/entpacke nach $DATA/firmwares/NX2_from_zip"
                python3 "${APP_DIR:-/app}/extract_fw.py" "$nx2zip" "$DATA/firmwares/NX2_from_zip" || log "FEHLER: Entpacken fehlgeschlagen -> keine Switch-2-Firmware."
                mapfile -t candidates < <(find_fw_dirs)
            fi
        fi
        if [[ "${#candidates[@]}" -eq 1 ]]; then
            NX2_DIR="${candidates[0]}"
        elif [[ "${#candidates[@]}" -gt 1 ]]; then
            log "FEHLER: Mehrere Firmware-Ordner gefunden: ${candidates[*]}"
            log "Setze die Variable FW_DIR (z. B. FW_DIR=firmwares/NX2_23_0_1) oder lass nur einen Ordner liegen."
        fi
    fi

    local missing=0
    [[ -n "$PROD_KEYS" ]] || { log "FEHLT: $DATA/prod.keys"; missing=1; }
    [[ -n "$NX1_FW" ]]    || { log "FEHLT: Switch-1-Firmware ($DATA/NX1_FW/, NX1_FW.zip, *Switch1*Firmware*.zip oder Firmware*.zip)"; missing=1; }
    [[ -n "$NX2_DIR" ]]   || { log "FEHLT: Switch-2-Firmware ($DATA/firmwares/<ordner>/, *Switch2*Firmware*.zip oder FW_DIR)"; missing=1; }
    return "$missing"
}

build_args() {
    ARGS=(--prod-keys "$PROD_KEYS" --nx1-fw "$NX1_FW" --log-file "$DATA/nx2_ldn_server.log")
    ARGS+=(--fw-dir "$NX2_DIR")
}

# Fuer tests/run_tests.sh: nur Funktionen laden.
[[ "${ENTRYPOINT_SOURCE_ONLY:-0}" == "1" ]] && return 0 2>/dev/null

check_env

case "${MODE}" in
    check)
        log "MODE=check -> kompletter Vorab-Test (Umgebung, Treiber, Stick, Kanal, Ports, Dateien, LDN-AP live). Die Switch 2 wird NICHT kontaktiert."
        acquire_lock
        cleanup_stale
        files_ok=1
        resolve_files || files_ok=0
        log "Dateien: prod.keys=${PROD_KEYS:-FEHLT} | NX1=${NX1_FW:-FEHLT} | NX2=${NX2_DIR:-FEHLT}"
        CHK=(--iface "$IFACE" --channel "$CHANNEL" --hold "${CHECK_HOLD:-5}" --report "$DATA/preflight_report.txt" --require-files)
        [[ -n "$PROD_KEYS" ]] && CHK+=(--prod-keys "$PROD_KEYS")
        [[ -n "$NX1_FW" ]]    && CHK+=(--nx1-fw "$NX1_FW")
        [[ -n "$NX2_DIR" ]]   && CHK+=(--fw-dir "$NX2_DIR")
        python3 "${APP_DIR:-/app}/preflight.py" "${CHK[@]}"
        rc=$?
        if [[ "${NET_ISOLATE:-1}" == "1" ]]; then
            # Gleiche Regeln wie bei serve kurz setzen, pruefen, wieder entfernen (eigene Ketten dieser Instanz).
            if isolate_up nx2-check-dummy && isolate_verify; then
                log "PASS Netz-Isolation: $IPT$([[ "$V6" == 1 ]] && echo " + $IP6T") funktioniert (Forward-DROP + nur 55555/55556 zum Host)."
            else
                log "FAIL Netz-Isolation: Regeln lassen sich nicht setzen -> MODE=serve wuerde abbrechen."
                rc=1
            fi
            isolate_down
            log "Hinweis Host: ip_forward=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null) | FORWARD-Policy: $("${IPT:-iptables-nft}" -S FORWARD 2>/dev/null | head -1)"
        else
            log "WARN Netz-Isolation deaktiviert (NET_ISOLATE=0)."
        fi
        selftest_ok=0
        if [[ "$files_ok" -ne 1 ]]; then
            log "FAIL Pflichtdateien: prod.keys, Switch-1- und Switch-2-Firmware muessen eindeutig vorhanden sein."
            rc=1
        elif [[ "$rc" -eq 0 ]]; then
            log "Vorab-Test OK -> zusaetzlich Upstream-Selftest (Keys, Katalog, LDN-Krypto, LCS+nim E2E lokal)"
            python3 "$APP" --self-test --prod-keys "$PROD_KEYS" --nx1-fw "$NX1_FW" --fw-dir "$NX2_DIR" --no-log-file
            src=$?
            if [[ "$src" -eq 0 ]]; then selftest_ok=1; log "Upstream-Selftest PASS"; else rc="$src"; log "Upstream-Selftest FAIL (rc=$src)"; fi
        fi
        [[ "$rc" -eq 0 && "$selftest_ok" -ne 1 ]] && { log "FAIL: Upstream-Selftest wurde nicht ausgefuehrt."; rc=1; }
        log "Report: $DATA/preflight_report.txt"
        if [[ "$rc" -eq 0 ]]; then
            log "ALLES OK -> naechster Schritt MODE=probe (Variation pruefen) oder MODE=serve."
        else
            log "NICHT BEREIT (rc=$rc)."
        fi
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
    serve|probe)
        if [[ "$MODE" == "probe" ]]; then
            log "MODE=probe -> Pruefmodus: nur Metadaten, KEIN Update. Server beendet sich nach dem Ergebnis."
            DRY_RUN=0
        else
            log "MODE=serve -> LDN-Server starten"
        fi
        acquire_lock
        cleanup_stale
        resolve_files || exit 2
        log "Dateien: prod.keys=$PROD_KEYS | NX1=$NX1_FW | NX2=$NX2_DIR"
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
        WATCH_ARGS=("${ARGS[@]}"); [[ "$MODE" == "probe" ]] && WATCH_ARGS+=(--probe)
        python3 -u "$(dirname "$APP")/serve_watch.py" "${WATCH_ARGS[@]}" ${EXTRA_ARGS} &
        CHILD=$!
        trap 'kill -TERM "$CHILD" 2>/dev/null' TERM INT
        wait "$CHILD"; rc=$?
        while kill -0 "$CHILD" 2>/dev/null; do wait "$CHILD"; rc=$?; done
        isolate_down
        [[ "${NET_ISOLATE:-1}" == "1" ]] && log "Netz-Isolation entfernt."
        log "Server beendet (rc=$rc)."
        exit "$rc"
        ;;
    shell)
        exec bash
        ;;
    *)
        log "Unbekannter MODE='${MODE}'. Erlaubt: check | probe | serve | list | selftest | shell"
        exit 1
        ;;
esac
