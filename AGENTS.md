# AGENTS.md — fromelicks/secureblue custom image

Context for continuing work on this custom BlueBuild image. Read this fully before acting.

## Project goal

A personal, hardened, **declarative** Fedora-Atomic workstation image built **on top of**
secureblue — not a fork. Inherit secureblue's daily hardening updates by using its published
image as the base; keep this repo a thin, auditable layer.

- **Base image:** `ghcr.io/secureblue/silverblue-nvidia-open-hardened`
- **Published as:** `ghcr.io/fromelicks/secureblue-nvidia-open-hardened:latest` (cosign-signed)
- **Hardware target:** Lenovo Legion 5 16IRX9 — i7-14650HX, **hybrid graphics** (Intel iGPU +
  NVIDIA RTX 4060, nvidia-open), 32 GB RAM. Dual-boots with BitLocker Windows on a *separate* SSD
  (independent bootloaders via UEFI boot order — no GRUB chainloading).
- **FDE:** LUKS2, passphrase now; TPM2 keyslot (sealed to PCR 7) added via
  `systemd-cryptenroll`, passphrase retained as fallback.

## Design principles (apply to every change)

1. **Three buckets.** Decide where each thing lives:
   - **Image (declarative):** packages, binaries, systemd *unit definitions*, dconf defaults,
     firewall rules, container-policy entries, system GNOME extensions, distrobox *manifests*.
   - **Runtime (per-machine):** secrets, distrobox *instances*, NetBird login, mount credentials,
     Syncthing/KeePassXC device state, SELinux userns toggle.
   - **User layer:** dotfiles, per-user service enablement, flatpak *user* overrides.
2. **Secrets never baked.** Use **systemd-creds (TPM-sealed)** for host-local secrets (NetBird
   setup key, JuiceFS/rclone creds, KeePassXC key file). Use **sops-age or Ansible Vault** for
   fleet-distributed secrets. Image layers are extractable even from a private registry.
3. **Drift control, not impermanence.** Goal is to *see and control* drift, not wipe root.
   `/usr` is immutable+verified; `/etc` is auditable via `ostree admin config-diff`; `/var` is
   mutable by design. Keep local `rpm-ostree` layering at **zero** — everything goes in the recipe.
4. **Capture-and-commit pattern.** For config that a `ujust` recipe would generate: run the recipe
   once, `ostree admin config-diff` to see exactly which files changed, commit those files to
   `files/system/<path>`, then revert the `/etc` change so config-diff stays clean.

## Repo layout

- `recipes/recipe.yml` — base-image + module list
- `files/system/*` → copied to `/` by the `files` module
- `files/scripts/` — scripts invoked by `script` modules
- `modules/` — custom modules
- `.github/workflows/build.yml` — **daily cron 06:00 UTC** (+push, +workflow_dispatch) already
  pulls the latest secureblue base. Requires repo secret `SIGNING_SECRET` to match `cosign.pub`.
- `cosign.pub` — signing pubkey (also baked into the image policy by the `signing` module)

## Hardware-specific notes and known issues

Documented findings for this machine's quirks. Read the linked doc before
touching the relevant subsystem.

