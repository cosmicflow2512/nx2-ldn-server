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

A zip of the Switch 2 firmware (`*Switch2*Firmware*.zip`, `NX2*.zip`) is extracted automatically and **transactionally** into `firmwares/NX2_from_zip/`:
the files go into a hidden temporary folder first, with a CRC-32 check on every member. The folder is then validated (`.cnmt` count = `.cnmt.nca` count, upstream catalog with SHA-256, SystemUpdate meta present) and only then renamed.
A folder without the `.complete` marker, for example from an interrupted run, is never used; it is discarded and extracted again. If the zip changes, the folder is rebuilt.
The SHA-256 for the marker and the extraction come from the **same open file**. If the zip changes during processing, or is replaced by another file (e.g. while it is still being copied to the share), the run aborts and no marker is written. The same applies to the cache check: before a cache hit is accepted, the script checks that the path still points to the file it hashed.
A SystemUpdate CNMT whose sub-meta table is truncated counts as broken (FAIL). Sub-metas that are listed but missing locally, in an otherwise valid table, remain INFO.
If there are several firmware folders, nothing is guessed. Set `FW_DIR` (relative to `/data` or absolute). `FW_DIR` applies to `check`, `probe` and `serve`.
A Switch 1 firmware zip is read directly; no extraction needed.

## Modes (`MODE`)

| MODE       | What it does                                                                                     | Contacts Switch 2 |
|------------|--------------------------------------------------------------------------------------------------|-------------------|
| `check`    | **Default.** Full pre-flight check, see below. Writes `/data/preflight_report.txt`              | no                |
| `probe`    | Shows whether the console requests metas that are missing from the package. Metadata only, **no firmware file**; stops before the first firmware file. Exit code + `/data/probe_report.json` | yes (metadata only) |
| `serve`    | Starts the LDN server (`PCUpdater`)                                                              | yes               |
| `list`     | Lists Wi-Fi adapters only                                                                        | no                |
| `selftest` | Runs only the upstream offline self-test (keys, catalog, crypto, LCS+nim E2E on localhost)       | no                |
| `shell`    | Opens a bash shell for debugging                                                                 | no                |

### What `MODE=check` tests

1. **Environment:** root; `iw`/`ip` present; `cryptography` (AES-ECB/CTR, AES-CCM); `/proc/sys` writable (privileged); AF_PACKET raw socket; host network; `cfg80211`/`mac80211`; the nl80211 Generic Netlink family; `/dev/net/tun` plus creating a TAP device.
2. **Adapter:** interface present; driver and USB ID, compared against the drivers confirmed in the thread; AP mode, monitor mode, `CONTROL_PORT_OVER_NL80211`, and the AP + monitor interface combination; the LDN channel is usable (no `disabled`/`no IR`/`radar`); regulatory domain; rfkill; leftover `ldn_mon`/`ldn-tap` interfaces from an earlier run.
   **Interface free?** (`app/iface_state.py`, fail-safe) is accepted only if all three hold:
   - `iw dev … info` succeeds and reports exactly `type managed`
   - `iw dev … link` reports `Not connected`
   - no address of its own is a host address: every IPv4 outside 169.254/16 and every IPv6 that is not `fe80::/10` counts. The addresses come from `ip -j addr` (structured JSON). An empty list is fine. Unreadable output, a top level that is not a list, or an interface entry without an `addr_info` list counts as "unclear".

   A failed command or unreadable output counts as "unclear". The result is a FAIL, and the live test is skipped. `probe` and `serve` run the same check **immediately before the AP starts**; if it fails, they exit with code 5.
