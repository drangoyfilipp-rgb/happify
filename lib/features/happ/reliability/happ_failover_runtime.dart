import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/utils/preferences_utils.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_server_sort.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
import 'package:hiddify/features/happ/reliability/happ_core_log_tap.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_machine.dart';
import 'package:hiddify/features/happ/reliability/happ_notifications.dart';
import 'package:hiddify/features/happ/reliability/happ_notify_rules.dart';
import 'package:hiddify/features/happ/reliability/happ_platform.dart';
import 'package:hiddify/features/happ/reliability/happ_user_pick.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/model/proxy_entity.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// «Автопереключение при сбое» (on by default, silent). The old «Менять нерабочий сервер»
/// (happify_auto_switch_dead) switched on a single failed ping and overwrote the user's server;
/// a user who had turned it off keeps it off here.
final happFailoverPref = PreferencesNotifier.create<bool, bool>("happify_failover", true);

/// What the indicator shows now, with the server the connection moved to when it moved by itself.
typedef HappLivenessState = ({HappLiveness level, String? movedTo});

final happLivenessProvider = StateProvider<HappLivenessState>((ref) => (level: HappLiveness.idle, movedTo: null));

/// Runs the liveness probe and the failover while connected (kept alive by HappifyLifecycle).
final happFailoverRuntimeProvider = Provider<void>((ref) {
  final connected = ref.watch(
    connectionNotifierProvider.select((s) => s.valueOrNull is Connected || s.valueOrNull is HotReloading),
  );
  ref.watch(coreRestartSignalProvider);
  final profileId = ref.watch(activeProfileProvider.select((p) => p.valueOrNull?.id));
  // only what the runtime uses: any other setting changed (the routing, the DNS…) must not start it
  // over, which would forget the user's server's hold against flapping
  final options = ref.watch(
    ConfigOptions.singboxConfigOptions.select(
      (o) => (
        enableClashApi: o.enableClashApi,
        clashApiPort: o.clashApiPort,
        webSecret: o.webSecret,
        connectionTestUrl: o.connectionTestUrl,
        enableMixedPort: o.enableMixedPort,
        mixedPort: o.mixedPort,
      ),
    ),
  );
  void idle() {
    // after this build: a provider may not change another while it builds
    Future.microtask(() {
      ref.read(happLivenessProvider.notifier).state = (level: HappLiveness.idle, movedTo: null);
      unawaited(HappPlatform.setLiveness(HappLiveness.idle));
    });
  }

  if (!connected || profileId == null || !options.enableClashApi || options.webSecret.isEmpty) {
    idle();
    return;
  }
  final runtime = HappFailoverRuntime(
    ref,
    profileId: profileId,
    api: HappClashApi(port: options.clashApiPort, secret: options.webSecret),
    testUrl: options.connectionTestUrl,
    // the core's API not answering: the server in use is still probed, the way the apps' traffic
    // goes (the local proxy port, through the selector), so a dead server never goes unnoticed
    fallbackProbe: options.enableMixedPort
        ? () async {
            final secret = ref.read(ConfigOptions.localProxyAuth) ? ref.read(ConfigOptions.lanSharingPassword) : '';
            final r = await happGeminiFetch(
              options.connectionTestUrl,
              port: options.mixedPort,
              secret: secret,
              timeout: const Duration(seconds: 4),
            );
            return r.status > 0;
          }
        : null,
  );
  // after this build: the runtime changes other providers, which no provider may do while it builds
  Future.microtask(runtime.start);
  // the app back in the foreground: a sign to look (build-110)
  final resume = AppLifecycleListener(onResume: runtime.onResume);
  ref.onDispose(() {
    resume.dispose();
    runtime.dispose();
    idle();
  });
});

