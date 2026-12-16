# Solve optimization review

**Baseline:** Solve 0.3.3, commit `66e612d`.

**Scope:** runtime, controllers, collections, graph compilation, Lookup and
recovery, benchmarks, and tests. Findings and measurements below describe the
baseline commit, not the results of subsequent changes.

## Implementation progress

- [x] 1. Cap each start at four attempts, in addition to the rolling budget.
  Filter only the failing target's history between timer-driven sweeps.
- [x] 2. Reuse a managed subscription ref across attachment retries. A replay
  returns the current snapshot without creating another stream.
- [x] 3. Share one second of optional handshake waits per reconciliation.
  Service one retry target per mailbox turn. Reject self-subscription with
  `{:error, :reentrant_subscribe}` before registering interest.
  This does not bound user callbacks, mandatory startup or supervisor work.
- [x] 4. Drop inherited PID interests on confirmed death. Keep explicit PID
  reads and live rebindings. The 20-restart probe now prints `%{}`.
- [x] 5. Probe ready addresses FIFO. Keep discovery timers and probes across
  target changes; restore only the current wanted set. Gated probes now run
  `1, 2, 3, 1, 2, 3` without a failed address jumping the queue.
- [x] 6. Project snapshots for retained literal singletons only on delivery.
  Filter real revisions directly into ordered collections. Dynamic callbacks
  still get a complete context without retaining a second projection cache.
- [x] 7. Reuse validated IDs, skip unchanged collection builds and remove a
  crashed child directly before restart. Keep callback and binding updates.
- [x] 8. Seed binding versions from startup values. A four-binding sink now
  gets zero duplicate messages; both aliases still get newer live handshakes.
  Collection children share versions, not subscription refs.
- [x] 9. Index targets and refs by PID. Store one key directly and allocate a
  set only for multiple registrations. See [SubscriberIndex][index].
- [x] 10. Reuse Lookup event maps for matching IDs, routes and event lists.
  Keep full snapshots. A change to the transport protocol is deferred.
- [x] 11. Index connected owner counts by exact PID/target for visibility.
  Staged recovery does not count until the binding is ready.
- [x] 12. Keep eager reconciliation. The [diamond regression][diamond] shows
  why suppressing intermediate starts changes subscriber-visible behavior.
- [x] 13. Reuse local name resolution and charge its time to acquisition.
  The counting registry now sees 1, 1, 1 calls. Remote recovery work remains
  a profiling candidate, not a change to the remote protocol.
- [x] 14. Build reverse edges once. Cycle diagnostics follow only unresolved
  edges. With a 512-node chain feeding a two-node cycle, visits fell from
  131,843 to 3. A differential check of 700 generated graphs matched the
  baseline exactly (380 valid graphs and 320 errors).
- [x] 15. Dispatch through a generated arity map and build only the required
  arguments. Group definitions by name once when validating declared events.
- [x] 16. Document bulk construction. Limit inspection to the requested value
  prefix and validate reorder permutations in a single pass.
- [x] 17. Run each scenario in a fresh task. Wait for versioned pushes, check
  installed values and detach before stopping. Measure [bursts][burst] too.
- [x] 18. Run PID-only timeout tests in parallel with unnamed supervised
  fixtures. Wait for the retry drain before checking stale-token effects.

See [runtime_retry_test.exs](../test/solve/runtime_retry_test.exs) for the
regressions covering the first three slices. The next two are covered in
[lookup_recovery_test.exs](../test/solve/lookup_recovery_test.exs). See
[optimization_test.exs][23] for projection and collection operation counts.

**Follow-up probe (6–7):** over 11 ticks with 4,000 rows, the static singleton
ran zero filter calls. Repeated unchanged `collect/1` results triggered zero
materializations, down from 11 before slice 7. Median coordinator reductions
per tick in that second probe fell from 396,346 to 224,484. These are local
measurements; the tests assert operation counts rather than timings.

**Follow-up probe (9):** median explicit teardown reductions over five runs,
with one registration per PID, excluding setup. Doubling registrations now
roughly doubles work. [Disconnect tests][wave] also cover multiple targets
and mixed subscription kinds on one PID.

|  PIDs | Runtime reductions | Controller reductions |
| ----: | -----------------: | --------------------: |
|   500 |             31,645 |                23,537 |
| 1,000 |             63,174 |                47,891 |
| 2,000 |            124,420 |                93,261 |

At 2,000 PIDs, the copied state (`:erts_debug.size/1`) grew from 48,796 to
62,112 words in the app and 57,885 to 71,335 in the controller. After GC,
process memory grew from 746 KB to 1,117 KB in the app and stayed at about
1,117 KB in the controller. Heap allocation varies in steps; neither number
is a per-registration memory guarantee.

