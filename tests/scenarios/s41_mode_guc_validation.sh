#!/usr/bin/env bash
# s41: the pg_query_progress.mode GUC -- validation, per-query snapshot and
# the SUSET tier (main instance, preloaded).
#  - surface: SHOW = auto; pg_settings has exactly one row for the GUC, with
#    enumvals {auto,shared,local} at context 'superuser'
#  - validation: an invalid value is rejected; set/reset round-trips through
#    shared and local back to auto
#  - mid-query arm, config-file vector (a session cannot SET while its own
#    query runs, and a session-level SET would outrank the file anyway): B
#    moves the file to mode=local and reloads BEFORE A connects, so A's value
#    is file-sourced; mid-query B moves the file to shared and reloads.  A's
#    current query must stay out of the view all the way to its done frame;
#    A's next statement must appear (a backend applies a reload at a command
#    boundary, never mid-query)
#  - mid-query arm, in-query vector: that arm cannot tell "the entry kept
#    its ExecutorStart mode" from "the variable never moved under the query"
#    -- SET and SIGHUP both land at a command boundary.  set_config() called
#    by the statement itself does move the variable under the running query.
#    Both directions: local->shared stays invisible for the whole query and
#    the next statement is visible; shared->local is visible for the whole
#    query and the next statement is not.  (set_config() is parallel-unsafe,
#    so these statements are serial.)
#  - SUSET arms: ALTER ROLE ... SET mode pins the value for a non-superuser
#    at login (the admin-enablement path), and that role cannot SET mode
#    itself (permission denied) -- no one-SET monitoring-evasion switch
# Cleanup restores the file setting so later scenarios see the default, on
# every exit path.
source "$(dirname "$BASH_SOURCE")/../common.sh"

# Whatever happens below, never leave a file-level mode setting behind on the
# shared instance (it would silently switch every later scenario to local):
# the config reset is chained in front of common.sh's cleanup.
s41_cleanup() {
  q "ALTER SYSTEM RESET pg_query_progress.mode" > /dev/null 2>&1
  q "SELECT pg_reload_conf()" > /dev/null 2>&1
  cleanup_common
}
trap s41_cleanup EXIT

# ---- 1. GUC surface -------------------------------------------------------------
DEF=$(q "SHOW pg_query_progress.mode")
[ "$DEF" = "auto" ]; check "SHOW pg_query_progress.mode defaults to auto" $? "mode=$DEF"
# one line == exactly one row (pg_settings is a set-returning view: no aggregates)
SURF=$(psql -X -At -F '|' -c "SELECT enumvals::text, context FROM pg_settings WHERE name = 'pg_query_progress.mode'" 2>&1)
[ "$SURF" = "{auto,shared,local}|superuser" ]
check "pg_settings: exactly one row, enumvals {auto,shared,local}, context superuser" $? "got=$SURF"

# ---- 2. value validation --------------------------------------------------------
psql -X -At -v ON_ERROR_STOP=1 -c "SET pg_query_progress.mode = 'bogus'" \
     > /dev/null 2> "$WORKDIR/s41.bogus.err"
BRC=$?
grep -q 'invalid value for parameter "pg_query_progress.mode"' "$WORKDIR/s41.bogus.err" && [ "$BRC" != "0" ]
check "invalid value rejected with 'invalid value for parameter' (psql rc != 0)" $? "rc=$BRC"
RT=$(psql -X -q -At -v ON_ERROR_STOP=1 \
       -c "SET pg_query_progress.mode = shared" -c "SHOW pg_query_progress.mode" \
       -c "SET pg_query_progress.mode = local" -c "SHOW pg_query_progress.mode" \
       -c "RESET pg_query_progress.mode" -c "SHOW pg_query_progress.mode" 2>&1 | tr '\n' ' ')
[ "$RT" = "shared local auto " ]
check "set/reset round-trip: shared -> local -> RESET -> auto" $? "got=[$RT]"