/// The liveness probe and the failover of one connection: feeds [machine] the probes, the screen,
/// the core's selection and the user's picks ([happUserPickProvider]), and does what it answers.
class HappFailoverRuntime with InfraLogger {
  HappFailoverRuntime(
    this.ref, {
    required this.profileId,
    required this.api,
    required this.testUrl,
    HappFailoverTiming timing = const HappFailoverTiming(),
    @visibleForTesting Stream<bool>? screenEvents,
    @visibleForTesting Future<bool> Function()? isScreenOn,
    @visibleForTesting this.busyRetry = const Duration(seconds: 3),
    @visibleForTesting this.ownSwitchGrace = const Duration(seconds: 15),
    @visibleForTesting Future<bool> Function()? onMobileData,
    @visibleForTesting this.warmEvery = const Duration(minutes: 3),
    @visibleForTesting this.backgroundChecks = true,
    @visibleForTesting this.guardEvery = const Duration(seconds: 5),
    @visibleForTesting this.busyMax = const Duration(minutes: 2),
    this.fallbackProbe,
  }) : _onMobileData = onMobileData,
       machine = HappFailoverMachine(timing: timing, autoSwitch: ref.read(happFailoverPref)),
       _screenEvents = screenEvents,
       _isScreenOn = isScreenOn;

  final Ref ref;
  final String profileId;
  final HappClashApi api;
  final String testUrl;

  /// A probe that comes while another check runs waits this long and tries again.
  final Duration busyRetry;

  /// How often the alive servers are verified in the background while connected and the screen on.
  final Duration warmEvery;

  /// The background round and the network watch (off in tests that count the probes).
  final bool backgroundChecks;

  /// Build-111: how often the guard looks that the loop is alive (a probe scheduled or a check
  /// under way), and how long a check may run before the guard drops it and probes again.
  final Duration guardEvery;
  final Duration busyMax;

  /// The server in use probed through the local proxy port, when the core's API does not answer:
  /// true it answered, false not, null can not tell.
  final Future<bool?> Function()? fallbackProbe;
  Timer? _guard;
  int _guardTicks = 0;
  int? _busySinceTick;
  int _busyToken = 0;
  int _unavailableStreak = 0;

  /// How long the core may keep reporting the old server after this runtime switched: it reports
  /// the old one for 2–3 s, which is neither the user nor a change.
  final Duration ownSwitchGrace;

  final Stream<bool>? _screenEvents;
  final Future<bool> Function()? _isScreenOn;

  final HappFailoverMachine machine;
  final burst = HappFailureBurst();

  /// The servers verified alive in the background, for an instant switch (build-110).
  final warm = HappWarmList();
  Timer? _warmTimer;
  Timer? _networkTimer;
  bool? _mobile;
  bool _warming = false;

  /// Asks whether the phone is on mobile data now (a network change is a reason to probe).
  final Future<bool> Function()? _onMobileData;
  Timer? _timer;
  bool _disposed = false;
  bool _started = false;

  /// A probe, a direct check or a search for a replacement is under way.
  bool _busy = false;

  /// Marks a check under way; [_leave] with the token it returns ends it (a check the guard has
  /// dropped meanwhile ends nothing).
  int _enter() {
    _busy = true;
    _busySinceTick = _guardTicks;
    return ++_busyToken;
  }

  void _leave(int token) {
    if (token != _busyToken) return;
    _busy = false;
    _busySinceTick = null;
  }

  /// For tests: whether a check is under way.
  @visibleForTesting
  bool get busy => _busy;

  /// Bumped when the user picks a server: a check that began before is dropped.
  int _epoch = 0;

  /// For tests: whether a probe is scheduled.
  @visibleForTesting
  bool get probeScheduled => _timer?.isActive ?? false;

  /// The server this runtime selected and is waiting for the core to report, until when.
  String? _ourSwitch;
  DateTime? _ourSwitchUntil;
  OutboundGroup? _group;

  /// The server in use as of the last step applied.
  String? _inUse;
  bool _inUseIsGroup = false;
  DateTime? _lastNoInternetNotice;
  final _subs = <StreamSubscription<Object?>>[];
  final _listeners = <ProviderSubscription<Object?>>[];

