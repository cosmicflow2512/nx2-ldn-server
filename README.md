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
├── NX1_FW/                   Switch 1 firmware 17.0.0-23.5.0 (folder, or NX1_FW.zip / Firmware*.zip)
├── firmwares/
│   └── NX2_23_0_1/           Switch 2 firmware (.cnmt + .cnmt.nca + .nca, 449 files)
└── nx2_ldn_server.log        written by the server
```

## Modes (`MODE`)

| MODE       | What it does                                                                          | Wi-Fi |
|------------|---------------------------------------------------------------------------------------|-------|
| `list`     | Lists Wi-Fi adapters with their AP / MON / CTRL support                                | yes   |
| `selftest` | Offline test: key extraction, Switch 2 firmware SHA-256, DeliveryInfo, LDN crypto, LCS+nim E2E | no    |
| `serve`    | Starts the LDN server (`PCUpdater`)                                                    | yes   |
| `shell`    | Opens a bash shell for debugging                                                       | –     |

Run the modes in order: `list` → `selftest` → `serve`.

## Without the template

```bash
docker run --rm -it --name nx2-ldn-server --net=host --privileged \
  -v /mnt/user/appdata/nx2-ldn-server:/data \
  -e MODE=list ghcr.io/cosmicflow2512/nx2-ldn-server:latest
```

## Switch 2 side

1. Delete all saved Wi-Fi networks. Unplug any LAN cable from the dock. Then turn Airplane Mode off.
2. Highlight the carrier game → `+` → Software Update → Match Version with Local Users → join **PCUpdater**.
3. Confirm the popup. Phase 1 takes about 65–70 s with the bar at 0 %. Phase 2 takes about 4–6 min, then the console reboots.

## License

GPL-2.0, see `LICENSE`. The upstream code is by JmpCallPoo (NX2 Local Updater).
