# Concurrent hand/eye session

Use `flutter-scout --app <name> agent` for interactive exploration of an already
running named app. It maintains two independent VM connections: passive eyes
and one guarded hand. Screenshots remain explicit, manual commands. No app
wrappers or frame-pumping tricks are installed. Explicit `foreground()` uses
normal native macOS activation for this session's observed VM process only.
It shares the hand, preserves unresolved receipts/halts, sends no UI input,
and returns a freshly observed scene. It never automatically steals focus.

## macOS visibility and foreground()

A macOS Flutter window that is covered, minimized or on another Space stops
rendering, and the guard then rejects every input with
`error.reason:'agent_live_view_unavailable'`. Keep the window visible while
sending input. Other apps (for example several worktree builds running at
once) can take focus and cover it again. Focus itself is not needed: a partly
visible, unfocused window keeps rendering (lifecycle `inactive`), and Scout's
input goes to Flutter, not to the user's mouse or keyboard.

- `scene.blockedBy` (present only when `actionable:false`) and every input
  rejection carry `reason`, `message`, `nextStep` and `details`. Live-view
  reasons are `rendering_suspended`, `blocking_signals`, `app_errors`,
  `safety_evidence_incomplete` and `observation_unavailable`; details hold
  `rendering.status`, `framesEnabled`, `lifecycle`,
  `lastFrameworkFrameAgeMs`, `foregroundAvailable` and safety counts. A
  stopped, busy or receipt-bound hand uses `code:'agent_hand_unavailable'`;
  its `reason` (`connection_overflow`, `agent_receipt_required`,
  `agent_session_stopped`, ...) is about the connection, not the window.
  Branch on `blockedBy.reason`, never on `actionable` alone.
- When a person is using the Mac, ask them to leave part of the window
  visible instead of calling foreground(). Only when nobody is using it, call
  `await scout.foreground()` once before a burst of input and again only
  when a rejection reports `rendering_suspended`. It takes focus away from
  the user, so never call it per action or in a retry loop.
- foreground() polls passive observations for up to 5 seconds until rendering
  is active. It never pumps frames. On failure it returns `ok:false` with
  `error.reason`, for example `rendering_still_suspended` (with lifecycle,
  `frontmostApp` and `frontmostIsTarget`) or a request rejection such as
  `agent_foreground_activation_refused`, `agent_foreground_app_unidentifiable`,
  `agent_foreground_app_not_running` or `agent_foreground_unsupported`.
  Follow `nextStep`: restore the window by hand instead of adding osascript
  activation or sleeps. A frontmost `loginwindow` means the screen is locked
  or asleep, and no window can render until the user unlocks it.

## Headless drive (opt-in)

A session started with `--headless-drive` (or
`FLUTTER_SCOUT_HEADLESS_DRIVE=1` on launch/ensure/attach) records the choice
in its session directory; `agent` reads it when it connects. Its eyes, mutation
preflight and captures then send `headlessDrive:"true"` to a helper that
advertises `headlessDriveV1` (an older helper is never sent it, and the scene
says the helper did not report it).

In the helper, each such request renews a 5 s lease. While the lease holds and
the app is not on screen (lifecycle `hidden`/`paused`, or macOS reports the
display asleep, the screen locked, the session switched away or the window
occluded, read in-process each second at most), the helper advances
one frame before the request (so the observation, preflight or capture is
current) and an event-driven loop builds pending `setState` calls and app
animations between requests, at most 20 frames per second. The driving
overlay's own animation never keeps that loop running. The loop stops when
the lease lapses (`stoppedReason: lease_expired`, after disconnect) or the
app is on screen again (`rendering_resumed`, also when the loop was idle). Lifecycle is never faked. While
attached, an `NSProcessInfo` activity (through `dart:ffi`, no plugin code)
keeps macOS App Nap from throttling the hidden app; it still allows idle
system sleep and ends with the lease.

`rendering` then reports `status:'driven'`, `pixelFreshness:
'scout_driven_frame'`, `scoutSchedulesFrames:true` and `headlessDrive:
{driving, reason, notice, loop, stoppedReason, requestFrames, loopFrames,
maxLoopFps, leaseMs, appNap, lifecycleFaked:false}`. `reason` is
`display_asleep`, `screen_locked`, `session_inactive` or `window_occluded`
(read from macOS) or else `app_hidden`. Every
scene adds `headless: {driving, reason, lifecycle, notice}`; a `driven` view is
actionable only in an opted-in session. `foreground()` still needs real
rendering (`ok:false`, `rendering_still_suspended`, while only driven).
Native deeplinks still need a visible app.

