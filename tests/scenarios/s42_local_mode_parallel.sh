#!/usr/bin/env bash
# s42: PARALLEL queries in local mode are tracked leader-only and never
# published, on both kinds of server.
#  - arm A (preloaded instance; bar + invisibility): mode=local, bar on, 2
#    workers per gather; a parallel count over big_table -> correct result,
#    percent monotonic, done frame, and no row for A's pid in the view
#    during the run.  The leader-only underestimate (roughly the leader's
#    1/D-hat share of the parallel region) is a documented caveat,
#    deliberately NOT asserted here
#  - arm B (preloaded instance; crash guard): in local mode the leader is
#    instrumented and its workers are not -- on PostgreSQL 20 the very
#    configuration the worker-side index-instrumentation pairing (v3.2)
#    exists for.  The three parallel index shapes of s26 run in local mode:
#    parallel plans, correct results, no crash signals
#  - arm C (own NON-preloaded cluster): the same query with a session-loaded
#    library and the default mode, i.e. the no-restart story -- here the
#    parallel workers receive the library through core's parallel library
#    restore, the one load path that runs _PG_init inside a worker.  Same
#    assertions as arm A (cross-deployment equivalence), plus the index
#    shapes of arm B on that path
#
# Plan shape is established at RUNTIME, not from EXPLAIN text: arm A/C count
# the live 'parallel worker' backends under A's pid in pg_stat_activity, arm
# B reads the view's `parallel` flag (plannedstmt->parallelModeNeeded, true
# exactly when the plan has a Gather) from a default-mode control run.  Both
# establish the same fact -- the plan is parallel -- without rendering a plan.
#
# Arms A and C are the only CPU-bound scenarios of the group (rows x R
# iterations; the others are paced by pg_sleep), so their sampling density
# scales with host speed.  They therefore carry the repo's guarded
# re-measure (s13/s21 idiom) on their density floors, with a strict split
# between what may be retried and what may not -- see parallel_arm.
source "$(dirname "$BASH_SOURCE")/../common.sh"

loglines() { [ -f "$PGDATA/server.log" ] && wc -l < "$PGDATA/server.log" || echo 0; }
LOGBASE=$(loglines)

# R: iterations per row of the parallel count.  The default gives the poll
# loop well over its floor on every kernel seen so far (~57 polls on a debug
# kernel, ~20 on the fast -O2 kernels of the stable majors); more R only
# stretches the arm, never changes what it asserts.  PGQP_S42_R is the
# escape hatch for hosts far outside that range.
R="${PGQP_S42_R:-480}"
S42_REMEASURES=2               # bounded re-measures per arm; R doubles each time
# the density floors of a capture (sampling density, not the contract)
S42_MIN_POLLS=10               #   polls of the view while the query ran
S42_MIN_FRAMES=3               #   bar frames: tracking provably active
S42_MIN_WORKERS=1              #   live parallel workers seen under A's pid
# a query shorter than the bar gate (500ms by default) legitimately leaves
# no frame; this is that gate plus the poll loop's own latency, so "no frame
# at all" is only excusable for a query that lived less than this
S42_GATE_SLACK_MS=1000
ARM_HOST=""; ARM_PORT=""          # empty = the main instance (environment)

# arm_q / arm_open: a query and a fifo session on the current arm's server
arm_q() {
  if [ -n "$ARM_HOST" ]; then
    psql -h "$ARM_HOST" -p "$ARM_PORT" -U "$PGUSER" -d "$PGDATABASE" -X -At -c "$1" 2>/dev/null
  else
    q "$1"
  fi
}
arm_open() {                    # arm_open <fd> <name>
  if [ -n "$ARM_HOST" ]; then
    PGHOST="$ARM_HOST" PGPORT="$ARM_PORT" bg_open_split "$1" "$2"
  else
    bg_open_split "$1" "$2"
  fi
}

