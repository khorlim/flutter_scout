import 'package:flutter/material.dart';
import 'package:flutter_scout_helper/flutter_scout_helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scout_test_app/screens/stress_lab_screens.dart';

/// Runs a Scout action while frames keep coming, as on a device.
Future<Map<String, Object?>> _withFrames(
  WidgetTester tester,
  Future<Map<String, Object?>> Function() action,
) async {
  Map<String, Object?>? result;
  Object? error;
  action().then((value) => result = value, onError: (Object e) => error = e);
  for (var i = 0; i < 600 && result == null && error == null; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  if (error != null) throw error!;
  expect(result, isNotNull, reason: 'the action never completed');
  await tester.pumpAndSettle();
  return result!;
}

void main() {
  testWidgets('a booking card over empty slots owns its name: its handle and '
      'its text open it, and the slots under it stay refused', (tester) async {
    FlutterScoutHelper.ensureRegistered();
    await tester.pumpWidget(const MaterialApp(home: DayGridScreen()));
    final runtime = FlutterScoutHelper.debugRuntime;
    String status() => tester
        .widget<Text>(find.byKey(const ValueKey('day_grid_status')))
        .data!;

    final controls = runtime.debugSnapshot().interactables;
    final named = controls
        .where((node) => node.id.contains('ai_smoke_1128_2111'))
        .toList();
    // One control carries the booking's name: the card, four slots tall.
    expect(named, hasLength(1), reason: '${[for (final n in controls) n.id]}');
    expect(named.single.id, 'btn.ai_smoke_1128_2111');
    expect(named.single.rect!.height, 240);
    // No slot is named after a line of the card that lies over it.
    for (final line in ['10_15am_11_15am', 'deep_tissue_massage']) {
      expect(controls.where((node) => node.id == 'btn.$line'), isEmpty);
    }

    final byHandle = await _withFrames(
      tester,
      () => runtime.debugTapTarget('btn.ai_smoke_1128_2111'),
    );
    expect(byHandle['ok'], isTrue, reason: '$byHandle');
    expect(status(), 'Status: opened AI Smoke 1128-2111');

    // A slot wholly under the card is still refused, and nothing is sent.
    final covered = runtime.debugSnapshot().interactables.firstWhere(
      (node) =>
          node.label == null &&
          !node.hitTestable &&
          named.single.rect!.contains(node.rect!.center),
    );
    final refused = await _withFrames(
      tester,
      () => runtime.debugTapTarget(covered.id),
    );
    expect(refused['ok'], isFalse, reason: '$refused');
    expect(status(), 'Status: opened AI Smoke 1128-2111');

    // A free slot beside the card still takes its tap.
    final free = runtime.debugSnapshot().interactables.firstWhere(
      (node) =>
          node.label == null &&
          node.hitTestable &&
          node.rect!.height == 58 &&
          node.rect!.left == named.single.rect!.left + 1,
    );
    final slot = await _withFrames(
      tester,
      () => runtime.debugTapTarget(free.id),
    );
    expect(slot['ok'], isTrue, reason: '$slot');
    expect(status(), startsWith('Status: new booking Testing Khor'));
  });

  testWidgets('the last line of a whole-card button is tapped by its text', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    await tester.pumpWidget(const MaterialApp(home: DayGridScreen()));
    final runtime = FlutterScoutHelper.debugRuntime;

    final tap = await _withFrames(
      tester,
      () => runtime.debugTapTextTarget('See who to call'),
    );
    expect(tap['ok'], isTrue, reason: '$tap');
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('day_grid_status'))).data,
      'Status: opened lapsed members',
    );
  });
}
