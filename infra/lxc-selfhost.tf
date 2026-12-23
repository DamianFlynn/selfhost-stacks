# lxc-selfhost.tf — Docker LXC: creation, idmap patch, Docker provisioning
#
# Phase ordering (critical — idmap must be in place before first boot):
#
#   1. proxmox_virtual_environment_container.selfhost  [started=false]
#      Declares the container with bind mounts. GPU device_passthrough is NOT
#      set here because of a bpg/proxmox bug where that block is silently
#      ignored on initial create. It is patched in step 2 instead.
#
#   2. null_resource.patch_lxc_config  [depends_on: container]
#      SSH to Proxmox host; patches /etc/pve/lxc/<vmid>.conf with:
#        - lxc.idmap lines (uid/gid passthrough for apps + GPU groups)
#        - lxc.cgroup2.devices.allow for AMD DRI devices (226:0, 226:128)
#        - lxc.mount.entry for card0 and renderD128
#
#   3. null_resource.start_lxc  [depends_on: patch]
#      SSH to Proxmox host; runs pct start and waits for LXC SSH to open.
#
#   4. null_resource.provision_lxc  [depends_on: start_lxc]
#      SSH directly to the LXC; installs Docker CE, creates apps user/groups,
#      writes daemon.json, enables docker, and marks git safe.directory.

# ── Computed idmap ranges ────────────────────────────────────────────────────
#
# The three special GIDs to pass through are: video < render < apps
# (44 < 110 < 568 with the defaults). The locals below compute the
# contiguous range boundaries so the idmap lines adapt if variables change.
#
# UID mapping (only apps uid is special):
#   u 0       100000            apps_uid           (0 … apps_uid-1  → container-mapped)
#   u apps_uid apps_uid         1                  (apps passthrough)
#   u apps_uid+1 100000+apps_uid+1  65536-apps_uid-1  (remainder)
#
# GID mapping (video, render, apps are all special):
#   g 0          100000           video_gid                (0 … video_gid-1)
#   g video_gid  video_gid        1                        (video passthrough)
#   g video_gid+1 100000+v+1      render_gid-video_gid-1   (video+1 … render-1)
#   g render_gid render_gid       1                        (render passthrough)
#   g render_gid+1 100000+r+1     apps_gid-render_gid-1    (render+1 … apps-1)
#   g apps_gid  apps_gid          1                        (apps passthrough)
#   g apps_gid+1 100000+a+1       65536-apps_gid-1         (remainder)

locals {
  # UID ranges
  u_r1_start = 0
  u_r1_host  = 100000
  u_r1_count = var.apps_uid # 568

  u_r2_start = var.apps_uid
  u_r2_host  = var.apps_uid
  u_r2_count = 1

  u_r3_start = var.apps_uid + 1
  u_r3_host  = 100000 + var.apps_uid + 1 # 100569
  u_r3_count = 65536 - var.apps_uid - 1  # 64967

  # GID ranges
  g_r1_start = 0
  g_r1_host  = 100000
  g_r1_count = var.video_gid # 44

  g_r2_start = var.video_gid
  g_r2_host  = var.video_gid
  g_r2_count = 1

  g_r3_start = var.video_gid + 1
  g_r3_host  = 100000 + var.video_gid + 1         # 100045
  g_r3_count = var.render_gid - var.video_gid - 1 # 58

  g_r4_start = var.render_gid
  g_r4_host  = var.render_gid
  g_r4_count = 1

  g_r5_start = var.render_gid + 1
  g_r5_host  = 100000 + var.render_gid + 1       # 100104
  g_r5_count = var.apps_gid - var.render_gid - 1 # 464

  g_r6_start = var.apps_gid
  g_r6_host  = var.apps_gid
  g_r6_count = 1

  g_r7_start = var.apps_gid + 1
  g_r7_host  = 100000 + var.apps_gid + 1 # 100569
  g_r7_count = 65536 - var.apps_gid - 1  # 64967

  conf = "/etc/pve/lxc/${var.lxc_vmid}.conf"

  # GPU device names and cgroup2 minor numbers
  gpu_card         = "card${var.gpu_card_index}"
  gpu_render       = "renderD${var.gpu_render_index}"
  gpu_card_minor   = var.gpu_card_index
  gpu_render_minor = var.gpu_render_index
}

