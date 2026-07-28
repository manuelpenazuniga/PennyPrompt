# Concurrency proof

Ten requests leave at the same instant. The budget has room for eight.

PennyPrompt admits exactly eight and rejects exactly two — every run, on any machine, with no
tuning. This directory is the runnable proof.

```bash
sh examples/concurrency-proof/run.sh
```

```
  reserved per request : 1077 micros
  settlement drift     : 3 micros/request
  hard limit           : 9154 micros ($0.009154)

  Request 8 fits at worst 8643 <= 9154 micros.
  Request 9 needs at best 9693 > 9154 micros.
  The outcome therefore cannot depend on execution order.

  round 1: 8 admitted, 2 blocked (402), peak in flight 4, peak ledger 8640 / 9154 micros

PASS: 1 round(s), exactly 8 admitted and 2 blocked every time.
No ledger entry ever exceeded the hard limit.
```

Everything runs against the bundled mock provider in a throwaway `HOME`. **No API key, no network
calls to any provider, no cost.** Change the burst size and repeat it as many times as you like:

```bash
sh examples/concurrency-proof/run.sh --requests 24 --rounds 5
```

## Why this specific test

A spend limit is easy to enforce when requests arrive one at a time. The interesting case is the
one agents actually produce: a burst of parallel calls, each of which is individually affordable,
which together are not.

Two designs answer this differently.

**Check-then-send.** Read the accumulated total, compare it to the limit, dispatch if there's room.
Ten requests read the same total at the same moment, all ten see room, all ten dispatch. The limit
is exceeded by the ninth and tenth requests and nobody notices until the invoice arrives. Adding a
cache or a replicated counter makes the window smaller, not absent.

**Reserve-then-settle.** Each request *reserves* its estimated cost inside a single serialized
transaction before anything is dispatched, and settles the difference against the real cost
afterwards. The ninth request's reservation is evaluated against a total that already includes the
first eight — including the ones still in flight. It is refused before a single token is bought.

PennyPrompt does the second, in one SQLite transaction opened with `BEGIN IMMEDIATE`, with no Redis,
no Postgres, and no external service. That is what this script demonstrates.

## What is asserted

Each round runs against a fresh database and asserts:

1. Exactly `N-2` requests return **HTTP 200**.
2. Exactly **2** return **HTTP 402**.
3. Every 402 body carries `"type":"budget_exceeded"` and `"retryable":false`.
4. **No** request returns 429.
5. No ledger row's running total ever exceeds the hard limit.
6. Exactly `N-2` requests hold a reservation in the ledger — a refused request leaves none behind,
   an admitted one does not hold two.
7. **At least two requests were genuinely in flight at the same time.**

Assertions 3 and 4 matter as much as the count. `402 Payment Required` states a fact about money;
`429 Too Many Requests` tells the client to try again shortly, which turns a budget stop into a
retry storm — the agent hammers the wall until something gives. `retryable: false` says the same
thing to the agent in a field it can read. A guardrail that stops the request but invites an
immediate retry has not stopped anything.

Assertion 3 also protects the demo from itself. During development the burst tripped the loop
detector — sixteen identical prompts is exactly what content-similarity detection is built to
catch — and the run returned the right *number* of 402s for entirely the wrong reason. Checking the
body is what caught it. The detector is switched off in the generated config so this test measures
the ledger and nothing else.

Assertion 7 exists for a subtler version of the same trap. Everything above is deliberately
order-independent, which means it would all pass unchanged if the requests were served strictly one
after another — a budget test wearing a concurrency test's name. So the script parses the server's
own structured log, reconstructs when each request started and finished, and reports the peak number
in flight; a round where nothing overlapped fails. This was checked by forcing the burst to run
serially: the counts still came out 8 and 2, and assertion 7 caught it:

```
round 1: 8 admitted, 2 blocked (402), peak in flight 1, peak ledger 8640 / 9154 micros
FAIL: no two requests were ever in flight at once (peak 1) — nothing concurrent was tested
```