  void start() {
    if (_disposed) return;
    _listeners.add(ref.listen<bool>(happFailoverPref, (_, on) => machine.autoSwitch = on));
    _listeners.add(
      ref.listen<AsyncValue<OutboundGroup?>>(
        proxiesOverviewNotifierProvider,
        (_, next) => _onGroup(next.valueOrNull),
        fireImmediately: true,
      ),
    );
    // the user's picks: the only thing that makes a server theirs
    _listeners.add(
      ref.listen<HappUserPick?>(happUserPickProvider, (_, pick) {
        if (pick != null) _onUserPick(pick);
      }),
    );
    _subs.add((_screenEvents ?? HappPlatform.screen).listen((on) => _apply(machine.onScreen(on: on, now: DateTime.now()))));
    _subs.add(HappCoreLogTap.failures.listen((e) => _onFailure(e.at, e.failure.host, e.failure.viaProxy)));
    unawaited(
      (_isScreenOn ?? HappPlatform.isScreenOn)().then((on) {
        if (!_disposed) machine.screenOn = on;
      }),
    );
    // build-111: the loop never goes silent while connected (see [_onGuard])
    _guard = Timer.periodic(guardEvery, (_) => _onGuard());
    if (!backgroundChecks) return;
    // the alive servers, verified ahead of need: soon after connecting, then every few minutes
    _warmTimer = Timer.periodic(warmEvery, (_) {
      if (machine.screenOn) unawaited(refreshWarm());
    });
    Timer(const Duration(seconds: 20), () {
      if (!_disposed) unawaited(refreshWarm());
    });
    // Wi-Fi ⇄ mobile data: the route changed, the server in use is probed at once
    _networkTimer = Timer.periodic(const Duration(seconds: 15), (_) => unawaited(_checkNetwork()));
  }

  Future<void> _checkNetwork() async {
    if (_disposed) return;
    bool mobile;
    try {
      mobile = await (_onMobileData ?? HappPlatform.onMobileData)();
    } catch (_) {
      return;
    }
    if (_disposed) return;
    final was = _mobile;
    _mobile = mobile;
    if (was != null && was != mobile) onTrouble();
  }

  /// A sign of trouble from outside (the network changed, the app came back): probe soon.
  void onTrouble({Duration? after}) {
    if (_disposed) return;
    _apply(machine.onTrouble(now: DateTime.now(), after: after));
  }

  /// The app came back to the foreground (build-111): the server in use is probed at once unless
  /// it was a moment ago, whatever happened meanwhile in the background (where Android may have
  /// held the app's timers); a check that hung is dropped first.
  void onResume() {
    if (_disposed) return;
    final now = DateTime.now();
    final last = machine.lastProbeAt;
    if (last != null && now.difference(last) < const Duration(seconds: 5)) return;
    loggy.debug('failover: the app is back, probing');
    if (backgroundChecks && warm.due(now)) unawaited(refreshWarm());
    final step = machine.onTrouble(now: now, after: const Duration(milliseconds: 500));
    if (step != null) {
      _apply(step);
    } else if (!_busy && !(_timer?.isActive ?? false)) {
      _apply(machine.recover(after: const Duration(milliseconds: 500)));
    }
  }

  /// Build-111, the guard: while connected, either a probe is scheduled or a check is under way.
  /// A check that runs longer than [busyMax] is dropped (its late answer ignored), and a loop left
  /// with nothing scheduled is started again: the failover can never stop checking for good.
  void _onGuard() {
    if (_disposed || !_started) return;
    _guardTicks++;
    final since = _busySinceTick;
    if (_busy && since != null && guardEvery * (_guardTicks - since) >= busyMax) {
      loggy.warning('failover: a check ran over ${busyMax.inSeconds} s, dropped; probing again');
      _busy = false;
      _busySinceTick = null;
      _busyToken++;
      _epoch++;
      _apply(machine.recover());
      return;
    }
    if (_busy || (_timer?.isActive ?? false)) return;
    loggy.warning('failover: nothing scheduled (${machine.level.name}), probing again');
    _apply(machine.level == HappLiveness.switching ? machine.recover() : HappFailoverStep(level: machine.level, probeIn: Duration.zero));
  }

