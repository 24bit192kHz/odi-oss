# The diagnostics bundle

A short guide for users. The full reference, file by file, is in
[`TOOLS.md`](TOOLS.md), section "`diag-bundle.sh` -- the diagnostics bundle".

## What it is, and why to attach it

The bundle is one `.tar.gz` file made by the stick. It holds the logs, the
state of the GPON link and OMCI, the optics, and the settings.

It shows the maintainer what the OLT asked for and what the stick did.
Most reports cannot be diagnosed without it, so the first reply to a report
without a bundle will ask for it. Attach it to the issue when you open it.

## How to make it

Make it while the problem is there.

**Web UI:** System > Logs & tools > "Download diagnostics".

**ssh**, if the button fails (on v1.21.0 it can time out,
[#641](https://github.com/AndreZiviani/odi-oss/issues/641)):

    ssh root@192.168.1.1 /etc/scripts/diag-bundle.sh
    scp -O root@192.168.1.1:/tmp/odi-diag.tar.gz .

`192.168.1.1` is the default address. Use yours if you changed it.

Make it **before** you reboot or power-cycle the stick. Most logs live in RAM
and a reboot empties them. After a reboot the bundle still holds the kernel
log of the previous boot. A power-cycle wipes that too
([`KERNEL.md`](KERNEL.md), "The previous boot, from our own image").

## What is inside

| Where | What |
|---|---|
| `README.md`, `SUMMARY.txt`, `MANIFEST.txt` (top) | `README.md`: what the bundle is and which file answers which question. `SUMMARY.txt`: one screen of the main facts. `MANIFEST.txt`: every step, whether it worked, and its size. |
| `log/`, `syslog.txt`, `dmesg.txt` | The end of each log file in `/var/log` (up to 256 KB each, 1 MB in all), the system log, the kernel log. |
| `ramlog_prev.txt` | The kernel log of the previous boot, and why that boot ended. |
| `uptime.txt`, `meminfo.txt`, `rss.txt`, `df.txt`, `ps.txt`, `mounts.txt`, `cmdline.txt` | System state: uptime, memory, memory per process, disk, processes, mounts, kernel command line. |
| `odi-build.txt`, `version.txt`, `nv.txt`, `odi_wdt_*.txt` | The image version, the boot slots and the environment variables of both copies, the watchdog state. |
| `host-link.txt` | The link to your router (host port mode). |
| `metrics.txt` | One scrape of the exporter. |
| `config/` | Copies of the config store: `lastgood.xml`, `lastgood_hs.xml`, `odi.conf`. Secrets are removed (see below). |
| `pon/` | The GPON and OMCI state: ONU state, alarms, PLOAM, counters, flows, what omcid holds and programmed (`omcli_*.txt`), the MIB classes, and the last OMCI frames (`omci.pcap`). |
| `module/` | The optics module read over I2C: its identification EEPROM, the DDM readings, the laser driver. |

Per-file detail: [`TOOLS.md`](TOOLS.md), section "`diag-bundle.sh` -- the
diagnostics bundle".

## What is removed or masked

By default (the web UI always does this):

- **Passwords, keys and secrets** in the config copies read `REDACTED`. The
  same values are also scrubbed from every other file, as text and as hex.
- **The web UI password is never collected.** Neither are `confd.auth`, the
  dropbear keys or `/etc/passwd`.
- **The serial number, the MACs, the LOID, the module serial and phone
  numbers** are replaced by `MASKED-` and their last four characters. The
  last four still tell two sticks apart. In `module/a0.txt` the module serial
  is blanked (`XX`) instead.
- **The OMCI frame capture** (`pon/omci.pcap`) is left out if a secret or an
  identity value shows in it.
- **The PLOAM bodies** that carry a password, a key or the serial number are
  left out.
- **OMCI classes that carry credentials** (SIP user data, authentication
  methods, the TR-069 server) are not collected at all.

If the stick has phone lines on and cannot list their credentials, the logs
and the OMCI capture are left out, and `MANIFEST.txt` and `README.md` say so.

**What is NOT masked:** everything else. IP addresses, VLAN IDs, names and
text in the logs and in the settings, including values you typed yourself.
**Look the bundle over before you post it in a public issue.**

`diag-bundle.sh --full` keeps the serial number, the MACs, the LOID and the
module serial. It is only for sending the bundle privately. Passwords are still removed. The web
UI never uses `--full`.

## Reading it yourself

1. Open `SUMMARY.txt` first. It gives the image, the uptime, the ONU state
   and when it last changed, how often it left O5 and why, the alarms, the
   optics, and every step that failed. A fact missing from the bundle reads
   `not in bundle`, and a step that failed reads `unread`. Neither means
   "all clear".
2. Use the table in `README.md` to find the file for your question.
3. `diag-summary.sh` also runs on a PC against an unpacked bundle:

        tar -xzf odi-diag.tar.gz
        sh diag-summary.sh odi-diag

   Get the script from `rootfs/skeleton/etc/scripts/diag-summary.sh` in this
   repository.
