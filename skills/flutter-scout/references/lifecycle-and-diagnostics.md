# Lifecycle and diagnostics

Use a unique `--name` for every task. `ensure` joins or reuses that named
session; `launch --replace` intentionally replaces it. Named runtime data lives
under the resolved Flutter project regardless of command cwd and is addressable
with global `--app`. Legacy duplicate roots for one label are reported with
their session directories and run IDs; Scout refuses to choose or launch until
the obsolete session is explicitly stopped or cleared.

`status` reports the session mode, owner PID, VM URI health, hot-update
capability, and persistent transport. A stale VM URI is refreshed from owned
logs when possible. If it cannot be refreshed and the exact owned run (or the
macOS app it opened) is still alive, the address and record are kept
(`vmServiceAnswering: false`, `sessionRecordKept: true`): a loaded machine can
miss one check. Only when nothing owned is alive does Scout mark the session
stopped, terminate its verified VM log listener, and clear stale runtime files.
A `starting` or `helper_not_ready` record is promoted to `ready`
(`promotedToReady: true`) once `status` sees the helper answer.
For Scout-owned macOS launches, `status` also reports the per-run `launchd`
supervisor, its current worker state, and the last recorded Flutter-tool exit.
The supervisor survives terminal or agent cleanup and restarts an abnormally
lost worker. If the Flutter process survived, the new worker adopts it instead
of launching a duplicate. A normal Flutter-tool exit is recorded and returns a
successful supervisor result, so it does not create a relaunch loop or reset
the app unexpectedly. Other platforms retain the detached-worker fallback.
When a macOS build must inherit a temporarily unlocked signing Keychain, pass
`--inherit-launch-context` from inside the command that owns that Keychain.
Scout then uses the detached-worker fallback for that run. It preserves the
caller security context through signing, but has no launchd crash recovery and
does not survive logout.

On macOS, Scout builds with `flutter build macos --debug`, opens the app through
LaunchServices (`open -n`) and then runs `flutter attach` for reload and
restart. The app is therefore its own privacy (TCC) responsible process in the
user's GUI session: microphone, camera and Bluetooth prompts name the app, its
System Settings toggles apply, and Keychain access works without
`--inherit-launch-context`. Reload, restart, `stop` and app prints in `logs`
behave as with `flutter run`; `stop` also ends the exact app it opened. Flutter
accepts the app's VM-service URL for `attach` only as a process argument, so it
is visible to local process inspection while the run lives. Set
`FLUTTER_SCOUT_MACOS_DIRECT_RUN=1` to launch with `flutter run` instead; the app
is then a child of Scout's worker, which macOS treats as the responsible
process, so privacy-gated requests are denied without a prompt.
If the app remains reachable after its Scout-owned Flutter runner exits,
`status` reclassifies the session as attach-only and reports
`ownershipLossReason: owner_process_exited`. The app remains available for
inspection and actions, but Dart edits require a fresh Scout-owned launch.

A Scout-built app keeps the run ID it was compiled with, and the helper accepts
actions only for that run (`run_mismatch` otherwise). After a plain `stop`
(which keeps the session record), the same installed build can be relaunched
outside Scout, for example with `xcrun simctl launch`, and re-attached with
`--app <name> attach --debug-url-file <file>` or `ensure --debug-url-file`.
Scout adopts the helper's run only when this session's record names that run
and descends from a Scout launch; the response reports
`runIdentityRecovered: true` and `runIdentityProof: session_record`. The
record keeps that lineage, so stop, relaunch and attach can repeat any number
of times. An ordinary attach-only record never proves a run, and an explicit
`--device` must match the recorded device.

After `stop --clear-session`, or in a later session reusing a cached build,
nothing in the record proves the run. Pass the `runId` that your own Scout
`launch`/`ensure` reported when it built the app. A cleared session is no
longer registered, so name it again with `ensure`:

```bash
flutter-scout --single-json ensure --device <id> --project <app> --name <task> \
  --debug-url-file <0600-file> --expect-run-id <runId>
```

