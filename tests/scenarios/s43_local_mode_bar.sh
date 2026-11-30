#!/usr/bin/env bash
# s43: the full bar contract in local mode, on a NON-preloaded cluster
# (s12's bootstrap pattern).  No shared memory exists here: mode=auto
# resolves to local, and the in-session bar is the readout.
#  - arm A (default auto): LOAD; SHOW mode = auto (the GUC is defined on the
#    non-preload load path); bar on; paced ~8s query (docker-demo shape) ->
#    frames >= 2, percent monotonic, last frame "100.0% done", stdout carries
#    no bar bytes, first frame query-elapsed in [gate, gate+0.5s] with one
#    guarded re-measure (s13 semantics)
#  - arm B (mode=shared, a fresh superuser session, same cluster, same
#    statement): zero frames (differential pin: only the mode differs) plus
#    the one-time "requires shared_preload_libraries" WARNING exactly once;
#    the view still warns once and returns 0 rows, as in s12
#  - arm C (session_preload_libraries at session start): no LOAD at all --
#    the GUCs exist from the session's first statement and the bar renders
#  - arm D (error / cancel / cursor paths, the local-mode counterparts of
#    s02 / s01 / s04): the slot is a backend-private mirror here, so the
#    session itself is the readout --
#      runtime error: tracked until the error, no terminal frame on the
#        failed path, next query of the session tracked again
#      cancel from another session: same contract
#      cursor closed before EOF: terminal frame "terminated at" the TRUE
#        progress (40 of 200 rows = 20%), never a false 100%
#      cleanup: the tracking context is back at its resting size after each
#        interrupted query, and after 50 further local queries (the mirror
#        is freed with the entry, nothing accumulates)
source "$(dirname "$BASH_SOURCE")/../common.sh"

PGDATA43="$WORKDIR/s43cluster"
PORT43="$(free_port)"
rm -rf "$PGDATA43"
initdb -D "$PGDATA43" -U postgres --no-sync --auth=trust > /dev/null 2>&1
cat >> "$PGDATA43/postgresql.auto.conf" <<EOF
unix_socket_directories = '$PGDATA43'
EOF
pg_ctl -D "$PGDATA43" -o "-p $PORT43" -l "$PGDATA43/server.log" start -w > /dev/null 2>&1
check "non-preload cluster started" $?

CONN43=(-h "$PGDATA43" -p "$PORT43" -U postgres -d postgres)
# the sed | psql install path of the SQL script header.  psql reads stdin
# here, so only ON_ERROR_STOP turns an SQL error into a non-zero status.
sed "s|MODULE_PATHNAME|$PGQP_SO|g" "$PGQP_SRCROOT/pg_query_progress--1.0.sql" | psql "${CONN43[@]}" -X -q -v ON_ERROR_STOP=1 > /dev/null 2>&1
check "view installed" $?
# pacing driver of the README demo query: 200 rows x 40ms ~= 8s on any
# hardware.  Analyzed, so arm D's cursor reads plan_rows = 200 exactly.
psql "${CONN43[@]}" -X -q -v ON_ERROR_STOP=1 \
     -c "CREATE TABLE pace AS SELECT g AS k FROM generate_series(1, 200) g" \
     -c "ANALYZE pace" > /dev/null 2>&1
check "pace table built and analyzed" $?

PQ="SELECT count(*) FROM pace s, LATERAL (SELECT pg_sleep(0.04), s.k + 1 AS v) sub"

# run_arm <tag> <env-assignment|-> <psql args...>: one session against the
# cluster; stdout / stderr land in s43.<tag>.{out,err}
run_arm() {
  local tag="$1" envv="$2"; shift 2
  : > "$WORKDIR/s43.$tag.out"; : > "$WORKDIR/s43.$tag.err"
  if [ "$envv" = "-" ]; then
    psql "${CONN43[@]}" -X -q -At "$@" > "$WORKDIR/s43.$tag.out" 2> "$WORKDIR/s43.$tag.err"
  else
    env "$envv" psql "${CONN43[@]}" -X -q -At "$@" > "$WORKDIR/s43.$tag.out" 2> "$WORKDIR/s43.$tag.err"
  fi
}

