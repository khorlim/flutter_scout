part of 'flutter_scout_binding.dart';

// part: dismiss. What is on top of the app, the one safe means that closes
// it, and a receipt that says whether it closed.

/// What `dismiss` found on top of the app. At most one of [contextMenu],
/// [barrier], [route] and [focusedField] is set: the topmost.
class _DismissTop {
  const _DismissTop({
    this.contextMenu = false,
    this.barrier,
    this.route,
    this.focusedField,
    this.page,
  });

  /// A text-selection toolbar or context menu is open.
  final bool contextMenu;

  /// A blocking [ModalBarrier] drawn above the top route of its own
  /// navigator, and above any surface route: a custom overlay's scrim, not a
  /// route's own barrier.
  final Element? barrier;

  /// The topmost surface route: a popup, a non-opaque route or a full-screen
  /// dialog, never the first route of its navigator.
  final ModalRoute<Object?>? route;

  /// The focused text field, when no menu, overlay or surface route is on
  /// top of the page.
  final EditableTextState? focusedField;

  /// The topmost page route (opaque, not a surface), for the answer when
  /// nothing can be dismissed.
  final Route<Object?>? page;
}

extension _RuntimeDismiss on FlutterScoutRuntime {
  static const _contextToolbarTypes = {
    AdaptiveTextSelectionToolbar,
    TextSelectionToolbar,
    DesktopTextSelectionToolbar,
    CupertinoAdaptiveTextSelectionToolbar,
    CupertinoTextSelectionToolbar,
    CupertinoDesktopTextSelectionToolbar,
  };

  /// A text-selection toolbar or context menu is open: one of the framework
  /// toolbars that default and adaptive context menus are built from is
  /// mounted.
  bool _contextMenuShown(Element root) {
    var shown = false;
    void visit(Element element) {
      if (shown) return;
      if (_contextToolbarTypes.contains(element.widget.runtimeType)) {
        shown = true;
        return;
      }
      element.visitChildElements(visit);
    }

    visit(root);
    return shown;
  }

  void _closeContextMenus(Element root) {
    ContextMenuController.removeAny();
    void visit(Element element) {
      if (element is StatefulElement && element.state is EditableTextState) {
        (element.state as EditableTextState).hideToolbar();
      }
      element.visitChildElements(visit);
    }

    visit(root);
  }

  /// The top present route of [navigator]. `popUntil` asks its predicate
  /// about the top present route first and pops nothing when the predicate
  /// holds, so this reads the route without changing the stack.
  Route<Object?>? _topRoute(NavigatorState navigator) {
    Route<Object?>? top;
    navigator.popUntil((route) {
      top = route;
      return true;
    });
    return top;
  }

  bool _isSurfaceRoute(Route<Object?> route) =>
      route is ModalRoute<Object?> &&
      !route.isFirst &&
      (route is PopupRoute<Object?> ||
          !route.opaque ||
          (route is PageRoute<Object?> && route.fullscreenDialog));

  NavigatorState? _nearestNavigator(Element element) {
    NavigatorState? navigator;
    element.visitAncestorElements((ancestor) {
      if (ancestor is StatefulElement && ancestor.state is NavigatorState) {
        navigator = ancestor.state as NavigatorState;
        return false;
      }
      return true;
    });
    return navigator;
  }