  /// One background round over the subscription's servers (six at a time, 3 s each), the server in
  /// use and the ones that failed recently left out; in the Gemini mode the blocked ones too.
  @visibleForTesting
  Future<void> refreshWarm() async {
    final group = _group;
    if (_disposed || _warming || group == null) return;
    _warming = true;
    try {
      final now = DateTime.now();
      final geminiMode = ref.read(HappifyPrefs.geminiMode);
      final tags = [
        for (final p in group.items)
          if (!p.isGroup && p.isVisible && p.tag != machine.current && !machine.isBad(p.tag, now)) p.tag,
      ];
      final blocked = geminiMode
          ? happGeminiPools(ref.read(happGeminiCache), profileId, tags, now).blocked
          : const <String>{};
      final delays = await _probeMany([
        for (final t in tags)
          if (!blocked.contains(t)) t,
      ]);
      if (!_disposed) warm.update(delays, DateTime.now());
    } catch (e) {
      loggy.debug('failover: background check failed: $e');
    } finally {
      _warming = false;
    }
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _guard?.cancel();
    _warmTimer?.cancel();
    _networkTimer?.cancel();
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    for (final l in _listeners) {
      l.close();
    }
  }

  static bool _isGroupTag(String tag) => tag == lowestGroupTag || tag == balanceGroupTag;

  bool _itemIsGroup(OutboundGroup group, String tag) =>
      group.items.where((e) => e.tag == tag).firstOrNull?.isGroup ?? _isGroupTag(tag);

  /// The server the user picked last in this subscription, when it is still in the list.
  String? _savedChoice(OutboundGroup group) {
    final saved = ref.read(sharedPreferencesProvider).valueOrNull?.getString(happLastServerKey(profileId));
    if (saved == null || !group.items.any((e) => e.tag == saved)) return null;
    return saved;
  }

  void _onGroup(OutboundGroup? group) {
    if (_disposed || group == null || group.items.isEmpty || group.selected.isEmpty) return;
    _group = group;
    final selected = group.selected;
    if (!_started) {
      _started = true;
      final saved = _savedChoice(group);
      _apply(
        machine.start(
          current: selected,
          currentIsGroup: _itemIsGroup(group, selected),
          preferred: saved,
          preferredIsGroup: saved == null ? null : _itemIsGroup(group, saved),
        ),
      );
      return;
    }
    final own = _ourSwitch;
    if (own != null) {
      if (selected == own) {
        // the core took this runtime's switch
        _ourSwitch = null;
        _ourSwitchUntil = null;
        return;
      }
      final until = _ourSwitchUntil;
      // still the old server: the core reports it for a few seconds after the switch
      if (until != null && DateTime.now().isBefore(until)) return;
      _ourSwitch = null;
      _ourSwitchUntil = null;
    }
    if (selected == machine.current) return;
    // restored on connecting, or switched by another part of the app: the server in use, never the
    // user's choice (that comes only as a HappUserPick)
    loggy.debug('failover: the core selected [$selected]');
    _apply(machine.coreSelected(selected, isGroup: _itemIsGroup(group, selected), now: DateTime.now()));
  }

  void _onUserPick(HappUserPick pick) {
    if (_disposed) return;
    final group = _group;
    if (pick.groupTag != (group?.tag ?? happMainSelectorTag)) return;
    loggy.debug('failover: the user picked [${pick.outboundTag}]');
    // the user's server now, even the one this runtime had moved to: kept, nothing to return to
    _ourSwitch = null;
    _ourSwitchUntil = null;
    _epoch++;
    burst.clear();
    final isGroup = group == null ? _isGroupTag(pick.outboundTag) : _itemIsGroup(group, pick.outboundTag);
    if (!_started) {
      // before the first list: it is the server to start with
      machine.preferred = pick.outboundTag;
      machine.preferredIsGroup = isGroup;
      return;
    }
    _apply(machine.userSelected(pick.outboundTag, isGroup: isGroup));
  }

  void _onFailure(DateTime at, String? host, bool viaProxy) {
    if (_disposed || !viaProxy || host == null) return;
    if (burst.add(at, host)) {
      loggy.debug('failover: a burst of failed connections');
      _apply(machine.onPassiveSignal(now: at));
    }
  }