# ---- arm A: LOAD, default auto ---------------------------------------------------
run_arm a - -c "LOAD '$PGQP_SO'" -c "SHOW pg_query_progress.mode" \
           -c "SET pg_query_progress.bar = on" -c "$PQ"
[ "$(head -1 "$WORKDIR/s43.a.out")" = "auto" ]
check "arm A: SHOW mode = auto after a plain LOAD (GUC defined on the non-preload path)" \
      $? "mode=$(head -1 "$WORKDIR/s43.a.out")"

# one guarded re-measure (s13 semantics): a loaded runner can push the
# first-frame window without any extension fault -> retry once, judge that
# capture.  (The awk test succeeds when the reading is OUTSIDE the window.)
TAG=a
FFE=$(bar_first_elapsed "$WORKDIR/s43.a.err")
if [ -z "$FFE" ] || awk -v e="$FFE" 'BEGIN{exit (e<0.5||e>1.0)?0:1}'; then
  echo "  info: first-frame window missed (elapsed=${FFE:-none}s); re-measuring once"
  TAG=a2
  run_arm "$TAG" - -c "LOAD '$PGQP_SO'" -c "SET pg_query_progress.bar = on" -c "$PQ"
  FFE=$(bar_first_elapsed "$WORKDIR/s43.$TAG.err")
fi
AERR="$WORKDIR/s43.$TAG.err"; AOUT="$WORKDIR/s43.$TAG.out"
FRAMES=$(bar_count "$AERR")
echo "  info: arm A frames=$FRAMES first-frame-elapsed=${FFE}s"

[ "$FRAMES" -ge 2 ]; check "arm A: frames emitted" $? "frames=$FRAMES"
AMONO=$(bar_monotonic "$AERR")
[ "$AMONO" = "0" ]; check "arm A: percent sequence monotonic" $? "violations=$AMONO"
bar_lastdone "$AERR"; check "arm A: last frame is '100.0% done'" $?
bar_clean_stdout "$AOUT"; check "arm A: stdout carries no bar bytes" $? "stdout=$(tr '\n' ' ' < "$AOUT" | cut -c1-40)"
awk -v e="$FFE" 'BEGIN{exit (e>=0.5 && e<=1.0)?0:1}'
check "arm A: first frame query-elapsed in [gate, gate+0.5s] (=0.5-1.0s)" $? "elapsed=${FFE}s"
[ "$(tail -1 "$AOUT")" = "200" ]; check "arm A: query completed with the correct result" $? "result=$(tail -1 "$AOUT")"

# ---- arm B: mode=shared without shared memory (inert) -----------------------------
run_arm b - -c "LOAD '$PGQP_SO'" -c "SET pg_query_progress.mode = shared" \
           -c "SET pg_query_progress.bar = on" -c "$PQ" \
           -c "SELECT count(*) FROM pg_query_progress"
BERR="$WORKDIR/s43.b.err"; BOUT="$WORKDIR/s43.b.out"
BFR=$(bar_count "$BERR")
[ "$BFR" = "0" ]
check "arm B: zero frames for the identical statement (only the mode differs)" $? "frames=$BFR"
BW=$(grep -ac "mode=shared requires shared_preload_libraries" "$BERR")
[ "$BW" = "1" ]
check "arm B: the one-time 'requires shared_preload_libraries' WARNING fires exactly once" $? "count=$BW"
[ "$(tail -2 "$BOUT" | head -1)" = "200" ]
check "arm B: the statement itself still runs to completion (untracked, not refused)" $? "result=$(tail -2 "$BOUT" | head -1)"
VW=$(grep -ac "must be loaded via shared_preload_libraries" "$BERR")
[ "$VW" = "1" ] && [ "$(tail -1 "$BOUT")" = "0" ]
check "arm B: the view still warns once and returns 0 rows (as s12)" $? "warnings=$VW rows=$(tail -1 "$BOUT")"
DETAIL=$(grep -ac "This session is not tracking queries" "$BERR")
HINT=$(grep -ac "Use mode=auto (or local) for session-local tracking without a restart" "$BERR")
[ "$DETAIL" = "1" ] && [ "$HINT" = "1" ]
check "arm B: the WARNING carries its DETAIL and HINT" $? "detail=$DETAIL hint=$HINT"

