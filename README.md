# nx2-ldn-server

The `PC_SERVER` from **NX2 Local Updater AIO v1.0.1** (by JmpCallPoo, GPL-2.0) packaged as a container for Unraid.
It updates a stock Nintendo Switch 2 offline via *Match Version with Local Users* (LDN), using a USB Wi-Fi stick plugged into the host.

> **No warranty.** Firmware updates carry risk (brick, data loss, ban). Use at your own risk.
> **No keys and no firmware included.** You supply everything in `/data` yourself.

Upstream thread: <https://gbatemp.net/threads/updating-a-switch-2-to-23-0-1-from-a-modded-switch-1.686892/>
The upstream files in `app/` are unchanged; see `app/UPSTREAM_SHA256`, which was checked against the `SHA256SUMS` in the AIO package.

## Requirements

- A USB Wi-Fi stick whose driver is **loaded by the host kernel** and that shows up as `wlanX` under `/sys/class/net`.
  The container uses the host kernel's driver.
  The stick must support AP mode, monitor mode and `CONTROL_PORT_OVER_NL80211`.
  Confirmed working in the thread: TL-WN823N v2/v3 (`rtl8xxxu`) and RTL8822BU (`rtw88_8822bu`, e.g. Archer T3U Plus).
- Run the container with `--net=host --privileged` (the template sets both).
- Do not configure the stick in Unraid's network settings, otherwise Unraid and the container fight over the interface.

## Layout of `/data`

```
/mnt/user/appdata/nx2-ldn-server/
├── prod.keys                 Switch 1 prod.keys (Lockpick_RCM_PRO / >=1.9.20)
├── NX1_FW/                   Switch 1 firmware 17.0.0-23.5.0 (folder, or NX1_FW.zip / *Switch1*Firmware*.zip / Firmware*.zip)
├── firmwares/
│   └── NX2_23_0_1/           Switch 2 firmware (.cnmt + .cnmt.nca + .nca, 449 files)
└── nx2_ldn_server.log        written by the server
```

A zip of the Switch 2 firmware (`*Switch2*Firmware*.zip`, `NX2*.zip`) is extracted once automatically into `firmwares/NX2_from_zip/` (flattened, `.cnmt` + `.nca` only).
A Switch 1 firmware zip is read directly; no extraction needed.

## Modes (`MODE`)

| MODE       | What it does                                                                                     | Contacts Switch 2 |
|------------|--------------------------------------------------------------------------------------------------|-------------------|
| `check`    | **Default.** Full pre-flight check, see below. Writes `/data/preflight_report.txt`              | no                |
| `serve`    | Starts the LDN server (`PCUpdater`)                                                              | yes               |
| `list`     | Lists Wi-Fi adapters only                                                                        | no                |
| `selftest` | Runs only the upstream offline self-test (keys, catalog, crypto, LCS+nim E2E on localhost)       | no                |
| `shell`    | Opens a bash shell for debugging                                                                 | no                |

### What `MODE=check` tests

1. **Environment:** root; `iw`/`ip` present; `cryptography` (AES-ECB/CTR, AES-CCM); `/proc/sys` writable (privileged); AF_PACKET raw socket; host network; `cfg80211`/`mac80211`; the nl80211 Generic Netlink family; `/dev/net/tun` plus creating a TAP device.
2. **Adapter:** interface present; driver and USB ID, compared against the drivers confirmed in the thread; AP mode, monitor mode, `CONTROL_PORT_OVER_NL80211`, and the AP + monitor interface combination; the LDN channel is usable (no `disabled`/`no IR`/`radar`); regulatory domain; rfkill; whether the stick is already connected to a Wi-Fi network or holds an IP address (meaning the host is using it); leftover `ldn_mon`/`ldn-tap` interfaces from an earlier run.
3. **Ports:** TCP 55555/55556 are free.
4. **Files:** extracts the secrets from `prod.keys` + NX1_FW; checks the SHA-256 of every Switch 2 firmware file; checks the SystemUpdate meta and `has_exfat`; reports whether the package is Variation 11 or 12 (`0x040000000000084e` present or not).
5. **Live LDN AP**, using the upstream `LdnAccessPoint` class: SET_INTERFACE AP, START_AP with CONTROL_PORT_OVER_NL80211, CCMP key, frame registration, monitor VIF next to the AP, sending LDN advertisement Action frames for `CHECK_HOLD` seconds, then teardown back to `managed`. Runs once in `ap` mode and once in `ap-tap` mode. If the keys are present it uses the real secrets, otherwise random ones. The SSID is random and hidden. The Switch 2 does not need to be switched on.
6. If everything passes and all files are present, the upstream `--self-test` runs as well.

The container exits with exit code 0 only when nothing ended in FAIL.

## Without the template

```bash
docker run --rm -it --name nx2-ldn-server --net=host --privileged \
  -v /mnt/user/appdata/nx2-ldn-server:/data \
  -e MODE=check ghcr.io/cosmicflow2512/nx2-ldn-server:latest
```

## Switch 2 side

1. Delete all saved Wi-Fi networks. Unplug any LAN cable from the dock. Then turn Airplane Mode off.
2. Highlight the carrier game → `+` → Software Update → Match Version with Local Users → join **PCUpdater**.
3. Confirm the popup. Phase 1 takes about 65–70 s with the bar at 0 %. Phase 2 takes about 4–6 min, then the console reboots.

## License

GPL-2.0, see `LICENSE`. The upstream code is by JmpCallPoo (NX2 Local Updater).