3. **Ports:** TCP 55555/55556 are free.
4. **Files:** extracts the secrets from `prod.keys` + NX1_FW; checks the SHA-256 of every Switch 2 firmware file (upstream); checks the SystemUpdate meta and `has_exfat`.
   **Completeness** (`app/validate_fw.py`, container add-on): every `.cnmt` has its `.cnmt.nca`, and every content referenced in a `.cnmt` is present as a `.nca` with the expected size and full SHA-256 (FAIL otherwise). Orphan NCAs give a WARN. The upstream loader does not check this in normal mode: it would accept a package with a missing referenced NCA.
   Neutral info: whether `0x040000000000084e` is in the package, and which metas the SystemUpdate lists that are not in the package. Which of them a console requests depends on the console; only `MODE=probe` shows that. Package size (299/150) is only a plausibility hint.
5. **Live LDN AP**, using the upstream `LdnAccessPoint` class: SET_INTERFACE AP, START_AP with CONTROL_PORT_OVER_NL80211, CCMP key, frame registration, monitor VIF next to the AP, sending LDN advertisement Action frames for `CHECK_HOLD` seconds, then teardown back to `managed`. Runs once in `ap` mode and once in `ap-tap` mode. If the keys are present it uses the real secrets, otherwise random ones. The SSID is random and hidden. The Switch 2 does not need to be switched on.
6. If everything passes and all files are present, the upstream `--self-test` runs as well.

The container exits with exit code 0 and `ALLES OK` only when every item passed **and** the upstream self-test ran. Missing or ambiguous keys or firmware count as FAIL.

### Concurrent instances, firewall, IPv6

- `check`, `probe` and `serve` take a host-wide lock: an abstract Unix socket in the shared host network namespace. The kernel releases it automatically when the container ends. A second instance aborts with exit code 4.
- Every instance uses its own firewall chains (`NX2_<id>_IN/_OUT/_FWD`) and removes only those. Chains left over from crashed runs are removed only by the current lock holder.
- The isolation covers IPv4 (`iptables`) and, when IPv6 is enabled in the kernel, IPv6 (`ip6tables`) with the same backend as the host. It makes no global IPv6 changes on the host.

### `EXTRA_ARGS`: managed options are not allowed

The interface that is checked and firewalled, the validated firmware, keys, channel, mode and carrier must be exactly what the server uses.
`app/args_guard.py` therefore parses `EXTRA_ARGS` with the **real upstream parser** and detects every spelling: `--iface wlan1`, `--iface=wlan1`, abbreviations such as `--if wlan1`, and also the default value written out explicitly.
Not allowed in `EXTRA_ARGS`:
- `--iface`, `--channel`, `--mode`, `--fw-dir`, `--prod-keys`, `--nx1-fw`
- `--carrier-tid`, `--carrier-ver`, `--has-exfat`, `--dry-run`, `-v`
- `--log-file`, `--no-log-file`, `--no-hash-verify`
- `--list-ifaces`, `--detect-iface`, `--self-test`
- unknown options

Any of these gives exit code 2 **before** the AP starts. The guard also checks that the effective final argument list matches the checked values.
Allowed are, for example, `--nickname`, `--sniff-diag`, `--version`.
**`--manual` is not allowed**: the container has no interactive input (Unraid starts it without a TTY), so the upstream `input()` would end immediately with EOF.
`EXTRA_ARGS` is split **exactly once** by the startup script: all lines, on whitespace only, with no glob expansion. The guard checks that same array, and the server receives it.
In `MODE=selftest`, `EXTRA_ARGS` is not allowed at all (exit 2). A self-test counts as passed only with exit code 0 **and** a `[PASS] … self-test` line.

### Limitation: upstream self-test

The upstream self-test, which is mandatory in `check`, requires at least 200 NCAs and 140 metas (`nx2_ldn_server.py`, unchanged).
A smaller but structurally complete package would fail there, even though the container's completeness check (`validate_fw.py`) passes.
For the documented full 23.0.1 package (299/150) this does not apply. The report lists the container check and the upstream self-test separately.

### Run times