  /// Does what [step] says: schedules the next probe, starts the checks, switches.
  void _apply(HappFailoverStep? step) {
    if (step == null || _disposed) return;
    // what was in use before this step: a switch the core refuses goes back to it
    final previous = _inUse;
    final previousIsGroup = _inUseIsGroup;
    _inUse = machine.current;
    _inUseIsGroup = machine.currentIsGroup;
    _publish();
    _timer?.cancel();
    _timer = null;
    final probeIn = step.probeIn;
    if (probeIn != null) _timer = Timer(probeIn, () => unawaited(_probe()));
    if (step.switchTo case final to?) {
      unawaited(_select(to, returning: step.returning, previous: previous, previousIsGroup: previousIsGroup));
    }
    if (step.refreshGroup && machine.current != null) {
      unawaited(ref.read(proxyRepositoryProvider).urlTest(machine.current!).run());
    }
    if (step.checkDirect) unawaited(_checkDirect());
    if (step.pickReplacement) unawaited(_pickReplacement());
  }

  void _publish() {
    if (_disposed) return;
    final current = machine.current;
    final moved = current != null && !machine.onPreferred && machine.autoSince != null ? current : null;
    final HappLivenessState next = (level: machine.level, movedTo: moved);
    final notifier = ref.read(happLivenessProvider.notifier);
    if (notifier.state == next) return;
    final enteringNoInternet = next.level == HappLiveness.noInternet && notifier.state.level != HappLiveness.noInternet;
    if (notifier.state.level != next.level) {
      loggy.info('failover: ${notifier.state.level.name} → ${next.level.name} on [${machine.current}]');
    }
    notifier.state = next;
    final isRu = happIsRu(ref);
    final note = happLivenessNote(next.level, isRu: isRu);
    unawaited(HappPlatform.setLiveness(next.level, note: note));
    final last = _lastNoInternetNotice;
    if (enteringNoInternet && happNoInternetNotifyDue(last, DateTime.now())) {
      _lastNoInternetNotice = DateTime.now();
      unawaited(
        happNotify(
          ref.read(sharedPreferencesProvider).valueOrNull,
          HappNotifyType.vpnProblem,
          isRu: isRu,
          ru: ('Нет интернета', 'VPN включён, но интернет не отвечает и без VPN. Сервер не меняю'),
          en: ('No internet', 'The VPN is on, but the internet does not answer without it either. The server stays'),
        ),
      );
    }
  }

