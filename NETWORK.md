# Network Infrastructure Map

**Last Updated:** 2026-09-01  
**Network:** 172.16.1.0/24  
**VLAN:** Default (single VLAN currently)

**See also:** [DEVICE-INVENTORY.md](DEVICE-INVENTORY.md) for complete device tables and naming plan
**See also:** [TAILSCALE.md](TAILSCALE.md) for remote access — tailnet topology, the two subnet
routers and their failover, exit nodes, `tsbridge` service publishing, and the recovery runbook

## Core Infrastructure

### Network Gateway
- **Device:** UniFi Cloud Gateway Max (UCG Max)
- **IP:** 172.16.1.1
- **Role:** Router, DHCP Server, Firewall
- **Version:** UniFi OS 5.1.15, Network 10.4.57
- **Access:** SSH enabled, Web UI
- **Credentials:** `UNIFI_USG_SSH_USER` / `UNIFI_USG_SSH_PASS` in `~/.claude/secrets/ha-deercrest.env` — **never in this repo** (public)
- **WAN:** Westnet Broadband (88.81.97.90)
- **DHCP Range:** 83/249 leases active, 162 available
- **Port Forwarding:**
  - Traefik-Ingress: TCP/UDP 443 → 172.16.1.159:443
  - Rustdesk: TCP/UDP 21115-21119 → 172.16.1.159:21115-21119

### WiFi Networks
- **Deer Crest** (Main): WPA2, 2.4GHz + 5GHz, 49 clients
- **Deer Crest Guests**: Open, Main Building (5 APs)

### Remote Access (Tailscale)
Full design and runbook: **[TAILSCALE.md](TAILSCALE.md)**

- **Tailnet:** `pirate-clownfish.ts.net` — MagicDNS on
- **Subnet routers for `172.16.1.0/24`** (two, since 2026-08-25):
  - UCG Max `172.16.1.1` / `100.78.147.125` — **primary**, also an exit node
  - Home Assistant NUC `172.16.1.31` / `100.73.196.51` — **standby**, also an exit node
- **Failover:** automatic, ~30s measured. **Sticky — it does not fail back on its own.**
- **Gotcha:** whichever router is *standby* has its own LAN IP unreachable from the tailnet.
  Use its tailnet address instead. Expected behaviour, self-heals on promotion — see TAILSCALE.md §5.
- **Service publishing:** `tsbridge` on LXC 100 gives nine services their own tailnet nodes
  (`chat`, `code`, `photos`, `search`, `ollama`, …) via compose labels.
- **Why two routers:** on 2026-08-25 a firmware update wiped the gateway's Tailscale and the
  entire LAN route disappeared from the tailnet for 18h — including the route needed to reach
  the gateway and fix it.

## Compute Infrastructure

### Proxmox Cluster
**Host: atlantis** (Minisforum NS5Pro)
- **IP:** 172.16.1.158
- **Hardware:** Minisforum NS5Pro
- **OS:** Proxmox VE 9.1.6
- **SSH:** root@172.16.1.158
- **Containers:**
  - **LXC 100 "selfhost"** (172.16.1.159)
    - Role: Main Docker host for selfhosted services
    - Containers: 78+ Docker containers
    - Stacks: Traefik, Authelia, *arr stack, media, automation
    - Storage: /mnt/fast/stacks, /mnt/fast/appdata
    - Service Account: apps:apps (568:568)
    - GPU: AMD iGPU passthrough (video:44, render:110)
    
  - **VM 103 "wintools"** (172.16.1.188, DHCP — UniFi reservation recommended, not yet made)
    - Role: Windows 11 Pro tools VM — VictronConnect 6.43.1 and VEConfigure installed;
      C-Bus Toolkit and ElkRP2 PENDING-OPERATOR (installers are login/bot-gated)
    - **Powered off by default** (`onboot: 0`, 4 GiB RAM); started only for a session
    - Built 2026-11-19 (quick 261111-woo); see § Windows tools VM (VM 103) below and DEPLOYMENT.md § VM 103

  - **LXC 101 "cerebro"** - REMOVED 2026-06-11
    - Decommissioned - AI/memory workload moved to Oracle vault
    - Memories backed up to agent-os/Archives/Projects/Oracle-Agent-Platform/cerebro-notes/cerebro-memories-20260611/

### Home Automation
**Host: Home Assistant** (Intel NUC)
- **IP:** 172.16.1.31 / tailnet `100.73.196.51`
- **Hostname:** a0d7b954-ssh
- **OS:** Home Assistant OS (Linux 6.12.85-haos)
- **SSH:** sysadmin@172.16.1.31 (`sudo` is `NOPASSWD: ALL`; the SSH add-on runs with Protection
  mode off and carries `CAP_SYS_ADMIN` — it is **not** privilege-limited, an earlier reading said
  otherwise and was wrong)
- **Role:** Home automation hub; also the **standby subnet router** for `172.16.1.0/24` and an
  **exit node** (see TAILSCALE.md)
