/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* Reload on SIGHUP: reread the config store and act on what changed.
 *
 * SIGHUP is the Unix convention for "reread your configuration", and it is
 * what /etc/scripts/apply.sh omci sends. omcid compares what it reads with
 * what it is running and picks one of three things:
 *
 *   nothing changed      log it, do nothing;
 *   only VLAN handling   tear the bridge connections down and build them
 *                        again from the MIB it already holds, by the same
 *                        bdgconn_rebuild() the initial build uses. The ONU
 *                        stays in O5, nothing is re-ranged;
 *   anything the OLT     deactivate the ONU, clear the MIB as a MIB reset
 *   must see again       does, hand the driver the new serial number and
 *                        PLOAM password, activate, and let the OLT
 *                        provision from scratch. The process stays up.
 *
 * The handler sets a flag and returns; everything else runs from the main
 * loop (reload_poll), and the re-registration is a state machine advanced
 * by that loop, so no step sleeps: the watchdog ping, the netlink receive
 * and both command queues keep being served while the ONU is down.
 *
 * A SIGHUP while a re-registration runs (or several in a row) leaves the
 * flag set once; the next reload starts after the current one ends and
 * finds, normally, nothing changed.
 *
 * A changed identity is held back, not re-registered, after refusals the
 * OLT gave the last changes, until apply.sh confirms the reload (rereg.c).
 *
 * The outcome is written to RELOAD_STATUS_PATH for apply.sh, one key=value
 * per line, replaced whole by a rename: id (pid.sequence, so a respawned
 * omcid is not mistaken for the run that was asked), state (running or
 * done), changed, action, result, keys, duration_ms, o5_ms, services.
 */
#include "omcid.h"
#include "../procparse.h"

volatile int reload_pending;

/* The driver verbs go through /proc/odi_init, as rcS and apply.sh always
 * did; -i points it at a file for the test. */
const char *odi_init_path = ODI_INIT_PATH;

/* How the ONU is held down, and how long it may take to come back. The
 * three seconds are the measured forced re-activation (O1 to O5 in about
 * five), the wait covers the OLT provisioning the services again. -j sets
 * the wait for the test. */
#define RL_DEACT_HOLD_S 3
#define RL_O5_WAIT_S    150
/* The wait does not run while the fibre is dark (the downstream LOS set): the
 * deadline moves out by every second the LOS bit reads set, so it covers only
 * time in which the OLT could answer. The overall cap is this many times the
 * wait (600 s from gponact by default); a ONU still dark then ends the wait
 * as no_light, which rereg.c counts as neither refused nor accepted. */
#define RL_DARK_CAP_X   4
long reload_o5_wait_s = RL_O5_WAIT_S;

enum { RL_IDLE, RL_HOLD, RL_WAIT_O5 };

static struct {
	int phase;
	unsigned seq;
	unsigned mask;
	char keys[200];
	const char *changed, *action;
	long start_s, start_ms;          /* the reload began */
	long hold_s, hold_ms;            /* the ONU went down */
	long act_s, act_ms;              /* gponact was written */
	long deadline_s;                 /* RL_WAIT_O5 gives up */
	long last_check_s;
	int sn_failed;
	int pw_failed;
	unsigned pending;                /* CFGD_SN, CFGD_PLOAM: in the store, not in the driver */
	int act_failed;                  /* a reload left the ONU deactivated: gponact
					  * failed, or the store had no serial number */
	int retry;                       /* this reload re-registers for that alone */
	int confirm;                     /* rereg_take_confirm() of this reload */
	long deact_base;                 /* Deactivate_ONU-IDs before gponact, -1 unknown */
	int los_known;                   /* the driver LOS line was readable at gponact */
	long cap_s;                      /* the dark wait gives up here (RL_DARK_CAP_X) */
	unsigned refusals;               /* and since */
	struct cfg_snap base;            /* what the running daemon holds */
} rl;

void reload_on_hup(int sig)
{
	(void)sig;
	reload_pending = 1;
}

