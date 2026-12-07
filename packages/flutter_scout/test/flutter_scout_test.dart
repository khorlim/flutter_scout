import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:flutter_scout/flutter_scout.dart';
import 'package:test/test.dart';

void main() {
  test('CLI can be constructed', () {
    expect(FlutterScoutCli(), isA<FlutterScoutCli>());
  });

  test('hot reload allows slow Flutter-tool acknowledgements', () {
    final cli = FlutterScoutCli();

    expect(
      cli.debugHotUpdateAcknowledgementTimeout('reload'),
      const Duration(seconds: 60),
    );
    expect(
      cli.debugHotUpdateAcknowledgementTimeout('restart'),
      const Duration(seconds: 30),
    );
  });

  group('acknowledgement wait past its quiet window', () {
    final cli = FlutterScoutCli();
    const quiet = Duration(seconds: 30);

    test('a silent tool ends the wait at the quiet window', () {
      expect(
        cli.debugHotUpdateAckWaitDecisions(
          quietWindow: quiet,
          checks: const [(30, false, 0.1)],
        ),
        [false],
      );
    });

    test('a working tool keeps it going until it is quiet for the window', () {
      expect(
        cli.debugHotUpdateAckWaitDecisions(
          quietWindow: quiet,
          checks: const [
            (30, false, 12.0), // compiling
            (35, true, 0.0), // printed
            (40, false, 0.0),
            (60, false, 0.1),
            (65, false, 0.0), // 30s since the last progress
          ],
        ),
        [true, true, true, true, false],
      );
      expect(
        cli.debugHotUpdateAcknowledgementHardLimit,
        const Duration(seconds: 180),
      );
    });
  });

  test('status reports whether a timed-out restart finished later', () async {
    await _withTempCwd(() async {
      final session = Directory('.flutter_scout')..createSync();
      File(p.join(session.path, 'session_meta.json')).writeAsStringSync(
        jsonEncode({
          'mode': 'attach_only',
          'state': 'ready',
          'runId': 'run-1',
          'lastHotUpdate': {
            'action': 'restart',
            'ok': false,
            'runId': 'run-1',
            'pendingAcknowledgement': {
              'action': 'restart',
              'sinceCursor': 0,
              'timedOutAt': '2026-12-07T00:00:31.000Z',
            },
          },
        }),
      );
      final log = File(p.join(session.path, 'logs.txt'));
      log.writeAsStringSync(
        '[2026-12-07T00:00:05.000Z] [FLUTTER_STDOUT] Performing hot restart...\n',
      );

      Future<Map<String, Object?>> pending() async {
        final out = _StatusCapture();
        await IOOverrides.runZoned(
          () => FlutterScoutCli().run(['status']),
          stdout: () => out,
        );
        final status = jsonDecode(out.text) as Map<String, dynamic>;
        return ((status['lastHotUpdate'] as Map)['pendingAcknowledgement']
                as Map)
            .cast<String, Object?>();
      }

      expect((await pending())['status'], 'still_pending');

      log.writeAsStringSync(
        '[2026-12-07T00:00:45.000Z] [FLUTTER_STDOUT] Restarted application in 40,120ms.\n',
        mode: FileMode.append,
      );
      final done = await pending();
      expect(done['status'], 'completed_late');
      expect(done['message'], contains('Restarted application'));
    });
  });

  group('post hot-update inspection', () {
    Map<String, dynamic> waitStableResponse({
      String state = 'stable',
      int semanticChangeCount = 0,
    }) => <String, dynamic>{
      'ok': true,
      'action': 'wait-stable',
      'stable': state == 'stable',
      'stability': <String, Object?>{
        'state': state,
        'actionable': state == 'stable',
        'stoppingReason': 'semantic_quiet_and_no_frame_activity',
        'samples': <String, Object?>{
          'count': 3,
          'semanticChangeCount': semanticChangeCount,
        },
      },
    };

    test(
      'allows bounded slow helper responses after acknowledgement',
      () async {
        final probeBudgets = <Duration>[];
        var inspectCalls = 0;

        final result = await FlutterScoutCli()
            .debugWaitForPostHotUpdateInspection(
              timeout: const Duration(milliseconds: 100),
              probeTimeout: const Duration(milliseconds: 40),
              inspect: (timeout) async {
                probeBudgets.add(timeout);
                inspectCalls += 1;
                await Future<void>.delayed(const Duration(milliseconds: 25));
                return <String, dynamic>{
                  'ok': true,
                  'runtimeInstanceId': 'runtime-1',
                  'inspection': inspectCalls,
                };
              },
              // The UI changed while settling, so the first snapshot is stale.
              waitStable: (_) async {
                await Future<void>.delayed(const Duration(milliseconds: 5));
                return waitStableResponse(semanticChangeCount: 1);
              },
            );

        expect(result, isNotNull);
        expect((result!['after']! as Map)['inspection'], 2);
        expect(result['refreshed'], isTrue);
        expect(probeBudgets, hasLength(2));
        expect(
          probeBudgets.every(
            (budget) => budget >= const Duration(milliseconds: 25),
          ),
          isTrue,
        );
      },
    );

    test(
      'returns the helper stability observation and skips a redundant inspect',
      () async {
        var inspectCalls = 0;

        final result = await FlutterScoutCli()
            .debugWaitForPostHotUpdateInspection(
              timeout: const Duration(milliseconds: 100),
              probeTimeout: const Duration(milliseconds: 20),
              inspect: (_) async {
                inspectCalls += 1;
                return <String, dynamic>{
                  'ok': true,
                  'inspection': inspectCalls,
                };
              },
              waitStable: (_) async => waitStableResponse(),
            );

        expect(inspectCalls, 1);
        expect(result!['refreshed'], isFalse);
        expect((result['after']! as Map)['inspection'], 1);
        expect((result['stability']! as Map)['state'], 'stable');
      },
    );

    test(
      'does not spend more time when the helper cannot observe stability',
      () async {
        for (final waitStable
            in <Future<Map<String, dynamic>?> Function(Duration)>[
              (_) async => <String, dynamic>{'ok': true},
              (_) async => <String, dynamic>{
                'ok': false,
                'error': {'code': 'unknown_extension'},
              },
              (_) async => throw TimeoutException('helper busy'),
            ]) {
          var inspectCalls = 0;
          final result = await FlutterScoutCli()
              .debugWaitForPostHotUpdateInspection(
                timeout: const Duration(milliseconds: 100),
                probeTimeout: const Duration(milliseconds: 20),
                inspect: (_) async {
                  inspectCalls += 1;
                  return <String, dynamic>{'ok': true};
                },
                waitStable: waitStable,
              );

          expect(inspectCalls, 1);
          expect(result!['stability'], isNull);
          expect(result['refreshed'], isFalse);
        }
      },
    );

    test('keeps production inspection recovery bounded and short', () {
      final policy = FlutterScoutCli().debugPostHotUpdateInspectionPolicy();

      expect(policy['timeout'], const Duration(seconds: 30));
      expect(policy['probeTimeout'], const Duration(seconds: 12));
      expect(policy['probeTimeout']! < policy['timeout']!, isTrue);
      // The helper observation must fit inside the CLI call budget, and both
      // stay well under a second of added reload latency for a settled app.
      expect(
        policy['stabilityObservationBudget']! < policy['stableTimeout']!,
        isTrue,
      );
      expect(
        policy['stabilityObservationBudget']! <=
            const Duration(milliseconds: 600),
        isTrue,
      );
    });

    test('still requires a new runtime after hot restart', () async {
      var inspectCalls = 0;

      final result = await FlutterScoutCli()
          .debugWaitForPostHotUpdateInspection(
            timeout: const Duration(milliseconds: 100),
            probeTimeout: const Duration(milliseconds: 20),
            previousRuntimeInstanceId: 'runtime-before',
            requireNewRuntime: true,
            inspect: (_) async {
              inspectCalls += 1;
              return <String, dynamic>{
                'ok': true,
                'runtimeInstanceId': inspectCalls == 1
                    ? 'runtime-before'
                    : 'runtime-after',
              };
            },
            waitStable: (_) async => waitStableResponse(),
          );

      expect((result!['after']! as Map)['runtimeInstanceId'], 'runtime-after');
      expect(inspectCalls, 2);
    });
  });

  group('hot-update acknowledgement', () {
    const ts = '[2026-11-02T03:00:00.000Z]';

    test('reads past a log window that the old fixed cursor overflowed', () {
      // Each poll reads only what was appended since the previous poll, so a
      // chatty app no longer turns an applied reload into an unprovable one.
      final chatter = <String>[
        for (var index = 0; index < 4000; index++)
          '$ts [FLUTTER_STDOUT] flutter: tick $index ${'x' * 80}',
      ];
      final scan = FlutterScoutCli().debugScanHotUpdateAcknowledgement(
        'reload',
        [
          chatter,
          chatter,
          ['$ts [FLUTTER_STDOUT] Reloaded 1 of 13323 libraries in 7,888ms.'],
        ],
      );

      final outcome = scan['outcome']! as Map;
      expect(outcome['ok'], isTrue);
      expect(outcome['message'], contains('Reloaded 1 of 13323 libraries'));
      expect(scan.containsKey('logWindowGap'), isFalse);
    });

    test('still finds the acknowledgement after a skipped window', () {
      final scan = FlutterScoutCli().debugScanHotUpdateAcknowledgement(
        'restart',
        [
          ['$ts [FLUTTER_STDOUT] Performing hot restart...'],
          ['$ts [FLUTTER_STDOUT] Restarted application in 123,049ms.'],
        ],
        truncateLastPoll: true,
      );

      expect((scan['outcome']! as Map)['ok'], isTrue);
      expect(scan['logWindowGap'], isTrue);
    });

    test('captures the multi-line reason of a VM reload rejection', () {
      final scan = FlutterScoutCli().debugScanHotUpdateAcknowledgement('reload', [
        [
          '$ts [FLUTTER_STDOUT] Performing hot reload...',
          '$ts [FLUTTER_STDERR] Hot reload was rejected:',
        ],
        [
          '$ts [FLUTTER_STDOUT] flutter: unrelated app print',
          "$ts [FLUTTER_STDERR] Const class cannot remove fields: Library:'package:app/main.dart' Class: Settings.",
          '$ts [FLUTTER_STDERR] Try performing a hot restart instead.',
        ],
      ]);

      final outcome = scan['outcome']! as Map;
      expect(outcome['rejected'], isTrue);
      expect(outcome['rejectionReason'], 'flutter_tool_rejected');
      expect(
        outcome['message'],
        "Hot reload was rejected: Const class cannot remove fields: Library:'package:app/main.dart' Class: Settings.",
      );
      expect(outcome['reason'], startsWith('Const class cannot remove fields'));
      expect(outcome['rejectionDetails'], hasLength(2));
      expect(outcome['suggestedCommand'], 'restart');
      expect(scan['awaitsRejectionDetails'], isFalse);
    });

    test('waits for rejection reasons that have not been flushed yet', () {
      final scan = FlutterScoutCli().debugScanHotUpdateAcknowledgement(
        'reload',
        [
          ['$ts [FLUTTER_STDERR] Hot reload was rejected:'],
        ],
      );

      final outcome = scan['outcome']! as Map;
      expect(outcome['message'], 'Hot reload was rejected:');
      expect(outcome.containsKey('suggestedCommand'), isFalse);
      expect(scan['awaitsRejectionDetails'], isTrue);
    });

    test('compile errors keep their diagnostics and suggest no restart', () {
      final scan = FlutterScoutCli().debugScanHotUpdateAcknowledgement('reload', [
        [
          "$ts [FLUTTER_STDERR] lib/main.dart:3:1: Error: Expected ';' after this.",
          '$ts [FLUTTER_STDERR] Hot reload was rejected:',
        ],
      ]);

      final outcome = scan['outcome']! as Map;
      expect(outcome['rejectionReason'], 'dart_compile_error');
      expect(outcome['message'], contains('lib/main.dart:3:1: Error:'));
      expect(outcome.containsKey('suggestedCommand'), isFalse);
      expect(scan['awaitsRejectionDetails'], isFalse);
    });

    test('records tool progress but not app prints', () {
      final scan = FlutterScoutCli().debugScanHotUpdateAcknowledgement(
        'restart',
        [
          [
            '$ts [FLUTTER_STDOUT] flutter: app heartbeat',
            '$ts [FLUTTER_STDOUT] Performing hot restart...',
            '$ts [VM_STDOUT] flutter: app heartbeat',
          ],
        ],
      );

      expect(scan['outcome'], isNull);
      expect(scan['toolLinesSinceSignal'], 1);
      expect(scan['lastToolLine'], 'Performing hot restart...');
      expect(scan['progressLineObserved'], isTrue);
    });
  });

  group('hot-update acknowledgement timeout diagnosis', () {
    final cli = FlutterScoutCli();

    test('a dead tool is not_alive and safe to relaunch', () {
      final diagnosis = cli.debugHotUpdateAckTimeoutDiagnosis(
        action: 'restart',
        toolAlive: false,
      );

      expect(diagnosis['toolState'], 'not_alive');
      expect(diagnosis['retrySafe'], isTrue);
      expect(diagnosis['message'], contains('exited before acknowledging'));
    });

    test('a progressing tool says not to send another signal', () {
      final diagnosis = cli.debugHotUpdateAckTimeoutDiagnosis(
        action: 'restart',
        toolAlive: true,
        processState: 'S',
        cpuSecondsSinceSignal: 0,
        acknowledgement: const <String, Object?>{
          'toolLinesSinceSignal': 1,
          'lastToolLine': 'Performing hot restart...',
          'progressLineObserved': true,
          'secondsSinceLastToolOutput': 28,
        },
        secondsSinceSignal: 30,
      );

      expect(diagnosis['toolState'], 'in_progress');
      expect(diagnosis['retrySafe'], isFalse);
      expect(diagnosis['lastToolLine'], 'Performing hot restart...');
      expect(diagnosis['secondsSinceSignal'], 30);
      expect(diagnosis['message'], contains('Do not send another restart'));
      expect(
        diagnosis['message'],
        contains('lastHotUpdate.pendingAcknowledgement.status'),
      );
      expect(
        (diagnosis['nextSteps']! as List).last,
        contains('logs --contains "Restarted application"'),
      );
    });

    test('CPU use alone proves progress', () {
      final diagnosis = cli.debugHotUpdateAckTimeoutDiagnosis(
        action: 'reload',
        toolAlive: true,
        processState: 'R',
        cpuSecondsSinceSignal: 4.2,
      );

      expect(diagnosis['toolState'], 'in_progress');
      expect(diagnosis['toolCpuSecondsSinceSignal'], 4.2);
    });

    test('a new runtime after restart counts as progress', () {
      final diagnosis = cli.debugHotUpdateAckTimeoutDiagnosis(
        action: 'restart',
        toolAlive: true,
        processState: 'S',
        cpuSecondsSinceSignal: 0,
        runtimeReplaced: true,
      );

      expect(diagnosis['toolState'], 'in_progress');
      expect(diagnosis['runtimeReplaced'], isTrue);
      expect(diagnosis['message'], contains('most likely completed'));
    });

    test('a silent tool is reported as possibly hung', () {
      final diagnosis = cli.debugHotUpdateAckTimeoutDiagnosis(
        action: 'restart',
        toolAlive: true,
        processState: 'S',
        cpuSecondsSinceSignal: 0.01,
        secondsSinceSignal: 31,
      );

      expect(diagnosis['toolState'], 'silent');
      expect(diagnosis['retrySafe'], isTrue);
      expect(diagnosis['processState'], 'S');
      expect(diagnosis['message'], contains('may be hung'));
      expect(
        (diagnosis['nextSteps']! as List).last,
        contains('stop --clear-session'),
      );
    });

    test('a stopped or zombie tool never counts as progressing', () {
      expect(
        cli.debugHotUpdateAckTimeoutDiagnosis(
          action: 'reload',
          toolAlive: true,
          processState: 'T',
          cpuSecondsSinceSignal: 9,
        )['toolState'],
        'silent',
      );
      expect(
        cli.debugHotUpdateAckTimeoutDiagnosis(
          action: 'reload',
          toolAlive: true,
          processState: 'Z',
        )['toolState'],
        'not_alive',
      );
    });

    test('sums CPU time across the Flutter tool process tree', () {
      const ps = '''
  100     1   0:01.50
  200   100   1:00.25
  300   200 1:00:00
  400     1   9:59.00
''';
      expect(cli.debugProcessTreeCpuSecondsFromPs(ps, 100), 3661.75);
      expect(cli.debugProcessTreeCpuSecondsFromPs(ps, 999), isNull);
    });
  });

  group('hot-update outcome details', () {
    final cli = FlutterScoutCli();

    test('source mismatch names the files that still differ', () {
      final error = cli.debugHotUpdateSourceMismatchError(
        'restart',
        const <String, Object?>{
          'status': 'mismatch',
          'mismatched': <String>['lib/main.dart', 'lib/src/settings.dart'],
        },
      );

      expect(error['code'], 'restart_source_mismatch');
      expect(
        error['message'],
        'The VM is still running different source for 2 changed Dart files: '
        'lib/main.dart, lib/src/settings.dart.',
      );
      expect(error['mismatchedFiles'], [
        'lib/main.dart',
        'lib/src/settings.dart',
      ]);
    });

    test('timing always carries ack and settle fields plus overhead', () {
      final timing = cli.debugHotUpdateTiming(
        ackMs: 8833,
        postAckStableMs: 410,
        totalMs: 9400,
        acknowledgementMessage:
            'Reloaded 1 of 13323 libraries in 7,888ms (compile: 120 ms).',
      );
      expect(timing['ackMs'], 8833);
      expect(timing['postAckStableMs'], 410);
      expect(timing['flutterReportedMs'], 7888);
      expect(timing['scoutOverheadMs'], 1512);

      final failed = cli.debugHotUpdateTiming(
        ackMs: 30000,
        postAckStableMs: null,
        totalMs: 30200,
      );
      expect(failed.containsKey('postAckStableMs'), isTrue);
      expect(failed['postAckStableMs'], isNull);
      expect(failed.containsKey('flutterReportedMs'), isFalse);
    });
  });

  test(
    'bundled helper discovery works outside the repository checkout',
    () async {
      final originalDirectory = Directory.current;
      final unrelatedDirectory = await Directory.systemTemp.createTemp(
        'scout_helper_discovery_',
      );
      addTearDown(() {
        Directory.current = originalDirectory;
        unrelatedDirectory.deleteSync(recursive: true);
      });
      Directory.current = unrelatedDirectory;

      final helper = await FlutterScoutCli().debugDiscoverBundledHelperPath();

      expect(helper, isNotNull);
      expect(File(p.join(helper!, 'pubspec.yaml')).existsSync(), isTrue);
    },
  );

  group('attach run identity recovery', () {
    test('recovers a verified helper from the prior Scout launch', () {
      final recovered = FlutterScoutCli().debugReconcileAttachRunIdentity(
        previousMeta: const <String, Object?>{
          'mode': 'scout_owned_flutter_run',
          'runId': '20260824125921505783-3807',
          'device': 'ipad-sim',
        },
        helperRunId: '20260824125921505783-3807',
        runtimeInstanceId: 'runtime-verified',
        requestedDevice: 'ipad-sim',
      );

      expect(recovered, isNotNull);
      expect(recovered!['runId'], '20260824125921505783-3807');
      expect(recovered['runtimeInstanceId'], 'runtime-verified');
    });

    test('refuses a different helper run before any mutation can dispatch', () {
      final recovered = FlutterScoutCli().debugReconcileAttachRunIdentity(
        previousMeta: const <String, Object?>{
          'mode': 'scout_owned_flutter_run',
          'runId': 'launch-run',
          'device': 'ipad-sim',
        },
        helperRunId: 'unrelated-local-run',
        runtimeInstanceId: 'runtime-other',
        requestedDevice: 'ipad-sim',
      );

      expect(recovered, isNull);
    });

    test('refuses recovery across explicitly different devices', () {
      final recovered = FlutterScoutCli().debugReconcileAttachRunIdentity(
        previousMeta: const <String, Object?>{
          'mode': 'scout_owned_flutter_run',
          'runId': 'launch-run',
          'device': 'ipad-sim-a',
        },
        helperRunId: 'launch-run',
        runtimeInstanceId: 'runtime-verified',
        requestedDevice: 'ipad-sim-b',
      );

      expect(recovered, isNull);
    });

    test('a stopped, relaunched build re-attaches any number of times', () {
      final cli = FlutterScoutCli();
      Map<String, Object?> record = const <String, Object?>{
        'mode': 'scout_owned_flutter_run',
        'runId': 'launch-run',
        'device': 'ipad-sim',
      };
      for (var attach = 0; attach < 3; attach++) {
        final recovered = cli.debugReconcileAttachRunIdentity(
          previousMeta: record,
          helperRunId: 'launch-run',
          runtimeInstanceId: 'runtime-$attach',
        );
        expect(recovered, isNotNull, reason: 'attach #${attach + 1}');
        expect(recovered!['proof'], 'session_record');
        record = cli.debugRecoveredAttachSessionMeta(
          previousMeta: record,
          recovery: recovered,
        );
        expect(record['mode'], 'attach_only');
        expect(record['runId'], 'launch-run');
        expect(record['previousMode'], 'scout_owned_flutter_run');
        expect(record['device'], 'ipad-sim');
        expect(record.containsKey('pid'), isFalse);
      }
    });

    test('an ordinary attach-only record never proves a helper run', () {
      final recovered = FlutterScoutCli().debugReconcileAttachRunIdentity(
        previousMeta: const <String, Object?>{
          'mode': 'attach_only',
          'runId': 'launch-run',
        },
        helperRunId: 'launch-run',
        runtimeInstanceId: 'runtime-verified',
      );

      expect(recovered, isNull);
    });

    test('a cleared session cannot adopt a helper run without proof', () {
      final recovered = FlutterScoutCli().debugReconcileAttachRunIdentity(
        previousMeta: null,
        helperRunId: 'launch-run',
        runtimeInstanceId: 'runtime-verified',
        requestedDevice: null,
      );

      expect(recovered, isNull);
    });

    test('an expected run ID adopts only the exact helper run', () {
      final cli = FlutterScoutCli();
      final adopted = cli.debugReconcileAttachRunIdentity(
        previousMeta: null,
        helperRunId: 'cached-build-run',
        runtimeInstanceId: 'runtime-verified',
        expectedRunId: 'cached-build-run',
      );
      expect(adopted, isNotNull);
      expect(adopted!['proof'], 'expected_run_id');

      // A wrong expectation is refused even when the session record would
      // otherwise have proven the helper run.
      final refused = cli.debugReconcileAttachRunIdentity(
        previousMeta: const <String, Object?>{
          'mode': 'scout_owned_flutter_run',
          'runId': 'cached-build-run',
        },
        helperRunId: 'cached-build-run',
        runtimeInstanceId: 'runtime-verified',
        expectedRunId: 'some-other-run',
      );
      expect(refused, isNull);

      // The adopted record lets later plain attaches reconcile, but it does
      // not claim a Scout launch lineage it never had.
      final record = cli.debugRecoveredAttachSessionMeta(
        previousMeta: null,
        recovery: adopted,
      );
      expect(record.containsKey('previousMode'), isFalse);
      final again = cli.debugReconcileAttachRunIdentity(
        previousMeta: record,
        helperRunId: 'cached-build-run',
        runtimeInstanceId: 'runtime-2',
      );
      expect(again?['proof'], 'session_record');
      expect(
        cli.debugReconcileAttachRunIdentity(
          previousMeta: record,
          helperRunId: 'another-run',
          runtimeInstanceId: 'runtime-3',
        ),
        isNull,
      );
    });
  });

  group('dedupeVmStdoutEcho', () {
    test('collapses the Flutter tool and VM copies of one app line', () {
      final lines = FlutterScoutCli.dedupeVmStdoutEcho([
        '[2026-08-19T04:00:00.000Z] [FLUTTER_STDOUT] flutter: hello',
        '[2026-08-19T12:00:00.000] [VM_STDOUT] flutter: hello',
      ]);

      expect(lines, [
        '[2026-08-19T04:00:00.000Z] [FLUTTER_STDOUT] flutter: hello',
      ]);
    });

    test('keeps the continuation lines of a multi-line message', () {
      // The regression this guards: the header line survived while the wrapped
      // body was dropped, so `logs --contains` could not find an entry that was
      // plainly present in the log file.
      final lines = FlutterScoutCli.dedupeVmStdoutEcho([
        '[2026-08-19T04:00:00.000Z] [FLUTTER_STDOUT] flutter: TAG => {',
        '  body: first line',
        '  body: second line',
        '}',
        '[2026-08-19T12:00:00.000] [VM_STDOUT] flutter: TAG => {',
        '  body: first line',
        '  body: second line',
        '}',
      ]);

      expect(lines.first, contains('TAG => {'));
      expect(lines.where((line) => line.contains('TAG => {')), hasLength(1));
      expect(lines.where((line) => line == '  body: first line'), hasLength(2));
    });

    test('keeps a line the app really logged twice', () {
      final lines = FlutterScoutCli.dedupeVmStdoutEcho([
        '[t] [FLUTTER_STDOUT] flutter: tick',
        '[t] [FLUTTER_STDOUT] flutter: tick',
        '[t] [VM_STDOUT] flutter: tick',
        '[t] [VM_STDOUT] flutter: tick',
      ]);

      expect(lines, hasLength(2));
      expect(lines.every((line) => line.contains('FLUTTER_STDOUT')), isTrue);
    });

    test('leaves untagged and unmatched lines alone', () {
      const input = [
        'Launching lib/main.dart on macOS in debug mode...',
        '[t] [VM_STDOUT] flutter: only from the VM',
      ];

      expect(FlutterScoutCli.dedupeVmStdoutEcho(input), input);
    });
  });

  group('isNonRuntimeDartPath', () {
    test('skips test sources that a running app never loads', () {
      expect(
        FlutterScoutCli.isNonRuntimeDartPath('test/widget_test.dart'),
        isTrue,
      );
      expect(
        FlutterScoutCli.isNonRuntimeDartPath('packages/app/test/a/b_test.dart'),
        isTrue,
      );
      expect(
        FlutterScoutCli.isNonRuntimeDartPath('integration_test/app_test.dart'),
        isTrue,
      );
    });

    test('keeps real app sources in the verification set', () {
      expect(FlutterScoutCli.isNonRuntimeDartPath('lib/main.dart'), isFalse);
      expect(
        FlutterScoutCli.isNonRuntimeDartPath('lib/src/latest_widget.dart'),
        isFalse,
      );
      // "test" only counts as a directory segment, never as a substring.
      expect(
        FlutterScoutCli.isNonRuntimeDartPath('lib/testing_tools.dart'),
        isFalse,
      );
    });
  });

  group('tolerated app errors', () {
    final pattern = FlutterScoutCli.toleratedErrorPattern({
      'FLUTTER_SCOUT_TOLERATED_ERRORS':
          r'MissingPluginException.*(printer|imin)',
    });

    test('moves only matching errors out of the input-blocking lists', () {
      final printer = {
        'type': 'flutter_error',
        'blocking': true,
        'message':
            'MissingPluginException(No implementation found for method '
            'initPrinter on channel imin_printer)',
      };
      final real = {
        'type': 'flutter_error',
        'blocking': true,
        'message': 'Null check operator used on a null value',
      };
      final result = FlutterScoutCli.applyToleratedErrors({
        'ok': true,
        'errorsSinceCursor': [printer, real],
        'activeBlockingSignals': [printer],
      }, pattern);
      expect(result['errorsSinceCursor'], [real]);
      expect(result['activeBlockingSignals'], isEmpty);
      expect(result['toleratedErrors'], [printer]);
      expect(result['toleratedErrorCount'], 1);
    });

    test('changes nothing without an explicit pattern', () {
      final response = {
        'errorsSinceCursor': [
          {'message': 'MissingPluginException(... imin_printer)'},
        ],
      };
      expect(
        FlutterScoutCli.applyToleratedErrors(
          Map<String, dynamic>.from(response),
          FlutterScoutCli.toleratedErrorPattern(const {}),
        ),
        response,
      );
    });

    test('rejects an invalid pattern instead of ignoring it', () {
      expect(
        () => FlutterScoutCli.toleratedErrorPattern({
          'FLUTTER_SCOUT_TOLERATED_ERRORS': '(unclosed',
        }),
        throwsA(isA<ScoutCliException>()),
      );
    });
  });

  group('typed value secrecy', () {
    test('only credential targets make a typed value a secret', () {
      for (final target in [
        'field.password',
        'field.pin',
        'field.otp',
        'API key',
        'field.verification_code',
      ]) {
        expect(typedValueTargetLooksSensitive(target), isTrue, reason: target);
      }
      for (final target in [
        'field.required',
        'field.name',
        'field.search',
        'focused',
        'field.remarks',
        'field.pinned_note',
        null,
      ]) {
        expect(
          typedValueTargetLooksSensitive(target),
          isFalse,
          reason: '$target',
        );
      }
    });
  });

  group('macosLaunchStallHint', () {
    // Shape of `plutil -p` for a container first created by the App Store build.
    const appStoreOwned = '''
{
  "MCMMetadataInfo" => {
    "Owners" => "[{"validationCategory":"app_store","teamIdentifier":"U3B25U6JVG","signingIdentifier":"io.tunai.pro"}]"
  }
}''';

    test('names the App Store-owned container prompt for a live app', () {
      final hint = FlutterScoutCli.macosLaunchStallHint(
        appAlive: true,
        containerMetadata: appStoreOwned,
        containerPath: '/Users/x/Library/Containers/io.tunai.pro',
      );
      expect(hint, contains('App Store/TestFlight build'));
      expect(hint, contains('/Users/x/Library/Containers/io.tunai.pro'));
      expect(hint, contains('cannot'));
    });

    test('falls back to a generic dialog hint when the owner is unknown', () {
      final hint = FlutterScoutCli.macosLaunchStallHint(appAlive: true);
      expect(hint, contains('alive but silent'));
      expect(hint, isNot(contains('App Store')));
    });

    test('keeps the debug-build advice when the app is not running', () {
      final hint = FlutterScoutCli.macosLaunchStallHint(
        appAlive: false,
        containerMetadata: appStoreOwned,
      );
      expect(hint, contains('debug build'));
    });
  });

  group('parseSimctlDevices', () {
    const payload = '''
{
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
      {"udid": "AAAA-OLD", "name": "iPad mini (A17 Pro)", "state": "Shutdown", "isAvailable": true}
    ],
    "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
      {"udid": "BBBB-BOOTED", "name": "iPad mini (A17 Pro)", "state": "Booted", "isAvailable": true},
      {"udid": "CCCC-UNAVAIL", "name": "iPhone 16", "state": "Shutdown", "isAvailable": false}
    ],
    "com.apple.CoreSimulator.SimRuntime.watchOS-11-0": [
      {"udid": "DDDD-WATCH", "name": "Apple Watch", "state": "Shutdown", "isAvailable": true}
    ]
  }
}''';

    test('matches by udid and reports the runtime platform', () {
      final match = FlutterScoutCli.parseSimctlDevices(payload, 'AAAA-OLD');
      expect(match, isNotNull);
      expect(match!['id'], 'AAAA-OLD');
      expect(match['name'], 'iPad mini (A17 Pro)');
      expect(match['platform'], 'ios');
    });

    test('prefers a booted device when a name matches multiple runtimes', () {
      final match = FlutterScoutCli.parseSimctlDevices(
        payload,
        'iPad mini (A17 Pro)',
      );
      expect(match, isNotNull);
      expect(match!['id'], 'BBBB-BOOTED');
    });

    test('derives non-iOS platforms from the runtime key', () {
      final match = FlutterScoutCli.parseSimctlDevices(payload, 'DDDD-WATCH');
      expect(match!['platform'], 'watchos');
    });

    test('skips unavailable devices', () {
      expect(
        FlutterScoutCli.parseSimctlDevices(payload, 'CCCC-UNAVAIL'),
        isNull,
      );
    });

    test('returns null for an unknown target', () {
      expect(FlutterScoutCli.parseSimctlDevices(payload, 'nope'), isNull);
    });

    test('returns null for malformed payloads', () {
      expect(FlutterScoutCli.parseSimctlDevices('not json', 'x'), isNull);
      expect(FlutterScoutCli.parseSimctlDevices('[]', 'x'), isNull);
    });
  });

  group('wellKnownDeviceName', () {
    test('resolves fixed desktop and web ids', () {
      expect(FlutterScoutCli.wellKnownDeviceName('macos'), 'macOS');
      expect(FlutterScoutCli.wellKnownDeviceName('chrome'), 'Chrome');
      expect(FlutterScoutCli.wellKnownDeviceName('windows'), 'Windows');
      expect(FlutterScoutCli.wellKnownDeviceName('web-server'), 'Web Server');
    });

    test('returns null for ids that need real discovery', () {
      expect(FlutterScoutCli.wellKnownDeviceName('macOS'), isNull);
      expect(FlutterScoutCli.wellKnownDeviceName('00008120-001'), isNull);
      expect(FlutterScoutCli.wellKnownDeviceName(''), isNull);
    });
  });

  test('status reports successfully before attach', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run(['status']);

      expect(exitCode, 0);
    });
  });

  test(
    'reachable session records when its Scout owner process exited',
    () async {
      await _withTempCwd(() async {
        final sessionDir = Directory('.flutter_scout')..createSync();
        File(
          p.join(sessionDir.path, 'flutter.pid'),
        ).writeAsStringSync('2147483646');
        File(p.join(sessionDir.path, 'session_meta.json')).writeAsStringSync(
          jsonEncode({
            'mode': 'scout_owned_flutter_run',
            'state': 'ready',
            'pid': 2147483646,
            'name': 'receipt-layout',
          }),
        );

        final cli = FlutterScoutCli();
        expect(
          await cli.debugReconcileReachableSessionOwnership(
            'ws://127.0.0.1:1/test/ws',
          ),
          isTrue,
        );

        final meta =
            jsonDecode(
                  File(
                    p.join(sessionDir.path, 'session_meta.json'),
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        expect(meta['mode'], 'attach_only');
        expect(meta['previousMode'], 'scout_owned_flutter_run');
        expect(meta['ownershipLossReason'], 'owner_process_exited');
        expect(meta.containsKey('pid'), isFalse);
        expect(
          File(p.join(sessionDir.path, 'flutter.pid')).existsSync(),
          isFalse,
        );

        final hotUpdate = await cli.debugHotUpdateCapability(
          'ws://127.0.0.1:1/test/ws',
        );
        expect(hotUpdate['ownershipLost'], isTrue);
        expect((hotUpdate['reload'] as Map)['available'], isFalse);
        expect((hotUpdate['reload'] as Map)['preservesState'], isFalse);
        expect(
          (hotUpdate['reload'] as Map)['method'],
          'unavailable_after_owner_process_exit',
        );

        expect(
          await cli.debugReconcileReachableSessionOwnership(
            'ws://127.0.0.1:1/test/ws',
          ),
          isFalse,
          reason: 'subsequent status checks should keep the recorded diagnosis',
        );

        expect(await cli.run(['reload']), 1);
      });
    },
  );

  test('command journal redacts sensitive arguments', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run([
        'launch',
        '--dart-define',
        'FEATURE_THEME=midnight-blue',
      ]);
      expect(exitCode, 1);
      final events = File('.flutter_scout/events.jsonl');
      expect(events.existsSync(), isTrue);
      final text = events.readAsStringSync();
      expect(text, contains('[REDACTED]'));
      expect(text, isNot(contains('midnight-blue')));
      final event = jsonDecode(text.trim()) as Map<String, dynamic>;
      expect(event['type'], 'command');
      expect(event['durationMs'], isA<int>());
      expect(event['exitCode'], 1);
    });
  });

  test('launch requires a device id', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run(['launch']);

      expect(exitCode, 1);
    });
  });

  test('launch timing never reports a negative build duration', () {
    final timing = FlutterScoutCli().debugLaunchTimingFromLines([
      'Xcode build done.',
      'Running Xcode build...',
    ]);

    expect(timing['buildDurationMs'], isNull);
  });

  test(
    'source identity includes sibling changes in the project repository',
    () async {
      final repository = Directory.systemTemp.createTempSync(
        'flutter_scout_source_identity_',
      );
      addTearDown(() => repository.deleteSync(recursive: true));
      final app = Directory(p.join(repository.path, 'apps', 'example'))
        ..createSync(recursive: true);
      final sharedSource = File(
        p.join(repository.path, 'packages', 'shared', 'lib', 'shared.dart'),
      )..createSync(recursive: true);
      sharedSource.writeAsStringSync('const value = 1;\n');
      File(
        p.join(app.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: example\n');
      await _runGit(repository.path, ['init']);
      await _runGit(repository.path, ['config', 'user.email', 'test@local']);
      await _runGit(repository.path, ['config', 'user.name', 'Scout Test']);
      await _runGit(repository.path, ['add', '.']);
      await _runGit(repository.path, ['commit', '-m', 'initial']);

      sharedSource.writeAsStringSync('const value = 2;\n');
      final identity = await FlutterScoutCli().debugProjectSourceIdentity(
        app.path,
      );

      expect(identity['status'], 'dirty_worktree');
      expect(identity['workingTreeDirty'], isTrue);
      expect(identity['workingTreeEntryCount'], 1);
      expect(identity['workingTreeScope'], 'repository');
      expect(identity['repositoryRootPersisted'], isFalse);
      expect(identity['statusPathsPersisted'], isFalse);
    },
  );

  test('source identity excludes nested Scout session artifacts', () async {
    final repository = Directory.systemTemp.createTempSync(
      'flutter_scout_source_identity_',
    );
    addTearDown(() => repository.deleteSync(recursive: true));
    final app = Directory(p.join(repository.path, 'apps', 'example'))
      ..createSync(recursive: true);
    File(p.join(app.path, 'pubspec.yaml')).writeAsStringSync('name: example\n');
    await _runGit(repository.path, ['init']);
    await _runGit(repository.path, ['config', 'user.email', 'test@local']);
    await _runGit(repository.path, ['config', 'user.name', 'Scout Test']);
    await _runGit(repository.path, ['add', '.']);
    await _runGit(repository.path, ['commit', '-m', 'initial']);
    File(p.join(app.path, '.flutter_scout', 'session_meta.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');

    final identity = await FlutterScoutCli().debugProjectSourceIdentity(
      app.path,
    );

    expect(identity['status'], 'clean_commit');
    expect(identity['workingTreeDirty'], isFalse);
    expect(identity['workingTreeEntryCount'], 0);
  });

  test(
    'launch keeps polling through a bounded post-build worker identity race',
    () {
      final cli = FlutterScoutCli();
      final buildDoneAt = DateTime.utc(2026, 8, 24, 14, 14, 15);

      // iOS Simulator can publish the VM-service URI shortly after Xcode says
      // the build is done, while launchd briefly cannot resolve the worker PID.
      // Scout must keep reading its owned log instead of killing that app.
      expect(
        cli.debugShouldAwaitPostBuildVmService(
          now: buildDoneAt.add(const Duration(seconds: 44)),
          buildDoneAt: buildDoneAt,
        ),
        isTrue,
      );
      expect(
        cli.debugShouldAwaitPostBuildVmService(
          now: buildDoneAt.add(const Duration(seconds: 45)),
          buildDoneAt: buildDoneAt,
        ),
        isFalse,
      );
      expect(
        cli.debugShouldAwaitPostBuildVmService(
          now: buildDoneAt.add(const Duration(seconds: 1)),
          buildDoneAt: null,
        ),
        isFalse,
      );
    },
  );

  test('stop succeeds without a stored pid', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run(['stop']);

      expect(exitCode, 0);
    });
  });

  test('stop skips unrelated stored pid', () async {
    await _withTempCwd(() async {
      Directory('.flutter_scout').createSync();
      final pidFile = File('.flutter_scout/flutter.pid')
        ..writeAsStringSync(pid.toString());

      final exitCode = await FlutterScoutCli().run(['stop']);

      expect(exitCode, 0);
      expect(pidFile.existsSync(), isFalse);
    });
  });

  test('stop clear-session removes session files', () async {
    await _withTempCwd(() async {
      Directory('.flutter_scout').createSync();
      final vmFile = File('.flutter_scout/vm_uri.txt')
        ..writeAsStringSync('ws://127.0.0.1:1/test/ws');
      final deviceFile = File('.flutter_scout/device.txt')
        ..writeAsStringSync('test-device');
      final sessionFile = File('.flutter_scout/session.json')
        ..writeAsStringSync('[]');

      final exitCode = await FlutterScoutCli().run(['stop', '--clear-session']);

      expect(exitCode, 0);
      expect(vmFile.existsSync(), isFalse);
      expect(deviceFile.existsSync(), isFalse);
      expect(sessionFile.existsSync(), isFalse);
    });
  });

  test('doctor succeeds without a running session', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run(['doctor']);

      expect(exitCode, 0);
    });
  });

  test('logs summary succeeds without a log file', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run(['logs', '--summary']);

      expect(exitCode, 0);
    });
  });

  test('logs summary rejects malformed utf8 bytes', () async {
    await _withTempCwd(() async {
      Directory('.flutter_scout').createSync();
      File('.flutter_scout/logs.txt').writeAsBytesSync([
        ...utf8.encode(
          '[2026-07-08T13:00:00.000] [VM_LOG] [ScoutSynthetic] '
          'level=0 seq=1 Build Error: Null check operator used on a null value\n',
        ),
        0xff,
        0xfe,
        ...utf8.encode('\n'),
      ]);

      final exitCode = await FlutterScoutCli().run(['logs', '--summary']);

      expect(exitCode, 1);
      expect(
        () => FlutterScoutCli().debugReadScoutLog(),
        throwsA(
          isA<ScoutCliException>().having(
            (error) => error.code,
            'code',
            'runtime_log_corrupt',
          ),
        ),
      );
    });
  });

  test(
    'logs reports attach-only sessions without using stale log files',
    () async {
      await _withTempCwd(() async {
        Directory('.flutter_scout').createSync();
        File(
          '.flutter_scout/session_meta.json',
        ).writeAsStringSync('{"mode":"attach_only"}');
        File('.flutter_scout/logs.txt').writeAsStringSync('stale launch log');

        final exitCode = await FlutterScoutCli().run(['logs', '--summary']);

        expect(exitCode, 0);
      });
    },
  );

  test('logs preserves scout-owned session classification', () async {
    await _withTempCwd(() async {
      Directory('.flutter_scout').createSync();
      File('.flutter_scout/session_meta.json').writeAsStringSync(
        '{"mode":"scout_owned_flutter_run","logFile":".flutter_scout/logs.txt"}',
      );

      final exitCode = await FlutterScoutCli().run(['logs', '--summary']);

      expect(exitCode, 0);
    });
  });

  test('evidence succeeds without an attached session', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run(['evidence']);

      expect(exitCode, 0);
      expect(
        Directory('.flutter_scout/evidence')
            .listSync(recursive: true)
            .whereType<File>()
            .any((file) => file.path.endsWith('summary.json')),
        isTrue,
      );
    });
  });

  test('evidence audit mode writes transcript and markdown scaffold', () async {
    await _withTempCwd(() async {
      final sessionDir = Directory('.flutter_scout')..createSync();
      File(p.join(sessionDir.path, 'session.json')).writeAsStringSync(
        jsonEncode([
          {'cmd': 'tap', 'target': 'btn.classroom'},
          {'cmd': 'tap-text', 'text': 'Add Classroom'},
        ]),
      );

      final exitCode = await FlutterScoutCli().run(['evidence', '--audit']);

      expect(exitCode, 0);
      final files = Directory(
        '.flutter_scout/evidence',
      ).listSync(recursive: true).whereType<File>().toList();
      final audit = files.singleWhere((file) => file.path.endsWith('audit.md'));
      final transcript = files.singleWhere(
        (file) => file.path.endsWith('transcript.txt'),
      );
      expect(audit.readAsStringSync(), contains('# Flutter Scout UI/UX Audit'));
      expect(transcript.readAsStringSync(), contains('tap btn.classroom'));
      expect(
        transcript.readAsStringSync(),
        contains('tap-text "Add Classroom"'),
      );
    });
  });

  test('annotation lifecycle commands require exactly one id', () async {
    await _withTempCwd(() async {
      final missingId = await FlutterScoutCli().run(['annotations', 'resolve']);
      final extraId = await FlutterScoutCli().run([
        'annotations',
        'dismiss',
        'ann_001',
        'ann_002',
      ]);

      expect(missingId, 1);
      expect(extraId, 1);
    });
  });

  test('annotation clear accepts only one filter', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run([
        'annotations',
        'clear',
        '--resolved',
        '--dismissed',
      ]);

      expect(exitCode, 1);
    });
  });

  test('annotation read commands reject extra arguments', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run([
        'annotations',
        'list',
        'extra',
      ]);

      expect(exitCode, 1);
    });
  });

  test('annotation fixed requires exactly one id', () async {
    await _withTempCwd(() async {
      final missingId = await FlutterScoutCli().run(['annotations', 'fixed']);
      final extraId = await FlutterScoutCli().run([
        'annotations',
        'fixed',
        'ann_001',
        'ann_002',
      ]);

      expect(missingId, 1);
      expect(extraId, 1);
    });
  });

  test('annotation wait rejects positional arguments', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run([
        'annotations',
        'wait',
        'extra',
      ]);

      expect(exitCode, 1);
    });
  });

  test('annotation wait without a session fails cleanly', () async {
    await _withTempCwd(() async {
      // No vm_uri recorded -> not_attached -> exit 1 without entering the
      // poll loop or hanging.
      final exitCode = await FlutterScoutCli().run([
        'annotations',
        'wait',
        '--timeout',
        '1',
        '--poll',
        '200',
      ]);

      expect(exitCode, 1);
    });
  });

  test('help exits successfully', () async {
    final exitCode = await FlutterScoutCli().run(['--help']);

    expect(exitCode, 0);
  });

  test('command-scoped help does not dispatch the command', () async {
    await _withTempCwd(() async {
      final exitCode = await FlutterScoutCli().run(['reload', '--help']);

      expect(exitCode, 0);
      expect(File('.flutter_scout/events.jsonl').existsSync(), isFalse);
    });
  });

  test('command-scoped help does not require a named session', () async {
    final exitCode = await FlutterScoutCli().run([
      '--app',
      'missing-session',
      'reload',
      '-h',
    ]);

    expect(exitCode, 0);
  });

  test(
    'attach fails fast against an unresponsive vm service',
    () async {
      // A socket that completes the WebSocket handshake but never answers a
      // VM-service RPC reproduces the dead-DDS state that used to make
      // launch/ensure/attach hang indefinitely at 0% CPU. Attach must give up
      // quickly instead of blocking forever.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <WebSocket>[];
      server.listen((request) async {
        if (WebSocketTransformer.isUpgradeRequest(request)) {
          sockets.add(await WebSocketTransformer.upgrade(request));
          // Intentionally never respond to any RPC.
        } else {
          request.response.statusCode = HttpStatus.badRequest;
          await request.response.close();
        }
      });
      addTearDown(() async {
        for (final socket in sockets) {
          await socket.close();
        }
        await server.close(force: true);
      });

      await _withTempCwd(() async {
        final uri = 'ws://127.0.0.1:${server.port}/zombie/ws';
        final stopwatch = Stopwatch()..start();
        final exitCode = await FlutterScoutCli().run([
          'attach',
          '--debug-url',
          uri,
        ]);
        stopwatch.stop();

        expect(exitCode, 1);
        expect(
          stopwatch.elapsed,
          lessThan(const Duration(seconds: 30)),
          reason: 'attach should fail fast, not hang, on a dead vm service',
        );
      });
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  group('session registry', () {
    test('named sessions use isolated runtime directories', () {
      final first = FlutterScoutCli.debugNamedSessionDirectory(
        '/workspace',
        'feature A',
      );
      final second = FlutterScoutCli.debugNamedSessionDirectory(
        '/workspace',
        'feature B',
      );

      expect(first, '/workspace/.flutter_scout/sessions/feature-a');
      expect(second, '/workspace/.flutter_scout/sessions/feature-b');
      expect(first, isNot(second));
    });

    test(
      'named sessions bind to the Flutter project instead of command cwd',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'scout_canonical_session_',
        );
        addTearDown(() async {
          if (root.existsSync()) await root.delete(recursive: true);
        });
        File(p.join(root.path, '.git')).writeAsStringSync('gitdir: test');
        final app = Directory(p.join(root.path, 'apps', 'tunaipro'))
          ..createSync(recursive: true);
        final previous = Directory.current;
        addTearDown(() => Directory.current = previous);

        Directory.current = root;
        final fromWorkspace =
            FlutterScoutCli.debugCanonicalNamedSessionDirectory(
              p.join('apps', 'tunaipro'),
              'whatsapp-local-test',
            );
        Directory.current = app;
        final fromApp = FlutterScoutCli.debugCanonicalNamedSessionDirectory(
          '.',
          'whatsapp-local-test',
        );

        expect(fromWorkspace, fromApp);
        expect(
          fromApp,
          p.join(
            app.resolveSymbolicLinksSync(),
            '.flutter_scout',
            'sessions',
            'whatsapp-local-test',
          ),
        );
      },
    );

    test(
      'duplicate same-label roots fail explicitly without replacing registry',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'scout_duplicate_session_',
        );
        addTearDown(() async {
          if (root.existsSync()) await root.delete(recursive: true);
        });
        File(p.join(root.path, '.git')).writeAsStringSync('gitdir: test');
        final app = Directory(p.join(root.path, 'apps', 'tunaipro'))
          ..createSync(recursive: true);
        final workspaceSession = Directory(
          p.join(
            root.path,
            '.flutter_scout',
            'sessions',
            'whatsapp-local-test',
          ),
        )..createSync(recursive: true);
        final appSession = Directory(
          p.join(app.path, '.flutter_scout', 'sessions', 'whatsapp-local-test'),
        )..createSync(recursive: true);
        File(
          p.join(workspaceSession.path, 'session_meta.json'),
        ).writeAsStringSync(
          jsonEncode({
            'name': 'whatsapp-local-test',
            'project': app.path,
            'runId': 'workspace-run',
            'state': 'ready',
          }),
        );
        File(p.join(appSession.path, 'session_meta.json')).writeAsStringSync(
          jsonEncode({
            'name': 'whatsapp-local-test',
            'project': app.path,
            'runId': 'app-run',
            'state': 'ready',
          }),
        );
        FlutterScoutCli.debugRegistryPathOverride = p.join(
          root.path,
          'registry.json',
        );
        addTearDown(() => FlutterScoutCli.debugRegistryPathOverride = null);
        File(FlutterScoutCli.debugRegistryPathOverride!).writeAsStringSync(
          jsonEncode({'whatsapp-local-test': workspaceSession.path}),
        );

        final cli = FlutterScoutCli();
        ScoutCliException? ambiguity;
        try {
          cli.debugResolveRegisteredSessionDirectory(
            'whatsapp-local-test',
            workspaceSession.path,
          );
        } on ScoutCliException catch (error) {
          ambiguity = error;
        }
        expect(ambiguity, isNotNull);
        expect(ambiguity!.code, 'session_selection_required');
        expect(ambiguity.details['reason'], 'duplicate_named_session_roots');
        final candidates = (ambiguity.details['candidates']! as List)
            .cast<Map<String, Object?>>();
        final resolvedWorkspaceSession = workspaceSession
            .resolveSymbolicLinksSync();
        final resolvedAppSession = appSession.resolveSymbolicLinksSync();
        expect(
          candidates.map((candidate) => candidate['sessionDirectory']),
          containsAll([resolvedWorkspaceSession, resolvedAppSession]),
        );
        expect(
          candidates.map((candidate) => candidate['runId']),
          containsAll(['workspace-run', 'app-run']),
        );

        expect(
          () => cli.debugRegisterScoutSession(
            'whatsapp-local-test',
            appSession.path,
            project: app.path,
          ),
          throwsA(
            isA<ScoutCliException>().having(
              (error) => error.code,
              'code',
              'session_selection_required',
            ),
          ),
        );
        final registry =
            jsonDecode(
                  File(
                    FlutterScoutCli.debugRegistryPathOverride!,
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        expect(registry['whatsapp-local-test'], workspaceSession.path);
        expect(await cli.run(['--app', 'whatsapp-local-test', 'status']), 1);
      },
    );

    test(
      'empty legacy directories do not masquerade as active sessions',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'scout_empty_session_root_',
        );
        addTearDown(() async {
          if (root.existsSync()) await root.delete(recursive: true);
        });
        File(p.join(root.path, '.git')).writeAsStringSync('gitdir: test');
        final app = Directory(p.join(root.path, 'apps', 'tunaipro'))
          ..createSync(recursive: true);
        final workspaceSession = Directory(
          p.join(root.path, '.flutter_scout', 'sessions', 'same-label'),
        )..createSync(recursive: true);
        Directory(
          p.join(app.path, '.flutter_scout', 'sessions', 'same-label'),
        ).createSync(recursive: true);
        File(
          p.join(workspaceSession.path, 'session_meta.json'),
        ).writeAsStringSync(
          jsonEncode({
            'name': 'same-label',
            'project': app.path,
            'runId': 'only-real-run',
            'state': 'ready',
          }),
        );

        expect(
          FlutterScoutCli()
              .debugResolveRegisteredSessionDirectory(
                'same-label',
                workspaceSession.path,
              )
              .toString(),
          workspaceSession.resolveSymbolicLinksSync(),
        );
      },
    );

    test('--app resolves a registered session directory', () async {
      final temp = await Directory.systemTemp.createTemp('scout_registry_');
      addTearDown(() => temp.delete(recursive: true));
      FlutterScoutCli.debugRegistryPathOverride = p.join(
        temp.path,
        'registry.json',
      );
      addTearDown(() => FlutterScoutCli.debugRegistryPathOverride = null);

      final sessionDir = Directory(p.join(temp.path, 'proj'))
        ..createSync(recursive: true);
      File(
        FlutterScoutCli.debugRegistryPathOverride!,
      ).writeAsStringSync(jsonEncode({'my-app': sessionDir.path}));

      final previous = Directory.current;
      addTearDown(() => Directory.current = previous);
      // Status targets that session without changing the caller's cwd.
      final cli = FlutterScoutCli();
      expect(await cli.run(['--app', 'my-app', 'status']), 0);
      expect(
        Directory.current.resolveSymbolicLinksSync(),
        previous.resolveSymbolicLinksSync(),
      );

      // Unknown name fails with the registered names listed.
      expect(await cli.run(['--app', 'nope', 'status']), 1);
    });

    test('commands reuse the sole named session from its project', () async {
      await _withTempCwd(() async {
        final named = Directory(
          p.join('.flutter_scout', 'sessions', 'feature-a'),
        )..createSync(recursive: true);
        File(p.join(named.path, 'session_meta.json')).writeAsStringSync(
          jsonEncode({
            'mode': 'attach_only',
            'state': 'ready',
            'name': 'feature-a',
          }),
        );

        expect(await FlutterScoutCli().run(['status']), 0);
        expect(File(p.join(named.path, 'events.jsonl')).existsSync(), isTrue);
        expect(
          File(p.join('.flutter_scout', 'events.jsonl')).existsSync(),
          isFalse,
        );
      });
    });

    test('commands refuse to guess between named sessions', () async {
      await _withTempCwd(() async {
        for (final name in const ['feature-a', 'feature-b']) {
          final named = Directory(p.join('.flutter_scout', 'sessions', name))
            ..createSync(recursive: true);
          File(p.join(named.path, 'session_meta.json')).writeAsStringSync(
            jsonEncode({'mode': 'attach_only', 'state': 'ready', 'name': name}),
          );
        }

        expect(await FlutterScoutCli().run(['status']), 1);
      });
    });

    test('apps hides missing sessions and can prune them', () async {
      final temp = await Directory.systemTemp.createTemp('scout_apps_');
      addTearDown(() => temp.delete(recursive: true));
      FlutterScoutCli.debugRegistryPathOverride = p.join(
        temp.path,
        'registry.json',
      );
      addTearDown(() => FlutterScoutCli.debugRegistryPathOverride = null);
      final live = Directory(p.join(temp.path, 'live'))..createSync();
      File(FlutterScoutCli.debugRegistryPathOverride!).writeAsStringSync(
        jsonEncode({
          'live': live.path,
          'missing': p.join(temp.path, 'missing'),
        }),
      );

      expect(await FlutterScoutCli().run(['apps']), 0);
      expect(await FlutterScoutCli().run(['apps', '--prune']), 0);
      final registry =
          jsonDecode(
                File(
                  FlutterScoutCli.debugRegistryPathOverride!,
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      expect(registry.keys, ['live']);
    });

    test(
      'stop --clear-session prunes registry entries for the session',
      () async {
        final temp = await Directory.systemTemp.createTemp('scout_prune_');
        addTearDown(() => temp.delete(recursive: true));
        FlutterScoutCli.debugRegistryPathOverride = p.join(
          temp.path,
          'registry.json',
        );
        addTearDown(() => FlutterScoutCli.debugRegistryPathOverride = null);
        final sessionDir = Directory(p.join(temp.path, 'proj'))
          ..createSync(recursive: true);
        final otherDir = Directory(p.join(temp.path, 'other'))
          ..createSync(recursive: true);
        File(FlutterScoutCli.debugRegistryPathOverride!).writeAsStringSync(
          jsonEncode({'gone': sessionDir.path, 'kept': otherDir.path}),
        );

        final previous = Directory.current;
        addTearDown(() => Directory.current = previous);
        Directory.current = sessionDir;
        expect(await FlutterScoutCli().run(['stop', '--clear-session']), 0);
        final registry =
            jsonDecode(
                  File(
                    FlutterScoutCli.debugRegistryPathOverride!,
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        expect(registry.containsKey('gone'), isFalse);
        expect(registry['kept'], otherDir.path);
      },
    );
  });

  group('helper protocol diagnostics', () {
    test('modern helper version passes clean, even for brief payloads', () {
      final cli = FlutterScoutCli();
      final result = cli.debugProtocolDiagnostics('ext.flutter_scout.inspect', {
        'ok': true,
        'helperProtocolVersion': FlutterScoutCli.expectedHelperProtocolVersion,
        'screen': 'HomeScreen',
        // Brief payload intentionally has no textTargets: must NOT be treated
        // as an old helper.
      });
      expect(result.containsKey('helperProtocol'), isFalse);
      expect(result.containsKey('warnings'), isFalse);
    });

    test('older helper version warns once per session', () async {
      await _withTempCwd(() async {
        final cli = FlutterScoutCli();
        final result = cli.debugProtocolDiagnostics(
          'ext.flutter_scout.inspect',
          {'ok': true, 'helperProtocolVersion': 1, 'screen': 'HomeScreen'},
        );
        final protocol = result['helperProtocol'] as Map<String, dynamic>;
        expect(protocol['status'], 'older_than_cli');
        expect(protocol['helperProtocolVersion'], 1);
        expect(result['warnings'], isNotEmpty);
        expect(
          result['protocolMismatch'],
          '1<${FlutterScoutCli.expectedHelperProtocolVersion}',
        );

        final repeated = cli.debugProtocolDiagnostics(
          'ext.flutter_scout.inspect',
          {'ok': true, 'helperProtocolVersion': 1, 'screen': 'HomeScreen'},
        );
        expect(
          repeated['protocolMismatch'],
          '1<${FlutterScoutCli.expectedHelperProtocolVersion}',
        );
        expect(repeated.containsKey('helperProtocol'), isFalse);
        expect(repeated.containsKey('warnings'), isFalse);
      });
    });

    test('version-less helper falls back to field heuristics', () async {
      await _withTempCwd(() async {
        final cli = FlutterScoutCli();
        final result = cli.debugProtocolDiagnostics(
          'ext.flutter_scout.inspect',
          {'ok': true, 'screen': 'HomeScreen'},
        );
        final protocol = result['helperProtocol'] as Map<String, dynamic>;
        expect(protocol['status'], 'stale_or_old_helper');
      });
    });
  });

  test('compact action output omits heavy inspect sections', () {
    final cli = FlutterScoutCli();
    final result = cli.debugCompactActionResult({
      'ok': true,
      'action': 'tap btn.payment',
      'result': 'activated',
      'after': {
        'screen': 'Payment',
        'routeGuess': 'HomeScreen',
        'viewSignature': 'Payment | Cash | Confirm',
        'visibleTextHash': '12345678',
        'idle': true,
        'visibleText': List<String>.generate(20, (index) => 'text $index'),
        'hitTestableText': ['Payment', 'Confirm Payment'],
        'offscreenText': ['hidden'],
        'fieldValues': {'field.note': ''},
        'fieldsById': {
          'field.note': {'label': 'Note'},
        },
        'visualTree': {'children': List<int>.generate(100, (index) => index)},
        'controlGroups': [
          {'kind': 'keypad'},
        ],
        'suggestedActions': [
          {'intent': 'enterValue'},
        ],
        'structuredRows': [
          {
            'id': 'row.payment',
            'label': 'Payment',
            'text': List<String>.generate(20, (index) => 'row $index'),
            'actions': List<int>.generate(20, (index) => index),
          },
        ],
      },
    });

    expect(result['screen'], 'Payment');
    expect(result['sameSnapshot'], isTrue);
    expect(result.containsKey('afterSummary'), isFalse);
    expect(result.containsKey('visualTree'), isFalse);
    expect(result.containsKey('controlGroups'), isFalse);
    expect(result.containsKey('fieldsById'), isFalse);
    expect(result.containsKey('structuredRows'), isFalse);
    expect(result.containsKey('visibleText'), isFalse);
  });

  test(
    'brief inspect preserves state identity and compresses text overlap',
    () {
      final result = FlutterScoutCli().debugCompactBriefInspect({
        'ok': true,
        'helperProtocolVersion': FlutterScoutCli.expectedHelperProtocolVersion,
        'runtimeInstanceId': 'runtime-a',
        'stateGeneration': 12,
        'stateDigest': List<String>.filled(64, 'a').join(),
        'snapshotId': 'g12:${List<String>.filled(64, 'a').join()}',
        'errorCursor': 4,
        'errorsSinceCursor': <Object?>[],
        'routeGuess': null,
        'visibleText': ['Search', 'Save', 'Cancel'],
        'hitTestableText': ['Save', 'Cancel'],
        'offscreenText': <String>[],
        'fieldValues': <String, Object?>{},
      });

      expect(result.containsKey('helperProtocolVersion'), isFalse);
      expect(result['runtimeInstanceId'], 'runtime-a');
      expect(result['stateGeneration'], 12);
      expect(result, contains('stateDigest'));
      expect(result, contains('snapshotId'));
      expect(result['errorCursor'], 4);
      expect(result['errorsSinceCursor'], isEmpty);
      final payload = result['result']! as Map;
      expect(payload.containsKey('routeGuess'), isFalse);
      expect(payload.containsKey('hitTestableText'), isFalse);
      expect(payload['nonHitTestableText'], ['Search']);
      expect(payload.containsKey('offscreenText'), isFalse);
      expect(payload.containsKey('fieldValues'), isFalse);
    },
  );

  test('brief inspect bounds legacy nested observation payloads', () {
    final limitations = List<Map<String, Object?>>.generate(
      80,
      (index) => <String, Object?>{
        'kind': 'custom_paint_pixels_unobserved',
        'geometry': <String, Object?>{
          'logicalBounds': <num>[0, index, 400, 100],
          'diagnostic': List<String>.filled(1000, 'x').join(),
        },
      },
    );
    final result = FlutterScoutCli().debugCompactBriefInspect(<String, dynamic>{
      'ok': true,
      'runtimeInstanceId': 'runtime-a',
      'stateGeneration': 12,
      'stateDigest': List<String>.filled(64, 'a').join(),
      'snapshotId': 'g12:${List<String>.filled(64, 'a').join()}',
      'errorsSinceCursor': const <Object?>[],
      'result': <String, Object?>{
        'screen': 'LargeScreen',
        'visibleText': const <String>['Save'],
        'perception': <String, Object?>{
          'visualStatus': 'known_perception_gaps',
          'limitationCount': limitations.length,
          'limitations': limitations,
        },
        'scrollables': List<Map<String, Object?>>.generate(
          10,
          (index) => <String, Object?>{
            'id': 'scroll.$index',
            'axis': 'vertical',
            'logicalBounds': <num>[0, 0, 100, 400],
            'provenance': List<String>.filled(1000, 'y').join(),
          },
        ),
      },
    });

    expect(result['runtimeInstanceId'], 'runtime-a');
    expect(result['snapshotId'], startsWith('g12:'));
    final payload = result['result']! as Map;
    final perception = payload['perception']! as Map;
    expect(perception['limitationCount'], 80);
    expect(perception['limitationKinds'], <String>[
      'custom_paint_pixels_unobserved',
    ]);
    expect(perception.containsKey('limitations'), isFalse);
    expect((payload['scrollables']! as List), hasLength(8));
    expect((payload['omitted']! as Map)['scrollables'], 2);
    expect(jsonEncode(result).length, lessThan(8000));
  });

  test('where projection bounds geometry and preserves orientation facts', () {
    final result = FlutterScoutCli().debugCompactWhere(<String, dynamic>{
      'ok': true,
      'runtimeInstanceId': 'runtime-a',
      'stateGeneration': 12,
      'stateDigest': List<String>.filled(64, 'a').join(),
      'snapshotId': 'g12:${List<String>.filled(64, 'a').join()}',
      'result': <String, Object?>{
        'orientation': 'where',
        'screen': 'LargeScreen',
        'scope': const <String, Object?>{'runId': 'run-a'},
        'scrollRegions': List<Map<String, Object?>>.generate(
          30,
          (index) => <String, Object?>{
            'id': 'scroll.$index',
            'scopedId': 'scroll.$index',
            'axis': 'vertical',
            'logicalBounds': <num>[0, 0, 100, 400],
            'pixels': index.toDouble(),
            'atStart': index == 0,
            'atEnd': false,
            'identity': <String, Object?>{
              'diagnostic': List<String>.filled(1000, 'x').join(),
            },
          },
        ),
      },
    });

    final payload = result['result']! as Map;
    expect(payload['orientation'], 'where');
    expect(payload['screen'], 'LargeScreen');
    expect(payload['scope'], containsPair('runId', 'run-a'));
    final regions = payload['scrollRegions']! as List;
    expect(regions, hasLength(20));
    expect((regions.first as Map).containsKey('identity'), isFalse);
    expect(
      payload['scrollRegionsOmitted'],
      containsPair('recoverWith', 'where --verbose'),
    );
    expect(jsonEncode(result).length, lessThan(12000));
  });

  test(
    'post-action capture is materialized without duplicated base64 output',
    () async {
      final temp = await Directory.systemTemp.createTemp('scout_capture_');
      addTearDown(() => temp.delete(recursive: true));
      final output = p.join(temp.path, 'capture.png');
      final bytes = List<int>.generate(96 * 1024, (index) => index % 251);
      final encoded = base64Encode(bytes);
      final result = FlutterScoutCli().debugMaterializeActionCapture({
        'ok': true,
        'capture': {'ok': true, 'bytes': encoded, 'backend': 'in_app_capture'},
        'result': {
          'action': 'tap',
          'capture': {
            'ok': true,
            'bytes': encoded,
            'backend': 'in_app_capture',
          },
        },
      }, output);

      expect(File(output).readAsBytesSync(), bytes);
      expect(
        result['capture'],
        allOf(
          isNot(contains('bytes')),
          containsPair('path', File(output).absolute.path),
        ),
      );
      final nestedResult = result['result']! as Map;
      expect(
        nestedResult['capture'],
        allOf(
          isNot(contains('bytes')),
          containsPair('path', File(output).absolute.path),
        ),
      );
      expect(jsonEncode(result), isNot(contains(encoded)));
    },
  );

  test('assert-no-errors converts fresh blocking signals into failure', () {
    final result = FlutterScoutCli().debugAssertActionHasNoErrors({
      'ok': true,
      'errorsSinceCursor': [
        {
          'cursor': 8,
          'blocking': true,
          'stale': false,
          'message': 'fresh framework error',
        },
      ],
      'recentLogSignals': [
        {'blocking': true, 'stale': false, 'message': 'build failed'},
      ],
    });

    expect(result['ok'], isFalse);
    expect(result['error'], containsPair('code', 'blocking_errors_observed'));
    expect(result['blockingErrors'], hasLength(1));
  });

  test(
    'temporary helper setup leaves tracked inputs unchanged',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'scout_temporary_helper_',
      );
      addTearDown(() => temp.delete(recursive: true));
      final pubspec = File(p.join(temp.path, 'pubspec.yaml'))
        ..writeAsStringSync('''
name: temporary_scout_app
environment:
  sdk: ^3.12.0
dependencies:
  flutter:
    sdk: flutter
''');
      final mainFile = File(p.join(temp.path, 'lib', 'main.dart'));
      mainFile.parent.createSync(recursive: true);
      mainFile.writeAsStringSync('''
import 'package:flutter/widgets.dart';
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox());
}
''');
      final originalPubspec = pubspec.readAsBytesSync();
      final helperPath = p.normalize(
        p.join(Directory.current.path, '..', 'flutter_scout_helper'),
      );
      FlutterScoutCli.debugTemporaryHelperPubGetOverride = (project) async {
        final hasHelper = File(
          p.join(project, 'pubspec.yaml'),
        ).readAsStringSync().contains('flutter_scout_helper:');
        final packageConfig = File(
          p.join(project, '.dart_tool', 'package_config.json'),
        );
        packageConfig.parent.createSync(recursive: true);
        packageConfig.writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': hasHelper
                ? [
                    {'name': 'flutter_scout_helper'},
                  ]
                : const <Object?>[],
          }),
          flush: true,
        );
        File(p.join(project, 'pubspec.lock')).writeAsStringSync(
          hasHelper ? 'helper transaction lock\n' : 'cleanup lock\n',
          flush: true,
        );
        return ProcessResult(1, 0, '', '');
      };
      addTearDown(() {
        FlutterScoutCli.debugTemporaryHelperPubGetOverride = null;
      });

      final cli = FlutterScoutCli();
      final setup = await cli.debugPrepareTemporaryHelper(
        project: temp.path,
        helperPath: helperPath,
      );

      expect(pubspec.readAsBytesSync(), originalPubspec);
      expect(File(p.join(temp.path, 'pubspec.lock')).existsSync(), isFalse);
      expect(File(setup['targetPath']!.toString()).existsSync(), isTrue);
      expect(
        File(
          p.join(temp.path, '.dart_tool', 'package_config.json'),
        ).readAsStringSync(),
        contains('flutter_scout_helper'),
      );

      final cleanup = await cli.debugCleanupTemporaryHelper(setup);
      expect(cleanup['targetRemoved'], isTrue);
      expect(cleanup['packageConfigRestored'], isTrue);
      expect(File(p.join(temp.path, 'pubspec.lock')).existsSync(), isFalse);
      expect(
        File(
          p.join(temp.path, '.dart_tool', 'package_config.json'),
        ).readAsStringSync(),
        isNot(contains('flutter_scout_helper')),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('compact held-drag output keeps position and path progress', () {
    final cli = FlutterScoutCli();
    final result = cli.debugCompactActionResult({
      'ok': true,
      'action': 'drag-move',
      'active': true,
      'position': [120, 420],
      'pathLength': 3,
      'snapshot': {
        'screen': 'GestureLabScreen',
        'visibleText': ['Drag lab'],
      },
    });

    expect(result['active'], isTrue);
    expect(result['position'], [120, 420]);
    expect(result['pathLength'], 3);
  });

  test('compact wait output reports actual wait without full snapshot', () {
    final cli = FlutterScoutCli();
    final result = cli.debugCompactActionResult({
      'ok': true,
      'stable': true,
      'waitedMs': 96,
      'snapshot': {
        'screen': 'HomeScreen',
        'visualTree': List<int>.generate(100, (index) => index),
      },
    });

    expect(result['stable'], isTrue);
    expect(result['waitedMs'], 96);
    expect(result.containsKey('snapshot'), isFalse);
  });

  test('Scout-owned tool URI wins over another app marker in mixed logs', () {
    final cli = FlutterScoutCli();
    final uri = cli.debugPreferredVmUriFromLogText('''
A Dart VM Service is available at: http://127.0.0.1:51000/owned=/
[2026-07-21T14:00:00] [VM_LOG] [FLUTTER_SCOUT_VM_URI] http://127.0.0.1:52000/other=/
''');

    expect(uri, 'http://127.0.0.1:51000/owned=/');
  });

  test('compact action output compacts failed expectation payloads', () {
    final cli = FlutterScoutCli();
    final result = cli.debugCompactActionResult({
      'ok': false,
      'error': {'code': 'expectation_not_met', 'message': 'Timed out'},
      'action': 'tap btn.save',
      'result': 'activated_no_observed_change',
      'target': {
        'id': 'btn.save',
        'label': 'Save',
        'kind': 'btn',
        'rect': [1, 2, 300, 80],
        'heuristicScore': 0.95,
        'scoreKind': 'uncalibrated_heuristic',
      },
      'expectation': {
        'met': false,
        'conditions': {'text': 'Saved'},
      },
      'before': {
        'screen': 'EditScreen',
        'viewSignature': 'Edit | Save',
        'visibleTextHash': 'before-hash',
        'visibleText': List<String>.generate(25, (index) => 'before $index'),
        'textTargets': List<int>.generate(100, (index) => index),
      },
      'after': {
        'screen': 'EditScreen',
        'viewSignature': 'Edit | Save',
        'visibleTextHash': 'after-hash',
        'visibleText': List<String>.generate(25, (index) => 'after $index'),
        'visualTree': {'children': List<int>.generate(100, (index) => index)},
      },
      'recentErrors': [
        {'message': 'old'},
        {'message': 'middle'},
        {'message': 'newer'},
        {'message': 'newest'},
      ],
    });

    expect(result['ok'], isFalse);
    expect(result.containsKey('before'), isFalse);
    expect(result.containsKey('after'), isFalse);
    final target = result['target'] as Map<String, Object?>;
    expect(target, {'id': 'btn.save', 'label': 'Save', 'kind': 'btn'});
    final before = result['beforeSummary'] as Map<String, Object?>;
    final after = result['afterSummary'] as Map<String, Object?>;
    expect(before.containsKey('textTargets'), isFalse);
    expect(after.containsKey('visualTree'), isFalse);
    expect(before.containsKey('visibleText'), isFalse);
    expect((result['recentErrors'] as List).length, 3);
  });

  test('compact same-state async action preserves activity facts', () {
    final result = FlutterScoutCli().debugCompactActionResult({
      'ok': true,
      'action': 'tap btn.retry',
      'result': 'completed_same_state',
      'activityObserved': true,
      'transientViewSignatures': ['Error | Loading'],
      'after': {'screen': 'ErrorScreen', 'snapshotId': 'same'},
      'delta': <String, Object?>{},
      'recentLogErrors': ['legacy duplicate'],
    });

    expect(result['activityObserved'], isTrue);
    expect(result['result'], 'completed_same_state');
    expect(result['sameSnapshot'], isTrue);
    expect(result['transientViewSignatures'], ['Error | Loading']);
    expect(result.containsKey('recentLogErrors'), isFalse);
  });

  test('log redaction covers headers, JSON, and bearer credentials', () {
    final cli = FlutterScoutCli();
    final redacted = cli.debugRedactLogText(
      '{"token":"secret","mobileID":"abc"} '
      'Authorization: Bearer xyz.123 session=raw\n\u0085',
    );

    expect(redacted, isNot(contains('secret')));
    expect(redacted, isNot(contains('abc')));
    expect(redacted, isNot(contains('xyz.123')));
    expect(redacted, isNot(contains('session=raw')));
    expect(redacted, contains('<redacted>'));
    expect(redacted, isNot(contains('\n')));
    expect(redacted, isNot(contains('\u0085')));
    expect(redacted, contains(r'\n'));
    expect(redacted, contains(r'\u0085'));
  });

  test('untimestamped historical log signals are stale by default', () {
    final signals = FlutterScoutCli().debugRecentLogSignalsFromLines([
      'Build Error: old failure without a timestamp',
    ]);

    expect(signals, hasLength(1));
    expect(signals.single['cursor'], greaterThan(0));
    expect(signals.single['freshness'], 'unknown');
    expect(signals.single['stale'], isTrue);
  });

  test('log signals classify Flutter build errors without failed-text noise', () {
    final cli = FlutterScoutCli();
    final timestamp = DateTime.now().toIso8601String();
    final signals = cli.debugRecentLogSignalsFromLines([
      '[2026-07-08T12:38:59.000] [VM_LOG] [CloudDebug] level=0 seq=536 status=failed but handled by app state',
      '[$timestamp] [VM_STDERR] #0      _CollapsedToolbarTitle._collapsedOpacity (package:tunaipro/general_module/tunai_whatsapp_module/ui/widget/collapsing_avatar_header_scaffold.dart:495:38)',
      '[$timestamp] [VM_LOG] [TunaiLogger] level=0 seq=537 Build Error: Null check operator used on a null value',
      '��═══════════════════════════',
      '[$timestamp] [VM_STDERR] #1      _CollapsedToolbarTitle.build (package:tunaipro/general_module/tunai_whatsapp_module/ui/widget/collapsing_avatar_header_scaffold.dart:512:17)',
    ]);

    expect(signals, hasLength(1));
    expect(signals.single['kind'], 'flutter_build_error');
    expect(signals.single['severity'], 'blocking');
    expect(signals.single['blocking'], isTrue);
    expect(
      signals.single['message'],
      'Null check operator used on a null value',
    );
    expect(
      signals.single['line'],
      contains('Build Error: Null check operator used on a null value'),
    );
    expect(signals.single['context'], isA<List>());
    expect(
      signals.single['context'].toString(),
      contains('collapsing_avatar_header_scaffold.dart:495:38'),
    );
    expect(signals.single['context'].toString(), isNot(contains('═══')));
  });

  test('log summary reports structured blocking log signals', () {
    final cli = FlutterScoutCli();
    final timestamp = DateTime.now().toIso8601String();
    final summary = cli.debugLogSummary([
      'Flutter run key commands.',
      '[$timestamp] [VM_LOG] [TunaiLogger] level=0 seq=537 Build Error: Null check operator used on a null value',
      '[$timestamp] [VM_STDERR] #0      _CollapsedToolbarTitle._collapsedOpacity (package:tunaipro/widget.dart:495:38)',
      '[2026-07-08T12:39:01.000] [VM_LOG] [CloudDebug] level=0 seq=538 status=failed but not a runtime failure',
    ]);

    expect(summary['errors'], 1);
    expect(summary['warnings'], 0);
    final recentSignals = summary['recentLogSignals'] as List;
    final blockingSignals = summary['blockingLogSignals'] as List;
    expect(recentSignals, hasLength(1));
    expect(blockingSignals, hasLength(1));
    expect((blockingSignals.single as Map)['kind'], 'flutter_build_error');
    expect(
      summary['lastImportantLines'].toString(),
      contains('Build Error: Null check operator used on a null value'),
    );
    expect(
      summary['lastImportantLines'].toString(),
      isNot(contains('seq=538')),
    );
  });

  test('launchd runner plist restarts only an abnormally lost worker', () {
    final plist = FlutterScoutCli().debugLaunchdRunnerPlist(
      label: 'dev.flutter-scout.runner.test',
      configFile: '/tmp/scout & runner/config.json',
      outputFile: '/tmp/scout <runner>/output.txt',
    );

    expect(plist, contains('<string>dev.flutter-scout.runner.test</string>'));
    expect(plist, contains('<key>RunAtLoad</key>\n  <true/>'));
    expect(
      plist,
      contains(
        '<key>KeepAlive</key>\n  <dict>\n'
        '    <key>SuccessfulExit</key>\n    <false/>',
      ),
    );
    expect(plist, contains('/tmp/scout &amp; runner/config.json'));
    expect(plist, contains('/tmp/scout &lt;runner&gt;/output.txt'));
    expect(plist, contains('<key>PATH</key>'));
    expect(
      plist,
      contains('<key>ProcessType</key>\n  <string>Interactive</string>'),
    );
    expect(plist, isNot(contains('<string>Background</string>')));
    expect(plist, isNot(contains('<key>KeepAlive</key>\n  <true/>')));
  });

  test('inherited launch context bypasses the macOS launchd supervisor', () {
    final cli = FlutterScoutCli();

    expect(
      cli.debugShouldUseLaunchdRunnerSupervisor(
        isMacOS: true,
        launchdDisabledByEnvironment: false,
        inheritLaunchContext: false,
      ),
      isTrue,
    );
    expect(
      cli.debugShouldUseLaunchdRunnerSupervisor(
        isMacOS: true,
        launchdDisabledByEnvironment: false,
        inheritLaunchContext: true,
      ),
      isFalse,
    );
    expect(
      cli.debugShouldUseLaunchdRunnerSupervisor(
        isMacOS: true,
        launchdDisabledByEnvironment: true,
        inheritLaunchContext: false,
      ),
      isFalse,
    );
    expect(
      cli.debugShouldUseLaunchdRunnerSupervisor(
        isMacOS: false,
        launchdDisabledByEnvironment: false,
        inheritLaunchContext: false,
      ),
      isFalse,
    );
  });

  test(
    'Scout-owned launches register Flutter signal hot-update handlers',
    () async {
      await _withTempCwd(() async {
        final cli = FlutterScoutCli();
        final original = <String>['run', '-d', 'macos'];
        final signalPidFile = p.join('run', 'flutter_tool_signal.pid');
        final arguments = cli.debugEnableFlutterToolSignalHotUpdates(
          original,
          pidFile: signalPidFile,
        );

        expect(original, <String>['run', '-d', 'macos']);
        expect(arguments, <String>[
          'run',
          '-d',
          'macos',
          '--pid-file',
          p.absolute(signalPidFile),
        ]);

        final acknowledgement = File(signalPidFile)
          ..createSync(recursive: true)
          ..writeAsStringSync('4242\n');
        expect(cli.debugReadFlutterToolSignalPid(acknowledgement.path), 4242);

        acknowledgement.writeAsStringSync('0\n');
        expect(cli.debugReadFlutterToolSignalPid(acknowledgement.path), isNull);
        acknowledgement.writeAsStringSync('4242 trailing');
        expect(cli.debugReadFlutterToolSignalPid(acknowledgement.path), isNull);
      });
    },
  );

  test('launch poll accepts the worker identity recorded after Dart exec', () {
    final cli = FlutterScoutCli();
    final initialIdentity = <String, Object?>{
      'pid': 42,
      'parentPid': 1,
      'startedAt': 'Thu Aug 20 17:09:04 2026',
      'executable': '/flutter/bin/cache/dart-sdk/bin/dart',
      'commandIdentity': 'flutter_run_worker',
    };
    final postExecIdentity = <String, Object?>{
      ...initialIdentity,
      'executable': '/flutter/bin/cache/dart-sdk/bin/dartvm',
    };
    final state = <String, dynamic>{
      'runId': 'launch-run',
      'workerPid': 42,
      'workerProcessIdentity': postExecIdentity,
    };

    expect(
      cli.debugSelectRunnerWorkerIdentity(
        initialIdentity: initialIdentity,
        expectedRunId: 'launch-run',
        liveWorkerPid: 42,
        supervisorState: state,
      ),
      same(postExecIdentity),
    );
    expect(
      cli.debugSelectRunnerWorkerIdentity(
        initialIdentity: initialIdentity,
        expectedRunId: 'different-run',
        liveWorkerPid: 42,
        supervisorState: state,
      ),
      same(initialIdentity),
    );
    expect(
      cli.debugSelectRunnerWorkerIdentity(
        initialIdentity: initialIdentity,
        expectedRunId: 'launch-run',
        liveWorkerPid: 99,
        supervisorState: state,
      ),
      same(initialIdentity),
    );
  });

  test('launch poll accepts only the exact Dart VM exec transition', () {
    final cli = FlutterScoutCli();
    final initialIdentity = <String, Object?>{
      'pid': 42,
      'parentPid': 1,
      'startedAt': 'Thu Aug 20 17:09:04 2026',
      'executable': '/flutter/bin/cache/dart-sdk/bin/dart',
      'commandIdentity': 'flutter_run_worker',
    };
    final postExecIdentity = <String, Object?>{
      ...initialIdentity,
      'executable': '/flutter/bin/cache/dart-sdk/bin/dartvm',
    };

    expect(
      cli.debugMatchesRunnerWorkerIdentity(initialIdentity, postExecIdentity),
      isTrue,
    );
    for (final mismatch in <Map<String, Object?>>[
      {...postExecIdentity, 'pid': 43},
      {...postExecIdentity, 'parentPid': 2},
      {...postExecIdentity, 'startedAt': 'Thu Aug 20 17:09:05 2026'},
      {...postExecIdentity, 'commandIdentity': 'foreign_worker'},
      {...postExecIdentity, 'executable': '/tmp/dartvm'},
      {
        ...postExecIdentity,
        'executable': '/flutter/bin/cache/dart-sdk/bin/dartaotruntime',
      },
    ]) {
      expect(
        cli.debugMatchesRunnerWorkerIdentity(initialIdentity, mismatch),
        isFalse,
      );
    }
  });

  test('Flutter ownership accepts only an exact launcher exec transition', () {
    final cli = FlutterScoutCli();
    final initialIdentity = <String, Object?>{
      'pid': 42,
      'parentPid': 7,
      'startedAt': 'Thu Aug 20 17:09:04 2026',
      'executable': '/usr/bin/env',
      'commandIdentity': 'flutter_run',
    };
    final postExecIdentity = <String, Object?>{
      ...initialIdentity,
      'executable': '/flutter/bin/cache/dart-sdk/bin/dartvm',
    };

    expect(
      cli.debugMatchesFlutterRunIdentity(initialIdentity, postExecIdentity),
      isTrue,
    );
    for (final mismatch in <Map<String, Object?>>[
      {...postExecIdentity, 'pid': 43},
      {...postExecIdentity, 'parentPid': 8},
      {...postExecIdentity, 'startedAt': 'Thu Aug 20 17:09:05 2026'},
      {...postExecIdentity, 'commandIdentity': 'foreign_run'},
      {...postExecIdentity, 'executable': '/tmp/flutter'},
      {
        ...postExecIdentity,
        'executable': '/flutter/bin/cache/dart-sdk/bin/dartaotruntime',
      },
    ]) {
      expect(
        cli.debugMatchesFlutterRunIdentity(initialIdentity, mismatch),
        isFalse,
      );
    }
  });

  test(
    'supervised worker records Flutter exit without requesting relaunch',
    () async {
      await _withTempCwd(() async {
        final runDirectory = Directory('run')..createSync();
        final config = File(p.join(runDirectory.path, 'worker.json'));
        final exitFile = File(p.join(runDirectory.path, 'exit.json'));
        final stateFile = File(p.join(runDirectory.path, 'state.json'));
        config.writeAsStringSync(
          jsonEncode({
            'project': Directory.current.path,
            'flutterExecutable': '/bin/sh',
            'flutterArgs': ['-c', 'exit 7'],
            'logFile': p.join(runDirectory.path, 'flutter.log'),
            'runId': 'test-run',
            'exitFile': exitFile.path,
            'stateFile': stateFile.path,
            'persistentConfig': true,
            'supervised': true,
          }),
        );

        final result = await FlutterScoutCli().run([
          'flutter-run-worker',
          '--config',
          config.path,
        ]);

        expect(result, 0);
        expect(config.existsSync(), isTrue);
        final exit = jsonDecode(exitFile.readAsStringSync()) as Map;
        final state = jsonDecode(stateFile.readAsStringSync()) as Map;
        expect(exit['exitCode'], 7);
        expect(exit['flutterPid'], isA<int>());
        expect(state['launchCount'], 1);
        expect(state['workerExitingNormally'], isTrue);
        expect(state['exitCode'], 7);
        expect(
          Directory('.flutter_scout').existsSync(),
          isFalse,
          reason:
              'Internal workers use their absolute config paths and must not bootstrap session storage from the launchd working directory.',
        );
      });
    },
  );
}

Future<void> _withTempCwd(Future<void> Function() body) async {
  final previous = Directory.current;
  final temp = await Directory.systemTemp.createTemp('flutter_scout_test_');
  try {
    Directory.current = temp;
    await body();
  } finally {
    Directory.current = previous;
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  }
}

Future<void> _runGit(String repository, List<String> arguments) async {
  final result = await Process.run('git', <String>[
    '-C',
    repository,
    ...arguments,
  ]);
  if (result.exitCode != 0) {
    throw StateError('git ${arguments.join(' ')} failed: ${result.stderr}');
  }
}

class _StatusCapture implements Stdout {
  final _buffer = StringBuffer();
  String get text => _buffer.toString();

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