While the session is still registered, `--app <task> attach --debug-url-file
<file> --expect-run-id <runId>` works too. Scout adopts the run only when the
helper reports exactly that ID (`runIdentityProof: expected_run_id`);
otherwise it fails with `expected_run_id_mismatch` and changes nothing. With
`--expect-run-id`, `ensure` never builds: no ready app fails with
`vm_service_uri_not_found` and `launch: not_attempted`. Never take the ID from
a `run_mismatch` error: that app belongs to a run you did not start.
When the URI file is missing but a verified Scout-owned run remains alive,
`status` restores it from that run's scoped log. From the app project, commands
also select the sole current named session automatically; multiple candidates
require an explicit `--app <name>`.

The VM log listener is owned by the exact Flutter-run PID and exact session
directory. It exits with its owner. Connection errors use exponential backoff
and periodic summaries instead of writing one line per retry.

One project and device can have only one live named session by default:
`launch` or `ensure` with a new name returns `project_in_use` and names the
running session, because both runs share the build output. Reuse that session
with `--app <name>`, stop it, or pass `--allow-parallel` deliberately. Without
`--app`, `status` lists the named sessions under the current project in
`projectSessions`. `apps` reports each registered session's `state`, `live`,
`device`, `ageSeconds` and `updatedAt`; `apps --running` lists only live ones.
A stopped or failed session with the same name in another project no longer
blocks a new session; only two live ones are ambiguous.

`--headless-drive` on `launch`, `ensure` or `attach` (or
`FLUTTER_SCOUT_HEADLESS_DRIVE=1` in their environment) opts a debug session
into headless drive (agent-session.md); without it the session's record is
removed. Their envelopes, `status` and `doctor` report `headlessDrive`
(`enabled`, `source`, and in `status` whether the app is visible now, with a
`HEADLESS:` notice when it is not). On macOS, `status` (macOS sessions) and
`doctor` also report `hostPower`, read-only from `pmset`, `sysadminctl` and
`ioreg`: display and system sleep minutes, whether idle system sleep is
prevented now and by whom, the screen-lock delay, whether closing the lid
sleeps, `normalRunStoppedBy` (what stops a visible-window run) and what
headless drive does not cover (system sleep, closed lid). Scout never changes
these settings.

For an iOS Simulator or Android emulator session, `doctor` also reports
`systemDialogs`: the mechanism for native permission prompts
(`axe_accessibility` or `adb_uiautomator`), whether it is installed, and the
install hint (`brew install cameroncooke/axe/axe`) when AXe is missing. See
system-dialogs.md.

Useful commands:

```bash
flutter-scout devices
flutter-scout doctor --project <app> --device <id>
flutter-scout ensure --device <id> --project <app> --name <task>
flutter-scout --app <task> status
flutter-scout apps --running
flutter-scout apps
flutter-scout apps --all
flutter-scout apps --prune
flutter-scout --app <task> logs --summary
flutter-scout --app <task> stop --clear-session
flutter-scout --version
```

## Reading logs

Read runtime output with `logs`, not by opening `logs.txt` or per-run log
files. `logs` picks the active run's log, redacts VM capability URLs and
registered secrets, collapses duplicated app output, and drops known macOS
toolchain noise (reported as `suppressedNoiseLines`).

```bash
flutter-scout --app <task> logs --summary            # counts, signals, important lines
flutter-scout --app <task> logs --last 50            # newest 50 lines (max 1000)
flutter-scout --app <task> logs --contains 'Exception' --last 20
```

There is no `--tail` or `--follow`. Results include `cursor` and `truncated`.
Attach-only sessions report `available:false`, because Scout cannot read the
owning IDE or terminal console.

Attach-only sessions can inspect and use VM-service reload, but hot restart
requires a Scout-owned Flutter process. A changed native plugin, asset pipeline,
build setting, or pubspec requires relaunch.

