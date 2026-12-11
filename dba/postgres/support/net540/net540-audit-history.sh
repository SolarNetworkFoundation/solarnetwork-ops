#!/bin/sh
#
# net540-audit-history.sh - count the 15 minute rows of the days audited before
# NET-540 step 2 was deployed (plan section 8): set datum_15m_count of every
# daily audit row to what the hourly audit pass gives it, and queue the monthly
# audit of each month changed, for the monthly audit job to recompute.
#
# Run it on the primary, as a superuser, after step 2's migration and after the
# 15 minute backfill has finished (a fill still running would add rows to days
# already counted), and before the step 2 apps. Each daily audit row gets what
# solardatm.calc_audit_datm_hourly() gives its day, computed as the hourly
# audit pass computes it, where that differs; a day with no hourly row is left
# as it is. Each month with a day changed gets an 'M' row in
# solardatm.aud_stale_datm, as the hourly audit pass queues it, and the monthly
# audit job (SolarJobs) then recomputes the month, and the stream's accumulated
# row for today, through the code it always runs. Nothing else is written. See
# net540-audit-history.sql for what and why.
#
# Usage:
#
#   sh net540-audit-history.sh -U postgres -d solarnetwork COMMAND [OPTIONS]
#
# Connection options are as for psql, before the command; anything libpq reads
# from the environment applies. psql is run with -w, so it never prompts.
#
#   -h HOST  -p PORT  -U USER  -d DBNAME    connection, as for psql
#   -o DIR   where to write the log, run directories and check lists (default:
#            the current directory). They hold stream ids: a directory inside a
#            git work tree is refused, except by stop, which writes none of
#            them and logs only to a directory the other commands would accept.
#   -X       run even if a function body, a table or the 15 minute backfill is
#            not what this script was written against (otherwise it refuses)
#
# Commands, in the order of a run:
#
#   install
#       Create the net540_audit schema, where the pass keeps its progress, and
#       list in it every stream with a daily audit row. Nothing else changes.
#
#   check [-t COUNT] [-B STREAMS] [-k FILE]
#       Writes nothing, and may run on a standby. For every stream with a daily
#       audit row (or COUNT of them, chosen at random), count the daily audit
#       rows whose datum_15m_count differs from what the hourly audit pass would
#       give them now, and the monthly rows whose datum_15m_count differs from
#       what the monthly audit pass would give them now (a month queued and not
#       yet recomputed differs). Before the pass, this is the work; after it,
#       and once the monthly audit job has emptied its queue, it should be
#       nothing. Prints the totals, and writes the streams that differ to
#       check-TIME.psv in -o. -B streams to a statement (default 20); -k stop
#       file (default net540-audit-history.stop in -o). Exit status 1 if any
#       row differs.
#
#   run [-D DAYS] [-B UNITS] [-T SECONDS] [-P SECONDS] [-Q COUNT] [-L BYTES]
#       [-r COUNT] [-H SECONDS] [-k FILE]
#       The pass: stream by stream, DAYS daily audit rows (default 92) in one
#       transaction, a unit, which reads them, locks those whose count differs,
#       sets them and queues their months; rows already right are neither
#       locked nor written. A unit is never done twice, so running it again
#       after a stop carries on where it stopped.
#         -B  most units for one call (default 100)
#         -T  most seconds for one call (default 30)
#         -P  seconds to pause after each call (default 0.5)
#         -Q  hold back while the monthly audit queue (aud_stale_datm rows of
#             kind 'M') is longer (default 5000; 0 never). The monthly audit
#             job takes up to 10,000 an run, every 20 minutes, so this sets the
#             pace: see PACE below
#         -L  hold back while a replica replays more bytes behind, or a
#             replication slot holds more bytes of WAL (default 1073741824; 0
#             never)
#         -r  hold back while fewer replicas stream (default: as many as when
#             the pass starts)
#         -H  seconds to wait before trying again when held back, or after a
#             unit met a lock wait, deadlock or serialization failure (default
#             60)
#         -k  stop file (default net540-audit-history.stop in -o)
#
#     Errors: a unit that meets a lock wait, a deadlock or a serialization
#     failure is rolled back and tried again after -H seconds. Its sessions set
#     deadlock_timeout to 100 ms, so that in a deadlock with an audit or expire
#     transaction the unit is the one rolled back. A unit that meets an error
#     its stream's data can cause (a time zone PostgreSQL does not know, say,
#     which the hourly audit pass would meet too) is rolled back, its stream is
#     marked failed and passed over, and the pass goes on; it then exits with
#     status 1. Any other error stops the pass, with status 3.
#
#   retry
#       Clear the failed mark of every stream that failed, after whatever caused
#       it is put right, so that the next run does their rows from where each
#       stopped.
#
#   status
#       Print the streams done and left, the totals so far, the pace of the last
#       hour, and the monthly audit queue now.
#
#   stop
#       Ask a running pass to stop after the unit it is on. It only sets the
#       stop flag in the database: no guard, no output directory.
#
#   drop [-f]
#       Drop the net540_audit schema, with its progress. Refuses unless every
#       stream is done, or -f: a stream that failed has rows not done.
#
# STOPPING. A pass stops after the unit it is on when `stop` is run, when the
# stop file appears, or on SIGTERM. Ctrl-C (SIGINT) stops at once: the unit in
# flight is rolled back. Nothing is lost either way: a unit's progress commits
# with its rows, so running it again carries on where it stopped, and does
# nothing twice. A second run over rows already done changes nothing.
#
# PACE. Setting the daily rows is quick; the months are recomputed by the
# monthly audit job, which runs every 20 minutes and takes up to 10,000 queued
# months a run, regular ones included. -Q keeps the queue short enough for one
# run to empty it, so the pass queues about -Q months every 20 minutes and
# waits in between. A stream with ten years of audit rows has about 120 months.
#
# Exit status: 0 every stream done; 1 done, but streams failed (status lists
# them); 2 refused or bad options; 3 stopped before the end (run it again to
# carry on), or stopped by an error.
#
# Needs psql 12 or later, and a sleep that takes fractions of a second. Written
# for POSIX sh; also runs under zsh and bash.