/* ------------------------------------------------ what the ONU runs
 *
 * The baseline a reload compares the store with is what the ONU was last
 * told, not what the store held when this process started: a change saved
 * and not applied (apply.sh omci-live defers an identity change, the
 * re-registration guard holds one back, or the store was written while omcid
 * was down) is still waiting after a respawn, and the next apply must find
 * it. It is written when a reload ends and when the first omcid of the boot
 * starts, on tmpfs, so a reboot, which applies the store from rcS, starts
 * over from the store. A respawn that resumes reads it back and runs on
 * those values; one that does not resume registers afresh, and the
 * reprovision that follows applies the store. */
#define RL_APPLIED_MAGIC 0x4f524c31u      /* "ORL1" */

static struct rl_applied {
	uint32_t magic;
	uint32_t size;
	uint32_t pending;
	uint32_t act_failed;
	struct cfg_snap base;
} applied;

static void applied_save(void)
{
	applied.magic = RL_APPLIED_MAGIC;
	applied.size = (uint32_t)sizeof applied;
	applied.pending = rl.pending;
	applied.act_failed = (uint32_t)rl.act_failed;
	applied.base = rl.base;
	atomic_write(RELOAD_APPLIED_PATH, RELOAD_APPLIED_TMP_PATH,
		     (const uint8_t *)&applied, (uint32_t)sizeof applied);
}

static int applied_load(void)
{
	long fd = sys_open(RELOAD_APPLIED_PATH, O_RDONLY), n;

	if (fd < 0)
		return 0;
	n = sys_read((int)fd, &applied, sizeof applied + 1);
	sys_close((int)fd);
	if (n != (long)sizeof applied || applied.magic != RL_APPLIED_MAGIC ||
	    applied.size != (uint32_t)sizeof applied)
		return 0;
	rl.base = applied.base;
	rl.pending = applied.pending;
	rl.act_failed = (int)applied.act_failed;
	return 1;
}

static int applied_restored;

/* An earlier omcid of this boot ran when it left its decision file (main.c
 * takes them away right after this). */
static int earlier_omcid(void)
{
	static const char *const path[2] = { RESUME_DECISION_PATH, RESUME_DECISION_PREV };

	for (int i = 0; i < 2; i++) {
		long fd = sys_open(path[i], O_RDONLY);

		if (fd >= 0) {
			sys_close((int)fd);
			return 1;
		}
	}
	return 0;
}

void reload_init(void)
{
	cfg_snap_take(&rl.base);
	/* An earlier omcid of this boot left the values the ONU runs, and a
	 * resumed one answers from them (reload_started). The first omcid of
	 * a boot has no such file, and the store is what rcS applied. */
	if (earlier_omcid() && applied_load())
		applied_restored = 1;
	else
		applied_save();
	rereg_load();
	rereg_hold_write();
	/* A status file of an earlier omcid says nothing about this one. */
	sys_unlink(RELOAD_STATUS_PATH);
}

void reload_started(int resumed)
{
	static struct alarm_state alarms;
	struct cfg_snap store;

	if (!applied_restored)
		return;
	cfg_snap_take(&store);
	if (!resumed) {
		/* Registering afresh: the store is what runs from here (the
		 * reprovision script writes its serial number and password to
		 * the driver). */
		rl.base = store;
		rl.pending = 0;
		rl.act_failed = 0;
		applied_save();
		return;
	}
	/* Resumed: this omcid answers from what the ONU runs, and what the
	 * store holds beyond it waits for the next apply. The autonomous
	 * entities are built again from those values, which leaves their
	 * alarm state as it was resumed. */
	if (cfg_snap_diff(&rl.base, &store)) {
		alarm_state_get(&alarms);
		cfg_snap_restore(&rl.base);
		alarm_state_put(&alarms);
	}
}

static void now_ms(long *s, long *ms)
{
	long ns = 0;

	*s = 0;
	*ms = 0;
	if (sys_clock_gettime(CLOCK_MONOTONIC, s, &ns) == 0)
		*ms = ns / 1000000;
}

static long since_ms(long s, long ms)
{
	long ns, nms;

	now_ms(&ns, &nms);
	return (ns - s) * 1000 + (nms - ms);
}

/* ---------------------------------------------------------- the status file */

struct sbuf {
	char b[512];
	int n;
};