The firmware is read several times: ZIP SHA-256, upstream SHA prefixes, full SHA-256 of the content NCAs, upstream self-test.
To keep this down, `extract_fw.py` hashes and extracts from **one** open file. If the startup script has already fully checked a folder in the same run (`NX2_VALIDATED`), `preflight.py` does not hash it again.
The startup script logs the duration of each check. Integrity checks are never switched off for speed.

### Pinned versions

The `Dockerfile` pins `python:3.15-slim`, and `constraints.txt` pins `cryptography==51.0.1`. This combination passed `MODE=check` and the upstream self-test on 2026-12-12.

### Tests

`sudo bash tests/run_tests.sh` runs the regression tests: ZIP handling, firmware resolution, exit codes, lock, IPv4/IPv6 firewall, and SIGTERM in `serve`. They need no stick and no Switch 2. CI runs them before every image build.

## Offline: network isolation (`NET_ISOLATE=1`, default)

The server only hosts a local LDN network (`169.254.N.0/24`, no DHCP, no gateway, no DNS) and never connects out itself.
With `--net=host`, though, the host kernel decides what happens to packets coming from the stick.
On Unraid `net.ipv4.ip_forward=1` and `-P FORWARD ACCEPT` are common, so the host would route traffic from the stick into the LAN, and every host service listening on `0.0.0.0` (web UI, SMB, SSH …) would be reachable from the LDN network.

With `MODE=serve` the container therefore applies firewall rules for the stick, `ldn_mon` and `ldn-tap` before the AP starts:

| Chain    | Rule                                                                                      |
|----------|-------------------------------------------------------------------------------------------|
| `NX2_FWD` | drop everything forwarded to or from the stick: no route into the LAN or the internet     |
| `NX2_IN`  | accept only TCP 55555/55556 (plus ICMP) from the stick, drop everything else               |
| `NX2_OUT` | send only from TCP 55555/55556 (plus ICMP) out of the stick, drop everything else          |

- The chains are hooked in at position 1 of `INPUT`/`OUTPUT`/`FORWARD` and checked after they are set.
- If they cannot be set, the server does **not** start (fail-closed, exit code 3).
- `docker stop` removes them again. After a hard kill they remain, which only keeps the stick blocked, and the next start cleans them up.
- The iptables backend (`legacy` or `nft`) is picked automatically: whichever one already holds the host's rules. Override with `IPT_BACKEND=legacy|nft`.
- `MODE=check` sets the same rules briefly, verifies them and removes them again.
- `NET_ISOLATE=0` disables all of this.

Check while the server is running (on the Unraid host):

```bash
iptables -S NX2_FWD; iptables -S NX2_IN; iptables -S FORWARD | sed -n 2p
```

On the Switch 2 side, delete all saved Wi-Fi networks and unplug the dock's LAN cable, otherwise the console can still go online on its own.

### `MODE=probe`: what does this console request?

`probe` runs the upstream server unchanged but swaps in its own nim handler (`app/nx2_probe.py`).
The handler answers every meta request and sends only the meta NCAs (`*.cnmt.nca`, a few KB each).
It stops before the first real firmware file or at `UpdateProgress`. Before starting, the entrypoint checks completeness the same way as `check`. An incomplete package does not start at all (exit code 2), so `PROBE_OK` cannot appear with an incomplete local package.

| Result | Exit | Meaning |
|---|---|---|
| `PROBE_OK` | 0 | Every meta requested **in this session** was in the package. **Not a guarantee** that the full update will succeed. |
| `PROBE_MISSING_META` | 10 | A requested meta is missing from the package. For `0x040000000000084e`, the GBAtemp thread observed this together with additional text-to-speech packages (Variation 12) and 2211-0516. |
| `PROBE_MISSING_CONTENT` | 11 | A requested content is missing from the package. |
| `PROBE_INCONCLUSIVE` | 12 | Session ended before a meaningful result: disconnect, Exit, UpdateProgress or firmware file **without prior meta requests**, no client. Also when a meta was only present **in a different version** (upstream fallback: same title ID and type). The mismatch is recorded in the report under `version_mismatches`. |
| `PROBE_SESSION_ERROR` | 13 | Protocol or session error. |
| `PROBE_REPORT_ERROR` | 14 | The report could not be written: either `RUNNING` already fails, in which case the probe does not start at all, or the final result fails, in which case the result is only in the log. A status of `ABORTED` with exit code 0 cannot occur; it becomes 14. |

