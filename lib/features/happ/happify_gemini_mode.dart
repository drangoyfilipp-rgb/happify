import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hiddify/core/localization/locale_preferences.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/core/router/go_router/go_router_notifier.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happ_switch_guard.dart';
import 'package:hiddify/features/happ/happ_server_health.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_phone.dart';
import 'package:hiddify/features/happ/happify_home_servers.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/reliability/happ_check_log.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_machine.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_runtime.dart';
import 'package:hiddify/features/happ/reliability/happ_notifications.dart';
import 'package:hiddify/features/happ/reliability/happ_notify_rules.dart';
import 'package:hiddify/features/happ/reliability/happ_platform.dart';
import 'package:hiddify/features/happ/reliability/happ_user_pick.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/profile/overview/profiles_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// Режим «Gemini» (quick settings: «Обычный | Gemini»).
//
// - Обычный: nothing here runs; no Gemini request leaves the phone unless the user taps ✦.
// - Gemini: while connected, a watchdog checks Gemini on the server in use (the page and the API
//   through the local port: 2 requests) every [HappGeminiWatch.interval], when the network comes
//   back and when the screen comes on after a while. Blocked twice in a row (positive evidence
//   only: a timeout counts for nothing) → it moves to the fastest server Gemini works through, each
//   candidate re-checked through the port right before it is kept. Build-111: entering the mode
//   checks the whole subscription at once and connects to the best server ([happGeminiModeAutoRun]);
//   turning it off calls that check off at once. The failover in this mode
//   never moves to a server with a fresh «blocked», prefers the Gemini-OK ones and falls back to
//   the rest (with a notification) only when none of those is alive.
// - A server the user picked by hand in the last [HappGeminiWatch.userHold] is left alone; a pick
//   while a replacement is searched for drops the search (last tap wins).

/// How long a verdict counts for picking servers: «works» a bit longer than the list shows it,
/// «blocked» much longer (a country does not change its mind within hours).
abstract final class HappGeminiModeConfig {
  // build-113: short — Google re-places datacenter addresses and a server may change its exit, so
  // both verdicts are asked again soon (and on every connect, by the watchdog)
  static const okFor = Duration(minutes: 20);
  static const blockedFor = Duration(minutes: 30);

  /// Candidates re-checked through the port before giving up.
  static const maxTrials = 4;
}

/// [cache]'s result for [tag] of [profileId] when it is younger than [maxAge].
HappGeminiResult? happGeminiWithin(
  Map<String, HappGeminiResult> cache,
  String profileId,
  String tag,
  DateTime now,
  Duration maxAge,
) {
  final key = happGeminiKey(profileId, tag);
  final r = cache[key];
  // build-117: a hand mark «Gemini не работает здесь» is a block while it lasts
  if (happGeminiManuallyBlocked(key, now)) return (verdict: HappGeminiVerdict.blocked, ping: r?.ping ?? 0, at: now);
  if (r == null || now.difference(r.at) > maxAge) return null;
  return r;
}

/// The servers of a subscription by what is known of Gemini through them: [gemini] works (fully
/// checked or reachable, recently), [blocked] Google said no (within hours); the rest unknown.
typedef HappGeminiPools = ({Set<String> gemini, Set<String> blocked});

HappGeminiPools happGeminiPools(
  Map<String, HappGeminiResult> cache,
  String profileId,
  Iterable<String> tags,
  DateTime now,
) {
  final gemini = <String>{};
  final blocked = <String>{};
  for (final t in tags) {
    final r = happGeminiWithin(cache, profileId, t, now, HappGeminiModeConfig.blockedFor);
    if (r == null) continue;
    if (r.verdict == HappGeminiVerdict.blocked) {
      blocked.add(t);
    } else if (r.verdict == HappGeminiVerdict.ok && now.difference(r.at) <= HappGeminiModeConfig.okFor) {
      // build-113: only the exact check's «ok» (Google's own answer); «reachable» is unknown here
      gemini.add(t);
    }
  }
  return (gemini: gemini, blocked: blocked);
}

/// Where the watchdog looks, best first: fully checked ones by ping, then reachable ones by ping.
List<String> happGeminiCandidates(
  Map<String, HappGeminiResult> cache,
  String profileId,
  Iterable<String> tags,
  DateTime now, {
  Set<String> exclude = const {},
}) {
  final out = <({String tag, int rank, int ping, int index})>[];
  var i = 0;
  for (final t in tags) {
    final index = i++;
    if (exclude.contains(t)) continue;
    final r = happGeminiWithin(cache, profileId, t, now, HappGeminiModeConfig.okFor);
    if (r == null || !happGeminiUsable(r.verdict)) continue;
    out.add((tag: t, rank: happGeminiRank(r.verdict), ping: r.ping > 0 ? r.ping : 1 << 30, index: index));
  }
  out.sort((a, b) {
    final r = a.rank.compareTo(b.rank);
    if (r != 0) return r;
    final p = a.ping.compareTo(b.ping);
    return p != 0 ? p : a.index.compareTo(b.index);
  });
  return [for (final c in out) c.tag];
}

/// The failover's candidates in the Gemini mode: [primary] among the servers Gemini works through,
/// [fallback] among the unknown ones; a server with a fresh «blocked» is in neither. In the usual
/// mode everything is [primary].
({List<({String tag, bool protocolFallback})> primary, List<({String tag, bool protocolFallback})> fallback})
happGeminiFailoverOrder({
  required bool geminiMode,
  required String current,
  required List<HappFailoverServer> servers,
  required Map<String, int?> delays,
  required HappGeminiPools pools,
  int limit = 4,
}) {
  if (!geminiMode) {
    return (primary: happRankReplacements(current: current, servers: servers, delays: delays, limit: limit), fallback: const []);
  }
  final all = {for (final s in servers) s.tag};
  final primary = happRankReplacements(
    current: current,
    servers: servers,
    delays: delays,
    exclude: all.difference(pools.gemini),
    limit: limit,
  );
  final fallback = happRankReplacements(
    current: current,
    servers: servers,
    delays: delays,
    exclude: {...pools.gemini, ...pools.blocked},
    limit: limit,
  );
  return (primary: primary, fallback: fallback);
}

