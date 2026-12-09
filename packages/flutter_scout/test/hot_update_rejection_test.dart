import 'dart:convert';
import 'dart:io';

import 'package:flutter_scout/flutter_scout.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Flutter tool output of a hot restart rejected by a compile error, in the
/// shape Scout logs it. Flutter prints "Restarted application in" even after
/// a failed restart, so it must not count as success.
List<String> _rejectedRestartLog(String errorFile, String typeFile) => [
  '[2026-12-09T07:34:34.840Z] [FLUTTER_STDOUT] Performing hot restart...',
  "[2026-12-09T07:34:34.847Z] [FLUTTER_STDERR] $errorFile:560:16: Error: The getter 'otherBranch' isn't defined for the type 'CardData'.",
  "[2026-12-09T07:34:34.856Z] [FLUTTER_STDERR]  - 'CardData' is from 'package:shop_shared/card/card_data.dart' ('$typeFile').",
  "[2026-12-09T07:34:34.857Z] [FLUTTER_STDERR] Try correcting the name to the name of an existing getter, or defining a getter or field named 'otherBranch'.",
  '[2026-12-09T07:34:34.858Z] [FLUTTER_STDERR]       if (data.otherBranch)',
  '[2026-12-09T07:34:34.858Z] [FLUTTER_STDERR]                ^^^^^^^^^^^',
  '[2026-12-09T07:35:17.474Z] [FLUTTER_STDOUT] Restarted application in 52,548ms.',
];