set -u
umask 077

# zsh gives a function's name as $0 inside it, so keep the script's name here
SCRIPT=$0
SCRIPT_VERSION=1
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SQL_FILE=$SCRIPT_DIR/net540-audit-history.sql
PSQL=${PSQL:-psql}
OUTBASE=.
ALLOW_UNKNOWN=0

# md5 of the function bodies this script was written against: the hourly audit computation it
# repeats, the stale processing that runs it (the day bounds, the time zone, how months are
# queued), the time zone lookup, and the monthly computation the check compares with
FN_MD5='calc_audit_datm_hourly=5466667c4395c2d3abad4ef8ec553fa2
calc_audit_datm_monthly=9df05e7acf917a0b4af03b0590905928
find_metadata_for_stream_all=eb76126bd810e581713d4b24f797f80b
process_one_aud_stale_datm=d1ba1c65bf2d702119782215752b51d2'

usage() {
	sed -n '2,/^# for POSIX sh/p' "$SCRIPT" | sed 's/^# \{0,1\}//' >&2
	exit 2
}

die() {
	printf 'net540-audit-history: %s\n' "$*" >&2
	exit 2
}

is_number() {
	case $1 in
		'' | *[!0-9]*) return 1 ;;
	esac
	return 0
}

is_decimal() {
	case $1 in
		'' | . | *.*.* | *[!0-9.]*) return 1 ;;
	esac
	return 0
}

while getopts 'h:p:U:d:o:X' opt; do
	case $opt in
		h) PGHOST=$OPTARG; export PGHOST ;;
		p) PGPORT=$OPTARG; export PGPORT ;;
		U) PGUSER=$OPTARG; export PGUSER ;;
		d) PGDATABASE=$OPTARG; export PGDATABASE ;;
		o) OUTBASE=$OPTARG ;;
		X) ALLOW_UNKNOWN=1 ;;
		*) usage ;;
	esac