# ── Phase 1: LXC container (started=false) ───────────────────────────────────

resource "proxmox_virtual_environment_container" "selfhost" {
  depends_on = [null_resource.host_setup]

  node_name   = var.proxmox_node
  vm_id       = var.lxc_vmid
  description = "Docker selfhost — all compose stacks"

  # Container starts stopped; null_resource.start_lxc boots it after the
  # config patch (idmap + GPU) has been written to disk.
  started      = false
  unprivileged = true

  features {
    nesting = true # required for Docker-in-LXC on PVE 9.1
    fuse    = true # required for overlay2 storage driver (Linux 6.12+)
  }

  initialization {
    hostname = var.lxc_hostname

    dns {
      servers = [var.nameserver]
    }

    ip_config {
      ipv4 {
        address = "${var.lxc_ip}/24"
        gateway = var.lxc_gateway
      }
    }

    user_account {
      password = var.lxc_root_password
      keys     = var.lxc_ssh_public_keys
    }
  }

  cpu {
    cores = var.lxc_cores
  }

  memory {
    dedicated = var.lxc_memory_mb
    swap      = 0
  }

  operating_system {
    template_file_id = "${var.template_storage}:vztmpl/${var.lxc_template}"
    type             = "debian"
  }

  disk {
    datastore_id = var.lxc_storage
    size         = var.lxc_disk_gb
  }

  network_interface {
    name   = "eth0"
    bridge = "vmbr0"
  }

  # ── Bind mounts — identical paths to TrueNAS ──────────────────────────────
  # All compose files reference /mnt/fast/... and /mnt/tank/... directly.
  # Using the same paths here means zero changes to any stack after migration.

  # ── ZFS bind mounts ──────────────────────────────────────────────────────
  # IMPORTANT: Each fast/appdata/* and fast/home/* is a SEPARATE ZFS child dataset.
  # Proxmox's mp<N> bind mounts use uid/gid shifting for unprivileged containers;
  # raw lxc.mount.entry bind mounts do NOT — they fail with EINVAL on ZFS mount
  # points inside an unprivileged LXC.  Every child dataset must be listed here
  # explicitly.  When a new appdata ZFS dataset is created on the host, add a
  # mount_point block here and run terraform apply (container restart required).
  # (Superseded in practice: apply is not run against this resource. Datasets are created by
  # hand with `zfs create`, mounted with `pct set`, and only then reconciled here. No null_resource.)

  mount_point {
    volume = "/mnt/fast/stacks"
    path   = "/mnt/fast/stacks"
  }

  # fast/appdata child datasets — one mount_point per ZFS dataset

  # ─── agentic-os: mount_point block REMOVED 2026-09-25. Re-add it when the migration runs. ───
  #
  # The migration itself is unchanged and still wanted — neocortex v2 TODO-315 follow-up. Only the
  # staged Terraform block is gone, and the reason is that it was not inert. It was the last thing
  # arming the destroy landmine.
  #
  # WHY IT WAS REMOVED, measured on 2026-09-25 rather than reasoned about:
  #   `mount_point` is a positional TypeList. A block present in config but absent from the host
  #   re-indexes EVERY subsequent mount, and each shifted block independently carries the
  #   block-level ForceNew (see the root-cause note in the lifecycle section below). Proven by
  #   running `terraform plan` with `mount_point` temporarily lifted out of ignore_changes:
  #
  #     with this block    -> "selfhost must be replaced", many "# forces replacement"
  #                           ~ volume "/mnt/fast/appdata/arrs" -> "/mnt/fast/appdata/agentic-os"
  #     without this block -> Plan: 0 to add, 1 to change, 0 to destroy   (clean)
  #
  #   The earlier note claimed this block was "RECONCILIATION ONLY — Terraform will never apply
  #   it", which was true but incomplete: ignore_changes stopped it being APPLIED, it did not stop
  #   it arming a replacement. The block did nothing useful and cost the estate its only remaining
  #   ForceNew trigger, so it goes until the host actually has the mount.
  #
  # THE MIGRATION CONTEXT, preserved verbatim because it is still the procedure:
  #   The dataset fast/appdata/agentic-os EXISTS on the host (created 2026-09-22, owned 568:568 to
  #   match the idmap's identity-mapped apps uid) and is EMPTY. The agentic-os Postgres data —
  #   the live v1 memory store, 754 MB, 17,225 memory_chunks — is still at this same path INSIDE
  #   the container, on the ext4 root disk, because agentic-os predates the rule that every
  #   appdata path must be a named dataset.
  #
  #   The mount is added BY HAND, because ignore_changes means Terraform cannot do it:
  #     pct set 100 -mpNN /mnt/fast/appdata/agentic-os,mp=/mnt/fast/appdata/agentic-os
  #     pct reboot 100
  #   (pick the next free index at the time: mp29, mp30 or mp39+. mp32..mp36 were taken on
  #   2026-10-22 by 261022-cg6 and mp37/mp38 by 261022-wp7; mp29/mp30 were freed on 2026-09-25
  #   when the orphaned buzz mounts were detached. A slot below 31 must be inserted before
  #   Recordings, in index order.)
  #
  #   Mounting the empty dataset over the live directory HIDES the data rather than moving it, so
  #   the mount and the copy are ONE operation, in the order given in:
  #     stacks/selfhosted/agentic-os/MIGRATION-to-zfs.md
  #
  #   ⚠ DO NOT run `terraform apply` to do this. It would not add the mount, and there is standing
  #   unrelated drift in state — container 102 (mpe) plans `memory.dedicated 8192 -> 3072` — so an
  #   apply would silently cut that container's RAM while achieving nothing here.
  #
  # WHEN THE MIGRATION RUNS: do the host mount and the data copy first, then re-add the
  # mount_point block here so config matches the host. Adding it before the host has the mount
  # re-arms exactly what this removal disarmed.

  mount_point {
    volume = "/mnt/fast/appdata/arrs"
    path   = "/mnt/fast/appdata/arrs"
  }
  mount_point {
    volume = "/mnt/fast/appdata/automation"
    path   = "/mnt/fast/appdata/automation"
  }
  mount_point {
    volume = "/mnt/fast/appdata/code-server"
    path   = "/mnt/fast/appdata/code-server"
  }
  mount_point {
    volume = "/mnt/fast/appdata/dawarich"
    path   = "/mnt/fast/appdata/dawarich"
  }
  mount_point {
    volume = "/mnt/fast/appdata/hoarder"
    path   = "/mnt/fast/appdata/hoarder"
  }
  mount_point {
    volume = "/mnt/fast/appdata/homarr"
    path   = "/mnt/fast/appdata/homarr"
  }
  mount_point {
    volume = "/mnt/fast/appdata/immich"
    path   = "/mnt/fast/appdata/immich"
  }
  # immich/postgres is a nested child dataset — must appear AFTER immich above
  mount_point {
    volume = "/mnt/fast/appdata/immich/postgres"
    path   = "/mnt/fast/appdata/immich/postgres"
  }
  mount_point {
    volume = "/mnt/fast/appdata/llm-ai"
    path   = "/mnt/fast/appdata/llm-ai"
  }
  mount_point {
    volume = "/mnt/fast/appdata/media"
    path   = "/mnt/fast/appdata/media"
  }
  mount_point {
    volume = "/mnt/fast/appdata/minecraft"
    path   = "/mnt/fast/appdata/minecraft"
  }
  # mp12 (/mnt/fast/appdata/postiz) removed 2026-11-22 with the Postiz retirement (261122-fkq):
  # `pct set 100 --delete mp12` sits in [pve:pending] until LXC 100's next reboot.
  mount_point {
    volume = "/mnt/fast/appdata/teleport"
    path   = "/mnt/fast/appdata/teleport"
  }
  mount_point {
    volume = "/mnt/fast/appdata/termix"
    path   = "/mnt/fast/appdata/termix"
  }
  mount_point {
    volume = "/mnt/fast/appdata/traefik"
    path   = "/mnt/fast/appdata/traefik"
  }

  # fast/home child datasets
  mount_point {
    volume = "/mnt/fast/home/breege"
    path   = "/mnt/fast/home/breege"
  }
  mount_point {
    volume = "/mnt/fast/home/damian"
    path   = "/mnt/fast/home/damian"
  }

  mount_point {
    volume = "/mnt/fast/transcode"
    path   = "/mnt/fast/transcode"
  }

  mount_point {
    volume = "/mnt/fast/tools"
    path   = "/mnt/fast/tools"
  }

  # tank child datasets — one mount_point per ZFS dataset
  # tank/media has nested child datasets (Books/Movies/Music/Photos/TV) which
  # must each be listed after their parent for correct overlay ordering.
  mount_point {
    volume = "/mnt/tank/downloads"
    path   = "/mnt/tank/downloads"
  }
  mount_point {
    volume = "/mnt/tank/isos"
    path   = "/mnt/tank/isos"
  }
  mount_point {
    volume = "/mnt/tank/media"
    path   = "/mnt/tank/media"
  }
  mount_point {
    volume = "/mnt/tank/media/Books"
    path   = "/mnt/tank/media/Books"
  }
  mount_point {
    volume = "/mnt/tank/media/Movies"
    path   = "/mnt/tank/media/Movies"
  }
  mount_point {
    volume = "/mnt/tank/media/Music"
    path   = "/mnt/tank/media/Music"
  }
  mount_point {
    volume = "/mnt/tank/media/Photos"
    path   = "/mnt/tank/media/Photos"
  }
  mount_point {
    volume = "/mnt/tank/media/TV"
    path   = "/mnt/tank/media/TV"
  }
  mount_point {
    volume = "/mnt/tank/timemachine"
    path   = "/mnt/tank/timemachine"
  }

  # DVR mount is reconciled by null_resource.dispatcharr_recordings because
  # mount_point changes are ignored below. The live Proxmox slot is mp31.
  mount_point {
    volume = "/mnt/tank/media/Recordings"
    path   = "/mnt/tank/media/Recordings"
  }

  # Per-app fast/appdata datasets, mp32..mp36: added by hand 2026-10-22 via pct set (261022-cg6);
  # config order MUST equal host mp index order — positional TypeList, see lifecycle note; next
  # free: mp29, mp30, mp39+ (mp12 also frees once its pending delete applies at reboot). Each was hotplugged live (no [pve:pending], no LXC reboot).
  # mp37/mp38 added by hand 2026-10-22 via pct set (261022-wp7); parent before child, as immich.
  mount_point {
    volume = "/mnt/fast/appdata/teslamate"
    path   = "/mnt/fast/appdata/teslamate"
  }
  mount_point {
    volume = "/mnt/fast/appdata/trek"
    path   = "/mnt/fast/appdata/trek"
  }
  mount_point {
    volume = "/mnt/fast/appdata/monitoring"
    path   = "/mnt/fast/appdata/monitoring"
  }
  mount_point {
    volume = "/mnt/fast/appdata/airtrail"
    path   = "/mnt/fast/appdata/airtrail"
  }
  mount_point {
    volume = "/mnt/fast/appdata/silo"
    path   = "/mnt/fast/appdata/silo"
  }
  mount_point {
    volume = "/mnt/fast/appdata/bookorbit"
    path   = "/mnt/fast/appdata/bookorbit"
  }
  mount_point {
    volume = "/mnt/fast/appdata/bookorbit/postgres"
    path   = "/mnt/fast/appdata/bookorbit/postgres"
  }
  # mp39 added by hand 2026-12-23 via pct set, hotplugged live (no [pve:pending], no LXC
  # reboot): dataset tank/forgejo, quota 200G, for stacks/selfhosted/forgejo. Next free: mp29,
  # mp30, mp40+.
  mount_point {
    volume = "/mnt/tank/forgejo"
    path   = "/mnt/tank/forgejo"
  }

  # DO NOT REMOVE prevent_destroy WITHOUT READING THIS.
  #
  # This resource IS the Docker host: LXC 100, ~102 running containers, every
  # compose stack in the estate. Replacing it is never a routine act.
  #
  # Added 2026-08-31 after `terraform plan -detailed-exitcode` returned 2 with
  #   Plan: 2 to add, 1 to change, 1 to destroy
  #   # proxmox_virtual_environment_container.selfhost must be replaced
  # on a config nobody had edited since February. A bare `terraform apply` would
  # have destroyed and recreated the Docker host. The landmine had been armed for
  # months, waiting for the next person to run apply without reading the plan.
  #
  # Observed symptom: `mount_point` blocks each diffed as
  #     - mount_options     = [] -> null
  #     ~ path_in_datastore = "/mnt/..." -> (known after apply)
  #   marked "# forces replacement".
  #
  # ROOT CAUSE — CORRECTED 2026-09-25, read from the provider source at tag v0.95.0.
  #   The original note recorded this as a `mount_options [] -> null` "provider
  #   representation artifact". THAT WAS WRONG, and it matters, because it implies a
  #   cosmetic diff that a newer provider would fix. Neither half is true.
  #
  #   The real mechanism is two things in proxmoxtf/resource/container/container.go:
  #     1. BLOCK-LEVEL `ForceNew: true` on the `mount_point` TypeList itself
  #        (line 681-685; also .size line 745 and .volume line 752). ANY change to
  #        the mount SET forces replacement, by design. mount_options is incidental.
  #     2. A READ ASYMMETRY (lines 2719-2730): mount points present in PVE but ABSENT
  #        from config are written into state on refresh. The next plan therefore wants
  #        to remove them, the block count changes, and (1) forces replacement.
  #
  #   So the trigger is not a representation quirk — it is any divergence between the
  #   mounts on the host and the mounts in this file. As of 2026-09-25 that divergence
  #   EXISTS and the landmine is still armed: `fast/appdata/buzz` and `tank/buzz` are
  #   in state and on the host (mp29/mp30) but not in this config, and
  #   `fast/appdata/agentic-os` is declared here but exists on neither. Reconciling
  #   those three is what actually disarms this; `ignore_changes` only hides it.
  #
  #   NOT FIXABLE BY UPGRADING. The ForceNew set on mount_point is unchanged through
  #   v0.114.0. Upstream issue #3028, fix PR #3032 — open and unmerged at 2026-09-25.
  #   Watch that PR; until it lands, `ignore_changes = [mount_point]` below is correct
  #   and necessary.
  #
  #   Also note `initialization[0].user_account[0].keys` is ForceNew and is NOT in the
  #   ignore list: rotating an SSH key in tfvars plans a DESTROY of this container.
  #   prevent_destroy turns that into a hard apply error rather than data loss, which
  #   is the right outcome, but it is a trap worth knowing before you rotate a key.
  #
  # Two independent guards, deliberately. ignore_changes alone would have been
  # enough to silence THIS diff, but it only covers the failure mode we happen to
  # have diagnosed; prevent_destroy covers the ones we have not.
  lifecycle {
    prevent_destroy = true

    ignore_changes = [
      # started is managed externally by null_resource.start_lxc after the
      # config patch. Tracking it here would cause a perpetual drift.
      started,
      # Password is set once; rotating it does not need a container replace.
      initialization[0].user_account[0].password,
      # See the block above. Suppresses the spurious mount_options [] -> null
      # replacement diff from bpg/proxmox 0.95.0.
      #
      # TRADE-OFF, stated so it is not discovered the hard way: with this here,
      # Terraform will no longer act on REAL mount_point changes either. Adding or
      # removing a bind mount by editing this file will plan clean and do nothing.
      # Until the provider bug is fixed, bind-mount changes are a deliberate manual
      # act: edit /etc/pve/lxc/100.conf (or use `pct set`), then reconcile here.
      mount_point,
    ]
  }
}