**Follow-up probe (10–11):** run `mix run bench/lookup.exs`. At 4,000 rows,
one edit rebuilt zero event maps instead of 4,000. Median receiver reductions
fell from 111,062 to 71,490. The post-GC heap stayed at 318,187 words. The
full message still measured 226,017 external bytes. A paused second consumer
queued all 20 pushes; this optimization does not reduce transport costs.

For synthetic accepted item pushes over 1,024 rows, median reductions per
update fell from 6,800 to 97 with one alias per row, compared with 115 to 96
through one PID. The index adds one entry per visible PID/target. These are
local measurements, not guaranteed timings or network byte counts.

**Follow-up probe (15–16):** in a seven-run median of 50,000 direct calls,
the first and last of 128 events took 6.13 and 6.09 ms, versus 9.02 and
13.57 ms before this slice. At 4,000 integer IDs, inspection with `limit: 3`
fell from about 16,800 to 290 reductions. Keyword formatting can still require
checking trailing IDs, but not fetching their values. All 294 combinations of
sample input, limit, width and syntax colors matched the previous formatter.
Reordering 4,000 IDs took about 28 vs 64 ms per 100 calls, though reductions
rose from about 7,900 to 9,900 per call.

**Follow-up probe (17):** `mix run bench/runtime.exs` now checks 18 cases,
each with five warmups and 31 measured changes. The caller retained no updates
or Lookup bindings, down from 12 updates and six bindings immediately before
this slice. All 100-read warm loops made zero coordinator calls.

At 4,000 rows, observed p50/p95 times in microseconds on the local VM:

| Scenario      | Publication | Convergence | Lookup install |
| ------------- | ----------: | ----------: | -------------: |
| Edit, one sum |     167/207 |     261/459 |      403/1,112 |
| Edit, four    |     266/349 |     433/766 |      522/1,273 |
| Filtered      |     138/144 |   407/1,071 |      410/1,101 |
| Unrelated     |           - |       29/34 |              - |
| Reorder       | 4,419/5,101 | 4,645/5,279 |        634/972 |
| Churn         | 4,570/5,604 | 4,784/5,799 |      475/1,028 |

Publication and convergence both start at dispatch. Publication measures
receipt of the coordinator's collection push, not an internal timestamp.
Lookup installation is timed after the sums arrive. A tick unrelated to the
collection produces no collection push. Structural cases include the cost of
broadcasting the layout change to all children. The old polling measurements
are not comparable to these latencies.

**Follow-up probe (18):** `mix test --seed 230126` with 269 tests went from
40.9 s to 14.0 s (5.7 s async, 8.2 s sync). Both [raw][54] and [Lookup][55]
still assert the actual 5,000 ms call timeout and queued request behavior.
Tests that change distribution, configuration or tracing stay synchronous.

[index]: ../lib/solve/subscriber_index.ex
[burst]: ../bench/lookup.exs#L122-L194
[wave]: ../test/solve/unsubscribe_test.exs#L554-L594
[diamond]: ../test/solve/audit_regression_test.exs#L144-L167

## Review priorities

**Start by bounding retries and making dependency subscriptions idempotent.**
Three attachments to one suspended controller blocked an unrelated request for
nearly three seconds. One timed-out attachment left two subscriptions delivering
every later update.

For healthy apps, start with findings 6–9. A tick unrelated to collection
contents ran 4,000 unnecessary predicate calls, and doubling subscribers from
1,000 to 2,000 roughly quadrupled teardown work. These are better first targets
than changing the collection protocol or graph scheduling, both of which affect
observable behavior.

- **First** (1–5: startup, attachments, ownership, watcher scheduling). Add
  regressions for reproduced stalls, duplicate work, retained state and
  starvation.
- **Next** (6–9: projection, collection reconciliation, startup delivery,
  unsubscribe). Reduce work without changing which values controllers observe.
- **Workload-dependent** (10–16: snapshot fan-out, Lookup, graph shape,
  helpers). Profile the relevant workload first. Separate internal improvements
  from protocol or lifecycle changes.
- **Measurement** (17–18: benchmark isolation and test latency). Fix benchmark
  isolation before comparing patches. Keep real timeout and peer coverage.

## Evidence and limits

Local runs used Elixir 1.20.4, OTP 29.1.1, 64-bit BEAM, 32 online schedulers.
From the repository root:

```sh
mix test --seed 0
mix test --seed 0 --slowest 12
mix run bench/runtime.exs
```

Both test runs passed **234 tests** in 31.7 s each. In the first benchmark run,
all six size/fan-out cases reported **zero coordinator messages for 100 warm
reads**. At 4,000 items, the coordinator recorded 1,462 reductions with one sum
dependent and 2,939 with four. This does not measure work in the Lookup consumer
or the sum controllers.