done
shift $((OPTIND - 1))
[ $# -ge 1 ] || usage
CMD=$1
shift
OPTIND=1

command -v "$PSQL" >/dev/null 2>&1 || die "psql not found (set PSQL=/path/to/psql)"
PSQL_MAJOR=$("$PSQL" -V | sed -n 's/^[^0-9]*\([0-9][0-9]*\).*/\1/p')
is_number "${PSQL_MAJOR:-}" || die "cannot tell the version of $PSQL"
[ "$PSQL_MAJOR" -ge 12 ] || die "psql 12 or later is needed (found $PSQL_MAJOR)"

# in_work_tree DIR - DIR is inside a git work tree (without git: a .git in DIR or above it)
in_work_tree() {
	if command -v git >/dev/null 2>&1; then
		[ "$(git -C "$1" rev-parse --is-inside-work-tree 2>/dev/null)" = true ]
		return
	fi
	iwt_d=$(cd "$1" && pwd -P) || return 1
	while :; do
		[ -e "$iwt_d/.git" ] && return 0
		[ "$iwt_d" != / ] || return 1
		iwt_d=$(dirname "$iwt_d")
	done
}

# the log, run directories and check lists hold stream ids: keep them out of any repository.
# stop writes none of them, only the stop flag, so it works from anywhere, as it may be typed in
# a hurry: it logs only when -o is a directory the other commands accept
LOG=$OUTBASE/net540-audit-history.log
if [ "$CMD" = stop ]; then
	if [ ! -d "$OUTBASE" ] || in_work_tree "$OUTBASE"; then
		LOG=
	fi
else
	[ -d "$OUTBASE" ] || die "output directory $OUTBASE does not exist"
	in_work_tree "$OUTBASE" && die "$OUTBASE is inside a git work tree: give -o a directory outside any repository"
	[ -r "$SQL_FILE" ] || die "cannot read $SQL_FILE"
fi

PGCONNECT_TIMEOUT=${PGCONNECT_TIMEOUT:-15}
export PGCONNECT_TIMEOUT

# new_dir PATH - make the directory PATH, or PATH-2, PATH-3 and so on while the one tried
# exists (two runs started in the same second), and print the one made
new_dir() {
	nd_p=$1
	nd_i=1
	while ! mkdir "$nd_p" 2>/dev/null; do
		if [ ! -e "$nd_p" ] || [ "$nd_i" -ge 99 ]; then
			mkdir "$nd_p"
			return 1
		fi
		nd_i=$((nd_i + 1))
		nd_p=$1-$nd_i
	done
	printf '%s\n' "$nd_p"
}

# note TEXT - a line on standard error, and in the log when there is one
note() {
	if [ -n "$LOG" ]; then
		printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG" >&2
	else
		printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
	fi
}

# psql_q ARGS - a short session: UTC, statement and lock timeouts, unaligned
# rows separated by |, no headers; never reads standard input
psql_q() {
	PGAPPNAME=net540-audit-history "$PSQL" -X -q -w -v ON_ERROR_STOP=1 -At -F '|' \
		-c "SET timezone = 'UTC'" -c "SET statement_timeout = '60s'" -c "SET lock_timeout = '5s'" \
		"$@" </dev/null
}

# psql_work ARGS - the pass's session: no statement timeout, a short lock timeout, and a
# deadlock timeout shorter than the server's, so that this session finds a deadlock first and
# is the one rolled back
psql_work() {
	PGAPPNAME=net540-audit-history-w "$PSQL" -X -q -w -v ON_ERROR_STOP=1 -At -F '|' \
		-c "SET timezone = 'UTC'" -c "SET statement_timeout = 0" -c "SET lock_timeout = '5s'" \
		-c "SET deadlock_timeout = '100ms'" -c "SET jit = off" -c "SET max_parallel_workers_per_gather = 0" \
		"$@" </dev/null
}

# psql_read ARGS - a read-only session for the check, which may run on a standby
psql_read() {
	PGAPPNAME=net540-audit-history-c "$PSQL" -X -q -w -v ON_ERROR_STOP=1 -At -F '|' \
		-c "SET timezone = 'UTC'" -c "SET statement_timeout = '10min'" \
		-c "SET default_transaction_read_only = on" -c "SET jit = off" \
		-c "SET max_parallel_workers_per_gather = 0" \
		"$@" </dev/null
}

# table ARGS - psql_q with a header and aligned columns, for people
table() {
	psql_q -P format=aligned -P tuples_only=off -P footer=off "$@"
}

# value KEY - the value of KEY=... in $FACTS
value() {
	printf '%s\n' "$FACTS" | sed -n "s/^$1=//p" | sed -n '1p'
}

# guard [standby] - what the database holds; refuses (exit 2) on anything unexpected unless -X.
# With standby, a standby is accepted (the check). Sets FACTS.
guard() {
	FACTS=$(psql_q -c "
		SELECT 'server=' || current_setting('server_version_num');
		SELECT 'super=' || (SELECT rolsuper FROM pg_roles WHERE rolname = current_user);
		SELECT 'recovery=' || pg_is_in_recovery();
		SELECT 'fn:' || p.proname || '=' || string_agg(md5(p.prosrc), ',' ORDER BY md5(p.prosrc))
		FROM pg_proc p INNER JOIN pg_namespace n ON n.oid = p.pronamespace
		WHERE n.nspname = 'solardatm' AND p.proname IN ('calc_audit_datm_hourly',
			'calc_audit_datm_monthly', 'find_metadata_for_stream_all', 'process_one_aud_stale_datm')
		GROUP BY p.proname;
		SELECT 'columns=' || count(*) FROM pg_attribute
		WHERE attrelid IN ('solardatm.aud_datm_daily'::regclass, 'solardatm.aud_datm_monthly'::regclass,
				'solardatm.aud_acc_datm_daily'::regclass)
			AND attname = 'datum_15m_count' AND NOT attisdropped;
		SELECT 'installed=' || EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'net540_audit');
		SELECT 'backfill=' || EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'net540_backfill');
	") || die "cannot connect, or the checks failed"
	guard_bad=$(printf '%s\n' "$FN_MD5" | while IFS='=' read -r guard_fn guard_md5; do
		guard_have=$(value "fn:$guard_fn")
		[ "$guard_have" = "$guard_md5" ] || printf '%s\n' "solardatm.$guard_fn() is ${guard_have:-missing}, not $guard_md5"
	done)
	[ "$(value columns)" = 3 ] || guard_bad="$guard_bad
datum_15m_count is on $(value columns) of the 3 datum audit tables: is step 2's migration applied?"
	[ "$(value super)" = true ] || guard_bad="$guard_bad
not a superuser: the deadlock timeout and the replication holds need one"
	[ "$(value server)" -ge 170000 ] 2>/dev/null || guard_bad="$guard_bad
PostgreSQL $(value server), not 17"
	if [ "${1:-}" != standby ]; then
		[ "$(value recovery)" = false ] || die "this is a standby; run it on the primary"
		# the 15 minute backfill must have finished: rows it adds later would not be counted
		if [ "$(value backfill)" = true ]; then
			guard_fill=$(psql_q -c "SELECT (SELECT count(*) FROM net540_backfill.chunk WHERE status <> 'done')
				|| '|' || (SELECT count(*) FROM pg_stat_activity WHERE application_name LIKE 'net540-backfill%'
					AND datname = current_database())") || die "cannot read net540_backfill.chunk"
			[ "${guard_fill%%"|"*}" = 0 ] || guard_bad="$guard_bad
the 15 minute backfill has ${guard_fill%%"|"*} chunks not done: the rows it adds later would not be counted"
			[ "${guard_fill##*"|"}" = 0 ] || guard_bad="$guard_bad
a 15 minute backfill session is connected"
		fi
	fi
	guard_bad=$(printf '%s\n' "$guard_bad" | sed '/^$/d')
	if [ -n "$guard_bad" ]; then
		printf '%s\n' "$guard_bad" | sed 's/^/net540-audit-history: unexpected: /' >&2
		[ "$ALLOW_UNKNOWN" -eq 1 ] || die "refusing; -X runs anyway"
		note "running despite: $(printf '%s' "$guard_bad" | tr '\n' ';')"
	fi
}

need_installed() {
	[ "$(value installed)" = true ] || die "the net540_audit schema is not installed (run install)"
	i_version=$(psql_q -c "SELECT script_version FROM net540_audit.setting") \
		|| die "cannot read net540_audit.setting"
	[ "$i_version" = "$SCRIPT_VERSION" ] || die "installed by version $i_version of this script, not $SCRIPT_VERSION"
}

# need_idle - refuse while another session of the pass is connected
need_idle() {
	idle_n=$(psql_q -c "SELECT count(*) FROM pg_stat_activity
		WHERE application_name LIKE 'net540-audit-history%' AND datname = current_database() AND pid <> pg_backend_pid()") \
		|| die "cannot read pg_stat_activity"
	[ "$idle_n" = 0 ] || die "another session of the pass is running ($idle_n sessions)"
}

# -----------------------------------------------------------------------------

cmd_install() {
	[ $# -eq 0 ] || usage
	guard
	[ "$(value installed)" = false ] || die "net540_audit is already installed (drop it first)"
	"$PSQL" -X -q -w -v ON_ERROR_STOP=1 -1 -v script_version="$SCRIPT_VERSION" \
		-f "$SQL_FILE" </dev/null || die "install failed (nothing was created)"
	note "installed: $(psql_q -c "SELECT count(*) FROM net540_audit.stream") streams with daily audit rows"
}

stop_flag() {
	psql_q -c "UPDATE net540_audit.control SET stop = $1, changed = now()" >/dev/null
}

cancel_worker() {
	psql_q -c "SELECT pg_cancel_backend(pid) FROM pg_stat_activity
		WHERE application_name = 'net540-audit-history-w' AND datname = current_database()" >/dev/null
}

on_int() {
	note "interrupted: stopping now; the unit in flight is rolled back"
	stop_flag true
	cancel_worker
}

on_term() {
	SIGNALS=$((SIGNALS + 1))
	if [ "$SIGNALS" -eq 1 ]; then
		note "stopping after the unit in flight (again, or Ctrl-C, to stop at once)"
		stop_flag true
	else
		on_int
	fi
}

# worker - call work() until it is done, stopped or fails; writes its final status to
# $RUN/worker.status
worker() {
	# the run's shell handles the signals; psql still cancels on a terminal's Ctrl-C
	trap '' INT TERM
	wk_total=0
	wk_failed=0
	wk_held=''
	wk_status=error
	while :; do
		if [ -e "$STOPFILE" ]; then
			wk_status=stop
			break
		fi
		if ! kill -0 "$MAIN_PID" 2>/dev/null; then
			wk_status=orphan
			break
		fi
		wk_res=$(psql_work -v VERBOSITY=verbose \
			-c "CALL net540_audit.work($DAYS, $BATCH, $BATCH_SECONDS, $MAX_M, $MAX_LAG, $REPLICAS)" \
			2>"$RUN/worker.last")
		wk_rc=$?
		cat "$RUN/worker.last" >>"$RUN/worker.err"
		if [ "$wk_rc" -ne 0 ]; then
			wk_state=$(sed -n 's/.*ERROR:  \([0-9A-Z]\{5\}\):.*/\1/p' "$RUN/worker.last" | sed -n '$p')
			case $wk_state in
				40001 | 40P01 | 55P03)
					note "$wk_state outside a unit; trying again in $HOLD s"
					sleep "$HOLD"
					continue
					;;
			esac
			note "the call failed or was cancelled (${wk_state:-no SQLSTATE}); see $RUN/worker.err"
			wk_status=error
			break
		fi
		IFS='|' read -r wk_n wk_status <<EOF
$wk_res
EOF
		is_number "$wk_n" || wk_n=0
		wk_total=$((wk_total + wk_n))
		case $wk_status in
			ok)
				[ -z "$wk_held" ] || note "going on"
				wk_held=''
				printf '%s %s units\n' "$(date -u +%H:%M:%SZ)" "$wk_total" >"$RUN/progress"
				sleep "$PAUSE"
				;;
			hold:*)
				[ "$wk_held" = "$wk_status" ] || note "$wk_status; trying again every $HOLD s"
				wk_held=$wk_status
				sleep "$HOLD"
				;;
			retry:*)
				note "a unit met ${wk_status#retry: }; rolled back, trying again in $HOLD s"
				sleep "$HOLD"
				;;
			failed:*)
				wk_failed=$((wk_failed + 1))
				note "FAILED: ${wk_status#failed: }; the stream is passed over, the pass goes on"
				;;
			error:*)
				note "STOPPED by ${wk_status#error: }; the unit was rolled back: put the cause right, then run again"
				break
				;;
			*)
				break
				;;
		esac
	done
	note "$wk_status after $wk_total units ($wk_failed streams failed)"
	printf '%s\n' "$wk_status" >"$RUN/worker.status"
}

