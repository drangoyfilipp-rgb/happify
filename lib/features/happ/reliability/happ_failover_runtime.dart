import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/utils/preferences_utils.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happ_server_health.dart';
import 'package:hiddify/features/happ/happ_switch_guard.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_server_sort.dart';
import 'package:hiddify/features/happ/happify_traffic_saving.dart';
import 'package:hiddify/features/happ/reliability/happ_check_log.dart';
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

/// Build-112: a plain words status under the power button when the checks themselves are in doubt
/// (every probe failed at once, the local path fails while the server answers, nothing to switch
/// to). Null: the usual liveness line.
typedef HappCheckNote = ({String ru, String en});
final happCheckNoteProvider = StateProvider<HappCheckNote?>((ref) => null);

/// Another part of the app saw the server in use fail (the Gemini check got no answer through it):
/// the failover probes it at once instead of at its next turn.
final _nudges = StreamController<String>.broadcast();
void happFailoverNudge(String why) => _nudges.add(why);

/// What one liveness probe of the server in use says.
enum HappProbeOutcome { ok, dead, unknown }

/// Build-112: the server in use is probed two ways at once — the core's API (a request through the
/// outbound itself) and the local proxy port (inbound → routing → DNS → selector: the way the apps'
/// traffic really goes). Build-111 trusted the API alone, and a server whose 204 passed there while
/// nothing else got through (DNS or routing broken through it) stayed «green» for good.
/// [apiAnswered] false: the API itself could not be asked. [portDistrusted]: the port path failed on
/// several servers while the API passed on them — a local problem, not the server's; the API decides.
/// The API passing and the port failing counts as dead only with [realTrafficFailing] (the apps'
/// own connections through the tunnel failing lately): the port alone is never enough to leave a
/// server the core's own test (the one «Проверить подключение» shows) calls alive.
({HappProbeOutcome outcome, bool pathOnly}) happJudgeProbe({
  required bool apiAnswered,
  required int? apiDelay,
  required bool? viaPort,
  bool portDistrusted = false,
  bool realTrafficFailing = false,
}) {
  if (!apiAnswered) {
    return (outcome: viaPort == null ? HappProbeOutcome.unknown : (viaPort ? HappProbeOutcome.ok : HappProbeOutcome.dead), pathOnly: false);
  }
  if (apiDelay != null && apiDelay > 0) {
    if (viaPort == false && !portDistrusted && realTrafficFailing) return (outcome: HappProbeOutcome.dead, pathOnly: true);
    return (outcome: HappProbeOutcome.ok, pathOnly: false);
  }
  // the API's own test failed, but the real path carries traffic: the server works
  if (viaPort == true) return (outcome: HappProbeOutcome.ok, pathOnly: false);
  return (outcome: HappProbeOutcome.dead, pathOnly: false);
}

/// Build-112: the port path failing while the API passes, on [distinct] different servers within
/// [window], is the phone's own path (DNS, routing), not the servers: the port is not trusted for
/// [distrustFor], so the failover does not hop over every server for nothing.
class HappPathWatch {
  HappPathWatch({this.distinct = 2, this.window = const Duration(minutes: 10), this.distrustFor = const Duration(minutes: 10)});

  final int distinct;
  final Duration window;
  final Duration distrustFor;
  final _seen = <String, DateTime>{};
  DateTime? _until;

  bool distrusted(DateTime now) {
    final u = _until;
    return u != null && now.isBefore(u);
  }

  /// [server] passed the API and failed the port; true when that makes the port distrusted now.
  bool onPathOnly(String server, DateTime now) {
    _seen.removeWhere((_, at) => now.difference(at) > window);
    _seen[server] = now;
    if (_seen.length >= distinct && !distrusted(now)) {
      _until = now.add(distrustFor);
      _seen.clear();
      return true;
    }
    return false;
  }

  /// The port carried traffic: whatever was wrong with it is over.
  void onPortOk() {
    _seen.clear();
    _until = null;
  }
}

/// Build-112: a probe round where every server failed at once says more about the probe than
/// about the servers (the core's API broken, the test URL blocked): at least [min] servers asked,
/// none answered.
bool happAllProbesFailed(Map<String, int?> delays, {int min = 3}) =>
    delays.length >= min && delays.values.every((d) => d == null || d <= 0);

