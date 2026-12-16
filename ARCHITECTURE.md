# Solve architecture

Solve runs a static controller graph using a coordinating app GenServer, an app-owned
`DynamicSupervisor`, and one GenServer per running controller. `Solve` contains the public API
and generated app callbacks; `lib/solve/runtime.ex` owns reconciliation and lifecycle implementation.

## Sources, targets, and state ownership

- A **source** is a declared atom, such as `:counter` or `:column`.
- A singleton source runs at its own atom target.
- A collection source is virtual. Its concrete children run at targets such as `{:column, 3}`.
- The graph is source-level and static; collection IDs and controller instances are dynamic.

The runtime keeps one record per running target: PID, monitor, params, callbacks, latest
versioned exposed snapshot, and singleton dependency subscription refs. Removed collection
targets are deleted rather than retained as stopped records.

Source-level state holds materialized collection snapshots and singleton stopped snapshots.
A live singleton's authoritative value comes from its target record. Graph metadata and declared
events are compiled/cached at startup. External subscription registrations and recent restart
history are separate from target existence.

Controllers own user state, dependency values/versions, callbacks, and subscriber monitors. User
state can be any term. A running controller's `expose/3` must return a plain map. `nil` means an
item target is off; a collection source always exposes `%Solve.Collection{ids, items}`.

## Graph compilation

`controllers/0` returns `controller!/1` specifications. Dependencies can be plain, aliased,
or collection bindings:

```elixir
:user
current_user: :user
columns: collection(:column)
visible_columns: collection(:column, fn _id, item -> item.visible? end)
```

Validation produces canonical bindings and derives source edges from them. Pre-populated
bindings cannot hide self-dependencies, unknown sources, or cycles; conflicting supplied source
lists are rejected. Revalidating a normalized spec preserves its graph.

Compilation verifies unique atom names and binding keys, module atoms, params/collect/callback
shapes, binding/source variants, known references, and acyclicity. A queue-based topological
sort produces startup order. The same reverse edges are ordered by startup rank for
reconciliation. If sorting stalls, every unresolved node depends on another unresolved node.
Following those edges to the first repeated node yields a closed cycle without revisiting
already sorted chains.

After normalizing default params, the app compiles a second traversal for ordinary
singleton revisions. It keeps dynamic params and collection consumers in startup
rank order. Fixed singletons get values directly; the coordinator still records
its snapshot but does not revisit those edges. Only lists that differ are stored.
On that first hop, dynamic params and collect still run. Retained targets
keep their direct bindings and any pending retries without a binding scan.
Callback changes still reach retained children; new targets attach normally.
A collection child revision still visits every dependent of its source. On
that first hop, retained targets synchronize only that collection's keys, in
declaration order. The app groups bindings by consumer and collection at
startup for mixed inputs; single-source consumers reuse the original list.
Children share the selection, not the per-target version fences. This path
never alters a pending singleton retry. Starts, stops, crashes, replacements
and recursive identity changes still traverse and synchronize all bindings.
The generation before and after each target reconciliation identifies starts,
stops and replacements without rereading snapshots. Only that target can
advance the counter during the call; accepted values change in later turns.
This changes coordinator work, not the public graph or subscription topology.
An established direct stream can advance while the coordinator is busy.

### Lifecycle-only collection inputs

A declaration has two uses: the app evaluates `params/1` and `collect/1`, and
running children consume dependency values. The former always sees every
binding. Only the latter can be narrowed, and only for collection children.
The original graph, traversal, projections, child processes, public snapshots
and event routes do not change.

The controller compiler records versioned, private module metadata.
It checks every clause of `init/2`, declared events and user
`handle_info` handlers receiving dependencies. It accepts ignored arguments
and literal map heads binding individual values, taking the union of their
local keys. Even a named underscore variable must be unused in the other
arguments, guards and body. A reference to the whole variable, including
`deps.key`, keeps all inputs: a closure reading one field can capture the
entire map, changing exposed function equality and notification history.
The same conservative rule applies to unknown syntax, missing local keys,
custom `expose/3` or `deps_changed/3`, raw GenServer extensions, later
compile hooks, and absent or unrecognized metadata.

The runtime resolves this proof against each spec at app startup. Eligibility
depends on the controller code, not `Mix.env()`, VM code-loading mode or
module stickiness. Interactive nodes, including standard Nerves firmware,
can use the same optimization as embedded releases. Solve never pins code.
An ambiguous local capture (for example an event name overlapping an import)
keeps full delivery and ordinary external dispatch.