The other numbers below are local diagnostic probes, not output from the stock
benchmark. They used small `mix run` fixtures, `:erlang.trace_pattern/3` call
counts as in [optimization_test.exs][1], `Process.info(pid, :reductions)` deltas
and `:timer.tc/1`. Timing runs were separate from tracing. Reductions indicate
BEAM work, not elapsed time or bytes. The workloads and reproduction steps are
given with each finding. No physical-network performance or cross-version
speedup is inferred.

## First: bound failure and recovery work

### 1. A series of slow starts can retry indefinitely

[Runtime.start_target/6][2] retries immediately after every failed start.
[record_failure/3][3] stops the app only when **four failures fit in five
seconds**. The controller timeout bounds one attempt, not the sequence. With
repeated five-second timeouts, the previous failure can expire before the next
one is recorded. Startup or a later replacement can then block the coordinator
indefinitely.

**Reproduced:** use a controller whose `init/2` sleeps past
`controller_start_timeout: 1_800` on the first four attempts, then succeeds on
the fifth. Startup succeeded after 7.20 s and retained only three timestamps. A
controller that always times out at that interval has no independent stopping
condition.

**Change:** add a consecutive-attempt cap or a total deadline for a single start
operation, in addition to the rolling per-target budget. For example, permit the
initial attempt plus three retries even if older timestamps expire. Document
this policy change. Check only the failing target's timestamps on the hot path;
the existing idle timer can prune other targets instead of rebuilding the whole
history on every failure.

**Verify:** exercise fast failures, spaced failures, replacement, expiry while
idle and remove/recreate of the same ID. Check the final error and that the
supervisor and any partially started children exit. Keep the existing [restart
history][4] and [startup ownership][5] cases.

### 2. A timed-out dependency subscription can leave duplicate streams

[Runtime.sync_single_binding/5][6] receives no ref if the call times out. That
does not cancel the request already in the source mailbox.
[`Controller.__handle_dependency_subscribe__/3`][7] allocates a fresh ref on
**every** request. The bounded retry chain limits attempts, but does not make
those requests idempotent.

**Reproduced:** suspend the source, activate one dependent, wait for the first
request and its retry to queue, then resume. The source retained **two refs for
one dependent/key**, while the coordinator tracked one. A single subsequent
change delivered two messages to the dependent. Its version check discarded the
duplicate only after delivery. This persists beyond successful attachment, until
cleanup such as subscriber death.

**Change:** give a managed attachment a stable identity across retries, scoped
to the source instance, dependent instance and binding key. Return the existing
ref with a **fresh** coherent snapshot on replay. Retire that identity on detach
or replacement. Do not merge distinct aliases, encoded subscriptions or
independent low-level subscriptions.

**Verify:** count physical refs and received messages, not just hook invocations
or retry timers. Repeat with multiple timeouts, two different alias keys, target
death and a new source generation. A runnable reproduction is below.

### 3. Serial one-second handshakes block unrelated coordinator requests

[Binding synchronization][8], [retirement][9] and [subscriber reattachment][10]
perform synchronous calls **inside the one app GenServer**. The [one-second
controller timeouts][11] do not bound a whole reconciliation. A controller
subscribing to itself via the coordinator can also wait for a reply it cannot
process while blocked.

**Reproduced:** activate three collection children depending on the same
suspended singleton. Once the first dependency call was queued, an unrelated
`Solve.controller_pid(app, :gate)` took **2.998 s**. More blocked calls can
exceed the public five-second outer timeout. The self-subscription setup in
[lookup_unsubscribe_test.exs][12] also spent about one second waiting.

**Change:** first avoid repeatedly waiting on an already timed-out PID in the
same pass. Defer remaining attachments under a shared work budget, preserving
generation/token fencing and fairness between targets. Reject self-subscription
rather than returning a cached snapshot or scheduling a retry. Only then
consider batching registrations per controller. Keep the coordinator as
request sender so a delayed attach cannot overtake detach/reacquisition. Do not
turn acknowledged raw unsubscribe into a cast.

**Verify:** sweep 1/3/10 waiting dependents and observers. Track unrelated call
latency, mailbox depth, total attempts and convergence after resume. Timeouts
alone must not restart healthy controllers or reset exhausted retry chains.

### 4. Named restarts can retain one dead PID binding per restart

[Recovery.retain_previous/2][13] preserves old interests when a name moves to
another live app. If a local name is read **after restart but before the old
DOWN is handled**, it also creates PID ownership for the already-dead instance.
[after_down/3][14] then marks that synthetic PID binding unavailable rather than
removing it.

**Reproduced:** acquire only `Lookup.solve(name, :source)`. Stop and restart
under the same name, read through the name, then forward the old tagged DOWN.
Repeat 20 times and unsubscribe through the name. The active cache had **zero
apps** but `Lookup.Recovery.bindings/0` had **20 unavailable PIDs**. Calling
`cleanup/0` instead of forwarding each DOWN produced the same retention. These
are metadata entries, not 20 running watchers.

