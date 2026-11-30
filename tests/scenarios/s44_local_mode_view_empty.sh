#!/usr/bin/env bash
# s44: local mode is invisible across sessions, while tracking is provably
# active.  Own NON-preloaded cluster, two sessions (s12's bootstrap pattern).
#  - session A (fifo): LOAD, bar on, a paced query
#  - session B (fifo, one persistent session that never loads the library)
#    polls "SELECT count(*) FROM pg_query_progress WHERE pid = <A pid>" every
#    0.2s for >= 3s while A's stderr frame count keeps growing (the frames
#    are A's liveness proof): every poll must return 0
#  - A finishes with the done frame; the final view count is 0; B's own view
#    query warned exactly once in the whole session
source "$(dirname "$BASH_SOURCE")/../common.sh"

PGDATA44="$WORKDIR/s44cluster"
PORT44="$(free_port)"
rm -rf "$PGDATA44"
initdb -D "$PGDATA44" -U postgres --no-sync --auth=trust > /dev/null 2>&1
cat >> "$PGDATA44/postgresql.auto.conf" <<EOF
unix_socket_directories = '$PGDATA44'
EOF
pg_ctl -D "$PGDATA44" -o "-p $PORT44" -l "$PGDATA44/server.log" start -w > /dev/null 2>&1
check "non-preload cluster started" $?

CONN44=(-h "$PGDATA44" -p "$PORT44" -U postgres -d postgres)
# the sed | psql install path of the SQL script header.  psql reads stdin
# here, so only ON_ERROR_STOP turns an SQL error into a non-zero status.
sed "s|MODULE_PATHNAME|$PGQP_SO|g" "$PGQP_SRCROOT/pg_query_progress--1.0.sql" | psql "${CONN44[@]}" -X -q -v ON_ERROR_STOP=1 > /dev/null 2>&1
check "view installed" $?
psql "${CONN44[@]}" -X -q -v ON_ERROR_STOP=1 \
     -c "CREATE TABLE pace AS SELECT g AS k FROM generate_series(1, 200) g" > /dev/null 2>&1
check "pace table built" $?

# ~8s wall-clock-paced (pg_sleep), comfortably longer than the >= 3s window
PQ="SELECT /* s44 */ count(*) FROM pace s, LATERAL (SELECT pg_sleep(0.04), s.k + 1 AS v) sub"

# The fifo helpers of common.sh connect through the environment's PGHOST /
# PGPORT, i.e. the MAIN instance.  The two sessions here must reach this
# scenario's own cluster, so they are opened with the cluster's socket put in
# front of the helper (scoped to the call; the main variables are untouched).
s44_open() {                   # s44_open <fd> <name>
  PGHOST="$PGDATA44" PGPORT="$PORT44" bg_open_split "$1" "$2"
}

# ---- session B: the observer ------------------------------------------------------
s44_open 8 s44b

# ---- session A: the tracked one ----------------------------------------------------
s44_open 9 s44a
sendq 9 "LOAD '$PGQP_SO'"
sendq 9 "SHOW pg_query_progress.mode"
sendq 9 "SET pg_query_progress.bar = on"
sendq 9 "SELECT pg_backend_pid()"
wait_until "$(timeout_scale 10)" '[ "$(grep -ac . "$WORKDIR/s44a.out")" -ge 2 ]'
AMODE=$(head -1 "$WORKDIR/s44a.out"); APID=$(tail -1 "$WORKDIR/s44a.out")
[ "$AMODE" = "auto" ]
check "A: LOAD defines the GUC (mode = auto on a non-preloaded server)" $? "mode=$AMODE"
[ -n "$APID" ]; check "A: got A's backend pid" $? "pid=${APID:-none}"
F0=$(bar_count "$WORKDIR/s44a.err")
[ "$F0" = "0" ]
check "A: no frame before the query (the gate holds in local mode)" $? "frames=$F0"

# ---- concurrent poll: B every 0.2s while A runs -----------------------------------
sendq 9 "$PQ"
MAXPOLLS=$(( $(timeout_scale 60) * 5 ))
POLLS=0
while ! grep -aq "100.0% done" "$WORKDIR/s44a.err"; do
  sendq 8 "SELECT count(*) FROM pg_query_progress WHERE pid = $APID"
  POLLS=$((POLLS + 1))
  sleep 0.2
  [ "$POLLS" -ge "$MAXPOLLS" ] && break
done
sendq 8 "SELECT count(*) FROM pg_query_progress"       # final: the whole view
FINAL=1

# let both sessions drain what was sent, then collect
wait_until "$(timeout_scale 30)" '[ "$(grep -ac . "$WORKDIR/s44b.out")" -ge $((POLLS + FINAL)) ]'
BSEEN=$(grep -ac . "$WORKDIR/s44b.out")
wait_until "$(timeout_scale 30)" '[ "$(tail -1 "$WORKDIR/s44a.out")" = "200" ]'
bg_close 9 s44a
bg_close 8 s44b

# ---- verdicts -----------------------------------------------------------------------
FRAMES=$(bar_count "$WORKDIR/s44a.err")
echo "  info: polls=$POLLS answered=$BSEEN frames=$F0 -> $FRAMES"
[ "$BSEEN" -ge "$((POLLS + FINAL))" ]
check "B answered every poll (observer session alive throughout)" $? "sent=$((POLLS + FINAL)) answered=$BSEEN"

[ "$POLLS" -ge 15 ]                                    # >= 3s at one poll per 0.2s
check "B polled for >= 3s while A's query ran" $? "polls=$POLLS"
[ "$FRAMES" -ge "$((F0 + 3))" ]
check "A's frames kept growing during the polls (tracking provably active)" $? "frames=$F0 -> $FRAMES"

CPOLLS=$(head -n "$POLLS" "$WORKDIR/s44b.out")
NONZERO=$(echo "$CPOLLS" | grep -vc '^0$')
[ -n "$CPOLLS" ] && [ "$NONZERO" = "0" ]
check "every poll returns 0 rows for A's pid" $? "polls=$POLLS nonzero=$NONZERO"

bar_lastdone "$WORKDIR/s44a.err"; check "A finishes with the done frame" $?
AMONO=$(bar_monotonic "$WORKDIR/s44a.err")
[ "$AMONO" = "0" ]; check "A: percent sequence monotonic" $? "violations=$AMONO"
[ "$(tail -1 "$WORKDIR/s44a.out")" = "200" ]
check "A: query completed with the correct result" $? "result=$(tail -1 "$WORKDIR/s44a.out")"

LAST=$(tail -1 "$WORKDIR/s44b.out")
[ "$LAST" = "0" ]; check "final view count is 0" $? "count=$LAST"

BW=$(grep -ac "must be loaded via shared_preload_libraries" "$WORKDIR/s44b.err")
[ "$BW" = "1" ]
check "B's own view query warned exactly once in its session" $? "warnings=$BW"

BAD=$(grep -ci "terminated by signal\|segmentation\|PANIC" "$PGDATA44/server.log" || true)
[ "$BAD" = "0" ]; check "cluster log: zero crash signals" $? "bad_lines=${BAD:-0}"

pg_ctl -D "$PGDATA44" stop -m fast > /dev/null 2>&1
rm -rf "$PGDATA44"
finish_scenario
