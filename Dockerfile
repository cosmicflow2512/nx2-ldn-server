# Python-Minor fest: 3.15 lief am 2026-12-12 mit MODE=check + Upstream-Selftest erfolgreich (Python 3.15.3).
# Wechsel auf eine neue Minor-Version nur bewusst (Tag hier aendern, dann MODE=check).
FROM python:3.15-slim

LABEL org.opencontainers.image.title="nx2-ldn-server" \
      org.opencontainers.image.description="NX2 Local Updater PC_SERVER (Linux Wi-Fi LDN) as a container for Unraid" \
      org.opencontainers.image.source="https://github.com/cosmicflow2512/nx2-ldn-server" \
      org.opencontainers.image.licenses="GPL-2.0-only"

RUN apt-get update \
 && apt-get install -y --no-install-recommends iw iproute2 iptables \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY app/requirements.txt /app/requirements.txt
COPY constraints.txt /constraints.txt
RUN pip install --no-cache-dir -r /app/requirements.txt -c /constraints.txt

COPY app/ /app/
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENV MODE=check \
    CHECK_HOLD=5 \
    IFACE=auto \
    CHANNEL=1 \
    LDN_MODE=ap \
    CARRIER_TID= \
    CARRIER_VER= \
    HAS_EXFAT= \
    DRY_RUN=0 \
    VERBOSE=0 \
    EXTRA_ARGS= \
    NET_ISOLATE=1 \
    IPT_BACKEND= \
    FW_DIR= \
    PYTHONUNBUFFERED=1

VOLUME ["/data"]
ENTRYPOINT ["/entrypoint.sh"]
