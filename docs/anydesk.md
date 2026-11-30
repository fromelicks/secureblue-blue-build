# AnyDesk (client only)

The image installs AnyDesk's official `anydesk` RPM from its signed repository,
as an **outgoing-connection client**. The root service for unattended access
is removed. The GUI gets a private Xwayland for each launch.

## Why the plain binary fails here

Started from the release tarball, `./anydesk` prints
`sh: line 1: lsb_release: command not found` and dies with SIGABRT. The
`lsb_release` line is noise: the binary runs `lsb_release -d` only to report
the OS name. The real failure is in `~/.anydesk/anydesk.trace`:

```text
explode ... front ... unix_base.x11_tools - Cannot open display
  crash ... backtrace - /lib64/libc.so.6(abort+0x26)
```

AnyDesk's UI processes are X11-only and `abort()` without a display. GNOME on
secureblue runs with `--no-x11` (constraint 7), so `DISPLAY` is unset.
`hardened_malloc` is **not** involved: `with-standard-malloc` aborts the same
way, and under a private X server the GUI runs with `hardened_malloc` loaded.

## Package and trust

`files/dnf/anydesk.repo` enables package *and* metadata signature checks
(`gpgcheck=1`, `repo_gpgcheck=1`) against a pinned key in
`files/rootfs/etc/pki/rpm-gpg/`. The fingerprint is
`06B5EA2FAE208E7CDA9761DCA2FB21D5A8772835` (AnyDesk Software GmbH,
2025-02-06, expires 2035-02-04). Upstream's how-to uses an `http://` baseurl.
The repo file uses `https://` for the same tree. Both `repomd.xml.asc` and
`anydesk-8.1.1-1` verified against the key on 2026-11-30.

The RPM declares no real dependencies (only auto-generated sonames, all in the
base image) and installs the binary as `/usr/bin/anydesk`.

## The scriptlet that enables a root service

`posttrans` copies `/usr/share/anydesk/files/systemd/anydesk.service` to
`/etc/systemd/system/` and runs `systemctl enable anydesk`. That unit runs
`anydesk --service` as root at every boot. Its guard was meant to skip this
outside a live system, but it is broken: it tests `[ "" != "0" ]` instead of
`"$SYSTEMD"`, so it is always true. Inside a non-booted build container the
copy and `enable` succeed. `systemctl start` fails, but rpm still exits 0.
Without intervention, the image would ship an always-on root remote-access
daemon. This was reproduced by installing the RPM in a container on
2026-11-30.

`files/scripts/anydesk-integration.sh` (after dnf) deletes the unit and every
link to it, then fails the build if any `anydesk*.service` remains.
`/usr/share/anydesk/files/systemd/anydesk.service` is left as an inert
template.

**Consequences:** no unattended access, no connecting to the login screen,
no user switching. Incoming sessions are not set up; on Wayland they would
need the screencast portal anyway. To change this, re-enable the unit
declaratively; do not use the RPM's `anydesk-global-settings`.

## Launcher

The script moves the binary to `/usr/lib/anydesk/anydesk` and puts a shell
wrapper at `/usr/bin/anydesk`:

- `DISPLAY` set (Niri's `xwayland-satellite`, GNOME with `set-xwayland on`):
  exec the real binary.
- Otherwise: run it under `/usr/libexec/fromelicks-xwayland-isolated` (the
  same private `xwayland-satellite` the MATLAB box uses; see
  `docs/matlab-distrobox.md`). The X server lives only as long as the
  foreground AnyDesk process.

AnyDesk re-executes itself through `/proc/self/exe` (there is no hard-coded
`/usr/bin/anydesk` in the binary). Its helper processes (`--local-service`,
control and chat windows) therefore run the real binary and never re-enter
the wrapper. The desktop entry's `Exec=/usr/bin/anydesk %u` and the
`anydesk://` handler need no change. The polkit action's `exec.path` and
`anydesk-global-settings` are repointed to the real binary, so `pkexec`
never runs the wrapper as root.

## Flatpak instead?

`com.anydesk.Anydesk` on Flathub was checked and rejected:

- It is an extra-data wrapper (1.9 MB) that downloads the same tarball at
  install time. On 2026-11-30 it lagged at 8.0.4 against the RPM's 8.1.1.
- `sockets=x11` only, so it hits the same missing-display abort and would
  need the same private-Xwayland wrapper. Doing that from a GNOME launcher is
  per-user `.desktop` overrides: more moving parts, not fewer.
- `filesystems=home`, so the sandbox buys little.

## Network

Connections go through AnyDesk's relays, outbound only. firewalld stays
closed: the direct-LAN listener (TCP 7070) and LAN discovery (UDP multicast
`239.255.102.18:50001`) are unreachable from outside. The relay path does
not need them. A `crl.anydesk.com couldn't be resolved` error in the trace
was seen on 2026-11-30; it did not prevent the relay connection.

## Verification after deployment

```sh
rpm -q anydesk
systemctl status anydesk.service        # expect: could not be found
cat /usr/bin/anydesk                     # the wrapper
grep x-scheme-handler/anydesk /usr/share/applications/mimeinfo.cache
anydesk                                  # window opens; trace: no "Cannot open display"
grep -E '^ *(explode|crash)' ~/.anydesk/anydesk.trace | tail
```

Not yet verified: a full outgoing session to a remote peer (screen, input,
clipboard, file transfer) under `hardened_malloc`. If one aborts, check the
trace first, then try `with-standard-malloc /usr/lib/anydesk/anydesk` inside
the wrapper.
