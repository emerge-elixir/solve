# Compiled graph and incremental collections

Status: implemented and validated locally. Section 9 covers the first pass.
Section 10 extends it to retained bindings, structural changes and filters.
Section 11 covers source-specific bindings and shared lifecycle projections.
Base: Solve v0.4.1 (ca7eb0e).
Branch: feat/compiled-graph-and-collections.

## 1. Decision and scope

Keep one independently scheduled GenServer per running controller, including
collection children. Compile the work the coordinator must do, not the user
callbacks themselves. Let each controller continue processing its own events,
mailbox, dependency changes and exposure in its own process.

There are two independently shippable changes:

1. On a singleton value change, visit only dependents whose lifecycle may
   need reconciliation. Keep direct value delivery to every live binding.
2. For an edit to one existing collection row, send just the changed row to
   eligible local dependents. Each callback still sees the complete ordered
   collection. Retain the snapshot path for everything else.

Do not implement either rejected alternative:

- A: a single-process store would serialize controller callbacks and remove
  independent PIDs, mailboxes, failure isolation and restart boundaries.
- B: relaying every dependency through the app would make unrelated traffic
  wait behind lifecycle work. It can also change the values a controller
  observes before it stops.

No new user API, configuration, graph syntax or public message format. Do not
change subscription installation, retry budgets, teardown, supervisor policy
or Lookup recovery in these changes. See section 8 for separate decisions.

## 2. Invariants and evidence

### Observable behavior to preserve

- A local event addressed to a live controller PID does not wait for the app.
  An established singleton stream works while the app is busy. Explicit
  Solve.dispatch/4 still routes through the app; do not promise otherwise.
- Controllers process their own mailboxes serially. Independent controllers
  can make progress concurrently. No global barrier, worker pool, polling,
  debounce, deduplication by source name or graph-wide transaction.
- Preserve the current PID, app, generation and revision admission checks.
  A changed PID matters even when its exposed value is exactly equal.
- Keep eager lifecycle propagation in startup-rank order. A diamond join can
  expose both intermediate and final replacements. Preserve both, including
  their distinct PIDs, versions and subscriber notifications.
- Preserve aliases as separate keys and deliveries. One graph edge does not
  imply one binding. Do not batch keys into one deps_changed/3 invocation.
- Keep full contexts for dynamic params/1 and collect/1. Do not infer purity
  from a callback's return values or skip callback-only changes.
- Preserve startup seeding, newer live handshakes, delayed confirmations,
  bounded retries and successful bindings alongside failed ones.
- Keep one collection writer: the app. A child reports its own value, never
  patches another controller's collection. All callbacks see coherent values.
- Keep raw subscriptions, Lookup, event routes, direct item updates and
  remote recovery compatible. A warm Lookup read still makes zero app calls.

### Why these changes first

Isolated experiments against v0.4.1, OTP 29, four schedulers. These are local
observations, not CI thresholds or production guarantees:

- With 256 fixed singleton dependents, median coordinator reductions per edit
  went from 14,437 to 86. Median convergence barely changed (92 to 86 us).
  The goal is coordinator capacity, not a 168x end-to-end speedup.
- With 4,000 rows and four unfiltered sums, one internal edit message shrank
  from 46,941 to 29 flat words. Two runs of bench/runtime.exs reported median
  convergence of 584/649 us with snapshots and 264/265 us with row edits.
  The public message stayed about 226 KB in external-term representation.
- A relay experiment lost the last value before retirement: the hook saw [1]
  instead of [1, 2]. The direct path must survive a paused coordinator.
- The graph and row-edit prototypes together passed all 273 existing tests.
  The row experiment checked the sender's previous version only. That is not
  proof of receiver state. Add receiver checks and recovery before enabling it.

Reproduce the workloads in the repository. Do not depend on temporary copies
or copy prototype state such as a persistent, app-wide last_edit field.

## 3. Track G: compile the coordinator's work

### G1. Lock down concurrency and routing before changing the runtime

Add focused fixtures in test/solve/compiled_graph_test.exs. Keep global call
counts in the synchronous test/solve/optimization_test.exs suite.

- [x] Start two independent source/sink pairs and capture PIDs before gating
      anything. Prove a blocked handler in one branch does not stop events,
      direct propagation or subscriber notifications in the other branch.
- [x] After a live subscription is established, suspend the app. Send 1 and 2
      directly to a source. The sink's params stop it at 2. Observe both hook
      values before resuming the app, then verify retirement. Do not call the
      app while suspended. Always release gates in an after block.