/// The candidates by what the rows show (the newest measurement of each, see [happRowPing]): the
/// ones measured alive, fastest first. [measures] tag → the newest measurement.
List<String> happAliveByRows(Map<String, HappMeasure?> measures, {Set<String> exclude = const {}}) {
  final alive = [
    for (final e in measures.entries)
      if (!exclude.contains(e.key) && e.value != null && e.value!.ms > 0) (tag: e.key, ms: e.value!.ms),
  ]..sort((a, b) => a.ms.compareTo(b.ms));
  return [for (final a in alive) a.tag];
}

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
      ref.read(happCheckNoteProvider.notifier).state = null;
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
    // build-112: the server in use is always probed the way the apps' traffic goes too (the local
    // proxy port: inbound → routing → DNS → selector), beside the core's API
    fallbackProbe: options.enableMixedPort
        ? () async {
            // the port itself not open: nothing learnt about the server
            try {
              final socket = await Socket.connect('127.0.0.1', options.mixedPort, timeout: const Duration(seconds: 1));
              socket.destroy();
            } catch (_) {
              return null;
            }
            final secret = ref.read(ConfigOptions.localProxyAuth) ? ref.read(ConfigOptions.lanSharingPassword) : '';
            final r = await happGeminiFetch(
              options.connectionTestUrl,
              port: options.mixedPort,
              secret: secret,
              timeout: const Duration(seconds: 5),
            );
            // a 407 is the port refusing the app, not the server failing
            if (r.status == 407) return null;
            return r.status > 0;
          }
        : null,
  );
  // after this build: the runtime changes other providers, which no provider may do while it builds
  Future.microtask(runtime.start);
  // the app back in the foreground: a sign to look (build-110)
  final resume = AppLifecycleListener(onResume: runtime.onResume, onInactive: runtime._stopWarm);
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
    // build-114: a search now ends within ~30 s; a minute is plenty before the guard drops a check
    @visibleForTesting this.busyMax = const Duration(minutes: 1),
    @visibleForTesting this.trialSettle = const Duration(milliseconds: 800),
    @visibleForTesting Future<HappDirectProbe?> Function(List<String> urls, {Duration timeout})? directProbe,
    this.fallbackProbe,
  }) : _onMobileData = onMobileData,
       _directProbe = directProbe,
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

  /// After a trial selection, before its probe through the port (build-112).
  final Duration trialSettle;
  final Future<HappDirectProbe?> Function(List<String> urls, {Duration timeout})? _directProbe;

  /// The server in use probed through the local proxy port (the apps' real path), beside the core's
  /// API on every probe (build-112): true it answered, false not, null can not tell.
  final Future<bool?> Function()? fallbackProbe;
  Timer? _guard;
  int _guardTicks = 0;

  /// Build-112: the local port's path in doubt (see [HappPathWatch]).
  final path = HappPathWatch();
  HappProbeOutcome? _lastOutcome;
  bool _mismatch = false;

  /// How long the last port probe that answered took (for the list's ping), ms.
  int _lastPortMs = 0;

  Future<bool?> _portProbe() async {
    final probe = fallbackProbe;
    if (probe == null) return null;
    final watch = Stopwatch()..start();
    try {
      final r = await probe();
      if (r == true) _lastPortMs = watch.elapsedMilliseconds > 0 ? watch.elapsedMilliseconds : 1;
      return r;
    } catch (_) {
      return null;
    }
  }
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
  int _warmOffset = 0;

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
  late final _selector = ref.read(happSelectorProvider);
  int _intent = 0;

  bool _valid(int epoch) => !_disposed && epoch == _epoch && !_selector.picking && _intent == _selector.revision;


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
    _intent = _selector.revision;
    _listeners.add(ref.listen<bool>(happFailoverPref, (_, on) {
      machine.autoSwitch = on;
      if (!on) {
        _stopWarm();
        _stopSearch();
        _preconfirmed = null;
        if (_started) {
          _epoch++;
          _ourSwitch = null;
          _ourSwitchUntil = null;
          final group = _group;
          if (group != null && group.selected.isNotEmpty && group.selected != machine.current) {
            machine.coreSelected(group.selected, isGroup: _itemIsGroup(group, group.selected), now: DateTime.now());
          }
          _apply(machine.recover(after: machine.idleNext));
        }
      }
    }));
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
    _subs.add((_screenEvents ?? HappPlatform.screen).listen((on) {
      if (!on) _stopWarm();
      _apply(machine.onScreen(on: on, now: DateTime.now()));
    }));
    _subs.add(HappCoreLogTap.failures.listen((e) {
      final tag = e.failure.outboundTag;
      if (_trialing || _selector.picking || (!machine.currentIsGroup && tag != null && tag != machine.current)) return;
      _onFailure(e.at, e.failure.host, e.failure.viaProxy);
    }));
    _subs.add(
      _nudges.stream.listen((why) {
        if (_disposed) return;
        _log('nudge: $why');
        onTrouble(after: const Duration(milliseconds: 300));
      }),
    );
    _log('start on [${machine.current ?? '?'}], test ${Uri.tryParse(testUrl)?.host ?? testUrl}, port probe ${fallbackProbe != null ? 'on' : 'off'}');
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
      if (!_disposed && machine.screenOn) unawaited(refreshWarm());
    });
    // Wi-Fi ⇄ mobile data: the route changed, the server in use is probed at once
    if (_onMobileData != null) {
      _networkTimer = Timer.periodic(const Duration(seconds: 15), (_) => unawaited(_checkNetwork()));
    } else {
      _listeners.add(ref.listen<AsyncValue<bool>>(happOnMobileDataProvider, (before, after) {
        if (before?.hasValue == true && after.hasValue && before?.valueOrNull != after.valueOrNull) onTrouble();
      }));
    }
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
    if (_disposed || _warming || group == null || _racing > 0 || !_started || !machine.screenOn ||
        !machine.autoSwitch || !happInForeground || ref.read(happTrafficSavingProvider)) {
        return;
      }
    _warming = true;
    final cancel = _warmCancel = Completer<void>();
    try {
      final now = DateTime.now();
      final geminiMode = ref.read(HappifyPrefs.geminiMode);
      final tags = [
        for (final t in happFailoverPool(group.items, current: machine.current))
          if (!machine.isBad(t, now)) t,
      ];
      final blocked = geminiMode
          ? happGeminiPools(ref.read(happGeminiCache), profileId, tags, now).blocked
          : const <String>{};
      final eligible = tags.where((tag) => !blocked.contains(tag)).toList();
      if (eligible.isEmpty) return;
      final batch = [for (var i = 0; i < 6 && i < eligible.length; i++) eligible[(_warmOffset + i) % eligible.length]];
      _warmOffset = (_warmOffset + batch.length) % eligible.length;
      final delays = await _probeMany(batch, cancel: cancel);
      // a round a race called off is partial: what it measured is kept by the rows, not as the list
      if (!_disposed && !cancel.isCompleted) warm.update(delays, DateTime.now());
    } catch (e) {
      loggy.debug('failover: background check failed: $e');
    } finally {
      _warming = false;
    }
  }

  /// One line to the log and to «Журнал проверки».
  void _log(String m) {
    loggy.info('failover: $m');
    HappCheckLog.add('failover', m);
  }

  void _note(HappCheckNote? note) {
    if (_disposed) return;
    final n = ref.read(happCheckNoteProvider.notifier);
    if (n.state != note) n.state = note;
  }

  void _record(String tag, int? ms) {
    if (_disposed) return;
    happRecordProbe(ref.read(happProbeStore.notifier), profileId, tag, ms);
  }

  void dispose() {
    _disposed = true;
    _stopWarm();
    _stopSearch();
    _timer?.cancel();
    _offUserTimer?.cancel();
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
      final step = machine.start(
        current: selected,
        currentIsGroup: _itemIsGroup(group, selected),
        preferred: saved,
        preferredIsGroup: saved == null ? null : _itemIsGroup(group, saved),
        restoreFromGroup: ref.read(HappifyPrefs.rememberLastServer),
      );
      if (step.switchTo != null) {
        _log("the core came up on the group [$selected], not the user's choice: back to [${step.switchTo}]");
      }
      _apply(step);
      return;
    }
    if (_trialing) return;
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
    _epoch++;
    _preconfirmed = null;
    _stopSearch();
    _apply(machine.coreSelected(selected, isGroup: _itemIsGroup(group, selected), now: DateTime.now()));
    // build-114: whether the user's own server is to come back is decided a moment later, once a
    // pick of theirs that this report may belong to has arrived (it comes just after the core's)
    _offUserTimer?.cancel();
    final epoch = _epoch;
    _offUserTimer = Timer(happOffUserSettle, () => _checkOffUser(selected, epoch));
  }

  Timer? _offUserTimer;

  /// Build-114: the core still has [selected], not the user's server, [happOffUserSettle] after it
  /// reported it, and the user picked nothing meanwhile: their fresh pick is put back (something
  /// else moved it), or — a group they never picked (the subscription's default after a reload) —
  /// their server of this subscription.
  void _checkOffUser(String selected, int epoch) {
    final group = _group;
    if (_disposed || group == null || epoch != _epoch || _busy || _trialing) return;
    if (machine.current != selected || group.selected != selected || HappSwitchActivity.busy) return;
    final now = DateTime.now();
    final again = machine.reassertPick(now: now);
    if (again != null) {
      _log("[$selected] selected by something else seconds after the user picked [${again.switchTo}]: the user's pick put back");
      _apply(again);
      return;
    }
    if (!_itemIsGroup(group, selected) || !machine.autoSwitch || !ref.read(HappifyPrefs.rememberLastServer)) return;
    if (machine.preferred == selected) return;
    final saved = _savedChoice(group);
    if (saved == null || saved == selected || _itemIsGroup(group, saved)) return;
    _log('the core is on the group [$selected], which the user did not pick: back to their [$saved]');
    _apply(machine.backToUser(saved));
  }

  void _onUserPick(HappUserPick pick) {
    if (_disposed) return;
    final group = _group;
    if (pick.groupTag != (group?.tag ?? happMainSelectorTag)) return;
    loggy.debug('failover: manual selection');
    // the user's server now, even the one this runtime had moved to: kept, nothing to return to
    _ourSwitch = null;
    _ourSwitchUntil = null;
    _epoch++;
    _intent = _selector.revision;
    _preconfirmed = null;
    _stopSearch();
    burst.clear();
    final isGroup = group == null ? _isGroupTag(pick.outboundTag) : _itemIsGroup(group, pick.outboundTag);
    if (!_started) {
      // before the first list: it is the server to start with
      machine.preferred = pick.outboundTag;
      machine.preferredIsGroup = isGroup;
      return;
    }
    _log('manual hold: ${machine.timing.userHold.inSeconds} s, never switched away by itself meanwhile');
    _apply(machine.userSelected(pick.outboundTag, isGroup: isGroup, now: DateTime.now()));
  }

  /// The apps' failed connections through the tunnel lately (build-112), for [happJudgeProbe].
  final _recentFailures = <({DateTime at, String host})>[];

  bool _realTrafficFailing(DateTime now) {
    _recentFailures.removeWhere((f) => now.difference(f.at) > const Duration(seconds: 60));
    return _recentFailures.length >= 3 && _recentFailures.map((f) => f.host).toSet().length >= 2;
  }

  void _onFailure(DateTime at, String? host, bool viaProxy) {
    if (_disposed || !viaProxy || host == null) return;
    _recentFailures.add((at: at, host: host));
    if (_recentFailures.length > 50) _recentFailures.removeAt(0);
    if (burst.add(at, host)) {
      loggy.debug('failover: a burst of failed connections');
      _apply(machine.onPassiveSignal(now: at));
    }
  }

  /// Does what [step] says: schedules the next probe, starts the checks, switches.
  void _apply(HappFailoverStep? step, {void Function()? onConfirmed}) {
    if (step == null || _disposed) return;
    // what was in use before this step: a switch the core refuses goes back to it
    final previous = _inUse;
    final previousIsGroup = _inUseIsGroup;
    if (previous != machine.current) {
      _recentFailures.clear();
      burst.clear();
      _unavailableStreak = 0;
    }
    _inUse = machine.current;
    _inUseIsGroup = machine.currentIsGroup;
    _publish();
    _timer?.cancel();
    _timer = null;
    final probeIn = step.probeIn;
    if (probeIn != null) _timer = Timer(probeIn, () => unawaited(_probe()));
    if (step.switchTo case final to?) {
      unawaited(_select(to, returning: step.returning, previous: previous, previousIsGroup: previousIsGroup,
          onConfirmed: onConfirmed));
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
          ru: ('Нет интернета', 'Не ответили ни сервер, ни сайты напрямую (ya.ru, vk.com), ни другие серверы. Сервер не меняю — проверю снова через 30 с'),
          en: ('No internet', 'The VPN is on, but the internet does not answer without it either. The server stays'),
        ),
      );
    }
  }

  Future<void> _probe() async {
    final group = _group;
    if (_disposed || group == null) return;
    if (_busy || _selector.picking) {
      // another check is under way: this probe comes a moment later (its own step replaces this)
      _timer?.cancel();
      _timer = Timer(busyRetry, () => unawaited(_probe()));
      return;
    }
    final token = _enter();
    _intent = _selector.revision;
    final epoch = _epoch;
    HappFailoverStep? step;
    var unavailable = false;
    try {
      final current = machine.current ?? group.selected;
      // build-112: the API (the outbound itself) and the local port (the apps' real path) at once
      final portF = _portProbe();
      var apiAnswered = true;
      int? apiDelay;
      try {
        // a recheck after a miss waits longer: a tunnel busy with a big download can answer a probe
        // slowly, and three quick misses would switch away and cut that download (build-42)
        apiDelay = await api.delay(group.tag, url: testUrl, timeout: happProbeTimeout(machine.fails));
        _unavailableStreak = 0;
      } on HappClashUnavailable catch (e) {
        // the core's API did not answer (restarting, or a key it was not started with)
        apiAnswered = false;
        _unavailableStreak++;
        if (_unavailableStreak == 1 || _unavailableStreak % 10 == 0) {
          loggy.warning("failover: the core's API does not answer ($e), ${_unavailableStreak}x");
          HappCheckLog.add('failover', 'core API does not answer ($e), ${_unavailableStreak}x');
        }
      }
      final viaPort = await portF;
      if (!_valid(epoch) || current != machine.current) {
        _leave(token);
        if (!_disposed && epoch == _epoch) _apply(machine.recover(after: busyRetry));
        return;
      }
      final now = DateTime.now();
      if (viaPort == true) path.onPortOk();
      var judged = happJudgeProbe(
        apiAnswered: apiAnswered,
        apiDelay: apiDelay,
        viaPort: viaPort,
        portDistrusted: path.distrusted(now),
        realTrafficFailing: _realTrafficFailing(now),
      );
      final mismatch = apiAnswered && (apiDelay ?? 0) > 0 && viaPort == false && judged.outcome == HappProbeOutcome.ok;
      final firstMismatch = mismatch && !_mismatch;
      _mismatch = mismatch;
      if (firstMismatch) {
        _log("[$current] answers the core API (${apiDelay}ms), the local port did not; the apps' traffic shows no failures — kept");
      }
      if (judged.pathOnly) {
        if (path.onPathOnly(current, now)) {
          // the second server with the same picture: the phone's path, not the servers
          _log('port path fails on several servers while the API passes: local DNS/routing problem, port not trusted for 10 min');
          _note((
            ru: 'Серверы отвечают, но трафик через VPN не идёт — похоже на DNS/сеть, сервер не меняю',
            en: 'Servers answer, but traffic does not pass — looks like DNS/network, the server stays',
          ));
          judged = (outcome: HappProbeOutcome.ok, pathOnly: false);
        } else {
          _log('[$current] answers the core API (${apiDelay}ms) but NOT through the local port: counted as dead');
        }
      } else if (viaPort == true && !path.distrusted(now)) {
        _note(null);
      }
      int? delay;
      switch (judged.outcome) {
        case HappProbeOutcome.unknown:
          unavailable = true;
        case HappProbeOutcome.ok:
          delay = (apiDelay ?? 0) > 0 ? apiDelay : _lastPortMs;
        case HappProbeOutcome.dead:
          delay = null;
      }
      final line = 'probe [$current]: api=${apiAnswered ? (apiDelay ?? 'fail') : 'unavailable'} port=${viaPort ?? '-'} → ${judged.outcome.name} (fails ${machine.fails})';
      if (judged.outcome != HappProbeOutcome.ok || _lastOutcome != HappProbeOutcome.ok) _log(line);
      _lastOutcome = judged.outcome;
      if (!unavailable && _valid(epoch) && current == machine.current) _record(current, delay);
      if (!unavailable && _valid(epoch)) {
        // the first miss: the candidates are made fresh meanwhile, so a switch needs no full probe
        if (backgroundChecks && machine.screenOn && delay == null && machine.fails == 0 && warm.due(DateTime.now(), every: const Duration(seconds: 90))) {
          unawaited(refreshWarm());
        }
        final probed = machine.onProbe(ok: delay != null, now: DateTime.now());
        if (delay == null && machine.userHeld(DateTime.now())) {
          _log('[$current] no answer, but the user picked it moments ago: kept until ${machine.userHoldUntil!.toIso8601String().substring(11, 19)}');
        }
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
          if (_valid(epoch)) {
            step = machine.onPreferredProbe(ok: prefDelay != null, now: DateTime.now()) ?? probed;
          }
        }
      }
    } catch (e, st) {
      loggy.warning('failover: probe failed', e, st);
    }
    _leave(token);
    if (_disposed) return;
    if (epoch == _epoch && !_valid(epoch)) {
      _apply(machine.recover(after: busyRetry));
      return;
    }
    if (step != null && epoch == _epoch) {
      _apply(step);
    } else if (epoch == _epoch && (unavailable || step == null)) {
      // nothing learnt: tried again later, the screen on or off (build-111: with the screen off it
      // used to stop here for good)
      _timer?.cancel();
      _timer = Timer(machine.idleNext, () => unawaited(_probe()));
    }
  }

  /// Build-112: the internet without the VPN, every way at once; the first «yes» settles it:
  /// the core's own direct way out (protected from the tunnel, works with «Блокировать соединения
  /// без VPN»), and the phone's own networks asked directly by Android (bound to them, never
  /// through the tunnel) — sites reachable from Russia first. Before, two URLs through the core only
  /// within 3 s: one of them Google's, throttled on Russian mobile networks, so «нет интернета»
  /// came up while the internet was fine and the switch never happened.
  Future<({bool ok, String detail})> _directWorks() {
    final done = Completer<({bool ok, String detail})>();
    final tries = <Future<void>>[];
    void yes(String how) {
      if (!done.isCompleted) done.complete((ok: true, detail: how));
    }

    for (final url in happDirectUrls(testUrl)) {
      tries.add(() async {
        try {
          if (await api.delay(happCoreDirectTag, url: url) != null) yes('core direct $url');
        } on HappClashUnavailable {
          if (await _directFromApp(url)) yes('app $url');
        } catch (_) {}
      }());
    }
    tries.add(() async {
      try {
        final r = await (_directProbe ?? HappPlatform.directProbe)(happDirectUrls(testUrl), timeout: happDirectTimeout);
        if (r == null) return;
        if (r.ok) {
          yes('phone network ${r.detail}');
        } else if (r.validated) {
          // Android itself checked the network and found the internet there
          yes('Android validated the network (${r.networks})');
        }
      } catch (_) {}
    }());
    unawaited(
      Future.wait(tries).then((_) {
        if (!done.isCompleted) done.complete((ok: false, detail: 'no direct answer (${tries.length} ways)'));
      }),
    );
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

  /// Build-114: a candidate that answered the race moments ago (the switch takes it at once).
  ({String tag, DateTime at})? _preconfirmed;

  /// The server in use is down (two misses): is it the server or the internet? Build-114: the
  /// direct check and a race of the best candidates run AT ONCE; the first candidate that answers
  /// settles it (the internet works, and that is where to go) — the direct check never holds a
  /// switch up. Before, the direct check (up to 5 s + 1.5 s) ran first, then 6 more servers (5 s).
  Future<void> _checkDirect() async {
    if (_disposed) return;
    final token = _enter();
    final epoch = _epoch;
    final sw = Stopwatch()..start();
    var ok = false;
    var detail = '';
    String? winner;
    var apiDown = false;
    try {
      final order = _candidateOrder(DateTime.now());
      _log('dead confirmed on [${machine.current}]; direct check + race of ${order.take(happRaceBatch * 2).length} candidates');
      final decided = Completer<void>();
      // build-114: the race is called off once the decision is made without it (the direct check
      // said yes first, or the decision timed out): its probes never overlap the search that follows
      final stopRace = _searchStop = Completer<void>();
      final directF = _directWorks().then((r) {
        ok = r.ok;
        detail = r.detail;
        if (r.ok && !decided.isCompleted) decided.complete();
      }).catchError((Object _) {});
      final raceF = _race(
            order.take(happRaceBatch * 2).toList(),
            budget: happRaceTimeout * 2 + const Duration(milliseconds: 500),
            stop: stopRace.future,
          )
          .then((r) {
            winner = r.winner;
            apiDown = r.apiDown;
            if (r.winner != null && !decided.isCompleted) decided.complete();
          })
          .catchError((Object _) {});
      // the first «yes», or both done
      // never longer than [happDecideMax]: a direct check that hangs decides nothing
      await Future.any<void>([
        decided.future,
        stopRace.future,
        Future.wait([directF, raceF]),
      ]).timeout(happDecideMax, onTimeout: () {});
      if (identical(_searchStop, stopRace)) _searchStop = null;
      if (winner == null && !stopRace.isCompleted) {
        stopRace.complete();
        // the race lets go of its probes at once; its answer (if any) is not waited for
        if (ok) _log('direct check answered first: the candidate race called off');
      }
    } catch (e, st) {
      loggy.warning('failover: direct check failed', e, st);
    }
    _leave(token);
    if (_disposed || epoch != _epoch) return;
    if (!_valid(epoch)) {
      _apply(machine.recover(after: busyRetry));
      return;
    }
    final w = winner;
    if (w != null) _preconfirmed = (tag: w, at: DateTime.now());
    // build-114: the API not answering for the candidates says nothing about the internet: the
    // search goes on (it tries candidates by switching) rather than «нет интернета»
    final decision = happDirectDecision(directOk: ok, serversAnswering: w != null ? 1 : 0) || (apiDown && fallbackProbe != null);
    _log(
      '[${machine.current}] dead; ${sw.elapsedMilliseconds} ms: '
      '${w != null ? 'candidate [$w] answers' : ok ? 'internet without VPN works ($detail)' : apiDown ? 'core API not answering for candidates' : 'no candidate, no direct answer ($detail)'}'
      ' → ${decision ? 'switching' : 'no internet, the server stays'}',
    );
    if (!decision) {
      _note((
        ru: 'Нет интернета: не ответили ни сервер, ни сайты напрямую, ни другие серверы — сервер не меняю',
        en: 'No internet: neither the server, the sites directly nor other servers answered — the server stays',
      ));
    }
    _apply(machine.onDirect(ok: decision, now: DateTime.now()));
  }

  /// Build-114: the servers to move to, best first: in the Gemini mode the Gemini-OK ones first
  /// and never a blocked one; then by the newest measurement the list shows (or the background
  /// round), fastest first; the unmeasured after; the ones marked bad (failed minutes ago) last —
  /// a stale mark never leaves nothing to try.
  List<String> _candidateOrder(DateTime now) {
    final group = _group;
    final current = machine.current;
    if (group == null) return const [];
    final geminiMode = ref.read(HappifyPrefs.geminiMode);
    // build-114: never a group (lowest, balance, a subscription's own auto-select) the user did not pick
    final tags = happFailoverPool(group.items, current: current);
    final pools = happGeminiPools(ref.read(happGeminiCache), profileId, tags, now);
    final measures = _rowMeasures(group, now);
    final warmDelays = warm.fresh(now, exclude: {?current});
    return happCandidateOrder(
      tags: tags,
      ms: {
        for (final t in tags) t: (measures[t]?.ms ?? 0) > 0 ? measures[t]!.ms : warmDelays[t],
      },
      dead: {
        for (final t in tags)
          if ((measures[t]?.ms ?? 0) < 0 && measures[t] != null) t,
      },
      bad: {for (final t in tags) if (machine.isBad(t, now)) t},
      gemini: geminiMode ? pools.gemini : const {},
      blocked: geminiMode ? pools.blocked : const {},
    );
  }

  /// Build-114: [order] probed through the core in batches of [happRaceBatch] at once
  /// ([happRaceTimeout] each); the first that answers wins and the rest of its batch is called off.
  /// [apiDown]: the core's API answered none of them at all.
  /// [stop]: called off from outside — the probes under way are dropped at once, no new batch.
  Future<({String? winner, bool apiDown})> _race(List<String> order, {required Duration budget, Future<void>? stop}) async {
    final sw = Stopwatch()..start();
    var answeredApi = false;
    var asked = 0;
    var stopped = false;
    Completer<void>? batchCancel;
    Completer<String?>? batchWon;
    unawaited(
      stop?.then((_) {
        stopped = true;
        final c = batchCancel;
        if (c != null && !c.isCompleted) c.complete();
        final w = batchWon;
        if (w != null && !w.isCompleted) w.complete(null);
      }),
    );
    // build-114: one search's probes at a time — the background round lets go while a race runs
    _racing++;
    _stopWarm();
    try {
    for (var i = 0; i < order.length; i += happRaceBatch) {
      if (_disposed || stopped || sw.elapsed >= budget) break;
      final slice = order.sublist(i, i + happRaceBatch > order.length ? order.length : i + happRaceBatch);
      final cancel = batchCancel = Completer<void>();
      final won = batchWon = Completer<String?>();
      var left = slice.length;
      for (final t in slice) {
        asked++;
        unawaited(
          api
              .delay(t, url: testUrl, timeout: happRaceTimeout, cancel: cancel.future)
              .then<void>(
                (d) {
                  answeredApi = true;
                  if (cancel.isCompleted || _disposed) return;
                  _record(t, d);
                  if ((d ?? 0) > 0 && !won.isCompleted) won.complete(t);
                },
                onError: (Object _) {},
              )
              .whenComplete(() {
                if (--left == 0 && !won.isCompleted) won.complete(null);
              }),
        );
      }
      final w = await won.future.timeout(happRaceTimeout + const Duration(seconds: 2), onTimeout: () => null);
      if (!cancel.isCompleted) cancel.complete();
      _log('race ${slice.map(happCleanName).join(', ')} → ${w == null ? (stopped ? 'called off' : 'none') : '[$w] first'} (${sw.elapsedMilliseconds} ms)');
      if (w != null) return (winner: w, apiDown: false);
    }
    return (winner: null, apiDown: !stopped && asked > 0 && !answeredApi);
    } finally {
      _racing--;
    }
  }

  /// Races under way (build-114): the background round waits for them.
  int _racing = 0;
  Completer<void>? _warmCancel;

  void _stopWarm() {
    final c = _warmCancel;
    if (c != null && !c.isCompleted) c.complete();
  }

  Completer<void>? _searchStop;

  void _stopSearch() {
    final stop = _searchStop;
    if (stop != null && !stop.isCompleted) stop.complete();
    _searchStop = null;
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
      if (!_valid(epoch) || !machine.autoSwitch) {
        _leave(token);
        if (!_disposed && epoch == _epoch) _apply(machine.recover(after: busyRetry));
        return;
      }
      final byTag = {for (final d in details) d.tag: d};
      final byName = <String, HappServer>{};
      for (final d in details) {
        byName.putIfAbsent(happCleanName(d.tag), () => d);
      }
      HappServer? detailOf(String tag) => happServerDetail(byTag, byName, tag);
      final now = DateTime.now();
      final servers = <HappFailoverServer>[
        for (final p in group.items)
          if (!happIsGroupItem(p) && p.isVisible)
            (
              tag: p.tag,
              family: happProtocolFamily(
                detailOf(p.tag)?.type ?? p.typeWithoutStatus,
                detailOf(p.tag)?.subtitle ?? p.typeWithoutStatus.toUpperCase(),
              ),
              country:
                  happCountryFromName(p.tagDisplay.isEmpty ? p.tag : p.tagDisplay) ??
                  (p.ipinfo.countryCode.isEmpty ? null : p.ipinfo.countryCode.toUpperCase()),
            ),
      ];
      // режим «Gemini»: a server Google said no to is never a candidate; the Gemini ones go first
      final geminiMode = ref.read(HappifyPrefs.geminiMode);
      final pools = happGeminiPools(ref.read(happGeminiCache), profileId, [for (final sv in servers) sv.tag], now);
      final order = _candidateOrder(now);
      final sw = Stopwatch()..start();
      // build-114, 1: the candidate the race confirmed a moment ago — taken at once, no re-probe
      final pre = _preconfirmed;
      _preconfirmed = null;
      if (pre != null && pre.tag != current && now.difference(pre.at) < happPreconfirmedFor && order.contains(pre.tag)) {
        choice = (tag: pre.tag, protocolFallback: false);
        _log('[$current] down → [${pre.tag}] (answered ${now.difference(pre.at).inMilliseconds} ms ago)');
      } else {
        // 2: the candidates raced, four at a time, 3 s each, the first answer wins (≤ ~15 s)
        _log('[$current] down; racing ${order.length} candidates (gemini mode: $geminiMode, blocked ${pools.blocked.length}): ${order.take(6).map(happCleanName).join(', ')}');
        final stop = _searchStop = Completer<void>();
        final r = await _race(order, budget: happPickBudget, stop: stop.future);
        if (identical(stop, _searchStop)) _stopSearch();
        if (r.winner != null) choice = (tag: r.winner!, protocolFallback: false);
      }
      // 3: the core's API confirmed none: the best few tried for real — selected and probed through
      // the local port (the apps' own path)
      if (choice == null && _valid(epoch) && machine.autoSwitch && fallbackProbe != null && order.isNotEmpty) {
        final measures = _rowMeasures(group, DateTime.now());
        final trial = await _trialOrder(order, [for (final t in order) if ((measures[t]?.ms ?? 0) > 0) t], details: byTag);
        _log('no candidate answered the core API; trying by switching: ${trial.take(happTrialMax).map(happCleanName).join(', ')}');
        final picked = await _trialBySwitching(group.tag, current, trial.take(happTrialMax).toList(), epoch);
        if (picked != null) choice = (tag: picked, protocolFallback: false);
      }
      final c = choice;
      if (c != null) {
        geminiFallback = geminiMode && pools.gemini.isNotEmpty && !pools.gemini.contains(c.tag);
      }
      _log('search took ${sw.elapsedMilliseconds} ms → ${c?.tag ?? 'nothing'}');
      done = true;
    } catch (e, st) {
      loggy.warning('failover: looking for a replacement failed', e, st);
    }
    _leave(token);
    // the user picked a server meanwhile: theirs stays
    if (_disposed || epoch != _epoch || machine.current != current) return;
    if (!_valid(epoch) || !machine.autoSwitch) {
      _apply(machine.recover(after: busyRetry));
      return;
    }
    _log('[$current] is down, moving to [${choice?.tag}] (another protocol: ${choice?.protocolFallback})');
    if (choice == null) {
      _note((
        ru: 'Сервер не отвечает, рабочих замен не нашёл — проверю снова через 30 с',
        en: 'Server not answering, found no working replacement — checking again in 30 s',
      ));
    } else {
      _note(null);
    }
    final picked = done ? choice : null;
    _apply(machine.onReplacement(picked?.tag, now: DateTime.now()), onConfirmed: picked == null
        ? null
        : () => _notifyReplacement(current, picked, geminiFallback));
  }

  void _notifyReplacement(String current, ({String tag, bool protocolFallback}) choice, bool geminiFallback) {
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

  /// Each server's newest measurement, from the same data the rows show (build-112).
  Map<String, HappMeasure?> _rowMeasures(OutboundGroup group, DateTime now) => happMeasuresOf(
    group.items,
    profileId: profileId,
    gemini: ref.read(happGeminiCache),
    probes: ref.read(happProbeStore),
    now: now,
  );

  /// The order of the switch-and-probe trial: alive by the list, then a TCP connection to the
  /// address (UDP protocols cannot be told that way: after those), then the rest.
  Future<List<String>> _trialOrder(List<String> toTest, List<String> rowAlive, {required Map<String, HappServer> details}) async {
    final rest = [for (final t in toTest) if (!rowAlive.contains(t)) t];
    final tcp = <String, int>{};
    await Future.wait([
      for (final t in rest)
        if (details[t] case HappServer(:final host?, :final port?) when !happIsUdpOnly(details[t]!.type))
          happTcpReach(host, port).then((ms) {
            if (ms != null) tcp[t] = ms;
          }),
    ]);
    final byTcp = tcp.keys.toList()..sort((a, b) => tcp[a]!.compareTo(tcp[b]!));
    if (tcp.isNotEmpty) _log('TCP to the address answered: ${byTcp.take(5).map((t) => '${happCleanName(t)} ${tcp[t]}ms').join(', ')}');
    return [
      ...rowAlive.where(toTest.contains),
      ...byTcp,
      for (final t in rest)
        if (!tcp.containsKey(t)) t,
    ];
  }

  /// Selects each of [order] in turn and probes it through the local port; the first that answers
  /// is kept (null: none did, [current] is selected back).
  Future<String?> _trialBySwitching(String groupTag, String current, List<String> order, int epoch) async {
    final repo = ref.read(proxyRepositoryProvider);
    var moved = false;
    // build-114: the core reporting a trial selection is not «another part of the app moved it»
    // (that used to make the search end silently with the machine on a trial server)
    _trialing = true;
    try {
    for (final tag in order) {
      if (!_valid(epoch)) return null;
      _ourSwitch = tag;
      _ourSwitchUntil = DateTime.now().add(ownSwitchGrace);
      bool ok;
      try {
        ok = await _selector.automatic(_intent, () => _valid(epoch),
          () async => (await repo.selectProxy(groupTag, tag).run()).isRight());
      } catch (_) {
        ok = false;
      }
      if (!ok) {
        _log('trial: the core refused to select [$tag]');
        continue;
      }
      moved = true;
      await Future<void>.delayed(trialSettle);
      if (!_valid(epoch)) return null;
      final viaPort = await _portProbe().timeout(happTrialProbeTimeout, onTimeout: () => null);
      if (!_valid(epoch)) return null;
      _log('trial: [$tag] through the local port → ${viaPort ?? 'unknown'}');
      if (viaPort != null) _record(tag, viaPort ? _lastPortMs : null);
      if (viaPort == true) return tag;
    }
    if (moved && !_disposed && epoch == _epoch) {
      _ourSwitch = current;
      _ourSwitchUntil = DateTime.now().add(ownSwitchGrace);
      try {
        await _selector.automatic(_intent, () => _valid(epoch),
          () async => (await repo.selectProxy(groupTag, current).run()).isRight());
      } catch (_) {}
      _log('trial: nothing answered, [$current] selected back');
    }
    return null;
    } finally {
      _trialing = false;
    }
  }

  /// A switch-and-probe trial is under way (build-114): the core's reports are the trial's own.
  bool _trialing = false;

  /// A probe of each of [tags], six at a time.
  Future<Map<String, int?>> _probeMany(List<String> tags, {Completer<void>? cancel}) async {
    final out = <String, int?>{};
    var next = 0;
    bool off() => _disposed || (cancel?.isCompleted ?? false);
    Future<void> worker() async {
      while (next < tags.length && !off()) {
        final tag = tags[next++];
        int? d;
        try {
          d = await api.delay(tag, url: testUrl, cancel: cancel?.future);
        } on HappClashUnavailable {
          d = null;
        }
        // a probe dropped by the call-off says nothing about the server
        if (off()) return;
        out[tag] = d;
        _record(tag, d);
      }
    }

    await Future.wait([for (var i = 0; i < 6; i++) worker()]);
    return out;
  }

  /// Whether the core reports [tag] selected within [happSelectVerify].
  Future<bool> _reported(String tag) async {
    final until = DateTime.now().add(happSelectVerify);
    var waited = Duration.zero;
    while (!_disposed) {
      if (_group?.selected == tag) return true;
      if (waited >= happSelectVerify || DateTime.now().isAfter(until)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      waited += const Duration(milliseconds: 100);
    }
    return false;
  }

  /// Selects [tag], which [machine] already holds as current; [previous] was in use before.
  Future<void> _select(String tag, {required bool returning, required String? previous, required bool previousIsGroup, void Function()? onConfirmed}) async {
    final group = _group;
    if (_disposed || group == null) return;
    _ourSwitch = tag;
    _ourSwitchUntil = DateTime.now().add(ownSwitchGrace);
    final epoch = _epoch;
    final intent = _intent;
    loggy.info('failover: selecting [$tag]${returning ? " (back to the user's server)" : ''}');
    // straight to the core: never through changeProxy, which is the user's pick; the selector
    // closes the old connections itself (interrupt_exist_connections), so the traffic moves at once
    final repo = ref.read(proxyRepositoryProvider);
    Future<bool> once() async {
      try {
        return await _selector.automatic(intent, () => _valid(epoch) && machine.current == tag,
          () async => (await repo.selectProxy(group.tag, tag).run()).isRight());
      } catch (e, st) {
        loggy.warning('failover: selecting [$tag] failed', e, st);
        return false;
      }
    }

    // build-114: the selection is checked to have taken (the core reports it), and asked once more
    // when it did not — a lost call used to leave the dead server in use with the machine thinking
    // it had moved
    var ok = await once();
    var applied = ok && await _reported(tag);
    if (ok && !applied && _valid(epoch) && machine.current == tag) {
      _log('select [$tag]: the core still reports [${_group?.selected}] — asking again');
      ok = await once();
      applied = ok && await _reported(tag);
    }
    _log('select [$tag] → ${!ok ? 'REFUSED by the core' : applied ? 'applied' : 'ok, not reported yet'}');
    if (!_valid(epoch) || intent != _selector.revision || machine.current != tag) return;
    if (applied && _group?.selected == tag) {
      onConfirmed?.call();
      return;
    }
    if (_ourSwitch != tag) return;
    loggy.warning('failover: switch not confirmed');
    _ourSwitch = null;
    _ourSwitchUntil = null;
    if (previous == null || machine.current != tag) return;
    final observed = _group;
    final actual = observed?.selected ?? previous;
    _apply(machine.switchFailed(previous: actual,
        previousIsGroup: observed == null ? previousIsGroup : _itemIsGroup(observed, actual), now: DateTime.now()));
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

/// A candidate's re-test right before the switch, and each background probe (build-112: 5 s; 3 s
/// cut off Hysteria2/gRPC servers whose first handshake is slow).
const happCandidateTimeout = Duration(seconds: 5);

/// Build-112: the sites the direct check asks (any answer is enough): reachable from Russia on
/// mobile networks first, the user's test URL last.
List<String> happDirectUrls(String testUrl) => [
  'https://ya.ru',
  'https://vk.com',
  'https://www.gosuslugi.ru',
  if (!['https://ya.ru', 'https://vk.com', 'https://www.gosuslugi.ru'].contains(testUrl)) testUrl,
];

/// One direct request (build-112: 5 s; 3 s was too short on a loaded mobile network).
const happDirectTimeout = Duration(seconds: 5);

/// Build-112: whether the failover switches after the server in use failed: the internet without
/// the VPN answered, or — whatever the direct check said — other servers answer through the core.
bool happDirectDecision({required bool directOk, required int serversAnswering}) => directOk || serversAnswering > 0;

/// Candidates tried by switching to them when the core's API confirms none (build-112; build-114: 3).
const happTrialMax = 3;

/// Build-114: candidates probed at once in the race, and each probe's timeout.
const happRaceBatch = 4;
const happRaceTimeout = Duration(seconds: 3);

/// Build-114: the whole race of a search, at most.
const happPickBudget = Duration(seconds: 15);

/// Build-114: a candidate the race confirmed is taken without a re-probe this long.
const happPreconfirmedFor = Duration(seconds: 15);

/// Build-114: how long the «server or internet?» decision may take at most.
const happDecideMax = Duration(seconds: 10);

/// Build-114: a trial's probe through the local port, at most.
const happTrialProbeTimeout = Duration(milliseconds: 3500);

/// Build-114: how long after the core reports another selection the runtime looks whether the
/// user's server is to come back (a pick of theirs arrives just after the core's report).
const happOffUserSettle = Duration(seconds: 2);

/// Build-114: how long the core has to report a selection before it is asked again.
const happSelectVerify = Duration(milliseconds: 1500);

/// Build-114: the order candidates are tried in (pure, tested): in the Gemini mode the [gemini]
/// ones first and the [blocked] ones never; then by [ms] (the newest answer, fastest first), the
/// unmeasured after them, the [dead] by the list after those, and the [bad] (failed minutes ago)
/// last — kept, so a stale mark never leaves nothing to try.
List<String> happCandidateOrder({
  required List<String> tags,
  required Map<String, int?> ms,
  Set<String> dead = const {},
  Set<String> bad = const {},
  Set<String> gemini = const {},
  Set<String> blocked = const {},
}) {
  int rank(String t) {
    if (bad.contains(t)) return 3;
    if ((ms[t] ?? 0) > 0) return 0;
    if (dead.contains(t)) return 2;
    return 1;
  }

  final index = {for (var i = 0; i < tags.length; i++) tags[i]: i};
  final list = [
    for (final t in tags)
      if (!blocked.contains(t)) t,
  ];
  list.sort((a, b) {
    final g = (gemini.contains(a) ? 0 : 1).compareTo(gemini.contains(b) ? 0 : 1);
    if (g != 0) return g;
    final r = rank(a).compareTo(rank(b));
    if (r != 0) return r;
    if (rank(a) == 0) {
      final m = ms[a]!.compareTo(ms[b]!);
      if (m != 0) return m;
    }
    return index[a]!.compareTo(index[b]!);
  });
  return list;
}

/// Build-114: a group, never a failover candidate: lowest, balance, or a subscription's own
/// selector / auto-select / load balancer (the core may not flag those as groups).
bool happIsGroupItem(OutboundInfo p) {
  if (p.isGroup || p.tag == lowestGroupTag || p.tag == balanceGroupTag) return true;
  final t = p.typeWithoutStatus.trim().toLowerCase();
  return const {'selector', 'urltest', 'url-test', 'loadbalance', 'load-balance', 'balancer', 'fallback'}.contains(t);
}

/// Build-114: the servers the failover may move to: real, visible servers other than [current].
List<String> happFailoverPool(Iterable<OutboundInfo> items, {String? current}) => [
  for (final p in items)
    if (!happIsGroupItem(p) && p.isVisible && p.tag != current) p.tag,
];

/// Protocols a TCP connection to the address says nothing about.
bool happIsUdpOnly(String type) {
  final t = type.toLowerCase();
  return t == 'hysteria' || t == 'hysteria2' || t == 'tuic' || t == 'wireguard' || t == 'awg';
}

/// A plain TCP connection to [host]:[port] from the app (outside the tunnel): the time it took, or
/// null when it was refused or timed out.
Future<int?> happTcpReach(String host, int port, {Duration timeout = const Duration(seconds: 2)}) async {
  final watch = Stopwatch()..start();
  try {
    final socket = await Socket.connect(host, port, timeout: timeout);
    socket.destroy();
    final ms = watch.elapsedMilliseconds;
    return ms > 0 ? ms : 1;
  } catch (_) {
    return null;
  }
}