Signals: if the probe/server process is killed by signal N, the container exits with 128+N (e.g. SIGKILL → 137).
- Killed **before** a result is stored: the report says `status: ABORTED`, `exit_code: 128+N`.
- Killed **after** the result is stored: the result is kept (`status: FINISHED`, `result`/`exit_code` of the probe). The report additionally records `process_exit_code: 128+N` and `shutdown_clean: false`. On a clean exit it says `shutdown_clean: true`.
- A hard stop of the whole container (SIGKILL on PID 1) prevents the EXIT trap: `RUNNING` can then remain, and the next start replaces it.
Other exit codes: 1 general, 2 configuration (files/stick/conflicting `EXTRA_ARGS`), 3 firewall, 4 another instance is running, 5 Wi-Fi interface busy or state unclear.
Leftover `probe_report.json.tmp-*` files from interrupted writes are removed at the next start, while the lock is held.
The report `/data/probe_report.json` is written **atomically** (temp file plus `rename`) and belongs to exactly one run: `run_id`, `started_at`, `status`.
`status` is `RUNNING` (written immediately after the lock is taken), `FINISHED` (result from the probe process), `START_ERROR` (error before the probe server, e.g. files, stick, firewall) or `ABORTED`. An old `PROBE_OK` therefore cannot survive a new run that fails.
It also contains: result, exit code, reason, firmware folder and version, number of requested metas, requested and missing title IDs, version mismatches, and where the probe stopped.

The client variation the Switch 2 reports (`var=12`) says nothing on its own. GBAtemp post 10964376 documents a console with `var=12` that updated with a package without `084e`. The deciding factor is which metas the console actually requests.
Not verified: whether the console temporarily stores the meta NCAs it received. The upstream `--dry-run` also sends a meta NCA and is described as "no flash". No guarantee is given that nothing on the console was changed.
If a later attempt fails with 2211-0525: maintenance mode (hold Volume + and − while powering on), then switch the console off again.

### Watcher during `MODE=serve` / `MODE=probe`

`app/serve_watch.py` shows at startup:
- what is in the package, neutrally
- the configured carrier, with known title IDs resolved to game names
- for `serve`, the author's reported waiting times: phase 1 about 65–70 s at 0 %, phase 2 about 4–6 min. These are not guaranteed limits, and nothing is aborted automatically.

Every 30 s it prints the time since the Switch 2 connected and since its last activity.
When a requested meta is missing, a block appears that separates the observation from the presumed cause.

## Hardware (status from the GBAtemp thread / own runs)

| Status | Chipset / driver | Source |
|---|---|---|
| CONFIRMED (full transfer) | RTL8192EU / `rtl8xxxu` (TL-WN823N v2/v3) | author, Linux mini PC, post 10954669 |
| CONFIRMED (full transfer, thread) | RTL8822BU / `rtw88_8822bu` | thread, Ubuntu Live USB (not verified by me) |
| PREFLIGHT_ONLY | RTL8822BU / `rtw88_8822bu` (Archer T3U Plus, `2357:0138`) under Unraid 7.4.1 in this container | `MODE=check` incl. live AP passed on 2026-12-12 |
| UNCONFIRMED | MT7612U `mt76x2u`, MT7921AU `mt7921u`, AR9271 `ath9k_htc` | author's README: "compatible", no transfer report |
| KNOWN_ISSUES | Intel `iwlwifi` | author: drops LDN/AP frames |

A passed `MODE=check` alone is not confirmation of full compatibility.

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