# parallel_run <tag> <prelude>: ONE capture.  Session A runs <prelude> (the
# per-arm setting that precedes everything else), switches the bar on,
# allows 2 workers and runs the parallel count over ARM_TABLE (x R).  While
# it runs: the view is polled for A's pid and pg_stat_activity for live
# parallel workers under A.  The loop ends at the query's result line or its
# done frame, or at a timeout -- so a query too short to emit a frame cannot
# stall the arm.  Leaves its readings in ARM_* and the raw files s42.<tag>.*.
parallel_run() {
  local tag="$1" prelude="$2" waited=0 t0=0
  ARM_ERR="$WORKDIR/s42$tag.err"; ARM_OUT="$WORKDIR/s42$tag.out"
  ARM_PID=""; ARM_GOT=""; ARM_WMAX=""; ARM_POLLS=0; ARM_NZ=0; ARM_FRAMES=0; ARM_INSIDE=0
  ARM_MONO=""; ARM_DONE=""; ARM_AFTER=""; ARM_EXPECT=$((ARM_ROWS * R)); ARM_MS=0
  arm_open 9 "s42$tag"
  [ -n "$prelude" ] && sendq 9 "$prelude"
  sendq 9 "SET pg_query_progress.bar = on"
  sendq 9 "SET max_parallel_workers_per_gather = 2"
  sendq 9 "SELECT pg_backend_pid()"
  wait_until "$(timeout_scale 10)" '[ -s "$ARM_OUT" ]'
  ARM_PID=$(head -1 "$ARM_OUT")

  t0=$(date +%s%3N)
  sendq 9 "SELECT /* s42 */ count(*) FROM $ARM_TABLE c, generate_series(1, $R) g WHERE $ARM_WHERE"
  : > "$WORKDIR/s42$tag.poll"; : > "$WORKDIR/s42$tag.workers"
  while s42_query_live; do
    arm_q "SELECT count(*) FROM pg_query_progress WHERE pid = $ARM_PID" >> "$WORKDIR/s42$tag.poll"
    arm_q "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'parallel worker' AND leader_pid = $ARM_PID" >> "$WORKDIR/s42$tag.workers"
    # A poll counts as INSIDE only if the query is still unfinished once the
    # poll has returned: its SELECT then provably ran while the query was
    # live.  The loop's exit check alone cannot tell -- a poll can be issued
    # a moment before the query ends and land a moment after it.
    if s42_query_live; then ARM_INSIDE=$((ARM_INSIDE + 1)); fi
    sleep 0.2
    waited=$(awk -v w=$waited 'BEGIN{print w+0.2}')
    [ "$(awk -v w=$waited -v t="$(timeout_scale 180)" 'BEGIN{print (w>=t)?1:0}')" = "1" ] && break
  done
  ARM_MS=$(( $(date +%s%3N) - t0 ))
  arm_q "SELECT count(*) FROM pg_query_progress WHERE pid = $ARM_PID" >> "$WORKDIR/s42$tag.poll"
  wait_until "$(timeout_scale 30)" '[ "$(wc -l < "$ARM_OUT")" -ge 2 ]'
  # "afterwards" is read while A is still alive: a terminal row would go away
  # with the backend, so a reading taken after bg_close could never fail
  ARM_AFTER=$(arm_q "SELECT count(*) FROM pg_query_progress WHERE pid = $ARM_PID")
  bg_close 9 "s42$tag"

  ARM_GOT=$(tail -1 "$ARM_OUT")
  ARM_WMAX=$(sort -n "$WORKDIR/s42$tag.workers" 2>/dev/null | tail -1)
  ARM_POLLS=$(grep -c . "$WORKDIR/s42$tag.poll"); ARM_NZ=$(grep -vc '^0$' "$WORKDIR/s42$tag.poll")
  ARM_FRAMES=$(bar_count "$ARM_ERR")
  ARM_MONO=$(bar_monotonic "$ARM_ERR")
  ARM_DONE=""
  grep -a NOTICE "$ARM_ERR" | tail -1 | grep -q "100.0% done" && ARM_DONE=1
}
# s42_query_live: A's query is (still) unfinished as far as the capture can
# see -- neither its done frame nor its result line has shown up
s42_query_live() {
  ! grep -aq "100.0% done" "$ARM_ERR" && [ "$(wc -l < "$ARM_OUT")" -lt 2 ]
}

