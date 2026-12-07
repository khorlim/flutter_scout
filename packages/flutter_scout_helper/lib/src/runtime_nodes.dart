part of 'flutter_scout_binding.dart';

// part: node post-processing: compaction, label inference, disambiguation, visual tree, geometry helpers.

/// Whether each observed control's name is one the app gave it (a Semantics
/// label or tooltip, see `_labelSourceFor`), by render object. Set for every
/// node built, so it follows a label that comes or goes.
final Expando<bool> _appNamedControls = Expando<bool>(
  'flutter_scout_app_named',
);

extension _RuntimeNodes on FlutterScoutRuntime {
  /// Orientation hints, not aliases accepted by the exact screen guard. Keep
  /// only the selected widget's own ancestry before an Overlay/Navigator so a
  /// sibling, covered route, or outer navigator shell cannot masquerade as the
  /// current screen. Active modal-surface guesses do not use this evidence.
  Map<String, Object?> _screenCandidateEvidence(Element primary) {
    const limit = 8;
    final candidates = <String>[_typeName(primary.widget)];
    var truncated = false;
    primary.visitAncestorElements((ancestor) {
      // Route entries are siblings under an Overlay. Stop at public widget
      // boundaries instead of calling ModalRoute.of: that registers inherited
      // dependencies on inspected app elements, changing their rebuilds.
      if (ancestor.widget is Overlay || ancestor.widget is Navigator) {
        return false;
      }
      final type = _typeName(ancestor.widget);
      if (!(type.endsWith('Screen') || type.endsWith('Page')) ||
          _RuntimeSnapshot._frameworkScreenWidgets.contains(type)) {
        return true;
      }
      if (candidates.length == limit) {
        truncated = true;
        return false;
      }
      candidates.add(type);
      return true;
    });
    return <String, Object?>{
      'screenCandidates': candidates,
      'candidateScope': 'primary_widget_ancestry',
      'candidateBoundary': 'nearest_overlay_or_navigator',
      'candidateLimit': limit,
      'candidatesTruncated': truncated,
    };
  }

  String _screenName(Element root, String? route) {
    if (route != null && route.isNotEmpty) return route;
    var screen = 'RootWidget';
    _walk(root, (Element element) {
      if (screen != 'RootWidget') return;
      final widgetType = _typeName(element.widget);
      if (widgetType.endsWith('Screen')) screen = widgetType;
    });
    return screen;
  }

  String _annotationKindFor(Widget widget, Element element) {
    final scoutKind = _kindFor(widget, element);
    if (scoutKind != null) return scoutKind;
    if (widget is Image) return 'image';
    if (widget is Icon) return 'icon';
    if (widget is AppBar) return 'appBar';
    if (widget is Scaffold) return 'screen';
    if (widget is Card) return 'card';
    if (widget is Dialog || widget is AlertDialog || widget is SimpleDialog) {
      return 'dialog';
    }
    if (widget is Row ||
        widget is Column ||
        widget is Stack ||
        widget is Wrap) {
      return 'layout';
    }
    return 'widget';
  }

  bool _isUsefulAnnotationTarget({
    required Widget widget,
    required String kind,
    required String? key,
    required String? label,
    required String? text,
  }) {
    final type = _typeName(widget);
    if (key != null && key.isNotEmpty) return true;
    if (type.startsWith('_')) return false;
    if (kind == 'widget' || kind == 'layout') {
      if (text != null && text.trim().isNotEmpty) return true;
      if (type.endsWith('Screen') || type.endsWith('Dialog')) return true;
      return false;
    }
    if (kind == 'tap' &&
        (label == null || label.trim().isEmpty) &&
        (text == null || text.trim().isEmpty)) {
      return false;
    }
    if (label != null && label.trim().isNotEmpty) return true;
    if (text != null && text.trim().isNotEmpty) return true;
    if (kind != 'widget' && kind != 'layout') return true;
    if (type.endsWith('Screen') || type.endsWith('Dialog')) return true;
    return false;
  }

  String? _annotationKeyLabel(Key? key) {
    if (key is ValueKey) {
      final label = key.value.toString();
      if (label.startsWith('_') || label.contains('#')) return null;
      return label;
    }
    return null;
  }

  String _annotationTargetId({
    required String kind,
    required String widgetType,
    required String? key,
    required String? label,
    required String? text,
    required Rect rect,
    required List<String> ancestors,
  }) {
    final base = _stableAnnotationId(
      kind: kind,
      widgetType: widgetType,
      key: key,
      label: label,
      text: text,
    );
    final ancestorTail = ancestors.length <= 3
        ? ancestors.join('.')
        : ancestors.sublist(ancestors.length - 3).join('.');
    return [
      'annTarget',
      _slug(ancestorTail),
      base,
      rect.left.round(),
      rect.top.round(),
    ].where((part) => part.toString().isNotEmpty).join('.');
  }

  String _stableAnnotationId({
    required String kind,
    required String widgetType,
    required String? key,
    required String? label,
    required String? text,
  }) {
    if (key != null && key.isNotEmpty) return '$kind.${_slug(key)}';
    if (label != null && label.isNotEmpty) return '$kind.${_slug(label)}';
    if (text != null && text.isNotEmpty) return '$kind.${_slug(text)}';
    return '$kind.${_slug(widgetType)}';
  }

  List<String> _ancestorSummary(Element element) {
    final ancestors = <String>[];
    element.visitAncestorElements((ancestor) {
      final type = _typeName(ancestor.widget);
      if (!type.startsWith('_') && ancestors.length < 8) {
        ancestors.add(type);
      }
      return true;
    });
    return ancestors.reversed.toList(growable: false);
  }

  int _elementDepth(Element element) {
    final memo = _ancestorMemo;
    if (memo != null) return memo.depthOf(element);
    var depth = 0;
    element.visitAncestorElements((_) {
      depth++;
      return true;
    });
    return depth;
  }

  bool _isScoutOverlayWidget(Widget widget) {
    return _typeName(widget).startsWith('_FlutterScout');
  }

  /// The id [_nodeFromElement] would assign, computed directly from values the
  /// annotation walk already has. Avoids rebuilding a whole node (which re-runs
  /// an ancestor-walk, a rect computation, a label scan and a hit test) just to
  /// read its id — the hot redundancy in annotation-target collection.
  String? _scoutNodeIdFor(Element element, Widget widget, String? label) {
    final kind = _kindFor(widget, element);
    if (kind == null) return null;
    return _stableId(kind, label, widget.key, _typeName(widget));
  }

  ScoutNode? _nodeFromElement(
    Element element, {
    double? coordinateDevicePixelRatio,
  }) {
    if (_isHiddenByAncestor(element)) return null;
    final widget = element.widget;
    final rect = _rectFor(element);
    if (rect == null || rect.width < 1 || rect.height < 1) return null;

    final kind = _kindFor(widget, element);
    if (kind == null) return null;
    if (kind == 'text' && _isInsideSensitiveEditable(element)) return null;

    final editable = kind == 'field' ? _editableStateBelow(element) : null;
    final rawValue = editable?.widget.controller.text;
    final obscured = editable?.widget.obscureText ?? false;
    final source = _labelSourceFor(
      element,
      widget,
      deepText: _usesDeepTextLabel(widget),
    );
    final ownLabel = source.label;
    if (element.renderObject case final RenderObject render) {
      _appNamedControls[render] = source.byApp;
    }
    final rowLabel = ownLabel == null ? _switchRowLabel(element) : null;
    final rawLabel = ownLabel ?? rowLabel;
    final rawKey = _keyLabel(widget.key);
    final redacted =
        kind == 'field' &&
        _shouldRedactField(
          element: element,
          editable: editable,
          label: rawLabel,
          key: rawKey,
        );
    if (redacted) _rememberSensitiveValue(rawValue);
    final label = rawLabel == null ? null : _redactSensitiveText(rawLabel);
    final key = rawKey == null ? null : _redactSensitiveText(rawKey);
    final widgetType = _typeName(element.widget);
    final rawValidationMessage = kind == 'field'
        ? _validationMessageForFieldWidget(widget)
        : null;
    final validationMessage = rawValidationMessage == null
        ? null
        : _redactSensitiveText(rawValidationMessage);
    final baseId = key != null && key.isNotEmpty
        ? '$kind.${_slug(key)}'
        : label != null && label.isNotEmpty
        ? '$kind.${_slug(label)}'
        : '$kind.${_slug(widgetType)}';
    // Alternate handles from the other label sources, so the node stays
    // addressable when its primary label source flickers (e.g. an
    // async-loaded Semantics username appearing after first paint).
    final altIds = <String>{};
    // An app may name a control's feature with a `ValueKey('feature.<id>')`
    // just above it (a wrapper it cannot key itself): the control is also
    // addressable by that name, whatever its label says.
    if (rawKey == null) {
      final anchor = _featureAnchorAbove(element);
      if (anchor != null) {
        final anchorId = '$kind.${_slug(anchor)}';
        if (anchorId != baseId) altIds.add(anchorId);
      }
    }
    // A keyed switch keeps its key handle and also answers to its row title.
    if (rowLabel != null && label != null) {
      final alias = '$kind.${_slug(label)}';
      if (alias != baseId) altIds.add(alias);
    }
    if (kind == 'btn' || kind == 'tap') {
      for (final alternate in [
        _iconLabelBelow(element),
        _semanticsLabelBelow(element),
        _textBelow(element),
      ]) {
        final trimmed = alternate?.trim();
        if (trimmed == null || trimmed.isEmpty || !_hasWord(trimmed)) continue;
        final altId = '$kind.${_slug(trimmed)}';
        if (altId != baseId) altIds.add(altId);
      }
    }
    final visibleRect = _visiblePerceptionRectFor(element, rect);
    final suggestedTapPoint = visibleRect?.center;
    final controlState = kind == 'text'
        ? const <String, bool>{}
        : _controlStateFor(element, widget);
    if (kind == 'text') _recordTitleEvidence(element);
    return ScoutNode(
      id: baseId,
      baseId: baseId,
      ordinal: 1,
      fallbackId:
          'i${baseId.hashCode.abs().toString().padLeft(8, '0').substring(0, 6)}',
      kind: kind,
      label: label,
      value: redacted ? null : rawValue,
      validationMessage: validationMessage,
      widgetType: widgetType,
      key: key,
      rect: rect,
      visibleRect: visibleRect,
      visibleFraction: _visibleFraction(rect, visibleRect),
      suggestedTapPoint: suggestedTapPoint,
      hitTestable: suggestedTapPoint == null
          ? false
          : _hitTestable(suggestedTapPoint, target: element.renderObject),
      enabled: _enabledFor(widget) && !(editable?.widget.readOnly ?? false),
      confidence: label == null ? 0.65 : (rowLabel == null ? 0.94 : 0.84),
      coordinateDevicePixelRatio: coordinateDevicePixelRatio,
      selected:
          controlState['selected'] ??
          controlState['toggled'] ??
          controlState['checked'],
      states: {
        for (final entry in controlState.entries)
          if (entry.key != 'selected') entry.key: entry.value,
      },
      instance: kind == 'text'
          ? null
          : _nodeInstances[element] ??= ++_nodeInstanceCounter,
      altIds: altIds.toList(growable: false),
      obscured: kind == 'field' && obscured,
      redacted: redacted,
      isEmpty: kind == 'field' ? (rawValue ?? '').isEmpty : null,
      valueToken: kind == 'field' ? _fieldValueToken(rawValue ?? '') : null,
      renderObject: element.renderObject,
      editableState: editable,
      textColor: kind == 'btn' || kind == 'tap'
          ? _effectiveTextColor(element)
          : null,
    );
  }

  /// Whether a text is a surface's title, and how prominent it is: the title
  /// slot of an AppBar, SliverAppBar, Cupertino navigation bar, dialog or
  /// action sheet, or a `Semantics(header: true)` just above it. A text
  /// inside a control in that slot (a segment pill used as a title) is not a
  /// title. Kept beside the text's render object for surface naming.
  void _recordTitleEvidence(Element element) {
    final paragraph = element.renderObject;
    if (paragraph is! RenderParagraph) return;
    final path = <Widget>[element.widget];
    String? role;
    var inControl = false;
    var depth = 0;
    element.visitAncestorElements((ancestor) {
      final widget = ancestor.widget;
      if (_isPressableControlWidget(widget)) {
        inControl = true;
        return false;
      }
      // AppBar marks its title a header too; keep walking to credit the bar.
      if (widget is Semantics &&
          widget.properties.header == true &&
          depth < 4) {
        role ??= 'header';
      }
      final (Widget? slot, String? kind) = switch (widget) {
        AppBar(:final title) => (title, 'appBarTitle'),
        SliverAppBar(:final title) => (title, 'appBarTitle'),
        CupertinoNavigationBar(:final middle) => (middle, 'appBarTitle'),
        CupertinoSliverNavigationBar(:final largeTitle) => (
          largeTitle,
          'appBarTitle',
        ),
        AlertDialog(:final title) => (title, 'dialogTitle'),
        SimpleDialog(:final title) => (title, 'dialogTitle'),
        CupertinoAlertDialog(:final title) => (title, 'dialogTitle'),
        CupertinoActionSheet(:final title) => (title, 'dialogTitle'),
        _ => (null, null),
      };
      if (kind != null) {
        if (slot != null && path.any((seen) => identical(seen, slot))) {
          role = kind;
        }
        return false;
      }
      if (widget is Overlay || widget is Navigator) return false;
      path.add(widget);
      return ++depth < 40;
    });
    final style = paragraph.text.style;
    _titleEvidence[paragraph] = (
      role: role,
      fontSize: style?.fontSize,
      inControl: inControl,
    );
  }

