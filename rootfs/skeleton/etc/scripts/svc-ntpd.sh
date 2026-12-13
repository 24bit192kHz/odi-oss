#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# svc-ntpd.sh -- the /etc/inittab respawn entry for ntpd. Opt-in: the
# stock image has no NTP client at all, and this one starts ntpd only when NTP_SERVER is set in the
# config store (docs/SETTINGS.md). The inittab entry is static (busybox
# init reads it once, at boot), so the gate lives here, in the script this
# same respawn entry always execs into -- the standard off-flag idiom
# every svc-*.sh here uses, checked fresh on every restart, not just at
# boot: setting NTP_SERVER and running `apply.sh ntp` starts it with no
# reboot, and clearing it stops it the same way.
#
# Every way out of here that is not ntpd removes the sync status first
# (ntp-event.sh writes it): with NTP off, or a new server not yet heard,
# a file left from an earlier run would claim a sync that no longer holds.
rm -f /tmp/ntp-status
[ -f /etc/config/ntpd.off ] && exec /etc/scripts/respawn-off.sh
[ -x /bin/ntpd ] || exec /etc/scripts/respawn-off.sh

# The store read goes through flash, the one accessor: SYSLOG_SERVER and
# NTP_SERVER are odi-only keys that flash keeps in /etc/config/odi.conf, not in
# the stock XML (see flash). `flash get` prints KEY=value, KEY= when unset;
# the grep turns an empty value into no output.
config_get() {
	/etc/scripts/flash get "$1" 2>/dev/null | sed 's/^[^=]*=//' | grep .
}

SERVER=$(config_get NTP_SERVER || true)
# No server configured: respawn-off.sh, the same "exists but does nothing"
# placeholder every other off flag uses, rather than a bare `exit 0` that
# would have init respawn this script in a tight loop.
[ -n "$SERVER" ] || exec /etc/scripts/respawn-off.sh

# A server given as an IPv4 literal with no route gets one line saying so
# (dns.sh route-check); ntpd is started either way, init respawns it. A name
# is resolved through DNS_SERVERS (docs/SETTINGS.md): busybox ntpd starts with
# an unresolved name and retries it with a growing wait, up to about four
# minutes, and never exits for it.
sh /etc/scripts/dns.sh route-check "$SERVER" || true

# -n: foreground. -p: the one server this device is configured with; no -q,
# so ntpd keeps disciplining the clock for as long as it runs, rather than
# setting it once and exiting (which would just have init respawn it,
# stepping the clock repeatedly instead of slewing it). -S: ntpd runs
# ntp-event.sh on each sync event, which records the state for the web UI.
exec /etc/scripts/respawn.sh ntpd 0 /var/log/services.log /bin/ntpd -n -p "$SERVER" -S /etc/scripts/ntp-event.sh
