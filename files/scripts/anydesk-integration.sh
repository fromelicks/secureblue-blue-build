#!/usr/bin/env bash
set -euo pipefail

# Run after dnf. Client-only AnyDesk: drop the root service the RPM enables,
# and give the GUI a private X server, because it aborts without one and
# GNOME here runs with --no-x11. See docs/anydesk.md.
lib=/usr/lib/anydesk
real="$lib/anydesk"
xiso=/usr/libexec/fromelicks-xwayland-isolated
desktop=/usr/share/applications/anydesk.desktop
policy=/usr/share/polkit-1/actions/com.anydesk.anydesk.policy
settings=/usr/bin/anydesk-global-settings

fail() {
    echo "anydesk-integration: $*" >&2
    exit 1
}

[ -x "$xiso" ] || fail "$xiso is missing; the rootfs files module must run first"
command -v xwayland-satellite >/dev/null || fail "xwayland-satellite is not installed"

# 1. The RPM's posttrans copies anydesk.service to /etc/systemd/system and
#    enables it. Its "skip outside a live system" guard tests a literal ""
#    instead of $SYSTEMD, so this happens inside the image build too.
#    Unattended access is not wanted: remove the unit and every link to it.
#    The template under /usr/share/anydesk/files stays, inert.
rm -f /etc/systemd/system/anydesk.service
find /etc/systemd /usr/lib/systemd -name anydesk.service \( -type l -o -type f \) -print -delete
if find /etc/systemd /usr/lib/systemd -name 'anydesk*.service' | grep -q .; then
    fail "an anydesk unit is still installed"
fi

# 2. Move the binary out of PATH and put a wrapper in its place. AnyDesk
#    re-executes itself through /proc/self/exe, so its helper processes
#    (--local-service, the control and chat windows) run the real binary
#    directly and never re-enter the wrapper.
[ -f /usr/bin/anydesk ] && [ ! -L /usr/bin/anydesk ] ||
    fail "/usr/bin/anydesk is no longer a regular file"
[ "$(head -c 4 /usr/bin/anydesk | tail -c 3)" = ELF ] ||
    fail "/usr/bin/anydesk is no longer an ELF binary"
install -d -m 0755 "$lib"
mv /usr/bin/anydesk "$real"

cat > /usr/bin/anydesk <<EOF
#!/usr/bin/sh
# AnyDesk needs X11. Use an existing display (Niri's xwayland-satellite,
# GNOME with set-xwayland on); otherwise start a private one for this run.
if [ -n "\${DISPLAY:-}" ]; then
    exec ${real} "\$@"
fi
exec ${xiso} ${real} "\$@"
EOF
chmod 0755 /usr/bin/anydesk

# 3. Keep the pkexec path pointing at the real binary, as upstream intended,
#    instead of running the wrapper as root.
grep -q '<annotate key="org.freedesktop.policykit.exec.path">/usr/bin/anydesk</annotate>' "$policy" ||
    fail "the polkit exec.path changed"
sed -i "s|>/usr/bin/anydesk<|>${real}<|" "$policy"
grep -qx 'pkexec /usr/bin/anydesk --admin-settings' "$settings" ||
    fail "anydesk-global-settings changed"
sed -i "s|^pkexec /usr/bin/anydesk |pkexec ${real} |" "$settings"

# 4. The desktop entry must still go through the wrapper.
awk '
    /^Exec=/ { n++; if ($0 !~ /^Exec=\/usr\/bin\/anydesk( |$)/) bad++ }
    END { exit !(n > 0 && bad == 0) }
' "$desktop" || fail "a desktop Exec= line no longer runs /usr/bin/anydesk"

# The RPM's posttrans refreshed both caches inside the dnf step; refresh
# again and assert, since ostree's epoch-0 mtimes hide a stale cache.
update-desktop-database /usr/share/applications
grep -q '^x-scheme-handler/anydesk=.*anydesk\.desktop' \
    /usr/share/applications/mimeinfo.cache ||
    fail "anydesk:// has no handler in mimeinfo.cache"
gtk-update-icon-cache --force /usr/share/icons/hicolor
grep -qa anydesk /usr/share/icons/hicolor/icon-theme.cache ||
    fail "the anydesk icon is not in the hicolor cache"
