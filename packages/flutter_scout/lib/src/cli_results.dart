part of 'flutter_scout_cli.dart';

// part: VM response printing, protocol diagnostics, and result compaction.

extension _CliResults on FlutterScoutCli {
  Future<int> _callAndPrint(
    String method, {
    Map<String, String> params = const {},
    Map<String, Object?>? record,
    bool compact = false,
    Duration? callTimeout,
    String? captureOutput,
    bool assertNoErrors = true,
    Map<String, dynamic> Function(Map<String, dynamic>)? outputTransform,
    bool prettyOutput = true,
    String? expectLog,
    String? rejectLog,
    Duration logExpectationTimeout = const Duration(seconds: 5),
    bool readOnly = false,
  }) async {
    final totalStopwatch = Stopwatch()..start();
    final logCursor = _currentLogCursor();
    final vmStopwatch = Stopwatch()..start();
    late Map<String, dynamic> result;
    try {
      result = _withProtocolDiagnostics(
        method,
        await _call(method, params, callTimeout, captureOutput),
      );
    } catch (error) {
      final recognizedTransportLoss =
          error is TimeoutException ||
          error is RPCError ||
          error is SocketException ||
          error is HttpException ||
          error is WebSocketException;
      if (!recognizedTransportLoss) rethrow;
      final timedOut = error is TimeoutException;
      result = _notDispatchedProtocolFailure(
        code: timedOut ? 'runtime_transport_timeout' : 'runtime_transport_lost',
        message: timedOut
            ? 'The runtime transport timed out before Scout received an actionable semantic observation.'
            : 'The runtime transport was lost before Scout received an actionable semantic observation.',
        method: method,
        runId: _currentRunIdFromSession(),
        transport: timedOut ? 'timeout' : 'failed',
        details: <String, Object?>{'failureType': error.runtimeType.toString()},
      );
    }
    vmStopwatch.stop();
    result = _materializeActionCapture(result, captureOutput);
    final logStopwatch = Stopwatch()..start();
    // A read-only query dispatches nothing, so there are no log lines it
    // caused to wait for; it still reports what is already logged.
    var enrichedResult = await _withRecentLogSignals(
      result,
      sinceCursor: logCursor,
      settleDelay: readOnly ? Duration.zero : const Duration(milliseconds: 150),
    );
    enrichedResult = await _applyLogExpectations(
      enrichedResult,
      sinceCursor: logCursor,
      expectLog: expectLog,
      rejectLog: rejectLog,
      timeout: logExpectationTimeout,
    );
    logStopwatch.stop();
    enrichedResult = _assertActionHasNoErrors(
      enrichedResult,
      enabled: assertNoErrors,
    );
    enrichedResult = _withMeasuredCliPhase(
      enrichedResult,
      phase: 'logs',
      elapsedMs: logStopwatch.elapsedMilliseconds,
      scope: readOnly
          ? 'bounded log-cursor collection for a read-only query, no log-settle window'
          : 'bounded log-cursor collection, log-settle window, and expectation checks',
      facts: <String, Object?>{
        'sinceCursor': logCursor,
        'expectationRequested': expectLog != null || rejectLog != null,
      },
    );
    totalStopwatch.stop();
    enrichedResult = _withCallTimings(
      enrichedResult,
      vmCallMs: vmStopwatch.elapsedMilliseconds,
      logMs: logStopwatch.elapsedMilliseconds,
      totalMs: totalStopwatch.elapsedMilliseconds,
    );
    final actionSucceeded = enrichedResult['ok'] == true;
    enrichedResult = _commitActionEvidence(
      method: method,
      result: enrichedResult,
      record: record,
    );
    final output = outputTransform != null
        ? outputTransform(enrichedResult)
        : compact
        ? _compactActionResult(enrichedResult)
        : enrichedResult;
    _emitActionOutput(output, pretty: prettyOutput && !compact);
    if (record != null && actionSucceeded && enrichedResult['ok'] == true) {}
    return enrichedResult['ok'] == false ? 1 : 0;
  }

  /// Adds the CLI's own call timings to the helper's, keeping the helper's
  /// phases and renaming its `totalMs` to `helperTotalMs`.
  Map<String, dynamic> _withCallTimings(
    Map<String, dynamic> result, {
    required int vmCallMs,
    required int logMs,
    required int totalMs,
  }) {
    final helperTimings = result['timings'];
    return {
      ...result,
      'timings': <String, Object?>{
        if (helperTimings is Map)
          for (final entry in helperTimings.entries)
            if (entry.key.toString() != 'totalMs')
              entry.key.toString(): entry.value,
        if (helperTimings is Map && helperTimings['totalMs'] is num)
          'helperTotalMs': helperTimings['totalMs'],
        'vmCallMs': vmCallMs,
        'logSettleAndExpectationMs': logMs,
        'totalMs': totalMs,
      },
    };
  }

  /// Commits the replay journal and action-result event before any success is
  /// emitted. A failed sink converts the response into an explicit uncertain
  /// failure; callers must reconcile state rather than blindly retrying.
  Map<String, dynamic> _commitActionEvidence({
    required String method,
    required Map<String, dynamic> result,
    Map<String, Object?>? record,
  }) {
    final originalOk = result['ok'] == true;
    var reported = _withCanonicalPhaseTimings(result);
    final reportedPhases = ((reported['timings']! as Map)['phases']! as Map);
    final reportedLogs = reportedPhases['logs'];
    if (reportedLogs is! Map || reportedLogs['status'] != 'measured') {
      reported = _withUnavailableCliPhase(
        reported,
        phase: 'logs',
        reason: 'not_applicable:log_collection_not_requested_for_command',
      );
    }
    var actionRecorded = false;
    String? failedSink;
    Object? persistenceError;
    final idempotency = result['idempotency'];
    final replayedFromReceipt =
        idempotency is Map && idempotency['status'] == 'replayed';

    if (record != null && originalOk && !replayedFromReceipt) {
      try {
        _recordAction(record);
        actionRecorded = true;
      } catch (error) {
        failedSink = 'session_action_journal';
        persistenceError = error;
        reported = _actionEvidenceFailure(
          result,
          sink: failedSink,
          error: error,
          actionRecorded: false,
          mutationIntent: true,
        );
      }
    }

    final evidence = <String, Object?>{
      'status': failedSink == null ? 'committed' : 'partial',
      // This object is written as part of the event itself: if the row is
      // observable, the event journal commit necessarily succeeded.
      'eventJournal': 'committed',
      'actionJournal': record == null
          ? 'not_applicable'
          : replayedFromReceipt
          ? 'not_repeated_idempotency_replay'
          : !originalOk
          ? 'not_recorded_unsuccessful'
          : actionRecorded
          ? 'committed'
          : 'failed',
      'failedSink': ?failedSink,
    };
    reported = <String, dynamic>{...reported, 'evidence': evidence};

    try {
      Map<String, Object?> eventPayloadFor(
        Map<String, dynamic> value,
      ) => <String, Object?>{
        'schemaVersion': 1,
        'type': 'action_result',
        ..._protocolEventEvidence(value),
        'cliCommandId': ?_activeCommandId,
        'method': method,
        'ok': value['ok'] == true,
        'originalOk': originalOk,
        'runId': ?value['runId'],
        'runtimeInstanceId': ?value['runtimeInstanceId'],
        'snapshotId': ?value['snapshotId'],
        'timings': value['timings'],
        'evidence': evidence,
        if (value['error'] case final Map error)
          'error': _compactActionError(error)
        else
          'error': ?value['error'],
        'blockingRuntimeErrors': _objectList(value['blockingErrors']).length,
        'blockingLogSignals': _objectList(value['blockingLogSignals']).length,
      };

      final probeEventPayload = _idempotencySafeEvidenceValue(
        reported,
        eventPayloadFor(reported),
      );
      reported = _withCliSerializeProbe(
        reported,
        probeValue: probeEventPayload,
        boundary: 'action_event_journal',
      );
      final safeEventPayload = _idempotencySafeEvidenceValue(
        reported,
        eventPayloadFor(reported),
      );
      final eventCursor = _appendEventStrict(<String, Object?>{
        for (final entry in (safeEventPayload! as Map).entries)
          entry.key.toString(): entry.value,
      });
      return <String, dynamic>{
        ...reported,
        'evidence': <String, Object?>{
          ...evidence,
          'eventJournal': 'committed',
          'eventCursor': eventCursor,
        },
      };
    } catch (error) {
      return _actionEvidenceFailure(
        reported,
        sink: 'action_event_journal',
        error: error,
        actionRecorded: actionRecorded,
        mutationIntent: record != null,
        priorSink: failedSink,
        priorError: persistenceError,
      );
    }
  }

  Map<String, dynamic> _actionEvidenceFailure(
    Map<String, dynamic> result, {
    required String sink,
    required Object error,
    required bool actionRecorded,
    required bool mutationIntent,
    String? priorSink,
    Object? priorError,
  }) {
    final priorErrorPayload = result['error'];
    final priorEvidence = result['evidence'];
    final priorActionJournal = priorEvidence is Map
        ? priorEvidence['actionJournal']?.toString()
        : null;
    return <String, dynamic>{
      ...result,
      'ok': false,
      'error': <String, Object?>{
        'code': 'action_evidence_persistence_failed',
        'message':
            'Scout received an action outcome but could not commit all '
            'required evidence. The action may have occurred; inspect current '
            'state before deciding whether to retry.',
        'failedSink': sink,
        'cause': error.toString(),
      },
      'priorActionError': ?priorErrorPayload,
      'mutationMayHaveOccurred': _actionMayHaveOccurred(
        result,
        mutationIntent: mutationIntent,
      ),
      'evidence': <String, Object?>{
        'status': 'unavailable',
        'eventJournal': sink == 'action_event_journal'
            ? 'failed'
            : 'not_committed',
        'actionJournal': actionRecorded
            ? 'committed'
            : priorActionJournal ??
                  (sink == 'session_action_journal'
                      ? 'failed'
                      : 'not_applicable'),
        'failedSink': sink,
        'priorFailedSink': ?priorSink,
        if (priorError case final priorError?)
          'priorCause': priorError.toString(),
      },
    };
  }

  bool _actionMayHaveOccurred(
    Map<String, dynamic> result, {
    required bool mutationIntent,
  }) {
    if (mutationIntent && result['ok'] == true) return true;
    final dispatch = result['dispatch'];
    if (dispatch is String) {
      return dispatch == 'dispatched' || dispatch == 'dispatch_outcome_unknown';
    }
    if (dispatch is Map) {
      final status = dispatch['status']?.toString();
      if (status == 'dispatched' || status == 'dispatch_outcome_unknown') {
        return true;
      }
    }
    final activation = result['activation'];
    return activation is Map && activation['dispatched'] == true;
  }

  Map<String, Object?> _protocolEventEvidence(Map<String, dynamic> result) {
    final evidence = <String, Object?>{
      for (final key in const <String>[
        'schemaVersion',
        'protocolVersion',
        'minSupportedProtocolVersion',
        'maxSupportedProtocolVersion',
        'capabilities',
        'capabilitySource',
        'commandId',
        'runId',
        'runtimeInstanceId',
        'stateGeneration',
        'stateDigest',
        'snapshotId',
        'identityStatus',
        'errorCursor',
        'logCursor',
        'errorsSinceCursor',
        'transport',
        'dispatch',
        'observation',
        'postcondition',
        'runtimeHealth',
        'runtimeHealthScope',
        'activeBlockingSignals',
        'stable',
        'stability',
        'evidence',
        'idempotency',
        'idempotencyKeyDigest',
        'idempotencyScope',
        'expectedStateGeneration',
        'deadlineEpochMs',
        'reconciledAfterTimeout',
        'beforeStateGeneration',
        'beforeSnapshotId',
        'afterStateGeneration',
        'afterSnapshotId',
        'structuredError',
      ])
        if (result.containsKey(key))
          // Observation trees in errors are diagnostics, not journal identity
          // or outcome evidence. Reuse the safety-preserving projection before
          // the journal's byte limit; never truncate unknown/error facts to fit.
          key: key == 'structuredError' && result[key] is Map
              ? _compactActionError(result[key] as Map)
              : result[key],
    };
    final digest = _resultIdempotencyKeyDigest(result);
    final source = _resultIdempotencyKeySource(result);
    if (digest != null) evidence['idempotencyKeyDigest'] = digest;
    if (source != null) evidence['idempotencyKeySource'] = source;
    final safe = _idempotencySafeEvidenceValue(result, evidence);
    return <String, Object?>{
      for (final entry in (safe! as Map).entries)
        entry.key.toString(): entry.value,
    };
  }

