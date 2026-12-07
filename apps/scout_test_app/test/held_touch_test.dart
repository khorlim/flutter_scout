import 'package:flutter/material.dart';
import 'package:flutter_scout_helper/flutter_scout_helper.dart';
import 'package:flutter_test/flutter_test.dart';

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
  return result!;
}

/// A hold-to-lift card, like TunaiHoldDragSource: a long press lifts a copy
/// into the overlay that follows the pointer, and a Month button that
/// changes the view.
class _HoldDragScreen extends StatefulWidget {
  const _HoldDragScreen();

  @override
  State<_HoldDragScreen> createState() => _HoldDragScreenState();
}

class _HoldDragScreenState extends State<_HoldDragScreen> {
  final _portal = OverlayPortalController();
  final _pointer = ValueNotifier<Offset>(Offset.zero);
  int? _dragPointer;
  String view = 'day';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: (context) => ValueListenableBuilder<Offset>(
          valueListenable: _pointer,
          builder: (context, point, _) => Positioned(
            left: point.dx - 60,
            top: point.dy - 30,
            child: const IgnorePointer(
              child: SizedBox(
                width: 120,
                height: 60,
                child: ColoredBox(color: Colors.amber),
              ),
            ),
          ),
        ),
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerMove: (event) {
            if (event.pointer == _dragPointer) _pointer.value = event.position;
          },
          onPointerUp: (event) {
            if (event.pointer != _dragPointer) return;
            _dragPointer = null;
            _portal.hide();
          },
          child: Column(
            children: [
              const SizedBox(height: 40),
              Text('View: $view', key: const ValueKey('view')),
              FilledButton(
                onPressed: () => setState(() => view = 'month'),
                child: const Text('Month'),
              ),
              const SizedBox(height: 40),
              GestureDetector(
                key: const ValueKey('card'),
                onLongPressDown: (details) {},
                onLongPressStart: (details) {
                  _pointer.value = details.globalPosition;
                  _portal.show();
                },
                child: const SizedBox(
                  width: 200,
                  height: 80,
                  child: ColoredBox(
                    color: Colors.blue,
                    child: Center(child: Text('Booking')),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void trackPointer(int pointer) => _dragPointer = pointer;
}

void main() {
  testWidgets('a person holding a card does not stop Scout tapping Month', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    await tester.pumpWidget(const MaterialApp(home: _HoldDragScreen()));
    final runtime = FlutterScoutHelper.debugRuntime;
    final state = tester.state<_HoldDragScreenState>(
      find.byType(_HoldDragScreen),
    );

    final card = tester.getCenter(find.byKey(const ValueKey('card')));
    final hold = await tester.startGesture(card, pointer: 1);
    state.trackPointer(1);
    await tester.pump(const Duration(milliseconds: 600));
    await hold.moveBy(const Offset(40, 60));
    await tester.pump();

    // A refusal says a finger Scout did not send is down, and where.
    final missing = await _withFrames(
      tester,
      () => runtime.debugTapTarget('btn.week'),
    );
    final error = missing['structuredError']! as Map;
    expect(error['code'], 'target_not_found');
    expect(error['message'], contains('not sent by Scout'));
    final held = (error['details']! as Map)['heldPointers']! as List;
    expect((held.single as Map)['pointer'], 1);
    expect((held.single as Map)['wentDownOn'], 'tap.card');

    // Multi-touch: the app takes a second pointer, so Scout's tap lands.
    final tap = await _withFrames(
      tester,
      () => runtime.debugTapTarget('btn.month'),
    );
    expect(tap['ok'], isTrue, reason: '$tap');
    expect(find.text('View: month'), findsOneWidget);

    await hold.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a finger dragging a list keeps its content observed and a tap '
      'on it is refused as pointer_held_elsewhere', (tester) async {
    FlutterScoutHelper.ensureRegistered();
    var view = 'day';
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: ListView(
              key: const ValueKey('day_list'),
              children: [
                Text('View: $view'),
                FilledButton(
                  onPressed: () => setState(() => view = 'month'),
                  child: const Text('Month'),
                ),
                for (var i = 0; i < 40; i++)
                  SizedBox(height: 60, child: Text('Row $i')),
              ],
            ),
          ),
        ),
      ),
    );
    final runtime = FlutterScoutHelper.debugRuntime;
    final hold = await tester.startGesture(const Offset(200, 400), pointer: 1);
    await hold.moveBy(const Offset(0, -40));
    await tester.pump();
    await hold.moveBy(const Offset(0, -10));
    await tester.pump();

    // The list is drawn under the finger: Scout still sees its content.
    final month = runtime.debugSnapshot().interactables.where(
      (node) => node.id == 'btn.month',
    );
    expect(month, hasLength(1));
    expect(month.single.hitTestable, isFalse);

    // Flutter ignores pointers to the content while the drag holds the
    // list, so Scout refuses and names the finger, sending nothing.
    final refused = await _withFrames(
      tester,
      () => runtime.debugTapTarget('btn.month'),
    );
    final error = refused['structuredError']! as Map;
    expect(error['code'], 'pointer_held_elsewhere', reason: '$refused');
    expect(error['message'], contains('pointer 1'));
    final details = error['details']! as Map;
    expect(details['heldBy'], containsPair('pointer', 1));
    expect(details['heldBy'], containsPair('scrollable', 'scroll.day_list'));
    expect(details['activation'], {'dispatched': false});
    expect(view, 'day');

    // Once the finger lifts and the list settles, the same tap lands.
    await hold.up();
    await tester.pumpAndSettle();
    final tap = await _withFrames(
      tester,
      () => runtime.debugTapTarget('btn.month'),
    );
    expect(tap['ok'], isTrue, reason: '$tap');
    expect(view, 'month');
  });
}