# ── Phase 2: Patch /etc/pve/lxc/<vmid>.conf ─────────────────────────────────
#
# Writes idmap lines + GPU cgroup/mount entries into the Proxmox LXC config.
# This MUST happen before pct start because:
#   - lxc.idmap determines the UID/GID namespace at container creation time
#   - Without it the bind-mounted files appear owned by nobody:nogroup inside
#   - GPU entries need to be present before the container's cgroup is set up

resource "null_resource" "patch_lxc_config" {
  depends_on = [proxmox_virtual_environment_container.selfhost]

  connection {
    type     = "ssh"
    host     = var.proxmox_host
    user     = var.proxmox_ssh_user
    password = var.proxmox_ssh_password
    timeout  = "2m"
  }

  provisioner "remote-exec" {
    inline = [
      # ── Idempotent cleanup ───────────────────────────────────────────────
      # Remove any pre-existing idmap/GPU lines so re-runs don't duplicate.
      # Also strip any raw lxc.mount.entry lines for fast/appdata or fast/home
      # that may have been added manually — child ZFS datasets are now handled
      # exclusively via Proxmox mp<N> entries in the container resource.
      "sed -i '/^lxc\\.idmap:/d;/^lxc\\.cgroup2\\.devices\\.allow:.*226/d;/^lxc\\.cgroup2\\.devices\\.allow:.*10:200/d;/^lxc\\.mount\\.entry:.*dri/d;/^lxc\\.mount\\.entry:.*dev\\/net\\/tun/d;/^lxc\\.mount\\.entry:.*fast\\/appdata/d;/^lxc\\.mount\\.entry:.*fast\\/home/d' ${local.conf}",

      # ── UID idmap lines ──────────────────────────────────────────────────
      # Maps container UIDs to host UIDs.  The apps uid (568) is passed
      # through 1:1 so files on the fast pool appear with the correct owner.
      "echo 'lxc.idmap: u ${local.u_r1_start} ${local.u_r1_host} ${local.u_r1_count}' >> ${local.conf}",
      "echo 'lxc.idmap: u ${local.u_r2_start} ${local.u_r2_host} ${local.u_r2_count}' >> ${local.conf}",
      "echo 'lxc.idmap: u ${local.u_r3_start} ${local.u_r3_host} ${local.u_r3_count}' >> ${local.conf}",

      # ── GID idmap lines ──────────────────────────────────────────────────
      # video(44), render(110), and apps(568) all pass through 1:1.
      # The gaps between them are remapped to the high container namespace.
      "echo 'lxc.idmap: g ${local.g_r1_start} ${local.g_r1_host} ${local.g_r1_count}' >> ${local.conf}",
      "echo 'lxc.idmap: g ${local.g_r2_start} ${local.g_r2_host} ${local.g_r2_count}' >> ${local.conf}",
      "echo 'lxc.idmap: g ${local.g_r3_start} ${local.g_r3_host} ${local.g_r3_count}' >> ${local.conf}",
      "echo 'lxc.idmap: g ${local.g_r4_start} ${local.g_r4_host} ${local.g_r4_count}' >> ${local.conf}",
      "echo 'lxc.idmap: g ${local.g_r5_start} ${local.g_r5_host} ${local.g_r5_count}' >> ${local.conf}",
      "echo 'lxc.idmap: g ${local.g_r6_start} ${local.g_r6_host} ${local.g_r6_count}' >> ${local.conf}",
      "echo 'lxc.idmap: g ${local.g_r7_start} ${local.g_r7_host} ${local.g_r7_count}' >> ${local.conf}",

      # ── AMD GPU cgroup2 allow ────────────────────────────────────────────
      # 226:<card_minor>  = /dev/dri/${gpu_card}   (VAAPI — Jellyfin, Immich)
      # 226:<render_minor> = /dev/dri/${gpu_render} (compute/render)
      "echo 'lxc.cgroup2.devices.allow: c 226:${local.gpu_card_minor} rwm'   >> ${local.conf}",
      "echo 'lxc.cgroup2.devices.allow: c 226:${local.gpu_render_minor} rwm' >> ${local.conf}",

      # ── AMD GPU mount entries ────────────────────────────────────────────
      # Bind-mount the DRI devices into the container.
      # 'optional' prevents boot failure if the host has no GPU at re-run time.
      "echo 'lxc.mount.entry: /dev/dri/${local.gpu_card} dev/dri/${local.gpu_card} none bind,optional,create=file'     >> ${local.conf}",
      "echo 'lxc.mount.entry: /dev/dri/${local.gpu_render} dev/dri/${local.gpu_render} none bind,optional,create=file' >> ${local.conf}",

      # ── TUN/TAP device (10:200) ──────────────────────────────────────────
      # Needed by userspace VPN clients running INSIDE containers on this LXC —
      # tsbridge/tailscale in userspace-networking mode works without it, but
      # kernel-mode networking (and anything doing real tunnel setup) requires
      # /dev/net/tun. Added 2026-09-26 to unblock tsbridge v0.15.x.
      #
      # `tun` is BUILT INTO the Proxmox kernel (present in modules.builtin as
      # kernel/drivers/net/tun.ko with no loadable .ko on disk, and absent from
      # lsmod/proc/modules). So there is deliberately NO modprobe here and
      # nothing to persist in /etc/modules — /dev/net/tun exists from boot.
      # Verified on 7.0.14-4-pve.
      #
      # NOTE: no 'optional' here, unlike the GPU entries above. The GPU mounts
      # are optional so the container still boots on a host with no iGPU; tun is
      # unconditional because it is a kernel builtin and its absence would mean
      # something is genuinely wrong rather than merely different hardware.
      "echo 'lxc.cgroup2.devices.allow: c 10:200 rwm' >> ${local.conf}",
      "echo 'lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file' >> ${local.conf}",

      # Confirm the patch was written
      "echo '--- LXC config patch applied ---' && grep -E 'lxc\\.(idmap|cgroup2|mount)' ${local.conf}",
    ]
  }
}