static void sput(struct sbuf *s, const char *t)
{
	while (*t && s->n < (int)sizeof s->b - 1)
		s->b[s->n++] = *t++;
}

static void sputu(struct sbuf *s, unsigned long v)
{
	char t[12];
	int i = 0;

	do {
		t[i++] = (char)('0' + v % 10);
		v /= 10;
	} while (v && i < (int)sizeof t);
	while (i && s->n < (int)sizeof s->b - 1)
		s->b[s->n++] = t[--i];
}

static void sline(struct sbuf *s, const char *key, const char *val)
{
	sput(s, key);
	sput(s, "=");
	sput(s, val);
	sput(s, "\n");
}

static void sline_u(struct sbuf *s, const char *key, unsigned long v)
{
	sput(s, key);
	sput(s, "=");
	sputu(s, v);
	sput(s, "\n");
}

static unsigned services_in_use(void)
{
	unsigned n = 0;

	for (int i = 0; i < SERV_MAX; i++)
		n += servtab[i].in_use == 1 ? 1u : 0u;
	return n;
}

/* A status that could neither be written nor taken away: the one before
 * stands, and a "running" there has apply.sh refuse every later reload as
 * still applying, for as long as this omcid runs. So the removal is tried
 * again once a second from reload_poll until it works or a new status is
 * written. Only the removal: the status that could not be written is not
 * published later, since a run id that appears after apply.sh took its
 * snapshot would read as the answer to its signal. */
static int st_unlink_pending;
static long st_unlink_s;

static int status_unlink(void)
{
	long rc = sys_unlink(RELOAD_STATUS_PATH);

	return rc == 0 || rc == -2;      /* gone, or ENOENT: nothing stands */
}

static void status_put(const struct sbuf *s)
{
	/* A status that cannot be written (a full /var) must not leave the
	 * one before standing: the "running" this reload wrote at its start
	 * would have apply.sh refuse every later reload as still applying. No
	 * file is no run, which apply.sh reads as such. */
	st_unlink_pending =
		atomic_write(RELOAD_STATUS_PATH, RELOAD_STATUS_TMP_PATH,
			     (const uint8_t *)s->b, (uint32_t)s->n) < 0 &&
		!status_unlink();
}

/* The removal that failed, once a second. */
static void status_retry(void)
{
	long s, ms;

	if (!st_unlink_pending)
		return;
	now_ms(&s, &ms);
	if (s == st_unlink_s)
		return;
	st_unlink_s = s;
	if (status_unlink())
		st_unlink_pending = 0;
}

static void status_write(int done, const char *result, long o5_ms)
{
	struct sbuf s;

	s.n = 0;
	sput(&s, "id=");
	sputu(&s, (unsigned long)sys_getpid());
	sput(&s, ".");
	sputu(&s, rl.seq);
	sput(&s, "\n");
	sline(&s, "state", done ? "done" : "running");
	sline(&s, "changed", rl.changed);
	sline(&s, "action", rl.action);
	sline(&s, "result", result);
	sline(&s, "keys", rl.keys);
	if (rl.retry)
		sline(&s, "retry", "1");
	sline_u(&s, "duration_ms", (unsigned long)since_ms(rl.start_s, rl.start_ms));
	if (o5_ms >= 0)
		sline_u(&s, "o5_ms", (unsigned long)o5_ms);
	sline_u(&s, "services", services_in_use());
	if (str_eq(rl.changed, "identity")) {
		int today = rereg_today();

		sline_u(&s, "refusals", rl.refusals);
		sline_u(&s, "streak", rereg_streak());
		if (today >= 0)
			sline_u(&s, "today", (unsigned long)today);
	}
	status_put(&s);
}

/* ------------------------------------------------------------ the driver */

/* One verb to /proc/odi_init, the write `echo verb > /proc/odi_init` makes.
 * It is one kernel call that returns when the verb has run (register
 * writes and a timer sync, no waiting on another process), so nothing here
 * can be bounded further from userspace; a kernel that never returned would
 * stop the watchdog ping and the board would reset, as for any hang in this
 * loop. A verb the driver refuses fails the write with its errno
 * (odi_init.c). Returns 0, or the negative errno. */