  /// Effective ARGB color of the first text descendant, resolving inherited
  /// colors via the nearest DefaultTextStyle (getInheritedWidgetOfExactType —
  /// no dependency is registered, safe outside build).
  int? _effectiveTextColor(Element element) {
    return _probeSubtree(element, (Element child) {
      final widget = child.widget;
      TextStyle? style;
      if (widget is Text) {
        style = widget.style;
      } else if (widget is RichText) {
        style = widget.text.style;
      } else {
        return null;
      }
      final color =
          style?.color ??
          child.getInheritedWidgetOfExactType<DefaultTextStyle>()?.style.color;
      return color?.toARGB32();
    });
  }

  /// Records, for each interactable that is fully enclosed by a larger
  /// interactable, the enclosing handle. A small keyed control (an avatar or
  /// icon inside a whole tappable row/card) can be a no-op on its own; the
  /// enclosing handle is the reliable fallback, so agents don't tap a dead
  /// center and give up.
  List<ScoutNode> _linkEnclosingTargets(List<ScoutNode> nodes) {
    final boxes = <int>[
      for (var i = 0; i < nodes.length; i++)
        if ((nodes[i].kind == 'btn' || nodes[i].kind == 'tap') &&
            nodes[i].rect != null)
          i,
    ];
    if (boxes.length < 2) return nodes;
    final result = [...nodes];
    for (final i in boxes) {
      final inner = nodes[i].rect!;
      final innerArea = inner.width * inner.height;
      if (innerArea <= 0) continue;
      String? bestId;
      double bestArea = double.infinity;
      for (final j in boxes) {
        if (j == i) continue;
        final outer = nodes[j].rect!;
        final outerArea = outer.width * outer.height;
        // Strictly larger, and fully containing the inner rect (small slop).
        if (outerArea <= innerArea * 1.3) continue;
        if (!_contains(outer, inner)) continue;
        if (outerArea < bestArea) {
          bestArea = outerArea;
          bestId = nodes[j].id;
        }
      }
      if (bestId != null) result[i] = nodes[i].withEnclosingTarget(bestId);
    }
    return result;
  }

  /// Whether [inner] is [outer] or in its render subtree.
  bool _renderWithin(RenderObject? inner, RenderObject? outer) {
    if (inner == null || outer == null) return false;
    RenderObject? current = inner;
    for (var depth = 0; current != null && depth < 400; depth++) {
      if (identical(current, outer)) return true;
      current = current.parent;
    }
    return false;
  }

  bool _contains(Rect outer, Rect inner) {
    const slop = 2.0;
    return inner.left >= outer.left - slop &&
        inner.top >= outer.top - slop &&
        inner.right <= outer.right + slop &&
        inner.bottom <= outer.bottom + slop;
  }

  String? _kindFor(Widget widget, Element element) {
    // SelectableText shows text that can be selected, not typed into: it is
    // text to read and locate, and its inner read-only EditableText is not an
    // input field.
    if (widget is SelectableText) return 'text';
    if (widget is TextField ||
        widget is TextFormField ||
        widget is EditableText) {
      if (widget is EditableText &&
          (_hasTextFieldAncestor(element) ||
              (widget.readOnly && _hasSelectableTextAncestor(element)))) {
        return null;
      }
      return 'field';
    }
    if (widget is Text || widget is RichText) {
      return 'text';
    }
    if (widget is ButtonStyleButton ||
        widget is IconButton ||
        widget is FloatingActionButton ||
        widget is CupertinoButton) {
      return 'btn';
    }
    // Toggle/selection controls are tappable state-carrying interactables;
    // without a kind they would be invisible to agents (only their inner
    // gesture plumbing would surface, unlabeled and stateless).
    if (widget is Switch ||
        widget is CupertinoSwitch ||
        widget is Checkbox ||
        widget is ChoiceChip ||
        widget is FilterChip ||
        widget is InputChip ||
        widget is ActionChip) {
      return 'btn';
    }
    if (widget is GestureDetector ||
        widget is InkWell ||
        widget is InkResponse ||
        widget is ListTile) {
      return 'tap';
    }
    // An app-declared semantic button: a custom pressable built on its own
    // pointer handling (a ripple package, a press-effect wrapper) is
    // invisible to the widget checks above, but its Semantics says what it
    // is. Framework buttons declare the same Semantics inside themselves;
    // those are already reported through their own widget.
    if (widget is Semantics &&
        (widget.properties.button == true || widget.properties.onTap != null) &&
        !_hasRecognizedControlAncestor(element)) {
      return 'btn';
    }
    return null;
  }

  /// A framework control (button, detector, tile, chip, toggle) a few levels
  /// up: its own Semantics must not report it a second time.
  ///
  /// A detector with no press callbacks is a drag or scale surface (a
  /// Slidable's or Dismissible's swipe detector around a row), not the control
  /// that owns the row's Semantics: counting it would hide the row's button
  /// behind a node that cannot be pressed.
  bool _hasRecognizedControlAncestor(Element element) {
    var found = false;
    var depth = 0;
    element.visitAncestorElements((Element ancestor) {
      final widget = ancestor.widget;
      if (widget is ButtonStyleButton ||
          widget is IconButton ||
          widget is FloatingActionButton ||
          widget is CupertinoButton ||
          (widget is GestureDetector && _detectorHandlesPress(widget)) ||
          widget is InkWell ||
          widget is InkResponse ||
          widget is ListTile ||
          widget is RawChip ||
          widget is ChoiceChip ||
          widget is FilterChip ||
          widget is InputChip ||
          widget is ActionChip ||
          widget is Switch ||
          widget is CupertinoSwitch ||
          widget is Checkbox ||
          widget is TextField ||
          widget is TextFormField) {
        found = true;
        return false;
      }
      return ++depth < 12;
    });
    return found;
  }

  bool _hasSelectableTextAncestor(Element element) {
    var found = false;
    var depth = 0;
    element.visitAncestorElements((Element ancestor) {
      if (ancestor.widget is SelectableText) {
        found = true;
        return false;
      }
      return ++depth < 8;
    });
    return found;
  }

  bool _hasTextFieldAncestor(Element element) {
    var result = false;
    element.visitAncestorElements((Element ancestor) {
      final widget = ancestor.widget;
      if (widget is TextField || widget is TextFormField) {
        result = true;
        return false;
      }
      return true;
    });
    return result;
  }

  bool _isHiddenByAncestor(Element element) {
    bool hides(Element ancestor) {
      final widget = ancestor.widget;
      if (widget is Offstage && widget.offstage) return true;
      if (widget is Visibility && !widget.visible && !widget.maintainSize) {
        return true;
      }
      // TickerMode(enabled:false) does NOT hide — it only pauses tickers; the
      // subtree stays visible and hit-testable (see _hidesSubtree).
      return widget is IgnorePointer && _ignorePointerHidesSubtree(ancestor);
    }

    final memo = _ancestorMemo;
    if (memo != null) {
      return _AncestorMemo.anyAncestor(
        element,
        memo.hiddenByAncestor,
        hides,
        strict: true,
      );
    }
    var hidden = false;
    element.visitAncestorElements((Element ancestor) {
      if (!hides(ancestor)) return true;
      hidden = true;
      return false;
    });
    return hidden;
  }

  bool _enabledFor(Widget widget) {
    if (widget is Semantics) return widget.properties.enabled != false;
    if (widget is TextField) {
      return widget.enabled != false && !widget.readOnly;
    }
    if (widget is TextFormField) {
      return widget.enabled;
    }
    if (widget is EditableText) return !widget.readOnly;
    if (widget is ButtonStyleButton) {
      return widget.onPressed != null || widget.onLongPress != null;
    }
    if (widget is IconButton) return widget.onPressed != null;
    if (widget is FloatingActionButton) return widget.onPressed != null;
    if (widget is CupertinoButton) return widget.onPressed != null;
    if (widget is Switch) return widget.onChanged != null;
    if (widget is CupertinoSwitch) return widget.onChanged != null;
    if (widget is Checkbox) return widget.onChanged != null;
    if (widget is ChoiceChip) return widget.onSelected != null;
    if (widget is FilterChip) return widget.onSelected != null;
    if (widget is InputChip) {
      return widget.onSelected != null ||
          widget.onPressed != null ||
          widget.onDeleted != null;
    }
    if (widget is ActionChip) return widget.onPressed != null;
    if (widget is ListTile) return widget.enabled;
    // A detector reacts to real pointers through any of its press callbacks,
    // not only onTap/onLongPress: a row that opens a menu from
    // onLongPressStart (to place it at the pointer) or onSecondaryTapDown (a
    // right click) is live, and must not be refused as disabled.
    if (widget is InkWell) {
      return widget.onTap != null ||
          widget.onTapDown != null ||
          widget.onTapUp != null ||
          widget.onLongPress != null ||
          widget.onDoubleTap != null ||
          widget.onSecondaryTap != null ||
          widget.onSecondaryTapDown != null ||
          widget.onSecondaryTapUp != null;
    }
    if (widget is GestureDetector) {
      return _detectorHandlesPress(widget) ||
          widget.onPanStart != null ||
          widget.onVerticalDragStart != null ||
          widget.onHorizontalDragStart != null;
    }
    return true;
  }

  /// Whether a detector reacts to a press (tap, long press, double tap or
  /// secondary tap), as opposed to only drags or scales.
  bool _detectorHandlesPress(GestureDetector widget) {
    return widget.onTap != null ||
        widget.onTapDown != null ||
        widget.onTapUp != null ||
        widget.onLongPress != null ||
        widget.onLongPressDown != null ||
        widget.onLongPressStart != null ||
        widget.onLongPressUp != null ||
        widget.onLongPressEnd != null ||
        widget.onDoubleTap != null ||
        widget.onSecondaryTap != null ||
        widget.onSecondaryTapDown != null ||
        widget.onSecondaryTapUp != null ||
        widget.onSecondaryLongPress != null ||
        widget.onSecondaryLongPressStart != null;
  }

  bool _usesDeepTextLabel(Widget widget) {
    return widget is ButtonStyleButton ||
        widget is IconButton ||
        widget is FloatingActionButton ||
        widget is CupertinoButton ||
        widget is GestureDetector ||
        widget is InkWell ||
        widget is InkResponse ||
        widget is ListTile ||
        widget is Semantics;
  }

  String? _labelFor(Element element, Widget widget, {bool deepText = false}) =>
      _labelSourceFor(element, widget, deepText: deepText).label;

  /// A control's name and whether the app chose it. The order:
  ///
  /// 1. The control's own Semantics label or tooltip.
  /// 2. A Semantics label wrapping the control at its own extent (a
  ///    press-effect pressable labels the Semantics just above the
  ///    detector Scout reports).
  /// 3. A tooltip below it, or a Semantics label below it that holds all of
  ///    its visible text or covers it whole.
  /// 4. The visible text it draws.
  /// 5. A Semantics label on a part of it (a labelled icon).
  /// 6. Its icon or asset name.
  ///
  /// Keys and feature keys name the handle before any of these (see
  /// [_nodeFromElement]). `byApp` is true for 1-3 and 5: a name the app
  /// gave, which nearby text must not add another name to.
  ({String? label, bool byApp}) _labelSourceFor(
    Element element,
    Widget widget, {
    bool deepText = false,
  }) {
    ({String? label, bool byApp}) app(String? label) =>
        (label: label, byApp: label != null);
    ({String? label, bool byApp}) drawn(String? label) =>
        (label: label, byApp: false);
    if (widget is Tooltip) return app(widget.message);
    if (widget is Semantics) {
      final semanticsLabel = widget.properties.label;
      if (semanticsLabel != null && semanticsLabel.trim().isNotEmpty) {
        return app(semanticsLabel.trim());
      }
    }
    if (widget is FloatingActionButton && widget.tooltip != null) {
      return app(widget.tooltip);
    }
    if (widget is IconButton && widget.tooltip != null) {
      return app(widget.tooltip);
    }
    if (deepText) {
      final wrapping = _wrappingSemanticsLabel(element);
      if (wrapping != null) return app(wrapping);
    }
    if (widget is IconButton) {
      final icon = _iconLabelForWidget(widget.icon);
      if (icon != null && icon.isNotEmpty) return drawn(icon);
    }
    if (widget is TextField) {
      for (final label in [
        widget.decoration?.labelText,
        widget.decoration?.hintText,
      ]) {
        if (label != null && label.trim().isNotEmpty) {
          return drawn(label.trim());
        }
      }
      // A prefixIcon can be an app-owned text label, not necessarily an icon.
      // Prefer that exact decoration subtree over a neighbouring row's text.
      return drawn(_fieldPrefixLabel(element, widget.decoration?.prefixIcon));
    }
    final widgetType = _typeName(widget);
    if (widget is Switch ||
        widget is CupertinoSwitch ||
        widget is Checkbox ||
        widgetType == 'Switch' ||
        widgetType == 'CupertinoSwitch' ||
        widgetType == 'Checkbox') {
      return drawn(null);
    }
    final tooltip = _tooltipBelow(element);
    if (tooltip != null && tooltip.isNotEmpty) return app(tooltip);
    final own = _ownText(widget);
    if (own != null && own.trim().isNotEmpty) {
      final iconText = _iconLabelForText(
        own,
        fontFamily: _textFontFamily(widget),
      );
      if (iconText != null) return drawn(iconText);
      if (_hasWord(own)) return drawn(own.trim());
    }
    if (deepText) {
      final content = _contentSemanticsLabel(element);
      if (content != null) return app(content);
    }
    final text = deepText && _labelSearchFitsControl(element)
        ? _controlTextBelow(element)
        : _textBelow(element, maxDepth: deepText ? 18 : 5, wordsOnly: true);
    if (text != null &&
        text.isNotEmpty &&
        _hasWord(text) &&
        _iconLabelForText(text) == null) {
      return drawn(text.trim());
    }
    // Icon-only control from here on. An explicit accessibility label is a
    // deliberate name and wins over glyph naming.
    final semantics = _semanticsLabelBelow(element);
    if (semantics != null && semantics.isNotEmpty) return app(semantics);
    // An Icon/glyph widget below knows its font family (resolving cross-font
    // codepoint collisions), so prefer it over interpreting bare glyph text.
    final icon = _iconLabelBelow(element);
    if (icon != null && icon.isNotEmpty) return drawn(icon);
    return drawn(null);
  }

