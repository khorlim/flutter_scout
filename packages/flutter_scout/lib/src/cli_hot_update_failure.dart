part of 'flutter_scout_cli.dart';

// part: what a rejected reload/restart means and what to do next. Flutter
// keeps running the previous code after a rejection, and a Flutter tool whose
// incremental compiler holds a stale copy of a file rejects every later
// update with the same error even after the file is fixed on disk.

/// Bounds for the on-disk symbol check. It runs only on a compile-error
/// rejection and reads the failing file plus the files it imports.
const int _maxStaleCompilerDiagnostics = 4;
const int _maxStaleCompilerFilesPerDiagnostic = 64;
const int _maxStaleCompilerFileBytes = 2 * 1024 * 1024;

/// A frontend compiler line such as
/// `a.dart:5:3: Error: The getter 'm' isn't defined for the type 'T'.`
final RegExp _undefinedMemberDiagnosticPattern = RegExp(
  r"^\s*(.+?\.dart):\d+:\d+:\s+Error:\s+The (?:getter|setter|method|field|member|operator) '([^']+)' isn't defined for the (?:type|class) '([^']+)'",
);

/// `<path>.dart:<line>:<col>: Error: Type 'T' not found.`
final RegExp _typeNotFoundDiagnosticPattern = RegExp(
  r"^\s*(.+?\.dart):\d+:\d+:\s+Error:\s+Type '([^']+)' not found",
);

/// The compiler's own note on where a type is declared:
/// `- 'T' is from 'package:x/t.dart' ('../x/lib/t.dart').`
final RegExp _typeOriginDiagnosticPattern = RegExp(
  r"^\s*- '([^']+)' is from '[^']+' \('([^']+\.dart)'\)",
);

final RegExp _topLevelDeclarationPattern = RegExp(
  r'^(?:abstract\s+|base\s+|final\s+|sealed\s+|interface\s+|mixin\s+)*(?:class|mixin|enum|extension|typedef)\s',
  multiLine: true,
);

