import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_scout_helper/flutter_scout_helper.dart';
import 'package:flutter_test/flutter_test.dart';

/// An error alert as a POS app shows one: its own route with a scrim, the
/// card scaling and fading in over a blurred page, a heading, a message and
/// one OK button.
Route<void> _errorAlertRoute() => RawDialogRoute<void>(
  barrierColor: const Color(0x66000000),
  transitionDuration: const Duration(milliseconds: 250),
  transitionBuilder: (context, animation, _, child) => FadeTransition(
    opacity: animation,
    child: ScaleTransition(
      scale: Tween<double>(begin: 1.3, end: 1).animate(animation),
      child: child,
    ),
  ),
  pageBuilder: (context, _, _) => Center(
    child: SizedBox(
      width: 320,
      child: ClipRRect(
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: Material(
            type: MaterialType.transparency,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Failed to save changes',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                  const Text('An error occurred. Please try again later.'),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('OK'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  ),
);

Future<NavigatorState> _pumpPage(WidgetTester tester) async {
  FlutterScoutHelper.ensureRegistered();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            TextButton(onPressed: () {}, child: const Text('Report')),
            TextButton(onPressed: () {}, child: const Text('Settings')),
          ],
        ),
      ),
    ),
  );
  return tester.state<NavigatorState>(find.byType(Navigator));
}

Future<Map<String, Object?>> _scene(WidgetTester tester) async => (await tester
    .runAsync(() => FlutterScoutHelper.debugRuntime.debugInspect()))!;

Future<Map<String, Object?>> _locate(WidgetTester tester, String text) async =>
    (await tester.runAsync(
      () => FlutterScoutHelper.debugRuntime.debugLocate({'text': text}),
    ))!;

List<Map<String, Object?>> _controls(Map<String, Object?> scene) => [
  for (final node in scene['interactables']! as List)
    (node as Map).cast<String, Object?>(),
];

Map<String, Object?> _surface(Map<String, Object?> scene) =>
    (scene['activeSurface']! as Map).cast<String, Object?>();

/// What [NavigatorState] does after a navigation made between frames: it
/// sets its own AbsorbPointer and lets the next build clear it, so until the
/// app's next frame no pointer reaches any route.
void _navigateBetweenFrames(WidgetTester tester) {
  final absorber = tester.renderObject<RenderAbsorbPointer>(
    find
        .descendant(
          of: find.byType(Navigator),
          matching: find.byType(AbsorbPointer),
        )
        .first,
  );
  absorber.absorbing = true;
  tester.element(find.byType(Navigator)).markNeedsBuild();
}

void main() {
  testWidgets('an open alert lists its own OK, not the page under its '
      'scrim, while it scales in and once it stands', (tester) async {
    final navigator = await _pumpPage(tester);
    navigator.push(_errorAlertRoute());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final entering = await _scene(tester);
    expect(_surface(entering)['screen'], 'FailedToSaveChangesSurface');
    final enteringIds = [for (final c in _controls(entering)) c['id']];
    expect(enteringIds, contains('btn.ok'));
    expect(enteringIds, isNot(contains('btn.report')));
    expect(enteringIds, isNot(contains('btn.settings')));
    expect(
      ((await _locate(tester, 'OK'))['resolution']! as Map)['status'],
      'unique',
    );

    await tester.pumpAndSettle();
    final standing = await _scene(tester);
    expect(_surface(standing)['screen'], 'FailedToSaveChangesSurface');
    expect(_surface(standing)['instance'], _surface(entering)['instance']);
    expect(_surface(standing).containsKey('input'), isFalse);
    final ok = _controls(standing).singleWhere((c) => c['id'] == 'btn.ok');
    expect(ok.containsKey('hitTestable'), isFalse);
    expect([
      for (final c in _controls(standing)) c['id'],
    ], isNot(contains('btn.report')));
  });

  testWidgets('an alert the navigator keeps from pointers until its next '
      'frame keeps its name and controls and says why OK cannot be tapped', (
    tester,
  ) async {
    final navigator = await _pumpPage(tester);
    navigator.push(_errorAlertRoute());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final named = _surface(await _scene(tester));

    _navigateBetweenFrames(tester);
    final blocked = await _scene(tester);
    final surface = _surface(blocked);
    expect(surface['screen'], named['screen']);
    expect(surface['instance'], named['instance']);
    expect(surface['input'], {
      'status': 'blocked',
      'blockedBy': 'AbsorbPointer',
      'owner': 'Navigator',
    });
    final ids = [for (final c in _controls(blocked)) c['id']];
    expect(ids, isNot(contains('btn.report')));
    expect(ids, isNot(contains('btn.settings')));
    final ok = _controls(blocked).singleWhere((c) => c['id'] == 'btn.ok');
    expect(ok['hitTestable'], isFalse);

    final located = await _locate(tester, 'OK');
    final resolution = (located['resolution']! as Map).cast<String, Object?>();
    expect(resolution['status'], 'notHitTestable');
    expect(resolution['inputBlockedBy'], {
      'widget': 'AbsorbPointer',
      'owner': 'Navigator',
    });
    expect(resolution['reason'], isNot(contains('intercepted')));

    // The next frame clears the navigator's absorber.
    await tester.pump();
    final cleared = await _scene(tester);
    expect(_surface(cleared)['screen'], named['screen']);
    expect(_surface(cleared).containsKey('input'), isFalse);
    expect(
      _controls(
        cleared,
      ).singleWhere((c) => c['id'] == 'btn.ok').containsKey('hitTestable'),
      isFalse,
    );
    expect(
      ((await _locate(tester, 'OK'))['resolution']! as Map)['status'],
      'unique',
    );
  });
}