static long odi_verb(const char *verb, const char *arg)
{
	char line[64];
	int n = 0;
	long fd, rc;

	for (const char *p = verb; *p && n < (int)sizeof line - 2; p++)
		line[n++] = *p;
	if (arg && arg[0]) {
		line[n++] = ' ';
		for (const char *p = arg; *p && n < (int)sizeof line - 2; p++)
			line[n++] = *p;
	}
	line[n++] = '\n';
	fd = sys_open(odi_init_path, O_WRONLY | O_APPEND);
	if (fd < 0)
		return fd;
	rc = sys_write((int)fd, line, (unsigned long)n);
	sys_close((int)fd);
	return rc == n ? 0 : (rc < 0 ? rc : -5);
}

/* Read the ONU state number from the driver's /proc file: 5 is O5, -1 when
 * it cannot be read. */
int onu_state_now(void)
{
	char buf[128];
	long fd = sys_open(gpon_proc_path, O_RDONLY);
	long n;

	if (fd < 0)
		return -1;
	n = sys_read((int)fd, buf, sizeof buf);
	sys_close((int)fd);
	return n > 0 ? pp_gpon_state(buf, (unsigned)n) : -1;
}

/* The driver downstream LOS line (last_los_ms): 0 and *edge_ms, *on filled,
 * -1 when it cannot be read. */
static int los_now(unsigned long *edge_ms, int *on)
{
	char buf[2048];
	long fd = sys_open(gpon_proc_path, O_RDONLY), n;

	if (fd < 0)
		return -1;
	n = sys_read((int)fd, buf, sizeof buf);
	sys_close((int)fd);
	if (n <= 0)
		return -1;
	return pp_gpon_los(buf, (unsigned)n, edge_ms, on);
}

/* The downstream LOS is set now, and the ONU is in O1: dark. */
static int dark_now(void)
{
	unsigned long edge;
	int on;

	return rl.los_known && los_now(&edge, &on) == 0 && on &&
	       onu_state_now() == 1;
}

/* 1 when the downstream path decrypts GEM port `port`: it is on the status
 * file's enc_ports line, which lists what the OLT asked to have decrypted
 * (the Encrypted_Port-ID PLOAM) as the driver applied it. 0 for a port that
 * is not on it, and for a file or line that is not there (no kernel of ours,
 * or one that does not publish it): unencrypted is what was always reported.
 * Read on every call, so a Get shows the state of that moment. */
int gem_port_encrypted(uint16_t port)
{
	static char buf[2048];
	uint16_t ids[64];
	long fd, n;
	int got;

	fd = sys_open(gpon_proc_path, O_RDONLY);
	if (fd < 0)
		return 0;
	n = sys_read((int)fd, buf, sizeof buf);
	sys_close((int)fd);
	if (n <= 0)
		return 0;
	got = pp_gpon_enc_ports(buf, (unsigned)n, ids, 64);
	for (int i = 0; i < got; i++)
		if (ids[i] == port)
			return 1;
	return 0;
}

/* ------------------------------------------------------------- the reload */

static void finish(const char *result, long o5_ms)
{
	long dur = since_ms(rl.start_s, rl.start_ms);
	int rereg = str_eq(rl.action, "reregister");

	/* Recorded before the status file, so the streak apply.sh reads
	 * there already counts this one. */
	if (rereg)
		rereg_record(rl.confirm == 2, result, rl.refusals, rl.keys);
	status_write(1, result, o5_ms);
	applied_save();
	ev_reload_done(rl.changed, rl.action, result, dur, o5_ms,
		       services_in_use(), rereg ? (long)rl.refusals : -1);
	out_flush();
	rl.phase = RL_IDLE;
}

/* The VLAN keys only: tear down and build again from the MIB. */
static void do_rebuild(void)
{
	rl.changed = "vlan";
	rl.action = "rebuild";
	ev_reload(rl.changed, rl.action, rl.keys);
	status_write(0, "pending", -1);
	/* The same builder the quiet-second rebuild and the first build use,
	 * so the rules are the ones a fresh daemon builds from this MIB and
	 * this store. Whatever was pending is now moot. */
	conn_dirty = 0;
	bdgconn_rebuild();
	snapshot_save();
	finish("ok", -1);
}

