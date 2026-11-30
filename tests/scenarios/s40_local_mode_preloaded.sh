#!/usr/bin/env bash
# s40: local mode on a PRELOADED server (main instance).  Pins the
# cross-deployment contract: mode=local is "never touches shared memory",
# identically on a preloaded and on a non-preloaded server (s43/s44).
#  - local arm: session A (mode=local, bar on) runs a paced query; B
#    negative-polls the view for A's pid every 0.2s while A's frames grow:
#    every poll is 0 rows, and no terminal row exists afterwards either
#    (nothing was ever claimed); A completes with the done frame
#  - control arm: session C with defaults runs the same query; B sees its
#    RUNNING row and then its terminal row (default shared behavior is
#    untouched)
#  - stale-row arm: a shared terminal row A left BEFORE switching to local
#    stays visible exactly as before -- untouched, and never 'running' --
#    while A's later local query runs (the last-terminal-row rule, unchanged)
#  - flip arm: A switches back (RESET mode); A's next query appears in B
#    (per-query snapshot: a mode change applies from the next tracked query)
#  - double-load arm: A LOADs the very file the instance preloads -- no
#    ERROR, and the session value survives (once-per-process _PG_init; a
#    second definition of the GUCs would ERROR)
source "$(dirname "$BASH_SOURCE")/../common.sh"

loglines() { [ -f "$PGDATA/server.log" ] && wc -l < "$PGDATA/server.log" || echo 0; }
LOGBASE=$(loglines)

# ~6s and ~3s wall-clock-paced queries (pg_sleep, machine-speed independent)
PQ="SELECT /* s40 */ count(*) FROM slow_outer s, LATERAL (SELECT pg_sleep(0.03), s.k + 1 AS v) sub"
PQS="SELECT /* s40 */ count(*) FROM slow_outer s, LATERAL (SELECT pg_sleep(0.015), s.k + 1 AS v) sub"

# poll_zero <count-sql> <a-err> <from-line> <timeout-s> <out>: negative poll.
# Runs <count-sql> (a query that must return 0) in a fresh session every
# 0.2s until the done frame of A's current query shows up in <a-err> past
# <from-line> (the query is over) or the timeout elapses; every count lands
# in <out>.  Bounded by construction, and paired with a liveness proof by
# the caller (A's frame count must grow across the same window).
poll_zero() {
  local sql="$1" aerr="$2" from="$3" tmo="$4" out="$5" waited=0
  : > "$out"
  while ! tail -n +"$((from + 1))" "$aerr" 2>/dev/null | grep -aq "100.0% done"; do
    q "$sql" >> "$out" 2>/dev/null
    sleep 0.2
    waited=$(awk -v w=$waited 'BEGIN{print w+0.2}')
    [ "$(awk -v w=$waited -v t=$tmo 'BEGIN{print (w>=t)?1:0}')" = "1" ] && break
  done
  q "$sql" >> "$out" 2>/dev/null
}

# zero_checks <label> <what must hold> <out> <a-err> <frames-before>
#            <min-frames>: the shared negative-poll verdict -- <what must
# hold> on every poll, and A's frames grew meanwhile.
zero_checks() {
  local label="$1" what="$2" out="$3" aerr="$4" f0="$5" minf="$6" polls nz frames
  polls=$(grep -c . "$out"); nz=$(grep -vc '^0$' "$out"); frames=$(bar_count "$aerr")
  echo "  info[$label]: polls=$polls nonzero=$nz frames=$frames"
  [ "$polls" -ge 10 ] && [ "$nz" = "0" ]
  check "$label: $what ($polls polls)" $? "nonzero=$nz"
  [ "$frames" -ge "$((f0 + minf))" ]
  check "$label: A's frames flowed during those polls (tracking provably active)" $? "frames=$frames"
}

# ---- local arm ----------------------------------------------------------------
# The switch comes FIRST: any tracked statement before it would run in the
# default shared mode and leave a terminal row for this pid (see the
# stale-row arm), which is not what this arm is about.
bg_open_split 9 s40a
sendq 9 "SET pg_query_progress.mode = local"
sendq 9 "SET pg_query_progress.bar = on"
sendq 9 "SELECT pg_backend_pid()"
wait_until "$(timeout_scale 10)" '[ -s "$WORKDIR/s40a.out" ]'
APID=$(head -1 "$WORKDIR/s40a.out")
[ -n "$APID" ]; check "local arm: got A's backend pid" $? "pid=${APID:-none}"

L0=$(grep -ac . "$WORKDIR/s40a.err"); F0=$(bar_count "$WORKDIR/s40a.err")
sendq 9 "$PQ"
poll_zero "SELECT count(*) FROM pg_query_progress WHERE pid = $APID" \
          "$WORKDIR/s40a.err" "$L0" "$(timeout_scale 60)" "$WORKDIR/s40.poll"
wait_until "$(timeout_scale 10)" '[ "$(tail -1 "$WORKDIR/s40a.out")" = "200" ]'
check "local arm: A's query completed with the correct result" $? "result=$(tail -1 "$WORKDIR/s40a.out")"
zero_checks "local arm" "no row for A in the view while its local query runs" \
            "$WORKDIR/s40.poll" "$WORKDIR/s40a.err" "$F0" 3

MONO=$(bar_monotonic "$WORKDIR/s40a.err")
[ "$MONO" = "0" ]; check "local arm: percent sequence monotonic" $? "violations=$MONO"
tail -n +"$((L0 + 1))" "$WORKDIR/s40a.err" | grep -a NOTICE | tail -1 | grep -q "100.0% done"
check "local arm: A completes with the '100.0% done' frame" $?