  Future<void> _probe() async {
    final group = _group;
    if (_disposed || group == null) return;
    if (_busy) {
      // another check is under way: this probe comes a moment later (its own step replaces this)
      _timer?.cancel();
      _timer = Timer(busyRetry, () => unawaited(_probe()));
      return;
    }
    final token = _enter();
    final epoch = _epoch;
    HappFailoverStep? step;
    var unavailable = false;
    try {
      int? delay;
      try {
        // through the selector: exactly the path the apps' traffic takes now
        // a recheck after a miss waits longer: a tunnel busy with a big download can answer a probe
        // slowly, and three quick misses would switch away and cut that download (build-42)
        delay = await api.delay(group.tag, url: testUrl, timeout: happProbeTimeout(machine.fails));
        _unavailableStreak = 0;
      } on HappClashUnavailable catch (e) {
        // the core's API did not answer (restarting, or a key it was not started with): build-111,
        // the server in use is probed through the local proxy port instead of nothing being learnt
        _unavailableStreak++;
        if (_unavailableStreak == 1 || _unavailableStreak % 10 == 0) {
          loggy.warning('failover: the core\'s API does not answer ($e), ${_unavailableStreak}x');
        }
        bool? viaPort;
        try {
          viaPort = await fallbackProbe?.call();
        } catch (_) {
          viaPort = null;
        }
        if (viaPort == null) {
          unavailable = true;
        } else {
          delay = viaPort ? 1 : null;
        }
      }
      if (!unavailable && !_disposed && epoch == _epoch) {
        // the first miss: the candidates are made fresh meanwhile, so a switch needs no full probe
        if (backgroundChecks && delay == null && machine.fails == 0 && warm.due(DateTime.now(), every: const Duration(seconds: 90))) {
          unawaited(refreshWarm());
        }
        final probed = machine.onProbe(ok: delay != null, now: DateTime.now());
        step = probed;
        final pref = machine.preferred;
        // режим «Gemini»: never back to a server where Gemini is blocked
        final mayReturn =
            pref != null &&
            happGeminiMayReturn(
              geminiMode: ref.read(HappifyPrefs.geminiMode),
              preferred: pref,
              pools: happGeminiPools(ref.read(happGeminiCache), profileId, [pref], DateTime.now()),
            );
        if (probed.probePreferred && pref != null && mayReturn) {
          int? prefDelay;
          try {
            prefDelay = await api.delay(pref, url: testUrl);
          } on HappClashUnavailable {
            prefDelay = null;
          }
          if (!_disposed && epoch == _epoch) {
            step = machine.onPreferredProbe(ok: prefDelay != null, now: DateTime.now()) ?? probed;
          }
        }
      }
    } catch (e, st) {
      loggy.warning('failover: probe failed', e, st);
    }
    _leave(token);
    if (_disposed) return;
    if (step != null && epoch == _epoch) {
      _apply(step);
    } else if (epoch == _epoch && (unavailable || step == null)) {
      // nothing learnt: tried again later, the screen on or off (build-111: with the screen off it
      // used to stop here for good)
      _timer?.cancel();
      _timer = Timer(machine.idleNext, () => unawaited(_probe()));
    }
  }

  Future<bool> _directWorks() async {
    // both at once, 3 s each (build-110): the first that answers settles it
    Future<bool> one(String url) async {
      try {
        // the core's own direct way out: protected from the tunnel, so it works even with
        // «Блокировать соединения без VPN» on (the app itself is cut off then)
        return await api.delay(happCoreDirectTag, url: url, timeout: happCandidateTimeout) != null;
      } on HappClashUnavailable {
        return _directFromApp(url);
      }
    }

    final done = Completer<bool>();
    var left = 2;
    for (final url in [testUrl, 'https://ya.ru']) {
      unawaited(
        one(url).catchError((Object _) => false).then((ok) {
          left--;
          if (ok && !done.isCompleted) done.complete(true);
          if (left == 0 && !done.isCompleted) done.complete(false);
        }),
      );
    }
    return done.future;
  }

  /// The app's own request: it is outside the tunnel (Happify excludes itself from the VPN).
  Future<bool> _directFromApp(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3)
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.headUrl(Uri.parse(url));
      final response = await request.close().timeout(const Duration(seconds: 3));
      await response.drain<void>();
      return true;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _checkDirect() async {
    if (_disposed) return;
    final token = _enter();
    final epoch = _epoch;
    var ok = false;
    try {
      ok = await _directWorks();
    } catch (e, st) {
      loggy.warning('failover: direct check failed', e, st);
    }
    _leave(token);
    if (_disposed || epoch != _epoch) return;
    loggy.info('failover: [${machine.current}] does not answer; the internet without VPN ${ok ? 'works' : 'does not work either'}');
    _apply(machine.onDirect(ok: ok, now: DateTime.now()));
  }