- [x] Mix fixed, default, disabled, dynamic and collection consumers of one
      source. Include a sink with two aliases and a separate collection input.
      A function returning true is still dynamic. A literal collection still
      needs collect/1. Verify callback arguments, order and counts.
- [x] Count coordinator reconciliation calls for a same-PID revision with N
      fixed sinks and no other work. Expect zero visits after G2, not zero
      deliveries. With K dynamic consumers expect K direct visits, independent
      of N. Use unchanged sink exposures to isolate the source's work.
- [x] Cover source stop, restart, same-value replacement, a stale old PID,
      pending and exhausted bindings, and a dynamic replacement feeding a
      fixed sink. Retain the existing two-replacement diamond regression.

Use explicit gates, versioned messages and per-process barriers. Do not infer
ordering between independent senders or use elapsed time as a correctness test.
First run the behavior tests on the base. Show that the work-count test fails
for the expected extra visits before implementing G2.

### G2. Build the plan once per app instance

In lib/solve/runtime.ex, build_state/4 already receives the validated graph
from Solve.DependencyGraph and normalizes ControllerSpec.default_params/1 to
true. Build the additional index there, after normalization. This is startup
compilation, not macro expansion: controllers/0 can vary between app starts.

Keep the public result of Solve.DependencyGraph.compile/1 unchanged. Reuse its
ordered, source-deduplicated dependents_map. Do not rebuild reverse edges or
sort them a second time. Keep the existing per-key dependency_bindings for
values, aliases, filters and subscriptions.

For each singleton source, filter its ordered list once into a private
revision_dependents index. Classify the dependent, not the producer:

    Dependent spec                     Visit on singleton value change?
    ---------------------------------- --------------------------------
    Singleton, default or literal      No. Direct stream supplies data.
    Singleton, nil or false literal    No. It remains inactive.
    Singleton, unary params function   Yes. Re-evaluate the lifecycle.
    Collection, any params             Yes. Keep normal reconciliation.

For example, if cart feeds a fixed total, a dynamic checkout and a collection
of lines, the full list is [total, checkout, lines] and the revision list is
[checkout, lines]. Total still receives cart directly on every accepted change.

- [x] Derive ordered subsequences in O(vertices + edges) startup work. Store
      names only, never PIDs, app params, snapshots or expanded child IDs.
- [x] Distinguish an intentionally empty list from an unknown case. Default
      unknown cases to full reconciliation, not silence. Reuse unchanged lists
      where useful. Measure the extra startup work and retained index size.
- [x] Test empty graphs, duplicate source aliases, mixed branches and two app
      instances with different specs. Keep graph diagnostics unchanged.

### G3. Select the list only at the accepted revision boundary

- [x] In Runtime.handle_info/2 for Solve.Update, retain admission checks and
      update the target snapshot first. The app still needs that value for
      startup, dynamic callbacks, lifecycle and subscription fallback.
- [x] For an accepted same-generation singleton revision only, traverse the
      revision list. Do not traverse or filter the full list on the hot path.
- [x] For a child target {source, id}, refresh the authoritative collection
      and traverse the full list for source. Fixed sinks still need snapshots
      or edits from the app. Never classify a child as a singleton revision.
- [x] Keep startup, stop, crash, replacement, reattachment and every recursive
      lifecycle change on their existing paths. A dynamic child replacement
      must recurse through its full dependents, even on a pruned first hop.
- [x] Share the existing ordered traversal and early stop/error handling.
      Never use a global visited set. Do not suppress the app's own stream,
      alter a binding retry token or rely on another value change to recover.

Exit: G1 passes, including exact delivery traces and zero fixed-sink visits.
Update ARCHITECTURE.md with the two traversal rules. Track G can ship alone.

## 4. Track C: one-row edits for local collection dependencies

### C1. Specify the wire contract and build the reference tests

Use test/solve/collection_delivery_test.exs for protocol tests. Extend existing
hook, audit and optimization suites where they already own a contract.

- [x] Build a reference runner that sends only full :replace snapshots to a
      second controller with identical initial dependencies and hook state.
      Compare values, ID order, versions, hook inputs, private accumulators,
      exposed changes and notifications at each step, not just the final sum.
- [x] Exercise one row, repeated edits, edits to different IDs, equal values,
      exact 1 versus 1.0 IDs and values, false/nil IDs, aliases, empty sources,
      filters crossing membership, reorders, churn, crash and same-ID restart.
- [x] Assert one compact message per eligible binding per publication, with
      no surrounding items map, ID list or routes. Use a gated sink to inspect
      messages. Structural changes and filtered bindings must still be full.