  Future<Map<String, dynamic>> _applyLogExpectations(
    Map<String, dynamic> result, {
    required int sinceCursor,
    String? expectLog,
    String? rejectLog,
    required Duration timeout,
  }) async {
    if ((expectLog == null || expectLog.isEmpty) &&
        (rejectLog == null || rejectLog.isEmpty)) {
      return result;
    }
    final file = File(_logFile);
    if (!file.existsSync()) {
      return {
        ...result,
        'ok': false,
        'error': {
          'code': 'log_expectation_unavailable',
          'message': 'Scout-owned logs are unavailable for this session.',
        },
      };
    }
    final deadline = DateTime.now().add(timeout);
    String text = '';
    do {
      final chunk = _readLogChunk(file, sinceCursor: sinceCursor);
      if (chunk.truncated) {
        return {
          ...result,
          'ok': false,
          'error': {
            'code': 'log_expectation_unavailable',
            'message':
                'Fresh Scout-owned logs exceeded the bounded read window; '
                'the requested expectation cannot be proven.',
          },
          'logCursor': chunk.endCursor,
          'retainedFromLogCursor': chunk.startCursor,
        };
      }
      text = chunk.lines.join('\n');
      if (rejectLog != null &&
          rejectLog.isNotEmpty &&
          text.toLowerCase().contains(rejectLog.toLowerCase())) {
        return {
          ...result,
          'ok': false,
          'error': {
            'code': 'rejected_log_observed',
            'message': 'Fresh logs contained rejected text `$rejectLog`.',
          },
          'rejectedLog': rejectLog,
        };
      }
      if (expectLog == null ||
          expectLog.isEmpty ||
          text.toLowerCase().contains(expectLog.toLowerCase())) {
        return {
          ...result,
          if (expectLog != null && expectLog.isNotEmpty)
            'expectedLogMatched': expectLog,
        };
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } while (DateTime.now().isBefore(deadline));
    return {
      ...result,
      'ok': false,
      'error': {
        'code': 'expected_log_timeout',
        'message':
            'Fresh logs did not contain `$expectLog` within '
            '${timeout.inMilliseconds} ms.',
      },
      'expectedLog': expectLog,
    };
  }

  Map<String, dynamic> _materializeActionCapture(
    Map<String, dynamic> result,
    String? output,
  ) {
    if (output == null || output.isEmpty) return result;
    final topLevelCapture = result['capture'];
    final nestedResult = result['result'];
    final nestedCapture = nestedResult is Map ? nestedResult['capture'] : null;
    final capture = topLevelCapture is Map
        ? topLevelCapture
        : nestedCapture is Map
        ? nestedCapture
        : null;
    if (capture == null) return result;
    final encoded = capture['bytes'];
    if (encoded is! String || encoded.isEmpty) return result;

    Map<String, Object?> withoutBytes(Map source, {String? path}) =>
        <String, Object?>{
          for (final entry in source.entries)
            if (entry.key != 'bytes') entry.key.toString(): entry.value,
          'path': ?path,
        };

    Map<String, dynamic> replaceCaptures({
      required Map<String, Object?> topLevel,
      required Map<String, Object?> nested,
    }) => <String, dynamic>{
      ...result,
      if (topLevelCapture is Map) 'capture': topLevel,
      if (nestedResult is Map)
        'result': <String, Object?>{
          for (final entry in nestedResult.entries)
            entry.key.toString(): entry.value,
          if (nestedCapture is Map) 'capture': nested,
        },
    };

    try {
      final file = File(output).absolute;
      _writePrivateArtifactBytes(file.path, base64Decode(encoded));
      _writePrivateArtifactMetadata(file.path, 'session');
      final materializedTopLevel = topLevelCapture is Map
          ? withoutBytes(topLevelCapture, path: file.path)
          : <String, Object?>{};
      final materializedNested = nestedCapture is Map
          ? withoutBytes(nestedCapture, path: file.path)
          : <String, Object?>{};
      return replaceCaptures(
        topLevel: materializedTopLevel,
        nested: materializedNested,
      );
    } catch (error) {
      final failedCapture = <String, Object?>{
        ...withoutBytes(capture),
        'ok': false,
        'error': 'capture_write_failed',
      };
      return <String, dynamic>{
        ...replaceCaptures(
          topLevel: topLevelCapture is Map
              ? <String, Object?>{
                  ...withoutBytes(topLevelCapture),
                  ...failedCapture,
                }
              : const <String, Object?>{},
          nested: nestedCapture is Map
              ? <String, Object?>{
                  ...withoutBytes(nestedCapture),
                  ...failedCapture,
                }
              : const <String, Object?>{},
        ),
        'ok': false,
        'error': <String, Object?>{
          'code': 'capture_failed',
          'message':
              'The action completed, but its requested post-action capture '
              'could not be written to the selected private artifact path.',
          'cause': error.toString(),
        },
        'mutationMayHaveOccurred': _actionMayHaveOccurred(
          result,
          mutationIntent: true,
        ),
        'warnings': [
          ..._objectList(result['warnings']),
          'The post-action frame was captured, but could not be written to '
              '`$output`: $error',
        ],
      };
    }
  }

  Map<String, dynamic> _assertActionHasNoErrors(
    Map<String, dynamic> result, {
    required bool enabled,
  }) {
    if (!enabled || result['ok'] == false) return result;
    bool blocking(Object? value) =>
        value is Map && value['blocking'] == true && value['stale'] != true;
    // Protocol-v15's cursor-relative list is authoritative for action
    // attribution. Fall back only for an explicitly older read payload.
    final runtimeSource = result.containsKey('errorsSinceCursor')
        ? result['errorsSinceCursor']
        : result['recentErrors'];
    final runtime = _objectList(runtimeSource).where(blocking).toList();
    final activeRuntime = _objectList(
      result['activeBlockingSignals'],
    ).where((value) => value is Map && value['blocking'] == true).toList();
    final logs = _objectList(
      result['recentLogSignals'],
    ).where(blocking).toList();
    if (runtime.isEmpty && activeRuntime.isEmpty && logs.isEmpty) return result;
    return {
      ...result,
      'ok': false,
      'error': {
        'code': 'blocking_errors_observed',
        'message':
            'The action completed, but fresh or currently active blocking runtime errors were observed.',
      },
      'blockingErrors': runtime,
      'activeBlockingErrors': activeRuntime,
      'blockingLogSignals': logs,
    };
  }

  void _emitActionOutput(Map<String, dynamic> output, {bool pretty = true}) {
    final safe = Map<String, dynamic>.from(
      _sanitizeForSerialization(output)! as Map,
    );
    _printJson(safe, pretty: pretty);
  }

  Future<Map<String, dynamic>> _withRecentLogSignals(
    Map<String, dynamic> result, {
    Duration settleDelay = const Duration(milliseconds: 150),
    int? sinceCursor,
  }) async {
    if (settleDelay > Duration.zero && File(_logFile).existsSync()) {
      // The window is for log lines the action caused. The helper already
      // waited out its settle phase after dispatch, which is part of the same
      // window, so only the rest is left (with a short floor for the log
      // listener to write what the app printed at the end).
      const floor = Duration(milliseconds: 30);
      final settled = Duration(milliseconds: _phaseElapsedMs(result, 'settle'));
      final remaining = settleDelay - settled;
      await Future<void>.delayed(remaining > floor ? remaining : floor);
    }
    final signals = sinceCursor == null
        ? _freshRecentLogSignals()
        : _recentLogSignals(sinceCursor: sinceCursor);
    return {
      ...result,
      'logCursor': _currentLogCursor(),
      'runId': ?_currentRunIdFromSession(),
      if (signals.isNotEmpty)
        'recentLogSignals': _logSignalMaps(
          signals,
          phase: 'action',
          actionCommandId: _activeCommandId,
        ),
    };
  }

  Future<Map<String, dynamic>> _tapTextFallbackIfNeeded(
    Map<String, dynamic> result,
    Map<String, String> params,
  ) async {
    if (!_needsTapTextFallback(result)) return result;
    // This legacy helper has already dispatched the mutation. A second tap at
    // a newly inferred parent can duplicate an irreversible operation even
    // when the first response lacked modern target evidence.
    return {
      ...result,
      'ok': false,
      'action': 'tap-text ${params['text'] ?? params['target']}',
      'dispatch': 'dispatched',
      'postcondition': 'postcondition_not_requested',
      'fallback': {
        'used': false,
        'reason': 'mutation_already_dispatched_by_incompatible_helper',
      },
      'error': {
        'code': 'incompatible_helper_after_dispatch',
        'message':
            'The attached helper dispatched tap-text but did not return the '
            'target-safety evidence required by this CLI. Scout did not retry '
            'the mutation. Hot restart or relaunch with the current helper '
            'before acting again.',
      },
      'warnings': [
        ..._objectList(result['warnings']),
        'Automatic tap-text fallback was withheld because the first mutation '
            'may already have taken effect.',
      ],
    };
  }

  bool _needsTapTextFallback(Map<String, dynamic> result) {
    if (result['ok'] != true) return false;
    if (result.containsKey('textTarget')) return false;
    final target = result['target'];
    if (target is! Map) return false;
    return target['kind'] == 'text';
  }

  Map<String, dynamic> _withProtocolDiagnostics(
    String method,
    Map<String, dynamic> result,
  ) {
    if (result['ok'] != true) return result;
    final warnings = <Object?>[..._objectList(result['warnings'])];
    final version = result['helperProtocolVersion'];
    if (version is int) {
      // Modern helper: staleness is decided by the explicit version, not by
      // guessing from missing fields (which brief/sectioned payloads omit on
      // purpose).
      if (version < FlutterScoutCli.expectedHelperProtocolVersion) {
        result['protocolMismatch'] =
            '$version<${FlutterScoutCli.expectedHelperProtocolVersion}';
        if (_claimSessionNotice(
          'protocol-$version-${FlutterScoutCli.expectedHelperProtocolVersion}',
        )) {
          warnings.add(
            'Running flutter_scout_helper protocol v$version is older than this '
            'CLI expects (v${FlutterScoutCli.expectedHelperProtocolVersion}). '
            'Hot reload cannot refresh a git/pub-cache dependency: bump the '
            'dependency (or edit the resolved pub-cache checkout) and fully '
            'relaunch the app.',
          );
          result['helperProtocol'] = {
            'status': 'older_than_cli',
            'helperProtocolVersion': version,
            'cliExpects': FlutterScoutCli.expectedHelperProtocolVersion,
            'nextBestActions': [
              'flutter-scout stop --clear-session',
              'flutter-scout launch --device <device> --project <path>',
            ],
          };
        }
      }
      if (warnings.isNotEmpty) {
        result['warnings'] = warnings;
      }
      return result;
    }
    final missing = <String>[];
    if (method == 'ext.flutter_scout.inspect' &&
        !result.containsKey('textTargets')) {
      result['textTargets'] = const <Object?>[];
      missing.add('textTargets');
    }
    if (method == 'ext.flutter_scout.tapText' &&
        !result.containsKey('textTarget')) {
      final target = result['target'];
      if (target is Map && target['kind'] == 'text') {
        missing.add('tapTextActionableTarget');
      }
    }
    if (missing.isNotEmpty) {
      result['protocolMismatch'] = 'legacy';
      if (_claimSessionNotice('protocol-legacy')) {
        warnings.add(
          'Attached app appears to be running an older flutter_scout_helper protocol; hot restart or relaunch the app so helper output includes ${missing.join(', ')}.',
        );
        result['helperProtocol'] = {
          'status': 'stale_or_old_helper',
          'missing': missing,
          'nextBestActions': [
            'Run flutter-scout reload',
            'If reload does not update helper behavior, hot restart from the owning Flutter terminal or relaunch the app',
          ],
        };
      }
    }
    if (warnings.isNotEmpty) {
      result['warnings'] = warnings;
    }
    return result;
  }

  Map<String, dynamic> _compactActionResult(Map<String, dynamic> result) {
    // Helper failure envelopes repeat the action payload inside error details.
    // Project those diagnostic observations too; otherwise the supposedly
    // compact response still contains full trees (often twice after wrapping).
    result = <String, dynamic>{
      ...result,
      for (final key in const ['structuredError', 'error', 'priorActionError'])
        if (result[key] is Map) key: _compactActionError(result[key] as Map),
    };
    if (result['ok'] == false) {
      final before = result['before'];
      final after = result['after'];
      final sameSnapshot =
          before is Map<String, dynamic> &&
          after is Map<String, dynamic> &&
          !_inspectChanged(before, after);
      return {
        ..._compactProtocolSafetyEvidence(result),
        'ok': false,
        if (result['error'] != null) 'error': result['error'],
        if (result['priorActionError'] != null)
          'priorActionError': result['priorActionError'],
        if (result['mutationMayHaveOccurred'] != null)
          'mutationMayHaveOccurred': result['mutationMayHaveOccurred'],
        if (result['evidence'] != null) 'evidence': result['evidence'],
        if (result['action'] != null) 'action': result['action'],
        if (result['stable'] != null) 'stable': result['stable'],
        if (result['stability'] is Map) 'stability': result['stability'],
        if (result['result'] != null) 'result': result['result'],
        if (result['lateChangeObserved'] != null)
          'lateChangeObserved': result['lateChangeObserved'],
        if (result['lateWindow'] is Map) 'lateWindow': result['lateWindow'],
        if (result['paintOnlyChange'] is Map)
          'paintOnlyChange': result['paintOnlyChange'],
        if (result['waitTimedOut'] != null)
          'waitTimedOut': result['waitTimedOut'],
        if (result['activityObserved'] == true) 'activityObserved': true,
        if (result['transientViewSignatures'] is List &&
            (result['transientViewSignatures'] as List).isNotEmpty)
          'transientViewSignatures': result['transientViewSignatures'],
        if (result['method'] != null) 'method': result['method'],
        if (result['state'] != null) 'state': result['state'],
        if (result['appReachable'] != null)
          'appReachable': result['appReachable'],
        if (result['elapsedMs'] != null) 'elapsedMs': result['elapsedMs'],
        if (result['timing'] != null) 'timing': result['timing'],
        if (result['timings'] != null) 'timings': result['timings'],
        if (result['sourceVerification'] != null)
          'sourceVerification': result['sourceVerification'],
        if (result['acknowledgement'] != null)
          'acknowledgement': result['acknowledgement'],
        if (result['previousHotUpdate'] != null)
          'previousHotUpdate': result['previousHotUpdate'],
        if (result['waitedMs'] != null) 'waitedMs': result['waitedMs'],
        if (result['active'] != null) 'active': result['active'],
        if (result['position'] != null) 'position': result['position'],
        if (result['pathLength'] != null) 'pathLength': result['pathLength'],
        if (result['message'] != null) 'message': result['message'],
        if (result['reason'] != null) 'reason': result['reason'],
        if (result['target'] is Map<String, dynamic>)
          'target': _compactNode(result['target'] as Map<String, dynamic>),
        if (result['textTarget'] is Map<String, dynamic>)
          'textTarget': _compactNode(
            result['textTarget'] as Map<String, dynamic>,
          ),
        if (result['activation'] != null) 'activation': result['activation'],
        // What dismiss found on top, the means it used and whether that
        // surface is gone: the receipt's answer, never dropped.
        if (result['dismissal'] is Map) 'dismissal': result['dismissal'],
        if (result['expectation'] != null) 'expectation': result['expectation'],
        if (result['expectedLogMatched'] != null)
          'expectedLogMatched': result['expectedLogMatched'],
        if (result['capture'] != null) 'capture': result['capture'],
        if (result['warnings'] != null) 'warnings': result['warnings'],
        if (result['didYouMean'] != null) 'didYouMean': result['didYouMean'],
        if (result['reachHint'] != null) 'reachHint': result['reachHint'],
        if (result['suggestedActions'] != null)
          'suggestedActions': result['suggestedActions'],
        if (result['fallback'] != null) 'fallback': result['fallback'],
        if (result['helperProtocol'] != null)
          'helperProtocol': result['helperProtocol'],
        if (result['protocolMismatch'] != null)
          'protocolMismatch': result['protocolMismatch'],
        if (!sameSnapshot && before is Map<String, dynamic>)
          'beforeSummary': _compactSummary(before),
        if (!sameSnapshot && after is Map<String, dynamic>)
          'afterSummary': _compactSummary(after),
        if (sameSnapshot) 'sameSnapshot': true,
        if (result['delta'] is Map)
          'delta': _compactDelta(result['delta'] as Map),
        if (_isNonEmptyList(result['recentErrors']))
          'recentErrors': _lastItems(result['recentErrors'] as List, 3),
        if (_isNonEmptyList(result['recentLogSignals']))
          'recentLogSignals': _lastItems(result['recentLogSignals'] as List, 3),
        if (result['logCursor'] != null) 'logCursor': result['logCursor'],
        if (result['runId'] != null) 'runId': result['runId'],
      };
    }
    final after = result['after'];
    final compactDelta = result['delta'] is Map
        ? _compactDelta(result['delta'] as Map)
        : const <String, Object?>{};
    final workflowHints = _workflowHints();
    return {
      ..._compactProtocolSafetyEvidence(result),
      'ok': result['ok'],
      if (result['evidence'] != null) 'evidence': result['evidence'],
      if (result['action'] != null) 'action': result['action'],
      if (result['stable'] != null) 'stable': result['stable'],
      if (result['stability'] is Map) 'stability': result['stability'],
      if (result['result'] != null) 'result': result['result'],
      if (result['lateChangeObserved'] != null)
        'lateChangeObserved': result['lateChangeObserved'],
      if (result['lateWindow'] is Map) 'lateWindow': result['lateWindow'],
      if (result['paintOnlyChange'] is Map)
        'paintOnlyChange': result['paintOnlyChange'],
      if (result['waitTimedOut'] != null)
        'waitTimedOut': result['waitTimedOut'],
      if (result['activityObserved'] == true) 'activityObserved': true,
      if (result['transientViewSignatures'] is List &&
          (result['transientViewSignatures'] as List).isNotEmpty)
        'transientViewSignatures': result['transientViewSignatures'],
      if (result['method'] != null) 'method': result['method'],
      if (result['state'] != null) 'state': result['state'],
      if (result['appReachable'] != null)
        'appReachable': result['appReachable'],
      if (result['elapsedMs'] != null) 'elapsedMs': result['elapsedMs'],
      if (result['timing'] != null) 'timing': result['timing'],
      if (result['timings'] != null) 'timings': result['timings'],
      if (result['sourceVerification'] != null)
        'sourceVerification': result['sourceVerification'],
      if (result['operabilityPersistence'] != null)
        'operabilityPersistence': result['operabilityPersistence'],
      if (result['acknowledgement'] != null)
        'acknowledgement': result['acknowledgement'],
      if (result['previousHotUpdate'] != null)
        'previousHotUpdate': result['previousHotUpdate'],
      if (result['acknowledgementMayBelongToPrevious'] == true)
        'acknowledgementMayBelongToPrevious': true,
      if (result['waitedMs'] != null) 'waitedMs': result['waitedMs'],
      if (result['active'] != null) 'active': result['active'],
      if (result['position'] != null) 'position': result['position'],
      if (result['pathLength'] != null) 'pathLength': result['pathLength'],
      if (result['gestureStart'] != null)
        'gestureStart': result['gestureStart'],
      if (result['gestureEnd'] != null) 'gestureEnd': result['gestureEnd'],
      if (result['screenshot'] != null) 'screenshot': result['screenshot'],
      if (result['capture'] != null) 'capture': result['capture'],
      if (result['expectedLogMatched'] != null)
        'expectedLogMatched': result['expectedLogMatched'],
      if (result['message'] != null) 'message': result['message'],
      if (result['fullRebuildRequired'] != null)
        'fullRebuildRequired': result['fullRebuildRequired'],
      if (result['reloadReport'] != null)
        'reloadReport': result['reloadReport'],
      if (result['nextBestActions'] != null)
        'nextBestActions': result['nextBestActions'],
      if (result['filled'] != null) 'filled': result['filled'],
      if (result['failed'] != null) 'failed': result['failed'],
      if (result['popped'] != null) 'popped': result['popped'],
      if (result['scrollsUsed'] != null) 'scrollsUsed': result['scrollsUsed'],
      if (result['reason'] != null) 'reason': result['reason'],
      if (result['target'] is Map<String, dynamic>)
        'target': _compactNode(result['target'] as Map<String, dynamic>),
      if (result['textTarget'] is Map<String, dynamic>)
        'textTarget': _compactNode(
          result['textTarget'] as Map<String, dynamic>,
        ),
      if (result['activation'] != null) 'activation': result['activation'],
      if (result['dismissal'] is Map) 'dismissal': result['dismissal'],
      if (result['fieldResults'] is List)
        'fieldResults': [
          for (final field in result['fieldResults'] as List)
            if (field is Map)
              {
                if (field['target'] != null) 'target': field['target'],
                if (field['ok'] != null) 'ok': field['ok'],
                if (field['stable'] != null) 'stable': field['stable'],
                if (field['stability'] is Map) 'stability': field['stability'],
                if (field['changed'] != null) 'changed': field['changed'],
                if (field['delta'] is Map)
                  'delta': _compactDelta(field['delta'] as Map),
              },
        ],
      if (result['warnings'] != null) 'warnings': result['warnings'],
      if (workflowHints.isNotEmpty) 'workflowHints': workflowHints,
      if (result['fallback'] != null) 'fallback': result['fallback'],
      if (result['helperProtocol'] != null)
        'helperProtocol': result['helperProtocol'],
      if (result['protocolMismatch'] != null)
        'protocolMismatch': result['protocolMismatch'],
      if (after is Map<String, dynamic> && after['screen'] != null)
        'screen': after['screen'],
      if (after is Map<String, dynamic> && after['screenEvidence'] is Map)
        'screenEvidence': after['screenEvidence'],
      if (after is Map<String, dynamic> && after['snapshotId'] != null)
        'snapshotId': after['snapshotId'],
      if (after is Map<String, dynamic> && after['activeSurface'] is Map)
        'activeSurface': _compactActiveSurface(after['activeSurface'] as Map),
      if (compactDelta.isNotEmpty) 'delta': compactDelta,
      if (compactDelta.isEmpty && after is Map<String, dynamic>)
        'sameSnapshot': true,
      if (_isNonEmptyList(result['recentErrors']))
        'recentErrors': _lastItems(result['recentErrors'] as List, 3),
      if (_isNonEmptyList(result['recentLogSignals']))
        'recentLogSignals': _lastItems(result['recentLogSignals'] as List, 3),
      if (result['logCursor'] != null) 'logCursor': result['logCursor'],
      if (result['runId'] != null) 'runId': result['runId'],
    };
  }

  Map<String, Object?> _compactActionError(Map error) {
    final details = error['details'];
    return <String, Object?>{
      for (final entry in error.entries) entry.key.toString(): entry.value,
      if (details is Map)
        'details': <String, Object?>{
          for (final entry in details.entries)
            entry.key.toString(): switch (entry.key) {
              'before' || 'after' || 'failureSnapshot'
                  when entry.value is Map =>
                _compactActionDiagnosticSnapshot(entry.value as Map),
              'delta' when entry.value is Map => _compactDelta(
                entry.value as Map,
              ),
              'visibleText' when entry.value is List => _firstItems(
                entry.value as List,
                12,
              ),
              _ => entry.value,
            },
          if (details['visibleText'] is List &&
              (details['visibleText'] as List).length > 12)
            'visibleTextOmitted': (details['visibleText'] as List).length - 12,
        },
    };
  }

  /// Only known observation detail is summarized. Unknown fields and all
  /// error, dispatch, identity, stability, and guard facts remain untouched.
  Map<String, Object?> _compactActionDiagnosticSnapshot(Map snapshot) {
    const detailKeys = <String>{
      'visibleText',
      'hitTestableText',
      'offscreenText',
      'textTargets',
      'interactables',
      'fields',
      'fieldsById',
      'visualTree',
      'controlGroups',
      'structuredRows',
      'scrollables',
      'suggestedActions',
    };
    return <String, Object?>{
      for (final entry in snapshot.entries)
        if (!detailKeys.contains(entry.key))
          entry.key.toString(): entry.key == 'perception' && entry.value is Map
              ? _compactActionPerception(entry.value as Map)
              : entry.value,
      'observationDetail': <String, Object?>{
        'presentation': 'summary',
        'recoverWith': 'inspect --brief or inspect --sections <section>',
        'counts': <String, int>{
          for (final key in detailKeys)
            if (snapshot[key] is List)
              key: (snapshot[key] as List).length
            else if (snapshot[key] is Map)
              key: (snapshot[key] as Map).length,
        },
      },
    };
  }

  Map<String, Object?> _compactActionPerception(Map perception) => {
    // Preserve source/coverage/unknown future facts; only the repeated detailed
    // gap list is replaced by its count and kinds.
    for (final entry in perception.entries)
      if (entry.key != 'limitations') entry.key.toString(): entry.value,
    ..._compactObservationPerception(perception),
  };

  /// Protocol evidence is safety-critical and must survive compact output.
  /// Agents need these fields to distinguish an observed success from an
  /// unknown dispatch outcome without requesting the verbose payload.
  Map<String, Object?> _compactProtocolSafetyEvidence(
    Map<String, dynamic> result,
  ) {
    final compact = <String, Object?>{
      for (final key in const <String>[
        'schemaVersion',
        'protocolVersion',
        'minSupportedProtocolVersion',
        'maxSupportedProtocolVersion',
        'capabilities',
        'capabilitySource',
        'commandId',
        'runId',
        'runtimeInstanceId',
        'stateGeneration',
        'stateDigest',
        'snapshotId',
        'identityStatus',
        'errorCursor',
        'errorsSinceCursor',
        'structuredError',
        'transport',
        'dispatch',
        'observation',
        'postcondition',
        'runtimeHealth',
        'runtimeHealthScope',
        'activeBlockingSignals',
        'idempotency',
        'idempotencyKeyDigest',
        'idempotencyScope',
        'idempotencyScopeKey',
        'expectedStateGeneration',
        'deadlineEpochMs',
        'reconciledAfterTimeout',
        'beforeStateGeneration',
        'beforeSnapshotId',
        'afterStateGeneration',
        'afterSnapshotId',
      ])
        if (result.containsKey(key)) key: result[key],
    };
    final digest = _resultIdempotencyKeyDigest(result);
    final source = _resultIdempotencyKeySource(result);
    if (digest != null) compact['idempotencyKeyDigest'] = digest;
    if (source != null) compact['idempotencyKeySource'] = source;
    // A generated key is new retry authority supplied by Scout, so returning
    // it to the direct caller is safe and necessary. A caller-supplied key is
    // never copied into compact evidence or any persisted artifact.
    if (source == 'generated' && result['idempotencyKey'] is String) {
      compact['idempotencyKey'] = result['idempotencyKey'];
    }
    return compact;
  }

  static const _briefRowLimit = 6;
  static const _briefScrollableLimit = 8;

  /// The helper's `omitted` counts plus any rows or lists cut above.
  Object? _briefOmitted(Map payload) {
    final omitted = payload['omitted'];
    int extra(String key, int limit) {
      final list = payload[key];
      return list is List && list.length > limit ? list.length - limit : 0;
    }

    final rows = extra('structuredRows', _briefRowLimit);
    final scrollables = extra('scrollables', _briefScrollableLimit);
    if (rows == 0 && scrollables == 0) return omitted;
    final merged = <String, Object?>{
      if (omitted is Map) ...omitted.cast<String, Object?>(),
    };
    int count(String key) => (merged[key] as num?)?.toInt() ?? 0;
    if (rows > 0) merged['structuredRows'] = count('structuredRows') + rows;
    if (scrollables > 0) {
      merged['scrollables'] = count('scrollables') + scrollables;
    }
    return merged;
  }

  Map<String, dynamic> _compactBriefInspect(Map<String, dynamic> result) {
    final payload = _observationPayload(result);
    final visible = payload['visibleText'];
    final hitTestable = payload['hitTestableText'];
    List<Object?>? nonHitTestable;
    if (visible is List && hitTestable is List) {
      final hitSet = hitTestable.map((value) => value.toString()).toSet();
      final difference = <Object?>[
        for (final value in visible)
          if (!hitSet.contains(value.toString())) value,
      ];
      if (difference.length <= 4) {
        nonHitTestable = difference;
      }
    }
    final compact = <String, dynamic>{
      ..._compactProtocolSafetyEvidence(result),
      'ok': result['ok'],
      if (result['error'] != null) 'error': result['error'],
      if (result['evidence'] != null) 'evidence': result['evidence'],
      if (payload['screen'] != null) 'screen': payload['screen'],
      if (payload['screenEvidence'] is Map)
        'screenEvidence': payload['screenEvidence'],
      if (payload['routeGuess'] != null) 'routeGuess': payload['routeGuess'],
      if (payload['activeSurface'] is Map)
        'activeSurface': _compactActiveSurface(payload['activeSurface'] as Map),
      if (payload['surfaceOnly'] != null) 'surfaceOnly': payload['surfaceOnly'],
      if (payload['viewSignature'] != null)
        'viewSignature': _compactObservationString(
          payload['viewSignature'].toString(),
        ),
      if (payload['visibleTextHash'] != null)
        'visibleTextHash': payload['visibleTextHash'],
      if (payload['idle'] != null) 'idle': payload['idle'],
      if (payload['rendering'] is Map) 'rendering': payload['rendering'],
      if (payload['viewport'] is Map)
        'viewport': _compactObservationViewport(payload['viewport'] as Map),
      if (payload['perception'] is Map)
        'perception': _compactObservationPerception(
          payload['perception'] as Map,
        ),
      if (payload['keyboard'] is Map) 'keyboard': payload['keyboard'],
      if (payload['degradedNodes'] != null)
        'degradedNodes': payload['degradedNodes'],
      if (_isNonEmptyList(payload['recentErrors']))
        'recentErrors': _compactObservationSignals(
          payload['recentErrors'] as List,
        ),
      if (payload['errorSummary'] != null)
        'errorSummary': payload['errorSummary'],
      if (payload['annotationMode'] == true) 'annotationMode': true,
      if (_isNonEmptyList(visible)) 'visibleText': visible,
      if (hitTestable is List &&
          hitTestable.isNotEmpty &&
          nonHitTestable == null)
        'hitTestableText': hitTestable,
      if (nonHitTestable != null && nonHitTestable.isNotEmpty)
        'nonHitTestableText': nonHitTestable,
      if (_isNonEmptyList(payload['offscreenText']))
        'offscreenText': payload['offscreenText'],
      if (_isNonEmptyList(payload['interactables']))
        'interactables': payload['interactables'],
      if (payload['interactablesOmitted'] != null)
        'interactablesOmitted': payload['interactablesOmitted'],
      if (_isNonEmptyList(payload['inspectWarnings']))
        'inspectWarnings': payload['inspectWarnings'],
      if (payload['stateHints'] is Map) 'stateHints': payload['stateHints'],
      // The helper bounds these lists (at most 6 rows and 8 lists) and counts
      // what it cut in `omitted`. The same bounds hold an older helper's
      // payload, and anything cut here is counted there too.
      if (_isNonEmptyList(payload['structuredRows']))
        'structuredRows': (payload['structuredRows'] as List)
            .take(_briefRowLimit)
            .toList(),
      if (_isNonEmptyList(payload['scrollables']))
        'scrollables': <Object?>[
          for (final item in (payload['scrollables'] as List).take(
            _briefScrollableLimit,
          ))
            if (item is Map) _compactBriefObservationScrollRegion(item),
        ],
      if (payload['omittedSections'] != null)
        'omittedSections': payload['omittedSections'],
      'omitted': ?_briefOmitted(payload),
      if (payload['fieldValues'] is Map &&
          (payload['fieldValues'] as Map).isNotEmpty)
        'fieldValues': payload['fieldValues'],
      if (payload['observationEffects'] != null)
        'observationEffects': payload['observationEffects'],
      if (result['timings'] != null) 'timings': result['timings'],
      if (result['warnings'] != null) 'warnings': result['warnings'],
      if (result['helperProtocol'] != null)
        'helperProtocol': result['helperProtocol'],
      if (result['protocolMismatch'] != null)
        'protocolMismatch': result['protocolMismatch'],
      if (_isNonEmptyList(result['recentLogSignals']))
        'recentLogSignals': _lastItems(result['recentLogSignals'] as List, 3),
      if (result['logCursor'] != null) 'logCursor': result['logCursor'],
    };
    return _nestCompactObservation(compact);
  }

  Map<String, dynamic> _compactWhere(Map<String, dynamic> result) {
    final payload = _observationPayload(result);
    final regions = payload['scrollRegions'] is List
        ? payload['scrollRegions'] as List
        : const <Object?>[];
    const maxRegions = 20;
    final compact = <String, dynamic>{
      ..._compactProtocolSafetyEvidence(result),
      'ok': result['ok'],
      if (result['error'] != null) 'error': result['error'],
      if (result['evidence'] != null) 'evidence': result['evidence'],
      'orientation': payload['orientation'] ?? 'where',
      if (payload['route'] != null) 'route': payload['route'],
      if (payload['screen'] != null) 'screen': payload['screen'],
      if (payload['screenEvidence'] is Map)
        'screenEvidence': payload['screenEvidence'],
      if (payload['activeSurface'] is Map)
        'activeSurface': _compactActiveSurface(payload['activeSurface'] as Map),
      if (_isNonEmptyList(payload['activeTabCandidates']))
        'activeTabCandidates': payload['activeTabCandidates'],
      if (_isNonEmptyList(payload['tabSystems']))
        'tabSystems': payload['tabSystems'],
      if (_isNonEmptyList(payload['navigators']))
        'navigators': <Object?>[
          for (final item in (payload['navigators'] as List).take(8))
            if (item is Map)
              <String, Object?>{
                for (final key in const <String>[
                  'depth',
                  'active',
                  'canPop',
                  'key',
                  'rect',
                ])
                  if (item.containsKey(key)) key: item[key],
              },
        ],
      if (_isNonEmptyList(payload['overlays']))
        'overlays': <Object?>[
          for (final item in (payload['overlays'] as List).take(8))
            if (item is Map)
              <String, Object?>{
                for (final key in const <String>[
                  'kind',
                  'widgetType',
                  'label',
                  'rect',
                ])
                  if (item.containsKey(key)) key: item[key],
              },
        ],
      if (payload['keyboard'] is Map) 'keyboard': payload['keyboard'],
      'scrollRegions': <Object?>[
        for (final item in regions.take(maxRegions))
          if (item is Map) _compactObservationScrollRegion(item),
      ],
      if (regions.length > maxRegions)
        'scrollRegionsOmitted': <String, Object?>{
          'count': regions.length - maxRegions,
          'recoverWith': 'where --verbose',
        },
      if (_isNonEmptyList(payload['panes'])) 'panes': payload['panes'],
      if (payload['coordinateFrame'] is Map)
        'coordinateFrame': _compactObservationCoordinateFrame(
          payload['coordinateFrame'] as Map,
        ),
      if (payload['scope'] is Map) 'scope': payload['scope'],
      if (_isNonEmptyList(payload['limitations']))
        'limitations': payload['limitations'],
      if (payload['observationEffects'] != null)
        'observationEffects': payload['observationEffects'],
      if (payload['payloadBounds'] != null)
        'helperPayloadBounds': payload['payloadBounds'],
      if (result['timings'] != null) 'timings': result['timings'],
      if (result['warnings'] != null) 'warnings': result['warnings'],
      if (result['helperProtocol'] != null)
        'helperProtocol': result['helperProtocol'],
      if (result['protocolMismatch'] != null)
        'protocolMismatch': result['protocolMismatch'],
      if (_isNonEmptyList(result['recentErrors']))
        'recentErrors': _compactObservationSignals(
          result['recentErrors'] as List,
        ),
      if (_isNonEmptyList(result['recentLogSignals']))
        'recentLogSignals': _lastItems(result['recentLogSignals'] as List, 3),
      if (result['logCursor'] != null) 'logCursor': result['logCursor'],
    };
    return _nestCompactObservation(compact);
  }

  Map<String, dynamic> _nestCompactObservation(Map<String, dynamic> compact) {
    const envelopeKeys = <String>{
      'ok',
      'schemaVersion',
      'protocolVersion',
      'minSupportedProtocolVersion',
      'maxSupportedProtocolVersion',
      'capabilities',
      'capabilitySource',
      'commandId',
      'runId',
      'runtimeInstanceId',
      'stateGeneration',
      'stateDigest',
      'snapshotId',
      'identityStatus',
      'errorCursor',
      'errorsSinceCursor',
      'structuredError',
      'transport',
      'dispatch',
      'observation',
      'postcondition',
      'runtimeHealth',
      'runtimeHealthScope',
      'activeBlockingSignals',
      'idempotency',
      'idempotencyKeyDigest',
      'idempotencyKeySource',
      'idempotencyKey',
      'idempotencyScope',
      'idempotencyScopeKey',
      'expectedStateGeneration',
      'deadlineEpochMs',
      'reconciledAfterTimeout',
      'beforeStateGeneration',
      'beforeSnapshotId',
      'afterStateGeneration',
      'afterSnapshotId',
      'error',
      'evidence',
      'timings',
      'warnings',
      'helperProtocol',
      'protocolMismatch',
      'logCursor',
    };
    return <String, dynamic>{
      for (final entry in compact.entries)
        if (envelopeKeys.contains(entry.key)) entry.key: entry.value,
      'result': <String, Object?>{
        for (final entry in compact.entries)
          if (!envelopeKeys.contains(entry.key)) entry.key: entry.value,
      },
    };
  }

  Map<String, dynamic> _observationPayload(Map<String, dynamic> result) {
    final nested = result['result'];
    if (nested is! Map) return result;
    return <String, dynamic>{
      for (final entry in nested.entries) entry.key.toString(): entry.value,
      for (final entry in result.entries)
        if (entry.key != 'result') entry.key: entry.value,
    };
  }

  Map<String, Object?> _compactObservationViewport(Map viewport) =>
      <String, Object?>{
        for (final key in const <String>[
          'available',
          'orientation',
          'logicalSize',
          'devicePixelRatio',
        ])
          if (viewport.containsKey(key)) key: viewport[key],
      };

  Map<String, Object?> _compactObservationCoordinateFrame(Map frame) =>
      <String, Object?>{
        for (final key in const <String>[
          'primarySpace',
          'origin',
          'xDirection',
          'yDirection',
          'logicalViewport',
          'devicePixelRatio',
        ])
          if (frame.containsKey(key)) key: frame[key],
      };

  Map<String, Object?> _compactObservationPerception(Map perception) {
    final limitations = perception['limitations'];
    final kinds = <String>{
      if (limitations is List)
        for (final item in limitations)
          if (item is Map && item['kind']?.toString().isNotEmpty == true)
            item['kind'].toString(),
      if (perception['limitationKinds'] is List)
        for (final item in perception['limitationKinds'] as List)
          if (item.toString().isNotEmpty) item.toString(),
    }.toList()..sort();
    final capture = perception['captureBackend'];
    return <String, Object?>{
      for (final key in const <String>[
        'observationKind',
        'pixelEvidence',
        'visualStatus',
        'degradedElementCount',
        'recoverWith',
      ])
        if (perception.containsKey(key)) key: perception[key],
      if (capture is Map)
        'captureBackend': <String, Object?>{
          for (final key in const <String>['status', 'backend', 'reason'])
            if (capture.containsKey(key)) key: capture[key],
        },
      'limitationCount':
          perception['limitationCount'] ??
          (limitations is List ? limitations.length : 0),
      if (kinds.isNotEmpty) 'limitationKinds': kinds.take(8).toList(),
      if (kinds.length > 8) 'limitationKindsOmitted': kinds.length - 8,
      if (limitations is List && limitations.isNotEmpty)
        'recoverWith': 'inspect --sections perception',
    };
  }

  Map<String, Object?> _compactObservationScrollRegion(Map region) =>
      <String, Object?>{
        for (final key in const <String>[
          'id',
          'scopedId',
          'parentId',
          'nestingDepth',
          'axis',
          'axisDirection',
          'logicalBounds',
          'positionAvailable',
          'metricsAvailable',
          'pixels',
          'minScrollExtent',
          'maxScrollExtent',
          'approximateNormalizedPosition',
          'atStart',
          'atEnd',
          'canScroll',
        ])
          if (region.containsKey(key)) key: region[key],
      };

  Map<String, Object?> _compactBriefObservationScrollRegion(Map region) =>
      <String, Object?>{
        for (final key in const <String>[
          'id',
          'scopedId',
          'parentId',
          'nestingDepth',
          'axis',
          'axisDirection',
          'positionAvailable',
          'metricsAvailable',
          'atStart',
          'atEnd',
          'canScroll',
        ])
          if (region.containsKey(key)) key: region[key],
      };

  List<Object?> _compactObservationSignals(List signals) {
    final blocking = <Object?>[];
    final other = <Object?>[];
    for (final signal in signals) {
      final target = signal is Map && signal['blocking'] == true
          ? blocking
          : other;
      target.add(signal is Map ? _compactObservationSignal(signal) : signal);
    }
    return <Object?>[...blocking, ...other.reversed.take(4).toList().reversed];
  }

  Map<String, Object?> _compactObservationSignal(Map signal) =>
      <String, Object?>{
        for (final key in const <String>[
          'cursor',
          'type',
          'severity',
          'blocking',
          'freshness',
          'source',
          'code',
        ])
          if (signal.containsKey(key)) key: signal[key],
        if (signal['message'] != null)
          'message': _compactObservationString(signal['message'].toString()),
      };

  String _compactObservationString(String value) {
    const limit = 280;
    return value.length <= limit ? value : '${value.substring(0, limit)}…';
  }

  List<Map<String, Object?>> _workflowHints() {
    if (_reuseVmConnection) return const [];
    final actionCount = _readSessionActions().length;
    if (actionCount < 3) return const [];
    if (!_claimWorkflowHint('automatic_persistent_transport')) return const [];
    return [
      {
        'code': 'automatic_persistent_transport',
        'actionCount': actionCount,
        'message':
            'Scout is automatically starting an expiring persistent transport for faster follow-up commands.',
      },
    ];
  }

  bool _claimWorkflowHint(String code) {
    final meta = _readSessionMeta() ?? <String, dynamic>{};
    final emitted = (meta['emittedWorkflowHints'] is List)
        ? List<String>.from(meta['emittedWorkflowHints'] as List)
        : <String>[];
    if (emitted.contains(code)) return false;
    emitted.add(code);
    _writeSessionMeta({...meta, 'emittedWorkflowHints': emitted});
    return true;
  }

  bool _claimSessionNotice(String code) {
    final meta = _readSessionMeta() ?? <String, dynamic>{};
    final emitted = (meta['emittedNotices'] is List)
        ? List<String>.from(meta['emittedNotices'] as List)
        : <String>[];
    if (emitted.contains(code)) return false;
    emitted.add(code);
    _writeSessionMeta({...meta, 'emittedNotices': emitted});
    return true;
  }

  bool _isNonEmptyList(Object? value) => value is List && value.isNotEmpty;

  Map<String, Object?> _compactNode(Map<String, dynamic> node) {
    return {
      'id': node['id'],
      if (node['label'] != null) 'label': node['label'],
      if (node['kind'] != null) 'kind': node['kind'],
      if (node['enabled'] != null) 'enabled': node['enabled'],
    };
  }

  Map<String, Object?> _compactSummary(Map<String, dynamic> summary) {
    return {
      if (summary['screen'] != null) 'screen': summary['screen'],
      if (summary['screenEvidence'] is Map)
        'screenEvidence': summary['screenEvidence'],
      if (summary['activeSurface'] is Map)
        'activeSurface': _compactActiveSurface(summary['activeSurface'] as Map),
      if (summary['routeGuess'] != null) 'routeGuess': summary['routeGuess'],
      if (summary['viewSignature'] != null)
        'viewSignature': summary['viewSignature'],
      if (summary['snapshotId'] != null) 'snapshotId': summary['snapshotId'],
      if (summary['visibleTextHash'] != null)
        'visibleTextHash': summary['visibleTextHash'],
      if (summary['idle'] != null) 'idle': summary['idle'],
      if (summary['perception'] is Map)
        'perception': _compactPerception(summary['perception'] as Map),
      if (summary['fieldValues'] != null) 'fieldValues': summary['fieldValues'],
      if (summary['degradedNodes'] != null)
        'degradedNodes': summary['degradedNodes'],
    };
  }

  Map<String, Object?> _compactPerception(Map perception) {
    final text = perception['text'];
    final semantics = perception['semantics'];
    return {
      if (text is Map && text['source'] != null) 'textSource': text['source'],
      if (semantics is Map && semantics['usedForLabels'] != null)
        'semanticsUsed': semantics['usedForLabels'],
    };
  }

  Map<String, Object?> _compactActiveSurface(Map surface) => {
    if (surface['kind'] != null) 'kind': surface['kind'],
    if (surface['label'] != null) 'label': surface['label'],
    if (surface['screen'] != null) 'screen': surface['screen'],
    if (surface['source'] != null) 'source': surface['source'],
    if (surface['heuristicScore'] != null)
      'heuristicScore': surface['heuristicScore'],
    if (surface['scoreKind'] != null) 'scoreKind': surface['scoreKind'],
    if (surface['instance'] != null) 'instance': surface['instance'],
    if (surface['input'] != null) 'input': surface['input'],
  };

  Map<String, Object?> _compactDelta(Map delta) {
    const listKeys = {
      'newText',
      'removedText',
      'changedText',
      'newFields',
      'removedFields',
      'changedFields',
      'newValidationMessages',
      'validationCandidates',
      'changedGeometry',
      'newInteractables',
      'removedInteractables',
      'controlStateChanges',
      'changedRegions',
    };
    final compact = <String, Object?>{};
    for (final entry in delta.entries) {
      final key = entry.key.toString();
      final value = entry.value;
      if (listKeys.contains(key)) {
        if (value is List && value.isNotEmpty) {
          compact[key] = _firstItems(value, 12);
          if (value.length > 12) compact['${key}Omitted'] = value.length - 12;
        }
        continue;
      }
      if (key == 'scroll' && value is Map) {
        const scrollLists = {'newRegions', 'removedRegions', 'changedRegions'};
        compact[key] = <String, Object?>{
          for (final entry in value.entries)
            entry.key.toString():
                scrollLists.contains(entry.key) && entry.value is List
                ? _firstItems(entry.value as List, 12)
                : entry.value,
          for (final entry in value.entries)
            if (scrollLists.contains(entry.key) &&
                entry.value is List &&
                (entry.value as List).length > 12)
              '${entry.key}Omitted': (entry.value as List).length - 12,
        };
        continue;
      }
      if (value == true || (value != null && value != false)) {
        compact[key] = value;
      }
    }
    return compact;
  }

  List<Object?> _lastItems(List<dynamic> items, int count) {
    if (items.length <= count) return List<Object?>.from(items);
    return items.sublist(items.length - count);
  }

  List<Object?> _firstItems(List<dynamic> items, int count) {
    if (items.length <= count) return List<Object?>.from(items);
    return items.take(count).toList(growable: false);
  }

  Future<Map<String, dynamic>> _call(
    String method, [
    Map<String, String> params = const {},
    Duration? callTimeout,
    String? captureOutput,
  ]) async {
    final connectionTiming = _CliConnectPhaseTiming();
    final result = await _callWithConnectionTiming(
      method,
      params,
      callTimeout,
      connectionTiming,
      captureOutput,
    );
    return _withConnectionPhaseTiming(result, connectionTiming);
  }

  Future<Map<String, dynamic>> _callWithConnectionTiming(
    String method,
    Map<String, String> params,
    Duration? callTimeout,
    _CliConnectPhaseTiming connectionTiming,
    String? captureOutput,
  ) async {
    final mutating = _isMutatingExtension(method, params);
    final preTransport = mutating
        ? _inspectReceiptBeforeTransport(method: method, businessParams: params)
        : null;
    final immediateReceiptOutcome = preTransport?.immediate;
    if (immediateReceiptOutcome != null) {
      connectionTiming.unavailable(
        'durable_receipt_replay_skipped_vm_connection',
      );
      return immediateReceiptOutcome;
    }
    final uncertainReceiptInvocation = preTransport?.uncertainInvocation;
    final uri = _readVmUri();
    if (uri == null || uri.isEmpty) {
      connectionTiming.unavailable('vm_service_uri_unavailable');
      if (uncertainReceiptInvocation != null) {
        return _idempotencyReconciliationUnavailable(
          uncertainReceiptInvocation,
          connectionStage: 'session_uri_lookup',
        );
      }
      return _notDispatchedProtocolFailure(
        code: 'not_attached',
        message:
            'Save the local VM-service URL in an owner-only 0600 file, then '
            'run flutter-scout attach --debug-url-file <path>.',
        method: method,
        runId: _currentRunIdFromSession(),
        transport: 'failed',
        details: <String, Object?>{
          'connectionStage': 'session_uri_lookup',
          'mutationIntent': mutating,
        },
      );
    }
    // In batch mode one WebSocket serves every step; per-call connect/dispose
    // is pure overhead (and a timing gap the UI can drift through).
    final reuse = _reuseVmConnection;
    late final VmService service;
    if (reuse && _cachedVmService != null && _cachedVmUri == uri) {
      connectionTiming.begin(reused: true, connection: 'cached_vm_service');
      service = _cachedVmService!;
      connectionTiming.complete(outcome: 'reused');
    } else {
      connectionTiming.begin(reused: false, connection: 'new_vm_service');
      try {
        service = await _connect(uri);
        connectionTiming.complete(outcome: 'connected');
      } catch (error) {
        connectionTiming.complete(outcome: 'failed');
        if (reuse) await _disposeCachedVmService();
        if (uncertainReceiptInvocation != null) {
          return _idempotencyReconciliationUnavailable(
            uncertainReceiptInvocation,
            connectionStage: 'initial_connect',
            cause: error,
          );
        }
        return _notDispatchedProtocolFailure(
          code: 'vm_service_connection_failed',
          message:
              'Flutter Scout could not establish the bounded VM-service connection. Nothing was dispatched.',
          method: method,
          runId: _currentRunIdFromSession(),
          transport: 'failed',
          details: <String, Object?>{
            'connectionStage': 'initial_connect',
            'mutationIntent': mutating,
            'failureType': error.runtimeType.toString(),
          },
        );
      }
      if (reuse) {
        await _disposeCachedVmService();
        _cachedVmService = service;
        _cachedVmUri = uri;
      }
    }
    final timeout = callTimeout ?? const Duration(seconds: 20);
    _MutationInvocation? mutation;
    try {
      final isolateId = await _findMainIsolate(service);
      Map<String, String> effectiveParams;
      if (mutating) {
        final prepared = await _prepareMutationInvocation(
          service: service,
          isolateId: isolateId,
          method: method,
          params: params,
          actionTimeout: timeout,
          connectionPhase: connectionTiming.phaseRecord,
        );
        final preflightFailure = prepared.failure;
        if (preflightFailure != null) {
          if (uncertainReceiptInvocation != null &&
              preflightFailure['dispatch'] != 'dispatch_outcome_unknown') {
            return _idempotencyReconciliationUnavailable(
              uncertainReceiptInvocation,
              connectionStage: 'protocol_preflight',
            );
          }
          return preflightFailure;
        }
        final replay = prepared.replay;
        if (replay != null) return replay;
        mutation = prepared.invocation!;
        effectiveParams = mutation.params;
      } else {
        effectiveParams = _withReadEnvelope(params);
      }

      Map<String, dynamic> result;
      var reconciledAfterTimeout = false;
      try {
        result = await _invokeServiceExtension(
          service: service,
          isolateId: isolateId,
          method: method,
          params: effectiveParams,
          timeout: timeout,
        );
      } on TimeoutException {
        final invocation = mutation;
        if (invocation == null) rethrow;
        // Reconcile only with the exact same idempotency key and fingerprint.
        // If the first request reached this runtime, the helper returns the
        // original future/result. If it did not, its expired deadline prevents
        // a late dispatch. A fresh key is never generated here.
        try {
          result = await _invokeServiceExtension(
            service: service,
            isolateId: isolateId,
            method: method,
            params: invocation.params,
            timeout: const Duration(seconds: 2),
          );
          reconciledAfterTimeout = true;
        } catch (_) {
          return _closeDurableMutationOutcome(
            invocation,
            _mutationTimeoutFailure(invocation),
          );
        }
      } on RPCError catch (error) {
        if (_looksLikeMissingScoutExtension(error)) {
          throw const ScoutCliException(
            'flutter_scout_helper_not_registered',
            'VM service is reachable, but ext.flutter_scout is not registered. '
                'Add flutter_scout_helper and call '
                'FlutterScoutBinding.ensureInitialized() before runApp(), or '
                'FlutterScoutHelper.ensureRegistered() after an existing debug '
                'binding is initialized.',
          );
        }
        final invocation = mutation;
        if (invocation != null) {
          return _closeDurableMutationOutcome(
            invocation,
            _unknownDispatchProtocolFailure(
              code: 'mutation_transport_error',
              message:
                  'The VM service failed after the mutation request may have been dispatched. Scout will not retry with a new identity.',
              invocation: invocation,
              transport: 'failed',
              details: <String, Object?>{
                'rpcErrorCode': error.code,
                'rpcErrorMessage': error.message,
              },
            ),
          );
        }
        rethrow;
      }

      final invocation = mutation;
      if (invocation == null) return result;
      final identityFailure = _validateMutationResponse(result, invocation);
      if (identityFailure != null) {
        return _closeDurableMutationOutcome(invocation, identityFailure);
      }
      return _closeDurableMutationOutcome(
        invocation,
        _materializeActionCapture(
          _withClosedMutationOutcome(
            result,
            invocation,
            reconciledAfterTimeout: reconciledAfterTimeout,
          ),
          captureOutput,
        ),
      );
    } on RPCError catch (error) {
      if (_looksLikeMissingScoutExtension(error)) {
        if (uncertainReceiptInvocation != null) {
          return _idempotencyReconciliationUnavailable(
            uncertainReceiptInvocation,
            connectionStage: 'protocol_preflight',
            cause: error,
          );
        }
        throw const ScoutCliException(
          'flutter_scout_helper_not_registered',
          'VM service is reachable, but ext.flutter_scout is not registered. '
              'Add flutter_scout_helper and call '
              'FlutterScoutBinding.ensureInitialized() before runApp(), or '
              'FlutterScoutHelper.ensureRegistered() after an existing debug '
              'binding is initialized.',
        );
      }
      final invocation = mutation;
      if (invocation != null) {
        return _closeDurableMutationOutcome(
          invocation,
          _unknownDispatchProtocolFailure(
            code: 'mutation_transport_error',
            message:
                'The VM service failed after the mutation request may have been dispatched. Scout will not retry with a new identity.',
            invocation: invocation,
            transport: 'failed',
            details: <String, Object?>{
              'rpcErrorCode': error.code,
              'rpcErrorMessage': error.message,
            },
          ),
        );
      }
      if (mutating) {
        if (uncertainReceiptInvocation != null) {
          return _idempotencyReconciliationUnavailable(
            uncertainReceiptInvocation,
            connectionStage: 'protocol_preflight',
            cause: error,
          );
        }
        return _notDispatchedProtocolFailure(
          code: 'protocol_preflight_transport_error',
          message:
              'The VM service failed during mutation preflight. Nothing was dispatched.',
          method: method,
          runId: _currentRunIdFromSession(),
          transport: 'failed',
          details: <String, Object?>{
            'rpcErrorCode': error.code,
            'rpcErrorMessage': error.message,
          },
        );
      }
      rethrow;
    } catch (error) {
      // A failed call over a cached connection may mean the socket is dead;
      // drop it so the next step reconnects fresh.
      if (reuse) await _disposeCachedVmService();
      final invocation = mutation;
      if (invocation != null) {
        return _closeDurableMutationOutcome(
          invocation,
          _unknownDispatchProtocolFailure(
            code: 'mutation_transport_error',
            message:
                'The mutation call failed after dispatch may have occurred. Scout will not retry with a new identity.',
            invocation: invocation,
            transport: 'failed',
            details: <String, Object?>{
              'failureType': error.runtimeType.toString(),
            },
          ),
        );
      }
      if (mutating) {
        if (uncertainReceiptInvocation != null) {
          return _idempotencyReconciliationUnavailable(
            uncertainReceiptInvocation,
            connectionStage: 'protocol_preflight',
            cause: error,
          );
        }
        return _notDispatchedProtocolFailure(
          code: 'protocol_preflight_transport_error',
          message:
              'Mutation preflight failed before a request identity was dispatched.',
          method: method,
          runId: _currentRunIdFromSession(),
          transport: 'failed',
          details: <String, Object?>{
            'failureType': error.runtimeType.toString(),
          },
        );
      }
      rethrow;
    } finally {
      if (!reuse) await service.dispose();
    }
  }

  Future<Map<String, dynamic>> _hotUpdate({
    required String action,
    required ProcessSignal signal,
    required bool fullRestart,
  }) => _runDurableLocalMutation(
    method: 'process.flutter.$action',
    businessParams: <String, String>{
      'action': action,
      'signal': signal.toString(),
      'fullRestart': '$fullRestart',
    },
    dispatch: () =>
        FlutterScoutCli.debugHotUpdateDispatchOverride?.call(this, action) ??
        _performHotUpdate(
          action: action,
          signal: signal,
          fullRestart: fullRestart,
        ),
    classifyDispatch: _classifyHotUpdateDispatch,
  );

  String _classifyHotUpdateDispatch(Map<String, dynamic> result) {
    final existing = result['dispatch']?.toString();
    if (existing == 'dispatched' ||
        existing == 'not_dispatched' ||
        existing == 'dispatch_outcome_unknown') {
      return existing!;
    }
    final error = result['error'];
    final code = error is Map ? error['code']?.toString() : null;
    if (code == 'not_attached' ||
        code == 'hot_reload_unavailable_owner_exited' ||
        code == 'hot_restart_unavailable' ||
        (code?.endsWith('_signal_failed') ?? false)) {
      return 'not_dispatched';
    }
    if (code == 'vm_reload_unavailable') {
      return 'dispatch_outcome_unknown';
    }
    return 'dispatched';
  }

  Future<Map<String, dynamic>> _performHotUpdate({
    required String action,
    required ProcessSignal signal,
    required bool fullRestart,
  }) async {
    final started = DateTime.now();
    final before = await _tryInspect();
    final beforeRuntimeInstanceId = before?['runtimeInstanceId']?.toString();

    Map<String, dynamic> closeNativeHotUpdateTimings(Map<String, dynamic> raw) {
      var timed = <String, dynamic>{
        for (final entry in raw.entries)
          if (!entry.key.startsWith('_phase')) entry.key: entry.value,
        // Every outcome carries the same compact timing shape, with null for
        // a stage the update never reached.
        if (raw['timing'] is! Map)
          'timing': _hotUpdateTiming(
            ackMs: null,
            postAckStableMs: null,
            totalMs: DateTime.now().difference(started).inMilliseconds,
          ),
      };
      timed = _withPreflightPhaseTimings(timed, before?['timings']);
      // `_waitForInspectAfterHotUpdate` owns its nested reconnect/snapshot
      // probes as settle work. Do not also aggregate the returned inspect's
      // phases here or those intervals would overlap `settle`.
      final extraConnectMs = raw['_phaseConnectMs'];
      if (extraConnectMs is int) {
        timed = _withMeasuredPhase(
          timed,
          phase: 'connect',
          elapsedMs: _phaseElapsedMs(timed, 'connect') + extraConnectMs,
          owner: 'cli',
          scope: 'sequential helper and native VM-service connections',
        );
      }
      for (final phase in const <String>[
        'dispatch',
        'settle',
        'delta',
        'logs',
      ]) {
        final elapsedMs =
            raw['_phase${phase[0].toUpperCase()}${phase.substring(1)}Ms'];
        if (elapsedMs is int) {
          timed = _withMeasuredPhase(
            timed,
            phase: phase,
            elapsedMs: _phaseElapsedMs(timed, phase) + elapsedMs,
            owner: phase == 'dispatch' || phase == 'logs'
                ? 'cli'
                : 'helper_and_cli',
            scope: switch (phase) {
              'dispatch' => 'native Flutter hot-update dispatch',
              'settle' =>
                'post-dispatch helper availability and semantic settling',
              'delta' =>
                'post-settle source verification and factual delta construction',
              'logs' => 'bounded Flutter-tool acknowledgement log collection',
              _ => 'native Flutter hot-update phase',
            },
          );
        } else {
          timed = _withUnavailablePhase(
            timed,
            phase: phase,
            owner: phase == 'dispatch' || phase == 'logs' ? 'cli' : 'helper',
            reason: raw['dispatch'] == 'not_dispatched'
                ? 'not_applicable:native_hot_update_not_dispatched'
                : 'native_hot_update_phase_not_reached_before_response',
          );
        }
      }
      return _withUnavailablePhase(
        timed,
        phase: 'match',
        owner: 'cli',
        reason: 'not_applicable:native_hot_update_has_no_widget_selector',
      );
    }

    final logCursor = _currentLogCursor();
    final pid = _readPid();
    final sessionMeta = _readSessionMeta();
    if (pid != null && await _matchesOwnedFlutterRun(pid, sessionMeta)) {
      // A previous acknowledgement timeout may have completed since. Report it
      // before signalling again, because Flutter ignores a signal while busy
      // and its late acknowledgement would otherwise look like this one's.
      final previousHotUpdate = _reconcilePendingHotUpdateAcknowledgement();
      final previousStillPending =
          previousHotUpdate?['status'] == 'still_pending';
      final dispatchStopwatch = Stopwatch()..start();
      final sent = Process.killPid(pid, signal);
      dispatchStopwatch.stop();
      if (!sent) {
        return closeNativeHotUpdateTimings(<String, dynamic>{
          'ok': false,
          'action': action,
          'error': {
            'code': '${action}_signal_failed',
            'message': 'Could not send ${signal.toString()} to pid $pid.',
          },
          'fullRebuildRequired': false,
          'appReachable': before != null,
          'previousHotUpdate': ?previousHotUpdate,
          'dispatch': 'not_dispatched',
          '_phaseDispatchMs': dispatchStopwatch.elapsedMilliseconds,
        });
      }
      final signaledAt = DateTime.now();
      // Sampled concurrently so the success path pays nothing for it. Only an
      // acknowledgement timeout awaits it, to tell a busy tool from a hung one.
      final cpuAtSignal = _processTreeCpuSeconds(pid);
      final logsStopwatch = Stopwatch()..start();
      final acknowledgement = await _waitForHotUpdateAcknowledgement(
        action: action,
        sinceCursor: logCursor,
        timeout: _hotUpdateAcknowledgementTimeout(action),
        toolCpuSeconds: () => _processTreeCpuSeconds(pid),
        cpuAtSignal: cpuAtSignal,
      );
      logsStopwatch.stop();
      final ackMs = DateTime.now().difference(started).inMilliseconds;
      if (acknowledgement['ok'] != true) {
        final settleStopwatch = Stopwatch()..start();
        final afterFailure = await _tryInspect();
        settleStopwatch.stop();
        final rejected = acknowledgement['rejected'] == true;
        final Map<String, Object?> error;
        if (rejected) {
          error = _hotUpdateRejectedError(
            action: action,
            acknowledgement: acknowledgement,
          );
        } else {
          final toolAlive = await _matchesOwnedFlutterRun(pid, sessionMeta);
          final runtimeAfter = afterFailure?['runtimeInstanceId']?.toString();
          error = <String, Object?>{
            'code': '${action}_ack_timeout',
            ..._hotUpdateAckTimeoutDiagnosis(
              action: action,
              pid: pid,
              toolAlive: toolAlive,
              processState: toolAlive ? await _processState(pid) : null,
              cpuSecondsSinceSignal: _cpuDelta(
                await cpuAtSignal,
                toolAlive ? await _processTreeCpuSeconds(pid) : null,
              ),
              acknowledgement: acknowledgement,
              secondsSinceSignal: DateTime.now()
                  .difference(signaledAt)
                  .inSeconds,
              runtimeReplaced:
                  fullRestart &&
                  beforeRuntimeInstanceId != null &&
                  runtimeAfter != null &&
                  runtimeAfter != beforeRuntimeInstanceId,
              previousStillPending: previousStillPending,
            ),
          };
        }
        final elapsedMs = DateTime.now().difference(started).inMilliseconds;
        return closeNativeHotUpdateTimings(<String, dynamic>{
          'ok': false,
          'action': action,
          'method': fullRestart ? 'sigusr2_hot_restart' : 'sigusr1_hot_reload',
          'pid': pid,
          'appReachable': afterFailure != null,
          'elapsedMs': elapsedMs,
          'timing': _hotUpdateTiming(
            ackMs: ackMs,
            postAckStableMs: null,
            totalMs: elapsedMs,
          ),
          'acknowledgement': _publicHotUpdateAcknowledgement(acknowledgement),
          'previousHotUpdate': ?previousHotUpdate,
          'error': error,
          'dispatch': 'dispatched',
          '_phaseDispatchMs': dispatchStopwatch.elapsedMilliseconds,
          '_phaseLogsMs': logsStopwatch.elapsedMilliseconds,
          '_phaseSettleMs': settleStopwatch.elapsedMilliseconds,
        });
      }
      final settleStopwatch = Stopwatch()..start();
      // A hot reload's loaded sources are final once Flutter acknowledges it,
      // so verify them while the helper settles. A restart must first prove
      // the new runtime exists, so it verifies afterwards.
      final verificationStopwatch = Stopwatch()..start();
      final concurrentVerification = fullRestart
          ? null
          : _verifyLoadedDartSources()
                // Never leave an unobserved error while the settle runs.
                .catchError(
                  (Object error) => <String, Object?>{
                    'status': 'unavailable',
                    'reason': error.toString(),
                  },
                )
                .whenComplete(verificationStopwatch.stop);
      final observation = await _waitForInspectAfterHotUpdate(
        timeout: _postHotUpdateInspectionTimeout,
        previousRuntimeInstanceId: beforeRuntimeInstanceId,
        requireNewRuntime: fullRestart,
      );
      settleStopwatch.stop();
      final postAckStableMs = settleStopwatch.elapsedMilliseconds;
      final after = observation?.after;
      final deltaStopwatch = Stopwatch()..start();
      if (fullRestart) verificationStopwatch.reset();
      final sourceVerification =
          await (concurrentVerification ??
              _verifyLoadedDartSources().whenComplete(
                verificationStopwatch.stop,
              ));
      final sourceMismatch = sourceVerification['status'] == 'mismatch';
      final delta = _inspectDelta(before, after);
      deltaStopwatch.stop();
      final elapsedMs = DateTime.now().difference(started).inMilliseconds;
      final stability = observation?.stability;
      return closeNativeHotUpdateTimings(<String, dynamic>{
        'ok': after != null && !sourceMismatch,
        'action': action,
        'method': fullRestart ? 'sigusr2_hot_restart' : 'sigusr1_hot_reload',
        'pid': pid,
        'stable': stability?['state'] == 'stable',
        'stability': ?stability,
        'result': _inspectChanged(before, after) ? 'changed' : 'unchanged',
        'elapsedMs': elapsedMs,
        'timing': _hotUpdateTiming(
          ackMs: ackMs,
          postAckStableMs: postAckStableMs,
          totalMs: elapsedMs,
          sourceVerificationMs: verificationStopwatch.elapsedMilliseconds,
          flutterReportedMs: _flutterReportedHotUpdateMs(
            acknowledgement['message']?.toString(),
          ),
          stabilityObservation: stability == null
              ? 'unavailable'
              : stability['state']?.toString(),
        ),
        'acknowledgement': _publicHotUpdateAcknowledgement(acknowledgement),
        'previousHotUpdate': ?previousHotUpdate,
        if (previousStillPending) 'acknowledgementMayBelongToPrevious': true,
        'sourceVerification': sourceVerification,
        'before': before,
        'after': after,
        'delta': delta,
        'recentErrors': after?['recentErrors'] ?? const <Object?>[],
        if (after == null)
          'error': {
            'code': '${action}_timeout',
            'message': 'Timed out waiting for Flutter Scout after $action.',
          },
        if (sourceMismatch)
          'error': _hotUpdateSourceMismatchError(action, sourceVerification),
        if (after == null)
          'nextBestActions': [
            'Run flutter-scout status',
            'Run flutter-scout inspect',
            'If the app is not reachable, run flutter-scout launch --device <sim-id> --project <path>',
          ],
        'dispatch': 'dispatched',
        '_phaseDispatchMs': dispatchStopwatch.elapsedMilliseconds,
        '_phaseLogsMs': logsStopwatch.elapsedMilliseconds,
        '_phaseSettleMs': settleStopwatch.elapsedMilliseconds,
        '_phaseDeltaMs': deltaStopwatch.elapsedMilliseconds,
      });
    }
    if (!fullRestart) {
      final ownershipLossReason = _readSessionMeta()?['ownershipLossReason']
          ?.toString();
      if (ownershipLossReason == 'owner_process_exited') {
        return closeNativeHotUpdateTimings(<String, dynamic>{
          'ok': false,
          'action': action,
          'method': 'unavailable_after_owner_process_exit',
          'freshLaunchRequired': true,
          'appReachable': before != null,
          'state': 'running_app_without_flutter_tool_owner',
          'error': {
            'code': 'hot_reload_unavailable_owner_exited',
            'message':
                'The original Scout-owned Flutter runner exited. The app is still inspectable, but it can no longer compile Dart edits for hot reload.',
          },
          'nextBestActions': [
            'Keep using inspect and actions against the currently running app when previous code is sufficient',
            'Use flutter-scout launch --replace --device <sim-id> --project <path> when a fresh Scout-owned run is acceptable',
          ],
          'dispatch': 'not_dispatched',
        });
      }
      return closeNativeHotUpdateTimings(
        await _vmServiceReload(started: started, before: before),
      );
    }

    return closeNativeHotUpdateTimings(<String, dynamic>{
      'ok': false,
      'action': action,
      'method': 'unavailable_without_scout_owned_flutter_run',
      'fullRebuildRequired': false,
      'attachOnly': true,
      'vmServiceUri': _readVmUri(),
      'vmServiceListenerPid': _readVmUri() == null
          ? null
          : await _pidForListeningVmPort(_readVmUri()!),
      'error': {
        'code': 'hot_restart_unavailable',
        'message':
            'Hot restart requires a Scout-owned flutter run process. Attach-only sessions can inspect and act, but cannot restart the Flutter tool process.',
      },
      'nextBestActions': [
        'Use the owning Flutter terminal or IDE debug session to hot restart this attached app',
        'Run flutter-scout reload for Dart-only changes that can be applied through the VM service',
        'If reload is rejected, relaunch from the owning terminal or start a Scout-owned run with flutter-scout ensure --device <sim-id> --project <path>',
      ],
      'dispatch': 'not_dispatched',
    });
  }

  Future<Map<String, dynamic>> _vmServiceReload({
    required DateTime started,
    required Map<String, dynamic>? before,
  }) async {
    final uri = _readVmUri();
    if (uri == null || uri.isEmpty) {
      return {
        'ok': false,
        'action': 'reload',
        'method': 'vm_service_reload_sources',
        'error': {
          'code': 'not_attached',
          'message': 'Run flutter-scout attach or launch first.',
        },
        'dispatch': 'not_dispatched',
      };
    }
    Stopwatch? connectStopwatch;
    Stopwatch? dispatchStopwatch;
    try {
      connectStopwatch = Stopwatch()..start();
      final service = await _connect(uri);
      connectStopwatch.stop();
      try {
        final isolateId = await _findMainIsolate(service);
        dispatchStopwatch = Stopwatch()..start();
        final report = await service
            .reloadSources(isolateId, force: false, pause: false)
            .timeout(const Duration(seconds: 20));
        final reloadSucceeded = report.success == true;
        try {
          await service
              .callServiceExtension(
                'ext.flutter.reassemble',
                isolateId: isolateId,
              )
              .timeout(const Duration(seconds: 5));
        } catch (_) {
          // Some embedder/tool combinations reassemble as part of reloadSources.
        }
        dispatchStopwatch.stop();
        final ackMs = DateTime.now().difference(started).inMilliseconds;
        final settleStopwatch = Stopwatch()..start();
        final observation = await _waitForInspectAfterHotUpdate(
          timeout: _postHotUpdateInspectionTimeout,
        );
        settleStopwatch.stop();
        final after = observation?.after;
        final stability = observation?.stability;
        final deltaStopwatch = Stopwatch()..start();
        final sourceVerification = reloadSucceeded
            ? await _verifyLoadedDartSources(
                service: service,
                isolateId: isolateId,
              )
            : const <String, Object?>{'status': 'not_checked'};
        final sourceMismatch = sourceVerification['status'] == 'mismatch';
        final delta = _inspectDelta(before, after);
        deltaStopwatch.stop();
        final elapsedMs = DateTime.now().difference(started).inMilliseconds;
        final notices = _reloadReportNotices(report.json);
        return {
          'ok': reloadSucceeded && after != null && !sourceMismatch,
          'action': 'reload',
          'method': 'vm_service_reload_sources',
          'reloadReport': report.toJson(),
          'sourceVerification': sourceVerification,
          'appReachable': after != null,
          if (!reloadSucceeded)
            'state':
                'reload_rejected_running_app_still_available_with_previous_code',
          'stable': stability?['state'] == 'stable',
          'stability': ?stability,
          'result': !reloadSucceeded
              ? 'reload_rejected'
              : _inspectChanged(before, after)
              ? 'changed'
              : 'unchanged',
          'elapsedMs': elapsedMs,
          'timing': _hotUpdateTiming(
            ackMs: ackMs,
            postAckStableMs: settleStopwatch.elapsedMilliseconds,
            totalMs: elapsedMs,
            stabilityObservation: stability == null
                ? 'unavailable'
                : stability['state']?.toString(),
          ),
          'before': before,
          'after': after,
          'delta': delta,
          'recentErrors': after?['recentErrors'] ?? const <Object?>[],
          if (!reloadSucceeded)
            'error': {
              'code': 'reload_sources_failed',
              'message': notices.isEmpty
                  ? 'VM service reloadSources reported failure. The app remained inspectable, so it is likely still running the previous code.'
                  : 'VM service reloadSources rejected the reload: '
                        '${notices.join(' ')} The app is likely still running the previous code.',
              if (notices.isNotEmpty) 'reason': notices.join(' '),
            },
          if (after == null)
            'error': {
              'code': 'reload_inspect_timeout',
              'message': 'Reload completed but Flutter Scout did not respond.',
            },
          if (sourceMismatch)
            'error': _hotUpdateSourceMismatchError(
              'reload',
              sourceVerification,
            ),
          'dispatch': 'dispatched',
          '_phaseConnectMs': connectStopwatch.elapsedMilliseconds,
          '_phaseDispatchMs': dispatchStopwatch.elapsedMilliseconds,
          '_phaseSettleMs': settleStopwatch.elapsedMilliseconds,
          '_phaseDeltaMs': deltaStopwatch.elapsedMilliseconds,
        };
      } finally {
        await service.dispose();
      }
    } catch (error) {
      connectStopwatch?.stop();
      dispatchStopwatch?.stop();
      return {
        'ok': false,
        'action': 'reload',
        'method': 'vm_service_reload_sources',
        'fullRebuildRequired': false,
        'appReachable': await _tryInspect() != null,
        'error': {'code': 'vm_reload_unavailable', 'message': error.toString()},
        'dispatch': dispatchStopwatch == null
            ? 'not_dispatched'
            : 'dispatch_outcome_unknown',
        if (connectStopwatch != null)
          '_phaseConnectMs': connectStopwatch.elapsedMilliseconds,
        if (dispatchStopwatch != null)
          '_phaseDispatchMs': dispatchStopwatch.elapsedMilliseconds,
        'nextBestActions': [
          'Use the owning Flutter terminal or IDE debug session to hot reload this attached app',
          'Start the app with flutter-scout launch to enable signal-based reload/restart',
          'If Dart reload is rejected, relaunch after native, plugin, asset, or pubspec changes',
        ],
      };
    }
  }

  Future<Map<String, Object?>> _verifyLoadedDartSources({
    VmService? service,
    String? isolateId,
  }) async {
    final project = _readSessionMeta()?['project']?.toString();
    if (project == null ||
        project.isEmpty ||
        !Directory(project).existsSync()) {
      return const {'status': 'unavailable', 'reason': 'project_unknown'};
    }
    final changed = await _changedDartFiles(project);
    if (changed.isEmpty) {
      return const {'status': 'no_changes', 'files': <Object?>[]};
    }
    VmService? ownedService;
    try {
      final activeService = service ?? await _connect(_readVmUri()!);
      if (service == null) ownedService = activeService;
      final activeIsolateId =
          isolateId ?? await _findMainIsolate(activeService);
      final refs =
          (await activeService.getScripts(activeIsolateId)).scripts ??
          const <ScriptRef>[];
      final byUri = <String, ScriptRef>{
        for (final ref in refs)
          if (ref.uri != null) ref.uri!: ref,
      };
      final verified = <String>[];
      final mismatched = <String>[];
      final notLoaded = <String>[];
      final skipped = <String>[];
      for (final path in changed) {
        final relative = p.relative(path, from: project).replaceAll('\\', '/');
        if (FlutterScoutCli.isNonRuntimeDartPath(relative)) {
          // Test sources are never compiled into the running app, so counting
          // them as notLoaded downgraded every clean reload to
          // partially_verified and buried the sources that genuinely matter.
          skipped.add(relative);
          continue;
        }
        final candidates = <String>{
          Uri.file(path).toString(),
          ?_packageUriForDartPath(path),
        };
        ScriptRef? ref;
        for (final candidate in candidates) {
          ref ??= byUri[candidate];
        }
        if (ref == null) {
          notLoaded.add(relative);
          continue;
        }
        final object = await activeService.getObject(activeIsolateId, ref.id!);
        final vmSource = object is Script ? object.source : null;
        if (vmSource == null) {
          notLoaded.add(relative);
        } else if (_normalizeSource(vmSource) ==
            _normalizeSource(File(path).readAsStringSync())) {
          verified.add(relative);
        } else {
          mismatched.add(relative);
        }
      }
      return {
        'status': mismatched.isNotEmpty
            ? 'mismatch'
            : notLoaded.isNotEmpty
            ? 'partially_verified'
            : 'verified',
        'verified': verified,
        'mismatched': mismatched,
        'notLoaded': notLoaded,
        if (skipped.isNotEmpty) 'skipped': skipped,
      };
    } catch (error) {
      return {'status': 'unavailable', 'reason': error.toString()};
    } finally {
      await ownedService?.dispose();
    }
  }

  Future<List<String>> _changedDartFiles(String project) async {
    try {
      final rootResult = await Process.run('git', [
        '-C',
        project,
        'rev-parse',
        '--show-toplevel',
      ]);
      if (rootResult.exitCode != 0) return const [];
      final repositoryRoot = '${rootResult.stdout}'.trim();
      if (repositoryRoot.isEmpty) return const [];
      final result = await Process.run('git', [
        '-C',
        project,
        'status',
        '--porcelain',
        '--untracked-files=all',
      ]);
      if (result.exitCode != 0) return const [];
      final files = <String>[];
      for (final line in const LineSplitter().convert('${result.stdout}')) {
        if (line.length < 4) continue;
        var relative = line.substring(3).trim();
        if (relative.contains(' -> ')) {
          relative = relative.split(' -> ').last.trim();
        }
        if (!relative.endsWith('.dart')) continue;
        final path = p.normalize(p.join(repositoryRoot, relative));
        if (File(path).existsSync()) files.add(path);
      }
      return files;
    } catch (_) {
      return const [];
    }
  }

  String? _projectPackageName(String project) {
    final pubspec = File(p.join(project, 'pubspec.yaml'));
    if (!pubspec.existsSync()) return null;
    final match = RegExp(
      r'^name:\s*([a-zA-Z0-9_]+)\s*$',
      multiLine: true,
    ).firstMatch(pubspec.readAsStringSync());
    return match?.group(1);
  }

  String? _packageUriForDartPath(String path) {
    var directory = File(path).parent;
    while (directory.parent.path != directory.path) {
      final pubspec = File(p.join(directory.path, 'pubspec.yaml'));
      if (pubspec.existsSync()) {
        final packageName = _projectPackageName(directory.path);
        final relative = p
            .relative(path, from: directory.path)
            .replaceAll('\\', '/');
        if (packageName != null && relative.startsWith('lib/')) {
          return 'package:$packageName/${relative.substring(4)}';
        }
        return null;
      }
      directory = directory.parent;
    }
    return null;
  }

  String _normalizeSource(String value) =>
      value.replaceAll('\r\n', '\n').trimRight();

  Future<Map<String, dynamic>?> _tryInspect({Duration? callTimeout}) async {
    try {
      return await _call('ext.flutter_scout.inspect', const {}, callTimeout);
    } catch (_) {
      return null;
    }
  }

  Future<_PostHotUpdateObservation?> _waitForInspectAfterHotUpdate({
    required Duration timeout,
    String? previousRuntimeInstanceId,
    bool requireNewRuntime = false,
  }) => _waitForPostHotUpdateInspection(
    timeout: timeout,
    probeTimeout: _postHotUpdateInspectProbeTimeout,
    stableTimeout: _postHotUpdateWaitStableTimeout,
    retryDelay: _postHotUpdateInspectRetryDelay,
    previousRuntimeInstanceId: previousRuntimeInstanceId,
    requireNewRuntime: requireNewRuntime,
    inspect: (callTimeout) => _tryInspect(callTimeout: callTimeout),
    waitStable: (callTimeout) => _call('ext.flutter_scout.waitStable', {
      'timeoutMs': '${_postHotUpdateStabilityObservationBudget.inMilliseconds}',
    }, callTimeout),
  );

  /// Waits for Flutter to acknowledge a reload or restart. [timeout] is the
  /// quiet window: like launch's idle timeout, the wait goes on past it while
  /// the Flutter tool keeps printing or using CPU, up to
  /// [_hotUpdateAcknowledgementHardLimit], so a slow restart of a large app
  /// ends with Flutter's own outcome instead of an unknown one.
  Future<Map<String, Object?>> _waitForHotUpdateAcknowledgement({
    required String action,
    required int sinceCursor,
    required Duration timeout,
    Future<double?> Function()? toolCpuSeconds,
    Future<double?>? cpuAtSignal,
  }) async {
    final started = DateTime.now();
    final hardDeadline = started.add(_hotUpdateAcknowledgementHardLimit);
    final progress = _HotUpdateAckProgress(quietWindow: timeout, now: started);
    var nextProgressCheck = started.add(timeout);
    double? lastCpu;
    var cpuBaselineRead = false;
    final scanner = _HotUpdateAckScanner(
      action: action,
      startCursor: sinceCursor,
    );
    final file = File(_logFile);
    void scan() {
      // Read only what was appended since the previous poll. Rereading from
      // the signal cursor every time made any update that logged more than
      // one bounded window fail as unprovable even after Flutter applied it.
      final chunk = _readLogChunk(
        file,
        sinceCursor: scanner.cursor,
        maxBytes: _maxScoutLogTailBytes,
      );
      scanner.ingest(
        chunk.lines,
        startCursor: chunk.startCursor,
        endCursor: chunk.endCursor,
        truncated: chunk.truncated,
      );
    }

    while (true) {
      if (file.existsSync()) {
        scan();
        var outcome = scanner.outcome();
        if (outcome != null) {
          if (outcome['rejectionReason'] == 'dart_compile_error' &&
              outcome['terminalRejectionObserved'] != true) {
            // Newer Flutter tools can stop after printing frontend compiler
            // diagnostics without emitting a final "hot reload was rejected"
            // marker. Give the log writer one short bounded window to flush
            // the source line and caret before returning the rejection.
            await Future<void>.delayed(const Duration(milliseconds: 150));
            scan();
            outcome = scanner.outcome() ?? outcome;
          }
          // Flutter prints "Hot reload was rejected:" and then each reason on
          // its own line. Wait briefly for those reasons instead of returning
          // a rejection with an empty explanation.
          final flushDeadline = DateTime.now().add(
            _hotUpdateRejectionDetailFlushBudget,
          );
          while (_awaitsRejectionDetails(outcome!) &&
              DateTime.now().isBefore(flushDeadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            scan();
            outcome = scanner.outcome() ?? outcome;
          }
          return outcome;
        }
      }
      final now = DateTime.now();
      if (!now.isBefore(hardDeadline)) break;
      if (!now.isBefore(nextProgressCheck)) {
        if (!cpuBaselineRead) {
          // Read lazily so an acknowledged update never waits for `ps`.
          cpuBaselineRead = true;
          lastCpu = await cpuAtSignal;
        }
        final cpu = toolCpuSeconds == null ? null : await toolCpuSeconds();
        final keepWaiting = progress.check(
          now: now,
          lastToolOutputAt: scanner.lastToolOutputAt,
          cpuSecondsSinceLastCheck: _cpuDelta(lastCpu, cpu),
        );
        if (cpu != null) lastCpu = cpu;
        if (!keepWaiting) break;
        nextProgressCheck = now.add(_hotUpdateAcknowledgementProgressStep);
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final waitedSeconds = DateTime.now().difference(started).inSeconds;
    return {
      'ok': false,
      'timedOut': true,
      'sinceCursor': sinceCursor,
      'cursor': scanner.cursor,
      'message':
          'Timed out waiting for the Flutter tool to acknowledge $action. The previous runtime was not accepted as updated.',
      'waitedSeconds': waitedSeconds,
      'waitEnd': progress.extended && !DateTime.now().isBefore(hardDeadline)
          ? 'hard_limit'
          : 'quiet_window',
      ...scanner.progressFacts(DateTime.now()),
    };
  }

  /// The last hot update as status, health and doctor report it. When its
  /// acknowledgement timed out, the run log is read again so the agent learns
  /// whether that update finished, failed or is still pending, without
  /// sending another signal.
  Object? _lastHotUpdateWithOutcome() {
    final last = _readSessionMeta()?['lastHotUpdate'];
    if (last is! Map) return last;
    final pending = last['pendingAcknowledgement'];
    if (pending is! Map) return last;
    final outcome = _reconcilePendingHotUpdateAcknowledgement();
    return <String, Object?>{
      ...last.cast<String, Object?>(),
      'pendingAcknowledgement': <String, Object?>{
        ...pending.cast<String, Object?>(),
        if (outcome == null) ...<String, Object?>{
          'status': 'unknown',
          'message':
              'Scout cannot read the outcome from this run\'s log (the run '
              'was replaced or its log is unavailable).',
        } else ...<String, Object?>{
          'status': outcome['status'],
          'message': outcome['message'],
          'checkedAt': DateTime.now().toUtc().toIso8601String(),
          if (outcome['logWindowGap'] == true) 'logWindowGap': true,
        },
      },
    };
  }

  /// Reports whether the acknowledgement that timed out on the previous hot
  /// update arrived later. Flutter ignores a reload or restart signal while it
  /// is still busy with one, so a late acknowledgement can otherwise be
  /// mistaken for the next command's.
  Map<String, Object?>? _reconcilePendingHotUpdateAcknowledgement() {
    try {
      final last = _readSessionMeta()?['lastHotUpdate'];
      final pending = last is Map ? last['pendingAcknowledgement'] : null;
      if (pending is! Map) return null;
      final action = pending['action'];
      final sinceCursor = pending['sinceCursor'];
      if ((action != 'reload' && action != 'restart') ||
          action is! String ||
          sinceCursor is! int) {
        return null;
      }
      if (last['runId'] != _currentRunIdFromSession()) return null;
      final file = File(_logFile);
      if (!file.existsSync() || sinceCursor > _currentLogCursor()) return null;
      final chunk = _readLogChunk(
        file,
        sinceCursor: sinceCursor,
        maxBytes: _maxScoutLogTailBytes,
      );
      final scanner =
          _HotUpdateAckScanner(action: action, startCursor: sinceCursor)
            ..ingest(
              chunk.lines,
              startCursor: chunk.startCursor,
              endCursor: chunk.endCursor,
              truncated: chunk.truncated,
            );
      final outcome = scanner.outcome();
      return <String, Object?>{
        'action': action,
        'timedOutAt': pending['timedOutAt'],
        'status': outcome == null
            ? 'still_pending'
            : outcome['ok'] == true
            ? 'completed_late'
            : 'rejected_late',
        'message': outcome == null
            ? 'The previous $action has still not been acknowledged. If the '
                  'Flutter tool is busy with it, it ignores this signal.'
            : outcome['message'],
        if (scanner.windowGap) 'logWindowGap': true,
      };
    } catch (_) {
      return null;
    }
  }
}

/// The quiet window of an acknowledgement wait: how long the Flutter tool may
/// show no progress (no output, no CPU) before Scout stops waiting.
Duration _hotUpdateAcknowledgementTimeout(String action) => action == 'restart'
    ? const Duration(seconds: 30)
    : const Duration(seconds: 60);

/// The most one acknowledgement wait takes, however busy the Flutter tool is.
const Duration _hotUpdateAcknowledgementHardLimit = Duration(seconds: 180);

/// How often a wait past its quiet window samples the tool's CPU.
const Duration _hotUpdateAcknowledgementProgressStep = Duration(seconds: 5);

/// CPU seconds the Flutter tool tree must use between two checks to count as
/// working. The same bar classifies an acknowledgement timeout.
const double _hotUpdateProgressCpuSeconds = 0.25;

/// Decides whether an acknowledgement wait past its quiet window goes on:
/// only while the Flutter tool printed or used CPU within the quiet window.
final class _HotUpdateAckProgress {
  _HotUpdateAckProgress({required this.quietWindow, required DateTime now})
    : _lastCheckAt = now,
      _lastProgressAt = now;

  final Duration quietWindow;
  DateTime _lastCheckAt;
  DateTime _lastProgressAt;

  /// Whether any check kept the wait going past its first quiet window.
  bool extended = false;

  /// Records one check and returns whether to keep waiting.
  bool check({
    required DateTime now,
    required DateTime? lastToolOutputAt,
    required double? cpuSecondsSinceLastCheck,
  }) {
    final printed =
        lastToolOutputAt != null && lastToolOutputAt.isAfter(_lastCheckAt);
    final usedCpu =
        cpuSecondsSinceLastCheck != null &&
        cpuSecondsSinceLastCheck >= _hotUpdateProgressCpuSeconds;
    if (printed || usedCpu) _lastProgressAt = now;
    _lastCheckAt = now;
    final keepWaiting = now.difference(_lastProgressAt) < quietWindow;
    if (keepWaiting) extended = true;
    return keepWaiting;
  }
}

/// What Scout observed after Flutter acknowledged a hot update.
final class _PostHotUpdateObservation {
  const _PostHotUpdateObservation({
    required this.after,
    required this.stability,
    required this.refreshed,
  });

  /// The newest helper inspection.
  final Map<String, dynamic> after;

  /// The helper's own closed stability observation, or null when the helper
  /// could not provide one. Scout never invents one.
  final Map<String, Object?>? stability;

  /// Whether a second inspection replaced the first because the stability
  /// observation saw semantic changes.
  final bool refreshed;
}

Future<_PostHotUpdateObservation?> _waitForPostHotUpdateInspection({
  required Duration timeout,
  required Duration probeTimeout,
  required Duration stableTimeout,
  required Duration retryDelay,
  required Future<Map<String, dynamic>?> Function(Duration timeout) inspect,
  required Future<Map<String, dynamic>?> Function(Duration timeout) waitStable,
  String? previousRuntimeInstanceId,
  bool requireNewRuntime = false,
}) async {
  final elapsed = Stopwatch()..start();

  Duration remaining() {
    final value = timeout - elapsed.elapsed;
    return value.isNegative ? Duration.zero : value;
  }

  Duration bounded(Duration requested) {
    final available = remaining();
    return requested < available ? requested : available;
  }

  Future<void> delayWithinBudget(Duration delay) async {
    final budget = bounded(delay);
    if (budget > Duration.zero) await Future<void>.delayed(budget);
  }

  while (remaining() > Duration.zero) {
    // Keep each call bounded so a restarted isolate cannot consume the full
    // command timeout, while allowing a large healthy widget tree enough time
    // to answer after Flutter has explicitly acknowledged the update.
    final inspectBudget = bounded(probeTimeout);
    final inspected = inspectBudget > Duration.zero
        ? await inspect(inspectBudget)
        : null;
    if (inspected != null && inspected['ok'] == true) {
      final runtimeInstanceId = inspected['runtimeInstanceId']?.toString();
      if (requireNewRuntime &&
          previousRuntimeInstanceId != null &&
          runtimeInstanceId == previousRuntimeInstanceId) {
        await delayWithinBudget(retryDelay);
        continue;
      }

      // Reassembly can make inspect reachable slightly before Flutter has
      // unlocked pointer dispatch. One short helper observation either proves
      // the UI is actionable or says why it cannot. Its result is the
      // command's stability evidence, so the wait is never spent for nothing.
      Map<String, Object?>? stability;
      final stableBudget = bounded(stableTimeout);
      if (stableBudget > Duration.zero) {
        try {
          stability = _hotUpdateStabilityFrom(await waitStable(stableBudget));
        } catch (_) {
          stability = null;
        }
      }

      // The first inspection is still exact unless the observation saw the
      // UI change. Only then is a second full inspection worth its cost.
      final samples = stability?['samples'];
      final semanticChanges = samples is Map
          ? samples['semanticChangeCount']
          : null;
      final changed = semanticChanges is num && semanticChanges > 0;
      final refreshBudget = bounded(probeTimeout);
      if (!changed || refreshBudget <= Duration.zero) {
        return _PostHotUpdateObservation(
          after: inspected,
          stability: stability,
          refreshed: false,
        );
      }
      final refreshed = await inspect(refreshBudget);
      return _PostHotUpdateObservation(
        after: refreshed ?? inspected,
        stability: stability,
        refreshed: refreshed != null,
      );
    }
    await delayWithinBudget(retryDelay);
  }
  return null;
}

/// Extracts the helper's closed stability observation from a waitStable
/// response, or null when the helper did not provide one.
Map<String, Object?>? _hotUpdateStabilityFrom(Map<String, dynamic>? response) {
  if (response == null || response['ok'] == false) return null;
  final stability = response['stability'];
  if (stability is! Map || stability['state'] is! String) return null;
  return <String, Object?>{
    for (final entry in stability.entries) entry.key.toString(): entry.value,
  };
}

const Duration _postHotUpdateInspectionTimeout = Duration(seconds: 30);
const Duration _postHotUpdateInspectProbeTimeout = Duration(seconds: 12);
// The helper observes for at most this long. A settled app proves stability
// in roughly 150 ms; an app whose visible text keeps changing (a clock, a
// progress counter) used to hold every reload for the full old 1.5 s budget.
const Duration _postHotUpdateStabilityObservationBudget = Duration(
  milliseconds: 600,
);
// The CLI call budget adds VM-service transport margin to the observation.
const Duration _postHotUpdateWaitStableTimeout = Duration(milliseconds: 1600);
const Duration _postHotUpdateInspectRetryDelay = Duration(milliseconds: 250);
const Duration _hotUpdateRejectionDetailFlushBudget = Duration(
  milliseconds: 500,
);

const int _maxHotUpdateCompilerDiagnosticLines = 12;
const int _maxHotUpdateCompilerDiagnosticCharacters = 4096;
const int _maxHotUpdateAckWindowLines = 400;
const int _maxHotUpdateToolLineCharacters = 240;

final RegExp _hotUpdateTerminalRejectionPattern = RegExp(
  r'(hot reload was rejected|hot restart was rejected|could not hot reload|could not hot restart|try again after fixing the above error)',
  caseSensitive: false,
);

final RegExp _dartCompilerErrorPattern = RegExp(
  r'(?:^|\s)(?:[^\r\n:]+[/\\])?[^\r\n:]+\.dart:\d+:\d+:\s+(?:Error|Internal problem):',
  caseSensitive: false,
);

/// Flutter appends this to every VM reload rejection reason
/// (`ReasonForCancelling.toString` in flutter_tools).
final RegExp _hotUpdateRestartHintPattern = RegExp(
  r'(try performing a hot restart|hot restart instead|requires? (?:a )?(?:hot |full )?restart)',
  caseSensitive: false,
);

final RegExp _hotUpdatePhaseLinePattern = RegExp(
  r'^(performing hot (?:reload|restart)|reloaded \d+|restarted application|syncing files)',
  caseSensitive: false,
);

final RegExp _hotUpdateProgressPattern = RegExp(
  r'performing hot (?:reload|restart)',
  caseSensitive: false,
);

RegExp _hotUpdateSuccessPattern(String action) => action == 'restart'
    ? RegExp(
        r'(restarted application in|hot restart performed|performing hot restart.*done)',
        caseSensitive: false,
      )
    : RegExp(
        r'(reloaded \d+(?: of \d+)? libraries|hot reload performed|performing hot reload.*done)',
        caseSensitive: false,
      );

bool _isFlutterToolStreamLine(String line) =>
    line.contains('[FLUTTER_STDOUT]') || line.contains('[FLUTTER_STDERR]');

/// Incremental, bounded scan of Flutter-tool output after a hot-update
/// signal. It keeps a rolling window of recent lines for multi-line
/// rejections plus facts that tell a busy tool from a silent one.
final class _HotUpdateAckScanner {
  _HotUpdateAckScanner({required this.action, required int startCursor})
    : _cursor = startCursor,
      _windowStartCursor = startCursor,
      _successPattern = _hotUpdateSuccessPattern(action);

  final String action;
  final RegExp _successPattern;
  int _cursor;
  int _windowStartCursor;
  final List<String> _window = <String>[];
  final List<int> _windowLineBytes = <int>[];
  Map<String, Object?>? _success;
  Map<String, Object?>? _failure;
  bool _dirty = false;

  int toolLineCount = 0;
  String? lastToolLine;
  bool progressLineObserved = false;
  bool windowGap = false;
  DateTime? lastToolOutputAt;

  int get cursor => _cursor;

  void ingest(
    List<String> rawLines, {
    required int startCursor,
    required int endCursor,
    required bool truncated,
    DateTime? observedAt,
  }) {
    if (truncated || startCursor > _cursor) {
      // Lines were skipped. Multi-line context cannot span the gap.
      windowGap = true;
      _window.clear();
      _windowLineBytes.clear();
      _windowStartCursor = startCursor;
    }
    var cursor = startCursor;
    for (final rawLine in rawLines) {
      final bytes = utf8.encode(rawLine).length + 1;
      cursor += bytes;
      _window.add(rawLine);
      _windowLineBytes.add(bytes);
      _dirty = true;
      final line = _redactSensitiveLogText(rawLine);
      if (_success == null && _successPattern.hasMatch(line)) {
        _success = <String, Object?>{
          'ok': true,
          'cursor': cursor,
          'message': _stripLogMetadata(line),
        };
      }
      if (_isFlutterToolStreamLine(line)) {
        final text = _stripFlutterToolLogMetadata(line).trim();
        // App prints are relayed through the tool as "flutter: ..." and say
        // nothing about whether the tool itself is making progress.
        if (text.isNotEmpty && !text.startsWith('flutter: ')) {
          toolLineCount += 1;
          lastToolLine = text.length > _maxHotUpdateToolLineCharacters
              ? '${text.substring(0, _maxHotUpdateToolLineCharacters)}…'
              : text;
          lastToolOutputAt = observedAt ?? DateTime.now();
          if (_hotUpdateProgressPattern.hasMatch(text)) {
            progressLineObserved = true;
          }
        }
      }
    }
    while (_window.length > _maxHotUpdateAckWindowLines) {
      _window.removeAt(0);
      _windowStartCursor += _windowLineBytes.removeAt(0);
    }
    if (endCursor > _cursor) _cursor = endCursor;
  }

  /// The rejection or success Flutter reported, or null while none is known.
  Map<String, Object?>? outcome() {
    if (_dirty) {
      _dirty = false;
      _failure = _hotUpdateFailureAcknowledgementFromLines(
        action: action,
        rawLines: _window,
        startCursor: _windowStartCursor,
      );
    }
    return _failure ?? _success;
  }

  Map<String, Object?> progressFacts(DateTime now) => <String, Object?>{
    'toolLinesSinceSignal': toolLineCount,
    'lastToolLine': ?lastToolLine,
    'progressLineObserved': progressLineObserved,
    if (lastToolOutputAt != null)
      'secondsSinceLastToolOutput': now.difference(lastToolOutputAt!).inSeconds,
    if (windowGap) 'logWindowGap': true,
  };
}

/// Whether a rejection was printed but its reason lines have not arrived yet.
bool _awaitsRejectionDetails(Map<String, Object?> outcome) =>
    outcome['rejected'] == true &&
    outcome['rejectionReason'] != 'dart_compile_error' &&
    outcome['terminalRejectionObserved'] == true &&
    outcome['rejectionDetails'] == null &&
    (outcome['terminalMessage']?.toString().trimRight().endsWith(':') ?? false);

Map<String, Object?>? _hotUpdateFailureAcknowledgementFromLines({
  required String action,
  required List<String> rawLines,
  required int startCursor,
}) {
  int? compilerErrorIndex;
  int? terminalRejectionIndex;
  var cursor = startCursor;
  final endCursors = <int>[];
  final sanitized = <String>[];

  for (var index = 0; index < rawLines.length; index++) {
    final rawLine = rawLines[index];
    cursor += utf8.encode(rawLine).length + 1;
    endCursors.add(cursor);
    final line = _redactSensitiveLogText(rawLine);
    sanitized.add(line);
    final diagnostic = _stripFlutterToolLogMetadata(line);
    if (compilerErrorIndex == null &&
        _dartCompilerErrorPattern.hasMatch(diagnostic)) {
      compilerErrorIndex = index;
    }
    if (terminalRejectionIndex == null &&
        _hotUpdateTerminalRejectionPattern.hasMatch(diagnostic)) {
      terminalRejectionIndex = index;
    }
  }

  if (compilerErrorIndex == null && terminalRejectionIndex == null) {
    return null;
  }

  final diagnosticLines = <String>[];
  var diagnosticCharacters = 0;
  var diagnosticsTruncated = false;
  if (compilerErrorIndex != null) {
    final endIndex = terminalRejectionIndex ?? sanitized.length;
    for (var index = compilerErrorIndex; index < endIndex; index++) {
      final line = _stripFlutterToolLogMetadata(sanitized[index]);
      if (line.trim().isEmpty) continue;
      // Flutter prints "Restarted application in ..." even after a restart
      // it rejected. It ends the diagnostics; it is not one of them.
      if (_hotUpdatePhaseLinePattern.hasMatch(line.trim())) break;
      final separatorCharacters = diagnosticLines.isEmpty ? 0 : 1;
      final remaining =
          _maxHotUpdateCompilerDiagnosticCharacters -
          diagnosticCharacters -
          separatorCharacters;
      if (diagnosticLines.length >= _maxHotUpdateCompilerDiagnosticLines ||
          remaining <= 0) {
        diagnosticsTruncated = true;
        break;
      }
      if (line.length > remaining) {
        diagnosticLines.add('${line.substring(0, remaining)}…');
        diagnosticsTruncated = true;
        break;
      }
      diagnosticLines.add(line);
      diagnosticCharacters += line.length + separatorCharacters;
    }
  }

  final terminalMessage = terminalRejectionIndex == null
      ? null
      : _stripFlutterToolLogMetadata(sanitized[terminalRejectionIndex]);

  // A VM rejection ("Hot reload was rejected:") prints its reasons on the
  // following tool lines. Capture them until the next phase line, bounded.
  final rejectionDetails = <String>[];
  var detailCharacters = 0;
  if (terminalRejectionIndex != null && compilerErrorIndex == null) {
    for (
      var index = terminalRejectionIndex + 1;
      index < sanitized.length;
      index++
    ) {
      final line = sanitized[index];
      final isVmEcho = RegExp(r'\[VM_(?:STDOUT|STDERR|LOG)\]').hasMatch(line);
      if (isVmEcho) continue;
      final text = _stripFlutterToolLogMetadata(line).trim();
      if (text.startsWith('flutter: ')) continue;
      if (text.isEmpty ||
          _hotUpdatePhaseLinePattern.hasMatch(text) ||
          _hotUpdateTerminalRejectionPattern.hasMatch(text)) {
        break;
      }
      if (rejectionDetails.length >= _maxHotUpdateCompilerDiagnosticLines ||
          detailCharacters + text.length >
              _maxHotUpdateCompilerDiagnosticCharacters) {
        break;
      }
      rejectionDetails.add(text);
      detailCharacters += text.length + 1;
    }
  }
  final reason = rejectionDetails
      .where((line) => !_hotUpdateRestartHintPattern.hasMatch(line))
      .join(' ')
      .trim();
  final restartSuggested =
      action == 'reload' &&
      compilerErrorIndex == null &&
      [
        ?terminalMessage,
        ...rejectionDetails,
      ].any(_hotUpdateRestartHintPattern.hasMatch);

  final String message;
  if (diagnosticLines.isNotEmpty) {
    message = diagnosticLines.first;
  } else if (terminalMessage != null) {
    message = reason.isEmpty
        ? terminalMessage
        : '${terminalMessage.replaceFirst(RegExp(r'[:\s]+$'), '')}: $reason';
  } else {
    message = '$action was rejected by the Flutter tool.';
  }

  return <String, Object?>{
    'ok': false,
    'rejected': true,
    'rejectionReason': compilerErrorIndex == null
        ? 'flutter_tool_rejected'
        : 'dart_compile_error',
    'terminalRejectionObserved': terminalRejectionIndex != null,
    'cursor': endCursors.isEmpty ? startCursor : endCursors.last,
    'message': message,
    if (reason.isNotEmpty) 'reason': reason,
    if (rejectionDetails.isNotEmpty) 'rejectionDetails': rejectionDetails,
    if (restartSuggested) 'suggestedCommand': 'restart',
    if (diagnosticLines.isNotEmpty) 'compilerDiagnostics': diagnosticLines,
    if (diagnosticLines.isNotEmpty)
      'compilerDiagnosticsTruncated': diagnosticsTruncated,
    'terminalMessage': ?terminalMessage,
  };
}

/// Classifies an acknowledgement timeout so an agent knows whether to wait,
/// check logs, or relaunch, instead of blindly sending another signal.
Map<String, Object?> _hotUpdateAckTimeoutDiagnosis({
  required String action,
  required int pid,
  required bool toolAlive,
  required String? processState,
  required double? cpuSecondsSinceSignal,
  required Map<String, Object?> acknowledgement,
  required int secondsSinceSignal,
  bool runtimeReplaced = false,
  bool previousStillPending = false,
}) {
  final toolLines = acknowledgement['toolLinesSinceSignal'];
  final toolLineCount = toolLines is int ? toolLines : 0;
  final lastToolLine = acknowledgement['lastToolLine']?.toString();
  final progressLine = acknowledgement['progressLineObserved'] == true;
  final sinceOutput = acknowledgement['secondsSinceLastToolOutput'];
  final state = processState?.trim();
  final zombie = state != null && state.startsWith('Z');
  final stopped = state != null && state.startsWith('T');
  final cpuAdvanced =
      cpuSecondsSinceSignal != null &&
      cpuSecondsSinceSignal >= _hotUpdateProgressCpuSeconds;
  final recentOutput =
      toolLineCount > 0 && (sinceOutput is! int || sinceOutput <= 15);
  final toolState = !toolAlive || zombie
      ? 'not_alive'
      : !stopped &&
            (runtimeReplaced || progressLine || cpuAdvanced || recentOutput)
      ? 'in_progress'
      : 'silent';
  final ackText = action == 'restart' ? 'Restarted application' : 'Reloaded';
  final logsCommand = 'flutter-scout --app <name> logs --contains "$ackText"';
  const statusCommand = 'flutter-scout --app <name> status';
  const outcomeField = 'lastHotUpdate.pendingAcknowledgement.status';
  final message = switch (toolState) {
    'not_alive' =>
      'The Flutter tool (pid $pid) exited before acknowledging the $action, '
          'so the app was not proven updated.',
    'in_progress' =>
      '${runtimeReplaced ? 'The app already runs a new runtime, so the restart most likely completed, but Flutter has not printed its acknowledgement yet.' : 'The Flutter tool is still working on the $action (${secondsSinceSignal}s since the signal).'} '
          'Do not send another $action: Flutter ignores reload and restart '
          'signals while one is in progress. Run `$statusCommand` and read '
          '`$outcomeField`: completed_late means the $action finished and the '
          'new code is live, rejected_late means it failed, still_pending '
          'means wait and run status again.',
    _ =>
      'The Flutter tool (pid $pid${state == null ? '' : ', process state $state'}) '
          'printed nothing and used no measurable CPU in '
          '${secondsSinceSignal}s since the $action signal. It may be hung.',
  };
  final nextSteps = switch (toolState) {
    'not_alive' => const <String>[
      'Run flutter-scout --app <name> status',
      'Relaunch with flutter-scout ensure (or launch --replace) to get a reload-capable run',
    ],
    'in_progress' => <String>[
      'Wait, then run $statusCommand and read $outcomeField',
      'completed_late: the $action finished; do not send it again',
      'rejected_late: fix the reported reason, then retry the $action',
      'still_pending: wait and run status again; $logsCommand shows the tool output',
    ],
    _ => <String>[
      'Run $logsCommand once more after a short wait',
      'If it is still silent, run flutter-scout --app <name> stop --clear-session and relaunch with ensure',
    ],
  };
  return <String, Object?>{
    'message': message,
    'toolState': toolState,
    'toolPid': pid,
    'processState': ?state,
    'secondsSinceSignal': secondsSinceSignal,
    'lastToolLine': ?lastToolLine,
    'toolLinesSinceSignal': toolLineCount,
    if (cpuSecondsSinceSignal != null)
      'toolCpuSecondsSinceSignal':
          (cpuSecondsSinceSignal * 100).roundToDouble() / 100,
    if (runtimeReplaced) 'runtimeReplaced': true,
    if (previousStillPending) 'previousHotUpdateStillPending': true,
    if (acknowledgement['logWindowGap'] == true) 'logWindowGap': true,
    'waitedSeconds': ?acknowledgement['waitedSeconds'],
    'waitEnd': ?acknowledgement['waitEnd'],
    'retrySafe': toolState != 'in_progress',
    'nextSteps': nextSteps,
  };
}

/// The acknowledgement as a response shows it. Its outcome is a `status`
/// word, never a nested `ok`, so a failed update's response holds no
/// `ok:true` that a reader could take for the command's outcome.
Map<String, Object?> _publicHotUpdateAcknowledgement(
  Map<String, Object?> acknowledgement,
) => <String, Object?>{
  'status': acknowledgement['ok'] == true
      ? 'acknowledged'
      : acknowledgement['rejected'] == true
      ? 'rejected'
      : acknowledgement['timedOut'] == true
      ? 'timed_out'
      : 'not_acknowledged',
  for (final entry in acknowledgement.entries)
    if (entry.key != 'ok') entry.key: entry.value,
};

Map<String, Object?> _hotUpdateSourceMismatchError(
  String action,
  Map<String, Object?> verification,
) {
  final mismatched = verification['mismatched'];
  final files = <String>[
    if (mismatched is List)
      for (final file in mismatched) file.toString(),
  ];
  const listedLimit = 10;
  final listed = files.take(listedLimit).join(', ');
  final more = files.length > listedLimit
      ? ' (+${files.length - listedLimit} more)'
      : '';
  return <String, Object?>{
    'code': '${action}_source_mismatch',
    'message': files.isEmpty
        ? 'The VM is still running different source for one or more changed Dart files.'
        : 'The VM is still running different source for ${files.length} '
              'changed Dart file${files.length == 1 ? '' : 's'}: $listed$more.',
    'mismatchedFiles': files.take(50).toList(growable: false),
    'nextSteps': <String>[
      'Make sure the listed files are saved, then run $action again',
      if (action == 'reload')
        'If the mismatch persists, run restart'
      else
        'If the mismatch persists, relaunch with launch --replace (app state is lost)',
    ],
  };
}

/// Compact top-level timing shared by every hot-update outcome.
Map<String, Object?> _hotUpdateTiming({
  required int? ackMs,
  required int? postAckStableMs,
  required int totalMs,
  int? sourceVerificationMs,
  int? flutterReportedMs,
  String? stabilityObservation,
}) => <String, Object?>{
  'ackMs': ackMs,
  'postAckStableMs': postAckStableMs,
  'sourceVerificationMs': ?sourceVerificationMs,
  'totalMs': totalMs,
  'flutterReportedMs': ?flutterReportedMs,
  if (flutterReportedMs != null)
    'scoutOverheadMs': max(0, totalMs - flutterReportedMs),
  'stabilityObservation': ?stabilityObservation,
};

/// Parses Flutter's own duration from "Reloaded 1 of 9 libraries in 7,888ms"
/// or "Restarted application in 1.2s".
int? _flutterReportedHotUpdateMs(String? message) {
  if (message == null) return null;
  final match = RegExp(
    r'\bin\s+([\d,]+(?:\.\d+)?)\s*(ms|s)\b',
    caseSensitive: false,
  ).firstMatch(message);
  if (match == null) return null;
  final value = double.tryParse(match.group(1)!.replaceAll(',', ''));
  if (value == null) return null;
  return (match.group(2)!.toLowerCase() == 's' ? value * 1000 : value).round();
}

List<String> _reloadReportNotices(Map<String, dynamic>? json) {
  final notices = json?['notices'];
  if (notices is! List) return const <String>[];
  return <String>[
    for (final notice in notices)
      if (notice is Map && notice['message'] is String)
        (notice['message'] as String).trim(),
  ].where((message) => message.isNotEmpty).take(12).toList(growable: false);
}

/// Cumulative CPU seconds of [pid] and its descendants, or null when `ps`
/// is unavailable. The Flutter tool compiles in a child frontend server.
Future<double?> _processTreeCpuSeconds(int pid) async {
  try {
    final result = await Process.run('ps', const <String>[
      '-A',
      '-o',
      'pid=,ppid=,time=',
    ]).timeout(const Duration(seconds: 2));
    if (result.exitCode != 0) return null;
    return _processTreeCpuSecondsFromPs('${result.stdout}', pid);
  } catch (_) {
    return null;
  }
}

double? _processTreeCpuSecondsFromPs(String output, int pid) {
  final parents = <int, int>{};
  final cpu = <int, double>{};
  for (final line in const LineSplitter().convert(output)) {
    final fields = line.trim().split(RegExp(r'\s+'));
    if (fields.length < 3) continue;
    final processId = int.tryParse(fields[0]);
    final parentId = int.tryParse(fields[1]);
    final seconds = _parsePsCpuTime(fields[2]);
    if (processId == null || parentId == null || seconds == null) continue;
    parents[processId] = parentId;
    cpu[processId] = seconds;
  }
  if (!cpu.containsKey(pid)) return null;
  final tree = <int>{pid};
  var grew = true;
  while (grew) {
    grew = false;
    for (final entry in parents.entries) {
      if (!tree.contains(entry.key) && tree.contains(entry.value)) {
        tree.add(entry.key);
        grew = true;
      }
    }
  }
  return tree.fold<double>(0, (sum, id) => sum + (cpu[id] ?? 0));
}

/// Parses `ps` cumulative CPU time: `M:SS.ss`, `H:MM:SS`, or `D-HH:MM:SS`.
double? _parsePsCpuTime(String value) {
  var text = value.trim();
  if (text.isEmpty) return null;
  var days = 0;
  final dash = text.indexOf('-');
  if (dash > 0) {
    final parsedDays = int.tryParse(text.substring(0, dash));
    if (parsedDays == null) return null;
    days = parsedDays;
    text = text.substring(dash + 1);
  }
  final parts = text.split(':');
  if (parts.length > 3) return null;
  var seconds = 0.0;
  for (final part in parts) {
    final parsed = double.tryParse(part);
    if (parsed == null) return null;
    seconds = seconds * 60 + parsed;
  }
  return days * 86400 + seconds;
}

Future<String?> _processState(int pid) async {
  try {
    final result = await Process.run('ps', <String>[
      '-o',
      'state=',
      '-p',
      '$pid',
    ]).timeout(const Duration(seconds: 2));
    final state = '${result.stdout}'.trim();
    return result.exitCode == 0 && state.isNotEmpty ? state : null;
  } catch (_) {
    return null;
  }
}

double? _cpuDelta(double? before, double? after) =>
    before == null || after == null ? null : max(0, after - before);

String _stripFlutterToolLogMetadata(String line) {
  var text = _stripLogMetadata(_stripLogAnsi(line));
  text = text.replaceFirst(RegExp(r'^\[FLUTTER_STD(?:OUT|ERR)\]\s*'), '');
  return text.trimRight();
}