  /// The label of a Semantics just above [element] that wraps it at its own
  /// extent, within the same semantics node: a pressable that names itself
  /// on the Semantics around its GestureDetector, when Scout reports the
  /// detector. The walk stops at the first labelled Semantics (a larger one
  /// names a group, not this control), at a semantics boundary, at another
  /// control, at a scrollable or after a few levels.
  String? _wrappingSemanticsLabel(Element element) {
    final rect = _rectFor(element);
    if (rect == null) return null;
    String? found;
    var depth = 0;
    element.visitAncestorElements((ancestor) {
      final widget = ancestor.widget;
      if (widget is Semantics) {
        final label = _nameLabelOf(widget);
        if (label != null) {
          if (_sameExtent(rect, _rectFor(ancestor))) found = label;
          return false;
        }
        if (widget.container || widget.explicitChildNodes) return false;
      }
      if (widget is MergeSemantics ||
          widget is Scrollable ||
          widget is Overlay ||
          _isPressableControlWidget(widget)) {
        return false;
      }
      return ++depth < 12;
    });
    return found;
  }

  /// The label of a Semantics inside the control that names all of it: it
  /// covers the control whole, or holds every visible text the control
  /// draws (`Semantics(label: 'Save draft', child: Text('Save'))`). A
  /// label on one part beside other text (a labelled avatar next to the
  /// name) names that part, and two labels name neither; both give null.
  String? _contentSemanticsLabel(Element element) {
    final outer = _rectFor(element);
    String? label;
    var namesAll = false;
    var textOutside = false;
    var budget = 600;
    void visit(Element child, bool inside) {
      if (textOutside || budget-- <= 0) return;
      final widget = child.widget;
      if (_isHiddenByAncestorWidget(widget) ||
          _isInsideSensitiveEditable(child)) {
        return;
      }
      var within = inside;
      if (!inside && widget is Semantics) {
        final own = _nameLabelOf(widget);
        if (own != null) {
          if (label != null) {
            textOutside = true;
            return;
          }
          label = own;
          within = true;
          if (_sameExtent(outer, _rectFor(child))) namesAll = true;
        }
      }
      final text = _ownText(widget)?.trim();
      if (text != null && text.isNotEmpty) {
        final word =
            _hasWord(text) &&
            _iconLabelForText(text, fontFamily: _textFontFamily(widget)) ==
                null;
        if (word) {
          if (within) {
            namesAll = true;
          } else {
            textOutside = true;
          }
        }
        return; // Text builds RichText; do not read the same text twice.
      }
      if (_isNestedOtherControl(outer, child)) return;
      child.visitChildElements((next) => visit(next, within));
    }

    element.visitChildElements((child) => visit(child, false));
    if (budget <= 0 || textOutside || !namesAll) return null;
    return label;
  }

  /// A Semantics label that names something. A live region's label is an
  /// announcement (an ExpansionTile says "Expanded" through one on
  /// Android), not a name.
  String? _nameLabelOf(Semantics widget) {
    if (widget.properties.liveRegion == true) return null;
    final label = widget.properties.label?.trim();
    return label == null || label.isEmpty ? null : label;
  }

  /// Whether two rects are one control's extent: nearly the same box.
  bool _sameExtent(Rect? a, Rect? b) {
    if (a == null || b == null) return false;
    final areaA = a.width * a.height;
    final areaB = b.width * b.height;
    if (areaA <= 0 || areaB <= 0) return false;
    final ratio = areaA < areaB ? areaA / areaB : areaB / areaA;
    return ratio >= 0.8 && _overlapRatio(a, b) >= 0.9;
  }

  /// A pressable's own name is the text it draws, however deep: a
  /// CupertinoButton adds about 19 elements and a press-effect card 20 more
  /// before its label. The search is bounded by elements, not depth, never
  /// enters a nested control, skips hidden and sensitive text, and prefers a
  /// substantive label over avatar initials or a badge count drawn first.
  String? _controlTextBelow(Element element) {
    final outer = _rectFor(element);
    String? first;
    String? substantive;
    var budget = 600;
    var seen = 0;
    void visit(Element child) {
      if (substantive != null || budget-- <= 0 || seen >= 8) return;
      if (_isHiddenByAncestorWidget(child.widget) ||
          _isInsideSensitiveEditable(child)) {
        return;
      }
      final own = _ownText(child.widget)?.trim();
      if (own != null && own.isNotEmpty) {
        if (_hasWord(own) &&
            _iconLabelForText(own, fontFamily: _textFontFamily(child.widget)) ==
                null) {
          seen += 1;
          first ??= own;
          if (_substantiveLabel(own)) substantive = own;
        }
        return; // Text builds RichText; do not read the same label twice.
      }
      if (_isNestedOtherControl(outer, child)) return;
      child.visitChildElements(visit);
    }

    element.visitChildElements(visit);
    return substantive ?? first;
  }

  /// Initials ("ZY") and bare counts ("2") are drawn before many names.
  bool _substantiveLabel(String text) {
    if (RegExp(r'^[\d\s.,:%+\-]+$').hasMatch(text)) return false;
    return text.runes.length >= 3 || _nonAsciiWordChar.hasMatch(text);
  }

  /// A widget that hides its subtree from view without unmounting it.
  bool _isHiddenByAncestorWidget(Widget widget) =>
      (widget is Offstage && widget.offstage) ||
      (widget is Visibility && !widget.visible) ||
      (widget is Opacity && widget.opacity == 0) ||
      (widget is AnimatedOpacity && widget.opacity == 0);

  /// Whole-screen wrappers (a tap-to-dismiss-keyboard detector) must not
  /// take a deep text such as the app bar title as their name.
  bool _labelSearchFitsControl(Element element) {
    final rect = _rectFor(element);
    if (rect == null) return false;
    final size = _logicalSize();
    final viewport = size.width * size.height;
    return viewport <= 0 || rect.width * rect.height / viewport <= 0.45;
  }

  String? _textFontFamily(Widget widget) {
    if (widget is Text) return widget.style?.fontFamily;
    if (widget is RichText) return widget.text.style?.fontFamily;
    return null;
  }

  String? _fieldPrefixLabel(Element field, Widget? prefix) {
    if (prefix == null) return null;
    Element? prefixElement;
    var budget = 200;
    void find(Element element) {
      if (budget-- <= 0 || prefixElement != null) return;
      if (identical(element.widget, prefix)) {
        prefixElement = element;
        return;
      }
      if (element.widget is EditableText) return;
      element.visitChildElements(find);
    }

    field.visitChildElements(find);
    final root = prefixElement;
    if (root == null) return null;
    final labels = <String>{};
    var exhausted = false;
    budget = 80;
    void collect(Element element) {
      if (budget-- <= 0) {
        exhausted = true;
        return;
      }
      if (_isHiddenByAncestor(element) || _isInsideSensitiveEditable(element)) {
        return;
      }
      final kind = _kindFor(element.widget, element);
      if (kind == 'btn' || kind == 'tap' || kind == 'field') return;
      final text = _ownText(element.widget)?.trim();
      final rect = _rectFor(element);
      if (text != null &&
          _hasWord(text) &&
          rect != null &&
          rect.width > 0 &&
          rect.height > 0) {
        labels.add(text);
      }
      element.visitChildElements(collect);
    }

    collect(root);
    return !exhausted && labels.length == 1 ? labels.single : null;
  }

  String? _semanticsLabelBelow(Element element) {
    return _labelInSubtree(element, (Element child) {
      final widget = child.widget;
      if (widget is Semantics) return widget.properties.label;
      return null;
    });
  }

  /// Budgeted whole-subtree search for a label. Depth caps are the wrong
  /// bound here — a button's content routinely sits 10-20 wrapper elements
  /// down (CupertinoButton alone contributes ~19). The correct boundary is
  /// semantic: never descend into a nested interactive control, because its
  /// content names that control, not the ancestor being labeled.
  ///
  /// A nested control is skipped before it is probed: its own Semantics
  /// label names it, not the row around it. A blank label (an image's empty
  /// Semantics) does not end the search.
  String? _labelInSubtree(
    Element element,
    String? Function(Element element) probe,
  ) {
    final outer = _rectFor(element);
    String? result;
    var budget = 400;
    void visit(Element child) {
      if (result != null || budget <= 0) return;
      budget -= 1;
      if (_isInsideSensitiveEditable(child) ||
          _isNestedOtherControl(outer, child) ||
          _isNestedSemanticButton(outer, child)) {
        return;
      }
      final value = probe(child)?.trim();
      if (value != null && value.isNotEmpty) {
        result = value;
        return;
      }
      child.visitChildElements(visit);
    }

    element.visitChildElements(visit);
    return result;
  }

  /// Shared subtree walk behind [_labelInSubtree] and selection-state mining:
  /// first non-null probe result wins, nested interactive controls are not
  /// descended into (their content describes them, not the ancestor), and an
  /// element budget bounds the cost.
  T? _probeSubtree<T>(Element element, T? Function(Element element) probe) {
    final outer = _rectFor(element);
    T? result;
    var budget = 400;
    void visit(Element child) {
      if (result != null || budget <= 0) return;
      budget -= 1;
      if (_isInsideSensitiveEditable(child)) return;
      final value = probe(child);
      if (value != null) {
        result = value;
        return;
      }
      if (_isNestedOtherControl(outer, child)) return;
      child.visitChildElements(visit);
    }

    element.visitChildElements(visit);
    return result;
  }

  /// Whether [child] is a separate control inside the one at [outer]: a
  /// field, or a smaller pressable (a row's delete icon). The InkWell a
  /// TextButton builds, or the GestureDetector an InkWell builds, covers
  /// the control itself and is its plumbing, not another control.
  bool _isNestedOtherControl(Rect? outer, Element child) {
    final kind = _kindFor(child.widget, child);
    if (kind == 'field') return true;
    if (kind != 'btn' && kind != 'tap') return false;
    final inner = _rectFor(child);
    return outer == null ||
        inner == null ||
        _overlapRatio(outer, inner) < 0.9 ||
        inner.width * inner.height < outer.width * outer.height * 0.8;
  }

  /// A smaller `Semantics(button: true)` or `Semantics(onTap:)` inside the
  /// control at [outer]: an option of its own (a redeem capsule's button in
  /// a tappable row), even where Scout reports the detector under it rather
  /// than the Semantics.
  bool _isNestedSemanticButton(Rect? outer, Element child) {
    final widget = child.widget;
    if (widget is! Semantics) return false;
    if (widget.properties.button != true && widget.properties.onTap == null) {
      return false;
    }
    return !_sameExtent(outer, _rectFor(child));
  }

  /// Selection/toggle state facts for a control: `selected`, `checked`,
  /// `toggled` and `expanded`, from the widget itself, else a state-bearing
  /// descendant (a tab's Semantics, a switch inside its list tile), else a
  /// Semantics just above it that describes the same semantics node (a
  /// SegmentedButton segment, a NavigationBar destination). Empty when
  /// Flutter does not know the state (a chip that shows it only by paint).
  Map<String, bool> _controlStateFor(Element element, Widget widget) {
    // A list tile's own Semantics says only `selected: false`; the radio,
    // checkbox or switch inside it says more, so keep looking past it.
    Map<String, bool>? weak;
    final below = _probeSubtree(element, (child) {
      final state = _widgetControlState(child.widget);
      if (state != null && state.length == 1 && state['selected'] == false) {
        weak ??= state;
        return null;
      }
      return state;
    });
    final own = _widgetControlState(widget);
    final state =
        (own != null && !(own.length == 1 && own['selected'] == false)
            ? own
            : null) ??
        below ??
        _ancestorSemanticsState(element) ??
        own ??
        weak ??
        const <String, bool>{};
    final expanded = _expansionHeaderState(element, widget);
    return expanded == null ? state : {...state, 'expanded': expanded};
  }

  Map<String, bool>? _widgetControlState(Widget widget) {
    if (widget is Switch) return {'toggled': widget.value};
    if (widget is CupertinoSwitch) return {'toggled': widget.value};
    // A tristate checkbox's mixed value is neither checked nor unchecked.
    if (widget is Checkbox) {
      return widget.value == null ? null : {'checked': widget.value!};
    }
    if (widget is CupertinoCheckbox) {
      return widget.value == null ? null : {'checked': widget.value!};
    }
    if (widget is ChoiceChip) return {'selected': widget.selected};
    if (widget is FilterChip) return {'selected': widget.selected};
    if (widget is InputChip) return {'selected': widget.selected};
    if (widget is ListTile) return widget.selected ? {'selected': true} : null;
    if (widget is Semantics) return _semanticsState(widget.properties);
    return null;
  }

  Map<String, bool>? _semanticsState(SemanticsProperties properties) {
    final state = <String, bool>{
      'selected': ?properties.selected,
      'checked': ?properties.checked,
      'toggled': ?properties.toggled,
      'expanded': ?properties.expanded,
    };
    return state.isEmpty ? null : state;
  }