- [x] Combine a dynamic dependent, a new child, a retained child, two aliases
      and an unrelated source in one turn. Check that the edit cannot escape
      to another source, alias projection, later retry or replacement PID.
- [x] Capture a raw collection push and a Lookup update for the same edit.
      Both must still carry the full snapshot and correct routes. A route-only
      replacement must refresh event handles even when the data is equal.

The compact-message tests should fail on the base; the reference behavior
should already pass. Keep the existing snapshot path as the fallback oracle.

### C2. Add receiver support before emitting edits

Files: lib/solve/dependency_update.ex and lib/solve/controller.ex. Keep
Solve.Update and Solve.Message unchanged. Proposed private representation:

    %DependencyUpdate{
      app: app_pid, key: binding_key, op: {:collection_edit, {0, r}},
      id: id, value: exposed_row, version: {0, r + 1}
    }

Tagging the operation avoids enlarging every singleton message. The two
versions are collection revisions, never the child's generation/revision.
The row is a complete exposed map, not a field diff. Do not include events or
routes. Keep standalone collection_put/4, delete and reorder semantics intact;
a managed edit may replace an existing row only, never append a missing ID.

- [x] Derive eligible keys once from canonical unfiltered collection bindings.
      Supply them to managed controllers at startup. Default to none for
      standalone controllers. Do not infer eligibility from a map's shape.
- [x] In __handle_dependency_update_message__/2, check app, managed key,
      valid version shapes, consecutive revisions and a plain row map. Ignore
      foreign, malformed, duplicate and stale messages without user callbacks.
- [x] Require the installed binding version to equal the base and the exact
      ID to exist. For a valid edit, replace just that item, retaining ids.
      Reuse the existing collection put logic only after checking membership.
- [x] Install the value and version together. Follow the existing hook and
      exposure path exactly once. deps_changed/3 sees a complete dependency
      map, runs only for exact value changes and precedes expose/3. Preserve
      equal-value version advances and the existing exposure schedule.
- [x] Keep the no-hook fast path. Do not introduce an O(rows) comparison,
      filter pass, reorder check or collection rebuild for every row edit.
      User callbacks that sum every row may still cost O(rows).

### C3. Recover from a missing base without blocking the controller

An ordinary managed stream is local, with one sender and one receiver. A gap
is exceptional. A sender's last sent version is not a receiver acknowledgement.
Update.newer?/2 alone cannot make a partial update safe.

- [x] For a valid newer edit with the wrong installed base or absent row,
      retain the last coherent value and version. Do not run callbacks or
      apply a partial result. Request a full snapshot asynchronously, even
      if no subsequent edit occurs. Never call Solve.subscribe from here.
- [x] Keep at most one outstanding repair token per affected binding key.
      Do not buffer edits or start a polling loop. While pending, do not
      apply more partial edits to that key. Other keys and events continue.
- [x] Send the app the dependent target, PID, generation, key and token. In
      Runtime.handle_info/2 verify the live record and resolve the unfiltered
      source from the validated spec. Never trust a supplied source or create
      subscriber interest. Ignore requests for retired or replaced targets.
- [x] Reply from the same app PID with the current accepted full collection,
      its version and the token, e.g. op: {:collection_repair, token}. Bypass
      sender-side last-sent suppression for this reply. No new registration,
      per-revision history, retry chain or controller-to-controller RPC.
- [x] Accept only the matching reply for this app and key. Install a newer
      snapshot through the normal :replace path. Clear a matching request
      even if already current; never regress or replay a hook. A newer normal
      full replacement also resolves the gap. Ignore obsolete repair tokens.
      Retirement discards pending state; the next PID starts with a full seed.
- [x] Prove the ordering: edits the app sent before the repair reply are
      represented in that snapshot; subsequent edits from that same sender
      follow it. Recovery restores a current value, not a history of lost
      events. Never coalesce normal in-order edits to obtain this behavior.

Inject a missed revision with a controlled receiver. Test a gap followed by
silence, a burst during repair, an intervening full replacement, stale tokens,
retirement during repair and a blocked app with unrelated direct traffic.
Assert one request per pending key, no partial exposure and no retained token.

### C4. Enable the sender for the narrow safe case

In lib/solve/runtime.ex, refresh_collection_value/2 knows the exact edited ID.
Keep publish_collection/4 authoritative. Capture a small descriptor only when
one accepted value change actually advances the collection revision:

    {source_name, exact_id, previous_collection_version, new_version}

Pass it through this reconciliation only. Prefer an explicit argument or a
turn-scoped context, not persistent history. Match the source and both versions
at delivery. A nested lifecycle change must never reuse irrelevant metadata.