cmd_run() {
	DAYS=92
	BATCH=100
	BATCH_SECONDS=30
	PAUSE=0.5
	MAX_M=5000
	MAX_LAG=1073741824
	REPLICAS=''
	HOLD=60
	STOPFILE=$OUTBASE/net540-audit-history.stop
	while getopts 'D:B:T:P:Q:L:r:H:k:' opt; do
		case $opt in
			D) DAYS=$OPTARG ;;
			B) BATCH=$OPTARG ;;
			T) BATCH_SECONDS=$OPTARG ;;
			P) PAUSE=$OPTARG ;;
			Q) MAX_M=$OPTARG ;;
			L) MAX_LAG=$OPTARG ;;
			r) REPLICAS=$OPTARG ;;
			H) HOLD=$OPTARG ;;
			k) STOPFILE=$OPTARG ;;
			*) usage ;;
		esac
	done
	shift $((OPTIND - 1))
	[ $# -eq 0 ] || usage
	for v in "$DAYS" "$BATCH" "$BATCH_SECONDS" "$MAX_M" "$MAX_LAG" "$HOLD" ${REPLICAS:+"$REPLICAS"}; do
		is_number "$v" || die "options -D -B -T -Q -L -r -H take a whole number"
	done
	is_decimal "$PAUSE" || die "-P takes a number of seconds"
	[ "$DAYS" -ge 1 ] && [ "$DAYS" -le 3660 ] || die "-D takes 1 to 3660 days"
	[ "$BATCH" -ge 1 ] && [ "$BATCH_SECONDS" -ge 1 ] || die "-B and -T must be at least 1"
	[ ! -e "$STOPFILE" ] || die "the stop file $STOPFILE exists: remove it to start"

	guard
	need_installed
	need_idle
	if [ -z "$REPLICAS" ]; then
		REPLICAS=$(psql_q -c "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'") \
			|| die "cannot read pg_stat_replication"
	fi
	# made only now, so a run refused leaves no empty directory
	RUN=$(new_dir "$OUTBASE/net540-audit-history-$(date -u +%Y%m%dT%H%M%SZ)") \
		|| die "cannot create a run directory in $OUTBASE"
	note "run: $DAYS days a unit; hold at $MAX_M monthly audits queued, $MAX_LAG bytes lag, $REPLICAS replicas; log in $RUN"
	psql_q -c "UPDATE net540_audit.control SET stop = false, changed = now()" >/dev/null \
		|| die "cannot clear the stop flag"
	SIGNALS=0
	MAIN_PID=$$
	trap on_int INT
	trap on_term TERM
	worker &
	r_pid=$!
	# watch for the stop file, and wait for the worker
	r_stopped=0
	while kill -0 "$r_pid" 2>/dev/null; do
		if [ "$r_stopped" -eq 0 ] && [ -e "$STOPFILE" ]; then
			note "stop file found: stopping after the unit in flight"
			stop_flag true
			r_stopped=1
		fi
		sleep 1
	done
	wait
	trap - INT TERM

	r_status=$(cat "$RUN/worker.status" 2>/dev/null || printf 'error')
	r_exit=3
	if [ "$r_status" = done ]; then
		r_exit=0
		r_failed=$(psql_q -c "SELECT count(*) FROM net540_audit.stream WHERE failed IS NOT NULL")
		if [ "${r_failed:-0}" != 0 ]; then
			note "FAILED: $r_failed streams were passed over (see status)"
			r_exit=1
		fi
	fi
	status_text | tee -a "$LOG" >&2
	note "run finished, exit status $r_exit"
	exit "$r_exit"
}