Every macOS observation, with or without headless drive, carries
`rendering.host {hidden, hiddenReason, displayAsleep, screenLocked,
sessionLockFlag, loginWindowFrontmost, onConsole, windowVisible}`;
`status: active` needs Flutter frames and no hiding fact. `displayAsleep`
is every online display asleep (`CGDisplayIsAsleep`). `screenLocked` is
true only with the display awake and `com.apple.loginwindow` frontmost,
false when `CGSSessionScreenIsLocked` is unset, and null otherwise: macOS
sets that flag the moment the display sleeps, also inside the password
grace period. A suspended view adds `notVisibleBecause`, and the refusal
quotes it instead of guessing at a minimized window. `foreground()` also
reads the frontmost app after rendering looks active and returns `ok:false`
while the login window is in front.

## Client

Import the shipped `scripts/agent_client.mjs` from this skill's directory in a
persistent Node process. `ScoutAgent.connect({app})` returns the initial scene in
`agent.latest`; optional `binary`, `cwd`, `intervalMs`, and `maxItems` configure
the process. The client requires Node with built-in ES module support and no
third-party dependencies. Keep the object between tool calls and close it at
the end. Do not restart the client for every action.

```js
const agent = await ScoutAgent.connect({app: 'task-slug'});
const scene = await agent.observe();
// Preferred one-input helper: checks the receipt, acknowledges success,
// returns a fresh scene and every intervening alert; never retries.
const outcome = await agent.act(scene.viewRevision, {
  method: 'tap', args: [observedTarget],
});
// Check outcome.ok, outcome.result and outcome.scene before another action.
// outcome.viewRevision === outcome.scene.viewRevision, like observe's top level.
// Several observed keys in order, one receipt each, one final scene:
const keyed = await agent.taps(scene.viewRevision, ['btn.6', 'btn.0'],
  {allowUnrelatedChanges: true});
// Inputs decided from one scene that need no scene in between, one receipt
// and settle each; it stops at the first failure or drift and never retries:
const filled = await agent.steps(scene.viewRevision, [
  {method: 'input', args: ['AI Smoke'], params: {target: 'field.customer_name'}},
  {method: 'tap', args: ['btn.save']},
]);
// When ok is false, outcome.error and outcome.dispatch carry the receipt's
// reason (or the follow-up observation's), never null.
// Low-level alternative for fine-grained concurrent control:
// Use the revision and exact target just observed, not a guessed identifier.
const lowLevelScene = await agent.observe();
const ticket = await agent.start(lowLevelScene.viewRevision, {
  method: 'tap', args: [observedTarget],
});
// ticket.phase === 'accepted' does NOT establish dispatch or success.
// Consume events, including view changes, until the matching actionId arrives.
const {event} = await agent.next(10000);
// Continue consuming until the matching action receipt. Check event.result.
// A successful receipt must be acknowledged before another action:
await agent.acknowledge(ticket.actionId);
await agent.close();
```

### Shell bridge (no persistent Node tool)