# ── Phase 3: Start the LXC ───────────────────────────────────────────────────

resource "null_resource" "start_lxc" {
  depends_on = [null_resource.patch_lxc_config]

  connection {
    type     = "ssh"
    host     = var.proxmox_host
    user     = var.proxmox_ssh_user
    password = var.proxmox_ssh_password
    timeout  = "2m"
  }

  provisioner "remote-exec" {
    inline = [
      "pct start ${var.lxc_vmid}",
      # Wait up to 90 s for the LXC's SSH daemon to open port 22.
      "timeout 90 bash -c 'until bash -c \"echo >/dev/tcp/${var.lxc_ip}/22\" 2>/dev/null; do sleep 3; done' && echo 'LXC SSH ready' || echo 'WARNING: timed out waiting for LXC SSH — provision step may retry'",
      # Debian 13 disables root password SSH login by default (PermitRootLogin prohibit-password).
      # Patch the main sshd_config directly via pct exec so the Terraform provisioner can
      # authenticate with the root password. sed '#?' handles both commented and live lines.
      "pct exec ${var.lxc_vmid} -- sed -i 's/^#\\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config",
      "pct exec ${var.lxc_vmid} -- sed -i 's/^#\\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config",
      "pct exec ${var.lxc_vmid} -- systemctl restart ssh",
    ]
  }
}