/// Whether the failover's [chosen] is the fallback of the Gemini mode worth a notice: Gemini
/// servers were known, and none of them ([primary]) was alive.
bool happGeminiFellBack({
  required bool geminiMode,
  required HappGeminiPools pools,
  required String chosen,
  required Set<String> primary,
}) => geminiMode && pools.gemini.isNotEmpty && !primary.contains(chosen);

/// Whether the failover may go back to the user's server [preferred] in the Gemini mode: not while
/// Google says Gemini is blocked there.
bool happGeminiMayReturn({required bool geminiMode, required String preferred, required HappGeminiPools pools}) =>
    !geminiMode || !pools.blocked.contains(preferred);

enum HappGeminiWatchAction {
  /// Nothing to do; the next check at the usual interval.
  none,

  /// Blocked once: checked again soon before anything moves.
  recheck,

  /// A pick by hand (or the failover's own move) is too fresh: left alone for now.
  hold,

  /// Confirmed blocked: move to the best Gemini server.
  replace,
}

/// The watchdog's decisions (no I/O, so they are tested on their own).
class HappGeminiWatch {
  HappGeminiWatch({
    this.interval = const Duration(minutes: 7),
    this.recheckIn = const Duration(seconds: 40),
    this.userHold = const Duration(minutes: 3),
    this.confirmations = 2,
  });

  final Duration interval;
  final Duration recheckIn;
  final Duration userHold;
  final int confirmations;

  /// «Blocked» answers in a row for the server in use.
  int blockedStreak = 0;

  /// When the user last picked a server by hand.
  DateTime? userPickAt;

  /// When the last check ran.
  DateTime? lastCheck;

  void onUserPick(DateTime now) {
    userPickAt = now;
    blockedStreak = 0;
  }

  /// A different server is in use (the failover moved, a replacement was kept): its record starts over.
  void onServerChanged() => blockedStreak = 0;

  /// The verdict of a check of the server in use. [entering]: the first check after the mode was
  /// turned on (one «blocked» is enough, nothing is held). [failoverBusy]: the failover is checking
  /// or switching right now.
  HappGeminiWatchAction onVerdict(
    HappGeminiVerdict verdict,
    DateTime now, {
    bool entering = false,
    bool failoverBusy = false,
  }) {
    lastCheck = now;
    switch (verdict) {
      case HappGeminiVerdict.ok || HappGeminiVerdict.reachable:
        blockedStreak = 0;
        return HappGeminiWatchAction.none;
      case HappGeminiVerdict.noAnswer || HappGeminiVerdict.unknown:
        // a timeout (or a page without Google's answer) says nothing about the region: neither
        // confirms nor clears
        return HappGeminiWatchAction.none;
      case HappGeminiVerdict.blocked:
        blockedStreak++;
        if (!entering && blockedStreak < confirmations) return HappGeminiWatchAction.recheck;
        if (failoverBusy) return HappGeminiWatchAction.hold;
        final pick = userPickAt;
        if (!entering && pick != null && now.difference(pick) < userHold) return HappGeminiWatchAction.hold;
        return HappGeminiWatchAction.replace;
    }
  }

  /// When to check next after [action].
  Duration nextIn(HappGeminiWatchAction action, DateTime now) => switch (action) {
    HappGeminiWatchAction.recheck => recheckIn,
    HappGeminiWatchAction.hold => _holdLeft(now),
    _ => interval,
  };

  Duration _holdLeft(DateTime now) {
    final pick = userPickAt;
    if (pick == null) return recheckIn;
    final left = userHold - now.difference(pick);
    return left > recheckIn ? left : recheckIn;
  }

  /// Whether a check is due now on a trigger (network back, screen on): not when one ran recently.
  bool dueOnTrigger(DateTime now, {Duration minGap = const Duration(minutes: 2)}) {
    final last = lastCheck;
    return last == null || now.difference(last) >= minGap;
  }
}

/// Whether the failover is in the middle of something the watchdog must not cross.
bool happFailoverBusy(HappLivenessState s) =>
    s.level == HappLiveness.switching || s.level == HappLiveness.bad || s.level == HappLiveness.noInternet;

/// Runs the Gemini watchdog while connected in the Gemini mode (kept alive by HappifyLifecycle).
final happGeminiWatchdogProvider = Provider<void>((ref) {
  final mode = ref.watch(HappifyPrefs.geminiMode);
  final connected = ref.watch(
    connectionNotifierProvider.select((s) => s.valueOrNull is Connected || s.valueOrNull is HotReloading),
  );
  ref.watch(coreRestartSignalProvider);
  final profileId = ref.watch(activeProfileProvider.select((p) => p.valueOrNull?.id));
  if (!mode || !connected || profileId == null) return;
  final dog = HappGeminiWatchdog(ref, profileId: profileId);
  Future.microtask(dog.start);
  ref.onDispose(dog.dispose);
});

/// Entering the mode while connected is the user's own request: checked at once (see [HappGeminiWatch]).
final happGeminiModeEnteredAt = StateProvider<DateTime?>((ref) => null);

class HappGeminiWatchdog with InfraLogger {
  HappGeminiWatchdog(this.ref, {required this.profileId});

  final Ref ref;
  final String profileId;
  final watch = HappGeminiWatch();
  Timer? _timer;
  Timer? _network;
  bool _disposed = false;
  bool _busy = false;
  int _epoch = 0;
  bool? _mobile;
  String? _lastServer;

  /// The tag this watchdog is about to pick through changeProxy: its own pick, not the user's.
  String? _ownPick;
  final _subs = <StreamSubscription<Object?>>[];
  final _listeners = <ProviderSubscription<Object?>>[];

