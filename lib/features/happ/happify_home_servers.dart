import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_swipe_row.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/keep_top/keep_top.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/proxy/widget/proxy_tile.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// The servers the profile's saved config has, read without the core, so they list before connecting.
final happifyOfflineServersProvider = FutureProvider.family<List<({String tag, String type})>, String>((
  ref,
  profileId,
) async {
  final proxies = await readProfileProxies(ref.watch(profilePathResolverProvider).file(profileId));
  return [for (final p in proxies) (tag: p.tag, type: p.type)];
});

/// A server the user tapped before connecting: '<profile id>\n<server tag>', used once.
const happifyPickNextKey = 'happify_pick_next';

/// Happ-like: the active profile's servers right on the home screen, before and after connecting.
/// Connected, they come from the core with their pings, and a tap switches at once. Disconnected,
/// they come from the saved config, and a tap picks the server and connects to it.
class HappifyHomeServers extends HookConsumerWidget {
  const HappifyHomeServers({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final picked = useState<String?>(null);
    final profileId = ref.watch(activeProfileProvider.select((p) => p.valueOrNull?.id));
    if (profileId == null) return const SizedBox.shrink();
    final running = ref.watch(serviceRunningProvider);
    final live = running ? ref.watch(proxiesOverviewNotifierProvider).valueOrNull : null;

    final prefs = ref.watch(sharedPreferencesProvider).valueOrNull;
    ref.watch(happHiddenRevision);
    final hidden = happHiddenServers(prefs, profileId);
    final profile = ref.watch(activeProfileProvider).valueOrNull;

    // the app's container: the snackbar's «Отменить» and an await may outlive this widget, and a
    // widget's ref used after it is gone throws
    final app = ProviderScope.containerOf(context, listen: false);

    /// «Скрыть» by a swipe, with «Отменить» for 4 s (as on the subscription card).
    Future<void> hide(String tag) async {
      await happSetHiddenServers(prefs, profileId, {...happHiddenServers(prefs, profileId), tag});
      app.read(happHiddenRevision.notifier).state++;
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 4),
            content: Text(hr(context, 'Сервер скрыт', 'Server hidden')),
            action: SnackBarAction(
              label: hr(context, 'Отменить', 'Undo'),
              onPressed: () async {
                await happSetHiddenServers(prefs, profileId, happHiddenServers(prefs, profileId)..remove(tag));
                app.read(happHiddenRevision.notifier).state++;
              },
            ),
          ),
        );
    }

    Future<void> test(String tag) async {
      if (profile != null) await happGeminiTest(context, profile, only: tag);
    }

    if (live != null && live.items.isNotEmpty) {
      // groups only when listed at all: lowest and balance, with "Show lowest and balance" on
      final items = live.items
          .where((e) => e.isVisible && (!e.isGroup || e.tag == 'lowest' || e.tag == 'balance'))
          .where((e) => e.isGroup || !hidden.contains(e.tag) || e.tag == live.selected)
          .toList();
      return Column(
        children: [
          for (final proxy in items)
            HappSwipeRow(
              key: ValueKey(proxy.tag),
              id: '$profileId|${proxy.tag}',
              onHide: proxy.isGroup || proxy.tag == live.selected ? null : () => hide(proxy.tag),
              onTest: proxy.isGroup ? null : () => test(proxy.tag),
              child: ProxyTile(
                proxy,
                selected: live.selected == proxy.tag,
                onTap: () => ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(live.tag, proxy.tag),
              ),
            ),
        ],
      );
    }

    final offline = ref.watch(happifyOfflineServersProvider(profileId)).valueOrNull ?? const [];
    if (offline.isEmpty) return const SizedBox.shrink();
    final key = happLastServerKey(profileId);
    // while running (the core's list still loading) nothing from the prefs shows as active
    final saved = picked.value ?? happHighlightedServer(running: running, coreSelected: null, saved: prefs?.getString(key));
    final pins = pinnedSet(ref.watch(HappifyPrefs.pinnedServers));
    final sorted = [
      for (final s in offline)
        if (!hidden.contains(s.tag) || s.tag == saved) s,
    ]..sort((a, b) => (pins.contains(a.tag) ? 0 : 1).compareTo(pins.contains(b.tag) ? 0 : 1));
    final theme = Theme.of(context);
    return Column(
      children: [
        for (final s in sorted)
          HappSwipeRow(
            key: ValueKey(s.tag),
            id: '$profileId|${s.tag}',
            onHide: s.tag == saved ? null : () => hide(s.tag),
            onTest: () => test(s.tag),
            child: ListTile(
            selected: s.tag == saved,
            selectedTileColor: theme.colorScheme.primaryContainer,
            title: Text((pins.contains(s.tag) ? '📌 ' : '') + s.tag, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(s.type.toUpperCase()),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: running
                ? null
                : () async {
                    // picked as soon as the core is up, even with "Last server" off
                    picked.value = s.tag;
                    await prefs?.setString(key, s.tag);
                    await prefs?.setString(happifyPickNextKey, '$profileId\n${s.tag}');
                    await app.read(Preferences.startedByUser.notifier).update(true);
                    await app.read(connectionNotifierProvider.notifier).mayConnect();
                  },
          ),
          ),
      ],
    );
  }
}