  /// State from a Semantics above [element] within the same semantics node:
  /// the walk stops at a MergeSemantics or container boundary, at another
  /// control, at a scrollable, or after a few levels, so a selected card's
  /// state never leaks onto the buttons inside it.
  Map<String, bool>? _ancestorSemanticsState(Element element) {
    Map<String, bool>? found;
    var depth = 0;
    element.visitAncestorElements((ancestor) {
      final widget = ancestor.widget;
      if (widget is Semantics) {
        final state = _semanticsState(widget.properties);
        if (state != null) {
          found = state;
          return false;
        }
        if (widget.container || widget.explicitChildNodes) return false;
      }
      if (widget is MergeSemantics ||
          widget is Scrollable ||
          widget is Overlay ||
          _isPressableControlWidget(widget)) {
        return false;
      }
      return ++depth < 12;
    });
    return found;
  }

  /// A framework control that would be a target of its own (cheap check for
  /// ancestor walks; [_kindFor] needs the element).
  bool _isPressableControlWidget(Widget widget) =>
      widget is ButtonStyleButton ||
      widget is IconButton ||
      widget is FloatingActionButton ||
      widget is CupertinoButton ||
      widget is InkWell ||
      widget is InkResponse ||
      widget is ListTile ||
      widget is Switch ||
      widget is CupertinoSwitch ||
      widget is Checkbox ||
      widget is ChoiceChip ||
      widget is FilterChip ||
      widget is InputChip ||
      widget is ActionChip ||
      (widget is GestureDetector && _detectorHandlesPress(widget));

  /// Whether an ExpansionTile whose header is this ListTile is expanded.
  bool? _expansionHeaderState(Element element, Widget widget) {
    // The tile's node may be the ListTile or the InkWell it builds.
    var tile = widget is ListTile ? element : null;
    if (tile == null &&
        (widget is InkWell ||
            widget is InkResponse ||
            widget is GestureDetector)) {
      var up = 0;
      element.visitAncestorElements((ancestor) {
        if (ancestor.widget is ListTile) {
          tile = ancestor;
          return false;
        }
        return ++up < 16;
      });
    }
    final header = tile;
    if (header == null) return null;
    final title = (header.widget as ListTile).title;
    bool? expanded;
    var depth = 0;
    header.visitAncestorElements((ancestor) {
      final owner = ancestor.widget;
      if (owner is ExpansionTile) {
        // The body may hold list tiles too; only the header shows the
        // tile's own title.
        if (identical(owner.title, title)) {
          expanded = ExpansibleController.maybeOf(header)?.isExpanded;
        }
        return false;
      }
      return ++depth < 16;
    });
    return expanded;
  }

  // Visible app text is not necessarily Latin. Unicode letters/numbers keep
  // short CJK labels and RTL scripts without treating symbols or icon glyphs
  // as words. Combining marks alone are deliberately not a word.
  static final RegExp _wordChar = RegExp(r'[\p{L}\p{N}]', unicode: true);
  static final RegExp _nonAsciiWordChar = RegExp(
    r'(?![\x00-\x7f])[\p{L}\p{N}]',
    unicode: true,
  );
  bool _hasWord(String value) => _wordChar.hasMatch(value);

  String? _validationMessageForFieldWidget(Widget widget) {
    if (widget is TextField) {
      return widget.decoration?.errorText;
    }
    return null;
  }

  String? _iconLabelBelow(Element element) {
    return _labelInSubtree(
      element,
      (Element child) => _iconLabelForWidget(child.widget),
    );
  }

  String? _iconLabelForWidget(Widget widget) {
    if (widget is Icon) {
      final semantic = widget.semanticLabel;
      if (semantic != null && semantic.trim().isNotEmpty) {
        return semantic.trim();
      }
      return _iconLabelForData(widget.icon);
    }
    if (widget is Image) {
      final semantic = widget.semanticLabel;
      if (semantic != null && semantic.trim().isNotEmpty) {
        return semantic.trim();
      }
      return _imageAssetLabel(widget.image);
    }
    // flutter_svg's SvgPicture (matched by name: Scout does not depend on
    // it) publishes its bundled asset in diagnostics, for example
    // `SvgAssetLoader(assets/svg/cart.svg)`. Apps that draw every icon as an
    // SVG asset otherwise leave icon-only buttons unlabeled.
    if (_typeName(widget) == 'SvgPicture') {
      final asset = _svgAssetName(widget);
      if (asset != null) return _assetStemLabel(asset);
    }
    // A bare single-glyph Text/RichText (an icon font used without an Icon
    // widget) still carries its font family in its style.
    final own = _ownText(widget);
    if (own != null && own.trim().runes.length == 1) {
      return _iconLabelForText(own, fontFamily: _textFontFamily(widget));
    }
    return null;
  }

  /// A bundled image's basename is app-owned, deterministic metadata that can
  /// name an otherwise anonymous image-only control. Never inspect network,
  /// file, or memory providers: their identities may contain credentials,
  /// user paths, or other private data. Only expose the final asset stem, and
  /// reject sensitive or opaque stems rather than turning them into handles.
  String? _imageAssetLabel(ImageProvider provider) {
    var current = provider;
    var unwrapBudget = 4;
    while (current is ResizeImage && unwrapBudget-- > 0) {
      current = current.imageProvider;
    }

    final String? assetName;
    if (current is AssetImage) {
      assetName = current.assetName;
    } else if (current is ExactAssetImage) {
      assetName = current.assetName;
    } else {
      return null;
    }
    return _assetStemLabel(assetName);
  }

  static final RegExp _svgAssetPattern = RegExp(
    r'^(?:SvgAssetLoader|VectorGraphicAsset)\((?:[\w.-]+/)?([^()]+)\)$',
  );

  /// The bundled asset of an SVG widget, read only from an asset loader's
  /// description (never network, file or string loaders).
  String? _svgAssetName(Widget widget) {
    try {
      for (final property in widget.toDiagnosticsNode().getProperties()) {
        final value = property.value;
        final text = value is String ? value : property.toDescription();
        final match = _svgAssetPattern.firstMatch(text.trim());
        if (match != null) return match.group(1);
      }
    } catch (_) {
      // Diagnostics are best effort; an unreadable icon stays unlabeled.
    }
    return null;
  }

  /// The final stem of a bundled asset path as a label, or null when it is
  /// opaque, generic or could be sensitive.
  String? _assetStemLabel(String assetName) {
    final normalized = assetName.replaceAll('\\', '/');
    var basename = normalized.split('/').last.trim();
    if (basename.isEmpty) return null;
    final extension = basename.lastIndexOf('.');
    if (extension > 0) basename = basename.substring(0, extension);
    basename = basename.replaceFirst(RegExp(r'@[1-9][0-9]*x$'), '');
    if (basename.isEmpty || !_hasWord(basename)) return null;
    if (_sensitiveDescriptor(basename) ||
        _containsKnownSensitiveValue(basename) ||
        basename.contains('@')) {
      return null;
    }

    final slug = _slug(basename);
    if (slug.isEmpty ||
        RegExp(r'^\d+$').hasMatch(slug) ||
        RegExp(r'^[a-f0-9]{12,}$').hasMatch(slug) ||
        RegExp(r'^[a-z0-9]{24,}$').hasMatch(slug) ||
        const {
          'asset',
          'icon',
          'image',
          'img',
          'photo',
          'picture',
        }.contains(slug)) {
      return null;
    }
    return basename;
  }

  String? _iconLabelForText(String value, {String? fontFamily}) {
    final trimmed = value.trim();
    if (trimmed.runes.length != 1) return null;
    final codePoint = trimmed.runes.single;
    final named =
        _iconLabelForCodePoint(codePoint) ??
        _iconNameFromTables(codePoint, fontFamily: fontFamily);
    if (named != null) return named;
    // Only a private-use-area rune is an icon glyph; a plain character ("5",
    // "A") must keep its literal text label, not become icon_35.
    if (_isIconGlyphCodePoint(codePoint)) {
      return 'icon_${codePoint.toRadixString(16)}';
    }
    return null;
  }

  String? _iconLabelForData(IconData? icon) {
    if (icon == null) return null;
    return _iconLabelForCodePoint(icon.codePoint) ??
        _iconNameFromTables(icon.codePoint, fontFamily: icon.fontFamily) ??
        'icon_${icon.codePoint.toRadixString(16)}';
  }

  /// Glyph name from the SDK-generated lookup tables. [fontFamily] (when the
  /// caller has an [IconData]) resolves cross-font codepoint collisions.
  String? _iconNameFromTables(int codePoint, {String? fontFamily}) {
    // A package-scoped font renders as 'packages/cupertino_icons/CupertinoIcons'.
    if (fontFamily != null && fontFamily.contains('CupertinoIcons')) {
      return kCupertinoIconNames[codePoint] ?? kMaterialIconNames[codePoint];
    }
    return kMaterialIconNames[codePoint] ?? kCupertinoIconNames[codePoint];
  }

  bool _isIconGlyphCodePoint(int codePoint) {
    // BMP private use area + supplementary private use planes, where icon
    // fonts place their glyphs.
    return (codePoint >= 0xe000 && codePoint <= 0xf8ff) || codePoint >= 0xf0000;
  }

  /// Semantic action names for common glyphs, ahead of the raw SDK names, so
  /// agents can guess intent handles (btn.save, btn.back) across icon choices.
  String? _iconLabelForCodePoint(int codePoint) {
    bool same(IconData icon) => codePoint == icon.codePoint;

    if (same(Icons.add) || same(Icons.add_circle)) {
      return 'add';
    }
    if (same(Icons.arrow_back) ||
        same(Icons.chevron_left) ||
        codePoint == 62415) {
      return 'back';
    }
    if (same(Icons.save) || same(Icons.check) || codePoint == 62701) {
      return 'save';
    }
    if (same(Icons.copy) ||
        same(Icons.content_copy) ||
        same(Icons.file_copy) ||
        codePoint == 63026) {
      return 'duplicate';
    }
    if (same(Icons.delete) || same(Icons.delete_outline)) {
      return 'delete';
    }
    if (same(Icons.download) || same(Icons.file_download)) {
      return 'download';
    }
    if (same(Icons.search)) return 'search';
    if (same(Icons.close) || same(Icons.cancel)) {
      return 'close';
    }
    if (same(Icons.edit)) return 'edit';
    if (same(Icons.more_vert) || same(Icons.more_horiz)) {
      return 'more';
    }
    return null;
  }

  String? _tooltipBelow(Element element, {int depth = 0}) {
    if (depth > 4) return null;
    final widget = element.widget;
    if (widget is Tooltip &&
        widget.message != null &&
        widget.message!.isNotEmpty) {
      return widget.message;
    }
    String? result;
    element.visitChildElements((Element child) {
      result ??= _tooltipBelow(child, depth: depth + 1);
    });
    return result;
  }

  String? _ownText(Widget widget) {
    if (widget is Text) {
      return widget.data ?? widget.textSpan?.toPlainText();
    }
    if (widget is SelectableText) {
      return widget.data ?? widget.textSpan?.toPlainText();
    }
    if (widget is RichText) {
      return widget.text.toPlainText();
    }
    return null;
  }