  /// Finds what is on top, by paint order: the order of a depth-first walk
  /// of the visible element tree is the order overlay entries and stack
  /// children paint in.
  _DismissTop _dismissTop(Element root) {
    if (_contextMenuShown(root)) return const _DismissTop(contextMenu: true);
    final ordinals = <Element, int>{};
    final navigators = <NavigatorState>[];
    final barriers = <Element>[];
    var next = 0;
    _walkVisible(root, (element) {
      ordinals[element] = next++;
      if (element is StatefulElement && element.state is NavigatorState) {
        navigators.add(element.state as NavigatorState);
      }
      final widget = element.widget;
      if (widget is ModalBarrier && _isBlockingModalBarrierWidget(widget)) {
        final rect = _rectFor(element);
        if (rect != null && _visibleRectFor(rect) != null) {
          barriers.add(element);
        }
      }
    });
    int? contentOrdinal(Route<Object?>? route) {
      if (route is! ModalRoute<Object?>) return null;
      final context = route.subtreeContext;
      return context is Element ? ordinals[context] : null;
    }

    final tops = <NavigatorState, Route<Object?>>{};
    ModalRoute<Object?>? surface;
    var surfaceOrdinal = -1;
    Route<Object?>? page;
    var pageOrdinal = -1;
    for (final navigator in navigators) {
      final top = _topRoute(navigator);
      if (top == null) continue;
      tops[navigator] = top;
      final ordinal = contentOrdinal(top);
      if (ordinal == null) continue;
      if (_isSurfaceRoute(top)) {
        if (ordinal > surfaceOrdinal) {
          surface = top as ModalRoute<Object?>;
          surfaceOrdinal = ordinal;
        }
      } else if (ordinal > pageOrdinal) {
        page = top;
        pageOrdinal = ordinal;
      }
    }
    // A route's own barrier paints just before its content. A barrier that
    // paints after the content of its navigator's top route (or that has no
    // navigator) belongs to no route.
    Element? barrier;
    var barrierOrdinal = -1;
    for (final element in barriers) {
      final ordinal = ordinals[element]!;
      final owner = _nearestNavigator(element);
      if (owner != null) {
        final ownerTop = contentOrdinal(tops[owner]);
        if (ownerTop == null || ordinal < ownerTop) continue;
      }
      if (ordinal > barrierOrdinal) {
        barrier = element;
        barrierOrdinal = ordinal;
      }
    }
    if (barrier != null && barrierOrdinal > surfaceOrdinal) {
      return _DismissTop(barrier: barrier, page: page);
    }
    if (surface != null) return _DismissTop(route: surface, page: page);
    final focusContext = FocusManager.instance.primaryFocus?.context;
    final field = focusContext?.findAncestorStateOfType<EditableTextState>();
    final focused =
        field != null &&
            field.mounted &&
            ordinals.containsKey(field.context as Element)
        ? field
        : null;
    return _DismissTop(focusedField: focused, page: page);
  }

  Map<String, Object?> _dismissRouteFacts(Route<Object?> route) {
    final name = route.settings.name;
    return <String, Object?>{
      'routeType': _typeName(route).split('<').first,
      if (name != null && name.isNotEmpty)
        'routeName': _redactSensitiveText(name),
      'popup': route is PopupRoute<Object?>,
      if (route is ModalRoute<Object?>) ...{
        'opaque': route.opaque,
        'barrierDismissible': route.barrierDismissible,
      },
      if (route is PageRoute<Object?> && route.fullscreenDialog)
        'fullscreenDialog': true,
      'popDisposition': route.popDisposition.name,
      'isFirst': route.isFirst,
    };
  }

  String? _fieldIdFor(ScoutSnapshot snapshot, EditableTextState field) {
    for (final node in snapshot.fields) {
      if (identical(node._editableState, field)) return node.id;
    }
    return null;
  }

  /// Facts about [top] for the receipt. The surface label is the snapshot's
  /// guess, not a fact about the route.
  Map<String, Object?> _describeDismissTop(
    _DismissTop top,
    ScoutSnapshot snapshot,
  ) {
    final label = snapshot.activeSurface?['label'];
    if (top.contextMenu) {
      return const <String, Object?>{'kind': 'context_menu'};
    }
    if (top.barrier case final barrier?) {
      final rect = _rectFor(barrier);
      return <String, Object?>{
        'kind': 'barrier_overlay',
        'dismissible': (barrier.widget as ModalBarrier).dismissible,
        if (rect != null)
          'rect': [rect.left, rect.top, rect.width, rect.height],
        'label': ?label,
      };
    }
    if (top.route case final route?) {
      return <String, Object?>{
        'kind': 'route',
        ..._dismissRouteFacts(route),
        'label': ?label,
      };
    }
    if (top.focusedField case final field?) {
      return <String, Object?>{
        'kind': 'focused_field',
        'field': ?_fieldIdFor(snapshot, field),
      };
    }
    return <String, Object?>{
      'kind': 'none',
      if (top.page case final page?) 'page': _dismissRouteFacts(page),
    };
  }