**Change:** distinguish interests explicitly acquired by PID from those retained
solely for a live alias rebind. Do not create synthetic ownership for a
confirmed-dead local PID; discard synthetic-only targets on confirmed death.
Preserve independent PID targets, live old apps, other aliases and recoverable
`:noconnection` cases. No remote liveness query is needed.

**Verify:** extend [alias churn coverage][15] to assert both cache and recovery
state for each DOWN/read ordering, including a real explicit PID interest that
must remain unavailable.

### 5. The watcher can starve a ready address or postpone its next attempt

[Watcher.launch/1][16] scans the entries map for the first ready address after
each probe. Map order is not a fairness policy. Separately, adding an offline
target [changes the binding token][17]; [watcher sync][18] cancels and recreates
its timer or probe.

- **Fairness probe:** use three gated `:via` resolvers, 10 ms initial/max delay,
  zero jitter. Hold each probe until the other two addresses are ready, then
  return missing. The first 12 probes alternated `1, 2` six times; address 3
  never ran. This is a stress case where probe duration exceeds retry delay.
- **Timer probe:** with a fixed 10 s delay, a repeated offline read kept the
  timer. Adding a different target about 200 ms into the wait replaced it with a
  fresh 10 s timer. Continuous additions can keep moving discovery back.

**Change:** queue ready addresses FIFO with a token check when dequeued. Keep
one probe in flight and bound stale queue entries. Separate discovery scheduling
from changes to the wanted target set, or carry the existing due time across
token changes. Revalidate current intent before committing results. Avoid
copying and rebuilding every pending entry on unrelated changes in
[Recovery.sync/0][19] if multi-address churn is common.

**Verify:** use a controlled resolver like [Gate][20]. All initially ready
addresses should get a turn before a requeued failure jumps ahead. Test new
targets, cancellation, stale timers, node-up acceleration and watcher death
without overlapping probes or restoring canceled targets.

## Next: reduce common-path work

The following two probes used rows exposing `%{value: 0}`, a separate `:tick`
singleton, and a fresh app per size. Each cell is the median coordinator
reductions over 11 changes, including a cheap `controller_pid/2` synchronization
call after the source processed the event.

Both cases depend on `:tick`. In the first, the singleton also depends on a
filtered collection that did not change. In the second, `collect/1` returns
the same ordered entries on every tick.

| Work per tick        | 1,000 rows | 2,000 rows | 4,000 rows |
| -------------------- | ---------: | ---------: | ---------: |
| Static singleton     |     12,418 |     24,526 |     48,833 |
| Unchanged collection |    106,264 |    207,417 |    410,592 |

### 6. Do not re-filter unchanged collections on unrelated updates

[reconciliation_inputs/2][21] builds the entire dependency context for active
targets before determining what needs delivery. [binding_value/2][22] filters
all rows into a list, then builds a collection. In the first probe above, a
single tick ran the always-true predicate **4,000 times** and produced **zero**
coordinator dependency messages. The healthy singleton subscription had already
delivered the tick directly.

**Change:** for retained singletons with literal params, skip projection when
only a healthy direct binding's value changed. Project a snapshot binding only
when its version needs delivery. Where dynamic `params/1` or `collect/1` needs
the complete context, consider reusing the latest deterministic projection per
binding and source version, bounded to one version. Never cache arbitrary params
or collect results or skip required lifecycle checks.

For actual collection revisions, fuse filtering and ordered construction to
avoid the intermediate list. If filtering still dominates, evaluate a changed ID
alone for simple value edits; fall back to ordered reconstruction on membership
flips or reorder. An entering item must appear in source order, not simply at
the end.

**Verify:** trace zero predicate calls for the unrelated static case, correct
projections for real edits and exactly one installed version per binding. Cover
aliases, stopped sources, replacements, filter flips and equal-value/new-version
exposure. Keep [existing projection guarantees][23] unless deliberately
tightening operation counts.

### 7. Reuse collection validation and skip unchanged materialization

[normalize_entries/2][24] discards the set of unique IDs.
[reconcile_items/4][25] creates it again. The caller maps IDs again and
[materialize_collection/3][26] gathers entries, rebuilds items and looks up
targets again for routes. In the second probe, 4,000 rows meant 4,000
normalizations, 4,000 binding synchronizations, one full rebuild and **no
publication**. This is an upstream `collect/1` rerun, not the already optimized
ordinary child-edit path.

**Change:** pass the validated set to reconciliation. Track changes to
**running** IDs, order, values and PIDs as targets are reconciled. Reuse the
previous snapshot when none changed; otherwise build IDs, items and routes in
one traversal of live records. Skip unchanged retry-state writes in
[finish_binding_retry/5][27]. A child crash can remove just that ID and route
before restart instead of rebuilding all surviving records twice.