For an omitted collection key there is no startup value, version, edit,
repair or subsequent snapshot in the child. An empty first-hop binding list
means no delivery, not a full rescan. For an omitted singleton key a private
monitor-only registration preserves the source's subscriber monitors,
independent refs, attachment ordering, retries, confirmation and unsubscribe.
Neither the handshake nor a late confirmation carries the value. No update
or stopped value goes to the child. Sources still visit these registrations
when publishing. Opaque singleton sources always use the original full
stream, even for an otherwise unused key.

### Recompiling a narrowed controller

A narrowed child matches its expected key list against a generated local
selector for `init/2`, events and messages. That selector supplies both the
proof and local callback captures from the same BEAM version. A separate
code check followed by `apply(module, ...)` would race a concurrent load.
The default exposure is the user state itself. No old callback captures are
stored, and unchanged contracts need no coordinator round trip. A mismatched
startup seed is rejected before user initialization and retried with full
inputs, without charging the restart limit.

On a mismatch a running child requests restoration once and defers events,
user messages, dependency updates, callback changes and subsequent direct
reads in order. Internal attachment calls and subscriber cleanup remain
available. The app checks the target, PID, generation and plan token. It
also checks for changed contracts and opaque monitor sources on collection
reconciliation, attachment retries and item subscription handshakes. Either
path restores the declared bindings for the whole collection for the rest
of this Solve instance. It does not rerun `params/1` or `collect/1`, restart
retained children or alter the public graph.

For each omitted source the app keeps a reference to its last accepted
snapshot per narrowed spec, not per child. Restoration projects the missing
aliases from that view once, without overwriting live values or running
hooks. Ordinary synchronization then delivers real changes in binding order,
including a revision that first detected the reload. Monitor-only refs are
detached and replaced by fresh live refs, fencing late acknowledgements.
Queued work resumes with complete inputs. Versions still order each binding,
not events across independent senders. A restoration can wait for the app;
private `:sys` inspection is not a barrier for deferred user work.

This supports recompiled Solve callbacks, not arbitrary hot upgrades. Restart
the Solve app for graph, event declaration or state schema changes, or to
replace generated GenServer handlers, the subscription protocol or Solve
itself. An added hook sees subsequent real changes, not a replay of history.

## Versions and message ordering

Runtime item updates carry optional public `%Solve.Update{}` metadata:

- `app`: the concrete app-instance PID
- `controller_name` and `exposed_state`: the existing public payload
- `version`: `{generation, revision}`
- `pid`, `events`, `kind`, and `routes`: routing/lookup metadata

An app-wide monotonically increasing counter allocates item generations on start, replacement,
and stop. Generations are not reused when a collection ID is removed and recreated. Each
controller increments its revision on an exact (`!==`) exposed-value change. A subscription
handshake returns value, routing metadata, and version together.

The app accepts item updates only from the current target PID/generation with a newer revision.
Singleton dependents and lookup refs reject obsolete generations, duplicate revisions, and
older subscription snapshots. Nil/stopped notifications have a newer generation, so delayed
messages cannot resurrect a retired instance.

Collection sources have their own monotonically increasing revisions within generation zero.
Membership, exact value changes, order changes, and child routing changes advance that revision.
Even a same-value child replacement refreshes collection lookup event refs.

The public `Message.update/3` and `Update.new/3` constructors still create versionless envelopes.
Standalone/raw usage remains supported, but versionless messages cannot update lookup refs or
app-managed controller dependencies. Lookup requires explicit acquisition and complete versioned
runtime envelopes. Runtime-to-app updates must identify the current managed instance.

Versions establish ordering per target/binding, not a transaction across the whole graph.
The graph remains eventually consistent; independent upstream events can expose intermediate
but valid snapshots.

Lifecycle reconciliation follows changed branches eagerly. Even one root edit can replace
a join twice: if both branches move from 0 to 1 and the join uses their sum as params, its
subscribers see 1 and then 2. Stacked diamonds can multiply these replacements. When the
aggregate is data rather than controller identity, keep params stable and derive the value in
`expose/3` or `deps_changed/3`. This avoids replacing the controller, not intermediate values.

## Lifecycle and failure handling

On startup the app reconciles sources in topological order. Params determine existence:

- nil/false -> stopped
- truthy -> running
- changed truthy params -> replacement
- equal params -> retain the PID and reconcile dependencies