# ── Phase 4: Provision Docker inside the LXC ────────────────────────────────

resource "null_resource" "provision_lxc" {
  depends_on = [null_resource.start_lxc]

  connection {
    type        = "ssh"
    host        = var.lxc_ip
    user        = "root"
    private_key = file(var.terraform_ssh_private_key_path)
    # Generous timeout: LXC may still be finishing its first-boot init.
    timeout = "10m"
  }

  provisioner "remote-exec" {
    inline = [
      # ── OS baseline ───────────────────────────────────────────────────────
      "apt-get update -qq",
      "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl gnupg",

      # ── Docker CE ─────────────────────────────────────────────────────────
      "install -m 0755 -d /etc/apt/keyrings",
      "curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc",
      "chmod a+r /etc/apt/keyrings/docker.asc",
      "echo \"deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian trixie stable\" > /etc/apt/sources.list.d/docker.list",
      "apt-get update -qq",
      "DEBIAN_FRONTEND=noninteractive apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin",

      # ── Docker daemon config ──────────────────────────────────────────────
      # overlay2: works natively in PVE 9.1 (Linux 6.12+) with fuse=true.
      # json-file logging with rotation prevents disk exhaustion.
      "echo '{\"storage-driver\":\"overlay2\",\"log-driver\":\"json-file\",\"log-opts\":{\"max-size\":\"10m\",\"max-file\":\"3\"}}' > /etc/docker/daemon.json",

      # ── apps user/group ───────────────────────────────────────────────────
      # Must match host uid/gid 568 so bind-mounted files appear with correct ownership.
      "groupadd -g ${var.apps_gid} apps  2>/dev/null || true",
      "useradd -r -u ${var.apps_uid} -g ${var.apps_gid} -M -s /usr/sbin/nologin apps 2>/dev/null || true",

      # ── GPU groups inside LXC ─────────────────────────────────────────────
      # The idmap passes gid 44 and 110 through 1:1, so the in-container GIDs
      # must match exactly so /dev/dri devices have the right group ownership.
      "getent group video  >/dev/null 2>&1 || groupadd -g ${var.video_gid} video",
      "getent group render >/dev/null 2>&1 || groupadd -g ${var.render_gid} render",
      # Debian 13 may create render group with dynamic GID during boot.
      # Force correct GIDs even if groups already exist with wrong GIDs.
      "groupmod -g ${var.video_gid} video   2>/dev/null || true",
      "groupmod -g ${var.render_gid} render 2>/dev/null || true",

      # apps user needs docker, video, render group membership.
      "usermod -aG docker,video,render apps",

      # ── Enable Docker ─────────────────────────────────────────────────────
      "systemctl enable --now docker",

      # ── Docker macvlan network for direct LAN IPs ─────────────────────────
      # Required by jellyfin.yaml and dispatcharr.yaml for fixed IPs on the LAN.
      # Subnet: 172.16.1.0/24, IP pool: 172.16.1.64-127 (172.16.1.64/26).
      # Parent interface: eth0 (LXC's network interface on vmbr0).
      "docker network create -d macvlan --subnet=172.16.1.0/24 --gateway=172.16.1.1 --ip-range=172.16.1.64/26 -o parent=eth0 iot_macvlan 2>/dev/null || echo 'iot_macvlan network already exists'",

      # ── Git safe directory ────────────────────────────────────────────────
      # The stacks repo is bind-mounted from the host; git refuses to operate
      # in directories owned by a different user without this setting.
      "git config --global --add safe.directory /mnt/fast/stacks",

      # ── GitHub SSH key ────────────────────────────────────────────────────
      # Add github.com to known_hosts for git operations over SSH.
      "mkdir -p ~/.ssh && chmod 700 ~/.ssh",
      "ssh-keyscan github.com >> ~/.ssh/known_hosts 2>/dev/null || true",

      # ── Smoke tests ──────────────────────────────────────────────────────
      "docker info | grep -E 'Storage Driver|Cgroup'",
      "ls /mnt/fast/stacks | head -5",
      "ls -la /dev/dri/ 2>/dev/null || echo 'NOTE: /dev/dri not found — check GPU passthrough'",
      "id apps",
    ]
  }
}