AFTER=$(q "SELECT count(*) FROM pg_query_progress WHERE pid = $APID")
[ "$AFTER" = "0" ]; check "local arm: no terminal row for A afterwards (slot never claimed)" $? "rows=$AFTER"

# ---- control arm: a default session is still fully visible ---------------------
# (own descriptor: session A stays open on 9 across this arm)
bg_open_split 8 s40c
sendq 8 "SELECT pg_backend_pid()"
wait_until "$(timeout_scale 10)" '[ -s "$WORKDIR/s40c.out" ]'
CPID=$(head -1 "$WORKDIR/s40c.out")
[ -n "$CPID" ]; check "control arm: got C's backend pid" $? "pid=${CPID:-none}"
sendq 8 "$PQ"
wait_until "$(timeout_scale 15)" "q \"SELECT 1 FROM pg_query_progress WHERE state='running' AND pid = $CPID\" | grep -q 1"
check "control arm: default session visible as running" $?
wait_until "$(timeout_scale 60)" "q \"SELECT 1 FROM pg_query_progress WHERE state='completed' AND pid = $CPID\" | grep -q 1"
check "control arm: default session ends in a terminal row" $?
CPROG=$(q "SELECT round(progress::numeric,6) FROM pg_query_progress WHERE pid = $CPID AND state='completed'")
[ "$CPROG" = "1.000000" ]; check "control arm: terminal progress == 1.0" $? "progress=${CPROG:-none}"
bg_close 8 s40c

# ---- stale-row arm: an older SHARED terminal row is left alone -----------------
# A last ran local, so RESET puts it back on the default (shared) for one
# throwaway statement, whose terminal row then stays visible.
sendq 9 "SET pg_query_progress.bar = off"
sendq 9 "RESET pg_query_progress.mode"
sendq 9 "SELECT /* s40old */ 1"
wait_until "$(timeout_scale 10)" "q \"SELECT 1 FROM pg_query_progress WHERE pid = $APID AND state='completed' AND query LIKE '%s40old%'\" | grep -q 1"
check "stale-row arm: A's shared statement left a terminal row" $?
STALE0=$(q "SELECT state, query, last_update FROM pg_query_progress WHERE pid = $APID")

# Now a local query in the same session: the old row is all B may ever see.
sendq 9 "SET pg_query_progress.mode = local"
sendq 9 "SET pg_query_progress.bar = on"
L0=$(grep -ac . "$WORKDIR/s40a.err"); F0=$(bar_count "$WORKDIR/s40a.err")
sendq 9 "$PQ"
poll_zero "SELECT count(*) FROM pg_query_progress WHERE pid = $APID AND NOT (state = 'completed' AND query LIKE '%s40old%')" \
          "$WORKDIR/s40a.err" "$L0" "$(timeout_scale 60)" "$WORKDIR/s40.stale"
wait_until "$(timeout_scale 10)" '[ "$(tail -1 "$WORKDIR/s40a.out")" = "200" ]'
check "stale-row arm: A's local query completed with the correct result" $? "result=$(tail -1 "$WORKDIR/s40a.out")"
zero_checks "stale-row arm" "only A's old shared terminal row is ever visible" \
            "$WORKDIR/s40.stale" "$WORKDIR/s40a.err" "$F0" 3
STALE1=$(q "SELECT state, query, last_update FROM pg_query_progress WHERE pid = $APID")
[ "$STALE1" = "$STALE0" ]
check "stale-row arm: the old shared terminal row is byte-for-byte untouched" $? "row=$STALE1"

# ---- flip arm: the mode applies from the next tracked query --------------------
sendq 9 "RESET pg_query_progress.mode"
sendq 9 "$PQS"
wait_until "$(timeout_scale 15)" "q \"SELECT 1 FROM pg_query_progress WHERE state='running' AND pid = $APID\" | grep -q 1"
check "flip arm: A's next query appears in the view after RESET mode" $?
wait_until "$(timeout_scale 60)" "q \"SELECT 1 FROM pg_query_progress WHERE state='completed' AND pid = $APID AND query LIKE '%s40%' AND query NOT LIKE '%s40old%'\" | grep -q 1"
check "flip arm: ... and ends in a terminal row of its own" $?
APROG=$(q "SELECT round(progress::numeric,6) FROM pg_query_progress WHERE pid = $APID AND state='completed'")
[ "$APROG" = "1.000000" ]; check "flip arm: terminal progress == 1.0" $? "progress=${APROG:-none}"

# ---- double-load arm: _PG_init runs once per process per file ------------------
sendq 9 "SET pg_query_progress.mode = local"
OUTN=$(wc -l < "$WORKDIR/s40a.out")
sendq 9 "LOAD '$PGQP_SO'"
sendq 9 "SHOW pg_query_progress.mode"
wait_until "$(timeout_scale 10)" "[ \$(wc -l < \"$WORKDIR/s40a.out\") -ge $((OUTN + 1)) ]"
SHOWM=$(tail -1 "$WORKDIR/s40a.out")
[ "$SHOWM" = "local" ]
check "double-load arm: repeat LOAD keeps the session value (SHOW mode)" $? "mode=$SHOWM"
DLERR=$(grep -c "ERROR" "$WORKDIR/s40a.err")
[ "$DLERR" = "0" ]; check "double-load arm: the repeat LOAD raised no error" $? "errors=$DLERR"
bg_close 9 s40a

# ---- pooled server-log guard ---------------------------------------------------
sleep 1
BAD=$(tail -n +"$((LOGBASE+1))" "$PGDATA/server.log" 2>/dev/null | grep -ci "terminated by signal\|segmentation\|PANIC" || true)
[ "$BAD" = "0" ]; check "server log delta: zero crash signals across local/shared switching" $? "bad_lines=${BAD:-0}"

finish_scenario