- [x] In sync_snapshot_binding/5 preserve the unchanged-version fast path.
      For a retained, local managed binding, use an edit only when the source
      matches, filter is nil, the binding's last seeded/sent version is the
      descriptor base, and the accepted version is its immediate successor.
      Fetch the new row from the accepted items map, not the child process.
- [x] For all other changed bindings send the existing full :replace. This
      includes filtered snapshots, inserts, deletes, reorders, crashes,
      route-only changes, uncertain bases and changes without a descriptor.
      New and restarted targets get full startup seeds, no duplicate message.
- [x] Continue advancing the per-key last sent version on either path. Leave
      source materialization, raw notification, callback updates and lifecycle
      decisions unchanged. Never add a per-edit acknowledgement round trip.
- [x] Test retained collection children and singletons together. One alias
      can receive a compact edit while another receives a filtered snapshot.
      Keep their existing binding order and independent version checks.

Exit: C1-C4 pass, including the reference traces, forced repair, and the full
public message checks. Document the single-writer rule and exceptions to full
internal transport in ARCHITECTURE.md. Keep its description of public snapshots.

## 5. Concurrency and performance validation

Add repeatable fixtures, not machine-specific pass/fail thresholds.

- [x] Add bench/graph.exs. Compare 1, 16 and 256 fixed sinks, then mixed and
      all-dynamic fan-out. Use unchanged sink exposures to isolate coordination
      and a second case with changing exposures to measure the return traffic.
- [x] Run 1, 4 and 16 independent producers concurrently, each with its own
      source and sinks. Include one gated branch. Use distinct payloads and
      per-source sequence numbers. Check every expected delivery per key on
      stable streams. Do not assert an ordering between different senders.
- [x] Measure direct PID dispatch separately from Solve.dispatch/4. Record
      completed events/s, per-branch p50/p95 latency, coordinator and worker
      reductions, queue peaks, drain time, startup and retained plan size.
      Check slow consumers do not hide lost work or starve unrelated streams.
- [x] Extend bench/runtime.exs with an isolated internal message size sample
      using :erts_debug.flat_size/1 and :erlang.external_size/1. Do not count
      a raw push as the internal message. Neither metric is wire throughput.
- [x] Compare 1k/2k/4k rows, one/four sums, filters, unrelated ticks, reorders
      and churn. Report publication and convergence from the same dispatch
      origin; do not add them. Report Lookup installation separately.
- [x] Keep bench/lookup.exs as the negative control. A paused consumer still
      queues full pushes. No claim of smaller public payloads or backpressure.
- [x] Record seed, OTP, Elixir, scheduler count, graph shape and sample count.
      Use fresh owners, warmups, explicit teardown and queue checks. Compare
      base and candidate with the same harness. Investigate extra startup,
      heap, dynamic-only work or tail latency instead of hiding regressions.

CI should check call counts, message shapes and sequence traces. Use the
existing counts/2 tracing helper only in synchronous tests. For generated
traces, log the seed and first differing operation. Test independence with
message barriers, not by requiring a particular scheduler speed.

## 6. Implementation and review order

For each slice, write regressions first, demonstrate the missing behavior or
excess work on the previous tree, then implement and rerun. Keep tests and
implementation together in green commits. Do not weaken existing assertions
merely because a private helper moved; preserve the behavior or cost measured.

- [x] 1. Concurrency contract fixtures and reproducible graph baseline (G1).
- [x] 2. Compiled revision traversal, operation counts and docs (G2-G3).
- [x] 3. Full-snapshot reference runner and collection baseline (C1).
- [x] 4. Private receiver, guarded repair and injected failure tests (C2-C3).
- [x] 5. Enable single-row delivery, differential tests and docs (C4).
- [x] 6. Run mixed-load comparisons and local OTP matrix; record results.

Review G and C independently. If G regresses, route ordinary revisions through
full dependents_map again. If C regresses, stop emitting edits and use full
replacements; keep the decoder until senders are gone. No persisted data or
public protocol migration. This does not add in-place hot-upgrade support.

## 7. Commands and completion criteria

