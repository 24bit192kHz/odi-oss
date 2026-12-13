# Root filesystem

The skeleton is **ours**, not the vendor's. It is deliberately not a copy of
their `rc0`..`rc63` chain: most of what that starts does not exist in this
image, and one of the things it does start (`pondetect`) rewrites `PON_MODE`
and reboots after roughly 24 seconds of light without sync.

    skeleton/etc/inittab          sysinit rcS, once rcS.pon, slot-state.sh and
                                  trial-guard.sh, a respawn entry per daemon,
                                  the serial login (askfirst), restart/shutdown
    skeleton/etc/init.d/rcS       mounts, the SDK init verbs, networking, the
                                  watchdog registration of omcid
    skeleton/etc/init.d/rcS.pon   the optics and PON steps, the switch init,
                                  the watchdog confirmation
    skeleton/etc/init.d/rcS.dev   the development aids rcS sources (docs/BOOT.md)
    skeleton/etc/init.d/services  a hand tool: stop or start one daemon
    skeleton/etc/scripts/         svc-*.sh (one per daemon), network.sh, flash,
                                  apply.sh, fwu_starter.sh and the rest
                                  (docs/TOOLS.md)

## Two device facts the init chain has to respect

**`sysinit` runs to completion before any `once`, `respawn` or `askfirst`
entry starts.** dropbear (`svc-dropbear.sh`), the serial `login` and every
other daemon wait for `rcS` to return: anything that blocks in `rcS` costs
every way back into the device at once. The PON steps run in `rcS.pon`, a
`once` entry, and `rcS` backgrounds every slow step for exactly this
reason. There is no telnet.

**An ssh session needs a pty.** dropbear opens `/dev/ptmx` on the devpts
rcS mounts on `/dev/pts`, and can fall back to the legacy BSD pairs
(`/dev/ptypN`/`/dev/ttypN`). The kernel has both `CONFIG_UNIX98_PTYS` and
`CONFIG_LEGACY_PTYS`; `rcS` makes sixteen BSD pairs by hand when
`/dev/ptyp0` is missing.

## Where the rest of it comes from

- `etc/passwd` is **generated per build** by `image/build.sh`, because the root
  password is. `etc/group`, `etc/hosts` and `etc/hostname` are here.
- `/dev` is devtmpfs, mounted by the kernel before init
  (`CONFIG_DEVTMPFS_MOUNT`), so every driver node is there by name.
  `devices.pseudo` (applied by `mksquashfs -pf`, so the build needs no
  root) puts the static nodes into the squashfs itself; devtmpfs covers
  them from the first instruction of init.
- `/var` is a tmpfs (6 MB, `/var/tmp` its own 8 MB one), and `/etc/config`
  is a link to `/var/config`, where `mount -a` mounts the jffs2 `config`
  partition by name (`etc/fstab`); `mount-config.sh` checks the link.
- `omcid` is the `respawn` entry `svc-omcid.sh`. `rcS.pon` runs the
  odi_switch platform init and module-load replay (`omci_start()`, between
  `gpondev` and `gponsn`), and `gponact` waits, bounded, for omcid to
  register. omcid drives GPON provisioning over the netlink transport our
  own in-kernel switch/GPON drivers provide (`odi_switch`/`odi_omci`, built
  straight into the kernel — see `docs/KERNEL.md`); there is no loadable
  module. `/etc/config/modules.off` skips the switch init and omcid.