status_text() {
	table -c "
		SELECT count(*) AS streams
			, count(*) FILTER (WHERE done IS NOT NULL) AS done
			, count(*) FILTER (WHERE failed IS NOT NULL) AS failed
			, count(*) FILTER (WHERE done IS NULL AND failed IS NULL) AS left
			, sum(units) AS units, sum(days) AS days, sum(counted) AS counted
			, sum(changed) AS changed, sum(added) AS added_15m_rows, sum(months) AS months_queued
		FROM net540_audit.stream"
	st_failed=$(psql_q -c "SELECT count(*) FROM net540_audit.stream WHERE failed IS NOT NULL")
	if [ "${st_failed:-0}" != 0 ]; then
		printf '\n*** FAILED: %s streams passed over, their rows from pos on not done ***\n' "$st_failed"
		table -c "SELECT stream_id, pos, failed, failure FROM net540_audit.stream WHERE failed IS NOT NULL ORDER BY 1"
	fi
	# the pace lately, and the time the daily rows left would take at it (the rows left are
	# estimated from the table's statistics, less those done)
	printf '\nThe last hour:\n'
	table -c "
		WITH r AS (
			SELECT count(*) AS units, COALESCE(sum(days), 0) AS days, COALESCE(sum(changed), 0) AS changed
				, COALESCE(sum(months), 0) AS months
				, round((sum(ms) / NULLIF(sum(days), 0))::numeric, 3) AS ms_day
				, sum(days) * 3600 / NULLIF(extract(epoch FROM max(at) - min(at)), 0) AS rate
			FROM net540_audit.unit_log WHERE at > now() - INTERVAL 'PT1H'
		), l AS (
			SELECT GREATEST((
				SELECT COALESCE(sum(GREATEST(c.reltuples, 0)), 0)
				FROM pg_class c
				WHERE c.oid IN (SELECT format('%I.%I', ch.chunk_schema, ch.chunk_name)::regclass
					FROM timescaledb_information.chunks ch
					WHERE ch.hypertable_schema = 'solardatm' AND ch.hypertable_name = 'aud_datm_daily')
				) - (SELECT sum(days) FROM net540_audit.stream), 0) AS left_days
		)
		SELECT r.units, r.days, r.changed, r.months AS months_queued, r.ms_day
			, round(r.rate) AS days_an_hour, round(l.left_days) AS days_left_about
			, date_trunc('minute', l.left_days / NULLIF(r.rate, 0) * INTERVAL 'PT1H') AS left_in_about
		FROM r, l"
	printf '\nMonthly audits queued now: %s\n' \
		"$(psql_q -c "SELECT count(*) FROM solardatm.aud_stale_datm WHERE aud_kind = 'M'")"
}

