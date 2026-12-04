import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_scout_helper/flutter_scout_helper.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'reveal clips nested content behind a fixed footer and restores bounded failures',
    (tester) async {
      final runtime = FlutterScoutRuntime();
      final outer = ScrollController();
      final inner = ScrollController();
      addTearDown(outer.dispose);
      addTearDown(inner.dispose);
      var activations = 0;
      await tester.pumpWidget(_fixture(outer, inner, () => activations++));
      await tester.pump();

      final before = runtime.debugSnapshot();
      final target = before.interactables.singleWhere(
        (node) => node.key == 'clipped-form',
      );
      expect(target.rect!.top, 350);
      expect(target.rect!.bottom, lessThan(600));
      expect(target.visibleRect, isNull);
      expect(target.visibleFraction, 0);
      expect(target.suggestedTapPoint, isNull);
      expect(target.hitTestable, isFalse);
      expect(before.visibleText, isNot(contains('Form')));
      expect(before.offscreenText, contains('Form'));
      expect(
        runtime.debugResolveTarget('btn.clipped_form')['status'],
        'hidden',
      );

      final bounded = await _reveal(
        tester,
        runtime,
        distance: 20,
        maxActions: 1,
      );
      expect(bounded['ok'], isFalse);
      expect(bounded['stoppingReason'], 'distance_bound_exhausted');
      expect(bounded['actionsUsed'], 1);
      expect(bounded['distanceUsed'], 20);
      expect((bounded['restoration']! as Map)['result'], 'restored');
      expect(inner.offset, 0);
      expect(outer.offset, 0);
      expect(activations, 0);

      // Only the top ten pixels of this button are now inside the inner viewport.
      inner.jumpTo(60);
      await tester.pump();
      final partial = runtime.debugSnapshot().interactables.singleWhere(
        (node) => node.key == 'clipped-form',
      );
      expect(partial.visibleRect!.bottom, 300);
      expect(partial.visibleFraction, greaterThan(0));
      expect(partial.visibleFraction, lessThan(1));
      expect(partial.suggestedTapPoint!.dy, lessThan(300));
      inner.jumpTo(0);
      await tester.pump();

      final revealed = await _reveal(
        tester,
        runtime,
        distance: 150,
        maxActions: 4,
      );
      expect(revealed['ok'], isTrue, reason: '$revealed');
      expect(revealed['stoppingReason'], 'target_revealed');
      expect(revealed['actionsUsed'], 1);
      expect(inner.offset, 150);
      expect(outer.offset, 0);
      expect(activations, 0, reason: 'reveal must not activate the target');
      final after = runtime.debugSnapshot();
      expect(after.visibleText, contains('Form'));
      expect(after.offscreenText, isNot(contains('Form')));
      final visible = after.interactables.singleWhere(
        (node) => node.key == 'clipped-form',
      );
      expect(visible.visibleFraction, 1);
      expect(visible.hitTestable, isTrue);
      expect(
        runtime.debugResolveTarget('btn.clipped_form')['status'],
        'unique',
      );
    },
  );

  testWidgets(
    'a tap on a built control scrolled out of view names the reveal that '
    'shows it; reveal moves only its own list, no scope or anchor needed',
    (tester) async {
      final runtime = FlutterScoutRuntime();
      final members = ScrollController(initialScrollOffset: 900);
      final other = ScrollController(initialScrollOffset: 40);
      addTearDown(members.dispose);
      addTearDown(other.dispose);
      final tapped = <int>[];
      Widget list(String key, ScrollController controller, String prefix) =>
          Expanded(
            // Every row stays built while it is out of view.
            child: SingleChildScrollView(
              key: ValueKey(key),
              controller: controller,
              child: Column(
                children: [
                  for (var i = 0; i < 30; i++)
                    SizedBox(
                      height: 60,
                      child: TextButton(
                        onPressed: () => tapped.add(i),
                        child: Text('$prefix $i'),
                      ),
                    ),
                ],
              ),
            ),
          );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 400,
                height: 400,
                child: Row(
                  children: [
                    list('members', members, 'Admin'),
                    list('others', other, 'Other'),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Above the viewport (row 3 sits at 180 - 900 = -720).
      expect(runtime.debugResolveTarget('btn.admin_3')['status'], 'hidden');
      final refused = (await tester.runAsync(
        () => runtime.debugTapTarget('btn.admin_3'),
      ))!;
      expect(refused['ok'], isFalse);
      final error = refused['structuredError']! as Map;
      expect(error['code'], 'target_not_visible');
      final details = error['details']! as Map;
      final suggestion = (details['suggestedActions']! as List).single as Map;
      expect(suggestion['action'], {
        'method': 'reveal',
        'args': ['btn.admin_3'],
      });
      expect(suggestion['scrollRegions'], ['scroll.members']);
      expect(details['nextStep'], contains('"method":"reveal"'));
      expect(tapped, isEmpty);

      // Two scroll regions and the default direction (down) would make the
      // search refuse; a built handle needs neither.
      final up = await _runReveal(tester, runtime, {
        'target': 'btn.admin_3',
        'direction': 'down',
        'timeoutMs': '4000',
      });
      expect(up['ok'], isTrue, reason: '$up');
      expect(up['strategy'], 'scroll_ancestors_to_target');
      expect(up['stoppingReason'], 'target_revealed');
      expect(up['direction'], 'up');
      expect(up['actionsUsed'], 1);
      // The shortest move: the row's top meets the viewport's top.
      expect(members.offset, closeTo(180, 0.5));
      expect(other.offset, closeTo(40, 0.5));
      expect(runtime.debugResolveTarget('btn.admin_3')['status'], 'unique');
      expect(tapped, isEmpty, reason: 'reveal must not activate the target');

      // Below the viewport: the row's bottom meets the viewport's bottom.
      final down = await _runReveal(tester, runtime, {
        'target': 'btn.admin_20',
        'direction': 'down',
        'timeoutMs': '4000',
      });
      expect(down['ok'], isTrue, reason: '$down');
      expect(down['direction'], 'down');
      expect(members.offset, closeTo(21 * 60 - 400, 0.5));
      expect(other.offset, closeTo(40, 0.5));

      // Bounded: a move longer than maxDistance is refused before it starts.
      final bounded = await _runReveal(tester, runtime, {
        'target': 'btn.admin_0',
        'distance': '100',
        'maxActions': '1',
        'timeoutMs': '4000',
      });
      expect(bounded['ok'], isFalse);
      expect(bounded['stoppingReason'], 'distance_bound_exhausted');
      expect(bounded['actionsUsed'], 0);
      expect(members.offset, closeTo(21 * 60 - 400, 0.5));
      expect(tapped, isEmpty);
    },
  );

  testWidgets(
    'reveal reaches a row inside a non-scrolling group list nested in the '
    'list that scrolls (a settings sidebar)',
    (tester) async {
      final runtime = FlutterScoutRuntime();
      final sidebar = ScrollController();
      addTearDown(sidebar.dispose);
      Widget group(int g, int rows) => ListView(
        // A group list that never scrolls on its own: max extent 0.
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        children: [
          for (var i = 0; i < rows; i++)
            SizedBox(
              height: 56,
              child: TextButton(
                onPressed: () {},
                child: Text('Group $g row $i'),
              ),
            ),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 300,
                height: 400,
                child: ListView(
                  key: const ValueKey('sidebar'),
                  controller: sidebar,
                  // Keep every group built while it is out of view.
                  scrollCacheExtent: const ScrollCacheExtent.pixels(2000),
                  children: [
                    for (var g = 0; g < 4; g++) ...[
                      const SizedBox(height: 20),
                      group(g, 4),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Group 3 row 2 sits at 4 * 20 + 3 * 224 + 2 * 56 = 864.
      expect(
        runtime.debugResolveTarget('btn.group_3_row_2')['status'],
        'hidden',
      );
      final revealed = await _runReveal(tester, runtime, {
        'target': 'btn.group_3_row_2',
        'timeoutMs': '4000',
      });
      expect(revealed['ok'], isTrue, reason: '$revealed');
      expect(revealed['strategy'], 'scroll_ancestors_to_target');
      // The shortest move: the row's bottom meets the sidebar's bottom.
      expect(sidebar.offset, closeTo(864 + 56 - 400, 0.5));
      expect(
        runtime.debugResolveTarget('btn.group_3_row_2')['status'],
        'unique',
      );
    },
  );

  testWidgets('reveal does not scroll clipped content through a modal', (
    tester,
  ) async {
    final runtime = FlutterScoutRuntime();
    final outer = ScrollController();
    final inner = ScrollController();
    addTearDown(outer.dispose);
    addTearDown(inner.dispose);
    var activations = 0;
    await tester.pumpWidget(_fixture(outer, inner, () => activations++));
    await tester.pump();
    unawaited(
      showDialog<void>(
        context: tester.element(find.byKey(const ValueKey('clipped-form'))),
        builder: (context) =>
            const AlertDialog(title: Text('Blocking confirmation')),
      ),
    );
    await tester.pumpAndSettle();

    final blocked = await _reveal(
      tester,
      runtime,
      distance: 150,
      maxActions: 4,
    );
    expect(blocked['ok'], isFalse);
    expect(blocked['stoppingReason'], 'unsafe_initial_resolution');
    expect((blocked['resolution']! as Map)['status'], 'wrongSurface');
    expect(blocked['scrollRegionsAttempted'], isEmpty);
    expect(inner.offset, 0);
    expect(outer.offset, 0);
    expect(activations, 0);
  });
}

Widget _fixture(
  ScrollController outer,
  ScrollController inner,
  VoidCallback onPressed,
) => MaterialApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 400,
        height: 400,
        child: SingleChildScrollView(
          key: const ValueKey('outer-scroll'),
          controller: outer,
          child: Column(
            children: [
              SizedBox(
                height: 300,
                child: SingleChildScrollView(
                  key: const ValueKey('inner-scroll'),
                  controller: inner,
                  child: Column(
                    children: [
                      const SizedBox(height: 350),
                      SizedBox(
                        height: 48,
                        child: ElevatedButton(
                          key: const ValueKey('clipped-form'),
                          onPressed: onPressed,
                          child: const Text('Form'),
                        ),
                      ),
                      const SizedBox(height: 250),
                    ],
                  ),
                ),
              ),
              Container(
                height: 100,
                color: Colors.blue,
                child: const Center(child: Text('Fixed footer')),
              ),
              const SizedBox(height: 300),
            ],
          ),
        ),
      ),
    ),
  ),
);

Future<Map<String, Object?>> _reveal(
  WidgetTester tester,
  FlutterScoutRuntime runtime, {
  required int distance,
  required int maxActions,
}) => _runReveal(tester, runtime, {
  'text': 'Form',
  'within': 'scroll.inner_scroll',
  'direction': 'down',
  'distance': '$distance',
  'maxActions': '$maxActions',
  'timeoutMs': '4000',
});

Future<Map<String, Object?>> _runReveal(
  WidgetTester tester,
  FlutterScoutRuntime runtime,
  Map<String, String> params,
) async {
  Map<String, Object?>? result;
  Object? failure;
  var completed = false;
  unawaited(
    runtime
        .debugReveal(params)
        .then(
          (value) {
            result = value;
            completed = true;
          },
          onError: (Object error) {
            failure = error;
            completed = true;
          },
        ),
  );
  for (var frame = 0; frame < 240 && !completed; frame++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (failure != null) throw failure!;
  expect(completed, isTrue, reason: 'reveal exceeded the test frame bound');
  return result!;
}
