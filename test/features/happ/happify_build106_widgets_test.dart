import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happify_swipe_row.dart';

// Widget tests apart from the network ones: the widget binding answers every HttpClient with 400.
void main() {
    testWidgets('a row slid open closes when its action goes away (it became the active server)', (tester) async {
      Widget row({required bool hideable}) => MaterialApp(
        home: Scaffold(
          body: HappSwipeRow(
            id: 'p|a',
            onHide: hideable ? () {} : null,
            child: const SizedBox(height: 56, width: 400, child: Text('server a')),
          ),
        ),
      );
      double offset() => tester.widget<Transform>(find.ancestor(of: find.text('server a'), matching: find.byType(Transform)).first).transform.getTranslation().x;
      await tester.pumpWidget(row(hideable: true));
      await tester.drag(find.text('server a'), const Offset(-200, 0));
      await tester.pumpAndSettle();
      expect(offset(), lessThan(0), reason: 'open');
      expect(HappSwipeRow.open.value, 'p|a');
      await tester.pumpWidget(row(hideable: false));
      await tester.pumpAndSettle();
      expect(offset(), 0, reason: 'closed: nothing left to tap there');
      expect(HappSwipeRow.open.value, isNull);
    });
}