# The readings of a capture, which is what the guard below turns on.
#
# frames_missing is a CONTRACT reading, and has ONE definition because the
# guard and the verdict must stop on, and fail on, exactly the same thing:
# a query that outlived the bar gate left no frame at all.  A healthy bar
# emits its first frame within one checkpoint window after the gate
# (pgqp_bar_frame), so this cannot happen without a bug -- and raising R
# only makes it a longer query without frames.
frames_missing() {
  [ "$ARM_FRAMES" -lt 1 ] && [ "$ARM_MS" -gt "$S42_GATE_SLACK_MS" ]
}
# The other CONTRACT readings are judgeable at any host speed.
contract_broken() {
  [ -n "$ARM_PID" ] || return 0
  [ "$ARM_GOT" = "$ARM_EXPECT" ] || return 0
  [ "$ARM_NZ" = "0" ] || return 0                         # a row was visible for A
  [ "$ARM_MONO" = "0" ] || return 0
  frames_missing && return 0
  # where frames exist, the last one must be the done frame (a query
  # shorter than the bar gate legitimately leaves none: frames_missing)
  [ "$ARM_FRAMES" -eq 0 ] || [ "$ARM_DONE" = "1" ] || return 0
  [ "$ARM_AFTER" = "0" ] || return 0
  return 1
}
# The PREMISE of the arm -- the query really runs as a parallel query -- is
# a reading of its own: workers exist for the whole life of the Gather, so a
# poll that ran inside the query sees them.  Not one worker seen although
# two polls provably ran inside the query is a plan that is not running in
# parallel, and no amount of R fixes that.  Two, not one: the first poll
# inside can still precede the workers' launch; the second is a whole poll
# period later.
premise_broken() {
  [ -n "$ARM_WMAX" ] && [ "$ARM_WMAX" -ge "$S42_MIN_WORKERS" ] && return 1
  [ "$ARM_INSIDE" -ge 2 ]
}
# DENSITY readings are how often the contract could be witnessed (polls,
# frames); they scale with how long the query lived, i.e. with host speed.
density_ok() {
  [ "$ARM_POLLS" -ge "$S42_MIN_POLLS" ] && [ "$ARM_FRAMES" -ge "$S42_MIN_FRAMES" ] &&
    [ -n "$ARM_WMAX" ] && [ "$ARM_WMAX" -ge "$S42_MIN_WORKERS" ]
}

# parallel_arm <tag> <prelude>: one capture plus the guarded re-measure
# (s13/s21 idiom).  Retry iff a DENSITY reading is under its floor -- the
# host is faster than the workload was sized for and the query ended before
# it could be sampled -- with R doubled, at most S42_REMEASURES times.  A
# broken CONTRACT reading is decisive and is NEVER retried: re-running could
# only mask an intermittent breach of the invisibility contract.  A broken
# PREMISE is not retried either (see above).  The last capture is the one
# the verdict below judges -- and the verdict fails every CONTRACT reading
# the guard stopped on.
parallel_arm() {
  local tag="$1" prelude="$2" n=0
  parallel_run "$tag" "$prelude"
  while :; do
    if contract_broken; then
      if frames_missing; then
        echo "  info: no frame on a query that outlived the bar gate (R=$R, ${ARM_MS}ms) -- decisive, never retried"
      elif [ "$n" != "0" ]; then
        echo "  info: contract reading broken on re-measure $n at R=$R -- decisive, never retried"
      fi
      break
    fi
    if premise_broken; then
      [ "$n" = "0" ] || echo "  info: still no parallel worker on re-measure $n at R=$R -- decisive, never retried"
      break
    fi
    density_ok && break
    if [ "$n" -ge "$S42_REMEASURES" ]; then
      echo "  info: density still under the floor after $n re-measures (R=$R) -- reported as SKIP with note, never faked"
      break
    fi
    echo "  info: density miss at R=$R (polls=$ARM_POLLS frames=$ARM_FRAMES workers_seen=${ARM_WMAX:-0}) -- the query ended before it could be sampled; re-measuring with R=$((R * 2))"
    R=$((R * 2)); n=$((n + 1))
    parallel_run "$tag.rm$n" "$prelude"
  done
}