Run in the new worktree, using its own deps and _build directories. The two
new test files and bench/graph.exs become available in their respective slices.

    mix deps.get
    mix test test/solve/{compiled_graph,collection_delivery}_test.exs
    mix test test/solve/{dependency_graph,optimization}_test.exs
    mix test test/solve/audit_regression_test.exs
    mix test test/solve/{runtime_retry,dependency_attachment}_test.exs
    mix test test/solve/{controller_deps_change,deps_changed_runtime}_test.exs
    mix test test/solve/{solve_runtime,lookup,lookup_remote}_test.exs
    ERL_FLAGS='+S 4:4' mix test --seed 77112 --max-cases 8
    ./ci-tests.sh all
    mix docs --warnings-as-errors
    mix run bench/graph.exs
    mix run bench/runtime.exs
    mix run bench/lookup.exs
    git diff --check main...HEAD

Require the existing CI matrix in .github/workflows/ci.yml (OTP 27, 28, 29).
All current tests and new regressions must pass. Check that the public graph
result, callback schedule, direct dispatch, external envelopes, restart and
subscription semantics are unchanged. Review ARCHITECTURE.md against the final
code. Do not bump a version, tag or publish as part of this plan.

## 8. Separate decisions, not prerequisites

- Filtered edits: deferred in the first pass. Section 10 extends C1-C4 for
  stable membership after profiling. It supersedes the unfiltered-only rule
  above. Membership changes and reorders still use full projections.
- Lookup: keep public full snapshots for now. Any later incremental transport
  needs negotiated capability and fallback, shared raw/Lookup ownership rules,
  coherent values and event routes, resubscription after partition, staged
  recovery, mixed-version peers and unsubscribe/reacquisition tests. Never
  silently change the messages a raw subscriber on the same PID receives.
- Monitor-only internal teardown: promising but orthogonal. Prove cleanup
  during retirement, delayed DOWN, trapped exits and suspended sources first.
  Public acknowledged unsubscribe is not a candidate for removal.
- Source-owned binding installation: separately resolve explicit refusal,
  delayed success and startup readiness before removing any retries. A pure
  cast changed the first observable value in the startup probe.
- Do not introduce pure computed nodes or silently merge controllers into
  another process. That would require a separate user-facing API decision.

## 9. Implementation results

On the local Elixir/OTP pairs below, all 287 tests passed with seed 77112,
four schedulers and eight cases. Formatting, warnings-as-errors compilation
and strict Credo passed on each. The exact CI patch releases still need CI.

    1.18.4 / 27.3.4.3     1.19.5 / 28.5     1.20.4 / 29.1.1

On 1.20.4 / 29.1.1, ./ci-tests.sh all also passed with default schedulers,
including Dialyzer. ExDoc built with warnings treated as errors.

### Local comparison with v0.4.1

Use the candidate scripts against both trees. From each root, set BENCH to
this worktree's absolute bench directory and run:

    export MIX_ENV=prod ERL_FLAGS='+S 4:4'
    mix run "$BENCH/graph.exs"
    mix run "$BENCH/runtime.exs"
    mix run "$BENCH/lookup.exs"

Elixir 1.20.4, OTP 29.1.1. Median of three runs of graph and runtime, with
identical deterministic inputs. Graph uses three warmup and eleven measured
batches of 16 events per producer. Runtime uses five warmups and 31 edits.
Lookup is a separate control run. Numbers are diagnostic, not CI criteria.

    256 sinks, one direct producer         v0.4.1    candidate
    App reductions/event, fixed             14410           61
    App reductions/event, half dynamic      17354        10187
    App reductions/event, all dynamic       20298        20300
    Fixed-sink app startup (us)              3970         4258

Only changed lists are stored. The fixed, mixed and all-dynamic revision
indexes occupied 6, 262 and 3 words respectively. No claim of faster startup.
With 16 producers and eight changing sinks each, median app reductions/event
fell from 954 to 506 (direct) and 982 to 533 (app dispatch). Median drain time
including barriers fell from 945 to 429 us and 1294 to 667 us respectively.
Throughput was mixed: 232094 to 220120 events/s direct, 237256 to 243114 via
the app. The benchmark includes task creation and checking every callback.
The gated runs drained every other branch before resuming the stalled one.

    4000 rows, one edited row              v0.4.1    candidate
    Internal message, flat words            46941           35
    Internal message, external bytes        94683          175
    Raw push, external bytes               226018       226018
    Convergence p50, one sum (us)             237          186
    Convergence p50, four sums (us)           622          287
    Convergence p95, four sums (us)           958          366
    App reductions, four sums                2847         1419

The extra words over the earlier prototype carry the checked base revision.
A gated consumer matched every full snapshot across 32 concurrent edits.
All 18 runtime cases retained zero coordinator calls for 100 warm reads.
A paused Lookup owner still queued 20 of 20 full messages. There is no new
backpressure, and user-defined sums still scan their data.

