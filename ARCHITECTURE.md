# Solve architecture

The runtime starts one permanent manager per controller declaration, including inactive
controllers. The app GenServer wires the graph and routes calls and events by name. It does
not process dependency changes. A collection shares one manager across all its items.

```text
publishing worker ──► consuming manager ──► consuming worker
                  └─► public subscribers (optionally via a sender)
```

The manager owns incoming dependencies, lifecycle decisions, event routing and subscriber
monitors. Each worker is an independent GenServer with private state, its own mailbox and its
own exposure. A singleton manager neither caches nor relays its worker's exposure.

## Dependency delivery

`Solve.DependencyGraph` validates bindings and computes startup order. `Receiver` waits for
every declared dependency to resolve: a successful first exposure, an off singleton (`nil`)
or a published collection (possibly empty). Initializing a worker does not resolve its output.
Later changes on already resolved inputs wait in the manager's mailbox, not in a second queue.

Every publication goes to each consuming manager, even for dependencies used only by the
worker. After startup, the manager processes each publication with the other inputs' current
values. Independent graph paths can advance at different rates. There is no global snapshot.

`Turn` updates all aliases of the source before evaluating params once. Dependency keys are
ordinary map keys, including `nil`, `false` and `:__struct__`. Falsy params stop a singleton;
truthy params start it or replace it unless the current params compare equal with `==`.
The manager keeps the latest exact params for restart. It tracks versions **sent** to workers,
not how far their mailboxes have drained.

A worker starts with current dependencies and runs `init/2`, optional `deps_changed/3`, then
`expose/3`. It applies subsequent bindings in declaration order. Newer versions advance the
worker's version checks even if the value is unchanged. Only exact value changes run the hook;
its state survives an unchanged exposure. An inactive worker has no history to replay.

## Retirement and shutdown

The closing input does not go to the outgoing worker. A retirement marker follows earlier
accepted work. Only the matching `{:shutdown, ref}` exit proves the worker reached it.
Singleton inputs and logical events wait together during startup, retirement and sender drain;
`Receiver` can still handle calls, exits and timers. Other declarations continue independently.

`:start_timeout` and `:stop_timeout` default to 5,000 ms each per worker. The latter covers the
whole retiring queue. Crashes and forced termination can lose unfinished work. Neither timeout
limits a manager's `params`, `collect` or filter callbacks.

Manager failure stops the app. A manager callback failure first cleans up its workers and sender
and propagates the original error. For whole-app shutdown, workers register with `Lifetime`
before entering user code. The guard stops managers first to prevent restarts and false loss
notifications, then kills surviving workers, including those trapping exits. If the guard dies,
the directory inherits its ETS registry. App shutdown does not wait for callbacks to drain.

## Subscriptions and events

For a live singleton, the manager records interest and forwards the original reply address.
The worker installs the subscriber and replies in one mailbox turn. Earlier changes appear in
the reply; later ones arrive as updates. A blocked or failed worker can cause a caller timeout.
Interest survives until unsubscribe or subscriber death. Unsubscribe queues removal without
waiting for the worker. Raw and Lookup reads by one PID share a registration per target.

At four distinct public subscribers by default, a singleton delegates delivery to `Sender` for
the rest of that worker's life. Audience changes and updates come from the worker in order.
Before announcing loss or replacement, the manager waits for the sender to see both the worker's
`DOWN` and the manager's close. A sender crash ends that lifetime; its mailbox is not replayed.

`Solve.dispatch/4` goes through the app to the manager. Cached Lookup actions go straight to
the manager. Both follow the current singleton or continuous item membership within the app.
Removing an ID invalidates its actions immediately. `Solve.Controller.dispatch/3` addresses an
explicit worker instance only. Dispatch is asynchronous; wait for publication to observe results.

## Collections

`Turn` validates the entire `collect` result, including inactive IDs, before `Items` changes
any workers. IDs match exactly (`1` and `1.0` differ). Retained workers receive callback changes
with their ordered inputs. An initializer retry catches up from its original seed with complete
changed values, not patches against newer data.

A successor can receive events while its predecessor drains. Routing is not publication:
`Stream` stages membership edits until openings and retirements permit publication. Cold item
and list reads use the current ETS value only if the routed PID is also the committed publisher.

Live workers send row values directly to consuming managers. Ordered markers from the collection
manager identify the worker and revision. Consumers pair markers and values in either arrival
order. A missing value stalls only that source. Queues and staged edits have no fixed memory bound.

A filter can change its answer for untouched rows. Reevaluate it in source order, even on
unrelated inputs. If the projection changes without a new collection version, the next edit
must replace the worker's old projection instead of patching it.

A raw subscription receives a complete `Solve.Collection`, then membership and item edits.
Apply each payload with `Solve.Collection.apply_update/2` or let `Solve.Lookup.collection/2`
maintain the view. Upgrade readers before publishers; see [migration notes](CHANGELOG.md).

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
named dispatch resolves the current name without changing lookup aliases. A copied Lookup action
stays with the app that supplied it. A send is not an admission or delivery receipt.

Cold resolution and snapshot acquisition share `config :solve, lookup_timeout: 5_000`.
A previously acquired local name is resolved once per read. If that read misses the target
cache, acquisition reuses the result and charges the resolution time to the same budget.
The budget must be a positive integer and is validated on acquisition, not cache hits. Explicit
remote resolution uses a finite RPC timeout. Custom registry code and VM/distribution suspension
are not hard real-time bounded by that budget. A failed snapshot may already have registered
raw interest on the server; no local ref is not proof of physical detachment.

Lookup builds event bindings on installation or update, not on every read. The publisher PID
and version identify a publication, not its event destination. Lookup tracks membership and row
versions separately. Delayed edits from retired publishers cannot overwrite a successor.
Legacy full snapshots without logical routes retain their worker-bound actions.

Runtime updates require an existing acquired ref, canonical app PID, matching kind and a newer
nonnegative generation/revision. Unsolicited, versionless and retired updates cannot create
ownership.

### Availability and automatic recovery

Recovery synchronizes the latest published state. If the app settled before reconnection,
the first recovered render includes the current values, order and membership. Publications
that overlap recovery converge through subsequent updates, not a graph-wide atomic snapshot.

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