Callback-only changes update the existing process; they do not restart it. Replacement starts
and registers the new instance before shutting down the old one. Both remain supervisor-owned
until the old instance exits.

Collection `collect/1` returns ordered `{id, params}` or `{id, [params: ..., callbacks: ...]}`
entries. IDs must be unique under exact key identity. Falsy child params leave that child off.
The materialized collection contains only running children, in collect order. Per-child callbacks
are merged with the source's callbacks.

Every controller is a **temporary** child of the app-owned `DynamicSupervisor`. Only the app
chooses restarts and charges its retry budget; there is no competing supervisor restart loop.
Target monitors drive failure handling. Planned removals retire/demonitor the old record so a
late DOWN cannot charge a second failure.

On a crash, the app publishes the stopped value, reconciles dependents, then retries the source.
More than three failures for a target within five seconds stops the app. Startup failures use
the same budget. Each start or replacement also has a separate limit of one initial attempt
plus three retries, so slow failures cannot keep the coordinator retrying indefinitely. Hitting
either limit stops the app with `:controller_restart_limit_exceeded`. Recent history survives
removal/recreation within the window; a timer prunes expired history even while idle.

Controller initialization defaults to a 5,000 ms timeout. Apps may set a positive
`controller_start_timeout` option. Controller shutdown is bounded at 1,000 ms before supervisor
forced termination. Normal app stop awaits supervisor shutdown; abnormal/forced owner death and
failed initialization also release owned children. The startup timeout bounds a supervisor
waiting for a child's initialization acknowledgement.

## Dependency propagation

### Stateful dependency computation

Controllers may implement `deps_changed(state, dependencies, init_params)` to
return new user state before exposure. The generated default is identity; the
lifecycle name `:deps_changed` is reserved from declared events.

For controllers implementing the hook, startup calls `init/2`, then `deps_changed/3`
once with the full initial dependency map (including an empty map), stores its result,
and calls `expose/3`. The initial
exposed revision remains zero. Later dependency messages pass the existing app/
version admission checks, install the binding and version, then run the hook only
if the binding value changed under exact comparison (`!==`). Comparing
`Map.fetch/2` results distinguishes an absent binding from a present `nil`.

Compile-time definition metadata identifies hook overrides, including macros and
`super`; the capability is resolved once at controller initialization. Controllers
without an override skip the identity call, hook context setup and old/new binding
comparison entirely. Their existing exposure schedule and version checks remain
unchanged. The overridable identity function remains available to explicit callers.

The hook sees the complete current dependency map, with aliases and collection
order preserved. Its result is stored before exposure and survives even if the
exposed map is unchanged. Ordinary events and external messages do not invoke it.
Equal-value/new-version updates still advance the version fence and retain the
existing exposure schedule, but skip the hook. Startup handshakes with the
already-installed version cannot repeat the initial computation. Routing-only
collection changes likewise do not invalidate equal dependency data.

The hook runs synchronously in the controller under `with_solve_app/2`; that
context is restored before exposure, including on failure. Existing `init/2`
and `expose/3` context behaviour is unchanged. Exceptions use normal startup/
controller restart handling, not stale-state fallback. A replacement or restarted
controller seeds fresh state from its available dependencies. Do not make
synchronous coordinator calls from the hook during startup.

This hook provides stateful local computation, not a durable event log or a
transaction across the graph. It may see `nil` for stopped dependencies and
intermediate snapshots across independent upstream updates. It introduces no
new messages, subscription routes, transport metadata or implicit source dispatch.

### Single bindings: direct versioned updates

A controller starts with its live input values and versions already installed. The app seeds
snapshot bindings from those versions instead of sending the values a second time. Children
of one collection share the same initial versions but have independent subscription refs.

A live binding subscribes directly to its running singleton source. The initial handshake
returns a complete value and version. The app forwards it only if its version differs from
the installed seed. Later `%Solve.DependencyUpdate{op: :replace}` messages come directly
from the source.
The dependent atomically replaces that binding and recomputes exposure only for newer versions.
On source replacement, the app reattaches the dependent; on stop it sends a versioned nil value.
Failed attachments share one retry chain per dependent target, fenced by target
generation and a chain token. Only missing attachments are retried; healthy bindings
remain attached. There are at most three retry rounds after the initial attempt.
The coordinator allocates a subscription ref per dependent, binding key and source
instance. Retries reuse it because a timed-out call may still be queued. A replay
returns a fresh snapshot without adding a second stream. Independent low-level
subscriptions with a bare subscriber PID still receive separate refs.
Ordinary reconciliation neither adds parallel timers nor resets an exhausted budget.
A changed failed source PID starts a fresh chain; success or target retirement cancels
it. Exhaustion alone does not restart a live controller.