final RegExp _dartImportPattern = RegExp(
  r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''',
  multiLine: true,
);

extension _CliHotUpdateFailure on FlutterScoutCli {
  /// The structured error of a reload or restart that Flutter rejected.
  Map<String, Object?> _hotUpdateRejectedError({
    required String action,
    required Map<String, Object?> acknowledgement,
  }) {
    final meta = _readSessionMeta();
    final previous = meta?['lastHotUpdate'];
    final project = meta?['project']?.toString();
    final diagnostics = _stringList(acknowledgement['compilerDiagnostics']);
    return _hotUpdateRejectionError(
      action: action,
      acknowledgement: acknowledgement,
      // A repeat only counts within the same Flutter run: after a relaunch
      // the compiler is fresh, so the same error is a real one.
      previousCompileErrorSignature:
          previous is Map && previous['runId'] == _currentRunIdFromSession()
          ? previous['compileErrorSignature']?.toString()
          : null,
      staleCompilerEvidence: project == null || diagnostics.isEmpty
          ? const <Map<String, Object?>>[]
          : _staleCompilerEvidence(
              diagnostics: diagnostics,
              projectDirectory: project,
            ),
      relaunchCommand: _hotUpdateRelaunchCommand(meta),
    );
  }

  String _hotUpdateRelaunchCommand(Map<String, dynamic>? meta) {
    final override = FlutterScoutCli._sessionDirectoryOverride;
    final name =
        override != null && p.basename(p.dirname(override)) == 'sessions'
        ? p.basename(override)
        : null;
    String quoted(String value) =>
        RegExp(r'^[A-Za-z0-9_./:@%+=,-]+$').hasMatch(value)
        ? value
        : "'${value.replaceAll("'", r"'\''")}'";
    final device = meta?['device']?.toString();
    final project = meta?['project']?.toString();
    return [
      'flutter-scout',
      if (name != null) '--app ${quoted(name)}',
      'launch --replace',
      '--device ${device == null || device.isEmpty ? '<device-id>' : quoted(device)}',
      '--project ${project == null || project.isEmpty ? '<path>' : quoted(project)}',
    ].join(' ');
  }
}

/// Builds the error for a rejected hot update. The app keeps running the
/// previous code, so the message says so in its first sentence.
Map<String, Object?> _hotUpdateRejectionError({
  required String action,
  required Map<String, Object?> acknowledgement,
  required String relaunchCommand,
  String? previousCompileErrorSignature,
  List<Map<String, Object?>> staleCompilerEvidence =
      const <Map<String, Object?>>[],
}) {
  final compileError =
      acknowledgement['rejectionReason'] == 'dart_compile_error';
  final diagnostics = _stringList(acknowledgement['compilerDiagnostics']);
  final signature = compileError
      ? _hotUpdateCompileErrorSignature(diagnostics)
      : null;
  final repeated =
      signature != null && signature == previousCompileErrorSignature;
  final stale = staleCompilerEvidence.isNotEmpty;
  final firstError = acknowledgement['message']?.toString() ?? '';

  final Map<String, Object?> failureCause;
  final List<String> nextSteps;
  if (stale) {
    final first = staleCompilerEvidence.first;
    failureCause = <String, Object?>{
      'kind': 'stale_flutter_compiler',
      'message':
          "The Flutter tool's incremental compiler is out of sync with the "
          'files on disk: ${first['summary']} Every reload and restart in '
          'this run will be rejected the same way. Relaunch the app.',
      'evidence': staleCompilerEvidence,
      if (repeated) 'repeatedCompileError': true,
    };
    nextSteps = <String>[
      'Relaunch (rebuilds with a fresh compiler; app state is lost): $relaunchCommand',
      'Do not retry $action in this run: it keeps the stale compiler',
    ];
  } else if (compileError) {
    failureCause = <String, Object?>{
      'kind': repeated ? 'repeated_compile_error' : 'dart_compile_error',
      'message': repeated
          ? 'Same compile error as the previous rejected hot update. If the '
                "code is already fixed on disk (dart analyze is clean), the "
                "Flutter tool's incremental compiler is out of sync: relaunch "
                'the app.'
          : 'The Dart code does not compile, so Flutter kept the previous code.',
      if (repeated) 'repeatedCompileError': true,
    };
    nextSteps = <String>[
      'Fix the compile error, then run $action again',
      if (repeated)
        'If dart analyze is clean, relaunch (app state is lost): $relaunchCommand'
      else
        'If dart analyze is clean but $action keeps failing, relaunch: $relaunchCommand',
    ];
  } else {
    failureCause = <String, Object?>{
      'kind': 'flutter_tool_rejected',
      'message':
          'Flutter refused to apply the $action, so it kept the '
          'previous code.',
    };
    nextSteps = <String>[
      if (acknowledgement['suggestedCommand'] == 'restart')
        'Run restart: this change needs a hot restart'
      else
        'Fix the reported reason, then run $action again',
      'If it keeps failing, relaunch (app state is lost): $relaunchCommand',
    ];
  }

  return <String, Object?>{
    'code': '${action}_rejected',
    'message':
        '${action == 'restart' ? 'Hot restart' : 'Hot reload'} was rejected; '
                'the app still runs the previous code. '
                '${firstError.isEmpty ? '' : firstError}'
            .trimRight(),
    'appState': 'previous_code_still_running',
    'rejectionReason': ?acknowledgement['rejectionReason'],
    'reason': ?acknowledgement['reason'],
    'rejectionDetails': ?acknowledgement['rejectionDetails'],
    if (diagnostics.isNotEmpty) 'compilerDiagnostics': diagnostics,
    'compileErrorSignature': ?signature,
    'suggestedCommand': ?acknowledgement['suggestedCommand'],
    'failureCause': failureCause,
    'nextSteps': nextSteps,
  };
}

/// Identifies a compile error independently of the time it was printed: the
/// `file:line:col: Error: message` lines only.
String? _hotUpdateCompileErrorSignature(List<String> diagnostics) {
  final errors = diagnostics.where(_dartCompilerErrorPattern.hasMatch).toList()
    ..sort();
  if (errors.isEmpty) return null;
  return crypto.sha256
      .convert(utf8.encode(errors.join('\n')))
      .toString()
      .substring(0, 16);
}

/// Facts that prove a compile error is not in the files on disk: the type the
/// compiler says lacks a member declares it, or the type it says is missing
/// is declared, in the failing file or a file it imports. Empty when nothing
/// is proven; the check never guesses from names elsewhere in the project.
List<Map<String, Object?>> _staleCompilerEvidence({
  required List<String> diagnostics,
  required String projectDirectory,
}) {
  final evidence = <Map<String, Object?>>[];
  final seen = <String>{};
  Map<String, String>? packageRoots;
  String resolve(String path) =>
      p.normalize(p.isAbsolute(path) ? path : p.join(projectDirectory, path));
  final typeOrigins = <String, String>{
    for (final line in diagnostics)
      if (_typeOriginDiagnosticPattern.firstMatch(line) case final origin?)
        origin.group(1)!.split('<').first.trim(): resolve(origin.group(2)!),
  };
  for (final line in diagnostics) {
    if (evidence.length >= _maxStaleCompilerDiagnostics) break;
    final member = _undefinedMemberDiagnosticPattern.firstMatch(line);
    final missingType = member == null
        ? _typeNotFoundDiagnosticPattern.firstMatch(line)
        : null;
    final match = member ?? missingType;
    if (match == null) continue;
    final key = '${match.group(2)}|${member?.group(3) ?? ''}';
    if (!seen.add(key)) continue;
    try {
      final errorFile = resolve(match.group(1)!);
      packageRoots ??= _projectPackageRoots(projectDirectory);
      final type = (member?.group(3) ?? missingType!.group(2)!)
          .split('<')
          .first
          .trim();
      final candidates = <String>{
        ?typeOrigins[type],
        ..._fileAndImports(errorFile, packageRoots),
      };
      if (member != null) {
        final name = member.group(2)!;
        final declaration = RegExp(
          '(?:class|mixin|extension\\s+type|enum)\\s+${RegExp.escape(type)}\\b',
        );
        final memberPattern = RegExp('\\b${RegExp.escape(name)}\\b');
        for (final file in candidates) {
          final source = _readBoundedSource(file);
          if (source == null) continue;
          final declared = declaration.firstMatch(source);
          if (declared == null) continue;
          // Only the type's own body: up to the next top-level declaration.
          final rest = source.substring(declared.end);
          final nextDeclaration = _topLevelDeclarationPattern.firstMatch(rest);
          final body = nextDeclaration == null
              ? rest
              : rest.substring(0, nextDeclaration.start);
          if (memberPattern.hasMatch(body)) {
            evidence.add(<String, Object?>{
              'compilerSays': "'$name' isn't defined for '$type'",
              'onDisk': "'$type' in ${p.basename(file)} declares '$name'",
              'declaredIn': file,
              'summary':
                  "the compiler says '$name' isn't defined for '$type', but "
                  "${p.basename(file)} on disk declares it.",
            });
          }
          break;
        }
      } else {
        final declaration = RegExp(
          '(?:class|mixin|extension\\s+type|enum|typedef)\\s+${RegExp.escape(type)}\\b',
        );
        for (final file in candidates) {
          final source = _readBoundedSource(file);
          if (source == null || !declaration.hasMatch(source)) continue;
          evidence.add(<String, Object?>{
            'compilerSays': "Type '$type' not found",
            'onDisk': '${p.basename(file)} declares $type',
            'declaredIn': file,
            'summary':
                "the compiler says type '$type' is not found, but "
                '${p.basename(file)} on disk declares it.',
          });
          break;
        }
      }
    } catch (_) {
      // Evidence is optional; a read failure must not hide the rejection.
    }
  }
  return evidence;
}

/// The failing file first, then the files it imports, exports or includes as
/// parts, resolved through the project's package_config.json.
List<String> _fileAndImports(String file, Map<String, String> packageRoots) {
  final result = <String>[file];
  final source = _readBoundedSource(file);
  if (source == null) return result;
  for (final match in _dartImportPattern.allMatches(source)) {
    if (result.length >= _maxStaleCompilerFilesPerDiagnostic) break;
    final uri = match.group(1)!;
    String? resolved;
    if (uri.startsWith('dart:')) continue;
    if (uri.startsWith('package:')) {
      final rest = uri.substring('package:'.length);
      final slash = rest.indexOf('/');
      if (slash <= 0) continue;
      final root = packageRoots[rest.substring(0, slash)];
      if (root == null) continue;
      resolved = p.join(root, rest.substring(slash + 1));
    } else if (!uri.contains(':')) {
      resolved = p.normalize(p.join(p.dirname(file), uri));
    }
    if (resolved != null && !result.contains(resolved)) result.add(resolved);
  }
  return result;
}

/// Package name to its `lib/` directory, from the project's
/// `.dart_tool/package_config.json`. Empty when it cannot be read.
Map<String, String> _projectPackageRoots(String projectDirectory) {
  final roots = <String, String>{};
  try {
    final configFile = File(
      p.join(projectDirectory, '.dart_tool', 'package_config.json'),
    );
    final config = jsonDecode(configFile.readAsStringSync());
    final packages = config is Map ? config['packages'] : null;
    if (packages is! List) return roots;
    final configDirectory = Uri.directory(configFile.parent.absolute.path);
    for (final entry in packages) {
      if (entry is! Map) continue;
      final name = entry['name'];
      final rootUri = entry['rootUri'];
      if (name is! String || rootUri is! String) continue;
      final packageUri = entry['packageUri'] is String
          ? entry['packageUri'] as String
          : 'lib/';
      final root = configDirectory.resolve(
        rootUri.endsWith('/') ? rootUri : '$rootUri/',
      );
      if (root.scheme != 'file') continue;
      roots[name] = p.normalize(root.resolve(packageUri).toFilePath());
    }
  } catch (_) {
    // No package roots: only relative imports are followed.
  }
  return roots;
}

String? _readBoundedSource(String path) {
  try {
    final file = File(path);
    if (!file.existsSync() || file.lengthSync() > _maxStaleCompilerFileBytes) {
      return null;
    }
    return file.readAsStringSync();
  } catch (_) {
    return null;
  }
}

List<String> _stringList(Object? value) => value is List
    ? <String>[for (final item in value) item.toString()]
    : const <String>[];
