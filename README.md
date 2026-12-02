# luci-app-mtk-wed

A LuCI hardware offload status page for MediaTek Filogic (MT798x) on mainline OpenWrt.
The backend reads the PPE, WED, and mt76 interfaces of the mainline kernel (with per-band
`iw` client-health computation following `luci-app-airoha-npu` from
[luci-app-airoha](https://github.com/naoki66/luci-app-airoha), Apache-2.0), paired with a
ground-up V2 Spatial Hardware Studio frontend.

Supports MT7981, MT7986, MT7987, and MT7988. The PPEs, WEDs, ports, and Wi-Fi driver are
detected automatically from the system, so no per-board configuration is needed:

| SoC | PPE | WED | Wi-Fi driver |
| --- | --- | --- | --- |
| MT7981 | 2 | 1 (v2) | mt7915e (built-in WMAC) |
| MT7986 | 2 | 2 (v2) | mt7915e (built-in WMAC) |
| MT7987 | 2 | 1 (v3) | mt7996e (PCIe) |
| MT7988 | 3 | 3 (v3) | mt7996e (PCIe) |

## Features

- **Workspace & theming**:
  - Five focused workspace tabs (**Overview**, **Ports & GDM**, **Hardware Offload**,
    **Wi-Fi & MLO**, and **PPE Flows**) plus an **All-in-One** view toggle.
  - Section cards fold from their headers (keeping the top Arc Gauges and any active
    Reboot Banner visible); active view, fold state, and PPE polling interval persist in
    browser `localStorage`.
  - Adaptive Light/Dark styling automatically follows LuCI host themes (Argon, Bootstrap,
    Material, Aurora, OpenWrt 2020) via a strict-CSP static stylesheet (`mtk-wed.css`)
    with no inline `<style>` injection.
  - Includes live **Pause/Resume**, automatic background-tab pause, **PPE Flow Table
    Freeze**, and **Read-Only** ACL gating when the logged-in user lacks write permission.
  - **View-aware sampling**: `getStatus` is polled every 5 seconds, while the port, GDM MAC,
    Wi-Fi, and PPE reads (each an `rpcd` exec running `ubus`, `ethtool`, `iw`, or a debugfs
    scan on the router) are sampled every tick only while a visible card or the open
    Inspector shows them. Hidden datasets drop to a ~30-second cadence that keeps the tab
    alert dots and header anomaly pills current, and are fetched at once when a view
    reveals them; **Refresh** always samples everything.
  - **Render budget**: each poll reconciles the page by region, so a header, tab rail, or
    card whose new build is identical keeps its DOM (hover, scroll, selection, and
    animation state included) and costs no layout or paint. Folded cards build no body,
    off-screen scrollers skip rendering, and ambient motion holds while sampling is paused
    or stale.
  - **Keyboard & focus continuity**: the tab rail follows the WAI-ARIA tabs pattern (roving
    `tabindex`; `←` / `→` / `Home` / `End`), the Inspector Drawer traps `Tab` while open,
    and focus stays on the same control when a poll rebuilds the region around it.
  - **Luminous material layer**: layered card surfaces with specular edges, tone-matched
    gauge auras, a brushed-metal faceplate with recessed bays and glowing link LEDs, a
    blueprint dot grid behind the datapath, and tactile press states, all drawn with
    token-driven CSS gradients and filters (no images, no inline styles) in both themes.
- **Overview & interactive datapath**:
  - Four radial **Arc Gauges** summarizing PPE bind rate, WED offload state, CPU thermal
    and clock state, and active Wi-Fi airtime efficiency.
  - Five-column interactive **Datapath Topology** (`Ports -> GDM -> PPE -> WED -> Wi-Fi`,
    with a responsive stacked pipeline on mobile) linked to a slide-over **Frosted
    Inspector Drawer** displaying flow details (including L2 Ethernet MAC and copyable
    5-tuples), port/GDM counters, PPE summary, WED status, and band metrics.
  - Transient PPE read failures preserve the last good counters and mark them as **Stale**
    with the last successful sample timestamp across **Overview**, **Datapath Topology**,
    **Inspector Drawer**, and **PPE Flows**.
  - WED↔Wi-Fi band topology links include only `attached` WED instances and explicitly mark
    band pairing on multi-WED hardware as **Estimated** (mainline kernel `debugfs` does not
    export per-WED 802.11 band binding).
  - The topology draws what the hardware does rather than what happens to line up: ports
    sit level with their GDM and switch ports merge into one trunk, each PPE sits level
    with the GDM that feeds it, and every PPE and WED joins the offload bus at a single
    point (any PPE reaches any attached WED). Estimated band pairings are dotted links
    without traffic pulses; a filled dot marks a junction, so links that merely cross
    carry none. Below ~940 px the drawing scrolls sideways instead of shrinking its labels.
- **Ethernet ports & GDM MACs**:
  - **Physical Faceplate** view with `ethtool`-detected connector media (`RJ45` / `SFP+`
    / neutral fallback), negotiated speeds from `10M` to `10G`, link state, live RX/TX
    throughput deltas, and traffic/error counters. Max supported speed falls back to DT
    `phy-mode` when `ethtool` is not installed.
  - Inline 12-counter hardware MAC diagnostics per GDM (requires `ethtool`), reporting
    explicit per-GDM read failures rather than zeroed counters.
- **CPU telemetry & scaling**:
  - Architecture, temperature, governor, and maximum frequency controls with per-policy
    validation, atomic `sysfs`/UCI rollback on failure, and reboot persistence via
    `/etc/config/mtk_wed` and `/etc/init.d/mtk-wed`. Pre-save `sysfs` policies are
    journaled under `/var/run/mtk-wed` during `setCpuSettings` so an interrupted save
    (including `SIGKILL` on `rpcd` exec timeout) is reconciled on the next `getStatus` or
    `setCpuSettings` call; because `/var/run/mtk-wed` resides on `tmpfs`, journaling
    recovers from process signals/`SIGKILL` rather than whole-router power loss mid-write.
  - Dual-layer CPU frequency and temperature history chart plotting real sample timestamps
    with visual gap breaks across pauses or outages, alongside live per-core `/proc/stat`
    utilization and pure `SoftIRQ` bars.
- **Hardware offload controls**:
  - Bound flows and bind rate across all PPE engines; GDM-to-PPE mapping.
  - WED version, attachment state, TX/RX vs TX-only capability, and WO firmware build
    time (the WO firmware itself carries no separate version number).
  - **Hardware flow offload** switch (`firewall.@defaults[0].flow_offloading_hw`): `getStatus`
    reports both saved UCI configuration (`software`/`hardware`, or `null` if unreadable)
    and live `fw4` `nft` flowtable state (`live_software`/`live_hardware`, or `null` when
    `nft`/`table inet fw4` is unavailable). On live routers (`MTKW_ROOT` empty), toggling
    always commits through OpenWrt's `rpcd`/`uci` channel via a short-lived private session
    (`timeout: 120`, minimal `firewall` `read`/`write` grant, requiring no `uci` grant in
    the plugin's user `acl.d`) using transactional `uci apply` (`rollback: true`,
    `timeout: 60`) → on-disk and live `fw4`/`nft` verification → `uci confirm`, or
    automatic/explicit `uci rollback` on failure. Holding `apply_sid` across the
    transaction prevents concurrent LuCI commits from interleaving before rollback
    completes and honors any active external `apply_sid` confirmation window; live routers
    never silently fall back to direct file writes when `rpcd` is unavailable or
    `apply_sid` is locked (file-level locked CAS `uci_pkg_apply` is used only under
    `$MTKW_ROOT` offline test roots when `MTKW_TEST_RPCD=1` is unset). Reload ownership stays single-shot: when `procd`
    registers a `firewall` `config.change` trigger and `fw4` is present, `rpcd`'s trigger
    drives the reload while the backend verifies `/var/run/fw4.state`, `/var/run/fw4.lock`,
    and `nft -t list table inet fw4` (running a single `/etc/init.d/firewall reload`
    otherwise). Note upstream OpenWrt boundaries: `fw4 reload` reads `/tmp/.uci/firewall`
    during reload, so uncommitted firewall rules already staged in shared `/tmp/.uci` may
    take effect early in `fw4` while remaining uncommitted on disk; direct SSH
    `uci commit firewall` still carries upstream `openwrt/uci/file.c`'s
    unlock-before-`rename()` race window, matching native LuCI; and while `rpcd`'s checked
    `apply` transaction is awaiting confirmation, if another administrator runs
    `uci commit firewall` directly via SSH and the transaction subsequently rolls back,
    native `rpcd` restores its full `/etc/config/firewall` snapshot and may overwrite that
    intervening SSH commit (concurrent LuCI sessions are unaffected).
  - **Wi-Fi acceleration** switch (`wed_enable`): writes `options <driver> wed_enable=Y`
    to `/etc/modules.conf` and removes conflicting WED parameters for that driver from
    `/etc/modules-boot.d/` and `/etc/modules.d/`, preserving unrelated options, comments,
    file permissions, and symlinks. Parameter values with quotes spanning lines or files
    are read accurately, while saving is rejected cleanly before modifying files; multi-file
    updates are journaled under `/var/run/mtk-wed` so an interrupted save (including
    `SIGKILL` on `rpcd` exec timeout) is automatically rolled back on the next `getStatus`
    or `setWedEnable` call, and if a rollback fails, an inline recovery alert displays the
    copyable recovery directory path. As with CPU policy journaling, `/var/run/mtk-wed`
    lives on `tmpfs`, so journaling recovers from process signals/`SIGKILL` rather than
    whole-router power loss mid-write.
    An uncollapsible top-level **Reboot Banner** with one-click **Revert** appears whenever
    configured and active WED states differ.
- **Wi-Fi & MLO**:
  - Per-band interfaces, unique stations, retry rate, paired airtime efficiency, PHY and
    expected rates, and signal (`signal avg:` with `signal:` fallback). Hidden when no
    wireless PHY is present; shows neutral status when no AP is active.
  - MLO links are attributed by link frequency without double-counting clients; incomplete
    samples are flagged and hold the last complete rate baseline.
- **PPE flow table**:
  - Shown in the dedicated **PPE Flows** tab by default (or at the bottom of the page in
    **All-in-One** mode).
  - Backend-filtered (state, type, PPE) and backend-paged (50 entries/page) from
    `/sys/kernel/debug/ppeN` via a locked shared snapshot, refreshing every 10 seconds by
    default (configurable 5–60s) with **Freeze** support.

## Building

This is an ordinary LuCI feed, and the package is architecture-independent. Add the feed
to an OpenWrt SDK or source tree:

```text
src-git mtkwed https://github.com/z21100644/luci-app-mtk-wed.git
```

```sh
./scripts/feeds update mtkwed
./scripts/feeds install luci-app-mtk-wed
make package/luci-app-mtk-wed/compile
```

## Testing & Hardware Verification

### Automated Regression Suites

Run the self-contained regression suites from the repository root (zero external `npm` or
Python packages required):

```sh
sh tests/test_backend.sh
node --test tests/test_frontend.mjs
python3 tests/test_packaging.py
```

- `tests/test_backend.sh`: POSIX shell backend suite (compatible with `/bin/sh`, `dash`,
  and BusyBox `ash`) running inside isolated `MTKW_ROOT` temporary roots. Covers
  `getStatus` / `getPpeEntries` / `getWifiStats`, WED and CPU `SIGKILL` crash-recovery
  journals, and `setFlowOffload` transactions; setting `MTKW_TEST_RPCD=1` under `MTKW_ROOT`
  exercises the live `rpcd`/`uci` transaction path (`apply` → verify → `confirm` /
  `rollback`) against mock `ubus`, `nft`, and `fw4`.
- `tests/test_frontend.mjs`: Zero-dependency Node.js (`node:test`) frontend suite covering
  PPE stale telemetry propagation, real-timestamp CPU chart plotting and gap breaks,
  bijective WED↔Wi-Fi band mapping across single- and multi-WED topologies, RPC reply
  validation, read-only ACL gating, view-aware sampling cadence, region reuse and focus
  continuity across polls, folded-card laziness, and tab-rail keyboard navigation.
- `tests/test_packaging.py`: Static packaging, `jsmin` / strict-CSP, PO/POT bijection
  (`c-format` flags and `po2lmo` `sfh_hash` collision checks), file permissions, and
  release archive verification.

### Hardware Verification Matrix

Automated CI and isolated test suites validate simulated SoC topologies and `rpcd`/`fw4`
interfaces; physical router acceptance is tracked separately below so on-device runs can
record exact firmware and package versions:

| SoC | Device | OpenWrt / Kernel | fw4 / rpcd | Status |
| --- | --- | --- | --- | --- |
| MT7981 | — | — | — | Pending on-device verification |
| MT7986 | — | — | — | Pending on-device verification |
| MT7987 | — | — | — | Pending on-device verification |
| MT7988 | LTC VELO 7 MAX (target acceptance unit) | — | — | Pending on-device verification |