void main() {
  late Directory temporary;
  late Directory previousDirectory;
  late String project;
  String? previousRegistry;

  void writeSessionMeta(FlutterScoutCli cli, {String runId = 'run-1'}) {
    cli.debugEnsurePrivateStorage();
    cli.debugAtomicSessionWrite(
      'session_meta.json',
      jsonEncode(<String, Object?>{
        'runId': runId,
        'project': project,
        'device': 'macos',
      }),
    );
  }

  /// A project whose shared package declares `CardData.otherBranch` on disk.
  void writeSources({required bool declaresMember}) {
    final shared = Directory(p.join(temporary.path, 'packages', 'shop_shared'));
    File(p.join(shared.path, 'lib', 'card', 'card_data.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''
class CardData {
  const CardData({${declaresMember ? 'this.otherBranch = false' : ''}});
  ${declaresMember ? 'final bool otherBranch;' : ''}
}

class OtherCard {
  final bool otherBranch = true;
}
''');
    File(p.join(shared.path, 'lib', 'card', 'card_content.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''
import 'package:shop_shared/card/card_data.dart';

bool mark(CardData data) => data.otherBranch;
''');
    File(p.join(project, '.dart_tool', 'package_config.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode(<String, Object?>{
          'configVersion': 2,
          'packages': [
            <String, Object?>{
              'name': 'shop_shared',
              'rootUri': '../../../packages/shop_shared',
              'packageUri': 'lib/',
            },
          ],
        }),
      );
  }

  const errorFile = '../../packages/shop_shared/lib/card/card_content.dart';
  const typeFile = '../../packages/shop_shared/lib/card/card_data.dart';

  Map<String, Object?> rejectedAck(FlutterScoutCli cli) =>
      cli.debugHotUpdateFailureAcknowledgementFromLines(
        'restart',
        _rejectedRestartLog(errorFile, typeFile),
      )!;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('scout_hot_reject_');
    project = p.join(temporary.path, 'apps', 'shop');
    Directory(project).createSync(recursive: true);
    previousDirectory = Directory.current;
    previousRegistry = FlutterScoutCli.debugRegistryPathOverride;
    Directory.current = project;
    FlutterScoutCli.debugRegistryPathOverride = p.join(
      temporary.path,
      'registry.json',
    );
  });

  tearDown(() async {
    FlutterScoutCli.debugHotUpdateDispatchOverride = null;
    FlutterScoutCli.debugRegistryPathOverride = previousRegistry;
    Directory.current = previousDirectory;
    await temporary.delete(recursive: true);
  });

  test(
    'a rejected restart: first ok in stdout+stderr is false, exit code 1',
    () async {
      final cli = FlutterScoutCli();
      writeSessionMeta(cli);
      writeSources(declaresMember: false);
      FlutterScoutCli.debugHotUpdateDispatchOverride = (cli, action) async {
        // Long enough for a progress heartbeat, as in a real restart.
        await Future<void>.delayed(const Duration(milliseconds: 5300));
        final ack = rejectedAck(cli);
        return <String, dynamic>{
          'ok': false,
          'action': action,
          'method': 'sigusr2_hot_restart',
          'appReachable': true,
          'acknowledgement': cli.debugPublicHotUpdateAcknowledgement(ack),
          'error': cli.debugHotUpdateRejectedError(action, ack),
          'dispatch': 'dispatched',
        };
      };

      // One stream for both, like `2>&1`.
      final merged = _CapturedStream();
      final code = await IOOverrides.runZoned(
        () => cli.run(['--single-json', 'restart']),
        stdout: () => merged,
        stderr: () => merged,
      );

      expect(code, isNot(0));
      final text = merged.text;
      expect(text, contains('"messageType":"heartbeat"'));
      final oks = RegExp(r'"ok":(true|false)').allMatches(text).toList();
      expect(oks, isNotEmpty);
      expect(oks.first.group(1), 'false');
      expect(text, isNot(contains('"ok":true')));

      final response = text
          .split('\n')
          .where((line) => line.isNotEmpty)
          .map((line) => jsonDecode(line) as Map<String, Object?>)
          .singleWhere((row) => row['messageType'] == 'response');
      expect(response.keys.take(4), [
        'messageType',
        'ok',
        'commandName',
        'error',
      ]);
      expect(response['ok'], isFalse);
      final error = response['error'] as Map;
      expect(error['code'], 'restart_rejected');
      expect(error['appState'], 'previous_code_still_running');
      expect(
        error['message'],
        contains('the app still runs the previous code'),
      );
      expect(error['message'], contains("'otherBranch' isn't defined"));
      expect(
        (error['compilerDiagnostics'] as List).join('\n'),
        isNot(contains('Restarted application')),
      );
      expect((error['failureCause'] as Map)['kind'], 'dart_compile_error');
      expect((response['acknowledgement'] as Map)['status'], 'rejected');
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('heartbeats carry no ok field', () {
    final heartbeat = FlutterScoutCli().debugCliHeartbeatEnvelope(
      stage: 'command_running',
      elapsedMs: 5000,
    );
    expect(heartbeat['messageType'], 'heartbeat');
    expect(heartbeat.containsKey('ok'), isFalse);
  });

  test('a successful update acknowledgement reports a status, not ok', () {
    final public = FlutterScoutCli().debugPublicHotUpdateAcknowledgement({
      'ok': true,
      'message': 'Reloaded 6 libraries',
    });
    expect(public, {
      'status': 'acknowledged',
      'message': 'Reloaded 6 libraries',
    });
  });

  test('names a stale compiler when the type declares the member on disk', () {
    final cli = FlutterScoutCli();
    writeSessionMeta(cli);
    writeSources(declaresMember: true);

    final error = cli.debugHotUpdateRejectedError('restart', rejectedAck(cli));

    expect(error['code'], 'restart_rejected');
    final cause = error['failureCause'] as Map;
    expect(cause['kind'], 'stale_flutter_compiler');
    expect(cause['message'], contains('out of sync'));
    final evidence = (cause['evidence'] as List).single as Map;
    expect(evidence['declaredIn'], endsWith(p.join('card', 'card_data.dart')));
    final steps = error['nextSteps'] as List;
    expect(
      steps.first,
      contains('launch --replace --device macos --project $project'),
    );
    expect(steps.join(' '), contains('Do not retry restart'));
  });

  test('a member declared only by another class is not called stale', () {
    final cli = FlutterScoutCli();
    writeSessionMeta(cli);
    writeSources(declaresMember: false);

    final error = cli.debugHotUpdateRejectedError('restart', rejectedAck(cli));

    final cause = error['failureCause'] as Map;
    expect(cause['kind'], 'dart_compile_error');
    expect(cause.containsKey('evidence'), isFalse);
  });

  test('the same compile error again in the same run is flagged', () {
    final cli = FlutterScoutCli();
    writeSessionMeta(cli);
    writeSources(declaresMember: false);
    final first = cli.debugHotUpdateRejectedError('restart', rejectedAck(cli));
    cli.debugPersistHotUpdateOperability({
      'ok': false,
      'action': 'restart',
      'error': first,
    });

    final second = cli.debugHotUpdateRejectedError('restart', rejectedAck(cli));
    expect((second['failureCause'] as Map)['kind'], 'repeated_compile_error');
    expect(
      (second['nextSteps'] as List).join(' '),
      contains('launch --replace'),
    );

    // After a relaunch (new run) the compiler is fresh: not a repeat.
    final meta =
        jsonDecode(File('.flutter_scout/session_meta.json').readAsStringSync())
            as Map<String, Object?>;
    cli.debugAtomicSessionWrite(
      'session_meta.json',
      jsonEncode({...meta, 'runId': 'run-2'}),
    );
    final afterRelaunch = cli.debugHotUpdateRejectedError(
      'restart',
      rejectedAck(cli),
    );
    expect(
      (afterRelaunch['failureCause'] as Map)['kind'],
      'dart_compile_error',
    );
  });
}

class _CapturedStream implements Stdout {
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