# parallel_checks <label>: the verdict of a parallel_arm run, decided by the
# same rules as the guard, so that nothing the guard stopped on can come out
# as a SKIP here:
#   - a CONTRACT reading is checked unconditionally and FAILs when broken
#     (frames_missing included: the frame-sequence lines then FAIL instead
#     of being skipped as "too fast", which would mask a silent bar);
#   - a broken PREMISE FAILs;
#   - a DENSITY reading is checked against its floor and, under it, is a
#     SKIP with a note only in the genuinely-too-fast case -- never faked
#     into a PASS.
# The frame-sequence lines are judged where a frame exists; where none
# exists because the query was shorter than the bar gate, there is nothing
# to judge.
parallel_checks() {
  local label="$1" note decisive
  note="host too fast to sample even at R=$R (query=${ARM_MS}ms polls=$ARM_POLLS frames=$ARM_FRAMES workers_seen=${ARM_WMAX:-0}); raise PGQP_S42_R"
  decisive="no frame at all in a ${ARM_MS}ms query, past the bar gate (${S42_GATE_SLACK_MS}ms of slack) -- a silent bar, not a fast host; never retried"
  [ -n "$ARM_PID" ]
  check "$label: got A's backend pid" $? "pid=${ARM_PID:-none}"
  [ "$ARM_GOT" = "$ARM_EXPECT" ]
  check "$label: parallel query completed with the correct result (no crash)" $? "got=$ARM_GOT expected=$ARM_EXPECT"
  [ "$ARM_NZ" = "0" ]
  check "$label: no row for A's pid in the view during the run ($ARM_POLLS polls)" $? "nonzero=$ARM_NZ"
  if frames_missing; then
    check "$label: the bar emits frames on a query that outlived the gate" 1 "$decisive"
    check "$label: last frame is '100.0% done'" 1 "$decisive"
  elif [ "$ARM_FRAMES" -ge 1 ]; then
    [ "$ARM_MONO" = "0" ]; check "$label: percent sequence monotonic" $? "violations=$ARM_MONO"
    [ "$ARM_DONE" = "1" ]; check "$label: last frame is '100.0% done'" $?
  else
    skip "$label: percent sequence monotonic" "$note"
    skip "$label: last frame is '100.0% done'" "$note"
  fi
  [ "$ARM_AFTER" = "0" ]
  check "$label: no terminal row for A afterwards" $? "rows=$ARM_AFTER"

  if [ -n "$ARM_WMAX" ] && [ "$ARM_WMAX" -ge "$S42_MIN_WORKERS" ]; then
    check "$label: the plan is parallel (live parallel workers under A's pid)" 0 "max_workers_seen=$ARM_WMAX"
  elif premise_broken; then
    check "$label: the plan is parallel (live parallel workers under A's pid)" 1 \
          "no parallel worker ever seen across $ARM_INSIDE polls that provably ran inside the query (R=$R, ${ARM_MS}ms) -- never retried"
  else
    skip "$label: the plan is parallel (live parallel workers under A's pid)" \
         "too few polls ran inside the query to tell ($ARM_INSIDE at R=$R, ${ARM_MS}ms); raise PGQP_S42_R"
  fi
  if [ "$ARM_FRAMES" -ge "$S42_MIN_FRAMES" ]; then
    check "$label: A's frames flowed during those polls (tracking provably active)" 0 "frames=$ARM_FRAMES"
  elif frames_missing; then
    check "$label: A's frames flowed during those polls (tracking provably active)" 1 "$decisive"
  else
    skip "$label: A's frames flowed during those polls (tracking provably active)" "$note"
  fi
  if [ "$ARM_POLLS" -ge "$S42_MIN_POLLS" ]; then
    check "$label: the view was polled throughout the run" 0 "polls=$ARM_POLLS"
  else
    skip "$label: the view was polled throughout the run" "only $ARM_POLLS polls landed in a ${ARM_MS}ms query at R=$R"
  fi
  echo "  info[$label]: R=$R query_ms=$ARM_MS polls=$ARM_POLLS inside=$ARM_INSIDE nonzero=$ARM_NZ frames=$ARM_FRAMES max_workers=$ARM_WMAX"
}

# ---- arm A: parallel count on the PRELOADED instance, mode=local ---------------
ARM_TABLE="big_table"; ARM_WHERE="c.x > 0"; ARM_ROWS=$(q "SELECT count(*) FROM big_table")
parallel_arm a "SET pg_query_progress.mode = local"
parallel_checks "arm A"