/* An identity key changed: the first half, up to the hold. */
static void do_reregister(const struct cfg_snap *old)
{
	rl.changed = "identity";
	rl.action = "reregister";
	ev_reload(rl.changed, rl.action, rl.keys);
	status_write(0, "pending", -1);
	rl.sn_failed = 0;
	rl.pw_failed = 0;
	rl.refusals = 0;
	rl.deact_base = -1;
	rl.los_known = 0;

	if (apply_hw) {
		long rc = odi_verb("gpondeact", 0);

		ev_reload_step("gpondeact", rc);
		if (rc) {
			/* Nothing was touched: go back to the values the
			 * daemon was running with, so what it answers still
			 * matches what the OLT was told, and a next SIGHUP
			 * tries again. */
			cfg_snap_restore(old);
			rl.base = *old;          /* what is kept for a respawn */
			finish("failed", -1);
			return;
		}
	}
	/* What the OLT's own MIB reset does, then the connections that MIB
	 * had built are taken out of the switch (the rebuild of an empty MIB
	 * deactivates every one it made). The snapshot goes with the reset:
	 * a respawn now must not resume a MIB the OLT is about to replace. */
	ev_mib_reset("local");
	mib_reset_all();
	conn_dirty = 0;
	qos_dirty = 0;
	bdgconn_rebuild();
	/* A deactivate that failed stays pending for the next rebuild. */
	for (int i = 0; i < SERV_MAX; i++)
		if (servtab[i].in_use == 1)
			servtab[i].in_use = 0;
	serial_forget();
	status_write(0, "deactivated", -1);
	rl.phase = RL_HOLD;
	now_ms(&rl.hold_s, &rl.hold_ms);
	out_flush();
}

/* The second half: the values into the driver, activation, then wait. */
static void activate(void)
{
	long rc;

	if (apply_hw) {
		const char *sn = cfg_sn_label(&ident);

		/* No serial number at all (a store config-reseed.sh recreated,
		 * one the owner emptied, or one with the key gone from both
		 * files, which reads as -1): the ONU stays deactivated, as rcS
		 * leaves it (pon_step_gponact), rather than ranging with the
		 * serial the driver starts with. */
		if (ident.snLen <= 0) {
			/* Deactivated, as after a failed gponact: the next
			 * reload re-registers, VLAN keys alone or none. */
			rl.act_failed = 1;
			finish("no_serial", -1);
			return;
		}
		if ((rl.mask & CFGD_SN) && sn) {
			rc = odi_verb("gponsn", sn);
			ev_reload_step("gponsn", rc);
			if (rc)
				rl.sn_failed = 1;
		} else if (rl.mask & CFGD_SN) {
			/* Not a serial number the driver takes (twelve
			 * characters, the last eight hex). It keeps the old
			 * one, and the OLT keeps ranging on that. */
			ev_reload_step("gponsn", -22);
			rl.sn_failed = 1;
		}
		/* The password is written whenever there is one, as
		 * omci_reactivate does, and cleared with the bare verb when
		 * the key was just emptied: the driver then sends none. */
		if (ident.ploamLen > 0 && cfg_ploam_ok(&ident)) {
			rc = odi_verb("gponpw", ident.ploam);
			ev_reload_step("gponpw", rc);
			if (rc && (rl.mask & CFGD_PLOAM))
				rl.pw_failed = 1;
		} else if (ident.ploamLen > 0) {
			/* Not a password the driver takes (odi_gpon_pw.c):
			 * it would keep the old one, and an OLT that checks
			 * passwords sees that one. Not sent, and said. */
			ev_reload_step("gponpw", -22);
			if (rl.mask & CFGD_PLOAM)
				rl.pw_failed = 1;
		} else if (rl.mask & CFGD_PLOAM) {
			rc = odi_verb("gponpw", 0);
			ev_reload_step("gponpw", rc);
			if (rc)
				rl.pw_failed = 1;
		}
		/* What the driver now holds: a refused value stays named
		 * until the store changes again. */
		rl.pending = (rl.sn_failed ? CFGD_SN : 0) |
			     (rl.pw_failed ? CFGD_PLOAM : 0);
		/* The count the refusals are measured from: whatever the
		 * OLT sends after the activation is its answer to it. */
		rl.deact_base = rereg_deacts();
		{
			unsigned long edge;
			int on;

			rl.los_known = los_now(&edge, &on) == 0;
		}
		rc = odi_verb("gponact", 0);
		ev_reload_step("gponact", rc);
		if (rc) {
			/* Left deactivated: better said loudly than retried
			 * blind. rcS and the old apply.sh said the same. The
			 * next apply tries again, changed or not. */
			rl.act_failed = 1;
			finish("failed", -1);
			return;
		}
		rl.act_failed = 0;
	}
	now_ms(&rl.act_s, &rl.act_ms);
	rl.deadline_s = rl.act_s + reload_o5_wait_s;
	rl.cap_s = rl.act_s + reload_o5_wait_s * RL_DARK_CAP_X;
	rl.last_check_s = 0;
	rl.phase = RL_WAIT_O5;
	status_write(0, "activated", -1);
	if (!apply_hw)
		finish("ok", -1);
}

