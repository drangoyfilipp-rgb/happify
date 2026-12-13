import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happify_row_motion.dart';
import 'package:hiddify/features/happ/happify_server_sort.dart';

HappSortItem _s(String tag, int index, int? ping) => (tag: tag, name: tag, index: index, ping: ping, country: null);

// build-114 «Сортировать по пингу» (like Happ)
void main() {
  group('the order by ping', () {
    test('answered fastest first, then untested, then no answer; ties keep the subscription order', () {
      final items = [
        _s('dead1', 0, -1),
        _s('slow', 1, 900),
        _s('new1', 2, null),
        _s('fast', 3, 40),
        _s('dead2', 4, -1),
        _s('mid', 5, 120),
        _s('new2', 6, null),
        _s('mid2', 7, 120),
      ];
      expect(happLivePingOrder(items, const {}), ['fast', 'mid', 'mid2', 'slow', 'new1', 'new2', 'dead1', 'dead2']);
    });

    test('pinned servers stay first, by the same rule among them', () {
      final items = [_s('a', 0, 300), _s('b', 1, -1), _s('c', 2, 50), _s('d', 3, 100)];
      expect(happLivePingOrder(items, {'b', 'a'}), ['a', 'b', 'c', 'd']);
    });

    test('nothing measured: the subscription order', () {
      final items = [_s('x', 0, null), _s('y', 1, null), _s('z', 2, null)];
      expect(happLivePingOrder(items, const {}), ['x', 'y', 'z']);
    });
  });

  group('when the rows move', () {
    final t = DateTime(2026, 12, 4, 17, 52);
    test('the first time, and when the rule changed', () {
      expect(happLiveSortDue(sameKey: false, testing: false, wasTesting: false, lastAt: t, now: t), isTrue);
      expect(happLiveSortDue(sameKey: true, testing: false, wasTesting: false, lastAt: null, now: t), isTrue);
    });

    test('while a ping test runs: together, at most every 300 ms', () {
      expect(happLiveSortDue(sameKey: true, testing: true, wasTesting: true, lastAt: t, now: t.add(const Duration(milliseconds: 120))), isFalse);
      expect(happLiveSortDue(sameKey: true, testing: true, wasTesting: true, lastAt: t, now: t.add(happLiveSortEvery)), isTrue);
      expect(happLiveSortEvery.inMilliseconds, inInclusiveRange(250, 350));
      expect(happRowMoveDuration.inMilliseconds, inInclusiveRange(250, 350));
    });

    test('once when the test ends; never otherwise (a tap, a probe, the failover)', () {
      expect(happLiveSortDue(sameKey: true, testing: false, wasTesting: true, lastAt: t, now: t), isTrue);
      expect(happLiveSortDue(sameKey: true, testing: false, wasTesting: false, lastAt: t, now: t.add(const Duration(minutes: 5))), isFalse);
    });
  });

  testWidgets('a reordered row slides to its place; the page does not move', (tester) async {
    final scroll = ScrollController();
    Widget list(List<String> order) => MaterialApp(
      home: Scaffold(
        body: CustomScrollView(
          controller: scroll,
          slivers: [
            const SliverToBoxAdapter(child: SizedBox(height: 300)),
            SliverToBoxAdapter(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final t in order)
                    HappMoveOnReorder(key: ValueKey(t), child: SizedBox(height: 50, child: Text(t))),
                ],
              ),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 600)),
          ],
        ),
      ),
    );
    final order = [for (var i = 0; i < 20; i++) 'row $i'];
    await tester.pumpWidget(list(order));
    scroll.jumpTo(500);
    await tester.pumpAndSettle();
    double y(String t) => tester.getTopLeft(find.text(t)).dy;
    final before = y('row 15');
    // the fastest server came in: row 15 goes to the top of its card
    await tester.pumpWidget(list(['row 15', ...order.where((t) => t != 'row 15')]));
    expect(y('row 15'), closeTo(before, 0.5), reason: 'painted where it was in the first frame');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final mid = y('row 15');
    expect(mid, lessThan(before));
    await tester.pumpAndSettle();
    expect(y('row 15'), lessThan(mid));
    expect(y('row 15'), closeTo(300 - 500, 0.5), reason: 'at its new place');
    expect(scroll.offset, 500, reason: 'the reorder never scrolls the page');
  });
  testWidgets('keyed sliver rows preserve position in the first frame and settle at the new offset', (tester) async {
    Widget view(List<String> tags) => MaterialApp(home: Scaffold(body: CustomScrollView(slivers: [
      SliverList.builder(
        itemCount: tags.length,
        addRepaintBoundaries: false,
        findChildIndexCallback: (key) => tags.indexOf((key as ValueKey<String>).value),
        itemBuilder: (_, i) => HappMoveOnReorder(
          key: ValueKey(tags[i]),
          child: RepaintBoundary(child: SizedBox(height: 50, child: Text(tags[i]))),
        ),
      ),
    ])));
    await tester.pumpWidget(view(['a', 'b', 'c']));
    final start = tester.getTopLeft(find.text('c')).dy;
    await tester.pumpWidget(view(['c', 'b', 'a']));
    expect(tester.getTopLeft(find.text('c')).dy, closeTo(start, .5));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('c')).dy, closeTo(start - 100, .5));
  });

}