After a merge or branch switch that deletes asset files, relaunch the app
instead of hot reloading or restarting. Until
[flutter/flutter#196907](https://github.com/flutter/flutter/issues/196907) is
fixed in stable, a reload or restart that cannot upload a missing asset makes
the Flutter tool retry forever, opening hundreds of connections a second to the
app's debug service. Within seconds every local port on the Mac is used, and
all networking fails (`EADDRNOTAVAIL`, browser `ERR_ADDRESS_INVALID`) until that
Flutter tool exits. Signs: `restart_timeout` or a failed reload, plus
`Could not update files on device: PathNotFoundException` in `logs`. Stop the
session at once (`stop --clear-session`, or end its `flutter attach` /
`flutter run` process), then relaunch with `ensure`. Networking recovers about
30 s later.

A rejected reload does not mean the app died. Check `status`, reuse/repair the
same named session, and reserve `stop --clear-session` plus relaunch for a dead
run or a rebuild-requiring change.

## Reload and restart outcomes

Every `reload` and `restart` result has a compact top-level `timing`:
`ackMs` (signal until Flutter acknowledged), `postAckStableMs` (helper
reachability plus one short stability observation, or null if not reached),
`sourceVerificationMs`, `totalMs`, `commandMs`, and, when Flutter printed its
own duration, `flutterReportedMs` and `scoutOverheadMs`. The `stability` field
is the helper's own observation. When the helper cannot provide one, Scout
does not wait longer and `timing.stabilityObservation` is `unavailable`.
Source verification still runs.

The final response's top-level `ok` is the outcome, and a failed update exits
non-zero. A response never nests `ok:true` inside a failure: the Flutter
acknowledgement reports `acknowledgement.status` (`acknowledged`, `rejected`,
`timed_out`), and heartbeats carry no `ok`. Flutter prints
`Restarted application in ...` even after a restart it rejected; Scout does
not count that line as success.

- `reload_rejected` / `restart_rejected`: Flutter refused the update and the
  app still runs the previous code (`error.appState:
  previous_code_still_running`). `error.message` starts with that fact and
  then Flutter's first error. `error.rejectionDetails` lists a VM rejection's
  lines; `error.suggestedCommand: "restart"` means Flutter said a hot restart
  is required (for example, a changed field type). Compile errors carry
  `error.compilerDiagnostics`. `error.failureCause.kind` says what to do:
  - `dart_compile_error`: fix the code, then repeat the command.
  - `repeated_compile_error`: the same compile error as the previous rejected
    update in this run. If the code is already fixed on disk (`dart analyze`
    is clean), the Flutter tool's incremental compiler is out of sync.
  - `stale_flutter_compiler`: proven out of sync. The compiler says a member
    or type is missing, but the declaring file on disk has it
    (`failureCause.evidence[].declaredIn`). This happens when a file changed
    while the tool compiled it. Every reload and restart in this run fails
    the same way.
  - `flutter_tool_rejected`: a VM rejection; follow `suggestedCommand`.

  For the last three, `error.nextSteps` gives the exact
  `flutter-scout --app <name> launch --replace --device <id> --project <path>`
  command. Scout never relaunches on its own: a relaunch rebuilds the app
  and loses its state, so run it when that is acceptable.
- `reload_source_mismatch` / `restart_source_mismatch`: `error.mismatchedFiles`
  lists the project-relative Dart files the VM still runs differently. Save
  them (another process may be mid-edit) and repeat the command; if a reload
  mismatch persists, restart, and if that persists too, relaunch with
  `launch --replace`.
- `reload_ack_timeout` / `restart_ack_timeout`: Scout waits for Flutter's
  acknowledgement while the Flutter tool shows progress (new output or CPU),
  and stops after 30 s (restart) or 60 s (reload) without progress, or at
  180 s in all (`error.waitEnd`: `quiet_window` or `hard_limit`). So a slow
  restart of a large app normally returns its real outcome. If it still times
  out, `error.toolState` says why:
  - `not_alive`: the Flutter tool exited. Relaunch with `ensure`.
  - `in_progress`: the tool is still working (it printed output, used CPU, or
    the app already runs a new runtime). Do not send another signal: Flutter
    ignores reload and restart signals while one is running. Run `status`
    and read `lastHotUpdate.pendingAcknowledgement.status`: `completed_late`
    (finished; the new code is live), `rejected_late` (failed; `message` says
    why) or `still_pending` (wait and run `status` again). `unknown` means
    the run was replaced or its log is gone.
  - `silent`: the tool printed nothing and used no CPU since the signal. It
    may be hung. Check logs once more, then `stop --clear-session` and relaunch.

  `lastToolLine`, `secondsSinceSignal`, `toolCpuSecondsSinceSignal` and
  `processState` are the facts behind that classification. The next `reload`
  or `restart` also reports `previousHotUpdate.status` for the timed-out one.

When `status` reports ownership loss, `ensure` preserves the running app and
the ownership-loss diagnosis instead of claiming Scout still owns it. Use
`launch --replace` only when replacing that app with a fresh reload-capable run
is acceptable.

Always stop Scout-owned sessions. Verify the reported Flutter PID and listener
PID are gone; do not kill unrelated IDE or human-owned Flutter processes. On
macOS, `stop` first unloads the exact trusted `launchd` service identity, then
terminates the verified Flutter process.

## Launch timeouts

A launch waits for silence, not for the clock. It gives up after
`--launch-idle-timeout` seconds without new runner output (default 180) and is
bounded by `--launch-timeout` (default 1200). Both are accepted by `launch` and
`ensure`, and `ensure` forwards them to the launch it falls back to.

A cold first iOS or macOS build can spend minutes inside `pod install` or Swift
package resolution without printing. While the runner is silent, Scout samples
the CPU time of the runner's process tree; a build that keeps using CPU counts
as progress, so only a stalled build hits the idle limit.

When a launch fails, `error.message` names what ended the wait, the last output
time and line, and the option to change. `failureMode` is `idle_timeout`,
`hard_timeout`, `runner_exited` (the runner stopped) or `runner_probe_failed`
(Scout could not confirm the runner for 30 s, usually under heavy machine load).
When the log shows a known cause, `failureCause` gives `cause`, the `evidence`
line and a `hint`: `device_unavailable`, `install_failed_insufficient_storage`,
`dart_compile_failed`, `cocoapods_failed`, `gradle_build_failed`,
`native_build_failed`, `app_exited_during_launch` or a `macos_app_*` code. A
shut-down iOS Simulator fails at once with `device_not_booted` and the boot
command. Read these fields instead of repeating the same launch.

## Helper readiness wait

After the VM service is found, launch waits for the helper. The base window is
20 s, or as long as the post-build phase (app start and file sync) took, up to
120 s. Past it, the wait continues while the VM service answers and the app or
runner makes progress: new run-log output, an isolate state or extension
change, or process CPU. It never passes `--launch-timeout`. It ends early when
Flutter's own extensions have been registered for one base window without
Scout's (main() lacks the initializer), or when the owned runner exited and
the VM service is silent. `ensure` and `attach` use the same rule with an 8 s
base for an app that is already running. Scout only observes: it never resumes
a paused isolate or retries. stderr gets `await_helper_ready`,
`helper_wait_extended` and `helper_wait_heartbeat` records. On macOS, the
LaunchServices wait for the app's VM service (120 s base) extends the same way
while the opened app is alive and printing or using CPU.

If the helper still did not answer, the result is `ok:false` with
`launched:true`, `ready:false`, `failureMode: helper_not_ready` and
`helperWait` (`stopReason`: `no_progress`, `vm_service_unresponsive`,
`helper_absent_after_framework_ready`, `runner_exited` or `hard_timeout`;
`waitedMs`, `baseWindowMs`, `isolateState`, `lastProgress`). `failureCause`
and `error.message` say what was observed, how long Scout waited and why it
stopped. While the VM service answers or the owned run is alive, the run stays
owned and the record is kept as `helper_not_ready` (`sessionRecordKept:
true`). Recover it without relaunching:

```bash
flutter-scout --app <task> status    # promotes to ready once the helper answers
flutter-scout --single-json ensure --device <id> --project <app> --name <task>
```

An `ensure` that finds a launch in progress waits for that launch's final
result (its lease), bounded by `--launch-timeout`, before it checks the app.
`ensure` never falls back to a build while an app answers at the session or
its exact owned run is alive: it fails with `helper_not_ready` or
`vm_service_not_answering` and `launch: not_attempted`. A plain `launch`
refuses the same session with `session_already_running`. Use
`launch --replace` only to replace that app deliberately.

## Memory on small machines

Run one app at a time on small machines (16 GB): several simultaneous app
runs crashed one. `doctor` reports `hostMemory` (`memory_pressure -Q` on
macOS, `/proc/meminfo` on Linux). Below 20% free memory, `doctor`, `launch` and
`ensure` add a `warnings` entry with `code: low_free_memory`,
`freePercent`, `thresholdPercent` and `otherLiveScoutRuns`, and write one
`low_free_memory` stderr record. Scout only warns; stop runs you no longer
need yourself.

`stop --clear-session` escalates to SIGKILL for an exact owned Flutter tool
that ignores SIGTERM, including one orphaned after its worker died.