Each reconciliation shares one second of waiting across optional dependency
attachments, internal detachments and external observer reattachments. For each
active target, the coordinator sends all missing singleton requests before
waiting for their replies. Even with no wait budget left, it sends each request
and collects any replies already available. Mandatory startup snapshots,
supervisor work, user callbacks and explicit raw unsubscribe are outside this
budget. It is not a wall-clock deadline for graph reconciliation.

A timeout discards the reply, not the queued request. The coordinator then
asks the source to confirm the installed ref. Sender ordering puts this check
after the request. The source returns its current snapshot if the stream exists.
Even after retry exhaustion, the coordinator accepts a confirmation only for
the pending dependent PID, binding key, source PID and ref. The first success
resolves that key; duplicate and obsolete confirmations have no effect.

Expired retry timers join a FIFO. The coordinator handles one retry target per
mailbox turn, checking generation and token at execution time. This lets
unrelated requests run between retries without transferring subscription
ownership to another process. A backlog can delay a retry beyond its timer delay.

### Collection bindings: app-owned atomic snapshots

The app already observes each collection child for lifecycle decisions. An ordinary
accepted child value revision replaces one item in the collection snapshot, retaining
its order and routes. After validating all collected entries, the app still reconciles
callbacks for every running child and bindings on full traversals. Absent IDs
are retired first. During reconciliation the app records which IDs start, stop
or change identity. Only these IDs need changes to the items and routes maps;
a pure reorder builds just the new running ID list. If neither identity nor
order changes, the app reuses the accepted snapshot without publishing. A crash
removes the old item and route before restart. All dependency values come from
the accepted source snapshot.
New targets start with full values and versions. Membership, reorder, route
changes and uncertain sender bases use full versioned `:replace` messages.

Reconciliation avoids dependency projection for literal inactive params, and normalizes
the built-in default params function once at runtime setup. A running singleton with
literal params projects only the snapshot bindings whose versions need delivery.
Dynamic params and collection callbacks still get full dependency values, reused
across params, startup and snapshot binding delivery.
Filters must return deterministic results for an ID and exposed row; invocation
counts are not a callback contract. Dynamic params/collect callbacks are not cached
across updates. Live singleton subscription handshakes still supply their current
snapshot, even when it is newer than the coordinator's accepted value.

For dynamic params and collect contexts, the app groups filtered inputs at
startup by exact source and function, including any captured values. A group
shared by multiple keys or consumers, or used alongside another source, has
one cache slot per app. Only the latest projection and its collection version
are kept. The first read after a new revision rebuilds it from the accepted
snapshot. This includes route-only revisions, removal and restart. Unrelated
updates reuse the projection but still build complete contexts and run every
scheduled callback. Each alias retains its own delivery and version fence.
A single use with no other input is not cached, nor are literal inactive
inputs. Cache storage scales with retained projections, not child or edit count.

For one existing row's value change the app can send a private edit to a
retained local binding. Only the exact source, previous seeded/sent version
and new collection version qualify, and only during that reconciliation.
Each alias gets its own message. Raw subscriptions and Lookup still get full
snapshots. An edit does not need an acknowledgement.

- Unfiltered bindings receive `{:collection_edit, base}` with the ID and
  complete exposed row, not order, routes or the other items.
- For a fixed singleton's filtered binding, the app checks the previous and
  new row against that key's predicate. If both pass, send the same edit.
  If neither passes, send `{:collection_excluded, base}` with just the ID.
  An entry or exit requires a full projection in source order. Fixed bindings
  do not need a cached projection or a previous row between turns.
- Dynamic params and collect already need complete filtered inputs. Their
  filtered bindings reuse those projections as full replacements.

The controller requires the right app and key, an installed base and consecutive
collection versions `{0, r}` and `{0, r + 1}`. An included row must already
exist; replace only that exact ID without changing order. The hook sees the
entire updated collection before exposure. An exclusion is only valid on a
filtered key with the ID absent. It advances the version and runs exposure
without changing the value or invoking `deps_changed/3`.