**Verify:** no rebuild on a no-op or callback-only change, but callbacks and
changed dependency bindings must still reach retained children. Validate all
entries before lifecycle effects. Test falsy params, duplicates, `1` vs `1.0`,
reorder, same-value replacement with a new PID, and the required
stop-before-restart notification. An arbitrary `collect/1` result still needs
linear validation.

### 8. Avoid sending a new controller data it already received at startup

[start_target/6][28] supplies dependencies and versions in the child options,
then initializes `bindings: %{}`. [sync_snapshot_binding/5 and
sync_single_binding/5][29] send the same data again. [The receiver][30] rejects
equal versions, but the message and any large snapshot have already crossed a
process boundary.

**Reproduced:** the static sink in finding 6 received two startup dependency
messages, one containing the whole collection, and performed zero additional
exposure refreshes. The cost repeats for every new dependent, including every
child of a dependent collection.

**Change:** seed snapshot-binding metadata from the versions supplied at
initialization. Still subscribe to live singletons and store their refs;
suppress only the redundant startup delivery when the returned version is
already installed. A live handshake can be **newer** than the coordinator.
Compute the shared dependency-version map once per stable source reconciliation
rather than once per starting child.

**Verify:** count sends in addition to `deps_changed/3` calls. Require zero
duplicate seed deliveries and a successful newer handshake in a controlled
startup race. Check restart, inactive dependencies, aliases and subsequent
revisions.

### 9. Index subscriptions by subscriber to avoid quadratic teardown

[Runtime.unregister_subscriber/3 and remove_subscriber/2][31] scan other targets
to retain a monitor or remove a dead PID. [Controller deletion and DOWN
cleanup][32] similarly scan subscription refs. A single pass per PID is still
quadratic across a large disconnect wave.

Median total reductions for five fresh teardown runs, excluding setup. Each PID
held one subscription. The two paths were measured independently: distinct
absent IDs of one valid collection (no child handshake), and external
subscribers on one live controller.

Each run removed PIDs one at a time using `Solve.unsubscribe/3` in the
runtime and `unsubscribe_external/2` in the controller.

|  PIDs | Runtime reductions | Controller reductions |
| ----: | -----------------: | --------------------: |
|   500 |          1,411,661 |             1,157,163 |
| 1,000 |          5,613,907 |             4,601,161 |
| 2,000 |         22,329,890 |            18,401,141 |

**Change:** store target membership alongside each app subscriber monitor and
refs alongside each controller subscriber monitor. Delete only the affected
entries; demonitor on the last one. Index [pending attachments][9] by target if
retirement scans are significant. The trade-off is extra memory and writes on
subscribe, so compare steady-state heap size too.

**Verify:** double the number of unrelated subscriptions and check that total
removal work no longer quadruples. Exercise explicit removal and mass DOWN,
duplicate subscriptions, multiple refs on one PID, stale monitors, retry
cancellation, the mandatory app observer and raw detachment even without an app
registration.

## Workload-dependent opportunities

### 10. Separate collection snapshot transport from Lookup augmentation

[refresh_collection_value/2][33] already updates one item locally. But
[notify/3][34] sends full values and routes to collection subscribers, and
changed collection bindings send full projected values.
[Lookup.augment_value/1][35] validates every row and rebuilds every `events_`
map on each accepted collection push. Building one shared envelope does not
eliminate per-recipient message copying.

One row changed per update; one `:set` event per row, integer IDs, no sum
controllers. The owner acquired `Lookup.collection/2` once. After five warm-ups,
31 samples timed **only** `Lookup.handle_message/1` on received updates, not
delivery, rendering or network time.

Calls count `direct_events/2` invocations per push. Bytes come from
`:erlang.external_size(message)`. Reductions are medians for the owner.

|  Rows | Calls |   Bytes | Reductions | p50 / p95 µs |
| ----: | ----: | ------: | ---------: | -----------: |
| 1,000 | 1,000 |  55,017 |     27,804 |    200 / 348 |
| 2,000 | 2,000 | 112,017 |     56,070 |    387 / 647 |
| 4,000 | 4,000 | 226,017 |    111,037 |  520 / 1,923 |

External term size is a serialization estimate, **not** measured network traffic
or heap usage. For a view needing one row, acquiring
`Lookup.solve(app, {source, id})` instead of the collection avoids this work
today, but does not provide membership/order updates.

**Change in stages:** first benchmark reusing event maps when the PID and event
list are unchanged. This can reduce allocations but still scans rows. If fan-out
or mailbox growth dominates, prototype a private versioned change path for
managed recipients, with the coordinator as sole writer. Apply each batch
atomically against the expected base; fall back to a full snapshot on gaps,
initial acquisition, recovery or incompatible peers. Keep raw public updates
complete. Do not introduce independent child writers or reorder messages.

**Verify:** measure bytes, receiver reductions, heap and peak queue length for
bursts, multiple recipients and a deliberately slow consumer. Compare every
installed result with full snapshots, including reordered IDs, stale versions,
reserved `events_` collisions and same-value PID replacement. Preserve
newer-version exposure even when the dependency hook correctly skips equal data.