  void start() {
    if (_disposed) return;
    _listeners.add(
      ref.listen<HappUserPick?>(happUserPickProvider, (_, pick) {
        if (pick == null || _disposed) return;
        if (pick.outboundTag == _ownPick) {
          _ownPick = null;
          return;
        }
        _epoch++;
        watch.onUserPick(DateTime.now());
      }),
    );
    // the network back after a gap (the failover saw no internet / a dead server): check soon
    _listeners.add(
      ref.listen<HappLivenessState>(happLivenessProvider, (prev, next) {
        if (prev != null && happFailoverBusy(prev) && !happFailoverBusy(next)) _trigger();
      }),
    );
    _listeners.add(
      ref.listen<String?>(proxiesOverviewNotifierProvider.select((g) => g.valueOrNull?.selected), (_, sel) {
        if (sel != null && sel != _lastServer) {
          final first = _lastServer == null;
          _lastServer = sel;
          watch.onServerChanged();
          // a server someone else moved to (the failover, a tap) is checked soon, not in 7 minutes
          if (!first) _trigger(stale: const Duration(seconds: 20));
        }
      }),
    );
    _subs.add(HappPlatform.screen.listen((on) {
      if (on) _trigger(stale: watch.interval);
    }));
    // Wi-Fi ⇄ mobile data: a cheap local question once a minute, no traffic
    _network = Timer.periodic(const Duration(minutes: 1), (_) async {
      final mobile = await HappPlatform.onMobileData();
      if (_disposed) return;
      if (_mobile != null && mobile != _mobile) _trigger();
      _mobile = mobile;
    });
    final entered = ref.read(happGeminiModeEnteredAt);
    final entering = entered != null && DateTime.now().difference(entered) < const Duration(minutes: 1);
    if (entering) ref.read(happGeminiModeEnteredAt.notifier).state = null;
    _schedule(entering ? const Duration(seconds: 1) : const Duration(seconds: 20), entering: entering);
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _network?.cancel();
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    for (final l in _listeners) {
      l.close();
    }
  }

  void _trigger({Duration stale = const Duration(minutes: 2)}) {
    if (_disposed || _busy || !watch.dueOnTrigger(DateTime.now(), minGap: stale)) return;
    _schedule(const Duration(seconds: 5));
  }

  void _schedule(Duration after, {bool entering = false}) {
    if (_disposed) return;
    _timer?.cancel();
    _timer = Timer(after, () => unawaited(_check(entering: entering)));
  }

  bool get _stillHere =>
      !_disposed &&
      ref.read(serviceRunningProvider) &&
      ref.read(activeProfileProvider).valueOrNull?.id == profileId &&
      ref.read(HappifyPrefs.geminiMode);

  Future<void> _check({bool entering = false}) async {
    if (!_stillHere) return;
    if (_busy || HappSwitchActivity.busy) {
      _schedule(const Duration(seconds: 30), entering: entering);
      return;
    }
    final group = ref.read(proxiesOverviewNotifierProvider).valueOrNull;
    final options = ref.read(ConfigOptions.singboxConfigOptions);
    if (group == null || group.selected.isEmpty || !options.enableMixedPort) {
      _schedule(watch.interval);
      return;
    }
    // build-114: screen off — nobody opens Gemini now; no page fetch (~150 KB) every 7 minutes in a
    // pocket. The screen coming on checks at once when the last check is older than the interval.
    if (!entering && !await HappPlatform.isScreenOn()) {
      _schedule(watch.interval);
      return;
    }
    if (!_stillHere) return;
    // just checked (the mode's own check on entering, a swipe): nothing new to learn yet
    final fresh = happGeminiWithin(ref.read(happGeminiCache), profileId, group.selected, DateTime.now(), const Duration(minutes: 3));
    if (!entering && fresh != null && fresh.verdict == HappGeminiVerdict.ok) {
      _schedule(watch.interval);
      return;
    }
    if (!happGeminiLock(profileId)) {
      _schedule(const Duration(seconds: 30), entering: entering);
      return;
    }
    _busy = true;
    var locked = true;
    var next = watch.interval;
    try {
      final current = group.selected;
      final epoch = _epoch;
      final x = await happGeminiExactCheck(
        port: options.mixedPort,
        secret: happGeminiProxySecret(ref.container),
        testUrl: options.connectionTestUrl,
        cancelled: () => !_stillHere,
      );
      final r = x.result;
      if (!_stillHere || epoch != _epoch) return;
      // the server moved while it was checked: this answer is not about the one in use
      if (ref.read(proxiesOverviewNotifierProvider).valueOrNull?.selected != current) {
        next = const Duration(seconds: 10);
        return;
      }
      happGeminiStore(ref.container, profileId, current, r, country: x.country);
      final action = watch.onVerdict(
        r.verdict,
        DateTime.now(),
        entering: entering,
        failoverBusy: happFailoverBusy(ref.read(happLivenessProvider)),
      );
      loggy.debug('gemini watchdog: [$current] ${r.verdict.name} → ${action.name}');
      HappCheckLog.add('gemini', 'watchdog [$current] exact: ${r.verdict.name}, Google: ${x.country ?? '?'}, ${x.why}, ${r.ping}ms → ${action.name}');
      // build-112: nothing at all through the server in use — the failover looks at once (it decides
      // whether the server is dead; a Gemini timeout alone never switches)
      if (r.verdict == HappGeminiVerdict.noAnswer && r.ping <= 0) happFailoverNudge('gemini check got no answer through [$current]');
      next = watch.nextIn(action, DateTime.now());
      if (action == HappGeminiWatchAction.replace) {
        // the search takes the subscription itself
        happGeminiUnlock(ref.container, profileId);
        locked = false;
        await happGeminiSwitchToBest(ref.container, profileId, from: current, epoch: () => _epoch == epoch, onPick: (t) => _ownPick = t);
        watch.onServerChanged();
        next = watch.interval;
      }
    } catch (e, st) {
      loggy.warning('gemini watchdog: check failed', e, st);
    } finally {
      if (locked) happGeminiUnlock(ref.container, profileId);
      _busy = false;
      _schedule(next);
    }
  }
}

/// The proxy password of the local port (empty when it has none).
String happGeminiProxySecret(ProviderContainer ref) =>
    ref.read(ConfigOptions.localProxyAuth) ? ref.read(ConfigOptions.lanSharingPassword) : '';

/// Connected to [profileId]: moves to the fastest server Gemini works through. Candidates come from
/// the results of the last [HappGeminiModeConfig.okFor]; when there are none, the subscription is
/// checked first (the API probes, ~10 s). Each candidate is selected in the core and checked through
/// the local port before it is kept; the kept one is picked as the user's server (changeProxy), so
/// «Последний сервер» and the failover keep it. Returns the server moved to, or null (the old one
/// back in place). [epoch] false: the user picked something meanwhile — stop where it is.
Future<String?> happGeminiSwitchToBest(
  ProviderContainer ref,
  String profileId, {
  required String? from,
  bool Function()? epoch,
  void Function(String tag)? onPick,
  bool notify = true,
}) async {
  if (!happGeminiLock(profileId)) return null;
  try {
    return await _switchToBest(ref, profileId, from: from, epoch: epoch, onPick: onPick, notify: notify);
  } finally {
    happGeminiUnlock(ref, profileId);
  }
}