cmd_status() {
	[ $# -eq 0 ] || usage
	guard standby
	need_installed
	status_text
}

cmd_check() {
	k_sample=0
	k_batch=20
	k_stopfile=$OUTBASE/net540-audit-history.stop
	while getopts 't:B:k:' opt; do
		case $opt in
			t) k_sample=$OPTARG ;;
			B) k_batch=$OPTARG ;;
			k) k_stopfile=$OPTARG ;;
			*) usage ;;
		esac
	done
	shift $((OPTIND - 1))
	[ $# -eq 0 ] || usage
	is_number "$k_sample" && is_number "$k_batch" || die "-t and -B take a whole number"
	[ "$k_batch" -ge 1 ] || die "-B must be at least 1"
	guard standby
	need_installed
	k_run=$(date -u +%Y%m%dT%H%M%SZ)
	k_streams=$OUTBASE/check-$k_run.streams
	k_out=$OUTBASE/check-$k_run.psv
	if [ "$k_sample" -gt 0 ]; then
		psql_read -c "SELECT s FROM net540_audit.audited_streams() s ORDER BY random() LIMIT $k_sample" >"$k_streams" \
			|| die "cannot list the streams"
	else
		psql_read -c "SELECT s FROM net540_audit.audited_streams() s" >"$k_streams" \
			|| die "cannot list the streams"
	fi
	k_total=$(sed -n '$=' "$k_streams")
	note "check: ${k_total:-0} streams, $k_batch to a statement; the streams that differ go to $k_out"
	printf 'stream_id|time_zone|days|counted|differ|stored|computed|first_differ|last_differ|months|months_differ\n' >"$k_out"
	k_done=0
	k_part=$OUTBASE/check-$k_run.part
	while [ "$k_done" -lt "${k_total:-0}" ]; do
		if [ -e "$k_stopfile" ]; then
			note "stop file found: the check stops after $k_done streams"
			rm -f "$k_part"
			exit 3
		fi
		k_ids=$(sed -n "$((k_done + 1)),$((k_done + k_batch))p" "$k_streams" | sed "s/.*/'&'/" | paste -sd, -)
		k_try=1
		while ! psql_read -c "SELECT * FROM net540_audit.check_streams(ARRAY[$k_ids]::uuid[])" >"$k_part" 2>"$k_part.err"; do
			# a standby cancels a statement in a conflict with recovery: try that batch again
			if [ "$k_try" -ge 5 ]; then
				cat "$k_part.err" >&2
				rm -f "$k_part" "$k_part.err"
				die "the check of streams $((k_done + 1)) to $((k_done + k_batch)) failed $k_try times"
			fi
			note "the check of streams $((k_done + 1)) to $((k_done + k_batch)) failed; trying again in 10 s ($(sed -n '1p' "$k_part.err"))"
			k_try=$((k_try + 1))
			sleep 10
		done
		awk -F'|' '$5 > 0 || $11 > 0' "$k_part" >>"$k_out"
		cat "$k_part" >>"$k_part.all"
		k_done=$((k_done + k_batch))
	done
	[ -e "$k_part.all" ] || : >"$k_part.all"
	k_sum=$(awk -F'|' '{ n++; d += $3; c += $4; x += $5; s += $6; p += $7; m += $10; mx += $11; if ($5 > 0 || $11 > 0) sd++ }
		END { printf "%d|%d|%d|%d|%d|%d|%d|%d|%d", n, d, c, x, s, p, m, mx, sd }' "$k_part.all")
	rm -f "$k_part" "$k_part.err" "$k_part.all" "$k_streams"
	IFS='|' read -r k_n k_days k_counted k_differ k_stored k_computed k_months k_mdiffer k_sdiffer <<EOF
$k_sum
EOF
	k_queued=$(psql_read -c "SELECT count(*) FROM solardatm.aud_stale_datm WHERE aud_kind = 'M'")
	printf 'streams checked:                      %s\n' "$k_n"
	printf 'daily audit rows:                     %s\n' "$k_days"
	printf '  of a day with hourly rows:          %s\n' "$k_counted"
	printf '  whose 15 minute count differs:      %s\n' "$k_differ"
	printf '  15 minute rows counted, stored:     %s\n' "$k_stored"
	printf '  15 minute rows counted, computed:   %s\n' "$k_computed"
	printf 'monthly audit rows:                   %s\n' "$k_months"
	printf '  whose 15 minute count differs:      %s\n' "$k_mdiffer"
	printf 'streams with a row that differs:      %s (listed in %s)\n' "$k_sdiffer" "$k_out"
	printf 'monthly audits queued now:            %s\n' "$k_queued"
	note "check: $k_differ daily and $k_mdiffer monthly rows differ, in $k_sdiffer of $k_n streams; $k_queued monthly audits queued"
	if [ "$k_differ" != 0 ] || [ "$k_mdiffer" != 0 ]; then
		exit 1
	fi
}

cmd_retry() {
	[ $# -eq 0 ] || usage
	guard
	need_installed
	need_idle
	t_n=$(psql_q -c "WITH u AS (UPDATE net540_audit.stream SET failed = NULL, failure = NULL
		WHERE failed IS NOT NULL RETURNING 1) SELECT count(*) FROM u") || die "retry failed"
	note "retry: $t_n failed streams to be done by the next run"
}

cmd_stop() {
	[ $# -eq 0 ] || usage
	stop_flag true || die "cannot set the stop flag (is net540_audit installed?)"
	note "asked the pass to stop"
}

cmd_drop() {
	d_force=0
	while getopts 'f' opt; do
		case $opt in
			f) d_force=1 ;;
			*) usage ;;
		esac
	done
	shift $((OPTIND - 1))
	[ $# -eq 0 ] || usage
	guard
	need_installed
	need_idle
	d_open=$(psql_q -c "SELECT count(*) || ' streams are not done (' || count(failed) || ' failed)'
		FROM net540_audit.stream WHERE done IS NULL") || die "cannot read net540_audit.stream"
	[ "${d_open%% *}" = 0 ] || [ "$d_force" -eq 1 ] || die "$d_open: -f to drop anyway"
	psql_q -c "DROP SCHEMA net540_audit CASCADE" || die "drop failed"
	note "dropped net540_audit"
}

case $CMD in
	install) cmd_install "$@" ;;
	run) cmd_run "$@" ;;
	check) cmd_check "$@" ;;
	status) cmd_status "$@" ;;
	retry) cmd_retry "$@" ;;
	stop) cmd_stop "$@" ;;
	drop) cmd_drop "$@" ;;
	*) usage ;;
esac