On a newer edit with a missing base or conflicting membership, keep the last
coherent value and request one asynchronous repair per affected key. Ignore
further edits to that key until a matching snapshot or a newer full replacement
arrives. The app checks the dependent PID, generation and declared binding and
sends the current snapshot for that key (including its filter) with the request
token. The same app sends both edits and replies, so the snapshot covers all
edits preceding the reply. An equal reply clears the
request without re-exposure. Recovery restores a value, not lost event history.
No child writes directly to a dependent's collection. Other keys and events
continue independently during repair.

Run `mix run bench/graph.exs` for fixed and dynamic singleton fan-out and
concurrent direct versus app-routed producers. `mix run bench/bindings.exs`
measures coordinator work as unrelated bindings grow and compares shared and
distinct filters on row edits and unrelated ticks. It counts calls separately
from reductions and measures the cache's additional storage in the app.
The runtime benchmark samples private versus raw message sizes separately
from the timed scenarios.

Run `mix run bench/runtime.exs` for edits, stable and changing filter membership,
unrelated updates, reorders and churn.
Each scenario has a fresh Lookup owner. Publication and convergence both measure from dispatch
until the owner receives the collection push or all expected dependent revisions, respectively.
They overlap; do not add them. Lookup installation is timed separately after those arrivals.
`mix run bench/lookup.exs` also measures queue growth with a deliberately paused consumer.
These are local diagnostics, not latency guarantees.

Low-level standalone controller tests/clients may still use the existing collection patch
constructors. Public `Collection.reorder/2` validates a unique permutation in one pass by
removing each ID from a temporary copy of the remaining keys. Numeric keys such as `1` and
`1.0` are distinct. Prefer `Collection.new/1` for bulk construction: it rejects duplicates and
avoids copying the existing ID list on every append as repeated `put/3` calls would.

Enumerable reduction fetches items in ID order only as consumed, including correct halt/suspend
continuations; count uses the items-map size. Limited inspection fetches only the requested
prefix of values. It may check later IDs to preserve Elixir's keyword-list formatting. Explicit
`to_list/1` and unlimited inspection still materialize the whole collection.

## External APIs

### Subscription

`Solve.subscribe(app, target_or_source, subscriber \\ self())` registers a PID and returns the
raw exposed map, collection, or nil. Collection source updates come from the app; running item
updates are still delivered directly by their controller using `%Solve.Message{type: :update}`.

A controller subscription handshake is bounded to 1,000 ms. If the process is known dead, the
call returns nil and its monitor drives the normal restart policy. A timeout alone is not a
crash: a live target returns its last accepted cached value, retains the registration, and gets
up to three deferred attachment retries. Retries are tied to the target generation, subscriber,
and a unique attachment-chain token, so canceled retries cannot affect a later subscription.
No duplicate instance is started merely because an observer could not attach promptly.

A running controller cannot subscribe to itself. `Solve.subscribe`, snapshot acquisition
and direct controller subscriptions return `{:error, :reentrant_subscribe}` if the target
controller is the caller or the requested subscriber. This is rejected before registration,
not treated as a timeout. `Solve.Lookup.solve` returns the same error without installing a
ref, retry or recovery interest. Controller callbacks should use their state argument instead.

The app indexes targets by subscriber PID and each controller indexes subscription refs by PID.
A PID shares one monitor across its registrations in each process. The reverse index stores a
single key directly, using a set only for multiple keys. Last removal releases the monitor;
a matching DOWN removes only that PID's registrations and pending attachments. Registrations
for absent collection IDs remain intentionally, so subscribers receive a future start notification.
Raw subscribers implementing their own cache should compare versions across lifecycle messages;
`Solve.Lookup` handles this automatically.

`Solve.unsubscribe/2,3` removes raw target interest and awaits live-controller external detachment
for up to one second. It preserves dependencies and the mandatory app observer. Direct reentrancy
is rejected before mutation. Other nested errors remove logical interest but leave physical
completion unconfirmed; outer app-call timeout exits leave even logical completion unknown.
This raw API does not clear lookup caches or drain queued messages.

### Dispatch and introspection

- Explicit app dispatch is **`Solve.dispatch(app, target, event, payload)`**. Supply `%{}` when
  no payload is needed. There is no explicit-app default producing an ambiguous `/3` overload.
- Implicit `Solve.dispatch(target, event)` and `/3` use controller process context during event
  or Solve-style `handle_info` callbacks. Callback functions can use the imported bare helpers.
