import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_scout_helper/flutter_scout_helper.dart';
import 'package:flutter_test/flutter_test.dart';

/// [depth] wrapper levels, like a press-effect card's ripple, rim, shadow
/// and clip layers between the tappable and its content.
Widget _deep(Widget child, int depth) {
  var widget = child;
  for (var i = 0; i < depth; i++) {
    widget = Padding(padding: EdgeInsets.zero, child: widget);
  }
  return widget;
}

/// A custom pressable that is a target through its Semantics only.
Widget _pressable({required Widget child}) => Semantics(
  button: true,
  selected: false,
  onTap: () {},
  child: Listener(onPointerUp: (_) {}, child: _deep(child, 22)),
);

void main() {
  testWidgets('controls are named after their own text, not their icons, '
      'avatar initials or GlobalKey hashes', (tester) async {
    FlutterScoutHelper.ensureRegistered();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              // Product tile: placeholder glyph, name, price, stock glyph.
              SizedBox(
                height: 64,
                child: _pressable(
                  child: Row(
                    children: [
                      const Icon(CupertinoIcons.cube_box_fill),
                      Expanded(
                        child: Column(
                          children: [
                            const Text('Thai Yoga'),
                            Row(
                              children: const [
                                Text('RM 120.00'),
                                Icon(CupertinoIcons.cube_box),
                                Text('5'),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // Menu row: GlobalKey, invisible checkmark, item icon, title.
              CupertinoButton(
                key: GlobalKey(),
                onPressed: () {},
                child: Row(
                  children: [
                    const AnimatedOpacity(
                      opacity: 0,
                      duration: Duration.zero,
                      child: Icon(CupertinoIcons.checkmark),
                    ),
                    const Icon(CupertinoIcons.pencil),
                    Expanded(child: _deep(const Text('Advanced Edit'), 4)),
                  ],
                ),
              ),
              // Member card: avatar initials before the name.
              SizedBox(
                height: 64,
                child: _pressable(
                  child: const Row(
                    children: [
                      CircleAvatar(child: Text('ZY')),
                      Column(
                        children: [
                          Row(children: [Text('Zern Yet'), Icon(Icons.male)]),
                          Text('0123456789'),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              // Adjacent chips, each with its own text.
              Row(
                children: [
                  for (final chip in ['Points', 'Credit'])
                    GestureDetector(onTap: () {}, child: Text(chip)),
                ],
              ),
              // Filter segments whose labels differ only by a symbol.
              GestureDetector(onTap: () {}, child: const Text('<180 days')),
              GestureDetector(onTap: () {}, child: const Text('>180 days')),
              // Icon-only controls keep their icon name.
              IconButton(onPressed: () {}, icon: const Icon(Icons.search)),
              // A string key still names a control; a feature key above it
              // is still an alternate handle.
              TextButton(
                key: const ValueKey('menu_button'),
                onPressed: () {},
                child: const Text('Default'),
              ),
              KeyedSubtree(
                key: const ValueKey('feature.order_menu'),
                child: TextButton(
                  onPressed: () {},
                  child: const Text('Custom menu'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final controls = FlutterScoutHelper.debugRuntime
        .debugSnapshot()
        .interactables;
    final ids = controls.map((node) => node.id).toList();
    expect(
      ids,
      containsAll(<String>[
        'btn.thai_yoga',
        'btn.advanced_edit',
        'btn.zern_yet',
        'tap.lt_180_days',
        'tap.gt_180_days',
        'btn.search',
        'btn.menu_button',
        'btn.custom_menu',
      ]),
    );
    expect(ids.where((id) => id.contains('globalkey')), isEmpty);
    // A chip is not also named after the chip next to it.
    final points = controls.singleWhere((node) => node.id == 'tap.points');
    expect(points.altIds, isNot(contains('tap.credit')));
    final keyed = controls.singleWhere((node) => node.id == 'btn.menu_button');
    expect(keyed.label, 'Default');
    final menu = controls.singleWhere((node) => node.id == 'btn.custom_menu');
    expect(menu.altIds, contains('btn.feature_order_menu'));
    expect(
      FlutterScoutHelper.debugRuntime.debugResolveTarget(
        'tap.lt_180_days',
      )['status'],
      'unique',
    );
  });

  testWidgets('a control under another control does not take the name of '
      'the text drawn over it', (tester) async {
    FlutterScoutHelper.ensureRegistered();
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 150,
              // A calendar column: four empty slots, and over them a booking
              // card as tall as all four, each of its lines inside one slot.
              child: Stack(
                children: [
                  Column(
                    children: [
                      for (var i = 0; i < 4; i++)
                        SizedBox(
                          height: 60,
                          child: _pressable(child: const SizedBox.expand()),
                        ),
                    ],
                  ),
                  Positioned(
                    top: 0,
                    width: 150,
                    height: 240,
                    child: Semantics(
                      button: true,
                      onTap: () {},
                      child: Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerUp: (_) => opened++,
                        child: _deep(
                          const Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(height: 60, child: Text('Mei Ling')),
                              SizedBox(height: 60, child: Text('11:00AM')),
                              SizedBox(height: 60, child: Text('Massage')),
                              SizedBox(height: 60, child: Text('Remark')),
                            ],
                          ),
                          22,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final runtime = FlutterScoutHelper.debugRuntime;
    final controls = runtime.debugSnapshot().interactables;
    final ids = [for (final node in controls) node.id];
    // The card alone carries its name; no slot is named after one of its
    // lines.
    final card = controls.singleWhere((node) => node.id == 'btn.mei_ling');
    expect(card.rect!.height, 240, reason: '$ids');
    expect(
      ids.where(
        (id) => RegExp('mei_ling_|11_00am|massage|remark').hasMatch(id),
      ),
      isEmpty,
      reason: '$ids',
    );
    expect(runtime.debugResolveTarget('btn.mei_ling')['status'], 'unique');

    final tap = await tester.runAsync(
      () => runtime.debugTapTarget('btn.mei_ling'),
    );
    await tester.pump();
    expect(tap?['ok'], isTrue, reason: '$tap');
    expect(opened, 1);

    // A slot under the card is still refused as covered.
    final slot = controls.firstWhere((node) => node.rect!.height == 60);
    expect(runtime.debugResolveTarget(slot.id)['status'], 'occluded');
  });

  testWidgets('a control still takes the name of text it lies over or '
      'under when no other control draws that text', (tester) async {
    FlutterScoutHelper.ensureRegistered();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              // A tappable layered over a label.
              const Positioned(left: 20, top: 20, child: Text('Layered')),
              Positioned(
                left: 0,
                top: 0,
                width: 160,
                height: 60,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                ),
              ),
              // A label painted over a tappable, in no control of its own.
              Positioned(
                left: 0,
                top: 100,
                width: 160,
                height: 60,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                ),
              ),
              const Positioned(left: 20, top: 120, child: Text('Painted over')),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final ids = [
      for (final node
          in FlutterScoutHelper.debugRuntime.debugSnapshot().interactables)
        node.id,
    ];
    expect(ids, containsAll(<String>['tap.layered', 'tap.painted_over']));
  });

  testWidgets('a same-named control appearing earlier on screen does not '
      'take the handle of the control that had it', (tester) async {
    FlutterScoutHelper.ensureRegistered();
    final cart = ValueNotifier<List<String>>([]);
    addTearDown(cart.dispose);
    Widget tile(String name) =>
        SizedBox(height: 48, child: _pressable(child: Text(name)));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<List<String>>(
            valueListenable: cart,
            // The cart list sits above the grid (separate subtrees, as in a
            // POS order screen), so its row comes first in screen order.
            builder: (context, items, _) => Column(
              children: [
                Column(children: [for (final item in items) tile(item)]),
                Column(children: [tile('Thai Yoga'), tile('Foot Massage')]),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final runtime = FlutterScoutHelper.debugRuntime;
    ScoutNode named(String id) =>
        runtime.debugSnapshot().interactables.singleWhere((n) => n.id == id);
    final gridTile = named('btn.thai_yoga');

    cart.value = ['Thai Yoga'];
    await tester.pump();
    final afterAdd = named('btn.thai_yoga');
    expect(afterAdd.instance, gridTile.instance);
    expect(afterAdd.rect, gridTile.rect!.shift(const Offset(0, 48)));
    final cartRow = named('btn.thai_yoga_2');
    expect(cartRow.instance, isNot(gridTile.instance));
    expect(cartRow.rect!.top, lessThan(afterAdd.rect!.top));

    // A fresh screen numbers by position again.
    cart.value = [];
    await tester.pump();
    expect(named('btn.thai_yoga').instance, gridTile.instance);
  });

  testWidgets('an app Semantics label names a control ahead of its text and '
      'glyph, and lends no name to the controls around it', (tester) async {
    FlutterScoutHelper.ensureRegistered();
    // A press-effect pressable: the label is on the Semantics above the
    // GestureDetector, the title is drawn only while picked.
    Widget option(String title, IconData glyph) => Listener(
      onPointerDown: (_) {},
      child: Semantics(
        button: true,
        label: title,
        child: GestureDetector(
          onTap: () {},
          child: SizedBox(
            width: 36,
            height: 32,
            child: Row(
              children: [
                Icon(glyph, size: 18),
                ClipRect(
                  child: Align(
                    widthFactor: 0,
                    child: Opacity(opacity: 0, child: Text(title)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              // A card that shows only a gender glyph.
              Semantics(
                label: 'Member Profile, Aisha Tan',
                child: InkWell(onTap: () {}, child: const Icon(Icons.male)),
              ),
              // A tappable cart line holding a capsule of options.
              InkWell(
                onTap: () {},
                child: Row(
                  children: [
                    const Expanded(child: Text('Thai Yoga')),
                    option('Credit', CupertinoIcons.money_dollar),
                    option('10 pts', CupertinoIcons.star_fill),
                  ],
                ),
              ),
              // A label that names content it holds whole.
              GestureDetector(
                onTap: () {},
                child: Semantics(
                  label: 'Open order history',
                  excludeSemantics: true,
                  child: const Row(
                    children: [Icon(Icons.history), Text('History')],
                  ),
                ),
              ),
              // A placeholder glyph above the tile's name.
              SizedBox(
                height: 120,
                child: GestureDetector(
                  onTap: () {},
                  child: const Column(
                    children: [
                      Expanded(child: Icon(CupertinoIcons.cube_box_fill)),
                      Text('Foot Massage'),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final controls = {
      for (final node
          in FlutterScoutHelper.debugRuntime.debugSnapshot().interactables)
        node.id: node,
    };
    expect(
      controls.keys,
      containsAll(<String>[
        'tap.member_profile_aisha_tan',
        'tap.thai_yoga',
        'tap.credit',
        'tap.10_pts',
        'tap.open_order_history',
        'tap.foot_massage',
      ]),
    );
    // The glyph and the drawn text stay addresses of their own control.
    expect(controls['tap.member_profile_aisha_tan']!.altIds, ['tap.male']);
    expect(controls['tap.credit']!.altIds, ['tap.money_dollar']);
    expect(controls['tap.open_order_history']!.altIds, ['tap.history']);
    // An option is not also named after the next option's label, and the
    // line is not named after an option inside it.
    expect(controls['tap.credit']!.altIds, isNot(contains('tap.10_pts')));
    expect(controls['tap.thai_yoga']!.altIds, isEmpty);
  });
}