# ---- 3. mid-query arm: the config-file vector -----------------------------------
# pg_settings spells the file source 'configuration file'
MODEQ="SELECT current_setting('pg_query_progress.mode') || '|' || (SELECT source FROM pg_settings WHERE name = 'pg_query_progress.mode')"
# ~10s while the flip lands, ~3s to be observed as the next statement
PQM="SELECT /* s41 */ count(*) FROM slow_outer s, LATERAL (SELECT pg_sleep(0.05), s.k + 1 AS v) sub"
PQS="SELECT /* s41 */ count(*) FROM slow_outer s, LATERAL (SELECT pg_sleep(0.015), s.k + 1 AS v) sub"

q "ALTER SYSTEM RESET pg_query_progress.mode" > /dev/null      # no leftover from an earlier run
q "ALTER SYSTEM SET pg_query_progress.mode = 'local'" > /dev/null
q "SELECT pg_reload_conf()" > /dev/null

bg_open_split 9 s41a
sendq 9 "$MODEQ"
sendq 9 "SET pg_query_progress.bar = on"
wait_until "$(timeout_scale 10)" '[ -s "$WORKDIR/s41a.out" ]'
AM0=$(head -1 "$WORKDIR/s41a.out"); APID=""
[ "$AM0" = "local|configuration file" ]
check "mid-query arm: A starts with the file-sourced value (local, no session SET)" $? "got=$AM0"
sendq 9 "SELECT pg_backend_pid()"
wait_until "$(timeout_scale 10)" '[ "$(wc -l < "$WORKDIR/s41a.out")" -ge 2 ]'
APID=$(tail -1 "$WORKDIR/s41a.out")
[ -n "$APID" ]; check "mid-query arm: got A's backend pid" $? "pid=${APID:-none}"

# A's current query, under the local snapshot
L0=$(grep -ac . "$WORKDIR/s41a.err")
sendq 9 "$PQM"
: > "$WORKDIR/s41.poll"
waited=0
while [ "$(tail -n +"$((L0 + 1))" "$WORKDIR/s41a.err" | grep -ac NOTICE)" -lt 3 ]; do
  q "SELECT count(*) FROM pg_query_progress WHERE pid = $APID" >> "$WORKDIR/s41.poll" 2>/dev/null
  sleep 0.2
  waited=$(awk -v w=$waited 'BEGIN{print w+0.2}')
  [ "$(awk -v w=$waited -v t="$(timeout_scale 30)" 'BEGIN{print (w>=t)?1:0}')" = "1" ] && break
done
NFR=$(tail -n +"$((L0 + 1))" "$WORKDIR/s41a.err" | grep -ac NOTICE)
[ "$NFR" -ge 3 ]; check "mid-query arm: A's query is provably running before the flip (frames flowing)" $? "frames=$NFR"

# the flip: file -> shared, reloaded while A's query is still in flight
q "ALTER SYSTEM SET pg_query_progress.mode = 'shared'" > /dev/null
q "SELECT pg_reload_conf()" > /dev/null
FLIPAT=$(grep -ac NOTICE "$WORKDIR/s41a.err")

# keep polling to the end of the query
waited=0
while ! tail -n +"$((L0 + 1))" "$WORKDIR/s41a.err" | grep -aq "100.0% done"; do
  q "SELECT count(*) FROM pg_query_progress WHERE pid = $APID" >> "$WORKDIR/s41.poll" 2>/dev/null
  sleep 0.2
  waited=$(awk -v w=$waited 'BEGIN{print w+0.2}')
  [ "$(awk -v w=$waited -v t="$(timeout_scale 90)" 'BEGIN{print (w>=t)?1:0}')" = "1" ] && break
done
q "SELECT count(*) FROM pg_query_progress WHERE pid = $APID" >> "$WORKDIR/s41.poll" 2>/dev/null