/* A changed identity not applied, `why` says why: "held", the guard
 * (rereg.c: the OLT refused the last changes, and nobody confirmed this
 * one), or "deferred", a live reload (below). The daemon goes on with what
 * it runs, the OLT sees nothing, and a later reload applies the store as it
 * then is. Nothing is recorded: the change never reached the OLT. */
static void hold(const struct cfg_snap *old, const char *why)
{
	/* The values only: the autonomous entities were never rebuilt from
	 * the ones read, so their alarms and AVC baselines stand. */
	cfg_snap_restore_values(old);
	rl.base = *old;
	rl.changed = "identity";
	rl.action = why;
	ev_reload(rl.changed, rl.action, rl.keys);
	finish(why, -1);
}

static void do_reload(void)
{
	struct cfg_snap old, cur;
	unsigned mask;
	int retry, fresh;

	rl.seq++;
	rl.retry = 0;
	now_ms(&rl.start_s, &rl.start_ms);
	/* Taken away by every reload, used or not: a confirmation is for the
	 * reload apply.sh asked for, never a later one. */
	rl.confirm = rereg_take_confirm();
	rl.refusals = 0;
	cfg_snap_take(&old);
	/* The values first, the autonomous entities only once the reload
	 * runs on them (below): a held or deferred reload leaves the ONU as
	 * it was, its alarm state too. */
	cfg_read_failed = 0;
	cfg_load_values();
	/* A store that opened but could not be read is not one without keys:
	 * taken as read, a serial number missing from it would take the ONU
	 * off the line (no_serial). Nothing changes, and apply.sh says so. */
	if (cfg_read_failed) {
		cfg_snap_restore_values(&old);
		rl.keys[0] = 0;
		rl.changed = "none";
		rl.action = "none";
		ev_reload(rl.changed, rl.action, 0);
		finish("unreadable", -1);
		return;
	}
	cfg_snap_take(&cur);
	mask = cfg_snap_diff(&rl.base, &cur);
	/* A serial number or password edited since the last run. */
	fresh = (mask & CFGD_IDENTITY) != 0;
	/* The last reload left the ONU deactivated (gponact failed, or there
	 * was no serial number): an apply re-registers whatever it brings,
	 * nothing new or VLAN keys alone, since reporting ok, or a rebuild in
	 * place with the ONU "still in O5", would leave the line down with
	 * nothing said. */
	retry = rl.act_failed;
	/* Said in the status file when that is the only reason: apply.sh
	 * omci-live then reports a re-registration, not a rebuild in place. */
	rl.retry = retry && !fresh;
	/* A re-registration sends again what the driver refused last time. */
	if ((mask & CFGD_IDENTITY) || retry)
		mask |= rl.pending;
	rl.mask = mask;
	cfg_diff_names(mask, rl.keys, sizeof rl.keys);

	if (!mask && rl.pending && !retry) {
		/* Nothing new, but the store still holds a serial number or
		 * password the driver did not take: not ok, and no second
		 * re-registration for the same value. */
		aut_rebuild();
		rl.changed = "identity";
		rl.action = "none";
		ev_reload(rl.changed, rl.action, 0);
		finish((rl.pending & CFGD_SN) ? "sn_not_applied" : "pw_not_applied", -1);
		return;
	}
	if (!mask && !retry) {
		aut_rebuild();
		rl.changed = "none";
		rl.action = "none";
		ev_reload(rl.changed, rl.action, 0);
		finish("ok", -1);
		return;
	}
	/* The baseline moves with the decision: the daemon now runs the new
	 * values. do_reregister puts the old ones back if it cannot start. */
	rl.base = cur;
	/* apply.sh omci-live, what the web UI sends after a VLAN save: a
	 * reload that changes nothing that drops the line. An identity change
	 * waiting in the store (saved earlier, not applied) is not applied with
	 * it: the whole reload is deferred, the VLAN keys too, and a plain
	 * reload applies both. A retry is not deferred, nor held: the line is
	 * down already, and re-registering is the way back. That is a retry
	 * with no new identity; one that brings a new serial number or password
	 * is an identity change like any other, and both rules hold for it. */
	if ((mask & CFGD_IDENTITY) && (!retry || fresh) && rl.confirm == 3) {
		hold(&old, "deferred");
		return;
	}
	if ((mask & CFGD_IDENTITY) && (!retry || fresh) && !rl.confirm &&
	    rereg_streak() >= REREG_HOLD) {
		hold(&old, "held");
		return;
	}
	aut_rebuild();
	if ((mask & CFGD_IDENTITY) || retry) {
		do_reregister(&old);
		if (rl.phase == RL_IDLE)
			rl.base = old;           /* gpondeact failed */
	} else {
		do_rebuild();
	}
}