### 11. Lookup update visibility scales with all retained addresses

[Lookup.accept_update/2][36] calls [Recovery.visible?/2][37], which scans
bindings to find a connected address owning the PID/target. This is on accepted
**pushes**, not already-owned warm reads.

**Reproduced:** one consumer acquired distinct active rows in one app via either
one PID or one `:via` alias per row. Median reductions per accepted item push
over five batches were **121 vs 1,792** at 256 rows and **119 vs 6,801** at
1,024. Most single-address users will not see this cost. The retained metadata
in finding 4 can also lengthen scans.

**Change:** after fixing retention, consider an owner-local index of connected
addresses per exact `{pid, target}`. Update it only at ownership/phase
transitions, not on warm reads. Verify shared aliases splitting, a healthy PID
alongside a reconnecting alias, hidden partial recovery, cancellation and
last-ref cleanup. Do not make a staged ref visible merely because it exists.

### 12. Layered diamonds can multiply controller replacements

[reconcile_dependents/2][38] recursively descends each changed branch before
visiting the next sibling. The preordered direct-dependent lists do not
deduplicate joins across branches. This matters when **lifecycle changes
synchronously change snapshots**, not every ordinary push.

**Reproduced:** one root, two nodes per layer each depending on the full
preceding layer, then one join. Each non-root uses the sum of its inputs as
params and exposes that initial number. Changing the root from 0 to 1 produced:

| Two-node layers | Sources | Starts per root edit | Join updates |
| --------------: | ------: | -------------------: | -----------: |
|               1 |       4 |                    4 |            2 |
|               4 |      10 |                   46 |           16 |
|               6 |      14 |                  190 |           64 |

**Decision:** keep eager behavior. The join really observes different inputs.
A simple visited set can leave it stale; a topologically ordered dirty queue can
suppress observable starts, callbacks and updates. Prefer stable params with
`expose/3` or `deps_changed/3` when an aggregate is data rather than identity.
Any future single-pass policy should be opt-in and compare lifecycle traces,
final state and latency. Do not silently coalesce independent mailbox events
or crash/stop transitions.

### 13. Avoid double resolution on local cold misses and redundant recovery work

[Lookup.cached_pid/1][39] resolves a previously used local name, then
[acquire/3][40] resolves it again on a target miss. A counting `:via` registry
observed **1, 1, 2** calls for first target, repeated target, then a different
uncached target. Carry the resolution result through that one read, respecting
the acquisition deadline. Preserve live local rebinding, remote-name pinning on
hits and fresh resolution for remote misses and named dispatch.

Two further code-inspection candidates if recovery dominates:
[Transport.probe!/2][41] can issue sequential remote `whereis` and `alive?` RPCs
for a registered name, and [restore/3][42] revisits already staged targets on
every partial round. Measure resolving and checking a remote name in one
request, and tracking missing targets instead of rescanning a large restored
prefix. Keep explicit PID semantics, owner-sent subscriptions, the shared
deadline, token checks and full-set readiness. Trace real peers; require zero
new warm-path queries.

### 14. Reduce repeated graph compilation and cycle-diagnostic work

[Topological sorting][43] builds the reverse adjacency map, then
[ordered_dependents/2][44] builds it again and sorts lists by rank. Reuse the
map from Kahn's algorithm or construct ordered lists by prepending dependents in
reverse topological order. This is startup work per source, not per collection
ID.

More significant for invalid graphs: [find_cycle/1][45] starts with an empty
visited set for each root, and [do_find_cycle/4][46] linearly searches the
current stack. A deliberately worst-ordered 512-node acyclic chain plus a
disjoint two-node cycle visited last caused **131,331 DFS calls**. Restrict
diagnostics to Kahn's unresolved nodes and carry completed and active sets
across traversals, retaining a path for the error. Verify a closed, correct
cycle, direct-dependent order and canonicalized aliased edges.

### 15. Use generated event metadata once per dispatch

[`Controller.__handle_event__/3`][47] scans `module.__events__()` before using
generated arity clauses. [event_args/6][48] builds a five-argument list and
takes a prefix. A seven-run median of 50,000 direct no-op arity-two handler
calls, excluding mailbox delivery, measured **7.43 vs 11.41 ms** for the first
vs last of 128 events, but only **7.30 vs 7.48 ms** with four events.

For event-heavy controllers, generate one non-raising event-to-arity lookup with
an unknown-event branch, then build only the required arguments. At compile
time, [group definitions by name once][49] rather than scanning all definitions
per event. Preserve declaration errors, logging/discard of undeclared events,
callback context restoration, all handler arities and fixed-plus-runtime
payloads. Low priority for small event lists.

### 16. Prefer bulk collection building and bounded inspection