# ---- arm C: session_preload_libraries at session start ---------------------------
run_arm c "PGOPTIONS=-c session_preload_libraries=$PGQP_SO" \
         -c "SHOW pg_query_progress.mode" -c "SET pg_query_progress.bar = on" -c "$PQ"
CERR="$WORKDIR/s43.c.err"; COUT="$WORKDIR/s43.c.out"
[ "$(head -1 "$COUT")" = "auto" ]
check "arm C: GUCs exist from the session's first statement (mode=auto, no LOAD)" $? "mode=$(head -1 "$COUT")"
CFR=$(bar_count "$CERR")
[ "$CFR" -ge 2 ]
check "arm C: the local bar renders with no LOAD at all" $? "frames=$CFR"
CMONO=$(bar_monotonic "$CERR")
[ "$CMONO" = "0" ]; check "arm C: percent sequence monotonic" $? "violations=$CMONO"
bar_lastdone "$CERR"; check "arm C: last frame is '100.0% done'" $?
[ "$(tail -1 "$COUT")" = "200" ]; check "arm C: query completed with the correct result" $? "result=$(tail -1 "$COUT")"

# ---- arm D: error / cancel / cursor paths in local mode --------------------------
# The fifo helpers connect through the environment's PGHOST/PGPORT (the MAIN
# instance); this session must reach the cluster of this scenario.
s43_open() { PGHOST="$PGDATA43" PGPORT="$PORT43" bg_open_split "$1" "$2"; }
DOUT="$WORKDIR/s43d.out"; DERR="$WORKDIR/s43d.err"
LN=0
sd() { LN=$((LN + 1)); sendq "$@"; }           # one statement = one input line
frames_at() { grep -a ":$1: NOTICE" "$DERR"; }  # psql attributes a frame to the
                                               # input line of its statement
out_line() {                   # out_line <n>: the session's n-th stdout line
  wait_until "$(timeout_scale 30)" "[ \$(grep -ac . \"$DOUT\") -ge $1 ]"
  sed -n "${1}p" "$DOUT"
}
# ctx_bytes: used bytes of the tracking context, read from inside the
# session (resting size plus the reading query's own in-flight entry and
# mirror); the reading is left in CTXV.  Every read is its own marked line,
# so nothing else the session prints can be mistaken for it.  It must be
# called directly, never in $(...): the reading is a statement too, and a
# subshell would advance LN without the caller seeing it -- which would
# shift every later line attribution.
CTXQ="SELECT 'ctx|' || used_bytes FROM pg_backend_memory_contexts WHERE name = 'pg_query_progress'"
ctx_bytes() {
  local n; n=$(grep -ac '^ctx|' "$DOUT")
  sd 9 "$CTXQ"
  wait_until "$(timeout_scale 30)" "[ \$(grep -ac '^ctx|' \"$DOUT\") -ge $((n + 1)) ]"
  CTXV=$(grep -a '^ctx|' "$DOUT" | tail -n 1 | sed 's/^ctx|//')
}
terminal_frame_at() { frames_at "$1" | grep -q "100.0% done\|terminated at"; }
# tracked_again <line> <sub-arm>: the statement sent at input line <line>
# (PQS) must render frames and end in its done frame: the session tracks
# again
tracked_again() {
  local l="$1" n
  wait_until "$(timeout_scale 30)" "grep -a \":$l: NOTICE\" \"$DERR\" | grep -q '100.0% done'"
  n=$(frames_at "$l" | grep -c NOTICE)
  [ "$n" -ge 2 ] && frames_at "$l" | tail -1 | grep -q "100.0% done"
  check "arm D/$2: the session's next query is tracked again (frames + done frame)" $? "frames=$n"
}
SETTLE="$(awk -v t="$PGQP_TOLERANCE" 'BEGIN{print 0.5*t}')"