Future<String?> _switchToBest(
  ProviderContainer ref,
  String profileId, {
  required String? from,
  bool Function()? epoch,
  void Function(String tag)? onPick,
  bool notify = true,
  List<String>? order,
  Future<void>? cancel,
  bool fromDead = false,
}) async {
  bool connected() => ref.read(serviceRunningProvider) && ref.read(activeProfileProvider).valueOrNull?.id == profileId;
  // build-114: a server the user picks by hand meanwhile ends the search where it is — theirs stays
  final pickAtStart = ref.read(happUserPickProvider);
  bool userPicked() => !identical(ref.read(happUserPickProvider), pickAtStart);
  bool live() => connected() && (epoch?.call() ?? true) && !userPicked();
  final group = ref.read(proxiesOverviewNotifierProvider).valueOrNull;
  if (group == null) return null;
  final options = ref.read(ConfigOptions.singboxConfigOptions);
  if (!options.enableMixedPort) return null;
  final tags = [
    for (final p in group.items)
      if (!p.isGroup && p.isVisible) p.tag,
  ];
  var candidates =
      order ?? happGeminiCandidates(ref.read(happGeminiCache), profileId, tags, DateTime.now(), exclude: {if (from != null) from});
  if (candidates.isEmpty && order == null) {
    await happGeminiConnected(ref, profileId, skip: {if (from != null) from}, lock: false);
    if (!live()) return null;
    candidates = happGeminiCandidates(ref.read(happGeminiCache), profileId, tags, DateTime.now(), exclude: {if (from != null) from});
  }
  final repo = ref.read(proxyRepositoryProvider);
  String? kept;
  String? tried;
  // build-112: the server in use is dead — the first candidate that answers at all is better than it
  String? aliveFallback;
  HappCheckLog.add('gemini', 'switch to best from [$from]${fromDead ? ' (dead)' : ''}: ${candidates.take(HappGeminiModeConfig.maxTrials).join(' | ')}');
  // called off after a candidate was selected to be checked (build-111: the mode turned off): the
  // server that was in use comes back, nothing is kept
  Future<String?> calledOff() async {
    // build-114: called off by the user's own pick ([epoch] false) — their server stays; the one in
    // use before is put back only when the mode itself was turned off and the core still has the
    // candidate under check (it used to select [from] back over the user's fresh pick)
    final byUser = !(epoch?.call() ?? true) || userPicked();
    final stillTrial = ref.read(proxiesOverviewNotifierProvider).valueOrNull?.selected == tried;
    if (!byUser && stillTrial && tried != null && from != null && connected()) {
      await happWithDeadline<bool>(
        () async => (await repo.selectProxy(group.tag, from).run()).isRight(),
        deadline: happSelectDeadline,
        fallback: false,
      );
    }
    return null;
  }

  for (final tag in candidates.take(HappGeminiModeConfig.maxTrials)) {
    if (!live()) return calledOff();
    final ok = await HappSwitchActivity.track(
      () => happWithDeadline<bool>(
        () async => (await repo.selectProxy(group.tag, tag).run()).isRight(),
        deadline: happSelectDeadline,
        fallback: false,
      ),
    );
    if (!ok) {
      HappCheckLog.add('gemini', 'select [$tag] refused by the core');
      continue;
    }
    tried = tag;
    // the core reports the new server within a moment
    for (var i = 0; i < 20 && ref.read(proxiesOverviewNotifierProvider).valueOrNull?.selected != tag; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    if (!live()) return calledOff();
    final x = await happGeminiExactCheck(
      port: options.mixedPort,
      secret: happGeminiProxySecret(ref),
      testUrl: options.connectionTestUrl,
      cancelled: () => !live(),
      cancel: cancel,
    );
    final r = x.result;
    if (!live()) return calledOff();
    happGeminiStore(ref, profileId, tag, r, country: x.country);
    HappCheckLog.add('gemini', 'candidate [$tag] exact: ${r.verdict.name}, Google: ${x.country ?? '?'}, ${x.why}, ${r.ping}ms');
    if (r.verdict == HappGeminiVerdict.ok) {
      kept = tag;
      break;
    }
    if (fromDead && aliveFallback == null && r.ping > 0 && r.verdict != HappGeminiVerdict.blocked) aliveFallback = tag;
  }
  if (kept == null && aliveFallback != null) {
    // no Gemini confirmed, but the old server is dead: a working connection first
    kept = aliveFallback;
    if (live()) {
      await happWithDeadline<bool>(
        () async => (await repo.selectProxy(group.tag, aliveFallback!).run()).isRight(),
        deadline: happSelectDeadline,
        fallback: false,
      );
    }
  }
  // the user picked a server (or the mode went off) while the last candidate was checked: theirs stays
  if (!live()) return calledOff();
  HappCheckLog.add('gemini', 'switch to best → ${kept ?? 'nothing kept'}');
  final isRu = ref.read(localePreferencesProvider).languageCode == 'ru';
  final prefs = ref.read(sharedPreferencesProvider).valueOrNull;
  final was = from == null ? '' : happCleanName(from);
  if (kept != null) {
    // the user's server now (last tap wins inside changeProxy)
    onPick?.call(kept);
    await ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, kept);
    if (notify) {
      final name = happCleanName(kept);
      unawaited(
        happNotify(
          prefs,
          HappNotifyType.geminiSwitched,
          isRu: isRu,
          // build-117: the Gemini app keeps a refusal for a while — say so
          ru: (
            'Gemini: сервер сменён',
            '${from == null ? 'Сейчас: $name' : 'Gemini заблокирован на $was → переключил на $name'}. ${happGeminiAppRestartHint.ru}',
          ),
          en: (
            'Gemini: server switched',
            '${from == null ? 'Now: $name' : 'Gemini blocked on $was → switched to $name'}. ${happGeminiAppRestartHint.en}',
          ),
        ),
      );
    }
    return kept;
  }
  // nothing better: the server that was in use comes back (not a dead one: then the failover decides)
  if (tried != null && from != null && live() && !fromDead) {
    await happWithDeadline<bool>(
      () async => (await repo.selectProxy(group.tag, from).run()).isRight(),
      deadline: happSelectDeadline,
      fallback: false,
    );
  }
  if (notify && live()) {
    unawaited(
      happNotify(
        prefs,
        HappNotifyType.geminiSwitched,
        isRu: isRu,
        ru: ('Gemini: нет подходящего сервера', from == null ? 'Ни через один сервер Gemini не открылся' : 'Gemini заблокирован на $was, другого сервера с Gemini не нашёл'),
        en: ('Gemini: no server', from == null ? 'Gemini opened through no server' : 'Gemini blocked on $was, found no other server with Gemini'),
      ),
    );
  }
  return null;
}