  Future<void> _pickReplacement() async {
    final group = _group;
    final current = machine.current;
    if (_disposed || group == null || current == null) {
      // never left in «switching» with nothing under way
      if (!_disposed) _apply(machine.onReplacement(null, now: DateTime.now()));
      return;
    }
    final token = _enter();
    final epoch = _epoch;
    ({String tag, bool protocolFallback})? choice;
    var geminiFallback = false;
    var done = false;
    try {
      // the protocol of each server, from the saved config; kept alive while it is read
      final serversSub = ref.listen(happServersProvider(profileId).future, (_, _) {});
      List<HappServer> details;
      try {
        details = await serversSub.read();
      } catch (_) {
        details = const [];
      } finally {
        serversSub.close();
      }
      final byTag = {for (final d in details) d.tag: d};
      final now = DateTime.now();
      final servers = <HappFailoverServer>[
        for (final p in group.items)
          if (!p.isGroup && p.isVisible)
            (
              tag: p.tag,
              family: happProtocolFamily(
                byTag[p.tag]?.type ?? p.typeWithoutStatus,
                byTag[p.tag]?.subtitle ?? p.typeWithoutStatus.toUpperCase(),
              ),
              country:
                  happCountryFromName(p.tagDisplay.isEmpty ? p.tag : p.tagDisplay) ??
                  (p.ipinfo.countryCode.isEmpty ? null : p.ipinfo.countryCode.toUpperCase()),
            ),
      ];
      // режим «Gemini»: a server Google said no to is never a candidate; the Gemini ones go first
      final geminiMode = ref.read(HappifyPrefs.geminiMode);
      final pools = happGeminiPools(ref.read(happGeminiCache), profileId, [for (final s in servers) s.tag], now);
      final toTest = [
        for (final s in servers)
          if (s.tag != current && !machine.isBad(s.tag, now) && !(geminiMode && pools.blocked.contains(s.tag))) s.tag,
      ];
      // build-110: the servers verified alive in the background first (the switch is near instant);
      // only when none of them passes its re-test is the whole subscription probed now
      final warmDelays = warm.fresh(now, exclude: {current, ...toTest.where((t) => machine.isBad(t, now))})
        ..removeWhere((t, _) => !toTest.contains(t));
      final rounds = <Future<Map<String, int?>> Function()>[
        if (warmDelays.isNotEmpty) () async => warmDelays,
        () async {
          final probed = await _probeMany([
            for (final t in toTest)
              if (!machine.isBad(t, DateTime.now())) t,
          ]);
          warm.update(probed, DateTime.now());
          // a candidate that did not answer waits a few minutes before it is tried again
          machine.markBad([
            for (final e in probed.entries)
              if ((e.value ?? 0) <= 0) e.key,
          ], DateTime.now());
          return probed;
        },
      ];
      for (final round in rounds) {
        if (_disposed || epoch != _epoch || choice != null) break;
        final delays = await round();
        final order = happGeminiFailoverOrder(
          geminiMode: geminiMode,
          current: current,
          servers: servers,
          delays: delays,
          pools: pools,
        );
        final primaryTags = {for (final c in order.primary) c.tag};
        // the best ones, each re-tested right before the switch: an answer from minutes ago is not
        // enough (that is how the failover used to land on a dead server)
        for (final candidate in [...order.primary, ...order.fallback]) {
          if (_disposed || epoch != _epoch) break;
          int? d;
          try {
            d = await api.delay(candidate.tag, url: testUrl, timeout: happCandidateTimeout);
          } on HappClashUnavailable {
            d = null;
          }
          if (happCandidateConfirmed([d])) {
            choice = candidate;
            // a notice only when Gemini servers were known and none of them is alive
            geminiFallback = happGeminiFellBack(
              geminiMode: geminiMode,
              pools: pools,
              chosen: candidate.tag,
              primary: primaryTags,
            );
            break;
          }
          loggy.debug('failover: candidate [${candidate.tag}] failed its re-test');
          machine.markBad([candidate.tag], DateTime.now());
          warm.drop(candidate.tag);
        }
      }
      done = true;
    } catch (e, st) {
      loggy.warning('failover: looking for a replacement failed', e, st);
    }
    _leave(token);
    // the user picked a server meanwhile: theirs stays
    if (_disposed || epoch != _epoch || machine.current != current) return;
    loggy.info('failover: [$current] is down, moving to [${choice?.tag}] (another protocol: ${choice?.protocolFallback})');
    _apply(machine.onReplacement(done ? choice?.tag : null, now: DateTime.now()));
    if (choice == null) return;
    final isRu = happIsRu(ref);
    final name = happCleanName(choice.tag);
    final was = happCleanName(current);
    if (geminiFallback) {
      // no server Gemini works through is alive: a working connection first
      unawaited(
        happNotify(
          ref.read(sharedPreferencesProvider).valueOrNull,
          HappNotifyType.geminiSwitched,
          isRu: isRu,
          ru: ('Нет живых серверов с Gemini', '$was не отвечал, серверы с Gemini тоже. Сейчас: $name (Gemini может не работать)'),
          en: ('No live server with Gemini', '$was stopped answering, so did the Gemini ones. Now: $name (Gemini may not work)'),
        ),
      );
      return;
    }
    unawaited(
      happNotify(
        ref.read(sharedPreferencesProvider).valueOrNull,
        choice.protocolFallback ? HappNotifyType.throttled : HappNotifyType.serverSwitched,
        isRu: isRu,
        ru: choice.protocolFallback
            ? ('Канал душат — включил резерв', 'Серверы этого протокола не отвечают. Сейчас: $name')
            : ('Сервер сменён', '$was не отвечал. Сейчас: $name'),
        en: choice.protocolFallback
            ? ('Throttled — reserve on', 'Servers of this protocol do not answer. Now: $name')
            : ('Server switched', '$was stopped answering. Now: $name'),
      ),
    );
  }