# a single-node plan over pace (one pg_sleep per row): progress is exactly
# rows fetched / 200, so "true progress" is an exact number
CURQ="SELECT s.k, pg_sleep(0.02) FROM pace s"
FETCHED=40                        # of 200 rows -> 20%
PQS="SELECT count(*) FROM pace s, LATERAL (SELECT pg_sleep(0.015), s.k + 1 AS v) sub"

s43_open 9 s43d
sd 9 "LOAD '$PGQP_SO'"
sd 9 "SET pg_query_progress.bar = on"
sd 9 "SET pg_query_progress.bar_ansi = off"     # plain frames: easy to attribute
sd 9 "SELECT pg_backend_pid()"
out_line 1 > /dev/null
DPID=$(sed -n '1p' "$DOUT")
[ -n "$DPID" ]; check "arm D: got the session's backend pid" $? "pid=${DPID:-none}"
sd 9 "SELECT count(*) FROM generate_series(1, 100000)"      # warm-up: creates the context
ctx_bytes; B0="$CTXV"
[ -n "$B0" ]; check "arm D: the tracking context exists after a warm-up query" $? "used_bytes=$B0"

# ---- D/err: runtime error inside a tracked query (s02's shape) -------------------
L=$((LN + 1))
sd 9 "SELECT count(v) FROM pace s, LATERAL (SELECT pg_sleep(0.02), 1/(s.k-60) AS v) sub"
wait_until "$(timeout_scale 60)" 'grep -aq "division by zero" "$DERR"'
grep -aq "division by zero" "$DERR"
check "arm D/error: the runtime error reaches the client unchanged" $?
N=$(frames_at "$L" | grep -c NOTICE)
[ "$N" -ge 1 ]
check "arm D/error: the query was tracked until the error (frames flowed)" $? "frames=$N"
sleep "$SETTLE"
! terminal_frame_at "$L"
check "arm D/error: no terminal frame on the failed path (the ERROR is the feedback)" $?
ctx_bytes; BE="$CTXV"
[ "$BE" = "$B0" ]
check "arm D/error: cleanup -- tracking context back at its resting size" $? "used_bytes=$BE resting=$B0"
L=$((LN + 1)); sd 9 "$PQS"; tracked_again "$L" "error"

# ---- D/cancel: cancelled from another session (s01's shape) ----------------------
L=$((LN + 1))
sd 9 "SELECT count(*) FROM pace s, LATERAL (SELECT pg_sleep(0.03), s.k + 1 AS v) sub"
wait_until "$(timeout_scale 60)" "[ \$(frames_at $L | grep -c NOTICE) -ge 2 ]"
N=$(frames_at "$L" | grep -c NOTICE)
[ "$N" -ge 2 ]
check "arm D/cancel: the query is provably tracked when the cancel lands" $? "frames=$N"
CANCEL=$(psql "${CONN43[@]}" -X -At -c "SELECT pg_cancel_backend($DPID)")
[ "$CANCEL" = "t" ]
check "arm D/cancel: cancelled from another session" $? "pg_cancel_backend=$CANCEL"
wait_until "$(timeout_scale 60)" 'grep -aq "canceling statement due to user request" "$DERR"'
grep -aq "canceling statement due to user request" "$DERR"
check "arm D/cancel: the cancel reaches the client as the usual ERROR" $?
sleep "$SETTLE"
! terminal_frame_at "$L"
check "arm D/cancel: no terminal frame on the cancelled path" $?
ctx_bytes; BC="$CTXV"
[ "$BC" = "$B0" ]
check "arm D/cancel: cleanup -- tracking context back at its resting size" $? "used_bytes=$BC resting=$B0"
L=$((LN + 1)); sd 9 "$PQS"; tracked_again "$L" "cancel"

