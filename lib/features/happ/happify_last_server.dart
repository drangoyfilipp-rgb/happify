import 'dart:async';

import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happify_home_servers.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/reliability/happ_check_log.dart';
import 'package:hiddify/features/happ/reliability/happ_user_pick.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How many times this app process has seen the connection start (go to Connecting). 0 while it
/// has only seen a tunnel that was already up when the app opened: the app was closed and reopened
/// while the VPN kept running, or the system started it (always-on, untrusted Wi-Fi).
class HappConnectStarts extends Notifier<int> {
  @override
  int build() {
    ref.listen(connectionNotifierProvider, (previous, next) {
      final was = previous?.valueOrNull;
      final now = next.valueOrNull;
      if (now is Connecting && was is! Connecting) state++;
    });
    return 0;
  }
}

final happConnectStartsProvider = NotifierProvider<HappConnectStarts, int>(HappConnectStarts.new);

/// When the last server may be picked again: once per connection this app saw start, per profile.
/// Never on a tunnel that was already running when the app opened (its selection is the truth),
/// and never again for the same start: the core restart signal also fires when the app merely
/// comes back to the foreground on a new gRPC channel, and a restore then put a stale server over
/// the one the user had picked meanwhile.
class HappRestoreGate {
  String? _handled;
  String? _attached;

  /// [starts]: [happConnectStartsProvider]; [profileId]: the active profile. True at most once for
  /// each start and profile.
  bool take(int starts, String profileId) {
    final key = '$starts\n$profileId';
    if (key == _handled) return false;
    _handled = key;
    if (starts == 0) {
      // attached to a running core: only another profile (a switch made here) is restored
      _attached ??= profileId;
      if (_attached == profileId) return false;
    }
    return true;
  }
}

final happRestoreGateProvider = Provider<HappRestoreGate>((ref) => HappRestoreGate());

/// The server to select in [tags] (the core's list, [selected] in use): the one tapped before
/// connecting ([pickNext]), else the [saved] last server; null when it is already selected or no
/// longer in this subscription (a tag of another profile is never applied).
String? happRestoreTarget({required Iterable<String> tags, required String selected, String? saved, String? pickNext}) {
  final want = pickNext ?? saved;
  if (want == null || want.isEmpty || want == selected) return null;
  return tags.contains(want) ? want : null;
}

/// The server a list highlights: the core's selection while the tunnel runs with this profile,
/// the saved last server only while disconnected. Never the pinned one by itself: pins only order.
String? happHighlightedServer({required bool running, required String? coreSelected, required String? saved}) =>
    running ? coreSelected : saved;

/// Remembers the server picked in each profile and picks it again on the next connection.
///
/// The core keeps the choice too, but loses it when a subscription update renames or reorders its
/// servers, or when another profile was used in between; this keeps one per profile, by name.
///
/// Only the user's own picks write it (a [HappUserPick], saved by HappifyLifecycle with
/// [happSaveUserPick], and the home rows while disconnected): a
/// server «Автопереключение при сбое» moved to never replaces the user's choice. Build-37 saved
/// whatever was selected and switched on a single failed ping, which is how a chosen Prague became
/// Helsinki ten minutes later.
///
/// Restored only on a connection this app started ([HappRestoreGate]): reopening the app while the
/// VPN runs never re-selects anything.
final happifyLastServerProvider = Provider<void>((ref) {
  // watched first: it must count from the app's start, before any connection
  final starts = ref.watch(happConnectStartsProvider);
  final remember = ref.watch(HappifyPrefs.rememberLastServer);
  if (!ref.watch(serviceRunningProvider)) return;
  // a new channel: the list is watched again there (the gate keeps the restore to one per start)
  ref.watch(coreRestartSignalProvider);
  final profileId = ref.watch(activeProfileProvider.select((p) => p.valueOrNull?.id));
  if (profileId == null) return;

  final prefs = ref.read(sharedPreferencesProvider).requireValue;
  // a server tapped on the home screen before connecting is picked once, whatever the settings
  final pickRaw = prefs.getString(happifyPickNextKey);
  final pickNext = pickRaw != null && pickRaw.startsWith('$profileId\n')
      ? pickRaw.substring(profileId.length + 1)
      : null;
  if (starts == 0 && pickNext != null) {
    // left from a connection that never came: the running tunnel's own server stays
    unawaited(prefs.remove(happifyPickNextKey));
  }
  if (!remember && pickNext == null) return;
  final key = happLastServerKey(profileId);
  final repo = ref.read(proxyRepositoryProvider);
  final gate = ref.read(happRestoreGateProvider);
  var restored = false;
  // build-114: right after a switch of subscription the first lists can still be the old
  // subscription's (the core restarting): they are waited out, at most this long
  final waitUntil = DateTime.now().add(happRestoreWaitMax);

  final sub = repo.watchProxies().listen((event) {
    event.fold((_) {}, (group) {
      if (restored || group == null || group.items.isEmpty) return;
      final tags = group.items.map((e) => e.tag).toList();
      final want = pickNext ?? (remember ? prefs.getString(key) : null);
      if (happRestoreWait(tags: tags, want: want, now: DateTime.now(), until: waitUntil)) return;
      restored = true;
      if (!gate.take(starts, profileId)) return;
      if (pickNext != null) unawaited(prefs.remove(happifyPickNextKey));
      final target = happRestoreTarget(
        tags: tags,
        selected: group.selected,
        saved: remember ? prefs.getString(key) : null,
        pickNext: pickNext,
      );
      if (target != null) {
        HappCheckLog.add('restore', 'the server picked last in this subscription selected again: [$target] (the core had [${group.selected}])');
        unawaited(repo.selectProxy(group.tag, target).run());
      }
    });
  });
  ref.onDispose(sub.cancel);
});

/// Build-114: how long the restore waits for a list that holds the server to restore.
const happRestoreWaitMax = Duration(seconds: 30);

/// Build-114: whether a list without [want] is waited out: it is likely the subscription used
/// before (the core still restarting) — the restore used to take it as the list, find nothing to
/// select and stay done, leaving the new subscription on its default (lowest / balance).
bool happRestoreWait({required List<String> tags, required String? want, required DateTime now, required DateTime until}) =>
    want != null && want.isNotEmpty && !tags.contains(want) && now.isBefore(until);

/// The pref that keeps the server last picked in [profileId].
String happLastServerKey(String profileId) => 'happify_last_server_$profileId';

/// Saves [pick] as the last server of [profileId]; nothing without a profile.
Future<void> happSaveUserPick(SharedPreferences? prefs, String? profileId, HappUserPick pick) async {
  if (prefs == null || profileId == null) return;
  await prefs.setString(happLastServerKey(profileId), pick.outboundTag);
}