void reload_poll(void)
{
	long s, ms;
	int st;

	status_retry();
	if (rl.phase == RL_IDLE) {
		if (!reload_pending)
			return;
		reload_pending = 0;
		do_reload();
		return;
	}
	now_ms(&s, &ms);
	if (rl.phase == RL_HOLD) {
		if (!apply_hw || since_ms(rl.hold_s, rl.hold_ms) >= RL_DEACT_HOLD_S * 1000L)
			activate();
		return;
	}
	/* RL_WAIT_O5, looked at once a second: the state and the services. */
	if (s == rl.last_check_s)
		return;
	{
		long delta = rl.last_check_s ? s - rl.last_check_s : 1;
		unsigned long edge;
		int on;

		/* A LOS line that cannot be read changes nothing: the wait
		 * is as it was before the line existed. */
		if (rl.los_known && los_now(&edge, &on) == 0 && on) {
			rl.deadline_s += delta;
			if (rl.deadline_s > rl.cap_s)
				rl.deadline_s = rl.cap_s;
		}
	}
	rl.last_check_s = s;
	st = onu_state_now();
	if (rl.deact_base >= 0) {
		long d = rereg_deacts();

		if (d >= rl.deact_base)
			rl.refusals = (unsigned)(d - rl.deact_base);
	}
	/* O7: the OLT disabled the serial number, which no wait undoes. A few
	 * deactivations before O5: the OLT turned the credential down more
	 * than an OLT that is still learning it does. */
	if (st == 7 || (st != 5 && rl.refusals >= REREG_REFUSALS)) {
		finish("refused", -1);
		return;
	}
	if (st == 5 && services_in_use() > 0) {
		finish(rl.sn_failed ? "sn_not_applied" :
		       rl.pw_failed ? "pw_not_applied" : "ok",
		       since_ms(rl.act_s, rl.act_ms));
		return;
	}
	if (s >= rl.deadline_s) {
		/* Still dark at the cap: no_light, neither accepted nor
		 * refused (rereg.c), the OLT was never reached. Light at the
		 * deadline or the cap: the OLT had its time, and answered
		 * nothing. */
		finish(onu_state_now() == 5 ? "no_services" :
		       (s >= rl.cap_s && dark_now()) ? "no_light" : "timeout", -1);
		return;
	}
	if (s % 5 == 0)
		status_write(0, "activated", -1);
}