The threshold is two rather than `N`, so a loaded CI runner cannot turn a real guarantee into a
flaky failure. The measured peak is printed on every round, so a weak run is visible instead of
quietly accepted — on the machine this was developed on, a 10-request burst overlapped 3 to 4 and a
16-request burst overlapped 10 to 13.

## Why it is deterministic and not merely lucky

A request reserves its estimated cost and later settles the difference against the actual cost. If
those two numbers are far apart, every settlement moves the running total mid-burst, and whether
request `N-2` fits depends on whether reservations or settlements won the race. That is a coin
flip dressed up as a test.

The script removes the coin flip instead of hoping it lands the same way twice:

- The prompt is sized so the estimate lands near the mock provider's fixed usage, which shrinks each
  settlement to a rounding error — about **3 micros against a 1077-micro reservation**, 0.3%.
- The limit is set to `(N-2) x reservation + reservation/2`. The half-reservation of headroom is far
  larger than the worst-case total drift, and far smaller than one whole reservation.
- So request `N-2` fits even in its worst case, and request `N-1` fails to fit even in its best one.
  Each bound moves only in the direction its own sign allows: a surcharge can only raise the running
  total, so it counts against the request that must fit and does nothing for the one that must not; a
  credit can only lower it, so the reverse. Both bounds are printed before the run with the drift
  applied on the side it can actually reach.

Those numbers are **measured on your machine at startup**, not hard-coded — the estimate depends on
the tokenizer and the pricebook, and both can change. If the measured drift is ever too large for
the margin to hold, the script prints the numbers and exits rather than asserting a count that would
depend on timing. It fails loudly instead of flaking quietly.

## How the same test behaves elsewhere

We have not run this script against other gateways, and we do not claim measured results for them.
What follows is what their own documentation and issue trackers say, and is offered as a starting
point for anyone who wants to run the comparison properly.

- **Cloudflare AI Gateway** documents its spend limits as eventually consistent: *"there may be a
  delay... concurrent bursts can temporarily exceed limits"*
  ([spend limits](https://developers.cloudflare.com/ai-gateway/features/spend-limits/)). That is this
  test's exact scenario, named in the vendor's own docs.
- **LiteLLM** implements pre-call budget reservation backed by Redis. Its tracker carries a report of
  budget checks being bypassed ([#26672](https://github.com/BerriAI/litellm/issues/26672), open as of
  2026-07-28) and one noting that the reservation does not cover every scope
  ([#34101](https://github.com/BerriAI/litellm/issues/34101), open) — that same issue records that
  several other scopes already do reserve atomically, so this is a coverage gap rather than a missing
  mechanism. A third report we previously cited
  ([#27381](https://github.com/BerriAI/litellm/issues/27381)) has since been closed.

The architectural difference is not that atomicity is impossible elsewhere — it plainly is not.
Redis executes Lua scripts and `MULTI`/`EXEC` transactions atomically, so a remote counter can do a
correct read-modify-write, and LiteLLM's reservation is built on exactly that.

The difference is what atomicity *costs* you, and how many places have to agree. Their version needs
a Redis you deploy, secure, and keep available, and it leaves the spend counter in a different system
from the record of what was spent — two stores to keep consistent, and a budget that stops being
enforced the moment the second one is unreachable. Ours is a row in the same transaction as the
admission decision, in the same file as the ledger it is derived from, with nothing to deploy and
nothing to reconcile. Same guarantee; one moving part instead of two.

## Requirements

`sh`, `curl`, and `sqlite3` (used to read the ledger back and check the invariant directly). The
script uses `target/release/pennyprompt` if present, honours `PENNYPROMPT_BIN`, and otherwise builds
the binary with `cargo`.

Ports default to `18585`/`18586` to avoid colliding with a running instance; override with
`PENNY_PROXY_PORT` and `PENNY_ADMIN_PORT`.

## In CI

The `Concurrency Proof` job in `.github/workflows/ci.yml` runs this on every push, so the guarantee
is a standing regression test and not a claim that rots. It is the same script and the same
assertions documented above — nothing about the CI path is special-cased.