  bool _isUsefulVisibleText(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.runes.length <= 2 && !_hasWord(trimmed)) {
      return false;
    }
    return true;
  }

  String? _textBelow(
    Element element, {
    int depth = 0,
    int maxDepth = 5,
    bool wordsOnly = false,
  }) {
    if (depth > maxDepth) return null;
    if (_isInsideSensitiveEditable(element)) return null;
    final own = _ownText(element.widget);
    if (own != null && own.trim().isNotEmpty && (!wordsOnly || _hasWord(own))) {
      return own.trim();
    }
    String? result;
    element.visitChildElements((Element child) {
      result ??= _textBelow(
        child,
        depth: depth + 1,
        maxDepth: maxDepth,
        wordsOnly: wordsOnly,
      );
    });
    return result;
  }

  Map<String, Object?>? _overlayFor(Element element) {
    final widget = element.widget;
    final String? kind;
    if (widget is AlertDialog || widget is SimpleDialog || widget is Dialog) {
      kind = 'dialog';
    } else if (widget is BottomSheet) {
      kind = 'bottomSheet';
    } else if (_isModalBarrierWidget(widget)) {
      if (!_isBlockingModalBarrierWidget(widget)) return null;
      // A visible barrier means a modal is up even when its content is a
      // custom Container (no Dialog/BottomSheet widget) — so `overlays` is no
      // longer empty and agents know a scrim is intercepting the background.
      final rect = _rectFor(element);
      if (rect == null || _visibleRectFor(rect) == null) return null;
      kind = 'modalBarrier';
    } else {
      kind = null;
    }
    if (kind == null) return null;
    final rect = _rectFor(element);
    final visibleRect = rect == null ? null : _visibleRectFor(rect);
    return {
      'kind': kind,
      'widgetType': _typeName(widget),
      // One number per mounted dialog/sheet/barrier element: the same
      // surface keeps it while its content changes; a new one gets another.
      'instance': _overlayInstances[element] ??= ++_overlayInstanceCounter,
      'label': _textBelow(element, maxDepth: 8),
      'rect': rect == null
          ? null
          : [rect.left, rect.top, rect.width, rect.height],
      'visibleRect': visibleRect == null
          ? null
          : [
              visibleRect.left,
              visibleRect.top,
              visibleRect.width,
              visibleRect.height,
            ],
    };
  }

  bool _isBlockingModalBarrierWidget(Widget widget) {
    if (widget is ModalBarrier) {
      final color = widget.color;
      return widget.dismissible || (color != null && color.a > 0.05);
    }
    final type = _typeName(widget);
    if (type.contains('AnimatedModalBarrier')) return true;
    return false;
  }

  String _stableId(String kind, String? label, Key? key, String widgetType) {
    final keyLabel = _keyLabel(key);
    if (keyLabel != null && keyLabel.isNotEmpty) {
      return '$kind.${_slug(keyLabel)}';
    }
    if (label != null && label.isNotEmpty) return '$kind.${_slug(label)}';
    return '$kind.${_slug(widgetType)}';
  }

  String _slug(String value) {
    return _scoutSlug(value);
  }

  /// The nearest `ValueKey<String>('feature.<id>')` within a few levels
  /// above [element], or null.
  String? _featureAnchorAbove(Element element) {
    String? found;
    var depth = 0;
    element.visitAncestorElements((ancestor) {
      final key = ancestor.widget.key;
      if (key is ValueKey<String> && key.value.startsWith('feature.')) {
        found = key.value;
        return false;
      }
      depth++;
      return depth < 12;
    });
    return found;
  }

  /// Only an app-chosen string key names a control. A GlobalKey, UniqueKey
  /// or ObjectKey prints a per-instance hash (`[GlobalKey#1a2b3]`), and a
  /// numeric ValueKey is a record id: neither is a name an agent can read,
  /// and both would outrank the control's visible text.
  String? _keyLabel(Key? key) {
    if (key is ValueKey<String>) return key.value;
    return null;
  }

  Rect? _rectFor(Element element) {
    final renderObject = element.renderObject;
    if (renderObject is! RenderBox ||
        !renderObject.attached ||
        !renderObject.hasSize) {
      return null;
    }
    final transform = _ancestorMemo?.transformToRoot(renderObject);
    final topLeft = transform == null
        ? renderObject.localToGlobal(Offset.zero)
        : MatrixUtils.transformPoint(transform, Offset.zero);
    final rect = topLeft & renderObject.size;
    // A degenerate/invalid transform (or a non-finite size) can make
    // localToGlobal return NaN or Infinity, producing a non-finite rect. Such
    // a rect is not a real, tappable region, and any downstream `.round()` or
    // JSON serialization would throw ("Unsupported operation: Infinity or NaN
    // toInt"), breaking inspect/tap/waitStable for the entire screen. Treat it
    // as having no geometry; every caller already handles a null rect.
    if (!rect.isFinite) return null;
    return rect;
  }

  Offset? _pointFromParams(Map<String, String> params, {String prefix = ''}) {
    final xKey = prefix.isEmpty ? 'x' : '${prefix}X';
    final yKey = prefix.isEmpty ? 'y' : '${prefix}Y';
    final x = double.tryParse(params[xKey] ?? '');
    final y = double.tryParse(params[yKey] ?? '');
    if (x != null && y != null) return Offset(x, y);
    final pointKey = prefix.isEmpty ? 'point' : prefix;
    final point = params[pointKey];
    if (point == null || !point.contains(',')) return null;
    final parts = point.split(',');
    if (parts.length != 2) return null;
    final px = double.tryParse(parts[0].trim());
    final py = double.tryParse(parts[1].trim());
    return px == null || py == null ? null : Offset(px, py);
  }

  Offset _screenCenter() {
    final logicalSize = _logicalSize();
    return Offset(logicalSize.width / 2, logicalSize.height / 2);
  }

  Size _logicalSize() {
    final dispatcher = WidgetsBinding.instance.platformDispatcher;
    final views = dispatcher.views;
    final implicitView = dispatcher.implicitView;
    final view = implicitView != null && views.contains(implicitView)
        ? implicitView
        : views.isEmpty
        ? null
        : views.first;
    final scale = view?.devicePixelRatio;
    if (view == null || scale == null || !scale.isFinite || scale <= 0) {
      return Size.zero;
    }
    return view.physicalSize / scale;
  }

  Rect _viewportRect() => Offset.zero & _logicalSize();

  Rect? _visibleRectFor(Rect rect) {
    final visible = rect.intersect(_viewportRect());
    if (visible.width <= 0 || visible.height <= 0) return null;
    return visible;
  }

  double _visibleFraction(Rect rect, Rect? visibleRect) {
    if (visibleRect == null) return 0;
    final area = rect.width * rect.height;
    if (area <= 0) return 0;
    return (visibleRect.width * visibleRect.height / area).clamp(0, 1);
  }

  double _rectArea(Rect rect) => rect.width * rect.height;

  bool _hitTestable(Offset point, {RenderObject? target}) {
    try {
      final result = HitTestResult();
      WidgetsBinding.instance.hitTestInView(result, point, _primaryViewId);
      if (target == null) return result.path.isNotEmpty;
      return result.path.any((entry) => identical(entry.target, target));
    } catch (_) {
      return false;
    }
  }

  Offset _dragDelta(
    String direction,
    double distance, {
    required bool scrollGesture,
  }) {
    final sign = scrollGesture ? -1.0 : 1.0;
    return switch (direction) {
      'up' => Offset(0, -distance * sign),
      'down' => Offset(0, distance * sign),
      'left' => Offset(-distance * sign, 0),
      'right' => Offset(distance * sign, 0),
      _ => Offset(0, distance * sign),
    };
  }

  List<ScoutNode> _compactNodes(List<ScoutNode> nodes) {
    final byArea = <String, ScoutNode>{};
    for (final node in nodes) {
      final rect = node.rect;
      final areaKey = rect == null
          ? node.id
          : [
              node.kind,
              rect.left.round(),
              rect.top.round(),
              rect.width.round(),
              rect.height.round(),
            ].join(':');
      final existing = byArea[areaKey];
      if (existing == null || _nodeRank(node) > _nodeRank(existing)) {
        byArea[areaKey] = node;
      }
    }

    final seen = <String>{};
    final candidates = <ScoutNode>[];
    for (final node in byArea.values) {
      final rect = node.rect;
      final key = rect == null
          ? node.id
          : '${node.id}:${rect.center.dx.round()}:${rect.center.dy.round()}';
      if (seen.add(key)) {
        candidates.add(node);
      }
    }
    final result = _mergeNestedControls(candidates);
    result.sort((a, b) {
      final top = (a.rect?.top ?? 0).compareTo(b.rect?.top ?? 0);
      if (top != 0) return top;
      return (a.rect?.left ?? 0).compareTo(b.rect?.left ?? 0);
    });
    return result;
  }

  List<ScoutNode> _inferActionableLabels(List<ScoutNode> nodes) {
    final textNodes = nodes
        .where((node) => node.kind == 'text' && node.label != null)
        .toList(growable: false);
    return [
      for (final node in nodes)
        if ((node.kind == 'tap' || node.kind == 'btn') &&
            !_isStateControlWidgetType(node.widgetType) &&
            (node.label == null ||
                node.id == '${node.kind}.${_slug(node.widgetType)}'))
          _inferActionableLabel(node, textNodes, nodes)
        else
          node,
    ];
  }

  List<ScoutNode> _inferFieldLabels(List<ScoutNode> nodes) {
    final textNodes = nodes
        .where(
          (node) =>
              node.kind == 'text' &&
              node.label != null &&
              node.rect != null &&
              _hasWord(node.label!),
        )
        .toList(growable: false);
    return [
      for (final node in nodes)
        if (node.kind == 'field' &&
            node.rect != null &&
            (node.label == null ||
                node.id == 'field.${_slug(node.widgetType)}'))
          _inferFieldLabel(node, textNodes)
        else
          node,
    ];
  }

  ScoutNode _inferFieldLabel(ScoutNode field, List<ScoutNode> texts) {
    final rect = field.rect!;
    ScoutNode? best;
    var bestScore = double.infinity;
    for (final text in texts) {
      final textRect = text.rect!;
      final aboveGap = rect.top - textRect.bottom;
      final sameColumn =
          textRect.right >= rect.left - 16 && textRect.left <= rect.right + 16;
      final leftGap = rect.left - textRect.right;
      final sameLine = (textRect.center.dy - rect.center.dy).abs() <= 18;
      if (!((aboveGap >= -4 && aboveGap <= 48 && sameColumn) ||
          (leftGap >= 0 && leftGap <= 32 && sameLine))) {
        continue;
      }
      final score = aboveGap >= -4
          ? aboveGap.abs() + (textRect.left - rect.left).abs() * 0.2
          : leftGap + (textRect.center.dy - rect.center.dy).abs();
      if (score < bestScore) {
        bestScore = score;
        best = text;
      }
    }
    final label = best?.label?.trim();
    if (label == null || label.isEmpty) return field;
    if (field.key != null && field.key!.isNotEmpty) {
      return field.copyWith(label: label, confidence: 0.84);
    }
    return field.copyWith(
      id: 'field.${_slug(label)}',
      label: label,
      confidence: 0.84,
    );
  }

  ScoutNode _inferActionableLabel(
    ScoutNode node,
    List<ScoutNode> textNodes,
    List<ScoutNode> allNodes,
  ) {
    final rect = node.rect;
    if (rect == null || rect.width <= 0 || rect.height <= 0) return node;
    final viewportArea = _logicalSize().width * _logicalSize().height;
    final nodeArea = rect.width * rect.height;
    if (viewportArea > 0 && nodeArea / viewportArea > 0.45) {
      return node;
    }

    var contained = [
      for (final textNode in textNodes)
        if (textNode.rect case final textRect?)
          // A cell/card's own label is frequently NOT hit-testable because the
          // card's tappable sits on top of it — so requiring hitTestable left
          // list/grid cells unlabeled (tap.gesturedetector_N noise). Accept
          // non-hittable text when THIS node fully contains it: the node is
          // then what's occluding the text, so borrowing its label is safe.
          if (rect.contains(textRect.center) &&
              textNode.visibleFraction > 0 &&
              _sameOverlayEntry(node, textNode) &&
              (textNode.hitTestable || _contains(rect, textRect)) &&
              _isUsefulActionLabel(textNode.label!))
            textNode,
    ];
    if (contained.isEmpty) return node;
    // Text the control draws itself always wins over text it merely covers.
    // A floating button over a scroll body covers the rows scrolled beneath
    // it; borrowing a row's "Cash" named the "Add Payment" button `btn.cash`,
    // so a swipe meant for the row went to the button and did nothing.
    // Covered text stays a fallback only for a control with no text of its
    // own (a tappable layered over a card's label).
    final own = [
      for (final textNode in contained)
        if (_renderWithin(textNode._renderObject, node._renderObject)) textNode,
    ];
    if (own.isNotEmpty) {
      contained = own;
    } else {
      // Nor does a control take the text of another control drawn over it.
      // A calendar's empty slots lie under a booking card that spans them:
      // each slot covers one of the card's lines, so a slot took the card's
      // name and handle, and a tap on that handle was refused as covered
      // while the card itself went by `_2`.
      contained = [
        for (final textNode in contained)
          if (!_textBelongsToControlAbove(node, textNode, allNodes)) textNode,
      ];
      if (contained.isEmpty) return node;
    }

    contained.sort((a, b) {
      final actionRank = _actionLabelRank(
        b.label!,
      ).compareTo(_actionLabelRank(a.label!));
      if (actionRank != 0) return actionRank;
      return (b.rect?.width ?? 0).compareTo(a.rect?.width ?? 0);
    });
    final label = contained.first.label!;
    // Preserve explicit key-derived handles: when the widget carries a Key,
    // keep its stable `kind.<key>` id (and kind) so agents can discover and
    // target it, and only enrich the human-readable label from contained text.
    if (node.key != null && node.key!.isNotEmpty) {
      return node.copyWith(label: label, confidence: 0.86);
    }
    final kind = _buttonLikeActionLabel(label) ? 'btn' : node.kind;
    return node.copyWith(
      id: '$kind.${_slug(label)}',
      kind: kind,
      label: label,
      confidence: 0.86,
    );
  }

  /// Whether [text] is drawn by another control that lies over [node]: a tap
  /// on the text reaches that control and never [node].
  bool _textBelongsToControlAbove(
    ScoutNode node,
    ScoutNode text,
    List<ScoutNode> allNodes,
  ) {
    final point = text.suggestedTapPoint;
    final nodeRender = node._renderObject;
    if (!text.hitTestable || point == null || nodeRender == null) return false;
    if (_hitTestPathContainsRenderObject(point, nodeRender)) return false;
    for (final other in allNodes) {
      if (identical(other, node)) continue;
      if (other.kind != 'btn' && other.kind != 'tap') continue;
      if (_renderWithin(text._renderObject, other._renderObject)) return true;
    }
    return false;
  }

  bool _isUsefulActionLabel(String label) {
    final trimmed = label.trim();
    if (trimmed.isEmpty) return false;
    if (_iconLabelForText(trimmed) != null) return false;
    if (trimmed.runes.length == 1 && RegExp(r'^\d$').hasMatch(trimmed)) {
      return false;
    }
    if (RegExp(r'^\d+([.,]\d+)?$').hasMatch(trimmed)) {
      return true;
    }
    return _actionLabelRank(trimmed) > 0 ||
        _nonAsciiWordChar.hasMatch(trimmed) ||
        (trimmed.length >= 3 && RegExp(r'[A-Za-z]').hasMatch(trimmed));
  }

  bool _isStateControlWidgetType(String widgetType) {
    return widgetType == 'Switch' ||
        widgetType == 'CupertinoSwitch' ||
        widgetType == 'Checkbox';
  }

  bool _buttonLikeActionLabel(String label) {
    final slug = _slug(label);
    return const {
      'add',
      'add_new_order',
      'cancel',
      'cash',
      'close',
      'confirm',
      'confirm_payment',
      'continue',
      'create_order',
      'done',
      'login',
      'ok',
      'pay',
      'payment',
      'print_receipt',
      'save',
      'select_member',
      'submit',
    }.contains(slug);
  }

  int _actionLabelRank(String label) {
    final slug = _slug(label);
    if (const {
      'confirm_payment',
      'payment',
      'done',
      'create_order',
      'add_new_order',
      'select_member',
      'login',
      'continue',
      'save',
      'ok',
      'cash',
    }.contains(slug)) {
      return 100;
    }
    if (slug.startsWith('payment') || slug.startsWith('confirm')) return 90;
    if (slug.contains('order') || slug.contains('receipt')) return 80;
    if (slug.contains('pay') || slug.contains('cash')) return 70;
    if (slug.contains('add') || slug.contains('select')) return 60;
    return 10;
  }

  /// Numbers equal handles (`btn.save`, `btn.save_2`, ...). Numbering is
  /// sticky: a control that held an ordinal in the previous snapshot keeps it
  /// while it stays mounted, and only newcomers take the lowest free one in
  /// screen order. So adding a cart row named like a grid tile gives the row
  /// `_2` instead of renumbering the tile, and no handle silently moves to
  /// another control between scenes. When a control is replaced its handle
  /// can pass to the new one, but its `instance` differs, so a decision made
  /// on the old control is refused as stale.
  List<ScoutNode> _disambiguateIds(List<ScoutNode> nodes) {
    final groups = <String, List<int>>{};
    for (var index = 0; index < nodes.length; index++) {
      groups.putIfAbsent(nodes[index].id, () => <int>[]).add(index);
    }
    final ordinals = List<int>.filled(nodes.length, 1);
    for (final entry in groups.entries) {
      final members = entry.value;
      if (members.length < 2) continue;
      final taken = <int>{};
      final newcomers = <int>[];
      for (final index in members) {
        final instance = nodes[index].instance;
        final kept = instance == null
            ? null
            : _ordinalIn(_previousNodeHandles[instance], entry.key);
        if (kept != null && taken.add(kept)) {
          ordinals[index] = kept;
        } else {
          newcomers.add(index);
        }
      }
      var next = 1;
      for (final index in newcomers) {
        while (taken.contains(next)) {
          next++;
        }
        taken.add(next);
        ordinals[index] = next;
      }
    }
    final fallbackIds = <String>{};
    final result = [
      for (var index = 0; index < nodes.length; index++)
        _disambiguateFallbackId(
          _disambiguateNode(nodes[index], ordinals[index]),
          fallbackIds,
        ),
    ];
    _previousNodeHandles
      ..clear()
      ..addAll({
        for (final node in result)
          if (node.instance case final int instance) instance: node.id,
      });
    return result;
  }

  /// The ordinal [handle] had among controls named [base], or null.
  int? _ordinalIn(String? handle, String base) {
    if (handle == null) return null;
    if (handle == base) return 1;
    if (!handle.startsWith('${base}_')) return null;
    final ordinal = int.tryParse(handle.substring(base.length + 1));
    return ordinal != null && ordinal >= 2 ? ordinal : null;
  }

  ScoutNode _disambiguateFallbackId(ScoutNode node, Set<String> fallbackIds) {
    final base = node.fallbackId;
    var candidate = base;
    var ordinal = 2;
    while (!fallbackIds.add(candidate)) {
      candidate = '${base}_${ordinal++}';
    }
    return candidate == base ? node : node.copyWith(fallbackId: candidate);
  }

  ScoutNode _disambiguateNode(ScoutNode node, int ordinal) {
    if (ordinal == 1) {
      return node.copyWith(baseId: node.id, ordinal: ordinal);
    }
    final id = '${node.id}_$ordinal';
    return node.copyWith(
      id: id,
      baseId: node.id,
      ordinal: ordinal,
      fallbackId:
          'i${id.hashCode.abs().toString().padLeft(8, '0').substring(0, 6)}',
    );
  }

  List<ScoutNode> _mergeNestedControls(List<ScoutNode> nodes) {
    final result = List<ScoutNode>.from(nodes);
    final indexesToRemove = <int>{};

    for (var i = 0; i < result.length; i++) {
      final node = result[i];
      if (node.kind != 'tap' || node.rect == null) continue;

      var bestButtonIndex = -1;
      var bestOverlap = 0.0;
      for (var j = 0; j < result.length; j++) {
        final candidate = result[j];
        if (candidate.kind != 'btn' || candidate.rect == null) continue;
        // Overlap alone is not nesting: an open menu or sheet sits over the
        // list beneath it, and its buttons must not take that list's labels.
        if (!_sameOverlayEntry(node, candidate)) continue;
        final overlap = _overlapRatio(node.rect!, candidate.rect!);
        if (overlap > bestOverlap) {
          bestOverlap = overlap;
          bestButtonIndex = j;
        }
      }

      if (bestButtonIndex == -1 || bestOverlap < 0.7) continue;
      final button = result[bestButtonIndex];
      if (button.label == null &&
          node.label != null &&
          !_isStateControlWidgetType(button.widgetType)) {
        result[bestButtonIndex] = button.copyWith(
          label: node.label,
          confidence: node.confidence,
        );
      }
      indexesToRemove.add(i);
    }

    // Drop anonymous gesture-detector wrappers: an unlabeled, keyless `tap`
    // node that substantially coincides with a LABELED interactable is a
    // wrapper of that control, not a distinct action — it only adds
    // tap.gesturedetector_N noise, and the labeled sibling is the real
    // handle. Kept when it stands alone (a genuine invisible hit area).
    for (var i = 0; i < result.length; i++) {
      if (indexesToRemove.contains(i)) continue;
      final node = result[i];
      if (node.kind != 'tap' || node.rect == null) continue;
      if ((node.label != null && node.label!.trim().isNotEmpty) ||
          (node.key != null && node.key!.isNotEmpty)) {
        continue;
      }
      for (var j = 0; j < result.length; j++) {
        if (i == j || indexesToRemove.contains(j)) continue;
        final other = result[j];
        if (other.rect == null) continue;
        final labeled =
            (other.label != null && other.label!.trim().isNotEmpty) ||
            (other.key != null && other.key!.isNotEmpty);
        if (!labeled) continue;
        if (other.kind != 'btn' && other.kind != 'tap') continue;
        if (!_sameOverlayEntry(node, other)) continue;
        if (_overlapRatio(node.rect!, other.rect!) >= 0.8) {
          indexesToRemove.add(i);
          break;
        }
      }
    }

    return [
      for (var i = 0; i < result.length; i++)
        if (!indexesToRemove.contains(i)) result[i],
    ];
  }

  /// Whether two nodes stand on the same overlay entry (one route, dialog,
  /// menu or sheet). Each entry's content is a direct child of the Overlay's
  /// theater, so nodes under different children are on different surfaces:
  /// an open menu over a list must neither merge with the rows beneath it
  /// nor borrow their text. Without both render objects the old geometric
  /// rule stands.
  bool _sameOverlayEntry(ScoutNode a, ScoutNode b) {
    final first = _overlayEntryRoot(a._renderObject);
    final second = _overlayEntryRoot(b._renderObject);
    if (first == null || second == null) return true;
    return identical(first, second);
  }

  RenderObject? _overlayEntryRoot(RenderObject? renderObject) {
    final memo = _ancestorMemo?.overlayEntryRoot;
    if (renderObject == null) return null;
    if (memo != null && memo.containsKey(renderObject)) {
      return memo[renderObject];
    }
    // Every render object passed on the way up shares the answer: the child
    // of the first theater above it (or none within 600 levels).
    final path = <RenderObject>[];
    RenderObject? current = renderObject;
    RenderObject? root;
    var resolved = false;
    for (var depth = 0; current != null && depth < 600; depth++) {
      if (memo != null && memo.containsKey(current)) {
        root = memo[current];
        resolved = true;
        break;
      }
      path.add(current);
      final parent = current.parent;
      if (parent != null && _typeName(parent) == '_RenderTheater') {
        root = current;
        resolved = true;
        break;
      }
      current = parent;
    }
    if (memo != null && resolved) {
      for (final member in path) {
        memo[member] = root;
      }
    }
    return root;
  }

  double _overlapRatio(Rect a, Rect b) {
    final left = a.left > b.left ? a.left : b.left;
    final top = a.top > b.top ? a.top : b.top;
    final right = a.right < b.right ? a.right : b.right;
    final bottom = a.bottom < b.bottom ? a.bottom : b.bottom;
    final width = right - left;
    final height = bottom - top;
    if (width <= 0 || height <= 0) return 0;
    final intersection = width * height;
    final smaller = a.width * a.height < b.width * b.height
        ? a.width * a.height
        : b.width * b.height;
    if (smaller <= 0) return 0;
    return intersection / smaller;
  }

  int _nodeRank(ScoutNode node) {
    var rank = 0;
    if (node.kind == 'btn') rank += 20;
    if (node.widgetType == 'TextField' || node.widgetType == 'TextFormField') {
      rank += 20;
    }
    if (node.key != null) rank += 10;
    if (node.label != null) rank += 5;
    // Of two same-kind controls on one rect, the one that reacts is the
    // control, ahead of whichever happened to take the text label (labels
    // are inferred again after this pass). A Slidable wraps its drag
    // detector in an auto-close detector with no callbacks; keeping that one
    // made the row `target_disabled`, so a swipe on the row was refused.
    if (node.enabled) rank += 6;
    return rank;
  }

  bool _sameRect(Rect? a, Rect? b) {
    if (a == null || b == null) return false;
    return (a.left - b.left).abs() < 0.5 &&
        (a.top - b.top).abs() < 0.5 &&
        (a.width - b.width).abs() < 0.5 &&
        (a.height - b.height).abs() < 0.5;
  }

  _TextTargetMatch? _findVisibleTextMatch(String text, {bool loose = false}) {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return null;
    final wanted = text.trim();
    final wantedLower = wanted.toLowerCase();
    final exact = <_TextTargetMatch>[];
    final contains = <_TextTargetMatch>[];
    final truncated = <_TextTargetMatch>[];
    _walk(root, (Element element) {
      final own = _ownText(element.widget)?.trim();
      if (own == null || own.isEmpty) return;
      final rect = _rectFor(element);
      if (rect == null || _visibleRectFor(rect) == null) return;
      final node = _nodeFromElement(element);
      if (node == null) return;
      final actionable = _nearestActionableAncestor(element);
      final match = _TextTargetMatch(text: node, actionable: actionable);
      if (own == wanted) {
        exact.add(match);
        return;
      }
      final ownLower = own.toLowerCase();
      if (wanted.length >= 3 && ownLower.contains(wantedLower)) {
        contains.add(match);
      }
      // Truncation: the on-screen label is a shortened prefix of the query
      // (e.g. "Prenatal Bliss…" for "Prenatal Bliss Massage"). Only with the
      // explicit `loose` opt-in, since it is a weaker signal.
      if (loose) {
        final stripped = ownLower.replaceAll(RegExp(r'[…\.\s]+$'), '');
        if (stripped.length >= 4 && wantedLower.startsWith(stripped)) {
          truncated.add(match);
        }
      }
    });
    return _bestTextTargetMatch(exact) ??
        _bestTextTargetMatch(contains) ??
        _bestTextTargetMatch(truncated);
  }

  _TextTargetMatch? _bestTextTargetMatch(List<_TextTargetMatch> matches) {
    if (matches.isEmpty) return null;
    matches.sort(
      (a, b) => _textTargetMatchRank(b).compareTo(_textTargetMatchRank(a)),
    );
    return matches.first;
  }

  int _textTargetMatchRank(_TextTargetMatch match) {
    var score = 0;
    if (match.text.hitTestable) score += 40;
    final actionable = match.actionable;
    if (actionable != null) {
      score += 25;
      if (actionable.enabled) score += 8;
      if (actionable.id == match.text.id) score += 6;
      final actionRect = actionable.rect;
      final textRect = match.text.rect;
      if (actionRect != null && textRect != null) {
        final ratio = _areaRatio(actionRect, textRect);
        if (ratio <= 8) {
          score += 8;
        } else if (ratio > 24) {
          score -= 12;
        }
      }
    }
    if (match.text.visibleFraction >= 1) score += 4;
    final top = match.text.rect?.top ?? 0;
    score -= (top / 100).round();
    return score;
  }

  double _areaRatio(Rect outer, Rect inner) {
    final innerArea = _rectArea(inner);
    if (innerArea <= 0) return double.infinity;
    return _rectArea(outer) / innerArea;
  }

  List<Map<String, Object?>> _buildControlGroups(ScoutSnapshot snapshot) {
    final surface = _detectCustomInputSurface(snapshot);
    if (surface == null) return const [];
    if (surface.sensitive) _rememberSensitiveValue(surface.currentValue);
    return [surface.toControlGroupJson()];
  }

  List<Map<String, Object?>> _buildSuggestedActions(
    ScoutSnapshot snapshot,
    List<Map<String, Object?>> controlGroups,
  ) {
    final suggestions = <Map<String, Object?>>[];
    if (controlGroups.isNotEmpty) {
      suggestions.add({
        'intent': 'enterValue',
        'method': 'tapSequence',
        'reason':
            'A custom control group is visible. It is not a text field; operate it by tapping the exposed child controls in order, then tap the commit action if needed.',
      });
    }
    if (snapshot.fields.isNotEmpty) {
      suggestions.add({
        'intent': 'fillForm',
        'method': 'fill',
        'fields': [
          for (final field in snapshot.fields.take(20))
            {
              'target': field.id,
              if (field.label != null) 'label': field.label,
              ...field.serializedFieldState,
            },
        ],
      });
    }
    final pickerOptions = _pickerOptions(snapshot);
    if (pickerOptions.isNotEmpty) {
      final dateLike = pickerOptions.any(
        (option) => _datePresetSlugs.contains(option['slug']),
      );
      suggestions.add({
        'intent': dateLike ? 'setDateRange' : 'selectOption',
        'method': 'tap',
        'options': [
          for (final option in pickerOptions.take(16))
            {
              'label': option['label'],
              'target': option['target'],
              if (option['selected'] != null) 'selected': option['selected'],
            },
        ],
      });
    }
    final commit = _customInputCommitAction(snapshot);
    if (commit != null && snapshot.fields.isNotEmpty) {
      suggestions.add({
        'intent': 'submitForm',
        'method': 'tap',
        'target': commit.id,
        if (commit.label != null) 'label': commit.label,
      });
    }
    return suggestions;
  }

  List<Map<String, Object?>> _pickerOptions(ScoutSnapshot snapshot) {
    final options = <Map<String, Object?>>[];
    final seen = <String>{};
    for (final node in [...snapshot.interactables, ...snapshot.textTargets]) {
      final label = node.label?.trim();
      if (label == null || label.isEmpty) continue;
      final slug = _slug(label);
      final pickerLike =
          _datePresetSlugs.contains(slug) ||
          _genericPickerSlugs.contains(slug) ||
          _pickerWidgetTypes.contains(node.widgetType);
      if (!pickerLike) continue;
      if (node.visibleFraction <= 0) continue;
      final target = node.kind == 'text'
          ? node.enclosingTarget ?? node.id
          : node.id;
      final key = '$slug:$target';
      if (!seen.add(key)) continue;
      options.add({
        'label': label,
        'slug': slug,
        'target': target,
        if (node.selected != null) 'selected': node.selected,
      });
    }
    options.sort(
      (a, b) => a['label'].toString().compareTo(b['label'].toString()),
    );
    return options;
  }

  static const Set<String> _datePresetSlugs = {
    'today',
    'yesterday',
    'tomorrow',
    'this_week',
    'last_week',
    'next_week',
    'this_month',
    'last_month',
    'next_month',
    'this_year',
    'last_year',
    'custom',
    'custom_range',
  };

  static const Set<String> _genericPickerSlugs = {
    'all',
    'active',
    'inactive',
    'enabled',
    'disabled',
    'pending',
    'approved',
    'rejected',
    'paid',
    'unpaid',
  };

  static const Set<String> _pickerWidgetTypes = {
    'ChoiceChip',
    'FilterChip',
    'DropdownMenuItem',
    'PopupMenuItem',
    'CupertinoSegmentedControl',
  };

  Map<String, Object?> _buildVisualTree(
    ScoutSnapshot snapshot,
    List<Map<String, Object?>> controlGroups,
  ) {
    final children = <Map<String, Object?>>[];
    if (controlGroups.isNotEmpty) {
      children.add(_visualRegionForControlGroups(snapshot, controlGroups));
    } else if (snapshot.overlays.isNotEmpty) {
      for (final overlay in snapshot.overlays) {
        children.add(_visualRegionForOverlay(snapshot, overlay, controlGroups));
      }
    } else {
      children.addAll(_visualRows(snapshot));
    }
    return {
      'kind': 'screen',
      'label': snapshot.screen,
      'rect': [0, 0, snapshot.logicalSize.width, snapshot.logicalSize.height],
      'children': children,
    };
  }

  Map<String, Object?> _visualRegionForControlGroups(
    ScoutSnapshot snapshot,
    List<Map<String, Object?>> controlGroups,
  ) {
    final groupRects = [
      for (final group in controlGroups) ?_rectFromJsonList(group['rect']),
    ];
    final bounds = groupRects.reduce(
      (value, element) => value.expandToInclude(element),
    );
    final region = Rect.fromLTRB(
      (bounds.left - 96).clamp(0, snapshot.logicalSize.width),
      (bounds.top - 120).clamp(0, snapshot.logicalSize.height),
      (bounds.right + 96).clamp(0, snapshot.logicalSize.width),
      (bounds.bottom + 96).clamp(0, snapshot.logicalSize.height),
    );
    final horizontalBand = Rect.fromLTRB(
      region.left,
      0,
      region.right,
      snapshot.logicalSize.height,
    );
    final titleCandidates = [
      for (final node in snapshot.textTargets)
        if (node.rect case final rect?)
          if (rect.center.dy < bounds.top &&
              region.contains(rect.center) &&
              horizontalBand.contains(rect.center) &&
              rect.width >= bounds.width * 0.5 &&
              !_looksLikePureValue(node.label))
            node,
    ]..sort(_compareNodesByPosition);
    final displayCandidates = [
      for (final node in snapshot.textTargets)
        if (node.rect case final rect?)
          if (rect.center.dy < bounds.top &&
              region.contains(rect.center) &&
              _looksLikePureValue(node.label))
            node,
    ]..sort(_compareNodesByPosition);
    final actionNodes = [
      for (final node in snapshot.interactables)
        if (node.kind == 'btn' && node.label != null)
          if (node.rect case final rect?)
            if (rect.center.dy > bounds.bottom - 8 &&
                region.contains(rect.center))
              _visualNode(node, role: 'action'),
    ];
    final children = <Map<String, Object?>>[
      if (titleCandidates.isNotEmpty)
        _visualNode(titleCandidates.first, role: 'title'),
      for (final node in displayCandidates) _visualNode(node, role: 'display'),
      ...controlGroups,
      if (actionNodes.isNotEmpty) {'kind': 'actions', 'children': actionNodes},
    ];
    return {
      'kind': 'dialog',
      'label': titleCandidates.isEmpty
          ? 'custom control'
          : titleCandidates.first.label,
      'rect': _rectToJson(region),
      'children': children,
    };
  }

  Map<String, Object?> _visualRegionForOverlay(
    ScoutSnapshot snapshot,
    Map<String, Object?> overlay,
    List<Map<String, Object?>> controlGroups,
  ) {
    final rect = _rectFromJsonList(overlay['rect']);
    final textNodes = [
      for (final node in snapshot.textTargets)
        if (rect == null || _nodeInsideRect(node, rect)) node,
    ];
    textNodes.sort(_compareNodesByPosition);
    final containedGroups = [
      for (final group in controlGroups)
        if (rect == null || _rectContainsJsonRect(rect, group['rect'])) group,
    ];
    final groupedNodeIds = _nodeIdsInControlGroups(containedGroups);
    final actions = [
      for (final node in snapshot.interactables)
        if ((rect == null || _nodeInsideRect(node, rect)) &&
            node.kind == 'btn' &&
            node.label != null &&
            !groupedNodeIds.contains(node.id))
          _visualNode(node, role: 'action'),
    ];
    final children = <Map<String, Object?>>[];
    if (textNodes.isNotEmpty) {
      children.add(_visualNode(textNodes.first, role: 'title'));
    }
    for (final node in textNodes.skip(1)) {
      if (groupedNodeIds.contains(node.id)) continue;
      final label = node.label ?? '';
      children.add(
        _visualNode(
          node,
          role: _digitsOnly(label).length >= 2 ? 'display' : 'text',
        ),
      );
    }
    children.addAll(containedGroups);
    if (actions.isNotEmpty) {
      children.add({'kind': 'actions', 'children': actions});
    }
    return {
      'kind': overlay['kind'] ?? 'region',
      'label': textNodes.isEmpty ? overlay['label'] : textNodes.first.label,
      'rect': overlay['rect'],
      'children': children,
    };
  }

  List<Map<String, Object?>> _visualRows(ScoutSnapshot snapshot) {
    final nodes =
        [
            ...snapshot.fields,
            ...snapshot.interactables,
            ...snapshot.textTargets,
          ].where((node) => node.visibleFraction > 0).toList(growable: false)
          ..sort(_compareNodesByPosition);
    return [for (final node in nodes.take(60)) _visualNode(node)];
  }

  List<Map<String, Object?>> _buildStructuredRows(ScoutSnapshot snapshot) {
    final viewportArea =
        snapshot.logicalSize.width * snapshot.logicalSize.height;
    final candidates =
        <
          ({
            ScoutNode primary,
            Rect rect,
            List<ScoutNode> texts,
            List<ScoutNode> actions,
          })
        >[];

    for (final node in snapshot.interactables) {
      final rect = node.rect;
      if (rect == null || node.visibleFraction <= 0) continue;
      if (rect.width < 80 || rect.height < 28) continue;
      final area = _rectArea(rect);
      if (viewportArea > 0 && area / viewportArea > 0.35) continue;
      final texts = [
        for (final text in snapshot.textTargets)
          if (text.rect case final textRect?)
            if (text.visibleFraction > 0 &&
                rect.contains(textRect.center) &&
                _isStructuredRowText(text.label))
              text,
      ]..sort(_compareNodesByPosition);
      final uniqueText = _uniqueNodesByLabel(texts);
      if (uniqueText.length < 2) continue;
      final actions = [
        node,
        for (final action in snapshot.interactables)
          if (action.id != node.id)
            if (action.rect case final actionRect?)
              if (action.visibleFraction > 0 &&
                  rect.contains(actionRect.center))
                action,
      ]..sort(_compareNodesByPosition);
      candidates.add((
        primary: node,
        rect: rect,
        texts: uniqueText,
        actions: actions,
      ));
    }

    final kept =
        <
          ({
            ScoutNode primary,
            Rect rect,
            List<ScoutNode> texts,
            List<ScoutNode> actions,
          })
        >[];
    candidates.sort(
      (a, b) => _rowCandidateRank(b).compareTo(_rowCandidateRank(a)),
    );
    for (final candidate in candidates) {
      final duplicate = kept.any(
        (row) =>
            _overlapRatio(row.rect, candidate.rect) > 0.78 ||
            _sameRowText(row.texts, candidate.texts),
      );
      if (!duplicate) kept.add(candidate);
    }
    kept.sort((a, b) {
      final top = a.rect.top.compareTo(b.rect.top);
      if (top != 0) return top;
      return a.rect.left.compareTo(b.rect.left);
    });

    final slugCounts = <String, int>{};
    final result = [
      for (var i = 0; i < kept.length && i < 80; i++)
        _structuredRowJson(kept[i], i, slugCounts),
    ];
    final existingTextSets = {
      for (final row in result) _rowTextKey(row['text']),
    }..remove('');
    for (final row in _textGeometryRows(snapshot, startIndex: result.length)) {
      final key = _rowTextKey(row['text']);
      if (key.isNotEmpty && existingTextSets.contains(key)) continue;
      result.add(row);
      existingTextSets.add(key);
      if (result.length >= 80) break;
    }
    return result;
  }

  int _rowCandidateRank(
    ({
      ScoutNode primary,
      Rect rect,
      List<ScoutNode> texts,
      List<ScoutNode> actions,
    })
    candidate,
  ) {
    final keyBonus = (candidate.primary.key ?? '').isNotEmpty ? 30 : 0;
    final labelBonus = (candidate.primary.label ?? '').isNotEmpty ? 15 : 0;
    return candidate.texts.length * 100 +
        candidate.actions.length * 8 +
        keyBonus +
        labelBonus +
        (candidate.rect.width / 100).round();
  }

  Map<String, Object?> _structuredRowJson(
    ({
      ScoutNode primary,
      Rect rect,
      List<ScoutNode> texts,
      List<ScoutNode> actions,
    })
    row,
    int index,
    Map<String, int> slugCounts,
  ) {
    final labels = [
      for (final text in row.texts)
        if ((text.label ?? '').trim().isNotEmpty) text.label!.trim(),
    ];
    final baseSlug = _slug(labels.isEmpty ? 'row_${index + 1}' : labels.first);
    final ordinal = slugCounts.update(
      baseSlug,
      (value) => value + 1,
      ifAbsent: () => 1,
    );
    final rowId = ordinal == 1 ? 'row.$baseSlug' : 'row.${baseSlug}_$ordinal';
    final primaryTarget = row.primary.id;
    final handles = <String, String>{
      rowId: primaryTarget,
      'row.${index + 1}': primaryTarget,
    };
    if (ordinal == 1) handles['row.$baseSlug'] = primaryTarget;
    for (final action in row.actions) {
      final actionSlug = _rowActionSlug(action);
      if (actionSlug.isEmpty) continue;
      handles['$rowId.$actionSlug'] = action.id;
      if (ordinal == 1) handles['row.$baseSlug.$actionSlug'] = action.id;
    }
    return {
      'id': rowId,
      'index': index,
      'kind': 'row',
      'label': labels.take(4).join(' | '),
      'text': labels,
      'rect': _rectToJson(row.rect),
      'primaryTarget': primaryTarget,
      'actions': [
        for (final action in row.actions)
          {
            'id': action.id,
            'kind': action.kind,
            if (action.label != null) 'label': action.label,
            'role': action.id == primaryTarget ? 'primary' : 'action',
          },
      ],
      'handles': handles,
    };
  }

  List<Map<String, Object?>> _textGeometryRows(
    ScoutSnapshot snapshot, {
    int startIndex = 0,
  }) {
    final textNodes = [
      for (final node in snapshot.textTargets)
        if (node.visibleFraction > 0 &&
            node.rect != null &&
            _isStructuredRowText(node.label))
          node,
    ]..sort(_compareNodesByPosition);
    final rows = <List<ScoutNode>>[];
    for (final node in textNodes) {
      final rect = node.rect!;
      List<ScoutNode>? row;
      for (final candidate in rows) {
        final bounds = candidate
            .map((node) => node.rect!)
            .reduce((value, element) => value.expandToInclude(element));
        final sameLine = (bounds.center.dy - rect.center.dy).abs() <= 14;
        final stackedLine =
            rect.top - bounds.bottom <= 32 &&
            (rect.left - bounds.left).abs() <= 32;
        if (sameLine || stackedLine || bounds.overlaps(rect)) {
          row = candidate;
          break;
        }
      }
      (row ?? (rows..add(<ScoutNode>[])).last).add(node);
    }
    final result = <Map<String, Object?>>[];
    for (var i = 0; i < rows.length && result.length < 80; i++) {
      final row = _uniqueNodesByLabel(rows[i])..sort(_compareNodesByPosition);
      if (row.length < 2) continue;
      final rect = row
          .map((node) => node.rect!)
          .reduce((value, element) => value.expandToInclude(element));
      final labels = [for (final node in row) node.label!.trim()];
      final rowIndex = startIndex + result.length;
      final baseSlug = _slug(
        labels.isEmpty ? 'row_${rowIndex + 1}' : labels.first,
      );
      final rowId = 'row.$baseSlug';
      final actionBand = Rect.fromLTRB(
        0,
        (rect.top - 12).clamp(0, snapshot.logicalSize.height),
        snapshot.logicalSize.width,
        (rect.bottom + 12).clamp(0, snapshot.logicalSize.height),
      );
      final actions = [
        for (final action in snapshot.interactables)
          if (action.rect case final actionRect?)
            if (action.visibleFraction > 0 &&
                actionBand.contains(actionRect.center))
              action,
      ]..sort(_compareNodesByPosition);
      final primary = actions.length == 1 ? actions.single.id : null;
      final handles = <String, String>{};
      if (primary != null) {
        handles[rowId] = primary;
        handles['row.${rowIndex + 1}'] = primary;
      }
      for (final action in actions) {
        final actionSlug = _rowActionSlug(action);
        if (actionSlug.isEmpty) continue;
        handles['$rowId.$actionSlug'] = action.id;
      }
      result.add({
        'id': rowId,
        'index': rowIndex,
        'kind': 'textRow',
        'label': labels.take(4).join(' | '),
        'text': labels,
        'rect': _rectToJson(rect),
        'primaryTarget': ?primary,
        if (actions.isNotEmpty)
          'actions': [
            for (final action in actions)
              {
                'id': action.id,
                'kind': action.kind,
                if (action.label != null) 'label': action.label,
                'role': action.id == primary ? 'primary' : 'action',
              },
          ],
        'handles': handles,
      });
    }
    return result;
  }

  String _rowTextKey(Object? value) {
    if (value is! List) return '';
    return value.map((item) => item.toString().trim().toLowerCase()).join('|');
  }

  List<ScoutNode> _uniqueNodesByLabel(List<ScoutNode> nodes) {
    final seen = <String>{};
    final result = <ScoutNode>[];
    for (final node in nodes) {
      final label = node.label?.trim();
      if (label == null || label.isEmpty) continue;
      if (seen.add(label.toLowerCase())) result.add(node);
    }
    return result;
  }

  bool _sameRowText(List<ScoutNode> a, List<ScoutNode> b) {
    final aLabels = {for (final node in a) ?node.label?.trim().toLowerCase()};
    final bLabels = {for (final node in b) ?node.label?.trim().toLowerCase()};
    return aLabels.isNotEmpty &&
        aLabels.length == bLabels.length &&
        aLabels.containsAll(bLabels);
  }

  bool _isStructuredRowText(String? label) {
    final trimmed = label?.trim();
    if (trimmed == null || trimmed.isEmpty) return false;
    if (trimmed.length > 80) return false;
    return RegExp(r'[A-Za-z0-9]').hasMatch(trimmed);
  }

  String _rowActionSlug(ScoutNode action) {
    final label = action.label?.trim();
    if (label != null && label.isNotEmpty) {
      final slug = _slug(label);
      if (slug.startsWith('chevron_right') ||
          slug == 'arrow_forward_ios' ||
          slug == 'arrow_forward') {
        return 'open';
      }
      if (slug == 'more' || slug.startsWith('more_')) return 'more_actions';
      return slug;
    }
    final parts = action.id.split('.');
    final slug = parts.isEmpty ? '' : _slug(parts.last);
    if (slug.startsWith('chevron_right')) return 'open';
    if (slug.startsWith('gesturedetector')) return 'open';
    return slug;
  }

  Map<String, Object?> _visualNode(ScoutNode node, {String? role}) {
    return {
      'kind': node.kind == 'btn' || node.kind == 'tap' ? 'button' : node.kind,
      'role': ?role,
      'label': node.label,
      'id': node.id,
      if (node.label != null && RegExp(r'^\d$').hasMatch(node.label!.trim()))
        'tapAlias': 'key.${node.label!.trim()}',
      'rect': _rectToJson(node.rect),
      'hitTestable': node.hitTestable,
      'enabled': node.enabled,
    };
  }

  bool _looksLikePureValue(String? label) {
    if (label == null) return false;
    final trimmed = label.trim();
    if (trimmed.isEmpty) return false;
    return RegExp(r'^[\d\s()+\-.]+$').hasMatch(trimmed) &&
        _digitsOnly(trimmed).isNotEmpty;
  }

  Set<String> _nodeIdsInControlGroups(List<Map<String, Object?>> groups) {
    final ids = <String>{};
    for (final group in groups) {
      final children = group['children'];
      if (children is! List) continue;
      for (final child in children) {
        if (child is Map && child['targetId'] is String) {
          ids.add(child['targetId'] as String);
        }
      }
    }
    return ids;
  }

  int _compareNodesByPosition(ScoutNode a, ScoutNode b) {
    final top = (a.rect?.top ?? 0).compareTo(b.rect?.top ?? 0);
    if (top != 0) return top;
    return (a.rect?.left ?? 0).compareTo(b.rect?.left ?? 0);
  }

  List<double>? _rectToJson(Rect? rect) {
    if (rect == null) return null;
    return [rect.left, rect.top, rect.width, rect.height];
  }

  Rect? _rectFromJsonList(Object? value) {
    if (value is! List || value.length != 4) return null;
    final left = _numberToDouble(value[0]);
    final top = _numberToDouble(value[1]);
    final width = _numberToDouble(value[2]);
    final height = _numberToDouble(value[3]);
    if (left == null || top == null || width == null || height == null) {
      return null;
    }
    return Rect.fromLTWH(left, top, width, height);
  }

  bool _nodeInsideRect(ScoutNode node, Rect rect) {
    final nodeRect = node.rect;
    if (nodeRect == null) return false;
    return rect.contains(nodeRect.center);
  }

  bool _rectContainsJsonRect(Rect container, Object? value) {
    final rect = _rectFromJsonList(value);
    if (rect == null) return false;
    return container.contains(rect.center);
  }

  double? _numberToDouble(Object? value) {
    if (value is int) return value.toDouble();
    if (value is double) return value;
    return null;
  }

  _CustomInputSurface? _detectCustomInputSurface(
    ScoutSnapshot snapshot, {
    String? target,
  }) {
    final digitText = <String, ScoutNode>{};
    for (final node in [...snapshot.textTargets, ...snapshot.interactables]) {
      final label = node.label?.trim();
      if (label == null || !RegExp(r'^\d$').hasMatch(label)) continue;
      if (node.visibleFraction <= 0 || !node.hitTestable) continue;
      digitText[label] = node;
    }
    if (digitText.length < 8) return null;
    // Every numeric keypad has a 0 key; a month or date grid (days 1-9) does
    // not. Without this, calendars were reported as keypads.
    if (!digitText.containsKey('0')) return null;
    if (!_looksLikeKeyGrid(digitText.values.toList(growable: false))) {
      return null;
    }

    final targetFound =
        target == null ||
        target.trim().isEmpty ||
        snapshot.textTargets.any((node) => node.matches(target)) ||
        snapshot.interactables.any((node) => node.matches(target)) ||
        snapshot.visibleText.any((text) => _slug(text) == _slug(target));
    if (!targetFound && snapshot.overlays.isEmpty) return null;

    final commitAction = _customInputCommitAction(snapshot);
    final currentValue = _visibleInputValue(snapshot, digitText.values);
    return _CustomInputSurface(
      kind: 'custom_numeric_keypad',
      label: target,
      currentValue: currentValue,
      keys: digitText,
      commitAction: commitAction,
      targetMatched: targetFound,
      sensitive: _customInputSurfaceIsSensitive(snapshot, currentValue),
    );
  }

  /// A keypad enters a secret only when the visible, hit-testable screen says
  /// so (PIN, passcode, OTP, password, security code, ...) or its display is
  /// masked. Remembering every keypad value as a secret made Scout scrub phone
  /// numbers, prefixes such as `+60`, and date digits from all later output,
  /// including the agent's own target ids.
  bool _customInputSurfaceIsSensitive(
    ScoutSnapshot snapshot,
    String? currentValue,
  ) {
    if (currentValue != null && RegExp(r'[•●∗*]').hasMatch(currentValue)) {
      return true;
    }
    for (final node in [...snapshot.textTargets, ...snapshot.interactables]) {
      if (!node.hitTestable) continue;
      for (final descriptor in [node.label, node.key]) {
        if (descriptor != null && _sensitiveDescriptor(descriptor)) {
          return true;
        }
      }
    }
    return false;
  }

  bool _looksLikeKeyGrid(List<ScoutNode> keys) {
    final centers = [
      for (final key in keys)
        if (key.rect case final rect?) rect.center,
    ];
    if (centers.length < 8) return false;
    final rows = <int>{};
    final cols = <int>{};
    for (final center in centers) {
      rows.add((center.dy / 24).round());
      cols.add((center.dx / 24).round());
    }
    return rows.length >= 3 && cols.length >= 3;
  }

  ScoutNode? _customInputCommitAction(ScoutSnapshot snapshot) {
    const commitSlugs = {
      'save',
      'done',
      'ok',
      'confirm',
      'submit',
      'continue',
      'apply',
    };
    final candidates = [
      for (final node in [...snapshot.interactables, ...snapshot.textTargets])
        if (node.label case final label?)
          if (commitSlugs.contains(_slug(label)) &&
              node.visibleFraction > 0 &&
              (node.suggestedTapPoint != null || node.rect != null))
            node,
    ];
    if (candidates.isEmpty) return null;
    candidates.sort(
      (a, b) => (b.kind == 'btn' ? 1 : 0).compareTo(a.kind == 'btn' ? 1 : 0),
    );
    return candidates.first;
  }

  String? _visibleInputValue(
    ScoutSnapshot snapshot,
    Iterable<ScoutNode> keyNodes,
  ) {
    final keyRects = [for (final key in keyNodes) ?key.rect];
    final values = <String>[];
    for (final node in snapshot.textTargets) {
      final label = node.label?.trim();
      final rect = node.rect;
      if (label == null || rect == null) continue;
      // Ignore text that cannot be hit (e.g. the base screen sitting behind a
      // dialog's modal barrier); the keypad's own value display is on top and
      // hit-testable, so this keeps an unrelated digit-bearing label from
      // winning as the current value.
      if (!node.hitTestable) continue;
      if (RegExp(r'^\d$').hasMatch(label)) continue;
      final digits = _digitsOnly(label);
      if (digits.length < 2) continue;
      final overlapsKey = keyRects.any(
        (keyRect) => _overlapRatio(rect, keyRect) > 0.2,
      );
      if (!overlapsKey) values.add(label);
    }
    if (values.isEmpty) return null;
    values.sort(
      (a, b) => _digitsOnly(b).length.compareTo(_digitsOnly(a).length),
    );
    return values.first;
  }

  String _digitsOnly(String value) => value.replaceAll(RegExp(r'\D'), '');

  List<Map<String, Object?>> _inputRecoverySuggestions(String? target) {
    return [
      {
        'intent': 'enterValue',
        if (target != null && target.isNotEmpty) 'target': target,
        'method': 'inspectThenTapControls',
        'reason':
            'No EditableText matched. If the app uses a custom keypad, picker, stepper, or similar control, use inspect visualTree/controlGroups to identify the visible buttons and tap them explicitly.',
      },
    ];
  }

  ScoutNode? _nearestActionableAncestor(Element element) {
    ScoutNode? result;
    element.visitAncestorElements((Element ancestor) {
      final node = _nodeFromElement(ancestor);
      if (node != null && node.kind != 'text' && node.kind != 'field') {
        result = node;
        return false;
      }
      return true;
    });
    return result == null ? null : _canonicalInteractable(result!);
  }

  ScoutNode _canonicalInteractable(ScoutNode target) {
    final snapshot = _snapshot();
    for (final node in snapshot.interactables) {
      if (node.label != null &&
          node.label == target.label &&
          node.rect != null &&
          target.rect != null &&
          _overlapRatio(node.rect!, target.rect!) > 0.7) {
        return node;
      }
    }
    for (final node in snapshot.interactables) {
      if (node.kind == target.kind &&
          node.label == target.label &&
          _sameRect(node.rect, target.rect)) {
        return node;
      }
    }
    for (final node in snapshot.interactables) {
      if (_sameRect(node.rect, target.rect)) {
        return node;
      }
    }
    return target;
  }

  EditableTextState? _editableStateBelow(Element element) {
    if (element is StatefulElement && element.state is EditableTextState) {
      return element.state as EditableTextState;
    }
    EditableTextState? result;
    element.visitChildElements((Element child) {
      result ??= _editableStateBelow(child);
    });
    return result;
  }

  NavigatorState? _findActiveNavigator(Element root) {
    NavigatorState? result;
    _walk(root, (Element element) {
      if (element is StatefulElement && element.state is NavigatorState) {
        result = element.state as NavigatorState;
      }
    });
    return result;
  }

  /// Finds the navigator that owns a full-view ModalBarrier. Nested
  /// navigators can have their own local barriers and are often deeper in the
  /// element tree, but popping them while a root dialog is active leaves the
  /// dialog stranded over the wrong page.
  NavigatorState? _findViewportModalNavigator(Element root) {
    final logicalSize = _logicalSize();
    NavigatorState? result;
    _walkVisible(root, (Element element) {
      if (!_isModalBarrierWidget(element.widget) ||
          !_isBlockingModalBarrierWidget(element.widget)) {
        return;
      }
      final rect = _rectFor(element);
      final visibleRect = rect == null ? null : _visibleRectFor(rect);
      if (visibleRect == null ||
          visibleRect.width < logicalSize.width * 0.90 ||
          visibleRect.height < logicalSize.height * 0.90) {
        return;
      }
      element.visitAncestorElements((ancestor) {
        if (ancestor is StatefulElement && ancestor.state is NavigatorState) {
          result = ancestor.state as NavigatorState;
          return false;
        }
        return true;
      });
    });
    return result;
  }
}