wait_until "$(timeout_scale 10)" '[ "$(tail -1 "$WORKDIR/s41a.out")" = "200" ]'
check "mid-query arm: A's query completed with the correct result" $? "result=$(tail -1 "$WORKDIR/s41a.out")"
POLLS=$(grep -c . "$WORKDIR/s41.poll"); NZ=$(grep -vc '^0$' "$WORKDIR/s41.poll")
ENDFR=$(tail -n +"$((L0 + 1))" "$WORKDIR/s41a.err" | grep -ac NOTICE)
echo "  info[mid-query]: polls=$POLLS frames_before_flip=$FLIPAT frames_at_end=$ENDFR"
[ "$POLLS" -ge 10 ] && [ "$NZ" = "0" ]
check "mid-query arm: the running query NEVER appears in the view, across the flip ($POLLS polls)" $? "nonzero=$NZ"
[ "$ENDFR" -ge "$((FLIPAT + 2))" ]
check "mid-query arm: frames keep flowing after the flip (query undisturbed)" $? "frames=$FLIPAT -> $ENDFR"
tail -n +"$((L0 + 1))" "$WORKDIR/s41a.err" | grep -a NOTICE | tail -1 | grep -q "100.0% done"
check "mid-query arm: terminal done frame" $?

# A's NEXT statement: the reload was applied at the command boundary
OUTN=$(wc -l < "$WORKDIR/s41a.out")
sendq 9 "$MODEQ"
wait_until "$(timeout_scale 10)" "[ \$(wc -l < \"$WORKDIR/s41a.out\") -ge $((OUTN + 1)) ]"
AM1=$(tail -1 "$WORKDIR/s41a.out")
[ "$AM1" = "shared|configuration file" ]
check "mid-query arm: after the query, A's session has picked up the reloaded value (shared)" $? "got=$AM1"
# that mode-reading SELECT was literally A's next statement: tracked in
# shared mode, i.e. the reload had been applied at the command boundary
# before it ran
NEXT=$(q "SELECT count(*) FROM pg_query_progress WHERE pid = $APID AND state='completed' AND query LIKE '%current_setting%'")
[ "$NEXT" = "1" ]
check "mid-query arm: A's literal next statement was tracked in the view (reload applied at the command boundary)" $? "rows=$NEXT"
sendq 9 "$PQS"
wait_until "$(timeout_scale 15)" "q \"SELECT 1 FROM pg_query_progress WHERE state='running' AND pid = $APID\" | grep -q 1"
check "mid-query arm: A's NEXT statement appears in the view" $?
wait_until "$(timeout_scale 60)" "q \"SELECT 1 FROM pg_query_progress WHERE state='completed' AND pid = $APID\" | grep -q 1"
check "mid-query arm: ... and ends in a terminal row" $?
bg_close 9 s41a

q "ALTER SYSTEM RESET pg_query_progress.mode" > /dev/null
q "SELECT pg_reload_conf()" > /dev/null
POST=$(q "SELECT setting || '|' || source FROM pg_settings WHERE name = 'pg_query_progress.mode'")
[ "$POST" = "auto|default" ]
check "cleanup: file setting removed, mode back to its default" $? "got=$POST"

# ---- 3b. mid-query arm: the in-query vector (set_config) ------------------------
# The one-time filter is evaluated when the statement starts running, i.e.
# after its ExecutorStart has already snapshotted the mode.
FLIP="FROM slow_outer s, LATERAL (SELECT pg_sleep(0.02), s.k + 1 AS v) sub WHERE (SELECT set_config('pg_query_progress.mode', '%s', false)) = '%s'"
FLIP_SH=$(printf "SELECT /* s41flip */ count(*) $FLIP" shared shared)
FLIP_LO=$(printf "SELECT /* s41flip */ count(*) $FLIP" local local)
bg_open_split 9 s41b
sendq 9 "SET pg_query_progress.mode = local"
sendq 9 "SET pg_query_progress.bar = on"
sendq 9 "SELECT pg_backend_pid()"
wait_until "$(timeout_scale 10)" '[ -s "$WORKDIR/s41b.out" ]'
BERR="$WORKDIR/s41b.err"; BOUT="$WORKDIR/s41b.out"
BPID=$(head -1 "$BOUT")
[ -n "$BPID" ]; check "in-query arm: got B's backend pid" $? "pid=${BPID:-none}"