# ---- the parallel index shapes (shared by arms B and C) -------------------------
SHAPE_LABELS=("parallel index-only scan" "parallel index scan" "parallel bitmap heap scan")
SHAPE_MARKERS=(s42pios s42pis s42pbhs)
SHAPE_SETS=("SET enable_bitmapscan=off; SET enable_seqscan=off" \
            "SET enable_bitmapscan=off; SET enable_indexonlyscan=off; SET enable_seqscan=off" \
            "")
SHAPE_QUERIES=("SELECT /* s42pios */ count(k) FROM s42_t c, generate_series(1,2) g WHERE c.k BETWEEN 100 AND 599" \
               "SELECT /* s42pis */ count(rid) FROM s42_t c, generate_series(1,2) g WHERE c.k BETWEEN 100 AND 599" \
               "SELECT /* s42pbhs */ count(rid) FROM s42_t c, generate_series(1,2) g WHERE c.k BETWEEN 100 AND 349")

# shape_sets <i>: the session settings of shape i, local mode with 2 workers
shape_sets() {
  local s="SET pg_query_progress.mode = local; SET pg_query_progress.bar = on; SET max_parallel_workers_per_gather = 2"
  [ -n "${SHAPE_SETS[$1]}" ] && s="$s; ${SHAPE_SETS[$1]}"
  echo "$s"
}
# shape_expected <psql args...>: the shape's result from a serial plan
shape_expected() {             # shape_expected <i> <psql args...>
  local i="$1"; shift
  psql "$@" -X -At -c "SET max_parallel_workers_per_gather = 0" -c "${SHAPE_QUERIES[$i]}" 2>/dev/null | tail -1
}
# shape_local_runs <psql args...>: each shape twice in local mode, judged
# against the serial result; echoes nothing, returns 0 iff all match
shape_local_runs() {           # shape_local_runs <label-prefix> <psql args...>
  local label="$1"; shift
  local i r exp got rc=0
  for i in 0 1 2; do
    exp=$(shape_expected "$i" "$@")
    for r in 1 2; do
      got=$(psql "$@" -X -At -c "$(shape_sets "$i")" -c "${SHAPE_QUERIES[$i]}" 2>/dev/null | tail -1)
      if [ -z "$exp" ] || [ "$got" != "$exp" ]; then
        rc=1; echo "  info[$label ${SHAPE_LABELS[$i]} run$r]: got=${got:-none} expected=${exp:-none}"
      fi
    done
  done
  return $rc
}
build_indexed_table() {        # build_indexed_table <psql args...>
  psql "$@" -X -q -v ON_ERROR_STOP=1 \
       -c "DROP TABLE IF EXISTS s42_t" \
       -c "CREATE TABLE s42_t AS SELECT g AS rid, (g % 1000)::int AS k FROM generate_series(1, 800000) g" \
       -c "CREATE INDEX s42_t_k_idx ON s42_t (k)" -c "ANALYZE s42_t" > /dev/null 2>&1
}
# install_view <psql args...>: the sed | psql install path of the SQL script
# header, with psql reading stdin -- ON_ERROR_STOP makes an SQL error fatal,
# so the caller's check sees the install's own status
install_view() {
  sed "s|MODULE_PATHNAME|$PGQP_SO|g" "$PGQP_SRCROOT/pg_query_progress--1.0.sql" | psql "$@" -X -q -v ON_ERROR_STOP=1 > /dev/null 2>&1
}

# ---- arm B: parallel index shapes in local mode on the preloaded instance -------
build_indexed_table
check "arm B: indexed table ready" $?

# the control session stays open so each shape's terminal row can be read
bg_open_split 9 s42ctl
sendq 9 "SELECT pg_backend_pid()"
wait_until "$(timeout_scale 10)" '[ -s "$WORKDIR/s42ctl.out" ]'
KPID=$(head -1 "$WORKDIR/s42ctl.out")
[ -n "$KPID" ]; check "arm B: got the control session's pid" $? "pid=${KPID:-none}"

