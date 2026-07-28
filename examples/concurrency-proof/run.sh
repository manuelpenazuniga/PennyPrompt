#!/bin/sh
# Concurrency proof: N simultaneous requests against a budget sized for exactly
# N-2 of them. PennyPrompt must admit exactly N-2 and reject exactly 2 with
# HTTP 402, every run, on any machine.
#
#   sh examples/concurrency-proof/run.sh
#   sh examples/concurrency-proof/run.sh --requests 16 --rounds 3
#
# Everything runs against the bundled mock provider in a throwaway HOME. No API
# key, no network, no cost. See README.md for why this is the assertion that
# eventually-consistent spend limits cannot make.
#
# Requires: sh, curl, sqlite3, and either a prebuilt binary (PENNYPROMPT_BIN) or
# a Rust toolchain to build one.

set -eu

REQUESTS=10
ROUNDS=1
PROXY_PORT="${PENNY_PROXY_PORT:-18585}"
ADMIN_PORT="${PENNY_ADMIN_PORT:-18586}"

usage() {
  echo "usage: $0 [--requests N] [--rounds R]" >&2
  echo "  --requests N   simultaneous requests (default 10, minimum 4)" >&2
  echo "  --rounds R     repeat the whole proof R times (default 1)" >&2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --requests) REQUESTS="${2:?--requests needs a value}"; shift 2 ;;
    --rounds) ROUNDS="${2:?--rounds needs a value}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

case "$REQUESTS" in
  ''|*[!0-9]*) echo "error: --requests must be a positive integer" >&2; exit 2 ;;
esac
case "$ROUNDS" in
  ''|*[!0-9]*) echo "error: --rounds must be a positive integer" >&2; exit 2 ;;
esac
# Below 4 requests "N-2 admitted" stops being a meaningful concurrency claim.
[ "$REQUESTS" -ge 4 ] || { echo "error: --requests must be at least 4" >&2; exit 2; }
[ "$ROUNDS" -ge 1 ] || { echo "error: --rounds must be at least 1" >&2; exit 2; }

EXPECT_ADMITTED=$((REQUESTS - 2))
EXPECT_BLOCKED=2

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/../.." && pwd)"

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "error: required command not found: $1" >&2
    exit 1
  }
}
need_cmd curl
need_cmd sqlite3
need_cmd awk

WORK_ROOT="$(mktemp -d)"
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$WORK_ROOT"
}
trap cleanup EXIT INT TERM

# --- binary -----------------------------------------------------------------

if [ -n "${PENNYPROMPT_BIN:-}" ]; then
  BIN="$PENNYPROMPT_BIN"
elif [ -x "${REPO_ROOT}/target/release/pennyprompt" ]; then
  BIN="${REPO_ROOT}/target/release/pennyprompt"
else
  echo "Building pennyprompt (release)…"
  need_cmd cargo
  ( cd "$REPO_ROOT" && cargo build --release -p penny-cli --locked >/dev/null )
  BIN="${REPO_ROOT}/target/release/pennyprompt"
fi
[ -x "$BIN" ] || { echo "error: no runnable binary at ${BIN}" >&2; exit 1; }

# --- payload ----------------------------------------------------------------
#
# The payload size is load-bearing, not cosmetic.
#
# A request reserves its *estimated* cost before dispatch and settles the
# difference against the *actual* cost afterwards. If those two numbers are far
# apart, every settlement shifts the running total mid-burst and the admitted
# count depends on whether reserves or settlements win the race — untestable.
#
# The mock provider always reports 120 input / 48 output tokens. Sizing the
# prompt so the estimate lands near that same cost shrinks each settlement to a
# rounding error, which makes the outcome depend on arithmetic instead of
# timing. The script measures the real numbers below and refuses to assert
# anything if the margin is not comfortable, so this can never degrade into a
# flaky test in silence.
PAYLOAD_TEXT="$(
  i=0
  while [ "$i" -lt 40 ]; do
    printf 'the atomic ledger reserves before dispatch and settles after. '
    i=$((i + 1))
  done | cut -c1-656
)"

request_body() {
  printf '{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":"%s"}]}' "$PAYLOAD_TEXT"
}