Filtered, reorder and churn traffic remains on the snapshot path. Filtered
p50 was 420 vs 416 us, but p95 varied (458-621 vs 467-1211 us). Reorder and
churn medians were 3902 vs 4564 and 4820 vs 5152 us. Their app reductions
changed by less than 1%. These noisy cases merit further profiling; do not
extrapolate ordinary row-edit gains to structural or filtered workloads.

## 10. Follow-up: retained bindings and collection work

Comparison base: aa9b11a, not v0.4.1. Same independent processes, direct
singleton streams, eager lifecycle order and public snapshots as before.

- [x] Skip binding scans for retained targets on the first hop of a singleton
      revision. Still run dynamic params, collect and callback updates. New
      targets attach normally. Recursion after an identity change is full.
      With 32 retained children there are zero binding visits. Adding one
      and replacing another visits exactly those two bindings.
- [x] Validate the full collected list before touching children. Record the
      IDs that retire, start or change identity. Update only their item and
      route entries, preserving exact running order. A reorder touches no
      item or route entries. A mixed five-ID change touches five.
- [x] For a retained fixed singleton, test the edited row before and after
      against each deterministic filter. Two inclusions send a normal edit.
      Two exclusions send the ID and versions, not the row. The receiver
      verifies absence and advances the fence, running exposure but not the
      hook. Any mismatch repairs with that key's full filtered projection.
- [x] Keep full snapshots for filter entry/exit, dynamic filtered inputs,
      structural changes and uncertain bases. Build full projections in ID
      order with a tail-recursive loop. No persistent projection cache.
- [x] Compare fixed and dynamic filter histories, exact IDs, versions and
      exposures at every step. Cover quiet gaps after missed entry, invalid
      exclusions and gated delivery. A separate local 500-operation probe
      (exsss seed 77112,243,57) matched aa9b11a on values, hook histories,
      versions, exposure counts and changed route IDs.

Use the commands in section 9 and the updated bench/runtime.exs in both
checkouts. Median of five alternating runs on Elixir 1.20.4 / OTP 29.1.1,
four schedulers. Same warmups and sample counts as section 9. The filtered
case keeps the edited row visible; crossing alternates exit and entry.

    Coordinator reductions per event           aa9b11a    follow-up
    256 fixed singleton consumers                   60           61
    256 consumers, half dynamic                  10187         6217
    256 dynamic consumers                        20299        12363
    4000 rows, one unfiltered sum                 1074         1076
    4000 rows, four unfiltered sums               1419         1439
    4000 rows, filtered                          23217          902
    4000 rows, crossing                          23848        13818
    4000 rows, reorder                          283889        86922
    4000 rows, churn                            284410        92149

    Convergence p50 / p95 (us), 4000 rows      aa9b11a    follow-up
    Filtered                                 429 / 1144    148 / 191
    Crossing                                 436 /  885    395 / 436
    Reorder                                 4698 / 6094   2522 / 3567
    Churn                                   5541 / 7028   2876 / 3749

With half the rows visible, the internal filtered message shrank from 47445
external-term bytes to 175 for inclusion or 170 for exclusion. The raw push
remained 226018 bytes. All 21 scenarios made zero app calls for 100 warm
reads. In the Lookup control, both gated owners queued all 20 pushes.

Timing varied across runs. For example, crossing p95 ranged from 455 to
1558 us before and 424 to 1068 us after. With 16 producers and eight changing
sinks each, throughput went from 218616 to 217133 events/s direct and 221261
to 232304 via the app. No general throughput or startup claim.

All 292 tests passed locally on the three pairs in section 9 with the same
seed and scheduler settings. The exact CI patch releases remain for CI.

## 11. Source-specific bindings and shared lifecycle projections

Comparison base: 3d5197c. Continue to visit the complete ordered list of
consumers on a collection child revision. Narrow only the work each retained
target performs. No new public API or change to raw or Lookup messages.

- [x] Compile ordered collection binding lists once for mixed-source specs.
      Select once per dependent, not per child. Keep alias order and separate
      versions. A retained target does no unrelated subscription work on a
      row revision. New targets and recursive identity changes still get full
      reconciliation. Do not pass a partial list into retry bookkeeping.
- [x] Group deterministic filters by exact source and function, including
      captures. Cache a single latest version per reusable group per app.
      Share between dynamic params and collect contexts, including aliases.
      Do not retain projections solely for a fixed singleton, an inactive
      literal or a single use with no other input. This extends section 10:
      fixed bindings still use edits without a persistent projection cache.
- [x] Rebuild on every new collection version, including reorder, replacement,
      crash and recovery. Preserve callback counts and complete inputs when
      other sources change and when dynamic targets leave and reenter.