- **Music Assistant** runs here as an HA add-on on **`:8095`** (8097 stream server, 1780 Snapcast;
  443 closed, remote access is WebRTC via HA Cloud)
- **Network storage mount** (since 2026-09-01): a **Supervisor NFS mount named `music`**,
  read-only, usage *Media*, from `172.16.1.158:/mnt/tank/media/Music`, surfaced at
  **`/media/music`** and propagated `rslave` into the Music Assistant add-on container. Configured
  via Settings → System → Storage, or `ha mounts add|info|remove`. See
  `stacks/selfhosted/arrs/beets.md` § "Phase 2" for the full operational record
- **Notes:** Docker not accessible via sysadmin account (runs HA Supervisor).
  **`showmount` and `findmnt` do not exist on this host** — use `/proc/self/mountinfo` for mount
  facts and `exportfs -v` on atlantis for export facts. `sha256sum` and `nc` are present

### Raspberry Pi Hosts

**zgate** (Z-Wave/Zigbee Gateway)
- **IP:** 172.16.1.135 (Fixed)
- **Hostname:** zwave2mqtt
- **Hardware:** Raspberry Pi
- **SSH:** pi@172.16.1.135
- **Role:** Z-Wave and Zigbee gateway
- **Expected Containers:** 2 (zwave2mqtt, zigbee2mqtt)
- **Integration:** WebSocket and/or MQTT to Home Assistant

**cgate** (C-Bus Gateway)
- **IP:** 172.16.1.128 (Dynamic) / 172.16.1.250 (Fixed alias)
- **Hostname:** iot-gate-cbus
- **Hardware:** Raspberry Pi
- **SSH:** pi@172.16.1.128
- **Role:** C-Bus lighting control gateway
- **Expected Containers:** 3
- **Status:** Recently configured/worked on

## Key Network Devices

### Access Points (UniFi)
Multiple APs broadcasting "Deer Crest" SSID across building locations:
- UAP-Kitchen (28 clients)
- UAP-Laundry (15 clients)
- UAP-Bed2 (9 clients)
- UAP-BBQ (3 clients)
- UAP-Cinema (2 clients)

### IoT Devices by Category

**ESPHome Devices** (should be managed via Home Assistant ESPHome integration):
- Multiple ESP32/ESP8266 devices with naming pattern: `esyminiV2-RHID1`, `espressif`, etc.
- Located in various rooms (Kitchen, Laundry, Cinema, Bed2, BBQ)

**Sonos Audio**
- amp-kitchen (SonosZP) - 172.16.1.143
- amp-outside (SonosZP) - 172.16.1.141
- Multiple Sonos speakers distributed across locations

**Cameras (Hikvision + USW)**
- Multiple IP cameras on 172.16.1.222-234 range
- USW-Cameras, USW-Cinema, USW-Closet, USW-Office, USW-Attic

**Smart Home Devices**
- Philips Hue bridge: 172.16.1.28
- Reolink cameras
- LG washer: 172.16.1.183
- Multiple Amazon Echo/Assist devices
- Apple devices (iPhones, iPads, MacBooks, Apple TV, HomePods)
- Google Chromecast devices (stream-*)

**Network Equipment**
- Multiple UniFi switches and access points
- Texas Instruments devices (FPP-K64D)
- Raspberry Pi devices (Raspbian Pi Foundation)
- SiliconDust HDHomeRun (HDHR-12513C2F) - 172.16.1.161

## Device Naming Standards

From the UniFi data, current naming patterns include:
- **Cameras:** `cam-{location}` (cam-backyard, cam-backdoor, cam-frontgate, etc.)
- **Streaming:** `stream-{location}` (stream-basement, stream-cinema, stream-laundry, stream-living)
- **Rooms/Locations:** kitchen, laundry, cinema, bed2, bbq, office, basement, living, sitting
- **IoT Gateways:** `iot-gate-{protocol}` (iot-gate-cbus)
- **ESPHome:** Various (needs standardization)
- **Sonos:** `amp-{location}`, speaker names
- **Assists:** `assist-{location}` (Amazon devices)

## Network Hygiene Issues (To Address)

1. **IP Address Management:**
   - Mix of fixed and dynamic IPs (37 fixed, 48 dynamic)
   - Some devices have multiple IPs (iot-gate-cbus: 128 + 250)
   - 19 offline devices cluttering the table

2. **Naming Inconsistency:**
   - ESPHome devices using auto-generated names
   - Some devices unnamed or showing MAC addresses
   - Inconsistent location naming (Kitchen vs kitchen)

3. **Single VLAN:**
   - Everything on 172.16.1.0/24
   - No segmentation between IoT, infrastructure, user devices, cameras

4. **Device Organization:**
   - Auto-discovered hardware showing incorrect vendor info
   - ESPHome devices should be managed via Home Assistant
   - Offline devices need cleanup