# --- server helpers ---------------------------------------------------------

start_server() {
  # $1 = HOME directory to run in
  server_home="$1"
  mkdir -p "${server_home}/.local/share/pennyprompt" "${server_home}/.config/pennyprompt"

  # Refuse to start if something is already listening. Readiness below is decided
  # by an admin health probe, and a pre-existing instance answers it happily — the
  # run would then talk to a stranger's proxy, read an empty database of its own,
  # and report nonsense. Fail with an explanation instead.
  if curl -fsS --max-time 2 "http://127.0.0.1:${ADMIN_PORT}/admin/health" >/dev/null 2>&1; then
    echo "error: something is already serving 127.0.0.1:${ADMIN_PORT}." >&2
    echo "Stop it, or pick free ports with PENNY_PROXY_PORT / PENNY_ADMIN_PORT." >&2
    exit 1
  fi

  # --json-log so the overlap check below can parse the server's own record of
  # when each request started and finished, rather than trusting the client.
  HOME="$server_home" "$BIN" --json-log serve --mock \
    --proxy-bind "127.0.0.1:${PROXY_PORT}" \
    --admin-bind "127.0.0.1:${ADMIN_PORT}" \
    > "${server_home}/serve.log" 2>&1 &
  SERVER_PID=$!

  waited=0
  while [ "$waited" -lt 100 ]; do
    # A bind failure is reported on stdout while the process may still be alive,
    # so check the log as well as the pid.
    if grep -qi "address already in use" "${server_home}/serve.log" 2>/dev/null; then
      echo "error: the proxy could not bind its port" >&2
      cat "${server_home}/serve.log" >&2
      exit 1
    fi
    if curl -fsS "http://127.0.0.1:${ADMIN_PORT}/admin/health" >/dev/null 2>&1; then
      return 0
    fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "error: server exited during startup" >&2
      cat "${server_home}/serve.log" >&2
      exit 1
    fi
    sleep 0.1
    waited=$((waited + 1))
  done

  echo "error: server did not become ready in 10s" >&2
  cat "${server_home}/serve.log" >&2
  exit 1
}

stop_server() {
  [ -n "$SERVER_PID" ] || return 0
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}

init_home() {
  # $1 = HOME, $2 = hard limit in USD for the single global/day budget
  init_target="$1"
  hard_limit="$2"
  mkdir -p "${init_target}/.local/share/pennyprompt" "${init_target}/.config/pennyprompt"

  # The config is written out in full rather than derived from a preset. The
  # proof needs exactly one budget to reason about, and it needs the loop
  # detector off: the burst is N *identical* prompts, which is precisely what
  # the content-similarity heuristic exists to catch. Left on, it pauses the
  # session and returns 402 `session_paused_loop_detected` — the right status
  # for the wrong reason, which would make this demo appear to pass while
  # proving nothing about the ledger.
  cat > "${init_target}/.config/pennyprompt/config.toml" <<EOF
[server]
mode = "guard"

[defaults]
provider = "anthropic"
model = "claude-sonnet-4-6"

[[budgets]]
scope_type = "global"
scope_id = "*"
window_type = "day"
hard_limit_usd = ${hard_limit}
action_on_hard = "block"
action_on_soft = "warn"

[detect]
enabled = false
EOF

  HOME="$init_target" "$BIN" prices update >/dev/null
}

ledger_db() {
  echo "$1/.local/share/pennyprompt/penny.db"
}