[Collection.put/3][50] appends a **new** ID with `ids ++ [id]`. Inserting N
distinct keys this way copies list prefixes quadratically. Replacing an existing
item does not. At 4,000 pairs, the seven-run median was **12.57 ms** for a
`put/3` loop vs **0.58 ms** for the existing `Collection.new/1`. Document the
bulk constructor first; it rejects duplicates rather than overwriting them. Do
not change the public ordered-list representation for this case alone.

[Inspect][51] calls `to_list/1` before the output limit is applied. Even
`inspect(c, limit: 3)` took about 4,858 vs 16,326 reductions at 1,000 vs 4,000
rows. Render a bounded prefix with correct truncation and unlimited-output
behavior. If reordering is hot, [reorder/2][52] can validate membership and
uniqueness in one pass without building two sets and a keys list. Test exact
numeric IDs, nil values, invalid permutations and current inspect formatting.

## Measurement and developer feedback

### 17. Isolate benchmark runs and measure actual consumption

[bench/runtime.exs][53] measures one change per scenario, calls
`Controller.subscribe/1` repeatedly while polling the sums and sleeps 1 ms
between attempts. These calls register observers; the sleep is comparable to the
reported update time. The owner never passes the collection push to Lookup.
`cleanup/0` after stopping the app is not unsubscribe.

**Observed:** running `Code.require_file("bench/runtime.exs")` in a `mix run -e`
owner and inspecting it afterward showed six queued collection updates and six
unavailable PID bindings. Earlier cases can affect later samples through
retained terms and garbage collection.

**Change:** use a fresh owner per scenario or explicitly unsubscribe before
stopping, consume the expected versioned updates and check for leftover state.
Subscribe to sums before timing, wait for their matching replies rather than
polling, and time coordinator acceptance, dependent convergence and Lookup
installation separately. Warm up and repeat with changing values. Report
p50/p95, reductions by process, queue depth and memory for unfiltered, filtered,
unrelated edits, reorder, churn and slow consumers. Gate CI on operation counts
and invariants, not microsecond thresholds.

### 18. Parallelize isolated timeout tests without weakening contracts

`mix test --seed 0 --slowest 12` attributed **24.7 of 31.7 s** to the slowest
twelve tests. The two real outer timeout cases alone took five seconds each
([raw][54], [Lookup][55]). Move PID-only cases with isolated fixtures into
separate async modules where safe. Use controlled barriers for repeated
ordering/token permutations; keep real public timeout tests. Global tracing,
application configuration, distribution changes and shared names must remain
isolated. Compare normal `mix test` runs for wall time; `--slowest` itself
serializes execution.

## Runnable reproductions

These probes use the existing [test fixture][56] from the repository root. Run
each in a fresh VM.

### Duplicate attachment (finding 2)

Create one new row while the catalog is suspended. The probe waits for queued
requests rather than guessing when a retry fired. It prints `2` on this
baseline and `1` after slice 2. If the internal request shape changes, update
the queue matcher accordingly.

```sh
mix run -r test/support/lookup_recovery_helper.exs -e '
  app = Solve.LookupRecoveryFixture.App.boot(nil)
  src = Solve.controller_pid(app, :catalog)
  :sys.suspend(app)
  Solve.Controller.dispatch(src, :set, [{1, :int}, {1.0, :float}, {2, :new}])
  :sys.get_state(src)
  :sys.suspend(src)
  :sys.resume(app)
  try do
    true = Enum.any?(1..300, fn _ ->
      Process.sleep(10)
      {:messages, msgs} = Process.info(src, :messages)
      Enum.count(msgs, fn msg ->
        match?({:"$gen_call", _, {:subscribe_dependency, _, :catalog}}, msg)
      end) >= 2
    end)
  after
    :sys.resume(src)
  end
  child = Solve.controller_pid(app, {:items, 2})
  subs = :sys.get_state(src).subscribers
  IO.inspect(Enum.count(subs, fn {_, s} -> s.subscriber == child end))
  GenServer.stop(app)
'
```

### Retained PID bindings (finding 4)

The caller never acquires an explicit PID. After releasing its only named
interest, this prints `%{unavailable: 20}` on the baseline. The target is `%{}`.

```sh
mix run -r test/support/lookup_recovery_helper.exs -e '
  alias Solve.Lookup
  alias Solve.LookupRecoveryFixture.App
  name = :review_rebind
  first = App.boot(name)
  Lookup.solve(name, :source)
  last = Enum.reduce(1..20, first, fn _, old ->
    GenServer.stop(old)
    replacement = App.boot(name)
    Lookup.solve(name, :source)
    receive do
      {:solve_lookup_down, _, :process, ^old, _} = down ->
        Lookup.handle_message(down)
    after
      1_000 -> raise "missing DOWN"
    end
    replacement
  end)
  Lookup.unsubscribe(name, :source)
  GenServer.stop(last)
  Lookup.Recovery.bindings()
  |> Enum.frequencies_by(fn {_, b} -> b.phase end)
  |> IO.inspect()
'
```