`node agent_client.mjs serve --app <name> [--socket <path>]` detaches a
process that owns one `ScoutAgent` and listens on a Unix socket (default
`$TMPDIR/flutter-scout-<uid>/<name>.sock`, directory 0700, socket 0600). It
prints `{type:'serving', socket, pid, log, scene}` once connected, or the
connect error, and reuses a live bridge for the same app. `call --app <name>
[--brief|--compact] <method> [json|-]` sends one request and prints one JSON
line (exit 0 iff `ok:true`). `--brief` removes repeated protocol metadata at
any depth (capabilities, timings, protocol versions, command/run ids,
coordinate-frame and physical-pixel duplicates) and nothing else: outcomes,
errors, dispatch, omissions and safety fields stay. `--compact` (the one to
use by default) reshapes the brief reply to be read without a parser:
`ok`, `error`, `dispatch`, `actionId`, `viewRevision`, then `screen` and
`surface` lifted from the view, then `settle`, the rest, and `scene` last
(its revision only at the top level). `view.interactables` lists a plain
enabled control as its handle string and any other as `{id, ...}` with
only the notable facts (`enabled:false`, `selected`, `checked`, `toggled`,
`expanded`, `hitTestable:false`, a `label` the handle does not spell);
scrollables keep `id`, `axis`, `atStart`, `atEnd`. It leaves out nulls,
empty lists and objects, scene counters (`viewAgeMs`, `metrics`,
`images`), view descriptions (`screenEvidence`, `viewSignature`,
`visibleTextHash`, `viewport`, `perception`, an inactive keyboard,
active rendering's detail) and, from a successful receipt only, protocol
bookkeeping (identity, idempotency, generations, `stability`, `target`,
`resolution`, before/after, and `delta` when the reply has `settle`). It
never trims an error, a failed receipt, `settle`, `fieldValues`,
`dismissal`, `blockedBy`, `omitted`, `omittedSections`, `actionable`,
`inputBlockedReason`, `hand`, `safetyEvidenceStatus`, `runtimeHealth`,
`postcondition`, warnings or `events`; rendering that is not active keeps
all its facts. Methods mirror the client with named fields: `act {viewRevision,
action, timeoutMs}`, `taps {viewRevision, targets, allowUnrelatedChanges,
timeoutMs}`, `steps {viewRevision, actions, timeoutMs}`, `start`, `acknowledge {actionId}`, `reconcile {actionId,
viewRevision}`, `next {timeoutMs}`, `watch {condition, timeoutMs, wait}`, `react`,
`cancel {scope, conditionId}`, `query {method, params, args}`, `observe`,
`status`, `foreground`, plus `bridge` (bridge status), `disconnect` (close
Scout, keep the bridge) and `close`/`stop` (close Scout and end the bridge).
`-` reads the JSON from stdin. input/fill values may come from argv only when
every target is a field in the latest scene whose value Scout does not
redact and whose handle names no credential; otherwise the call returns
`bridge_stdin_required` with nothing sent, and the same JSON goes on stdin.
`watch` with `wait:true` is `watchUntil` (below); its call waits up to its
`timeoutMs` plus 30 s.

`scripts/scout-call --app <name> [--socket <path>] [--brief|--compact]
<method> [json|-]` (and `scout-call stop --app <name>`) sends the same
request without starting node: zsh opens the socket in-process. Its request
line is `{"params":...,"method":...,"brief":true}` (plus `"compact":true`
for `--compact`, so a bridge that predates compact answers brief); the
bridge applies them itself and writes `ok` first in every reply. For act, start and steps it
marks argv JSON inside params (`argv: true`), so typed values get the same
stdin-only checks (`-` reads stdin and is not marked), and a bridge that
predates a field refuses it with nothing sent. A missing bridge is
`bridge_not_running`; no reply within 150 s (a blocking watch: its
`timeoutMs` plus 30 s) is `bridge_call_timeout`, with
`dispatch_outcome_unknown` for input methods. It execs node's `call` where
zsh or its socket module is missing, or when the app name needs a hashed
socket path.

The bridge never retries or queues. When the agent process exits (or after
`disconnect`), the next call opens a new connection and adds
`bridge: {reconnected, reason, previousLoss}`. Revisions, action and condition
ids restart per connection, so only observe/status/query are served until the
caller has observed; other calls return `bridge_reconnected` with nothing sent.
`previousLoss.dispatch: dispatch_outcome_unknown` means the earlier input may
have run: check the fresh scene before deciding. A connection halted by
`connection_overflow` is replaced the same way on the next `observe` or
`status` when no input is running, pending or awaiting its receipt or
acknowledgement: that reply is the new connection's scene with
`bridge: {reconnected: true, reason: 'connection_overflow', previousLoss:
{code: 'connection_overflow', dispatch: 'not_dispatched', unreadAlerts}}`.
With an input outstanding it stays halted: read its receipt with `next`,
then `disconnect` and `observe`. disconnect/close are refused while an
input is running. An idle bridge stops after 30 minutes.

`next()` can remain pending while `observe`, `start`, `watch`, `react`, or
`cancel` requests run. Use only one event consumer and route events by
`actionId`/`conditionId`; do not discard unrelated alerts while waiting for one
receipt. New observations reach the agent through awaited tool results. This
does not by itself wake or interrupt a model that is still reasoning.

Shapes: `observe`, `status` and `watch` (with `wait`) return the scene at the
top level (`viewRevision`, `view`, `actionable`, `hand`); `act`, `taps` and
`steps` return `{ok, viewRevision, error?, dispatch?, result | taps | steps,
settle?, scene, events, viewEvents}` with the scene under `scene` and the same top-level
`viewRevision`. `settle` is present after every input that dispatched (see
SKILL.md): `{status, trigger, waitedMs, viewChanges, sinceInput}`; `status`
is `settled`, `unchanged` (nothing changed within one eyes interval, or
`basis: input_idle` when the receipt's `lateWindow` proved the input's work
done), `still_changing` or `unavailable`; `paintOnlyChange` names a target
whose paint alone changed. `events` holds every intervening receipt, condition, reaction
or stop; plain view updates are only counted in `viewEvents`.
Visible strings live in `view.visibleText` (or `scene.view.visibleText`).

## Driving overlay

`ScoutAgent.connect({app, overlay})` (default `true`) and `serve
--no-overlay` choose whether the app draws the in-app "AI is driving"
overlay for people watching; the CLI flag is `agent --[no-]overlay` and
`FLUTTER_SCOUT_OVERLAY=0|reduced` in the client's environment also applies.
The agent attaches it with a lease it renews while connected and detaches it
on close; a lost agent's overlay fades within the lease (at least 6 s). An
older helper without it is skipped silently. It is never part of a scene,
receipt, settle or stability signal.

## Three independent outcomes

1. `start(viewRevision, {method,args,params})` accepts one action and returns a
   ticket immediately. `dispatch:not_yet_established` is not success. A second
   action while the hand is occupied is rejected, never queued.
2. An `action` event carries the normal canonical dispatch, observation, runtime
   health, evidence and postcondition fields in `result`. It uses short input
   settling (`waitMs:0` where supported), not a business-completion wait. The
   normal safety/evidence work is still required; zero settling is not zero
   execution time. The next input is blocked until the matching event has been
   delivered and acknowledge(actionId) succeeds. A `dispatch:not_dispatched`
   failure (such as `live_view_changed`) sent nothing: once its receipt is
   delivered the hand is free for a new decision, with no acknowledge or
   reconcile. Other failures cannot be acknowledged: inspect the receipt,
   observe, then call reconcile(actionId, scene.viewRevision). Reconciliation
   never retries. Unknown dispatch stays halted; check app state, then close
   and reconnect. Rejected hand requests name the action and recovery call and
   include the current `scene` for one new decision.
3. `watch({text:'Ready'}, 8000)` returns a condition ticket; its later
   `condition` event says `met`, `timeout`, `observation_unavailable`,
   `system_dialog` (a native dialog appeared), `stopped`, or `cancelled`.
   It doesn't occupy the hand. This proves observed state only,
   not causality: already-visible "Ready" is not proof a new save completed.
   `watchUntil(condition, timeoutMs)` registers the same watch, consumes
   events until it ends and returns `{ok, status, conditionId, viewRevision,
   view, events, viewEvents}`; `ok` is true only for `met`, and other events
   it read (receipts, reactions, stops) are in `events`, view updates only
   counted. It is an event consumer, like act.

`reveal` with only a handle (`args:[handle]`, no `within`) of a control that
is built but out of view jumps each scroll region holding it, innermost
first, the shortest distance that shows it (a second pass centres it if an
edge bar covers it), bounded by `maxActions`, `maxDistance` and `timeout`;
no other region may move, every moved region is restored on failure, and
the receipt has `strategy: scroll_ancestors_to_target`, the actual
`direction` and `scrollRegionsAttempted`. A `target_not_visible` failure for
such a control names it in `error.nextStep` and
`details.suggestedActions[0].action`. With `within` (or for unbuilt text) it
stays the bounded stepwise search in `direction`.

Supported actions are tap, tap-text, long-press, input, fill, scroll, swipe,
scroll-to, back, dismiss, reveal, drag-start, drag-move, drag-end, drag-cancel, deeplink
and system-tap (one observed native dialog button; system-dialogs.md),
with normal typed parameters (examples for tap by handle or `params:{x,y}`,
input, scroll, swipe and reconcile are in gestures-and-visuals.md). Agent mode rejects
expectation parameters, safety overrides, file input, capture and screenshots.
Pass sensitive input through JSON stdin, never process arguments. Standalone
interaction commands and alternate transports are removed, not fallback paths.

`dismiss` is judged by its target, not by `ok` alone: read
`dismissal.{target, means, targetGone, closed, topAfter}`. `dismiss_not_closed`
means the input was sent and the target is still on screen (reconcile, then
decide); `no_safe_dismiss` and `nothing_to_dismiss` sent nothing. Dismiss is
never retried and never falls back to tapping a control or a guessed point;
`dismissal.closeControls` only lists handles for your own explicit decision.

Use query(method, params, args) for focused read-only inspect, where, locate,
bounds, drag-status and system-dialog (a fresh native dialog probe). For example query('locate', {text: 'Save'}) or
query('inspect', {sections: 'interactables,scrollables'}). A scene shows up
to six lists (`view.scrollables`); `view.omitted` counts what a scene cut,
and its `recoverWith` is the query that reads it in full. A named section is
never cut; `maxItems` accepts 1-500 and bounds only brief lists. It returns a canonical read result, not fresh authorization for another input;
observe and decide again after using it. No arbitrary command is accepted.

## Local reactions: explicit, bounded authorization

```js
const rule = await agent.react(scene.viewRevision,
  {text: 'Notice: Pause requested'},
  {type: 'tap', target: observedPauseHandle}, 10000);
```

Only register a tap rule when the user's task authorizes that exact response.
The target must already appear uniquely in the observed view. The condition
must still hold on a fresh observation, on the same screen and active surface,
with the same unique target, before the normal guarded mutation path dispatches.
One match allows at most one tap. No scripts, route guessing, fuzzy reactions,
retries, or unbounded sequences. A busy hand produces `hand_busy` evidence;
Scout rechecks later and never executes a disappeared, queued trigger.

`{type:'stop'}` instead stops future Scout input without pretending to cancel
an already-dispatched action. Conditions accept exactly one of `text`, `gone`,
`screen`, or `surfaceChanged:true`. Matching is exact. `text`/`gone` compare
with every visible text, interactable label and interactable handle. Missing
text in an omitted brief section is not proof of `gone`, nor is a missing
control once the job has seen the value as a control and the interactables
list is cut; such a timeout carries `absenceUnproven`. Maximum eight active jobs,
each 1–30,000 ms; screen/surface changes retire tap rules. Timeout does nothing.

Cancellation is deliberately explicit:

- `cancel('wait', conditionId)` stops only that condition wait.
- `cancel('reaction', conditionId)` removes only that rule.
- `cancel('actions')` stops future Scout input; there is no automatic resume.
- Cancelling an app operation requires its own authorized app action.
- `close()` drains the current action, closes both connections, and leaves the
  Flutter app running. Afterwards use the exact named `stop --clear-session`.
- Transport abort/loss is not app-operation cancellation. Reconcile any
  in-flight action before opening a new client or issuing further input.

## Observation and bounds

`inspect` reports `rendering.status`, `framesEnabled`, lifecycle, completed
framework-frame count, and age of the last observed framework frame. An old
frame can be a quiet screen. Disabled frames are suspended rendering, not a
healthy unchanged screen. `pixelFreshness:not_observed` explicitly excludes
compositor and platform-view pixels. Agent input requires active rendering and
the helper's `liveRenderingGuardV1` capability. Old helpers remain observable;
update the helper and fully relaunch for agent input. Every scene carries
`inputBlockedReason` (null when `actionable`), e.g. `system_dialog` (a native
dialog covers the app; `view.systemDialog`), `rendering_suspended`,
`helper_capability_missing`, `receipt_unacknowledged` or a halt reason.

Sampling defaults to 250 ms (configurable 100–10,000); reads are deduplicated,
not piled up. Identical semantic/safety/rendering state is coalesced. Unread
plain view updates are coalesced too: the queue keeps only the newest `view`
event, whose `coalescedViews` counts the unread ones it replaced (conditions,
reactions, `transientText` and revision history saw every sample), so an
agent that only observes or waits, however long and however busy the screen,
never overflows it. Alerts (receipts, condition and reaction results) are
retained up to 64 unread. Past that, input halts and terminal evidence is
reserved rather than silently losing one: `inputBlockedReason` and
`hand.halted` are `agent_event_overflow`, and `blockedBy`/rejections carry
`reason: 'connection_overflow'` with a `nextStep` and `details {unreadAlerts,
maxEvents, renderingAffected: false}`. It is never a rendering or visibility
state. Read the receipts you need, then close and reconnect (the shell bridge
does this by itself, below). Polling can miss transitions shorter than a
sample, and an event is evidence of a past observation, not a reusable
current action authorization.
A caller's `observe()` adds `transientText` (`text`, `shownMs`, `goneAgoMs`):
visible texts that samples saw appear and vanish since the caller's previous
observe, at most 12 (`transientTextOmitted` counts older ones). A truncated
text list never counts as a vanish.

All actions carry the decision's `viewRevision`; a changed revision is
rejected, with one exception. tap (including `button` and a double tap's
`taps`/`intervalMs`) or long-press on one exact observed handle,
input with `params.target`, fill keyed by handles, and scroll or swipe with
`params.target` (plus `distance`) still proceed when the only change is
in-place text outside those targets, such as a clock or a countdown label.
Route, surface, rendering, safety evidence, field values, scroll state, the
kind and state of every control, and the target nodes must be unchanged, and
text must not appear or disappear. With an explicit
`"allowUnrelatedChanges": true` on the action, those other changes are
accepted too (a sync toast, a live list, a keypad display the previous key
press updated, a suggestion sliding in), as long as run, screen, surface,
rendering, errors and field values are unchanged and every target is
identical, enabled and hit-testable. A dialog or sheet is the same surface
while it stays mounted (`activeSurface.instance`) and keeps its name for
that time. It is named from its stated title (an app bar, navigation bar or
dialog title, a `Semantics` header; `source` `appBarTitle`, `dialogTitle`,
`header`), else its one prominent heading (`heading`), else its content
widget type (`widgetType`, such as `MemberListScreen`), and only then from
its first text. A control's `instance` works the same way: a handle whose
`instance` changed names another control, so a decision on it is stale. Whether something now covers a target is
decided by the app's hit test at dispatch. A coordinate tap (`params.x/y`,
optionally `button`/`taps`) follows the same rules with the point as its
target: the CLI checks everything but geometry (brief views carry none) and
sends `freshPoint {x, y, snapshotId}`; the helper finds the decided snapshot
in its bounded history and dispatches only if the same screen, surface and
field values hold, the same controls, fields and texts lie at the point,
each identical, and its hit test reaches the innermost control there
(`pointFreshness {status, atPointNow, hitTarget, hitPath}` in the receipt).
Otherwise it refuses with `stale_state_generation` and `details.pointChange
{atPointDecided, atPointNow}`; an evicted decided snapshot is refused too.
A plain overlay that is neither a control nor text is not seen at the point.
Text-target, navigation and deeplink actions need the exact revision. A
rejection names its cause in `details.staleReason`, and its `nextStep` the
current revision: the rejection's `scene` is current, so decide from it. Fresh CLI preflight verifies
run/runtime and rendering and repeats the same comparison against the
decision view; the helper checks generation, target safety, and rendering
again at dispatch. When the app changes again between that preflight and
dispatch, an exact-target action still dispatches only if the app finds the
same surface, field values and identical target nodes
(`targetFreshness.status: targets_unchanged` in the receipt).
No frame age heuristic authorizes a stale decision. Runtime replacement,
unavailable reads, unknown action outcomes, or incomplete safety stop the loop.
Make a fresh deliberate decision after reconciliation, never just replace the
revision on the old action.

