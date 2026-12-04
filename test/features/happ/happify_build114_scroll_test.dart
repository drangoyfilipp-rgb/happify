import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _profile = ProfileEntity.remote(
  id: 'lite',
  active: true,
  name: 'LiteVPN',
  url: 'https://example.invalid/sub',
  lastUpdate: DateTime(2026, 12, 4),
);

class _Active extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(_profile);
}

/// The core's list as the app gets it: every rebuild of the real notifier starts with null.
class _Overview extends ProxiesOverviewNotifier {
  _Overview(this.events);
  final Stream<OutboundGroup?> events;

  @override
  Stream<OutboundGroup?> build() => events;
}

OutboundGroup _group(String selected) => OutboundGroup(
  tag: 'select',
  selected: selected,
  items: [
    for (var i = 0; i < 30; i++) OutboundInfo(tag: 'Сервер $i', type: 'vless', isVisible: true, urlTestDelay: 100 + i),
  ],
);

// build-114 (screenshots 17:26): a tap on a server threw the page back to the top.
void main() {
  testWidgets('a pick (the core\'s list reloading under it) keeps the page where it was', (tester) async {
    SharedPreferences.setMockInitialValues({'happify_show_balancers': false});
    final events = StreamController<OutboundGroup?>.broadcast();
    addTearDown(events.close);
    final container = ProviderContainer(
      overrides: [
        serviceRunningProvider.overrideWithValue(true),
        activeProfileProvider.overrideWith(_Active.new),
        proxiesOverviewNotifierProvider.overrideWith(() => _Overview(events.stream)),
        // a subscription whose saved config gives no rows offline (as LiteVPN's did)
        happServersProvider.overrideWith((ref, id) async => const <HappServer>[]),
      ],
    );
    addTearDown(container.dispose);
    await tester.runAsync(() => container.read(sharedPreferencesProvider.future));
    final scroll = ScrollController();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              controller: scroll,
              slivers: [
                const SliverToBoxAdapter(child: SizedBox(height: 300)),
                SliverToBoxAdapter(child: HappServerList(profile: _profile)),
                const SliverToBoxAdapter(child: SizedBox(height: 60)),
              ],
            ),
          ),
        ),
      ),
    );
    // the active profile known, the list watched
    await tester.pumpAndSettle();
    events.add(_group('Сервер 0'));
    await tester.pumpAndSettle();
    expect(find.text('Сервер 25', skipOffstage: false), findsOneWidget);
    scroll.jumpTo(1000);
    await tester.pumpAndSettle();
    expect(scroll.offset, 1000);

    // the pick: the list reloads (null first), then comes back with the new server selected
    events.add(null);
    await tester.pumpAndSettle();
    expect(scroll.offset, 1000, reason: 'the rows stay while the list reloads');
    events.add(_group('Сервер 20'));
    await tester.pumpAndSettle();
    expect(scroll.offset, 1000, reason: 'the page is where it was, not at the top');
    expect(find.text('Сервер 20'), findsOneWidget);
  });
}