void _snack(BuildContext context, String ru, String en) {
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(duration: const Duration(seconds: 3), content: Text(hr(context, ru, en))));
}

final _connectingBest = <String>{};

/// «Подключить лучший для Gemini» on [profile]: connected to it — the fastest server Gemini works
/// through (checked first when nothing fresh is known); disconnected — the subscription checked
/// through the test core, then connected straight to its fastest Gemini server.
Future<void> happGeminiConnectBest(BuildContext context, ProfileEntity profile, {bool Function()? cancelled}) async {
  bool off() => cancelled?.call() ?? false;
  final ref = ProviderScope.containerOf(context, listen: false);
  if (!_connectingBest.add(profile.id)) return;
  try {
    final status = ref.read(connectionNotifierProvider).valueOrNull;
    final connected = status != null && status is! Disconnected;
    final active = ref.read(activeProfileProvider).valueOrNull;
    if (connected && active?.id != profile.id) {
      _snack(context, 'Сейчас подключена другая подписка. Отключитесь сначала', 'Another subscription is connected. Disconnect first');
      return;
    }
    if (connected) {
      final current = ref.read(proxiesOverviewNotifierProvider).valueOrNull?.selected;
      final known = happGeminiOf(ref.read(happGeminiCache), profile.id, current ?? '', DateTime.now());
      final best = happGeminiCandidates(
        ref.read(happGeminiCache),
        profile.id,
        [
          for (final p in ref.read(proxiesOverviewNotifierProvider).valueOrNull?.items ?? const <OutboundInfo>[])
            if (!p.isGroup && p.isVisible) p.tag,
        ],
        DateTime.now(),
      );
      if (known?.verdict == HappGeminiVerdict.ok && best.isNotEmpty && best.first == current) {
        _snack(context, 'Уже на лучшем сервере для Gemini', 'Already on the best server for Gemini');
        return;
      }
      _snack(context, 'Ищу лучший сервер для Gemini…', 'Looking for the best server for Gemini…');
      final kept = await happGeminiSwitchToBest(ref, profile.id, from: current, notify: false);
      if (!context.mounted) return;
      if (kept != null) {
        _snack(context, 'Gemini: подключено к ${happCleanName(kept)}', 'Gemini: connected to ${happCleanName(kept)}');
      } else {
        _snack(context, 'Не нашёл сервер, через который работает Gemini', 'Found no server Gemini works through');
      }
      return;
    }
    // disconnected: the full check through the test core, then a connect to the best one
    final ran = await happGeminiTest(context, profile, quiet: true);
    if (!ran || !context.mounted || off()) return;
    final serversSub = ref.listen(happServersProvider(profile.id).future, (_, _) {});
    List<HappServer> servers;
    try {
      servers = await serversSub.read();
    } catch (_) {
      servers = const [];
    } finally {
      serversSub.close();
    }
    final best = happGeminiCandidates(ref.read(happGeminiCache), profile.id, [for (final s in servers) s.tag], DateTime.now());
    final pick = best.where((t) => happGeminiOf(ref.read(happGeminiCache), profile.id, t, DateTime.now())?.verdict == HappGeminiVerdict.ok).firstOrNull;
    if (pick == null) {
      _snack(context, 'Gemini не работает ни через один сервер', 'Gemini works through no server');
      return;
    }
    if (off()) return;
    final prefs = ref.read(sharedPreferencesProvider).valueOrNull;
    await prefs?.setString(happLastServerKey(profile.id), pick);
    await prefs?.setString(happifyPickNextKey, '${profile.id}\n$pick');
    await ref.read(Preferences.startedByUser.notifier).update(true);
    if (ref.read(activeProfileProvider).valueOrNull?.id != profile.id) {
      await happWithDeadline<void>(
        () => ref.read(profilesNotifierProvider.notifier).selectActiveProfile(profile.id),
        deadline: happSelectDeadline,
        fallback: null,
      );
      for (var i = 0; i < 20 && ref.read(activeProfileProvider).valueOrNull?.id != profile.id; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    if (!off() && !ref.read(serviceRunningProvider) && await ref.read(dialogNotifierProvider.notifier).showExperimentalFeatureNotice()) {
      await happWithDeadline<void>(
        () => ref.read(connectionNotifierProvider.notifier).mayConnect(),
        deadline: const Duration(seconds: 10),
        fallback: null,
      );
    }
    if (context.mounted) {
      _snack(context, 'Gemini: подключаюсь к ${happCleanName(pick)}', 'Gemini: connecting to ${happCleanName(pick)}');
    }
  } finally {
    _connectingBest.remove(profile.id);
  }
}

/// The app shortcut «Лучший для Gemini» (long-press on the app icon): the active subscription's best
/// Gemini server, connected or switched to.
const happGeminiShortcutAction = 'gemini';

Future<void> happGeminiBestFromShortcut() async {
  final context = rootNavKey.currentContext;
  if (context == null || !context.mounted) return;
  final ref = ProviderScope.containerOf(context, listen: false);
  final profile = ref.read(activeProfileProvider).valueOrNull;
  if (profile == null) return;
  await happGeminiConnectBest(context, profile);
}

/// Turns the Gemini mode on or off (build-111). On: every server of the active subscription is
/// checked for Gemini at once («проверено X из N»), then the best one is connected to (see
/// [happGeminiModeAutoRun]). Off: that check, if it runs, is called off at once.
Future<void> happSetGeminiMode(ProviderContainer ref, bool on) async {
  final was = ref.read(HappifyPrefs.geminiMode);
  if (!on) happGeminiModeCancel(ref);
  await ref.read(HappifyPrefs.geminiMode.notifier).update(on);
  if (on && (!was || ref.read(happGeminiModeChecking) == null)) {
    // build-113: the mode changes the core's rules (Google via the server, no QUIC, IPv4 only), so
    // a connected core reloads first; the check waits for it rather than measuring mid-reload
    if (!was) await happAwaitReload(ref);
    unawaited(happGeminiModeAutoRun(ref));
  }
}

/// Waits (at most ~20 s) for a reload the settings just caused to finish: a moment for it to start,
/// then until the connection is back to «connected». Nothing to wait for while disconnected.
Future<void> happAwaitReload(ProviderContainer ref) async {
  bool running() {
    final s = ref.read(connectionNotifierProvider).valueOrNull;
    return s != null && s is! Disconnected;
  }

  if (!running()) return;
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  for (var i = 0; i < 37; i++) {
    final s = ref.read(connectionNotifierProvider).valueOrNull;
    if (s is Connected || s == null || s is Disconnected) break;
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  await Future<void>.delayed(const Duration(seconds: 1));
}

/// The Gemini mode's own check: the subscription it runs on now (null: none). The mode switch, the
/// chip and the card show its progress and «Отменить».
final happGeminiModeChecking = StateProvider<String?>((ref) => null);

abstract final class _ModeRun {
  static int gen = 0;
  static Completer<void>? cancel;

  /// The run checks through the connected tunnel (false: the test core, the VPN off).
  static bool connected = false;
}

/// What the mode's check decides from its results: [keep] the server in use (Gemini works there and
/// its ping is close to the best one's), else the servers to try, fastest first (each is checked
/// once more through the tunnel before it is kept).
/// Build-112: [alive] tag → the newest measurement the rows show; when the server in use is dead by
/// it ([currentDead]) and no Gemini server is known, the order goes on to the servers that answer
/// at all (fastest first) — a working connection before an unknown Gemini.
({bool keep, List<String> order}) happGeminiModeChoice({
  required Map<String, HappGeminiResult> cache,
  required String profileId,
  required List<String> tags,
  required String? current,
  required DateTime now,
  bool currentDead = false,
  Map<String, HappMeasure?> alive = const {},
}) {
  final cur = current == null ? null : happGeminiWithin(cache, profileId, current, now, HappGeminiModeConfig.okFor);
  final others = <({String tag, int ping, int rank})>[];
  for (final t in tags) {
    if (t == current) continue;
    final r = happGeminiWithin(cache, profileId, t, now, HappGeminiModeConfig.okFor);
    if (r == null || !happGeminiUsable(r.verdict)) continue;
    others.add((tag: t, ping: r.ping > 0 ? r.ping : 1 << 30, rank: happGeminiRank(r.verdict)));
  }
  others.sort((a, b) {
    final p = a.ping.compareTo(b.ping);
    return p != 0 ? p : a.rank.compareTo(b.rank);
  });
  final order = [for (final o in others) o.tag];
  if (currentDead) {
    final blocked = happGeminiPools(cache, profileId, tags, now).blocked;
    final extra = [
      for (final e in alive.entries)
        if (e.key != current && !order.contains(e.key) && !blocked.contains(e.key) && e.value != null && e.value!.ms > 0)
          (tag: e.key, ms: e.value!.ms),
    ]..sort((a, b) => a.ms.compareTo(b.ms));
    return (keep: false, order: [...order, for (final x in extra) x.tag]);
  }
  if (cur == null || cur.verdict != HappGeminiVerdict.ok) return (keep: false, order: order);
  final best = others.firstOrNull;
  if (best == null || best.ping >= 1 << 30 || cur.ping <= 0) return (keep: true, order: order);
  // within a third and 50 ms of the fastest: not worth a switch
  return (keep: cur.ping <= best.ping * 4 ~/ 3 + 50, order: order);
}

void _modeSnack(String ru, String en) {
  final context = rootNavKey.currentContext;
  if (context == null || !context.mounted) return;
  _snack(context, ru, en);
}

/// Build-111: turning the Gemini mode on checks every server of the active subscription for Gemini
/// right away and then connects to the best one — the fastest server Gemini works through; the
/// server in use stays when Gemini works there and its ping is close to the best. Connected: the
/// check runs through the tunnel (the server in use fully, the rest through the core's API), then
/// each candidate is selected and checked once more before it is kept. Disconnected: the full check
/// through the test core, then a connection to the best server. Turning the mode off (or
/// [happGeminiModeCancel]) calls it all off at once: nothing is connected afterwards.
Future<void> happGeminiModeAutoRun(ProviderContainer ref) async {
  happGeminiModeCancel(ref);
  final gen = ++_ModeRun.gen;
  final cancel = Completer<void>();
  _ModeRun.cancel = cancel;
  bool cancelled() => gen != _ModeRun.gen || !ref.read(HappifyPrefs.geminiMode);
  final profile = ref.read(activeProfileProvider).valueOrNull;
  if (profile == null) return;
  final status = ref.read(connectionNotifierProvider).valueOrNull;
  final connected = status is Connected || status is HotReloading;
  _ModeRun.connected = connected;
  // build-117: which of Google's apps the tunnel carries, IPv6, location — into «Журнал проверки»
  if (connected) unawaited(Future<void>.delayed(const Duration(seconds: 3), happGeminiPhoneCheck));
  if (!connected) {
    final context = rootNavKey.currentContext;
    if (context == null || !context.mounted) return;
    ref.read(happGeminiModeChecking.notifier).state = profile.id;
    try {
      _modeSnack('Gemini: проверяю серверы…', 'Gemini: checking the servers…');
      await happGeminiConnectBest(context, profile, cancelled: cancelled);
    } finally {
      if (gen == _ModeRun.gen) ref.read(happGeminiModeChecking.notifier).state = null;
    }
    return;
  }
  // a check of this subscription under way (the watchdog's, a swipe): this one waits for it
  ref.read(happGeminiModeChecking.notifier).state = profile.id;
  var locked = false;
  for (var i = 0; i < 100 && !cancelled(); i++) {
    if (happGeminiLock(profile.id)) {
      locked = true;
      break;
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
  if (!locked) {
    if (gen == _ModeRun.gen) ref.read(happGeminiModeChecking.notifier).state = null;
    if (!cancelled()) _modeSnack('Gemini уже проверяется, подождите немного', 'Gemini is being checked, wait a moment');
    return;
  }
  try {
    _modeSnack('Gemini: проверяю серверы…', 'Gemini: checking the servers…');
    await HappSwitchActivity.waitIdle();
    if (cancelled()) return;
    final ran = await happGeminiConnected(ref, profile.id, lock: false, cancelled: cancelled, cancel: cancel.future);
    if (!ran || cancelled()) return;
    final group = ref.read(proxiesOverviewNotifierProvider).valueOrNull;
    if (group == null) return;
    final current = group.selected.isEmpty ? null : group.selected;
    final tags = [
      for (final p in group.items)
        if (!p.isGroup && p.isVisible) p.tag,
    ];
    final now = DateTime.now();
    final measures = happMeasuresOf(
      group.items.where((p) => !p.isGroup && p.isVisible),
      profileId: profile.id,
      gemini: ref.read(happGeminiCache),
      probes: ref.read(happProbeStore),
      now: now,
    );
    final currentDead = current != null && (measures[current]?.ms ?? 0) < 0;
    final choice = happGeminiModeChoice(
      cache: ref.read(happGeminiCache),
      profileId: profile.id,
      tags: tags,
      current: current,
      now: now,
      currentDead: currentDead,
      alive: measures,
    );
    HappCheckLog.add(
      'gemini',
      'mode check done: current [$current] ${currentDead ? 'DEAD' : 'alive/unknown'}, keep ${choice.keep}, order ${choice.order.take(5).join(' | ')}',
    );
    happGeminiClearProgress(ref, profile.id);
    if (choice.keep && current != null) {
      final ping = happGeminiOf(ref.read(happGeminiCache), profile.id, current, DateTime.now())?.ping ?? 0;
      final ms = ping > 0 ? ' ($ping мс)' : '';
      final msEn = ping > 0 ? ' ($ping ms)' : '';
      _modeSnack(
        'Gemini работает на ${happCleanName(current)}$ms — оставляю этот сервер',
        'Gemini works on ${happCleanName(current)}$msEn — keeping this server',
      );
      return;
    }
    if (choice.order.isEmpty) {
      if (currentDead) happFailoverNudge('gemini mode: [$current] dead, no Gemini candidate');
      _modeSnack('Gemini не работает ни через один сервер — сервер не меняю', 'Gemini works through no server — the server stays');
      return;
    }
    _modeSnack('Gemini: подключаюсь к лучшему серверу…', 'Gemini: connecting to the best server…');
    final kept = await _switchToBest(
      ref,
      profile.id,
      from: current,
      epoch: () => !cancelled(),
      notify: false,
      order: choice.order,
      cancel: cancel.future,
      fromDead: currentDead,
    );
    if (cancelled()) return;
    if (kept != null) {
      final ping = happGeminiOf(ref.read(happGeminiCache), profile.id, kept, DateTime.now())?.ping ?? 0;
      _modeSnack(
        'Gemini: подключено к ${happCleanName(kept)}${ping > 0 ? ' ($ping мс)' : ''}. Если приложение Gemini пишет про регион — остановите и откройте его снова',
        'Gemini: connected to ${happCleanName(kept)}${ping > 0 ? ' ($ping ms)' : ''}. If the Gemini app mentions the region, force-stop and reopen it',
      );
    } else {
      _modeSnack('Не нашёл сервер, через который работает Gemini — сервер не меняю', 'Found no server Gemini works through — the server stays');
    }
  } finally {
    happGeminiUnlock(ref, profile.id);
    if (gen == _ModeRun.gen) ref.read(happGeminiModeChecking.notifier).state = null;
  }
}

/// Calls the Gemini mode's own check off at once (the mode turned off, «Отменить», the VPN gone):
/// its requests are dropped, its progress cleared, nothing is connected afterwards.
void happGeminiModeCancel(ProviderContainer ref) {
  _ModeRun.gen++;
  final c = _ModeRun.cancel;
  if (c != null && !c.isCompleted) c.complete();
  _ModeRun.cancel = null;
  final id = ref.read(happGeminiModeChecking);
  if (id == null) return;
  ref.read(happGeminiModeChecking.notifier).state = null;
  happGeminiClearProgress(ref, id);
  // the test core of the VPN-off check stops too
  if (!_ModeRun.connected) {
    try {
      ref.read(hiddifyCoreServiceProvider).offlineTest.cancel();
    } catch (_) {
      // no core (tests): nothing to stop
    }
  }
}

/// The VPN stopped or started under the mode's check through the tunnel: it is called off.
void happGeminiModeOnConnectionChange(ProviderContainer ref) {
  if (ref.read(happGeminiModeChecking) != null && _ModeRun.connected) happGeminiModeCancel(ref);
}

/// The long-press on ✦: the best Gemini server in one tap, the mode, and what the colours mean.
void happShowGeminiActions(BuildContext context, ProfileEntity profile) {
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sheet) => Consumer(
      builder: (sheet, ref, _) {
        final mode = ref.watch(HappifyPrefs.geminiMode);
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.bolt_rounded),
                title: Text(hr(sheet, 'Подключить лучший для Gemini', 'Connect the best for Gemini')),
                subtitle: Text(hr(sheet, 'Самый быстрый сервер, через который работает Gemini', 'The fastest server Gemini works through')),
                onTap: () {
                  Navigator.of(sheet).pop();
                  unawaited(happGeminiConnectBest(context, profile));
                },
              ),
              SwitchListTile.adaptive(
                secondary: const Icon(Icons.auto_awesome_rounded),
                title: Text(hr(sheet, 'Режим «Gemini»', 'Gemini mode')),
                subtitle: Text(
                  hr(
                    sheet,
                    'Только серверы с Gemini; если Gemini заблокируют — переключу сам',
                    'Only servers with Gemini; if Gemini gets blocked, the app switches by itself',
                  ),
                ),
                value: mode,
                onChanged: (on) => happSetGeminiMode(ProviderScope.containerOf(sheet, listen: false), on),
              ),
              ListTile(
                leading: const Icon(Icons.info_outline_rounded),
                title: Text(hr(sheet, 'Что значат цвета', 'What the colours mean')),
                onTap: () {
                  Navigator.of(sheet).pop();
                  happShowGeminiLegend(context);
                },
              ),
            ],
          ),
        );
      },
    ),
  );
}