- Unknown/stopped targets and virtual collection sources silently ignore dispatch.
- `controller_pid/2`, `controller_events/2`, and `controller_variant/2` expose routing metadata.
- Controllers group definitions by name at compile time. Dispatch looks up the declared handler
  arity once and builds only that argument list. Undeclared events are logged and discarded.
- Direct event messages accept `{:solve_event, event}`, `{:solve_event, event, payload}`,
  and `{:solve_event, event, argument, payload}`. Their handler payloads are `%{}`, `payload`,
  and `{argument, payload}` respectively. All three forms are reserved from controller
  `handle_info`; callback arities and the remaining inputs are unchanged.
- `Solve.Lookup.dispatch/1` sends direct event tuples, including appended runtime payloads.
  `dispatch(binding, payload)` attaches runtime data to a binding from `event/2` or `event/3`.

## Solve.Lookup

Lookup caches refs by canonical app PID and exact target in the caller's process dictionary.
Aliases share refs, not reference counts. Warm remote PID reads and remote `{name, node}` reads
use that cache with **zero RPC, resolver or snapshot calls**. Nil inactive refs and empty
collections are real hits. Update acceptance and cleanup also avoid remote liveness probes.
Local/global/via names retain resolver semantics; reserved global names are not remote tuples.

A connected address already owning the requested target/kind takes a read-only path:
no configuration/visibility scans, intent re-registration or unchanged cache writes.
First use through another alias/PID still records that address's intent. This fast
path does not bypass local name rebinding, local death checks or staged recovery.

A warm remote name stays pinned while its owned app monitor is valid, even if the registration
is rebound while the old process lives. A new target (or unsubscribe followed by reacquisition)
resolves the current registration. Interests inherited from a rebound name remain addressable
by the old PID while it lives and across disconnection. Confirmed death drops inherited interests
but preserves targets explicitly read by PID, even if the read was a cache hit. Explicit
named dispatch resolves the current name without changing lookup aliases; copied direct event
tuples and PID dispatch remain instance-bound. A send is not an admission or delivery receipt.

Cold resolution and snapshot acquisition share `config :solve, lookup_timeout: 5_000`.
A previously acquired local name is resolved once per read. If that read misses the target
cache, acquisition reuses the result and charges the resolution time to the same budget.
The budget must be a positive integer and is validated on acquisition, not cache hits. Explicit
remote resolution uses a finite RPC timeout. Custom registry code and VM/distribution suspension
are not hard real-time bounded by that budget. A failed snapshot may already have registered
raw interest on the server; no local ref is not proof of physical detachment.

Snapshots contain value, kind, target/event PIDs and version coherently. Augmentation happens
on installation/update, not on every read. Collection updates still carry a full snapshot.
Lookup validates every row before replacing the cached value, reusing a row's `events_` map
only for the same exact ID, event list and destination PID. Reordering alone does not change
routes. A replacement with equal data but a different PID gets new event bindings.

Runtime updates require an existing acquired ref, canonical app PID, matching kind and a newer
nonnegative generation/revision. Unsolicited, versionless and retired updates cannot create
ownership.

### Availability and automatic recovery

A matching owned app DOWN retires active values/routes/aliases and retains **desired interests**
(original addresses and exact targets). A lazy owner-scoped watcher observes node-up and probes
only unavailable bindings. Named apps can recover after app-only restart, node restart, or a
client starting before the app. Pinned PIDs can recover after a partition if still alive, but
never follow a replacement PID. Healthy bindings have no periodic liveness polling.

```elixir
config :solve,
  lookup_timeout: 5_000,
  lookup_recovery: [initial_delay: 250, max_delay: 30_000, jitter: 0.2]
```

Base delays double up to 30 seconds, with downward jitter bounded by 20%. The cap is a maximum
delay, not an attempt count. Node-up can expedite pending discovery without overlapping work
or resetting pacing. A watcher probes ready addresses in FIFO order, one at a time. Adding or
removing targets while an address is still wanted doesn't restart its timer or discovery probe.
The consumer restores only the targets still wanted when it accepts the candidate. Removing the
last target cancels discovery for that address. The watcher neither starts Erlang distribution
nor selects cookies, peers or application authority.

