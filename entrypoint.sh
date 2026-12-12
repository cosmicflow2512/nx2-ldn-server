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
        NX1_FW="$(ls -1 "$DATA"/Firmware*.zip 2>/dev/null | head -n1 || true)"
    fi

    FW_DIR=""
    if [[ -d "$DATA/firmwares" ]]; then
        local candidates=()
        for d in "$DATA"/firmwares/*/; do
            [[ -d "$d" ]] || continue
            ls "$d"*.cnmt >/dev/null 2>&1 && candidates+=("${d%/}")
        done
        if [[ "${#candidates[@]}" -eq 1 ]]; then
            FW_DIR="${candidates[0]}"
        elif [[ "${#candidates[@]}" -gt 1 ]]; then
            log "Mehrere Firmware-Ordner in $DATA/firmwares gefunden: ${candidates[*]}"
            log "Setze FW_DIR per EXTRA_ARGS (--fw-dir /data/firmwares/<ordner>) oder lass nur einen Ordner liegen."
        fi
    fi

    local missing=0
    [[ -n "$PROD_KEYS" ]] || { log "FEHLT: $DATA/prod.keys"; missing=1; }
    [[ -n "$NX1_FW" ]]    || { log "FEHLT: $DATA/NX1_FW/ (oder NX1_FW.zip / Firmware*.zip) = Switch-1-Firmware"; missing=1; }
    if [[ -z "$FW_DIR" && "$EXTRA_ARGS" != *"--fw-dir"* ]]; then
        log "FEHLT: $DATA/firmwares/<NX2_23_0_1>/ mit .cnmt/.cnmt.nca/.nca = Switch-2-Firmware"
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
    list)
        log "MODE=list -> WLAN-Adapter pruefen (AP / monitor / CONTROL_PORT_OVER_NL80211)"
        python3 "$APP" --list-ifaces
        rc=$?
        log "Fertig (rc=$rc). Fuer den Datei-Check MODE=selftest setzen, fuer das Update MODE=serve."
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
        log "Unbekannter MODE='${MODE}'. Erlaubt: list | selftest | serve | shell"
        exit 1
        ;;
esac