# ── Copy SSH keys from Proxmox host to LXC ──────────────────────────────────

resource "null_resource" "copy_ssh_keys" {
  depends_on = [null_resource.provision_lxc]

  connection {
    type     = "ssh"
    host     = var.proxmox_host
    user     = "root"
    password = var.proxmox_password
  }

  provisioner "remote-exec" {
    inline = [
      # Copy SSH private keys from Proxmox host to LXC for GitHub access.
      # Keys must be present on Proxmox host at /root/.ssh/id_ed25519*.
      "test -f /root/.ssh/id_ed25519 && pct push ${var.lxc_vmid} /root/.ssh/id_ed25519 /root/.ssh/id_ed25519 || echo 'WARNING: id_ed25519 not found on Proxmox host'",
      "test -f /root/.ssh/id_ed25519.pub && pct push ${var.lxc_vmid} /root/.ssh/id_ed25519.pub /root/.ssh/id_ed25519.pub || true",
      "test -f /root/.ssh/id_ed25519_sk && pct push ${var.lxc_vmid} /root/.ssh/id_ed25519_sk /root/.ssh/id_ed25519_sk || true",
      "test -f /root/.ssh/id_ed25519_sk.pub && pct push ${var.lxc_vmid} /root/.ssh/id_ed25519_sk.pub /root/.ssh/id_ed25519_sk.pub || true",
      # Set correct permissions on private keys inside LXC.
      "pct exec ${var.lxc_vmid} -- chmod 600 /root/.ssh/id_ed25519* 2>/dev/null || true",
      "pct exec ${var.lxc_vmid} -- chmod 644 /root/.ssh/*.pub 2>/dev/null || true",
    ]
  }
}