  /// Closes what is on top by the one safe means its kind has, and reports
  /// whether it is gone after settling:
  ///
  /// * a context menu or text-selection toolbar closes as Escape closes it;
  /// * a custom overlay's dismissible barrier gets one tap at a point whose
  ///   hit test reaches that barrier first (a tap outside, never on a
  ///   control);
  /// * a surface route (dialog, sheet, popup menu, non-opaque route) is
  ///   popped by its navigator's `maybePop`, which honours `PopScope`;
  /// * a focused text field with nothing over the page is unfocused, as a
  ///   tap outside it does on desktop, and counts as closed only when
  ///   something on screen went with it.
  ///
  /// A page is never popped (that is `back`) and no app control is tapped.
  /// When nothing is on top, or nothing safe closes it, nothing is sent and
  /// the answer says what is on top. One input, never retried.
  Future<developer.ServiceExtensionResponse> _handleDismiss(
    String method,
    Map<String, String> params,
  ) async {
    try {
      _markRequestPhaseUnavailable(
        'match',
        'not_applicable:dismiss_has_no_widget_selector',
      );
      final before = _snapshot();
      final root = WidgetsBinding.instance.rootElement;
      if (root == null) {
        return _fail('no_root', 'No root element is attached.');
      }
      final top = _dismissTop(root);
      final target = _describeDismissTop(top, before);

      final String means;
      final meansFacts = <String, Object?>{};
      bool Function() gone;
      if (top.contextMenu) {
        means = 'closed_context_menu';
        _drawInput((overlay) => overlay.dismiss());
        await _inRequestPhaseAsync<void>(
          'dispatch',
          () async => _closeContextMenus(root),
        );
        gone = () => !_contextMenuShown(root);
      } else if (top.barrier case final barrier?) {
        if (!(barrier.widget as ModalBarrier).dismissible) {
          return _dismissRefused(
            before,
            target,
            code: 'no_safe_dismiss',
            reason: 'barrier_not_dismissible',
            message:
                'A custom overlay with a barrier that ignores outside taps is '
                'on top. Nothing was sent. Close it with its own control '
                '(dismissal.closeControls), by an explicit decision.',
          );
        }
        final hit = _barrierTapPoint(barrier);
        if (hit == null) {
          return _dismissRefused(
            before,
            target,
            code: 'no_safe_dismiss',
            reason: 'no_point_hits_only_the_barrier',
            message:
                'A custom overlay with a dismissible barrier is on top, but no '
                'point of the barrier is free of the content drawn over it. '
                'Nothing was sent.',
          );
        }
        means = 'barrier_tap';
        meansFacts['point'] = [hit.point.dx, hit.point.dy];
        meansFacts['hitPath'] = hit.hitPath;
        _drawInput((overlay) => overlay.dismiss());
        await _dispatchTap(hit.point);
        gone = () {
          if (!barrier.mounted) return true;
          final rect = _rectFor(barrier);
          return rect == null || _visibleRectFor(rect) == null;
        };
      } else if (top.route case final route?) {
        final disposition = route.popDisposition;
        if (disposition != RoutePopDisposition.pop) {
          return _dismissRefused(
            before,
            target,
            code: 'no_safe_dismiss',
            reason: disposition == RoutePopDisposition.doNotPop
                ? 'route_declines_pop'
                : 'route_would_bubble',
            message: disposition == RoutePopDisposition.doNotPop
                ? 'The top ${target['routeType']} declines to pop (PopScope '
                      'canPop: false). Nothing was sent. Close it with its own '
                      'control (dismissal.closeControls), by an explicit '
                      'decision.'
                : 'The top ${target['routeType']} would hand the pop to the '
                      'platform. Nothing was sent.',
          );
        }
        means = 'navigator_maybe_pop';
        _drawInput((overlay) => overlay.dismiss());
        final navigator = route.navigator;
        meansFacts['maybePop'] = await _inRequestPhaseAsync<bool>(
          'dispatch',
          () async => (await navigator?.maybePop()) ?? false,
        );
        gone = () => !route.isActive;
      } else if (top.focusedField case final field?) {
        means = 'unfocused_field';
        _drawInput((overlay) => overlay.dismiss());
        final node = field.widget.focusNode;
        await _inRequestPhaseAsync<void>('dispatch', () async {
          node.unfocus();
        });
        gone = () => !node.hasFocus;
      } else {
        final page = top.page;
        return _dismissRefused(
          before,
          target,
          code: 'nothing_to_dismiss',
          reason: 'nothing_on_top',
          message:
              'No menu, overlay, dialog, sheet, popup or focused field is on '
              'top. Nothing was sent.'
              '${page != null && !page.isFirst ? ' The top route is a page: '
                        'go back with back.' : ''}',
          listCloseControls: false,
        );
      }

      final actionSnapshot = await _snapshotAfterAction(before, params);
      final after = actionSnapshot.snapshot;
      final changed = _changed(before, after);
      final targetGone = gone();
      final closedText = [
        for (final text in before.visibleText)
          if (!after.visibleText.contains(text)) text,
      ];
      final afterTargets = {
        for (final node in [...after.interactables, ...after.textTargets])
          node.id,
      };
      final removedTargets = [
        for (final node in [...before.interactables, ...before.textTargets])
          if (!afterTargets.contains(node.id)) node.id,
      ];
      final keyboardClosed = after.viewInsets.bottom < before.viewInsets.bottom;
      final beforeInstances = {
        for (final overlay in before.overlays) overlay['instance'],
      };
      final newSurfaces = [
        for (final overlay in after.overlays)
          if (overlay['instance'] is int &&
              !beforeInstances.contains(overlay['instance']) &&
              overlay['kind'] != 'modalBarrier')
            <String, Object?>{
              'kind': overlay['kind'],
              'widgetType': overlay['widgetType'],
              'label': ?overlay['label'],
            },
      ];
      // Unfocusing always takes the focus; it closed something only when
      // something on screen went with it.
      final somethingClosed =
          closedText.isNotEmpty || removedTargets.isNotEmpty || keyboardClosed;
      final closed =
          targetGone && (means != 'unfocused_field' || somethingClosed);
      final topAfter = _describeDismissTop(_dismissTop(root), after);
      final dismissal = <String, Object?>{
        'target': target,
        'means': means,
        ...meansFacts,
        'targetGone': targetGone,
        'closed': closed,
        if (closedText.isNotEmpty) 'closedText': closedText.take(8).toList(),
        if (removedTargets.isNotEmpty)
          'removedTargets': removedTargets.take(8).toList(),
        if (keyboardClosed) 'keyboardClosed': true,
        if (newSurfaces.isNotEmpty) 'newSurfaces': newSurfaces,
        'topAfter': topAfter,
        if (!closed) 'closeControls': _closeControlCandidates(after),
      };
      final payload = <String, Object?>{
        'action': 'dismiss',
        ..._stabilityResponseFields(actionSnapshot.stability),
        if (actionSnapshot.lateChangeObserved) 'lateChangeObserved': true,
        'lateWindow': ?actionSnapshot.lateWindow,
        if (actionSnapshot.activityObserved) ...{
          'activityObserved': true,
          if (actionSnapshot.transientViewSignatures.isNotEmpty)
            'transientViewSignatures': actionSnapshot.transientViewSignatures,
        },
        'dismissal': dismissal,
        'activation': <String, Object?>{
          'dispatched': true,
          'observedChange': changed,
        },
        'before': before.summaryJson(),
        'after': after.summaryJson(),
        'delta': _delta(before, after),
        'recentErrors': _recentErrors(),
      };
      if (!closed) {
        return _fail(
          'dismiss_not_closed',
          means == 'unfocused_field' && targetGone
              ? 'dismiss unfocused the field, but nothing on screen closed '
                    'with it. Nothing was retried. Observe, reconcile, then '
                    'decide.'
              : 'dismiss sent $means, but the ${target['kind']} it targeted '
                    'is still there after settling. Nothing was retried. '
                    'Observe, reconcile, then decide.',
          extra: {...payload, 'result': 'not_closed'},
        );
      }
      return _ok({
        ...payload,
        'result': newSurfaces.isEmpty ? 'closed' : 'replaced',
      });
    } catch (error) {
      return _fail('dismiss_failed', error.toString());
    }
  }

  /// A dismiss that sent nothing: the hand is free once the caller reads it.
  developer.ServiceExtensionResponse _dismissRefused(
    ScoutSnapshot before,
    Map<String, Object?> target, {
    required String code,
    required String reason,
    required String message,
    bool listCloseControls = true,
  }) {
    return _fail(
      code,
      message,
      extra: {
        'action': 'dismiss',
        ..._stabilityResponseFields(
          _unobservedStability(before, reason: 'action_not_dispatched'),
        ),
        'result': 'not_dismissed',
        'activation': const <String, Object?>{'dispatched': false},
        'dismissal': <String, Object?>{
          'target': target,
          'reason': reason,
          if (listCloseControls)
            'closeControls': _closeControlCandidates(before),
        },
        'before': before.summaryJson(),
        'recentErrors': _recentErrors(),
      },
    );
  }

  /// One point of [barrier] where the hit test reaches the barrier first,
  /// with the hit path it found, or null. The corners and edge midpoints are
  /// tried in a fixed order; content drawn over the barrier fails the test.
  ({Offset point, List<String> hitPath})? _barrierTapPoint(Element barrier) {
    final render = barrier.renderObject;
    final rect = _rectFor(barrier);
    final visible = rect == null ? null : _visibleRectFor(rect);
    if (render == null || visible == null) return null;
    const inset = 12.0;
    final r = visible.deflate(math.min(inset, visible.shortestSide / 4));
    final candidates = [
      r.topLeft,
      r.topRight,
      r.bottomLeft,
      r.bottomRight,
      r.topCenter,
      r.bottomCenter,
      r.centerLeft,
      r.centerRight,
    ];
    for (final point in candidates) {
      final path = _hitPathAt(point);
      if (path.isEmpty) continue;
      final first = path.first;
      if (first is! RenderObject) continue;
      var within = false;
      for (RenderObject? node = first; node != null; node = node.parent) {
        if (identical(node, render)) {
          within = true;
          break;
        }
      }
      if (!within) continue;
      return (
        point: point,
        hitPath: [for (final entry in path.take(4)) _typeName(entry)],
      );
    }
    return null;
  }

  /// Close-like controls that can take input now (`btn.close`, a "Cancel"
  /// label), highest first: offered to the caller, never tapped by dismiss.
  List<String> _closeControlCandidates(ScoutSnapshot snapshot) {
    const closeIds = {
      'btn.xmark',
      'btn.close',
      'btn.cancel',
      'btn.back',
      'btn.chevron_left',
      'tap.close',
      'tap.cancel',
    };
    final found = <ScoutNode>[
      for (final node in snapshot.interactables)
        if (node.hitTestable &&
            node.suggestedTapPoint != null &&
            (closeIds.contains(node.id) ||
                const {
                  'close',
                  'cancel',
                  'dismiss',
                  'ok',
                  'done',
                }.contains((node.label ?? '').trim().toLowerCase())))
          node,
    ]..sort((a, b) => (a.rect?.top ?? 1e9).compareTo(b.rect?.top ?? 1e9));
    return [for (final node in found.take(4)) node.id];
  }
}