- [x] Keep the unchanged singleton path cheap. Compare target generations
      instead of fetching two snapshots to detect a lifecycle change. Avoid
      a per-child helper call on the direct revision path.

Run the candidate bench/bindings.exs on both trees as in section 9. Use
Elixir 1.20.4 / OTP 29.1.1, four schedulers and MIX_ENV=prod. Medians of
three alternating runs, five warmups and 31 measured updates per case.
Check call counts separately on one additional update. These are app
reductions including a coordinator barrier, not end-to-end latency.

    Coordinator reductions per update          3d5197c    follow-up
    1 fixed sink, no unrelated sources              210          185
    1 fixed sink, 256 unrelated sources            3794          186
    128 children, 32 unrelated sources each       71041        10682
    8 dynamic consumers, shared filter, tick     129250          486
    8 dynamic consumers, shared filter, row      131369        18385
    8 dynamic consumers, distinct filters, row   135309       132228

For 128 children the binding visits fell from 4224 to 128. For eight
consumers over 4000 rows, unrelated ticks ran all eight params callbacks
but no predicates instead of 32000. A row edit ran 4000 predicates for
the shared filter and 32000 for eight distinct closures. Different captures
are not interchangeable just because the current results happen to match.

With half the rows visible, the cache retained 11335 additional words for
one shared projection or 90565 for eight distinct ones. This measures the
cache above the source snapshots inside the app, counting shared terms only
once, not total process memory. Distinct filters on frequently edited rows
trade extra storage for little benefit unless other inputs also change.

The 500-operation probe from section 10 matched the base. All 21 runtime
cases kept zero coordinator calls for 100 warm reads, and both gated Lookup
owners queued all 20 pushes. Timing remained mixed: at 4000 rows the p50
was 192 vs 193 us for one sum, 294 vs 262 us for four, 3104 vs 3101 us for
reorder and 2820 vs 2938 us for churn.

Eleven graph runs per tree showed 60 vs 60 app reductions per event for 256
fixed consumers and 12363 vs 10829 for 256 dynamic ones. With 16 producers
and eight changing sinks each, median events/s went from 223385 to 235078
direct and 234217 to 231255 via the app. Ranges overlapped substantially.
Do not infer a general throughput gain from reduced coordination work.

All 298 tests passed on the three local Elixir/OTP pairs from section 9 with
seed 77112, four schedulers and eight cases. Strict quality checks passed on
all three. On OTP 29 ./ci-tests.sh all (default schedulers, zero Dialyzer
errors) and mix docs --warnings-as-errors also passed.

## 12. Conservative lifecycle-only collection inputs

Comparison base: cec5c01. Remove unused copies, not graph edges, controller
processes, source monitors or scheduled lifecycle work. No new public API.

- [x] Prove that the child ignores the map or uses literal map patterns only.
      Check all clauses, guards, arguments, handlers and expanded bodies.
      Keep the complete map on uncertainty. In particular, even a closure
      reading a single field can capture the map and affect notifications.
- [x] Initially limit the proof to embedded releases or sticky modules.
      Do not pin application code. Keep opaque singleton protocols unchanged.
      Section 13 replaces this initial code-loading restriction.
- [x] Narrow the shared seed, versions, snapshot bindings and repair keys.
      Keep explicit empty first-hop lists and both full lifecycle contexts.
- [x] Preserve singleton monitor ownership, refs and retry lifetimes without
      sending unused values in acknowledgements, confirmations or updates.
      Keep streams direct for live aliases while the app is suspended.
- [x] Test real dependency readers in the binding and stalled-source cases.
      Check both ignored inputs and live readers in bench/lifecycle.exs.

Use the candidate scripts on both trees, MIX_ENV=prod and four schedulers,
Elixir 1.20.4 / OTP 29.1.1. Median of three alternating runs. Each sample
reverses the layout, drains all children, checks order and PID retention,
and sums child process memory after each of two forced collections. Under
Mix the original benchmark pinned its own fixtures for this comparison.

    Ignored list input        After first GC, MiB     After second GC, MiB
    Children                    base     new            base     new
    128                         2.66    0.36            1.10    0.36
    512                        27.00    1.46           16.89    1.46
    1024                      139.62    2.91           54.00    2.91

At 1024 rows the catalog went from 5126 to zero flat words per child.
The source retained all 1025 monitors. Source reductions for the reversal
went from 99497 to 15534; app work was 21746 vs 21752. Source publication
still visits the registrations. A live reader kept 5126 words and 54 MiB
after the second GC on both trees. The scalar control used 2.91 MiB on
both. Heap sizes vary with GC; these are neither RSS nor throughput gains.
Closures in user callbacks or params can independently retain the catalog.