# poll_til_done <count-sql> <out>: <count-sql> in a fresh session every 0.2s
# until the done frame of the statement B is running now shows up past L0
# (the err lines counted before it was sent), plus one last look
poll_til_done() {
  local sql="$1" out="$2" waited=0
  : > "$out"
  while ! tail -n +"$((L0 + 1))" "$BERR" | grep -aq "100.0% done"; do
    q "$sql" >> "$out" 2>/dev/null
    sleep 0.2
    waited=$(awk -v w=$waited 'BEGIN{print w+0.2}')
    [ "$(awk -v w=$waited -v t="$(timeout_scale 60)" 'BEGIN{print (w>=t)?1:0}')" = "1" ] && break
  done
  q "$sql" >> "$out" 2>/dev/null
}
outline() {                    # outline <n>: B's n-th stdout line
  wait_until "$(timeout_scale 30)" "[ \$(grep -ac . \"$BOUT\") -ge $1 ]"
  sed -n "${1}p" "$BOUT"
}

# -- local -> shared, moved by the query itself: invisible for the whole query,
#    visible from the next statement on
L0=$(grep -ac . "$BERR"); F0=$(bar_count "$BERR")
sendq 9 "$FLIP_SH"
poll_til_done "SELECT count(*) FROM pg_query_progress WHERE pid = $BPID" "$WORKDIR/s41.flip1"
[ "$(outline 2)" = "200" ]
check "in-query arm local->shared: the flip query completed with the correct result" $? "result=$(outline 2)"
P1=$(grep -c . "$WORKDIR/s41.flip1"); Z1=$(grep -vc '^0$' "$WORKDIR/s41.flip1"); F1=$(bar_count "$BERR")
[ "$P1" -ge 10 ] && [ "$Z1" = "0" ]
check "in-query arm local->shared: NO row for the session across the whole flip query ($P1 polls)" $? "nonzero=$Z1"
[ "$F1" -ge "$((F0 + 3))" ]
check "in-query arm local->shared: frames flowed meanwhile (tracking provably active)" $? "frames=$F0 -> $F1"
sendq 9 "$MODEQ"
[ "$(outline 3)" = "shared|session" ]
check "in-query arm local->shared: the variable DID move under the query (session value now shared)" $? "got=$(outline 3)"
sendq 9 "$PQS"
wait_until "$(timeout_scale 15)" "q \"SELECT 1 FROM pg_query_progress WHERE state='running' AND pid = $BPID\" | grep -q 1"
check "in-query arm local->shared: the NEXT statement is visible in the view" $?
wait_until "$(timeout_scale 60)" "q \"SELECT 1 FROM pg_query_progress WHERE state='completed' AND pid = $BPID\" | grep -q 1"
check "in-query arm local->shared: ... and ends in its terminal row" $?