  /// A probe of each of [tags], six at a time.
  Future<Map<String, int?>> _probeMany(List<String> tags) async {
    final out = <String, int?>{};
    var next = 0;
    Future<void> worker() async {
      while (next < tags.length && !_disposed) {
        final tag = tags[next++];
        try {
          out[tag] = await api.delay(tag, url: testUrl, timeout: happCandidateTimeout);
        } on HappClashUnavailable {
          out[tag] = null;
        }
      }
    }

    await Future.wait([for (var i = 0; i < 6; i++) worker()]);
    return out;
  }

  /// Selects [tag], which [machine] already holds as current; [previous] was in use before.
  Future<void> _select(String tag, {required bool returning, required String? previous, required bool previousIsGroup}) async {
    final group = _group;
    if (_disposed || group == null) return;
    _ourSwitch = tag;
    _ourSwitchUntil = DateTime.now().add(ownSwitchGrace);
    final epoch = _epoch;
    loggy.info('failover: selecting [$tag]${returning ? ' (back to the user\'s server)' : ''}');
    // straight to the core: never through changeProxy, which is the user's pick; the selector
    // closes the old connections itself (interrupt_exist_connections), so the traffic moves at once
    var ok = false;
    try {
      ok = (await ref.read(proxyRepositoryProvider).selectProxy(group.tag, tag).run()).isRight();
    } catch (e, st) {
      loggy.warning('failover: selecting [$tag] failed', e, st);
    }
    if (ok || _disposed || epoch != _epoch || _ourSwitch != tag) return;
    // the core said no: the old server is still the one in use
    loggy.warning('failover: the core refused [$tag], [$previous] stays');
    _ourSwitch = null;
    _ourSwitchUntil = null;
    if (previous == null || machine.current != tag) return;
    _apply(machine.switchFailed(previous: previous, previousIsGroup: previousIsGroup, now: DateTime.now()));
  }
}

/// What the VPN notification says under the server's name while something is wrong (null: all well).
String? happLivenessNote(HappLiveness level, {required bool isRu}) => switch (level) {
  HappLiveness.noInternet => isRu ? 'Нет интернета' : 'No internet',
  HappLiveness.switching => isRu ? 'Сервер не отвечает — переключаю…' : 'Server not answering — switching…',
  HappLiveness.bad => isRu ? 'Сервер не отвечает' : 'Server not answering',
  HappLiveness.warn => isRu ? 'Проверка соединения…' : 'Checking the connection…',
  _ => null,
};

/// How long a liveness probe waits: 4 s, 3 s for the quick rechecks after a miss (build-110: a dead
/// server is found within seconds; two misses in a row are still needed, and the direct internet
/// must work, before anything switches).
Duration happProbeTimeout(int fails) => fails > 0 ? const Duration(seconds: 3) : const Duration(seconds: 4);

/// A candidate's re-test right before the switch, and each background probe.
const happCandidateTimeout = Duration(seconds: 3);