## Suggested VLAN Segmentation (Future)

1. **Management VLAN (10):** 172.16.10.0/24
   - UniFi gateway, switches, APs
   - Proxmox host
   
2. **Server VLAN (20):** 172.16.20.0/24
   - LXC containers (selfhost, cerebro)
   - Home Assistant
   - Pi gateways (zgate, cgate)
   
3. **IoT VLAN (30):** 172.16.30.0/24
   - ESPHome devices
   - Sonos speakers
   - Smart home devices (Hue, switches, sensors)
   
4. **Camera VLAN (40):** 172.16.40.0/24
   - All IP cameras
   - NVR systems
   
5. **User VLAN (50):** 172.16.50.0/24
   - Phones, tablets, laptops
   - Apple devices
   - Guest WiFi isolated

## Quick Reference

### SSH Access Summary
| Host | IP | User | Purpose |
|------|-------|------|---------|
| atlantis (Proxmox) | 172.16.1.158 | root | Virtualization host |
| selfhost | 172.16.1.159 | root | Docker services |
| cerebro | 172.16.1.160 | root | AI workloads |
| Home Assistant | 172.16.1.31 | sysadmin | Home automation |
| zgate | 172.16.1.135 | pi | Z-Wave/Zigbee |
| cgate | 172.16.1.128 | pi | C-Bus gateway |
| UCG Max | 172.16.1.1 | - | Network gateway |
| wintools (VM 103) | 172.16.1.188 | tools | Windows tools VM — key auth only (`administrators_authorized_keys`); reachable only while running |

### Windows tools VM (VM 103) — operating it

Windows 11 Pro (build 28000), hostname `WINTOOLS`, IP 172.16.1.188 by DHCP. Admin account `tools`;
password in `~/.claude/secrets/winvm.env` (`WINVM_ADMIN_PASSWORD`). Lifecycle, rebuild, failure exit
and rollback: DEPLOYMENT.md § VM 103.

- **Start and stop from Termix.** Add an SSH host for `root@172.16.1.158` in Termix and run
  `qm start 103` / `qm shutdown 103`. Check `grep MemAvailable /proc/meminfo` first (the guest needs
  4 GiB) and confirm `qm status 103` reads `status: stopped` when done. **The Termix SSH and RDP hosts
  are not yet configured (PENDING-OPERATOR).**
- **RDP host in Termix:** host 172.16.1.188, port 3389, user `tools` (or `WINTOOLS\tools`), security
  NLA, ignore the self-signed certificate. NLA is enforced (`UserAuthentication=1`). Whether Termix
  exposes the security-mode and ignore-certificate fields is unverified. 3389 was measured open from
  LXC 100 and from the workstation on 2026-11-19.