# The shapes must be parallel plans: a control run per shape in DEFAULT mode
# (visible in the view) must report parallel = t.  The local-mode runs of
# both arms then exercise exactly these plans (same table, same settings).
for i in 0 1 2; do
  label="arm B ${SHAPE_LABELS[$i]}"; par=""
  if [ -n "$KPID" ]; then
    sendq 9 "${SHAPE_QUERIES[$i]}"
    wait_until "$(timeout_scale 30)" "q \"SELECT 1 FROM pg_query_progress WHERE pid = $KPID AND state='completed' AND query LIKE '%${SHAPE_MARKERS[$i]}%'\" | grep -q 1" && \
      par=$(q "SELECT parallel FROM pg_query_progress WHERE pid = $KPID AND state='completed'")
  fi
  [ "$par" = "t" ]
  check "$label: plan is parallel (control run: view row parallel = t)" $? "parallel=${par:-none}"
done
bg_close 9 s42ctl
shape_local_runs "arm B"
check "arm B: the three parallel index shapes x2 in local mode -- correct results, no crash" $?
q "DROP TABLE s42_t" > /dev/null

# ---- arm C: the same query on a NON-preloaded cluster ---------------------------
# The library is session-loaded, so every parallel worker of A gets it through
# core's parallel library restore (_PG_init inside a worker, ahead of the
# worker's GUC restore) -- the only load path a preloaded server never takes.
PGDATA42="$WORKDIR/s42cluster"
PORT42="$(free_port)"
rm -rf "$PGDATA42"
initdb -D "$PGDATA42" -U postgres --no-sync --auth=trust > /dev/null 2>&1
cat >> "$PGDATA42/postgresql.auto.conf" <<EOF
unix_socket_directories = '$PGDATA42'
EOF
pg_ctl -D "$PGDATA42" -o "-p $PORT42" -l "$PGDATA42/server.log" start -w > /dev/null 2>&1
check "arm C: non-preload cluster started" $?
CONN42=(-h "$PGDATA42" -p "$PORT42" -U postgres -d postgres)
install_view "${CONN42[@]}"
check "arm C: view installed" $?
build_indexed_table "${CONN42[@]}"
check "arm C: indexed table ready" $?

# the expected count is derived from the table this cluster actually has;
# R continues from wherever arm A's guard left it (same host, same speed)
ARM_HOST="$PGDATA42"; ARM_PORT="$PORT42"
ARM_TABLE="s42_t"; ARM_WHERE="c.k >= 0"; ARM_ROWS=$(psql "${CONN42[@]}" -X -At -c "SELECT count(*) FROM s42_t")
parallel_arm c "LOAD '$PGQP_SO'"
parallel_checks "arm C"

# every statement of these one-shot sessions runs after a fresh LOAD, so the
# index shapes here take the same session-loaded path (worker library restore)
LOADC="LOAD '$PGQP_SO'"
LOADRC=0
for i in 0 1 2; do
  for r in 1 2; do
    exp=$(shape_expected "$i" "${CONN42[@]}")
    got=$(psql "${CONN42[@]}" -X -At -c "$LOADC" -c "$(shape_sets "$i")" -c "${SHAPE_QUERIES[$i]}" 2>/dev/null | tail -1)
    if [ -z "$exp" ] || [ "$got" != "$exp" ]; then
      LOADRC=1; echo "  info[arm C ${SHAPE_LABELS[$i]} run$r]: got=${got:-none} expected=${exp:-none}"
    fi
  done
done
check "arm C: the three parallel index shapes x2 on the session-loaded path -- correct results, no crash" $LOADRC

BAD=$(grep -ci "terminated by signal\|segmentation\|PANIC" "$PGDATA42/server.log" || true)
[ "$BAD" = "0" ]; check "arm C cluster log: zero crash signals" $? "bad_lines=${BAD:-0}"
SEV=$(grep -ci "ERROR" "$PGDATA42/server.log" || true)
[ "$SEV" = "0" ]; check "arm C cluster log: zero errors" $? "error_lines=${SEV:-0}"
pg_ctl -D "$PGDATA42" stop -m fast > /dev/null 2>&1
rm -rf "$PGDATA42"

# ---- pooled server-log guard (main instance) -------------------------------------
sleep 1
BAD=$(tail -n +"$((LOGBASE+1))" "$PGDATA/server.log" 2>/dev/null | grep -ci "terminated by signal\|segmentation\|PANIC" || true)
[ "$BAD" = "0" ]; check "server log delta: zero crash signals across all arms" $? "bad_lines=${BAD:-0}"

finish_scenario