/// The quick settings' «Обычный | Gemini».
class HappGeminiModeSwitch extends ConsumerWidget {
  const HappGeminiModeSwitch({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(HappifyPrefs.geminiMode);
    final checking = ref.watch(happGeminiModeChecking);
    final progress = checking == null ? null : happGeminiProgressOf(ref.watch(happGeminiPending), ref.watch(happGeminiTotal), checking);
    ref.watch(happGeminiCache); // the hand marks' count
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<bool>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(value: false, label: Text(hr(context, 'Обычный', 'Normal'))),
                ButtonSegment(
                  value: true,
                  icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                  label: Text(hr(context, 'Gemini', 'Gemini')),
                ),
              ],
              selected: {on},
              onSelectionChanged: (s) => happSetGeminiMode(ProviderScope.containerOf(context, listen: false), s.first),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            on
                ? hr(
                    context,
                    'Только серверы, через которые работает Gemini. Текущий проверяется раз в несколько минут; если Gemini заблокируют — переключу на лучший',
                    'Only servers Gemini works through. The server in use is checked every few minutes; if Gemini gets blocked, the app moves to the best one',
                  )
                : hr(context, 'Все серверы, без проверок Gemini', 'All servers, no Gemini checks'),
            style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
          ),
          if (on && checking != null) HappGeminiModeProgress(progress: progress),
          if (on) ...[
            const SizedBox(height: 10),
            // build-117: the app said «недоступен в вашем регионе» here although the check said OK
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                FilledButton.tonalIcon(
                  icon: const Icon(Icons.block_rounded, size: 18),
                  label: Text(hr(context, 'Gemini не работает здесь', 'Gemini does not work here')),
                  onPressed: () => happGeminiNotWorkingHere(context, ProviderScope.containerOf(context, listen: false)),
                ),
                if (happGeminiManualCount(DateTime.now()) > 0)
                  TextButton(
                    onPressed: () async {
                      final n = await happGeminiClearMarks(ProviderScope.containerOf(context, listen: false));
                      if (context.mounted) _snack(context, 'Сброшено отметок: $n', 'Marks reset: $n');
                    },
                    child: Text(
                      hr(
                        context,
                        'Сбросить отметки (${happGeminiManualCount(DateTime.now())})',
                        'Reset marks (${happGeminiManualCount(DateTime.now())})',
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              hr(
                context,
                'Проверка смотрит, что Google отвечает серверу без входа в аккаунт («вероятно, работает»). Если приложение Gemini всё равно пишет «недоступен в вашем регионе» — нажмите кнопку: сервер будет пропускаться 6 часов',
                'The check sees what Google tells the server signed out («probably works»). If the Gemini app still says «not available in your region», tap the button: the server is skipped for 6 hours',
              ),
              style: TextStyle(fontSize: 11, color: Theme.of(context).hintColor),
            ),
            const SizedBox(height: 8),
            const HappGeminiPhoneCheckView(),
          ],
        ],
      ),
    );
  }
}