The watcher owns no controller subscriptions or data cache. It returns fenced candidate PIDs;
the consumer sends its own subscribe/unsubscribe requests, preserving sender ordering. Recovery
rounds have a finite shared request budget. Partial snapshots and newer pushes are staged in
the consumer's refs until that binding's wanted set is ready. The consumer indexes the number
of connected addresses owning each exact `{app_pid, target}`. This determines push visibility
without scanning addresses; a staged ref alone never counts. These counts do not change the
shared unsubscribe semantics. Once the binding's wanted set is ready, `handle_solve_updated/2`
runs even for unchanged values, allowing the UI to replace obsolete event routes. Reconnection
to a surviving app PID still resubscribes: the app may have retired the old subscriber.

Recovery messages/timers are fenced against stale watcher, binding and timer tokens. Cancellation,
new attempts and watcher crashes cannot resurrect removed interests. Internal watcher failure
preserves desired interests and backoff; owner death cancels watcher/probe resources. Confirmed
unknown targets or incompatible snapshots on a replacement are surfaced as unavailable, not
fabricated as inactive controller values.

`Solve.Lookup.status(app)` returns `:unknown`, `{:connected, pid}`, `{:reconnecting, reason}` or
`{:unavailable, reason}` using local metadata only. Initial cold reads can exit while starting
recovery. Reads of a watched unavailable binding exit immediately, without restarting backoff;
additional offline targets are retained as desired interests. Status-aware rendering can keep
its last scene or display an offline indicator. The optional auto-mode lifecycle callback is
`handle_solve_connection_changed(app_address, status, state)`; it returns `{:ok, state}` and
runs before a recovery data callback. Retry failures within the same phase do not spam it.
Readiness is per requested address: consumers observing several app addresses must gate each
one independently, since updates from a healthy binding can arrive while another is offline.

Reachability means **last observed lifecycle state**, not a heartbeat guarantee. Backoff begins
at detected failure; a short silent WiFi stall may produce no DOWN at all. Transport-buffered
actions may arrive late. Lookup adds no replay, expiration, hardware cancellation or authority
failover. Applications must still enforce command freshness/admission and decide offline UI.

### Releasing lookup interests

`Solve.Lookup.unsubscribe/1,2` operates on the calling process's cached interest. It uses an
explicit PID or a previously acquired alias's cached PID, never a freshly resolved name. An
unknown alias or missing interest is a local `:ok` no-op, even if a raw subscription exists.
A pending interest without a ref is canceled locally without resolving a replacement name.
A new acquisition through a reused name binds that alias to the new instance; there are no
historical acquisition handles or per-alias reference counts.

For an existing ref, Lookup calls raw unsubscribe on the pinned PID. Success removes that ref;
raw reentrancy rejection preserves it unchanged. Other errors remove it with physical cleanup
unconfirmed, and outer call exits are re-raised after local removal. Confirmed app death removes
all of that app's refs; a remote disconnect alone is not confirmation. A second lookup unsubscribe
after an error is a local no-op, not a physical retry. Use raw unsubscribe with the original PID
when that confirmation is needed.

Only the requested target is removed; collection sources and separately acquired items remain
independent. Cancellation removes equivalent desired routes as well as active refs. The last ref
releases the owned app monitor/aliases, and the last pending interest stops recovery work. Raw
unsubscribe alone does not edit Lookup intent; use Lookup unsubscribe to prevent recovery. Updates cannot create refs, so queued messages are ignored while
the target is absent. An explicit later read reacquires it; versions still govern update ordering
after reacquisition, without introducing per-subscription message epochs.

Unsubscribe does not invoke an update callback, modify a saved scene, stop controllers, or revoke
returned event tuples. Render code that reads the target again intentionally resubscribes.

### Auto, manual, and helper modes

Auto mode installs handlers for nil, `%Solve.Message{}`, the two owned DOWN tags
`:solve_lookup_down` and `:solve_lookup_watcher_down`, and private three-tuples
`{:solve_lookup, kind, payload}`. Ordinary updates and completed restorations return changes
grouped by app PID. DOWN does not invoke a data callback with fake nil values; the optional
connection callback handles lifecycle UI. Foreign monitor refs do not alter Lookup ownership.

Manual and helper modes install no handlers. Forward all of the above Lookup envelopes to
`Solve.Lookup.handle_message/1`, and rerender when its result is nonempty. Inspect `status/1`
for lifecycle UI. Ignoring the recovery messages prevents automatic restoration. Cleanup does
not drain the mailbox or probe remote nodes; it only retires known-dead local apps and orphan
active aliases. It is not an unsubscribe API and does not cancel still-wanted recovery intent.