| Area | Doc | Summary |
|---|---|---|
| WiFi + S2Idle suspend | [`docs/wifi-s2idle-suspend.md`](docs/wifi-s2idle-suspend.md) | Intel CNVi 9560 enters D3cold on S2Idle resume → firmware NMI → device stuck in reset across warm reboots. Fix: udev rule + sleep hook setting `d3cold_allowed=0`. S2Idle vs S3 tradeoff documented there. |
| Intermittent speaker xruns | [`docs/hda-pipewire-xruns.md`](docs/hda-pipewire-xruns.md) | One boot produced quiet, noisy, choppy ALC257 speaker output in both Niri and GNOME. PipeWire timer scheduling repeatedly drained the ALSA buffer; IRQ scheduling was clean, and reboot restored the default timer path. No workaround is enabled; the doc contains capture steps and a scoped WirePlumber fallback. |
| Desktop freezes under load | [`docs/desktop-responsiveness.md`](docs/desktop-responsiveness.md) | The hardening kargs make `fork`+`exec` ~3.3 ms (vs 0.5–1 ms stock), so fork-heavy apps starve the compositor. Fix: `session.slice` ≫ `app.slice` CPU/IO weights, `io.cost` to make `IOWeight` work on NVMe, and a starvation classifier so the hang monitor stops mistaking overload for a wedged shell. |
| Desktop hangs under memory pressure | [`docs/memory-pressure-hangs.md`](docs/memory-pressure-hangs.md) | zram is a compression layer, not a storage tier, and there was no disk swap: `zed-editor` itself reached 26.3 GiB (the OOM dump's only `julia` process was 0.35 GiB — unlike the 2026-08-26 Julia-LSP incident in `desktop-responsiveness.md`), swap hit 120 kB free of 8 GiB, and the global OOM killer fired after a 15-minute freeze. `CPUWeight` cannot help a task stuck in direct reclaim, and `MemoryLow` was breached 19,985 times. Fix: `MemoryMin` across the whole ancestor chain (non-uniform — `user.slice` needs headroom, and `memory_recursiveprot` leaks unclaimed surplus to `app.slice`), `MemoryHigh=65%` on `app.slice` with `ManagedOOMMemoryPressureLimit=95%` because the throttle *creates* the PSI oomd kills on, a `workload.slice` escape hatch, and a per-machine `/var/swapfile`. `MemoryMax` is a *thrash* limit, not a burst limit. `ManagedOOMPreference=omit` is ignored on user-owned cgroups. |
| GNOME hang detection | [`docs/gnome-hang-monitor.md`](docs/gnome-hang-monitor.md) | Continuous `org.gnome.Shell.Eval` probe with detached, bounded diagnostics and automatic session recovery. |
| Lock-screen freeze on display blank | [`docs/nvidia-dpms-lock-hang.md`](docs/nvidia-dpms-lock-hang.md) | 2026-09-21: gsd-power's idle blank (`PowerSaveMode`) on an NVIDIA-driven HDMI display left gnome-shell's KMS thread in `D` at `nvkms_ioctl_from_kapi_try_pmlock`. This was *not* a suspend. SIGTERM cannot reach a thread in `D`, so recovery failed three times and a hard power-off followed. The hang monitor now triggers a sysrq-w + sysrq-l dump before signalling (via `fromelicks-sysrq-show-blocked.service`, because the monitor's `ProtectKernelTunables=yes` makes the trigger read-only). If the thread is still in the NVIDIA driver after SIGTERM, it sends SIGKILL at 15 s and runs an orderly reboot at 60 s, with no explicit `sync`, which can hang unkillably. "In the NVIDIA driver" is decided by kallsyms **module ownership**, not a name prefix, because the real waits are `os_acquire_*`/`rm_*` and `nv_*` also matches amdgpu; the list is built by an `ExecStartPre=+` step because the sandbox masks kallsyms. **Root cause found 2026-09-23** (third occurrence, first with the recovery deployed): the holder is the `nvidia-modeset/` kthread running a **DIFR** (Display Idle Frame Refresh) prefetch — `nvDIFRPrefetchSurfaces` → `nvPushKickoff` → stuck in `nvWriteGpEntry` — while holding the global nvkms lock, so every compositor modeset queues behind it. It was *running*, so `sysrq-l` found it and `sysrq-w` alone would not have. SIGKILL does not free the victim. No DIFR knob exists outside GSP firmware. That reboot then stalled ~20 min in per-unit kill ladders, partly on the monitor's own unkillable debugfs `state` reads; fixed by skipping the driver reads during a wedge, `TimeoutStopSec=10s`, and a forced reboot armed by the recovery path itself (a transient `systemd-run` timer) — **not** a `reboot.target.d/` drop-in, which would bound the deployment-finalizing reboot too and lose a `bootc upgrade`. |
| Spontaneous instant reboots | [`docs/crash-capture.md`](docs/crash-capture.md) | secureblue's `kernel.panic=-1` reboots in zero seconds, EFI pstore is off, ramoops was unconfigured and this firmware has no BERT — so a panic left *no* evidence anywhere. Fix: `kernel.panic=30` override plus ramoops on a `reserve_mem=` named region. |
| Recipe kargs never reaching the cmdline | [`docs/kernel-arguments.md`](docs/kernel-arguments.md) | `kargs.d` is a **bootc-only** interface that rpm-ostree ignores silently, and bootc applies it as a *delta*, not desired state — so a karg first shipped under an rpm-ostree deployment is unreachable forever. Repair with `bootc loader-entries set-options-for-source`. Includes the `run0` quoting and SELinux gotchas. |
| Electron/Chromium apps ignore the light/dark switch | [`docs/gtk-theme-sync.md`](docs/gtk-theme-sync.md) | Chromium takes `shouldUseDarkColors` from the **GTK3 theme's colors**; the portal's `color-scheme` only toggles `gtk-application-prefer-dark-theme`, which `adw-gtk3-dark` cannot honour. GNOME's Style switch never touches `gtk-theme`, so a light desktop left on `adw-gtk3-dark` kept Claude Desktop dark. Fix: `fromelicks-gtk-theme-sync.service`, a user unit that keeps `gtk-theme` in step with `color-scheme` (`dconf watch` on the one key: 0 µs idle CPU, 0.4 SAFE). In user units, `ProtectProc=`/`ProcSubset=` are silently ignored without `PrivatePIDs=`, and `PrivatePIDs=` makes the script PID 1, which ignores SIGTERM unless it traps it. The interactive-`PATH` `gsettings` is Homebrew's: keyfile backend, fake values. |

## Cross-cutting secureblue constraints (MUST be handled)

These gate multiple features. Verified against secureblue source.

1. **Container signature policy is default-reject.** `/etc/containers/policy.json` rejects any
   docker-transport image not explicitly listed. Already-trusted namespaces include
   `ghcr.io/secureblue`, `ghcr.io/ublue-os`, `ghcr.io/blue-build/*`, `quay.io/toolbx-images`,
   `quay.io/fedora-ostree-desktops`, `registry.access.redhat.com`. Note `quay.io/toolbx-images`
   is trusted but **no longer pullable** — the namespace went auth-only, which is why the MATLAB
   box moved to `registry.access.redhat.com/ubi9/toolbox` (see `docs/matlab-distrobox.md`).
   To pull dev/other images, add policy entries. **DECISION
   NEEDED:** which registries to trust and how (e.g. `insecureAcceptAnything` for `docker.io`
   vs. signed entries). Bake as a policy overlay scoped to only what's needed.
2. **firewalld is all-closed.** Open specific ports: Syncthing `22000/tcp+udp`, `21027/udp`;
   GSConnect/KDEConnect `1714-1764/tcp+udp`. Each is a conscious hole; bake via `files`.
3. **GNOME extensions:** `allow-extension-installation=false`, `enabled-extensions=[]`. **System**
   extensions in `/usr/share/gnome-shell/extensions` ARE trusted and load. Enable them with a
   `gschema-overrides` file that sorts AFTER `zz1-secureblue` (name it `zz2-`/`zzz-fromelicks`).
   Leave `allow-extension-installation=false` untouched.
4. **Container-domain userns is DISABLED by default** via SELinux CIL module
   `harden_container_userns`. distrobox and rootless Podman need `ujust set-container-userns on`
   (removes the module). **DECISION NEEDED:** first-boot oneshot that performs this automatically,
   vs. manual per-machine toggle. (`set-unconfined-userns` is a separate, unrelated toggle.)
5. **fuse2 removed.** Use fuse3 (JuiceFS/rclone are fine).
6. **KVM: resolved on this hardware.** `kvm_intel` loads (`nested=Y`) and `/dev/kvm` is
   `crw-rw-rw- root:kvm`; an unprivileged QEMU guest reports `query-kvm` enabled, so the
   hardening kargs, lockdown and SELinux do not block guests (verified 2026-09-18). Re-check
   if the base image's karg set changes. Note the Bash sandbox masks `/dev/kvm`.
7. **GNOME's Xwayland is off.** Toggle on for Steam/gaming in GNOME
   (`ujust set-xwayland on`, needs relogin). This Silverblue toggle does not
   affect Niri: its on-demand `xwayland-satellite` integration must be disabled
   separately with `xwayland-satellite { off; }` in the user's Niri config.
   Niri is currently hidden from GDM pending a replacement shell and tested
   idle/suspend locker. See [`docs/niri.md`](docs/niri.md).
   Electron >= 38 picks Wayland by itself (VS Code 1.137 ships Electron 42, no flag needed);
   only older Electron apps need `--ozone-platform-hint=auto`.
8. **hardened_malloc is globally preloaded.** Some apps (Steam) require it disabled per-app.
   **VS Code** is one: Electron aborts with `fatal allocator error`. The image wraps every
   `code` launcher in `with-standard-malloc` at build time (`vscode-standard-malloc.sh`, after
   dnf) and ships `/etc/profile.d/zz-fromelicks-vscode-resolve-env.sh`, because VS Code's
   login-shell environment probe would otherwise put `LD_PRELOAD` back and crash.
   See [`docs/vscode-hardened-malloc.md`](docs/vscode-hardened-malloc.md).
   **Claude Desktop** aborts the same way; `/usr/bin/claude-desktop` is a
   `with-standard-malloc` wrapper. Its env probe runs `env -0`, not Electron, so it needs
   no `profile.d` hook. See [`docs/claude-desktop.md`](docs/claude-desktop.md).
   **ChatGPT** uses the same wrapper through `/usr/lib/chatgpt/codex-launcher`,
   with `--ozone-platform=wayland` as the default for CLI and desktop launches.
   See [`docs/chatgpt.md`](docs/chatgpt.md).
9. Trivalent defaults WebRTC to disable_non_proxied_udp — breaks browser-based real-time voice/video (Discord, Meet, Jitsi); relax per-need or use a dedicated client.
10. **secureblue's `kernel.panic=-1` makes crashes undiagnosable by default.**
    `/usr/lib/sysctl.d/55-hardening.conf` reboots with *zero* delay on panic, so on a KMS
    console a panic is a colour flash and nothing else. Combined with
    `efi_pstore.pstore_disable=Y` (Fedora default), no ramoops region, and no `BERT`/`HEST`
    tables on this firmware, every crash-capture path was closed — a real reboot on
    2026-08-26 left no evidence at all. Overridden to `kernel.panic=30` in
    `files/rootfs/etc/sysctl.d/99-fromelicks-panic-visibility.conf` — which wins on the
    `99-` prefix, NOT on the directory: `sysctl.d(5)` sorts all files across `/etc`,
    `/run` and `/usr/lib` by basename and takes the last, and `/etc` only overrides
    `/usr/lib` for a file of the *same name*. Never renumber it below `55-`. Plus ramoops
    on a `reserve_mem=` named region. Do NOT set `panic_on_oops=1` to "improve" this —
    secureblue deliberately pairs `panic_on_oops=0` with `oops_limit=100`, and flipping it
    converts survivable oopses into reboots.
    **Expected consequence:** `ujust audit-secureblue` will now permanently fail its
    "Ensuring no sysctl overrides" check with `kernel.panic should be -1, but is actually
    30`. `audit_secureblue.py:audit_sysctl()` diffs every key of `55-hardening.conf`
    against `/proc/sys`, and `audit_utils.validate_sysctl` has no special case for
    `kernel.panic`, so it falls through to exact equality. That one line is the accepted
    trade; any *other* sysctl finding in that check is real and must be investigated.
    Capture is armed but **lossy by default**: ramoops accepts only part 1 of a
    dump (`fs/pstore/ram.c` returns `-ENOSPC` for `part != 1`), and part 1 is the
    *oldest* slice, so with `record_size=4096` under `pstore.kmsg_bytes=10240` the
    `Oops:` line, the `Comm`/PID naming the process, the faulting `RIP` and the top
    frames are all discarded — exactly what the 2026-08-31 `skb_clone` panic lost.
    Fixed with `options ramoops record_size=32768` in
    `files/rootfs/etc/modprobe.d/ramoops-record-size.conf`; keep it a modprobe.d
    option rather than a karg, since ramoops is a module and this avoids
    constraint 13 entirely.
    See [`docs/crash-capture.md`](docs/crash-capture.md).
11. **`systemd.user.enabled` in the recipe enables units GLOBALLY**, via
    `/etc/systemd/user/default.target.wants/`. GDM's greeter runs a full systemd user
    manager (`user@60578.service`, user `gdm-greeter` — a dynamic user, see
    `/var/lib/gdm/.migrated-dyn-users`), so every globally enabled user unit **also starts
    in the greeter, before login**. This silently broke Syncthing: the greeter instance
    generated its own device ID and held ports 22000/8384, so the real session could never
    bind. Any user unit that binds a port, touches shared state, or should be per-login
    needs a guard. `ConditionUser=!@system` is NOT enough (gdm-greeter's UID is 60578); use
    the pair ublue uses on `user-flatpak-setup.service`:
    `ConditionUser=!@system` + `ConditionPathIsDirectory=/var/home/%u`.
    Applied in `files/rootfs/usr/lib/systemd/user/syncthing.service.d/10-skip-greeter.conf`.
12. **The `linuxbrew` account is deliberately unusable via PAM.** `sysusers.d` creates it
    with the `u!` (locked) modifier, which sets a locked password *and* an expiry date of
    1970-01-02. Anything that opens a PAM session as `linuxbrew` — `run0 -u linuxbrew`
    (as brew-proxy's README suggests), `su`, `login` — fails with
    `PAM failed: User account has expired`. This is by design. The supported paths bypass
    PAM: the `/usr/bin/brew` shim → `brew-proxy` DBus service, and the
    `brew-update`/`brew-upgrade` units via `User=linuxbrew`. Use `ujust brew-shell`
    (systemd-run, no PAM) if a real linuxbrew shell is ever needed; `ujust check-brew`
    reports the state.
13. **Recipe `kargs` only apply if the deployment is created by `bootc`, and only as a
    *delta*.** BlueBuild's `kargs` module writes `/usr/lib/bootc/kargs.d/bluebuild-kargs.toml`.
    That path is read by `bootc` alone — `rpm-ostree`, `librpmostree` and `libostree` contain
    zero references to it — so `rpm-ostree rebase|upgrade` and `rpm-ostreed-automatic.service`
    ignore every karg in the recipe, silently. Worse, `bootc` does not treat `kargs.d` as
    desired state: `bootc_kargs.rs` diffs the **booted** deployment's `kargs.d` against the
    **incoming** image's and applies only `added=`/`removed=`. So a karg first shipped in a
    deployment that rpm-ostree created never lands in the BLS, and from then on both sides of
    every diff contain it — the delta is empty **forever** and no `bootc upgrade` will ever
    fix it. This is what kept the ramoops kargs off `/proc/cmdline` for days. Update with
    `bootc upgrade`, prefer `bootc-fetch-apply-updates.timer` over
    `rpm-ostreed-automatic.timer` (note the bootc unit uses `--apply`, i.e. it **reboots**),
    and always verify a new karg on `/proc/cmdline` after the reboot — the failure is silent.
    Repair a stuck one with `bootc loader-entries set-options-for-source`.
    **The Legion carries this drift right now:** its BLS entry has
    `x-options-source-fromelicks` pinning `reserve_mem=2M:4096:oops`,
    `ramoops.mem_name=oops` and `ramoops.ecc=1` independently of the recipe. Deleting
    those from `recipes/recipe.yml` will NOT take them off `/proc/cmdline` — the tracked
    source has to be dropped by hand with the same command and no `--options`. Check with
    `grep x-options-source /boot/loader/entries/*.conf`.
    See [`docs/kernel-arguments.md`](docs/kernel-arguments.md).

15. **GNOME reads caches, not directories, and on ostree they never look stale.**
    `/usr/share/icons/hicolor/icon-theme.cache` and
    `/usr/share/applications/mimeinfo.cache` are generated by RPM scriptlets during the
    `dnf` module. Anything a *later* `script` or `files` module drops into those
    directories is therefore invisible to the desktop: a blank app-grid icon, an
    unregistered `x-scheme-handler/`, a missing MIME association. GTK's usual safety
    net — cache older than its directory means rescan — cannot fire, because ostree
    sets every mtime to epoch 0, so the cache always looks current. Any module that
    adds a `.desktop` file or an icon after the dnf step must end with
    `gtk-update-icon-cache --force` and/or `update-desktop-database`, and should assert
    the new entry is really in the cache: the failure is silent, and the app still
    launches normally. Hit by Claude Desktop; see
    [`docs/claude-desktop.md`](docs/claude-desktop.md).

16. **A layer's digest must change only when its contents do.** chunkah layers the
    image by component, and bootc downloads every layer whose digest is new. chunkah
    *clamps* mtimes (RPM-owned paths to the package's build time, everything else to
    the image's creation time) but never raises them, so an old but drifting mtime
    passes through. Before the fix, ~40 layers (~1.6 GB) changed every day with
    identical contents. `normalize-mtimes.sh` must stay the **last** recipe module:
    anything a later module writes carries a fresh mtime again (the build workflow
    fails if it is not). Preview any update
    with `ujust update-diff`. See [`docs/update-size.md`](docs/update-size.md).

17. **`systemd-resolved` is masked; DNS is dnsconfd driving unbound.**
    `/etc/resolv.conf` points at `127.0.0.1` (unbound), and dnsconfd feeds
    unbound its forwarders from **NetworkManager** — which is how the
    NM-managed work WireGuard connection gets its split-DNS zone. The trap: `/usr/bin/resolvconf` exists, but it is a symlink
    to `resolvectl` from the masked systemd-resolved. Every tool that
    configures DNS "portably" by calling `resolvconf` therefore fails on a host
    where `command -v resolvconf` succeeds — this is exactly what `wg-quick`'s
    (and `awg-quick`'s) `DNS =` does, and what made AmneziaVPN's daemon log
    `No suitable DNS manager found`. Drive dnsconfd directly instead:
    `dnsconfd update --mode exclusive <server…>` to take over resolution, and
    `systemctl try-restart dnsconfd` to restore, since it repopulates from NM
    on start. Modes are `backup`/`prefer`/`exclusive`. **NetBird additionally
    overwrites `/etc/resolv.conf`** outright (original at
    `/etc/resolv.conf.original.netbird`), so three managers contend for that one
    file. See [`docs/amneziawg.md`](docs/amneziawg.md).

## Feature implementation plan

| Feature | Where | How | Notes / gotchas |
|---|---|---|---|
| **MicroVMs (krun)** | image | `crun-krun` via `dnf`; run with `podman run --runtime krun` | Decided over Firecracker and Kata (2026-09-18). TSI networking — no tap, forwarding or firewalld zone. Needs container userns (constraint 4); compatible with hardened_malloc. `ujust krun-check`. See [`docs/microvms.md`](docs/microvms.md). |
| **Firecracker** | not planned | — | Superseded by krun. Revisit only for snapshot/restore or `jailer`; Fedora 44 ships `firecracker` 1.13.1 without `jailer`. |
| **gVisor (runsc)** | image | `script` module (NOT in secureblue at all) | collides with userns (constraint 4) + ptrace hardening + needs kvm/seccomp exceptions. Reconsider value on top of existing SELinux+userns hardening. |
| **JuiceFS** | image (binary) + runtime (mount) | `script` fetches binary; mount via systemd unit; creds via systemd-creds | fuse3 |
| **rclone** | image (binary) + runtime (mount) | `dnf install rclone`; mount via systemd unit; `rclone.conf` is a secret → systemd-creds/user layer | fuse3 |
| **VS Code** | image | `code` RPM from `vscode.repo` on the host (decided: VS Code, not VSCodium, and not inside a distrobox); launchers wrapped by `vscode-standard-malloc.sh` | Needs the hardened_malloc opt-out (constraint 8). See [`docs/vscode-hardened-malloc.md`](docs/vscode-hardened-malloc.md). |
| **distrobox dev boxes** | manifest in image, instance at runtime | distrobox likely present (else `dnf`); ship a `distrobox assemble` manifest in `files/system/etc/distrobox/` | Box needs `set-container-userns on` (constraint 4). |
| **Steam** | run `ujust install-steam` once (recommended) | the helper does hardened_malloc opt-out + a specific flatpak permission set + ia32 karg removal + ptrace/anticheat + Xwayland — the flatpak alone is insufficient | If fully declarative is wanted, bake `com.valvesoftware.Steam` via `default-flatpaks` AND replicate the overrides as a first-boot/user step. |
| **Syncthing** | image + user service | `dnf install syncthing`; enable as *user* systemd service; open firewall (constraint 2) | device keys are per-machine runtime state |
| **KeePassXC** | image | `dnf install keepassxc` (better integration than flatpak); key-file unlock, optionally TPM-seal the key file via systemd-creds | **DECISION NEEDED:** auto-unlock convenience vs. "unlocked session = vault exposed" tradeoff. No native TPM-unlock; it's a small systemd-creds wrapper. |
| **PaperWM** | image | `install-paperwm.sh` installs a **pinned upstream commit** (fetched with `git`, verified by commit hash) to `/usr/share/gnome-shell/extensions/` (NOT the `gnome-extensions` module: it installs only what EGO approved, and EGO rejected PaperWM's GNOME 51 build); `gschema-overrides` adds the UUID to `enabled-extensions` (sort after `zz1-`) | Bump `rev` by hand; pin the commit, since tags have moved. Compiled schema must stay in the extension's own `schemas/`. The build fails if `shell-version` lacks the image's GNOME major. See [`docs/paperwm.md`](docs/paperwm.md). |
| **Claude Desktop** | image | `install-claude-desktop.sh` unpacks Anthropic's `.deb` (no RPM exists) after verifying pinned key → `InRelease` (fallback `Release`+`Release.gpg` when it is missing or does not verify) → `Packages` → `.deb` SHA256; newest version each build | hardened_malloc opt-out (constraint 8). `chrome-sandbox` SUID bit dropped: the userns sandbox works. Cowork untested (needs `/dev/vhost-vsock` + `kvm` group). See [`docs/claude-desktop.md`](docs/claude-desktop.md). |
| **ChatGPT** | image | Official `chatgpt` RPM from `openai-chatgpt`, with pinned key and package + metadata signature checks; `chatgpt-integration.sh` runs after dnf | Native Wayland by default (experimental upstream), standard allocator wrapper; no XWayland enablement. See [`docs/chatgpt.md`](docs/chatgpt.md). |
| **MATLAB R2026a + Simulink** | manual install at runtime, run from a distrobox | `/etc/distrobox/matlab.ini` template + `fromelicks-matlab-box-setup` (container init hook) + `fromelicks-xwayland-isolated`; MATLAB installed by hand into `~/.local/share/matlab-distrobox/R2026a`, then `ujust matlab-box` / `ujust matlab`. See [`docs/matlab-distrobox.md`](docs/matlab-distrobox.md) | Needs `set-container-userns on`; does **NOT** need `set-xwayland on` — a private Xwayland via `xwayland-satellite` works under Mutter with `--no-x11` still on, with hardware GL. `hardened_malloc` **kills** MATLAB's CEF UI process, installer included — every entry point must `unset LD_PRELOAD`. distrobox's bare `SHELL=bash` makes every MATLAB `system()`/`mex`/Coder build fail with 127 — the manifest sets `SHELL=/bin/bash` container-wide. `mpm --source` cannot install from the release ISO (bogus "Download failed"; really a signature error) — use the ISO's own installer. Base is `registry.access.redhat.com/ubi9/toolbox` (trusted + MathWorks-supported); `quay.io/toolbx-images` went auth-only. ~25 GB on a host volume. Network license via `MLM_LICENSE_FILE`; host netns means VPN routing just works — never set `unshare_netns`. |
| **AmneziaWG (obfuscated WireGuard)** | image (stack) + runtime (tunnel config) | `install-amneziawg.sh` builds `amneziawg-tools` + `amneziawg-go` from pinned, SHA-verified **v3.1** tags (nothing is packaged: the upstream COPR has zero Fedora chroots and is 2024-vintage); tunnels are `awg-quick@<iface>` reading `/etc/amnezia/amneziawg/<iface>.conf`. `ujust awg-import/up/down/status/check`. See [`docs/amneziawg.md`](docs/amneziawg.md) | The **AmneziaVPN GUI client cannot work here** and takes the network down trying — X11-only Qt, no `pkexec`, `sudo`-based `post_install.sh`, and a daemon whose netlink route reader overflows an 8 KiB buffer when secondary route tables exist (NetBird's), so it arms its default-deny kill switch, fails to install any route, and leaves the kill switch armed. Purged 2026-09-30. No kernel module — `awg-quick` falls back to `amneziawg-go`. Never use `DNS =` (constraint 17). |
| **GSConnect / KDEConnect** | image | use Fedora `dnf` package `gnome-shell-extension-gsconnect` (NOT the gnome-extensions module — the EGO build is hard-coded to user paths and fails system-wide); enable via gschema-override; open firewall 1714-1764 | |

## Open decisions (confirm with the user before implementing)

1. **Container policy:** which registries to trust, and `insecureAcceptAnything` vs. signed entries.
2. **Container-userns:** bake a first-boot oneshot, or leave as a manual per-machine toggle.
3. **KeePassXC quick-unlock:** is the auto-unlock security tradeoff acceptable?

## Scope of what can be done here vs. locally

- **Claude Code (cloud) CAN:** author `files/`, `script`s, `gschema-overrides`, `dnf`/`systemd`/
  `default-flatpaks`/`gnome-extensions` modules; validate with `bluebuild build` / GitHub Actions;
  lint and structure the repo.
- **Claude Code (cloud) CANNOT:** test hardware-dependent behavior — NVIDIA hybrid graphics, TPM
  sealing, Secure Boot, boot/rebase. Do NOT place real secrets in the repo or cloud env.
- **Local verification loop (user, on the Legion):** build → push → `run0 bootc upgrade` →
  reboot → `bootc status` → `ostree admin config-diff` (should be clean) →
  `ujust audit-secureblue`. Use `bootc`, **not** `rpm-ostree rebase|upgrade`: only `bootc`
  reads `/usr/lib/bootc/kargs.d/`, so an rpm-ostree deployment drops every karg the recipe
  declares without saying so (constraint 13). If the recipe changed a karg, also check
  `/proc/cmdline` after the reboot.
  `bootc upgrade` only refreshes the ref the deployment already points at. To install onto
  a fresh machine, or to change which image is tracked, the equivalent of the old
  `rpm-ostree rebase` is
  `run0 bootc switch --enforce-container-sigpolicy ghcr.io/fromelicks/secureblue-nvidia-open-hardened:latest`
  — the flag is **not** the default, and without it the origin is rewritten from
  `ostree-image-signed:` to `ostree-unverified-image:`, silently dropping cosign
  verification on that update and every one after.

## Suggested implementation order

Blockers first (they gate the rest): container-policy overlay, firewall rules,
the system-extension + gschema-override mechanism, container-userns approach. Then features:
NetBird + Podman → distrobox manifest + editor → Syncthing/KeePassXC → PaperWM/GSConnect → Steam.
gVisor last / optional (krun microVMs are done; see `docs/microvms.md`).