# -- shared -> local, moved by the query itself: visible for the whole query,
#    not from the next statement on
L0=$(grep -ac . "$BERR"); F0=$(bar_count "$BERR")
sendq 9 "$FLIP_LO"
poll_til_done "SELECT count(*) FROM pg_query_progress WHERE pid = $BPID AND state = 'running'" "$WORKDIR/s41.flip2"
[ "$(outline 5)" = "200" ]
check "in-query arm shared->local: the flip query completed with the correct result" $? "result=$(outline 5)"
# Poll lines, in order: the first may run before B's backend has reached
# ExecutorStart, the last is the look after the done frame, and the last
# in-loop one may land just after ExecutorFinish -- those edges are races
# of the sampler, not of the contract.  Every INTERIOR poll (the 2nd through
# the (P-2)th line) must have seen the RUNNING row.
P2=$(grep -c . "$WORKDIR/s41.flip2"); R2=$(grep -c '^1$' "$WORKDIR/s41.flip2"); F2=$(bar_count "$BERR")
MID=$(sed -n "2,$((P2 - 2))p" "$WORKDIR/s41.flip2" | grep -vc '^1$')
[ "$P2" -ge 10 ] && [ "$R2" -ge 10 ] && [ "$MID" = "0" ]
check "in-query arm shared->local: the RUNNING row is visible across the whole flip query ($R2 of $P2 polls, interior misses=$MID)" $?
[ "$F2" -ge "$((F0 + 3))" ]
check "in-query arm shared->local: frames flowed meanwhile" $? "frames=$F0 -> $F2"
sendq 9 "$MODEQ"
[ "$(outline 6)" = "local|session" ]
check "in-query arm shared->local: the variable DID move under the query (session value now local)" $? "got=$(outline 6)"
L0=$(grep -ac . "$BERR"); F0=$(bar_count "$BERR")
sendq 9 "$PQS"
# B's slot still holds the flip query's terminal row (last-terminal-row rule):
# that one old row may show, a RUNNING row for the new query may not
poll_til_done "SELECT count(*) FROM pg_query_progress WHERE pid = $BPID AND NOT (state = 'completed' AND query LIKE '%s41flip%')" "$WORKDIR/s41.next2"
[ "$(outline 7)" = "200" ]
check "in-query arm shared->local: the next statement completed with the correct result" $? "result=$(outline 7)"
P3=$(grep -c . "$WORKDIR/s41.next2"); Z3=$(grep -vc '^0$' "$WORKDIR/s41.next2"); F3=$(bar_count "$BERR")
[ "$P3" -ge 10 ] && [ "$Z3" = "0" ]
check "in-query arm shared->local: the NEXT statement never appears in the view ($P3 polls)" $? "nonzero=$Z3"
[ "$F3" -ge "$((F0 + 3))" ]
check "in-query arm shared->local: frames flowed meanwhile (tracking provably active)" $? "frames=$F0 -> $F3"
bg_close 9 s41b

# ---- 4. SUSET enforcement --------------------------------------------------------
q "DROP ROLE IF EXISTS pgqp_local" > /dev/null
psql -X -q -v ON_ERROR_STOP=1 -c "CREATE ROLE pgqp_local LOGIN" \
     -c "ALTER ROLE pgqp_local SET pg_query_progress.mode = 'local'" > /dev/null 2>&1
check "SUSET arms: role with an admin-pinned mode created" $?
ROLEC=(-h "$PGHOST" -p "$PGPORT" -U pgqp_local -d "$PGDATABASE")
RM=$(psql "${ROLEC[@]}" -X -At -c "SHOW pg_query_progress.mode" 2>&1 | head -1)
[ "$RM" = "local" ]
check "SUSET arms: the non-superuser login gets the role-pinned value (mode=local)" $? "mode=$RM"
psql "${ROLEC[@]}" -X -At -v ON_ERROR_STOP=1 -c "SET pg_query_progress.mode = 'shared'" \
     > /dev/null 2> "$WORKDIR/s41.role.err"
RRC=$?
grep -q 'permission denied to set parameter "pg_query_progress.mode"' "$WORKDIR/s41.role.err" && [ "$RRC" != "0" ]
check "SUSET arms: that role cannot SET mode (permission denied, psql rc != 0)" $? "rc=$RRC"
RM2=$(psql "${ROLEC[@]}" -X -At -c "SET pg_query_progress.mode = 'shared'" -c "SHOW pg_query_progress.mode" 2>/dev/null | tail -1)
[ "$RM2" = "local" ]
check "SUSET arms: the refused SET changed nothing (still local in the same session)" $? "mode=$RM2"
q "DROP ROLE pgqp_local" > /dev/null

finish_scenario