With 256 dynamic singleton consumers app reductions/event were 10829 vs
10826. All 21 runtime cases retained zero app calls for 100 warm reads.
A real embedded release passed all 16 audit cases, including late macros,
custom GenServer handlers, missing keys and source monitor counts. Both
closure probes kept the two expected subscriber pushes. The interactive
reload probe retained full delivery before and after child replacement.

The 500-operation trace matched the base across Mix and embedded releases
using deterministic external-term encoding for hook hashes. Default map
serialization varied between boot modes. Comparing the decoded dependency
maps, versions, collected values, routes changed and exposed revisions also
matched exactly across the two releases.

All 307 tests and strict quality checks passed on the three local pairs from
section 9. On each pair a separate Mix release booted in embedded mode,
ran a 1024-child direct-delivery check with the coordinator paused and passed
116 targeted tests. On OTP 29 ./ci-tests.sh all passed with zero Dialyzer
errors, skipped checks or unnecessary skips.

## 13. Mode-independent inference and live callback replacement

Comparison base: e9477ca. Standard Nerves firmware can use interactive code
loading in production. Conversely, embedded mode does not prevent explicit
code replacement. Neither boot mode nor module stickiness is a proof.

- [x] Apply the same conservative input analysis in both VM modes. Do not
      pin fixtures in tests or benchmarks. Keep ambiguous imports and old
      or missing metadata on the external, full-delivery path.
- [x] Generate a local selector for each provable input contract. Invoke
      the same code version that proved the key set, including when a load
      interrupts an event or a batch of child starts. Do not store captures.
- [x] When the contract changes, restore full delivery once per collection
      per app instance. Fence requests and responses with the live PID,
      generation and plan token. Preserve sibling PIDs and active aliases.
      Queue user work in order, not internal subscription handshakes.
- [x] Save one shared source reference per omitted source per spec. Restore
      the previous view silently. Let ordinary value and version checks
      deliver changed aliases in order. Never synthesize a hook invocation
      or publish an intermediate exposure just because code changed.
- [x] Test compatible replacements, events, info handlers, hooks, exposure,
      mid-start loads, stale messages, opaque sources, late confirmations,
      direct reads and child restarts. Keep graph and server protocol changes
      outside the callback reload contract. See ARCHITECTURE.md.

Three alternating runs with the updated bench/lifecycle.exs on both trees,
MIX_ENV=prod ERL_FLAGS='+S 4:4', Elixir 1.20.4 / OTP 29.1.1. Both trees ran
in interactive mode. Median aggregate memory of children ignoring the list:

    Ignored list input        After first GC, MiB     After second GC, MiB
    Children                    base     new            base     new
    128                         1.10    0.36            1.70    0.36
    512                        27.00    1.46           16.89    1.46
    1024                      139.62    2.91           54.00    2.91

At 1024 children the sample catalog fell from 5126 to zero flat words. All
1025 source monitors remained. The real-reader control kept 5126 words and
54 MiB after the second GC on both trees. These are child heaps and process
overhead, not application RSS. Heap size classes can change after each GC.

For the same reversal, source reductions fell from 99406 to 15337, while
coordinator work increased from 20904 to 21732. At 128 children coordinator
work increased from 2812 to 3960. Checking the proof and keeping the last
sources is not free. With the app paused, 16 independent children processed
2048 equal-value events each and a final changing event. Median reductions
per equal-value event at 1024 rows rose from 42 to 43.

With 256 dynamic singleton consumers, bench/graph.exs measured 10826 vs
10827 app reductions/event. Timing varied widely across runs. No general
throughput claim. The binding control still performed 128 snapshot checks
and no singleton checks with 128 children and 32 unrelated sources. All 21
runtime cases retained zero coordinator calls for 100 warm reads.

The 39 callback forms classified identically on the three local pairs from
section 9. All 16 compatibility cases and both closure comparisons matched
the full-delivery reference. The 500-operation deterministic oracle matched
under Mix and in real interactive and embedded releases on every pair. Each
of the six release boots checked 1024 non-sticky children with a suspended
app and passed 130 focused tests. No physical Nerves device was involved.

All 321 tests and strict quality checks passed on OTP 27, 28 and 29. On OTP
29, ./ci-tests.sh all passed with zero Dialyzer errors or skips. ExDoc and
five repeated runs of the 23 input delivery and reload tests passed.