## Validation for future patches

1. Add focused count/ordering regressions before each change. Run the affected
   tests plus `test/solve/optimization_test.exs`,
   `test/solve/audit_regression_test.exs` and the dependency-hook suites. Assert
   both logical state and physical refs, monitors, timers and messages.
2. For Lookup or subscription work, run both unsubscribe suites,
   `lookup_recovery_test.exs` and the real-peer `lookup_remote_test.exs`. Retain
   zero-query warm reads, exact targets, version fences, owner ordering and
   cancellation guarantees in [ARCHITECTURE.md][57].
3. Repeat the same workload before and after each patch on the same VM settings.
   Compare throughput and retained memory, including small graphs where an index
   can cost more than a scan. Run `./ci-tests.sh all` on the [supported CI
   matrix][58] before shipping. The baseline above covers only the local
   Elixir/OTP pair.

## Source references

Links point to the current implementation or regression for each baseline
finding. Helper arities and behavior in the baseline text may differ.

[1]: ../test/solve/optimization_test.exs#L712-L732
[2]: ../lib/solve/runtime.ex#L412-L470
[3]: ../lib/solve/runtime.ex#L1025-L1050
[4]: ../test/solve/audit_regression_test.exs#L454-L496
[5]: ../test/solve/audit_regression_test.exs#L553-L591
[6]: ../lib/solve/runtime.ex#L584-L637
[7]: ../lib/solve/controller.ex#L620-L652
[8]: ../lib/solve/runtime.ex#L553-L610
[9]: ../lib/solve/runtime.ex#L728-L753
[10]: ../lib/solve/runtime.ex#L907-L922
[11]: ../lib/solve/controller.ex#L488-L498
[12]: ../test/solve/lookup_unsubscribe_test.exs#L430-L453
[13]: ../lib/solve/lookup/recovery.ex#L219-L237
[14]: ../lib/solve/lookup/recovery.ex#L257-L268
[15]: ../test/solve/lookup_recovery_test.exs#L455-L564
[16]: ../lib/solve/lookup/watcher.ex#L172-L187
[17]: ../lib/solve/lookup/recovery.ex#L34-L52
[18]: ../lib/solve/lookup/watcher.ex#L50-L75
[19]: ../lib/solve/lookup/recovery.ex#L361-L384
[20]: ../test/solve/lookup_recovery_test.exs#L11-L19
[21]: ../lib/solve/runtime.ex#L316-L333
[22]: ../lib/solve/runtime.ex#L714-L726
[23]: ../test/solve/optimization_test.exs#L198-L679
[24]: ../lib/solve/runtime.ex#L1075-L1090
[25]: ../lib/solve/runtime.ex#L335-L377
[26]: ../lib/solve/runtime.ex#L755-L771
[27]: ../lib/solve/runtime.ex#L651-L678
[28]: ../lib/solve/runtime.ex#L402-L470
[29]: ../lib/solve/runtime.ex#L584-L649
[30]: ../lib/solve/controller.ex#L744-L764
[31]: ../lib/solve/runtime.ex#L930-L988
[32]: ../lib/solve/controller.ex#L990-L1059
[33]: ../lib/solve/runtime.ex#L780-L791
[34]: ../lib/solve/runtime.ex#L923-L928
[35]: ../lib/solve/lookup.ex#L710-L761
[36]: ../lib/solve/lookup.ex#L462-L480
[37]: ../lib/solve/lookup/recovery.ex#L65
[38]: ../lib/solve/runtime.ex#L273-L289
[39]: ../lib/solve/lookup.ex#L525-L563
[40]: ../lib/solve/lookup.ex#L582-L622
[41]: ../lib/solve/lookup/transport.ex#L32-L52
[42]: ../lib/solve/lookup.ex#L630-L673
[43]: ../lib/solve/dependency_graph.ex#L280-L320
[44]: ../lib/solve/dependency_graph.ex#L198-L215
[45]: ../lib/solve/dependency_graph.ex#L322-L326
[46]: ../lib/solve/dependency_graph.ex#L328-L338
[47]: ../lib/solve/controller.ex#L704-L726
[48]: ../lib/solve/controller.ex#L891-L899
[49]: ../lib/solve/controller.ex#L310-L364
[50]: ../lib/solve/collection.ex#L50-L55
[51]: ../lib/solve/collection.ex#L121-L154
[52]: ../lib/solve/collection.ex#L70-L91
[53]: ../bench/runtime.exs#L103-L249
[54]: ../test/solve/unsubscribe_test.exs#L769
[55]: ../test/solve/lookup_unsubscribe_test.exs#L813
[56]: ../test/support/lookup_recovery_helper.exs
[57]: ../ARCHITECTURE.md
[58]: ../.github/workflows/ci.yml