/// «Режим: Gemini» on the home screen while the mode is on; a tap opens the quick choice.
class HappGeminiModeChip extends ConsumerWidget {
  const HappGeminiModeChip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(HappifyPrefs.geminiMode)) return const SizedBox.shrink();
    final checking = ref.watch(happGeminiModeChecking);
    final progress = checking == null ? null : happGeminiProgressOf(ref.watch(happGeminiPending), ref.watch(happGeminiTotal), checking);
    final label = checking == null
        ? hr(context, 'Режим: Gemini', 'Mode: Gemini')
        : progress == null
        ? hr(context, 'Gemini: проверяю…', 'Gemini: checking…')
        : hr(context, 'Gemini: проверено ${progress.done} из ${progress.total}', 'Gemini: checked ${progress.done} of ${progress.total}');
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: Wrap(
        spacing: 6,
        alignment: WrapAlignment.center,
        children: [
          _modeChip(context, checking, label),
          // build-117: one tap when the Gemini app refuses on this server
          if (checking == null && ref.watch(serviceRunningProvider))
            ActionChip(
              avatar: const Icon(Icons.block_rounded, size: 16),
              label: Text(hr(context, 'Не работает здесь', 'Not working here')),
              visualDensity: VisualDensity.compact,
              tooltip: hr(context, 'Gemini не работает на этом сервере — отметить и переключить', 'Gemini does not work on this server — mark it and switch'),
              onPressed: () => happGeminiNotWorkingHere(context, ProviderScope.containerOf(context, listen: false)),
            ),
        ],
      ),
    );
  }

  Widget _modeChip(BuildContext context, String? checking, String label) => InputChip(
        avatar: checking == null
            ? const Icon(Icons.auto_awesome_rounded, size: 16, color: Color(0xFF4F8BF9))
            : const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
        label: Text(label),
        visualDensity: VisualDensity.compact,
        // «✕» while the mode's check runs: calls it off (the mode stays on)
        onDeleted: checking == null ? null : () => happGeminiModeCancel(ProviderScope.containerOf(context, listen: false)),
        deleteIcon: const Icon(Icons.close_rounded, size: 16),
        deleteButtonTooltipMessage: hr(context, 'Отменить проверку', 'Cancel the check'),
        onPressed: () => showModalBottomSheet<void>(
          context: context,
          showDragHandle: true,
          isScrollControlled: true,
          builder: (_) => const SafeArea(child: SingleChildScrollView(child: HappGeminiModeSwitch())),
        ),
      );
}

/// «Проверено X из N · Отменить» under the mode switch while the mode's own check runs.
class HappGeminiModeProgress extends StatelessWidget {
  const HappGeminiModeProgress({super.key, required this.progress});

  final ({int done, int total})? progress;

  @override
  Widget build(BuildContext context) {
    final p = progress;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              p == null
                  ? hr(context, 'Проверяю Gemini, потом подключу лучший…', 'Checking Gemini, then connecting the best…')
                  : hr(context, 'Gemini: проверено ${p.done} из ${p.total}', 'Gemini: checked ${p.done} of ${p.total}'),
              style: const TextStyle(fontSize: 13),
            ),
          ),
          TextButton(
            onPressed: () => happGeminiModeCancel(ProviderScope.containerOf(context, listen: false)),
            child: Text(hr(context, 'Отменить', 'Cancel')),
          ),
        ],
      ),
    );
  }
}
