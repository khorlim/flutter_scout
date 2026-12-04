import 'package:flutter/material.dart';
import 'package:flutter_scout_helper/flutter_scout_helper.dart';
import 'package:flutter_test/flutter_test.dart';

// dismiss closes what is on top by one safe means and says whether it is gone.

/// Runs dismiss while frames keep coming, as on a device, so what it closed
/// is gone before Scout takes its after snapshot.
Future<Map<String, Object?>> _dismiss(WidgetTester tester) async {
  Map<String, Object?>? result;
  Object? error;
  FlutterScoutHelper.debugRuntime
      .debugDismiss(const {'waitMs': '1500', 'lateWaitMs': '0'})
      .then((value) => result = value, onError: (Object e) => error = e);
  for (var i = 0; i < 600 && result == null && error == null; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  if (error != null) throw error!;
  expect(result, isNotNull, reason: 'dismiss never completed');
  await tester.pumpAndSettle();
  return result!;
}

Map<String, Object?> _dismissal(Map<String, Object?> result) =>
    Map<String, Object?>.from(result['dismissal']! as Map);

Object? _code(Map<String, Object?> result) =>
    (result['error'] as Map?)?['code'];

Object? _dispatched(Map<String, Object?> result) =>
    (result['activation'] as Map?)?['dispatched'];

/// A search field whose suggestions show while it has focus, drawn in the
/// overlay with no barrier (as a sidebar search's suggestion list is).
class _SearchWithSuggestions extends StatefulWidget {
  const _SearchWithSuggestions();

  @override
  State<_SearchWithSuggestions> createState() => _SearchWithSuggestionsState();
}

class _SearchWithSuggestionsState extends State<_SearchWithSuggestions> {
  final _focus = FocusNode();
  final _portal = OverlayPortalController();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (_focus.hasFocus) {
        _portal.show();
      } else {
        _portal.hide();
      }
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: _portal,
    overlayChildBuilder: (context) => const Positioned(
      top: 60,
      left: 0,
      width: 240,
      child: Material(
        child: Column(
          children: [Text('Suggest Home'), Text('Suggest History')],
        ),
      ),
    ),
    child: TextField(focusNode: _focus),
  );
}

void main() {
  testWidgets('a dismissible dialog route is popped and reported closed', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('Settings')),
      ),
    );
    showDialog<void>(
      context: navigator.currentContext!,
      builder: (_) => const AlertDialog(content: Text('Saved')),
    );
    await tester.pumpAndSettle();

    final result = await _dismiss(tester);
    expect(result['ok'], isTrue, reason: '$result');
    expect(result['result'], 'closed');
    final dismissal = _dismissal(result);
    expect(dismissal['means'], 'navigator_maybe_pop');
    expect(dismissal['targetGone'], isTrue);
    expect((dismissal['target']! as Map)['kind'], 'route');
    expect((dismissal['target']! as Map)['routeType'], 'DialogRoute');
    expect(find.text('Saved'), findsNothing);
    expect(find.text('Settings'), findsOneWidget);
  });

  testWidgets('a dialog that declines to pop is reported, nothing sent', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('Settings')),
      ),
    );
    showDialog<void>(
      context: navigator.currentContext!,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text('Failed to save changes'),
          actions: [TextButton(onPressed: null, child: Text('OK'))],
        ),
      ),
    );
    await tester.pumpAndSettle();

    final result = await _dismiss(tester);
    expect(result['ok'], isFalse, reason: '$result');
    expect(_code(result), 'no_safe_dismiss');
    expect(_dispatched(result), isFalse);
    expect(_dismissal(result)['reason'], 'route_declines_pop');
    expect(find.text('Failed to save changes'), findsOneWidget);
  });

  Future<OverlayEntry> showBarrierOverlay(
    WidgetTester tester, {
    required bool closesOnTap,
  }) async {
    final overlay = GlobalKey<OverlayState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Overlay(
            key: overlay,
            initialEntries: [
              OverlayEntry(
                builder: (_) => Center(
                  child: TextButton(
                    onPressed: () {},
                    child: const Text('Back to list'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Stack(
        children: [
          ModalBarrier(
            dismissible: true,
            color: Colors.black26,
            onDismiss: () {
              if (closesOnTap) entry.remove();
            },
          ),
          const Center(
            child: Material(
              child: SizedBox(width: 200, height: 80, child: Text('Panel')),
            ),
          ),
        ],
      ),
    );
    overlay.currentState!.insert(entry);
    await tester.pumpAndSettle();
    return entry;
  }

  testWidgets('a custom overlay closes by one tap on its own barrier', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    await showBarrierOverlay(tester, closesOnTap: true);

    final result = await _dismiss(tester);
    expect(result['ok'], isTrue, reason: '$result');
    final dismissal = _dismissal(result);
    expect(dismissal['means'], 'barrier_tap');
    expect((dismissal['target']! as Map)['kind'], 'barrier_overlay');
    expect(dismissal['targetGone'], isTrue);
    expect(dismissal['hitPath'], isNotEmpty);
    expect(find.text('Panel'), findsNothing);
    expect(find.text('Back to list'), findsOneWidget);
  });

  testWidgets('an overlay still there after the barrier tap is not closed', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    final entry = await showBarrierOverlay(tester, closesOnTap: false);

    final result = await _dismiss(tester);
    expect(result['ok'], isFalse, reason: '$result');
    expect(_code(result), 'dismiss_not_closed');
    expect(_dispatched(result), isTrue);
    expect(result['result'], 'not_closed');
    final dismissal = _dismissal(result);
    expect(dismissal['means'], 'barrier_tap');
    expect(dismissal['targetGone'], isFalse);
    expect(dismissal['closed'], isFalse);
    expect(find.text('Panel'), findsOneWidget);
    entry.remove();
  });

  testWidgets('a focused field is unfocused and its suggestions close', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(children: [_SearchWithSuggestions(), Text('Orders')]),
        ),
      ),
    );
    await tester.showKeyboard(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(find.text('Suggest Home'), findsOneWidget);

    final result = await _dismiss(tester);
    expect(result['ok'], isTrue, reason: '$result');
    final dismissal = _dismissal(result);
    expect(dismissal['means'], 'unfocused_field');
    expect((dismissal['target']! as Map)['kind'], 'focused_field');
    expect(dismissal['closedText'], contains('Suggest Home'));
    expect(find.text('Suggest Home'), findsNothing);
    expect(find.text('Orders'), findsOneWidget);
  });

  testWidgets('nothing on top sends nothing and never pops the page', (
    tester,
  ) async {
    FlutterScoutHelper.ensureRegistered();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('Home')),
      ),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Detail')),
      ),
    );
    await tester.pumpAndSettle();

    final result = await _dismiss(tester);
    expect(result['ok'], isFalse, reason: '$result');
    expect(_code(result), 'nothing_to_dismiss');
    expect(_dispatched(result), isFalse);
    final target = _dismissal(result)['target']! as Map;
    expect(target['kind'], 'none');
    expect((target['page']! as Map)['routeType'], 'MaterialPageRoute');
    expect(
      (result['error'] as Map?)?['message'],
      contains('go back with back'),
    );
    expect(find.text('Detail'), findsOneWidget);
  });
}