# Peak number of requests the server had in flight at once, derived from its own
# structured log: every `received` opens a span and every `completed`/`failed`
# closes one, so sweeping those events in time order gives the true maximum.
#
# This exists because the rest of the proof is deliberately order-independent —
# which means it would pass unchanged if the requests were served one after
# another. Without this measurement the example asserts a budget guarantee while
# only claiming to assert a concurrency one.
peak_in_flight() {
  # $1 = path to a --json-log server log
  #
  # Timestamps are kept as their original ISO-8601 strings and sorted as text.
  # These are fixed-width UTC instants, so lexical order is chronological — which
  # avoids parsing sub-second digits at all, and avoids the bug that converting to
  # microseconds-of-day would introduce: a run crossing midnight would sort its
  # later events first.
  awk '
    {
      if (match($0, /"timestamp":"[^"]+"/) == 0) next
      ts = substr($0, RSTART + 13, RLENGTH - 14)

      if (match($0, /"message":"[^"]+"/) == 0) next
      msg = substr($0, RSTART + 11, RLENGTH - 12)

      if (msg == "received") print ts, 1
      else if (msg == "completed" || msg == "failed") print ts, -1
    }
  ' "$1" \
    | LC_ALL=C sort -k1,1 -k2,2n \
    | awk '
        # On an exact timestamp tie, -1 sorts before +1, so a span that ends at
        # the same instant another begins is not counted as an overlap. That is
        # the conservative reading and the right one here: this number exists to
        # justify a claim, so it should never round in the claim'"'"'s favour.
        { c += $2; if (c < 0) c = 0; if (c > peak) peak = c }
        END { print peak + 0 }
      '
}

# --- phase 1: calibration ---------------------------------------------------
#
# Measure this machine's actual numbers rather than trusting constants: the
# estimate depends on the tokenizer and the pricebook, both of which can change.

calibrate() {
  CAL_HOME="${WORK_ROOT}/calibrate"
  # A limit far above one request, so calibration measures the cost of a request
  # rather than the behavior of a budget.
  init_home "$CAL_HOME" "1000.0"
  start_server "$CAL_HOME"

  curl -fsS -X POST "http://127.0.0.1:${PROXY_PORT}/v1/chat/completions" \
    -H 'content-type: application/json' \
    -d "$(request_body)" -o /dev/null

  # Let the settlement land before reading the ledger.
  sleep 1
  stop_server

  db="$(ledger_db "$CAL_HOME")"
  budget_id="$(sqlite3 "$db" "SELECT MIN(budget_id) FROM cost_ledger;")"
  RESERVED_MICROS="$(sqlite3 "$db" "SELECT amount_micros FROM cost_ledger WHERE entry_type='reserve' AND budget_id=${budget_id} LIMIT 1;")"
  SETTLE_MICROS="$(sqlite3 "$db" "SELECT amount_micros FROM cost_ledger WHERE entry_type='reconcile' AND budget_id=${budget_id} LIMIT 1;")"

  [ -n "$RESERVED_MICROS" ] && [ "$RESERVED_MICROS" -gt 0 ] || {
    echo "error: calibration produced no reservation" >&2
    exit 1
  }

  # An absent settlement row must not be read as "drift is zero". That would let
  # the margin check pass while measuring nothing, which is the one failure this
  # calibration exists to prevent.
  [ -n "$SETTLE_MICROS" ] || {
    echo "error: the calibration request never settled, so drift is unknown." >&2
    echo "Refusing to size a budget from an unmeasured settlement." >&2
    exit 1
  }

  # Absolute settlement size, whichever direction it went.
  DRIFT_MICROS="${SETTLE_MICROS#-}"

  # Headroom above the N-2 line: big enough that every settlement in the burst
  # fits inside it, small enough that request N-1 still cannot.
  SLACK_MICROS=$((RESERVED_MICROS / 2))
  WORST_DRIFT=$((DRIFT_MICROS * (REQUESTS - 1)))

  if [ "$WORST_DRIFT" -ge "$SLACK_MICROS" ]; then
    echo "error: settlement drift is too large for a deterministic assertion." >&2
    echo "  reserved per request : ${RESERVED_MICROS} micros" >&2
    echo "  settlement drift     : ${DRIFT_MICROS} micros/request" >&2
    echo "  worst-case drift     : ${WORST_DRIFT} micros over ${REQUESTS} requests" >&2
    echo "  available headroom   : ${SLACK_MICROS} micros" >&2
    echo "Refusing to assert a count that would depend on timing." >&2
    exit 1
  fi

  LIMIT_MICROS=$((EXPECT_ADMITTED * RESERVED_MICROS + SLACK_MICROS))
  # LC_ALL=C is required, not tidiness: printf("%f") honours LC_NUMERIC, so in a
  # locale that uses a decimal comma this would emit `0,009154` and write invalid
  # TOML.
  LIMIT_USD="$(LC_ALL=C awk -v m="$LIMIT_MICROS" 'BEGIN { printf "%.6f", m / 1000000 }')"
}

# --- phase 2: the proof -----------------------------------------------------

run_round() {
  round_no="$1"
  round_home="${WORK_ROOT}/round-${round_no}"
  results="${WORK_ROOT}/results-${round_no}"
  mkdir -p "$results"

  init_home "$round_home" "$LIMIT_USD"
  start_server "$round_home"

  # Fire every request at once and let them collide in the ledger.
  #
  # There is no start barrier here on purpose. An earlier attempt used a FIFO
  # broadcast, which brought inherited file descriptors and inherited EXIT traps
  # into an example whose value depends on being readable. It is also not what
  # makes this a concurrency test: the barrier would only raise the odds of
  # overlap, while the assertion below *measures* it and fails the round if the
  # requests did not actually overlap. Measuring beats arranging.
  burst_pids=""
  i=1
  while [ "$i" -le "$REQUESTS" ]; do
    (
      # `|| true` keeps a transport-level curl failure from aborting the subshell
      # under `set -e` before it records an outcome. A missing result file would
      # otherwise crash the run instead of reporting a failed request.
      code="$(curl -s --max-time 30 -o "${results}/body-${i}" -w '%{http_code}' \
        -X POST "http://127.0.0.1:${PROXY_PORT}/v1/chat/completions" \
        -H 'content-type: application/json' \
        -d "$(request_body)" || true)"
      echo "${code:-000}" > "${results}/code-${i}"
    ) &
    burst_pids="${burst_pids} $!"
    i=$((i + 1))
  done
  # Wait for the burst only. A bare `wait` would also wait on the server, which
  # never exits.
  for pid in $burst_pids; do
    wait "$pid" || true
  done

  admitted=0
  blocked=0
  other=0
  bad_body=0
  i=1
  while [ "$i" -le "$REQUESTS" ]; do
    code="$(cat "${results}/code-${i}" 2>/dev/null || echo missing)"
    case "$code" in
      200)
        admitted=$((admitted + 1))
        ;;
      402)
        blocked=$((blocked + 1))
        # A budget block must be self-describing and must not invite a retry.
        grep -q '"type":"budget_exceeded"' "${results}/body-${i}" || bad_body=$((bad_body + 1))
        grep -q '"retryable":false' "${results}/body-${i}" || bad_body=$((bad_body + 1))
        ;;
      429)
        # 429 tells an agent "retry soon", which turns a budget stop into a
        # retry storm. It must never appear here.
        other=$((other + 1))
        echo "  request ${i}: HTTP 429 — budget blocks must never be rate-limit coded" >&2
        ;;
      *)
        other=$((other + 1))
        echo "  request ${i}: unexpected HTTP ${code}" >&2
        ;;
    esac
    i=$((i + 1))
  done

  # Let the admitted requests settle before reading the ledger back. Reading too
  # early would sample a total that is missing settlements, which would weaken the
  # overspend check into one that can pass by looking away at the right moment.
  sleep 1

  db="$(ledger_db "$round_home")"
  max_total="$(sqlite3 "$db" "SELECT COALESCE(MAX(running_total_micros), 0) FROM cost_ledger;")"
  overspend_rows="$(sqlite3 "$db" "SELECT COUNT(*) FROM cost_ledger WHERE running_total_micros > ${LIMIT_MICROS};")"
  reserve_rows="$(sqlite3 "$db" "SELECT COUNT(DISTINCT request_id) FROM cost_ledger WHERE entry_type='reserve';")"
  peak="$(peak_in_flight "${round_home}/serve.log")"
  stop_server

  printf '  round %s: %s admitted, %s blocked (402), peak in flight %s, peak ledger %s / %s micros\n' \
    "$round_no" "$admitted" "$blocked" "$peak" "$max_total" "$LIMIT_MICROS"

  round_failed=0
  [ "$admitted" -eq "$EXPECT_ADMITTED" ] || {
    echo "  FAIL: expected ${EXPECT_ADMITTED} admitted, got ${admitted}" >&2
    round_failed=1
  }
  [ "$blocked" -eq "$EXPECT_BLOCKED" ] || {
    echo "  FAIL: expected ${EXPECT_BLOCKED} blocked, got ${blocked}" >&2
    round_failed=1
  }
  [ "$other" -eq 0 ] || {
    echo "  FAIL: ${other} request(s) returned an unexpected status" >&2
    round_failed=1
  }
  [ "$bad_body" -eq 0 ] || {
    echo "  FAIL: ${bad_body} 402 body assertion(s) failed" >&2
    round_failed=1
  }
  [ "$overspend_rows" -eq 0 ] || {
    echo "  FAIL: ${overspend_rows} ledger row(s) exceeded the hard limit" >&2
    round_failed=1
  }
  # Exactly the admitted requests may hold a reservation. A refused request must
  # not leave one behind, and an admitted one must not hold two.
  [ "$reserve_rows" -eq "$EXPECT_ADMITTED" ] || {
    echo "  FAIL: expected ${EXPECT_ADMITTED} reserved request(s) in the ledger, found ${reserve_rows}" >&2
    round_failed=1
  }
  # The whole point of the exercise. Two overlapping requests is the minimum that
  # makes "concurrency" mean anything; the threshold stays there rather than at N
  # so a loaded CI runner cannot turn a real guarantee into a flaky one, and the
  # measured peak is printed above so a weak round is visible rather than hidden.
  [ "$peak" -ge 2 ] || {
    echo "  FAIL: no two requests were ever in flight at once (peak ${peak}) — nothing concurrent was tested" >&2
    round_failed=1
  }

  return "$round_failed"
}