# ---- D/cursor: closed before EOF (s04's shape) ------------------------------------
sd 9 "BEGIN"
sd 9 "DECLARE c43 CURSOR FOR $CURQ"
L=$((LN + 1)); sd 9 "FETCH $FETCHED FROM c43"; LF="$L"
LC=$((LN + 1)); sd 9 "CLOSE c43"
sd 9 "COMMIT"
wait_until "$(timeout_scale 60)" "[ \$(frames_at $LC | grep -c NOTICE) -ge 1 ]"
sleep "$SETTLE"
N=$(frames_at "$LF" | grep -c NOTICE)
[ "$N" -ge 1 ]
check "arm D/cursor: the open cursor is tracked while it is fetched (frames flowed)" $? "frames=$N"
TERM=$(frames_at "$LC")
N=$(printf '%s\n' "$TERM" | grep -c NOTICE)
[ "$N" = "1" ]
check "arm D/cursor: CLOSE emits exactly one terminal frame" $? "frames=$N"
PCT=$(printf '%s\n' "$TERM" | sed -n 's/.*terminated at \([0-9.]*\)%.*/\1/p' | tail -1)
[ -n "$PCT" ]
check "arm D/cursor: it is a 'terminated at' frame, not a false '100.0% done'" $? "frame=$(printf '%s\n' "$TERM" | sed 's/^psql:[^ ]* //')"
awk -v p="$PCT" 'BEGIN{exit (p>=19.5 && p<=20.5)?0:1}'
check "arm D/cursor: ... at the TRUE progress ($FETCHED of 200 rows = 20%)" $? "terminated_at=${PCT}%"
IMAX=$(frames_at "$LF" | sed -n 's/.*\] \([0-9.]*\)%.*/\1/p' | sort -n | tail -1)
awk -v i="$IMAX" -v t="$PCT" 'BEGIN{exit (i<=t)?0:1}'
check "arm D/cursor: the terminal progress does not fall below the last frame" $? "last_fetch_frame=${IMAX}% terminal=${PCT}%"

# ---- D/cleanup: no growth across many local queries ------------------------------
ctx_bytes; BK="$CTXV"
[ "$BK" = "$B0" ]
check "arm D/cleanup: context at its resting size after the cursor" $? "used_bytes=$BK resting=$B0"
for i in $(seq 1 50); do sendq 9 "SELECT count(*) FROM generate_series(1, 100000)"; done
ctx_bytes; BN="$CTXV"
[ "$BN" = "$B0" ]
check "arm D/cleanup: no context growth across 50 further local queries (mirror freed with the entry)" $? \
      "used_bytes=$BN resting=$B0"
bg_close 9 s43d

# ---- cluster health --------------------------------------------------------------
BAD=$(grep -ci "terminated by signal\|segmentation\|PANIC" "$PGDATA43/server.log" || true)
[ "$BAD" = "0" ]; check "cluster log: zero crash signals across all arms" $? "bad_lines=${BAD:-0}"
# arm D raises two errors by design (its own division by zero and cancel)
SEV=$(grep -i "ERROR" "$PGDATA43/server.log" | grep -vc "division by zero\|canceling statement due to user request" || true)
[ "$SEV" = "0" ]
check "cluster log: zero errors other than arm D's two planned ones" $? "error_lines=${SEV:-0}"

pg_ctl -D "$PGDATA43" stop -m fast > /dev/null 2>&1
rm -rf "$PGDATA43"
finish_scenario