## Raw JSONL contract (agentProtocol 2)

The first line is a `type:ready` response. Subsequent requests require a unique
`id` (1–64 ASCII letters/digits/underscore/hyphen), `method`, and only the fields
shown above. Replies may arrive out of order and echo `id`. Consume the normal
Scout envelope's `result` once. Methods: observe, status, start, watch, react,
foreground (no parameters), next (`timeoutMs` 0–30,000), acknowledge (`actionId`), reconcile (`actionId`,
`viewRevision`), query (`query: {method,args,params}`), cancel, close.
Raw request lines are at most 64 KiB;
at most 16 requests in flight. Ids of the form `q<n>` (the shipped client's)
must increase and have no count limit; other ids are limited to 10,000 per
connection.
Malformed/uncorrelated output, child exit or transport timeout invalidates the
shipped client. Its error has a distinct `code` (`scout_agent_exited`,
`scout_agent_protocol_error`, `scout_agent_request_timeout`, ...) plus
`exitCode`, `signal` and the last CLI `stderr` line. `dispatch` is
`dispatch_outcome_unknown` only when an input (start/act, unread receipt or
armed reaction) was in flight; otherwise `not_dispatched`. Connect failures keep
the CLI cause: `session_not_registered`, `agent_session_busy`,
`scout_helper_missing`, `scout_app_unreachable`, `scout_agent_protocol_mismatch`.
No retries are implemented.

Do not use `--single-json`, nested `flutter-scout serve`/`batch`, a Scout
process per request, or PTY echo for this stream. Use one persistent pipe (the
client or its shell bridge) and manual screenshots when
appearance, custom paint, or native content matters.