# --- run --------------------------------------------------------------------

echo "PennyPrompt concurrency proof"
echo "  requests fired simultaneously : ${REQUESTS}"
echo "  budget sized to admit         : ${EXPECT_ADMITTED}"
echo "  rounds                        : ${ROUNDS}"
echo ""

echo "Calibrating against this machine's tokenizer and pricebook…"
calibrate
echo "  reserved per request : ${RESERVED_MICROS} micros"
echo "  settlement drift     : ${SETTLE_MICROS} micros/request (signed; magnitude ${DRIFT_MICROS})"
echo "  hard limit           : ${LIMIT_MICROS} micros (\$${LIMIT_USD})"
echo "  headroom             : ${SLACK_MICROS} micros vs ${WORST_DRIFT} worst-case drift"
echo ""
# Each bound moves only in the direction its own sign allows. A surcharge
# (positive drift) can only raise the running total, so it can only hurt the
# request that must fit; a credit (negative drift) can only lower it, so it can
# only help the request that must not. Using the magnitude for both would state a
# best case that cannot occur.
if [ "$SETTLE_MICROS" -gt 0 ]; then
  ADMIT_WORST=$((EXPECT_ADMITTED * RESERVED_MICROS + SETTLE_MICROS * (EXPECT_ADMITTED - 1)))
  REFUSE_BEST=$(((EXPECT_ADMITTED + 1) * RESERVED_MICROS))
else
  ADMIT_WORST=$((EXPECT_ADMITTED * RESERVED_MICROS))
  REFUSE_BEST=$(((EXPECT_ADMITTED + 1) * RESERVED_MICROS + SETTLE_MICROS * EXPECT_ADMITTED))
fi

echo "  Request $((EXPECT_ADMITTED)) fits at worst ${ADMIT_WORST} <= ${LIMIT_MICROS} micros."
echo "  Request $((EXPECT_ADMITTED + 1)) needs at best ${REFUSE_BEST} > ${LIMIT_MICROS} micros."
echo "  The outcome therefore cannot depend on execution order."
echo ""

FAILED=0
round=1
while [ "$round" -le "$ROUNDS" ]; do
  if ! run_round "$round"; then
    FAILED=$((FAILED + 1))
  fi
  round=$((round + 1))
done

echo ""
if [ "$FAILED" -eq 0 ]; then
  echo "PASS: ${ROUNDS} round(s), exactly ${EXPECT_ADMITTED} admitted and ${EXPECT_BLOCKED} blocked every time."
  echo "No ledger entry ever exceeded the hard limit."
  exit 0
fi

echo "FAIL: ${FAILED} of ${ROUNDS} round(s) did not hold the line." >&2
exit 1
