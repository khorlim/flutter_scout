part of 'flutter_scout_binding.dart';

// part: pointers Scout did not send that are held down on the app, the
// Scrollable such a pointer is dragging, and the facts a refused target
// reports about them.

/// Scout's own pointers start here; anything below came from the platform (a
/// person's finger, a simulator touch tool, a mouse button held down).
const int _syntheticPointerBase = 1000000;

/// The most held pointers a failure reports; a hand has five fingers.
const int _maxReportedHeldPointers = 5;

/// A pointer someone other than Scout holds down on the app.
class _HeldPointer {
  _HeldPointer({
    required this.pointer,
    required this.kind,
    required this.downPosition,
    required this.downAt,
  }) : position = downPosition;

  final int pointer;
  final PointerDeviceKind kind;
  final Offset downPosition;
  final DateTime downAt;
  Offset position;

  int get heldMs => DateTime.now().difference(downAt).inMilliseconds;

  String get summary =>
      'pointer $pointer (${kind.name}, not sent by Scout; down at '
      '${_point(downPosition)}, held $heldMs ms)';

  static String _point(Offset point) =>
      '(${point.dx.toStringAsFixed(0)}, ${point.dy.toStringAsFixed(0)})';
}

/// A Scrollable's own pointer gate that ignores pointers to the content
/// because the Scrollable is being dragged, while [pointer], which went down
/// inside the Scrollable, is still held.
class _HeldScrollGate {
  const _HeldScrollGate({required this.scrollable, required this.pointer});

  final Element scrollable;
  final _HeldPointer pointer;
}

extension _RuntimeHeldPointers on FlutterScoutRuntime {
  /// A global route only observes: it cannot take part in, win or block any
  /// gesture.
  void _installHeldPointerRoute() {
    if (_heldPointerRouteInstalled) return;
    GestureBinding.instance.pointerRouter.addGlobalRoute(_trackHeldPointer);
    _heldPointerRouteInstalled = true;
  }

  void _trackHeldPointer(PointerEvent event) {
    if (event.pointer >= _syntheticPointerBase) return;
    if (event is PointerDownEvent) {
      _heldPointers[event.pointer] = _HeldPointer(
        pointer: event.pointer,
        kind: event.kind,
        downPosition: event.position,
        downAt: DateTime.now(),
      );
    } else if (event is PointerMoveEvent) {
      _heldPointers[event.pointer]?.position = event.position;
    } else if (event is PointerUpEvent ||
        event is PointerCancelEvent ||
        event is PointerRemovedEvent) {
      _heldPointers.remove(event.pointer);
    }
  }

  /// Whether the [IgnorePointer] at [element] hides its subtree. A
  /// Scrollable's own gate held by a dragging pointer does not: the content
  /// stays on screen under the finger, it only takes no pointers until the
  /// finger lifts. Every other ignoring IgnorePointer hides, as before
  /// (content mid-animation or deliberately switched off).
  bool _ignorePointerHidesSubtree(Element element) =>
      _ignoresPointer(element) && _heldScrollGate(element) == null;

  /// The held pointer dragging the Scrollable whose own gate is [element],
  /// when [element] is such a gate, it ignores pointers, and a pointer Scout
  /// did not send went down inside that Scrollable and is still held.
  _HeldScrollGate? _heldScrollGate(Element element) {
    if (_heldPointers.isEmpty) return null;
    final widget = element.widget;
    if (widget is! IgnorePointer || widget.key is! GlobalKey) return null;
    if (!_ignoresPointer(element)) return null;
    // Scrollable builds RawGestureDetector > Semantics > IgnorePointer, the
    // detector being its notificationContext; the detector's own Listener
    // and gesture semantics lie between them in the element tree.
    Element? detector;
    var depth = 0;
    element.visitAncestorElements((ancestor) {
      if (ancestor.widget is RawGestureDetector) {
        detector = ancestor;
        return false;
      }
      return ++depth < 6;
    });
    final found = detector;
    if (found == null) return null;
    final state = found.findAncestorStateOfType<ScrollableState>();
    if (state == null || !identical(state.notificationContext, found)) {
      return null;
    }
    final rect = _rectFor(state.context as Element);
    if (rect == null) return null;
    for (final held in _heldPointers.values) {
      if (rect.contains(held.downPosition)) {
        return _HeldScrollGate(
          scrollable: state.context as Element,
          pointer: held,
        );
      }
    }
    return null;
  }

  /// [blocker]'s held-scroll gate, read through its debug creator (Scout runs
  /// in debug builds); null when [blocker] is not one.
  _HeldScrollGate? _heldScrollGateForRender(RenderObject blocker) {
    if (_heldPointers.isEmpty) return null;
    final creator = blocker.debugCreator;
    if (creator is! DebugCreator) return null;
    return _heldScrollGate(creator.element);
  }

  /// Facts about the pointers Scout did not send that are held down now, for
  /// a refused input: where each went down, on which observed control, and
  /// for how long.
  List<Map<String, Object?>> _heldPointerFacts(ScoutSnapshot snapshot) => [
    for (final held in _heldPointers.values.take(_maxReportedHeldPointers))
      {
        'pointer': held.pointer,
        'kind': held.kind.name,
        'sentBy': 'not_scout',
        'downAt': [held.downPosition.dx, held.downPosition.dy],
        'position': [held.position.dx, held.position.dy],
        'heldMs': held.heldMs,
        'wentDownOn': ?_controlAt(snapshot, held.downPosition),
      },
  ];

  /// The handle of the smallest observed control under [point].
  String? _controlAt(ScoutSnapshot snapshot, Offset point) {
    ScoutNode? best;
    for (final node in [...snapshot.interactables, ...snapshot.fields]) {
      final rect = node.rect;
      if (rect == null || !rect.contains(point)) continue;
      if (best == null || _rectArea(rect) < _rectArea(best.rect!)) best = node;
    }
    return best?.id;
  }

  /// What a held scroll gate is, for a refusal: the pointer and the
  /// Scrollable it drags, named by its observed handle when it has one.
  Map<String, Object?> _heldScrollGateJson(
    _HeldScrollGate gate,
    ScoutSnapshot snapshot,
  ) {
    final rect = _rectFor(gate.scrollable);
    String? handle;
    if (rect != null) {
      for (final region in snapshot.scrollables) {
        final bounds = region['rect'];
        if (bounds is! List || bounds.length != 4) continue;
        final values = [for (final value in bounds) (value as num).toDouble()];
        if ((values[0] - rect.left).abs() < 0.5 &&
            (values[1] - rect.top).abs() < 0.5 &&
            (values[2] - rect.width).abs() < 0.5 &&
            (values[3] - rect.height).abs() < 0.5) {
          handle = region['id']?.toString();
          break;
        }
      }
    }
    return {
      'pointer': gate.pointer.pointer,
      'by': 'scroll_drag',
      'scrollable': ?handle,
      if (rect != null)
        'scrollableRect': [rect.left, rect.top, rect.width, rect.height],
    };
  }
}