- **ELK M1 (ElkRP2):** the M1XEP accepts **one** TCP session. Disable Home Assistant's `elkm1`
  integration for the ElkRP2 session, then re-enable it. Connect on the secure port 2601 ("Connect
  Non-Secure" unticked). M1XEP firmware must be ≥ 2.0.42 for Windows 11's TLS (operator check);
  2101 non-secure is the fallback. ElkRP2 wants .NET 2.0+, and on this build (26H1, 28000) .NET 3.5
  is **not** an optional feature (`dism` reports `NetFx3` unknown), so install Microsoft's standalone
  .NET Framework 3.5 package if ElkRP2 asks for it.
- **Victron — Remote VEConfigure via VRM** (there is no USB and no Bluetooth to this VM):
  1. On the GX: Settings → VRM Online Portal → VRM Portal = **Full**.
  2. VRM → Device list → **Remote VEConfigure** → download the `.rvsc` file.
  3. Edit it in VEConfigure, then close with **Close** — not Save As (that writes an un-uploadable `.vsc`).
  4. Upload the same `.rvsc`.
  VictronConnect reaches GX-attached devices through VictronConnect-Remote over VRM (needs Full
  access and a VRM login).
- **C-Bus:** Toolkit works through a CNI/Wiser on the LAN. A USB PC interface conflicts with the
  no-USB decision for this VM — which interface the site uses is an open question (the `cgate` Pi
  at 172.16.1.128 is the existing C-Gate host).

### Host-level services on LXC 100 (NOT Docker, NOT in `stacks/`)

These run as **systemd services directly on the selfhost LXC**, so they do not appear in any
compose file and `docker ps` will not show them. They still consume host ports — check here before
assigning a new host port, or a container will fail to start.

**Pulse** — Proxmox/Docker monitoring (`/opt/pulse`, v6.2.1, installed 2026-03-10)

| Unit | Listens | Purpose |
|------|---------|---------|
| `pulse.service` | `*:7655` | Pulse server / web UI |
| `pulse.service` | `127.0.0.1:9091` | internal |
| `pulse-agent.service` | **`127.0.0.1:9191`** | agent health/metrics (`-health-addr`, empty disables) |

The agent reports to `http://172.16.1.159:7655` with `--enable-host --enable-docker
--enable-commands`, which is what provides host and container metrics. It self-updates via
`pulse-auto-update.sh` + `pulse-update.timer`, so its version moves independently of this repo.

⚠️ **`pulse-agent` owning 9191 silently blocked dispatcharr for ~6 weeks** (2026-06-30 →
2026-08-11): the container sat in `created` state, never started, failing with `address already in
use`. dispatcharr now publishes on host port **9192**. Do not reassign 9191.

> Note: `docker ps` alone hides this class of failure — a container stuck in `created` is not
> `running`, but is also not `exited`, `dead` or `restarting`. Use
> `docker ps -a --format '{{.State}}' | sort | uniq -c` for a true census.

### Host-level services on atlantis (Proxmox host, NOT Docker, NOT in `stacks/`)

**NFS server** — serves two exports to the Home Assistant NUC, and to no other host. Managed by
Terraform, which is the source of truth for both; neither `/etc/exports.d/` file may be hand-edited
and `exportfs` may not be hand-run (that drifts the host from `infra/`, which this repo forbids).

| Export | Terraform | Drop-in | Mode |
|---|---|---|---|
| `/mnt/tank/media/Music` | [`infra/nfs-music-export.tf`](infra/nfs-music-export.tf) | `music.exports` | **`ro`** |
| `/mnt/tank/backups/homeassistant` | [`infra/nfs-ha-backup-export.tf`](infra/nfs-ha-backup-export.tf) | `ha-backup.exports` | **`rw`** |

`nfs-music-export.tf` owns the shared machinery: the guarded `nfs-kernel-server` install (so a
re-apply is a no-op) and the `After=zfs-mount.service` ordering drop-in, which is a property of the
unit rather than of any one export.

| Unit | Listens | Purpose |
|------|---------|---------|
| `nfs-server.service` | **`172.16.1.158:2049`** | Both NFSv4 exports below, to **`172.16.1.31` only** |
| `rpcbind` | `:111` | Pre-existing from `nfs-common`; **not** part of either change |

The export lines, both `all_squash` to the estate service account:

```
/mnt/tank/media/Music 172.16.1.31(sync,wdelay,hide,no_subtree_check,mountpoint,anonuid=568,anongid=568,sec=sys,ro,secure,root_squash,all_squash)
/mnt/tank/backups/homeassistant 172.16.1.31(sync,wdelay,hide,no_subtree_check,mountpoint,anonuid=568,anongid=568,sec=sys,rw,secure,root_squash,all_squash)
```

⚠️ **`no_root_squash` is forbidden on both, and each apply asserts it absent** from the drop-in it
owns. `all_squash` makes it moot: every client uid including 0 lands as `568:568`, so HA's
Supervisor writing as root inside its own container still writes to disk unprivileged. Scope the
assertion to the Terraform-managed drop-ins — **never** to `/proc/fs/nfsd/exports`, which shows four
`no_root_squash` hits once a client mounts. Those are auto-generated `v4root` pseudo-root traversal
entries, not a regression.

⚠️ **This runs on atlantis, not on LXC 100 — and it cannot move there.** LXC 100 is unprivileged
and `nfsd` is privileged-only. Anyone looking for the music share on `.159` will not find it, and
`docker ps` cannot see it from either host.

⚠️ **`ro` is forced on the music export, not a preference.** The library tree is `0777` and ZFS
`acltype=nfsv4` ACLs are not exported by knfsd, so mode bits are the only lever an NFS client sees.
A writable export would hand every client full write access to the library. Read-only is enforced at
the **export** layer: a hand-rolled `mount -o rw` from the NUC succeeds and every write is still
refused `EROFS`.

⚠️ **`rw` on the backup export is safe for a reason that does not generalise to the media
datasets.** That `ro` argument is a property of *those datasets*, not of the pool. Measured with
`zfs get -s source`: `tank` itself is `acltype=posix` / `aclmode=discard` (**local**), while
`tank/media/*`, `tank/downloads` and `tank/timemachine` each set `acltype=nfsv4` **locally**
— a TrueNAS-era inheritance. So a *new* child of `tank` has genuinely enforceable mode bits, and
`tank/backups/homeassistant` sits behind a real `0770` rather than the media tree's decorative
`0777`. `nfs-ha-backup-export.tf` sets `acltype=posix` explicitly rather than relying on that
inheritance, and asserts both the observed `acltype` and the observed `stat` mode on every apply —
so a later `zfs set acltype=nfsv4 tank` cannot silently turn a writable export world-writable.
**Do not copy this export's `rw` to anything under `/mnt/tank/media`.**

**The Home Assistant backup dataset** (`tank/backups/homeassistant`, RES-04):

| Property | Value | Why |
|---|---|---|
| Ownership / mode | `568:568`, `0770` | `all_squash` target; `0770` because unencrypted HA backups contain `.storage` secrets |
| Parent `/mnt/tank/backups` | `0755 root:root`, **not exported** | Only has to be traversable — an NFSv4 client walks the pseudo-root down to the export, and every ancestor is permission-checked against the squashed credential |
| `refquota` | `50G` | A bound so a mis-set retention policy cannot eat a pool shared with 35 T of media. ~440 MB per backup ≈ 113 retained. Matches `tank/timemachine`'s `refquota=2T` precedent. Raise it in `var.ha_backup_refquota`, not on the host |
| `recordsize` | `1M` | Large sequential tarballs |
| `crossmnt` | **absent** | The *leaf* is exported, never the parent — so a future sibling backup dataset under `tank/backups` is not silently exported too |
| `async` | **absent** | A backup target must not acknowledge writes the server has not committed |

HA-side: the Supervisor mount is `usage: backup`, which lands at
`/mnt/data/supervisor/mounts/<name>`. Supervisor hardcodes its NFS options to
`softerr,timeo=100,retrans=2` (plus `port=` if given) — `ha mounts add` cannot pass others, and
there is no `vers=`, so the kernel negotiates: **the live music mount reports `vers=4.2`**. Note
`--read-only` is rejected by the CLI for backup mounts, so a writable export is Supervisor's
requirement, not a convenience. `softerr` means a LAN stall during a write returns an error rather
than hanging — a transient blip surfaces as a *failed* backup, not a retried one, so a restore drill
should confirm the newest backup is complete rather than merely present.

```bash
# On the NUC. --path (not --share) is the NFS flag; --share is CIFS-only.
ha mounts add hass-backup --type nfs --usage backup \
  --server 172.16.1.158 --path /mnt/tank/backups/homeassistant
```

⚠️ **Do not remove the `mountpoint` option.** It makes `rpc.mountd` refuse to serve the export when
the ZFS dataset is not mounted — the guard against a boot race exporting an empty directory and
making the library look deleted. It is measured to work, and **`exportfs -v` cannot show you that**:
the export stays listed while the dataset is unmounted, so the export *table* is non-discriminating
while the served mount is genuinely refused. The only valid check is a real client mount attempt.

⚠️ **The tailnet address is deliberately not in the export line.** The NUC reaches atlantis over
the LAN (`ip route get 172.16.1.158` → `src 172.16.1.31`); NFS never crosses the tailnet here.
Accepted residual risk, recorded as a choice in `.planning/PROJECT.md`: under `sec=sys`, anything
that can present as `172.16.1.31` can read the library. 2049 is not port-forwarded.

Standing check: `bash scripts/check-music-consumers.sh` on LXC 100, which also runs on every
`scripts/quick-health-check.sh` from the workstation.

### Records that deliberately do NOT exist in Cloudflare

| Name | Where it lives instead | Why |
|---|---|---|
| `cortex.deercrest.info` | **UniFi (internal DNS)** — the record must be the **FQDN**, not the bare host | The neocortex memory API (`stacks/selfhosted/neocortex-memory`). Internal-only: LAN and tailnet clients reach it, nothing outside does. A public record — even a grey one pointing at `172.16.1.159` — publishes the name and the internal address for no benefit, so there is nothing in Cloudflare at all. **Damian's call, 2026-09-22**, correcting a grey A record that had been added here first (and which was briefly `88.81.97.90`, i.e. public, before that). **Certificates are unaffected:** Traefik uses the `dns-cloudflare` resolver, which is a DNS-01 challenge over a temporary `_acme-challenge` TXT record — it never needs an A record to exist. **Gotcha, cost an hour on 2026-09-22:** the UniFi DNS UI accepts a bare hostname. Entered as `cortex`, it answers `dig @172.16.1.1 cortex` and **not** `cortex.deercrest.info` — so Traefik's `Host(cortex.deercrest.info)` router is never reached and clients get `Could not resolve host`. Every other record in that list is an FQDN (`photos.deercrest.info` etc.); match them. |

### Cloudflare DNS records that are not the default

Most `*.deercrest.info` hosts need no record of their own. Records created explicitly, so a zone
rebuild can recreate them:

| Record | Type → target | Proxy | Why | Created |
|---|---|---|---|---|
| `livesync.deercrest.info` | CNAME → `deercrest.info` | proxied (orange, same as `keeper`) | CouchDB for Obsidian LiveSync (`stacks/selfhosted/couchdb`, neocortex v2 TODO-214). If continuous replication misbehaves through the proxy, switch this one record to DNS-only | 2026-09-17, via the Cloudflare API with Traefik's zone DNS token |
| `pocket.deercrest.info` | CNAME → `deercrest.info` | proxied | Karakeep (`stacks/selfhosted/karakeep`, own login, no Authelia, public sign-up disabled once the admin exists). Renamed from `karakeep.` on 2026-09-17 (no users yet, so nothing to keep). That record was missing, which is why the running stack was unreachable (neocortex v2 TODO-218) | 2026-09-17 |
| `pulse.deercrest.info` | CNAME → `deercrest.info` | proxied | Rybbit web analytics (`stacks/selfhosted/analytics`); neutral name because `analytics.`/`rybbit.` are on ad-block lists; tracking paths public, rest behind Authelia | 2026-11-22, via the Cloudflare API with Traefik's zone DNS token |
| `tv.deercrest.info` | — | **DNS-only** (grey) | see "TV / tuner chain" below | — |
| `stream.deercrest.info` | — | **DNS-only** (grey) | Silo for the family apps, no Authelia; controls recorded in `stacks/selfhosted/silo/compose.yaml` | — |

### Services by Host
- **selfhost (159):** Traefik, Authelia, Sonarr, Radarr, Lidarr, Prowlarr, qBittorrent, Grafana, Dawarich, Open WebUI, Ollama, Immich, FreshRSS, and 60+ others — plus host-level Pulse (above)
- **atlantis (158):** Proxmox VE — plus host-level `nfs-server` on **2049** serving the music library `ro` and the Home Assistant backup dataset `rw` to the NUC (above)
- **cerebro (160):** Qdrant, Redis, SearXNG
- **Home Assistant (31):** Home Assistant Core + addons — including **Music Assistant** (`:8095`), which reads the music library through the Supervisor NFS mount at `/media/music`. Also the only client of the `rw` backup export on atlantis (RES-04)
- **zgate (135):** Z-Wave2MQTT, Zigbee2MQTT
- **cgate (128):** C-Bus integration (3 containers)

### Port Forwards
- **443** → 172.16.1.159:443 (Traefik ingress)
- **21115-21119** → 172.16.1.159:21115-21119 (Rustdesk)

### Notable host ports on 172.16.1.159 (LXC 100)
| Port | Owner | Notes |
|------|-------|-------|
| 7655 | `pulse.service` | Pulse web UI (host service, not Docker) |
| 9091 | `pulse.service` | internal, localhost only |
| **9191** | **`pulse-agent.service`** | **reserved — do not reassign** (see above) |
| 9192 | dispatcharr (Docker) | → container 9191. Localhost only in practice (macvlan asymmetric routing) — **not** the Jellyfin endpoint; use `172.16.1.75:9191` |
| 8084 | sabnzbd (Docker) | |
| 18080 | podsync (Docker) | |

> **Jellyfin publishes NO host port on `172.16.1.159` — and that does not mean it is unexposed.**
> Jellyfin sits on `iot_macvlan` with its own first-class LAN address, **`172.16.1.76:8096`**, which
> is reachable from all of `172.16.1.0/24` and, via the two subnet routers, from the tailnet. The
> `ports:` mapping in its compose file is **inert under macvlan**.
>
> Measured 2026-09-03 from three vantage points: `curl http://172.16.1.76:8096/health` returns
> **200** from the macOS workstation **and** from atlantis, and **fails (exit 7) from LXC 100
> itself** — macvlan host isolation means the Docker host cannot reach its own macvlan container.
> That last point is why `scripts/check-jellyfin-transcode.sh` resolves the address via
> `docker inspect` rather than hard-coding one.
>
> Separately measured and **not** true: `ss -tlnp` on LXC 100 shows nothing listening on
> `8096`/`8920`, and `curl 172.16.1.159:8096` fails even from the LXC's own loopback. There is no
> `docker-proxy` host-interface bind.
>
> ⚠️ **Security relevance.** An earlier version of this estate's scripts and of `PROJECT.md` claimed
> Jellyfin "publishes NO host port … reachable only from a host that can route to its `t3_proxy`
> address", and used that as the last compensating control for an **administrator-equivalent
> Jellyfin API key**. The claim was false, so the control was worth nothing. Corrected 2026-09-03
> across `check-jellyfin-transcode.sh`, `quick-health-check.sh`, `check-music-consumers.sh` and
> `.planning/PROJECT.md`. If you see that sentence anywhere again, it is a regression.

### TV / tuner chain
HDHomeRun (**172.16.1.161**) + IPTV streams → **dispatcharr** → two independent consumers:

| Consumer | Path | Protocol |
|---|---|---|
| Jellyfin (Deer Crest) | `172.16.1.75:9191/hdhr` + `/output/epg` | HDHR tuner + XMLTV |
| TiviMate (Fosse Road TV) | `172.16.1.75:9191` over **Tailscale** | Xtream Codes (`fosse-tv`) |

**Server DVR (2026-09-06):** Dispatcharr also records to the local
`tank/media/Recordings` dataset (250 GB, LXC `mp31`). Jellyfin reads the same files
through `/recordings` as its **TV Recordings** library. Scheduling uses the existing
Dispatcharr web interface; playback uses existing Jellyfin access. This adds no
network listener, hostname or firewall rule. TiviMate remains the live-TV client;
its recording controls do not schedule Dispatcharr, and live pause/rewind is not
provided by this setup. See [MEDIA.md](MEDIA.md#5-live-tv-chain) for the DVR LLD.

Jellyfin is for the media library; **TiviMate is the live-TV client**. Jellyfin's Live TV path
adds ~7.7s to every channel change (3s ffprobe + 3s HLS segment build + ~1s tuner connect) and
that is inherent to how it does Live TV — not tunable. TiviMate plays the MPEG-TS natively and
switches in roughly the ~1.1s dispatcharr actually needs. Since 2026-08-14 the physical
HDHomeRun is **no longer a direct Jellyfin tuner** — dispatcharr is the single source.

**Use the macvlan address — `http://172.16.1.75:9191`.** Both dispatcharr and Jellyfin sit on
`iot_macvlan` with real LAN IPs (dispatcharr `172.16.1.75`, Jellyfin `172.16.1.76`), and dispatcharr
advertises that address itself:

```json
{"FriendlyName": "Dispatcharr HDHomeRun", "BaseURL": "http://172.16.1.75:9191/hdhr",
 "LineupURL": "http://172.16.1.75:9191/hdhr/lineup.json"}
```

Verified from inside the Jellyfin container: `172.16.1.75:9191` → 200, and `/hdhr/discover.json`
returns valid HDHomeRun JSON. `http://dispatcharr:9191` also works (shared `t3_proxy`).

#### Off-LAN clients (Fosse Road)

`tv.deercrest.info` is a **second Traefik router with no authelia**, allow-listing only the XC
paths (`/player_api.php`, `/panel_api.php`, `/get.php`, `/xmltv.php`, `/live/`, `/timeshift/`,
`/streaming/`, `/api/channels/logos/`) plus a 30/min rate limit. Everything else on that host
404s. It is the **one grey-cloud record** in the estate — Cloudflare's proxy breaks long-lived
MPEG-TS — so it publishes the origin IP. It exists only as a fallback; the TV normally reaches
dispatcharr over Tailscale and this route can be retired.

dispatcharr's own `network_access` ACLs are the second layer, and they are effective because
`get_client_ip` trusts `X-Forwarded-For` from private-range proxies (Traefik), so the **real**
client IP is evaluated:

| Key | Value | Why |
|---|---|---|
| `M3U_EPG` | private ranges **+ `100.64.0.0/10`** | `/output/*` has no auth of its own. The Tailscale CGNAT range must be listed explicitly or tailnet clients get 403 |
| `XC_API` / `STREAMS` | `0.0.0.0/0` | needed by the off-LAN TV; auth is the XC credential |
| `UI` | `0.0.0.0/0` | do **not** restrict to LAN — it would lock out remote admin via the Traefik route |

Do **not** use:
- `dispatcharr.deercrest.info` — the Traefik route carries `chain-authelia@file` and would bounce a
  tuner client to a login page.
- `172.16.1.159:9192` (the host publish) — it answers on `127.0.0.1` from inside the LXC but **fails
  from other hosts**. dispatcharr's default route goes out its macvlan interface, so replies to the
  docker-proxy path are asymmetric and get dropped. The publish exists only as a legacy of the
  original config; the macvlan address is the real endpoint.

#### RESOLVED: the 2026-08-14 Fosse Road freezes were `stream_limit`, not the aerial

Symptom was 6–10s picture freezes every ~15–40 min on the remote TV, on **both** aerial and IPTV
channels. Root cause was a **conflation of two different limits**:

| Setting | Governs |
|---|---|
| `M3UAccount.max_streams` | concurrent **upstream provider** connections |
| `User.stream_limit` | concurrent **dispatcharr clients** for that user |

`stream_limit: 1` had been set on the `fosse-tv` XC user to "mirror" account 7's `max_streams: 1`.
TiviMate renews its connection every ~15–40 min, and for a fraction of a second the old and new
clients coexist — tripping 1/1 and making dispatcharr force-terminate the **live** client:

```
WARNING proxy [stream limits] User fosse-tv (ID: 2) has reached stream limit (1/1 streams)
INFO    proxy [stream limits] Terminating client ... (connected_at=...)
```

**14 terminations in one evening.** Fixed by raising `stream_limit` to **2**, which permits the
reconnect overlap. This does *not* consume a second provider slot — clients on the same channel
share one upstream connection. Result: 14 → **0**, and a 40+ minute unbroken session, well past the
previous failure interval.

> **`channel_shutdown_delay` must stay `0` here.** It was briefly raised to 5 to stop the resulting
> cold-start race — but that race was *triggered* by the `stream_limit` terminations, not by the
> delay. With the real cause fixed, a non-zero delay prevents nothing and actively breaks channel
> changes: it holds the old channel's upstream open, so switching between two IPTV channels hits
> `max_streams: 1` and returns HTTP 503 (observed BBC One → ITV1, 5.5s to recover). `0` is correct
> for this estate **because** the provider allows only one stream.

##### Residual IPTV channel-switch latency is the SUBSCRIPTION, not config — stop tuning

With `stream_limit: 2` and `channel_shutdown_delay: 0` in place, measured switching between two
DigitalIPTV channels:

```
22:50:10 → 22:50:13.594   2.7s   clean
22:54:20 → 22:54:22.796   2.0s   clean
22:53:46 → 22:53:54.994   8.6s   3 attempts, 2x HTTP 503
```

The slow case is **not** a dispatcharr setting. TiviMate holds the old connection open while it
opens the new one, so for a few seconds two distinct IPTV channels are live — which account 7's
`max_streams: 1` forbids. It 503s until the old connection lets go. Sometimes the old one drops
first (2s), sometimes it doesn't (8.6s).

**Do not go re-tuning `channel_shutdown_delay`, buffer sizes or timeouts to chase this** — that loop
was already run once on 2026-08-14 and it made things worse. The only real fix is a provider plan
with `max_streams >= 2`, which would also allow simultaneous viewing at Deer Crest and Fosse Road
(currently impossible on anything IPTV-sourced). Subscription runs to **2026-12-29**.

Aerial channels 1–10 are unaffected — the HDHomeRun has 4 tuners.

**Diagnostic lesson:** the aerial was initially blamed, on a differential of RTÉ One (aerial)
freezing while France 24 and BBC One (IPTV) were clean. That comparison was **confounded** —
`channel_shutdown_delay` was changed between the two sets of observations, so a config difference
was read as a source difference. BBC One later froze too, disproving it. Never compare observations
taken either side of your own change.

#### Latent: aerial signal is unstable (measured 2026-08-14, no symptom attributed)

Separate, unresolved, and **not currently causing anything**. 90 samples of
`http://172.16.1.161/status.json`, 10s apart, tuned to RTÉ One:

```
signal strength :  100%  on ALL 90 samples — pegged, never varies
signal quality  :  degraded on 48/90 (53%), floor 59%, in ~60–90s bursts
symbol quality  :  100%  on ALL 90 samples — ZERO uncorrected errors
```

Symbol quality never broke, so error correction absorbed every dip — consistent with the aerial
having caused none of the freezes above. Strength pegged at 100% while quality collapses is still
abnormal ("strong but dirty"), and the aerial is a small **powered** antenna in the attic, so
amplifier overdrive of the tuner front-end remains the best explanation. HDHomeRun's sweet spot is
~75–85% strength.

**Do not act on this alone.** If it ever becomes symptomatic, the smoking gun is
`SymbolQualityPercent` **< 100** coincident with an on-screen freeze — poll at 1–2s, not 10s.

**Fix requires attic access — LESS gain, not more.** Add a 6–10 dB inline attenuator or bypass the
amplifier; then check connectors for corrosion and look for impulse noise (switch-mode PSUs, LED
lighting) near the run. Do **not** reposition the aerial or add amplification.

> `status.json` returns only `{"Resource": "tunerN"}` when idle — signal fields appear **only while
> a tuner is locked**, so hold a stream open first or the output looks empty.

---

## Maintenance Tasks

### TV chain — open items (revisit ~2026-08-28, needs physical access)
- [ ] **Aerial — LOW priority, do not act without a symptom.** The freezes turned out to be
      `stream_limit`, not the aerial. The measured instability (strength railed at 100%, quality
      dipping to 59%) is latent and caused nothing observable. If a freeze ever survives on an
      aerial channel *only*, capture it at 1–2s polling first — `SymbolQualityPercent` < 100 is the
      smoking gun — and only then consider a 6–10 dB attenuator (less gain, never more).
- [ ] **Retire `tv.deercrest.info`** — built as a fallback before Tailscale worked; now redundant
      since TiviMate reaches dispatcharr over the tailnet. It is the estate's only grey-cloud
      record, so it publishes the origin IP. Delete the A record, drop the `dispatcharr-tv` router
      labels, and return `XC_API`/`STREAMS` to private ranges **plus `100.64.0.0/10`** (omitting the
      Tailscale range would cut off the TV).
- [ ] **Fix `deinterlace_vaapi` on the Radeon 890M** — ffmpeg exits 251 whenever a Jellyfin client
      forces a re-encode of an interlaced-flagged Live TV stream. Native clients direct-play and are
      unaffected, but **DVR recordings will hit it**.

### Immediate Cleanup
- [ ] Remove 19 offline devices from UniFi
- [ ] Standardize ESPHome device naming
- [ ] Convert dynamic IPs to fixed for infrastructure
- [ ] Verify/correct auto-discovered hardware vendors
- [ ] Consolidate duplicate device entries (e.g., iot-gate-cbus)

### Future Network Improvements
- [ ] Implement VLAN segmentation
- [ ] Create firewall rules between VLANs
- [ ] Set up IoT isolation with Home Assistant allowed access
- [ ] Migrate devices to appropriate VLANs
- [ ] Create guest WiFi on isolated VLAN
- [ ] Document camera VLAN and NVR access patterns
