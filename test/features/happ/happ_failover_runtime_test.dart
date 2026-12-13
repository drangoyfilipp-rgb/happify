import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_server_health.dart';
import 'package:hiddify/features/happ/happ_switch_guard.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
import 'package:hiddify/features/happ/reliability/happ_core_log_tap.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_machine.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_runtime.dart';
import 'package:hiddify/features/happ/reliability/happ_platform.dart';
import 'package:hiddify/features/happ/reliability/happ_user_pick.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/data/proxy_repository.dart';
import 'package:hiddify/features/proxy/model/proxy_failure.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The core's side: the proxy list it streams and the selections it is asked for.
class _Repository implements ProxyRepository {
  final updates = StreamController<Either<ProxyFailure, OutboundGroup?>>.broadcast();
  final selects = <String>[];
  bool selectFails = false;

  /// Build-114: the core reports a selection it took (the failover checks that it did); off where
  /// a test plays the core's reports itself.
  bool echo = true;
  OutboundGroup Function(String selected)? group;

  @override
  Stream<Either<ProxyFailure, OutboundGroup?>> watchProxies() => updates.stream;

  @override
  TaskEither<ProxyFailure, Unit> selectProxy(String groupTag, String outboundTag) {
    selects.add(outboundTag);
    if (selectFails) return TaskEither.left(const ProxyFailure.unexpected());
    final g = group;
    if (echo && g != null) scheduleMicrotask(() => updates.add(right(g(outboundTag))));
    return TaskEither.right(unit);
  }

  @override
  TaskEither<ProxyFailure, Unit> urlTest(String groupTag) => TaskEither.right(unit);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// The core's control API: every probe answers in 100 ms unless [hold] keeps a tag's answer back.
class _Api extends HappClashApi {
  _Api() : super(port: 0, secret: 'test');

  final calls = <String>[];
  final hold = <String, Completer<int?>>{};

  /// The API itself does not answer (build-111 tests).
  bool unavailable = false;

  /// Tags whose probe gets no answer (build-112 tests).
  final dead = <String>{};

  @override
  Future<int?> delay(
    String tag, {
    required String url,
    Duration timeout = const Duration(seconds: 5),
    Future<void>? cancel,
  }) {
    calls.add(tag);
    if (unavailable) return Future.error(const HappClashUnavailable('test'));
    if (dead.contains(tag)) return Future.value();
    final h = hold[tag];
    if (h == null) return Future.value(100);
    // build-114: the servers' probes under way at once, and the ones called off
    final counted = tag != happCoreDirectTag && tag != happMainSelectorTag;
    if (counted) {
      inFlight++;
      if (inFlight > maxInFlight) maxInFlight = inFlight;
    }
    final answer = Completer<int?>();
    h.future.then((v) {
      if (!answer.isCompleted) answer.complete(v);
    }, onError: (Object e) {
      if (!answer.isCompleted) answer.completeError(e);
    });
    var open = true;
    void close() {
      if (!open) return;
      open = false;
      if (counted) inFlight--;
    }

    // as the real API: a call-off closes the request's socket there and then
    cancel?.then((_) {
      if (answer.isCompleted) return;
      cancelled++;
      close();
      answer.completeError(const HappClashUnavailable('cancelled'));
    });
    return answer.future.whenComplete(close);
  }

  int inFlight = 0;
  int maxInFlight = 0;
  int cancelled = 0;

  int count(String tag) => calls.where((t) => t == tag).length;
}

class _Notifications extends InAppNotificationController {
  @override
  void showErrorToast(String message) {}
}

/// The pace before build-110 (a probe a minute, three misses 10 s apart).
const _legacy = HappFailoverTiming(
  periodic: Duration(seconds: 60),
  recheck: Duration(seconds: 10),
  verifySwitch: Duration(seconds: 5),
  failuresToAct: 3,
  passiveMinGap: Duration(seconds: 15),
  screenOnStale: Duration(seconds: 30),
);

const _prague = 'Прага';
const _helsinki = 'Хельсинки';
const _stockholm = 'Стокгольм';

/// Build-114: lowest and balance listed too (the user's subscriptions show them).
var _withGroups = false;

OutboundGroup _group(String selected) => OutboundGroup(
  tag: happMainSelectorTag,
  selected: selected,
  items: [
    if (_withGroups) ...[
      OutboundInfo(tag: 'lowest', type: 'urltest', isGroup: true, isVisible: true, urlTestDelay: 20),
      OutboundInfo(tag: 'balance', type: 'loadbalance', isGroup: true, isVisible: true, urlTestDelay: 20),
    ],
    for (final tag in [_prague, _helsinki, _stockholm]) OutboundInfo(tag: tag, isVisible: true, urlTestDelay: 100),
  ],
);

void main() {
  late _Repository repository;
  late _Api api;
  late ProviderContainer container;
  late HappFailoverRuntime runtime;
  late StreamController<bool> screen;

  /// Connected with [selected] in the core and [saved] the user's last pick in this profile.
  Future<void> connect(
    WidgetTester tester, {
    required String selected,
    String? saved,
    bool screenOn = true,
    bool fast = false,
    bool groups = false,
    Future<bool?> Function()? port,
    void Function(_Api api)? setUp,
    Future<HappDirectProbe?> Function(List<String> urls, {Duration timeout})? direct,
  }) async {
    _withGroups = groups;
    SharedPreferences.setMockInitialValues({
      'haptic_feedback': false,
      if (saved != null) happLastServerKey('p'): saved,
    });
    repository = _Repository()..group = _group;
    api = _Api();
    setUp?.call(api);
    screen = StreamController<bool>.broadcast();
    container = ProviderContainer(
      overrides: [
        serviceRunningProvider.overrideWithValue(true),
        proxyRepositoryProvider.overrideWithValue(repository),
        inAppNotificationControllerProvider.overrideWithValue(_Notifications()),
        translationsProvider.overrideWith((ref) => AppLocale.en.build()),
      ],
    );
    addTearDown(screen.close);
    await tester.runAsync(() => container.read(sharedPreferencesProvider.future));
    await tester.runAsync(() => container.read(translationsProvider.future));
    final provider = Provider<HappFailoverRuntime>((ref) {
      final r = HappFailoverRuntime(
        ref,
        profileId: 'p',
        api: api,
        testUrl: 'https://test/204',
        screenEvents: screen.stream,
        isScreenOn: () async => screenOn,
        // the logic tests below keep the build-105 pace they were written for; [fast]: build-110's
        timing: fast ? const HappFailoverTiming() : _legacy,
        // counted probes only: the background round has its own test
        backgroundChecks: fast,
        onMobileData: () async => false,
        fallbackProbe: port,
        directProbe: direct ?? (urls, {timeout = Duration.zero}) async => null,
      );
      ref.onDispose(r.dispose);
      return r;
    });
    runtime = container.read(provider);
    runtime.start();
    await tester.pump();
    repository.updates.add(right(_group(selected)));
    await tester.pump();
    await tester.pump();
  }

  /// Disconnected: the runtime and its timers are gone.
  Future<void> disconnect(WidgetTester tester) async {
    container.dispose();
    await tester.pump(const Duration(minutes: 1));
  }

  /// The core reports [selected] now.
  Future<void> core(WidgetTester tester, String selected) async {
    repository.updates.add(right(_group(selected)));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('the core echoing the old server during its own switch is not a choice', (tester) async {
    await connect(tester, selected: _helsinki, saved: _prague);
    repository.echo = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 60));
    expect(repository.selects, [_prague]);
    // the core keeps reporting Хельсинки for a few seconds
    await core(tester, _helsinki);
    await tester.pump(const Duration(seconds: 2));
    await core(tester, _helsinki);
    expect(runtime.machine.current, _prague);
    expect(runtime.machine.preferred, _prague);
    expect(runtime.machine.onPreferred, isTrue);
    // build-114: the core did not report the switch within 1.5 s: asked once more, no more
    expect(repository.selects, [_prague, _prague], reason: 'nothing selected again');
    await core(tester, _prague);
    expect(runtime.machine.current, _prague);
    // later, once the switch was taken, another part of the app moves it: in use, not the user's
    await tester.pump(const Duration(seconds: 20));
    await core(tester, _stockholm);
    expect(runtime.machine.current, _stockholm);
    expect(runtime.machine.preferred, _prague);
    await disconnect(tester);
  });

  testWidgets('a switch the core refuses leaves the old server in use', (tester) async {
    await connect(tester, selected: _helsinki, saved: _prague);
    repository.selectFails = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 60));
    expect(repository.selects, [_prague]);
    expect(runtime.machine.current, _helsinki, reason: 'rolled back');
    expect(runtime.machine.preferred, _prague);
    expect(runtime.machine.level, HappLiveness.warn);
    expect(runtime.probeScheduled, isTrue);
    await disconnect(tester);
  });

  testWidgets("a tap on the server the failover chose makes it the user's: no return", (tester) async {
    await connect(tester, selected: _helsinki, saved: _prague);
    container.listen(proxiesOverviewNotifierProvider, (_, _) {});
    await tester.pump();
    final picks = <HappUserPick?>[];
    container.listen(happUserPickProvider, (_, pick) => picks.add(pick));
    // the core's selection does not change: only the signal says it was the user
    expect(await container.read(proxiesOverviewNotifierProvider.notifier).changeProxy(happMainSelectorTag, _helsinki), isTrue);
    await tester.pump();
    expect(picks.single?.outboundTag, _helsinki);
    expect(runtime.machine.preferred, _helsinki);
    expect(runtime.machine.autoSince, isNull);
    // Прага answers every probe, and stays alone
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 60));
    }
    expect(repository.selects, [_helsinki], reason: 'only the tap');
    expect(api.count(_prague), 0, reason: 'nothing to return to');
    expect(runtime.machine.current, _helsinki);
    await disconnect(tester);
  });

  testWidgets('manual intent cancels the old candidate race and verifies the pick without waiting on the old direct request', (tester) async {
    await connect(tester, selected: _prague);
    final direct = api.hold[happCoreDirectTag] = Completer<int?>();
    api.hold[happMainSelectorTag] = Completer<int?>()..complete(null);
    // build-114: the candidates race beside the direct check; here they hang too, so the check runs on
    api.hold[_helsinki] = Completer<int?>();
    api.hold[_stockholm] = Completer<int?>();
    // three failed probes, then the internet is checked without the tunnel: that check hangs
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 10));
    expect(
      api.count(happCoreDirectTag),
      happDirectUrls('https://test/204').length,
      reason: "the core's direct outbound, by its real tag, every direct site at once (build-112: ya.ru, vk.com, gosuslugi.ru, the test URL)",
    );
    expect(api.calls, isNot(contains('direct')));
    // the user picks a server meanwhile: its check is due in 5 s, while the direct check still runs
    api.hold.remove(happMainSelectorTag);
    container.read(happUserPickProvider.notifier).state = HappUserPick(happMainSelectorTag, _stockholm);
    await tester.pump();
    final probes = api.count(happMainSelectorTag);
    await tester.pump(const Duration(seconds: 5));
    expect(api.count(happMainSelectorTag), probes + 1, reason: 'new pick is checked on time');
    expect(runtime.probeScheduled, isTrue);
    expect(runtime.machine.preferred, _stockholm);
    expect(repository.selects, isEmpty);
    direct.complete(null);
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(api.count(happMainSelectorTag), probes + 1);
    expect(runtime.machine.level, HappLiveness.ok);
    expect(runtime.machine.preferred, _stockholm);
    await disconnect(tester);
  });

  testWidgets('build-111: screen off — still probed every minute, the screen on brings an early probe', (tester) async {
    await connect(tester, selected: _prague, screenOn: false);
    // the probe after connecting
    await tester.pump(const Duration(seconds: 5));
    expect(api.count(happMainSelectorTag), 1);
    expect(runtime.machine.level, HappLiveness.ok);
    expect(runtime.probeScheduled, isTrue, reason: 'before build-111: nothing, and the core log is unread in the background');
    await tester.pump(const Duration(seconds: 60));
    expect(api.count(happMainSelectorTag), 2);
    // the screen on: every 60 s (legacy pace in this test)
    screen.add(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 60));
    expect(api.count(happMainSelectorTag), 3);
    screen.add(false);
    await tester.pump();
    expect(runtime.probeScheduled, isTrue, reason: 'the screen off slows it down, never stops it');
    await disconnect(tester);
  });

  testWidgets('build-111 root cause: a server that dies while the screen is off is replaced, no event needed', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, screenOn: false);
    await tester.pump(const Duration(seconds: 5));
    expect(runtime.machine.level, HappLiveness.ok);
    // Прага dies; nothing tells the app (no screen event, no core log, no network change)
    api.hold[happMainSelectorTag] = Completer<int?>()..complete(null);
    // a minute later the timer probes; two more misses 10 s apart (legacy pace), the internet works
    await tester.pump(const Duration(seconds: 60));
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 10));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(repository.selects, isNotEmpty, reason: 'switched off the dead server');
    expect(repository.selects.last, isNot(_prague));
    expect(runtime.machine.current, repository.selects.last);
    await disconnect(tester);
  });

  testWidgets("build-111: the core's API not answering — probed through the local port, retried with the screen off", (tester) async {
    await connect(tester, selected: _prague, screenOn: false);
    api.unavailable = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(runtime.machine.lastProbeAt, isNull, reason: 'no fallback here: nothing learnt');
    expect(runtime.probeScheduled, isTrue, reason: 'before build-111: never tried again with the screen off');
    api.unavailable = false;
    await tester.pump(const Duration(seconds: 60));
    await tester.pump();
    expect(runtime.machine.level, HappLiveness.ok);
    await disconnect(tester);
  });

  testWidgets('build-111: a check that never ends is dropped by the guard, and the probes go on', (tester) async {
    await connect(tester, selected: _prague);
    // the direct check hangs forever (as a lookup that never returned could), the candidates too
    api.hold[happCoreDirectTag] = Completer<int?>();
    api.hold[_helsinki] = Completer<int?>();
    api.hold[_stockholm] = Completer<int?>();
    api.hold[happMainSelectorTag] = Completer<int?>()..complete(null);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 10));
    expect(runtime.busy, isTrue);
    expect(runtime.machine.level, HappLiveness.bad);
    // Прага is back; the hung check would block every probe forever without the guard
    api.hold.remove(happMainSelectorTag);
    final probes = api.count(happMainSelectorTag);
    await tester.pump(const Duration(minutes: 2));
    await tester.pump(const Duration(seconds: 10));
    expect(runtime.busy, isFalse, reason: 'dropped after busyMax');
    expect(api.count(happMainSelectorTag), greaterThan(probes));
    expect(runtime.machine.level, HappLiveness.ok);
    await disconnect(tester);
  });

  testWidgets('build-111: the app back in the foreground probes at once', (tester) async {
    await connect(tester, selected: _prague);
    await tester.pump(const Duration(seconds: 5));
    final probes = api.count(happMainSelectorTag);
    // the last probe looks old (the test clock does not move DateTime.now)
    runtime.machine.lastProbeAt = DateTime.now().subtract(const Duration(minutes: 5));
    runtime.onResume();
    await tester.pump(const Duration(seconds: 1));
    expect(api.count(happMainSelectorTag), probes + 1);
    await disconnect(tester);
  });

  testWidgets('build-114: dead confirmed → switched within 6 s, even with the direct check hanging', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, fast: true);
    await tester.pump(const Duration(seconds: 5));
    expect(runtime.machine.level, HappLiveness.ok);
    // Прага dies; the direct-internet check never answers (a blocked lookup)
    api.dead.add(happMainSelectorTag);
    api.hold[happCoreDirectTag] = Completer<int?>();
    // the next periodic probe (30 s) is the first miss
    await tester.pump(const Duration(seconds: 30));
    expect(runtime.machine.fails, 1);
    var waited = Duration.zero;
    while (repository.selects.isEmpty && waited < const Duration(seconds: 20)) {
      await tester.pump(const Duration(milliseconds: 100));
      waited += const Duration(milliseconds: 100);
    }
    expect(repository.selects, isNotEmpty, reason: 'switched');
    expect(waited, lessThanOrEqualTo(const Duration(seconds: 6)), reason: 'from the first miss: recheck 2.5 s + the race, not the direct check');
    expect(repository.selects.first, isNot(_prague));
    expect(runtime.machine.current, repository.selects.first);
    expect(runtime.busy, isFalse, reason: 'nothing left holding the failover');
    await disconnect(tester);
  });

  testWidgets('build-114: the race takes the first candidate that answers; a hanging one does not hold it', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, fast: true);
    await tester.pump(const Duration(seconds: 5));
    api.dead.add(happMainSelectorTag);
    // Хельсинки hangs (would have been re-tested for 5 s before build-114), Стокгольм answers
    api.hold[_helsinki] = Completer<int?>();
    await tester.pump(const Duration(seconds: 30));
    var waited = Duration.zero;
    while (repository.selects.isEmpty && waited < const Duration(seconds: 20)) {
      await tester.pump(const Duration(milliseconds: 100));
      waited += const Duration(milliseconds: 100);
    }
    expect(repository.selects.first, _stockholm);
    expect(waited, lessThanOrEqualTo(const Duration(seconds: 6)));
    await disconnect(tester);
  });

  test("a pick is saved as the profile's last server", () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await happSaveUserPick(prefs, 'p', HappUserPick(happMainSelectorTag, _prague));
    expect(prefs.getString(happLastServerKey('p')), _prague);
    await happSaveUserPick(prefs, null, HappUserPick(happMainSelectorTag, _helsinki));
    expect(prefs.getString(happLastServerKey('p')), _prague);
  });

  testWidgets('build-110: a dead server is replaced within seconds, by a server verified beforehand', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, fast: true);
    // the background round, 20 s after connecting: the other servers verified alive
    await tester.pump(const Duration(seconds: 20));
    await tester.pump();
    expect(api.count(_helsinki), 1);
    expect(api.count(_stockholm), 1);
    expect(runtime.warm.ranked(DateTime.now()), isNotEmpty);
    // Прага dies: every probe through the selector goes unanswered
    api.hold[happMainSelectorTag] = Completer<int?>()..complete(null);
    final before = repository.selects.length;
    // the periodic probe (5 s after connecting, then every 30 s: at 35 s) misses, the recheck
    // 2.5 s later misses, the internet works
    await tester.pump(const Duration(seconds: 15));
    await tester.pump();
    expect(runtime.machine.fails, 1);
    expect(runtime.machine.level, HappLiveness.warn);
    await tester.pump(const Duration(milliseconds: 2500));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(repository.selects.length, before + 1, reason: 'switched right after the second miss');
    expect(repository.selects.last, isNot(_prague));
    final chosen = repository.selects.last;
    expect(api.count(chosen), 2, reason: 'one background probe and one re-test: no full round at switch time');
    await disconnect(tester);
  });

  testWidgets("build-112: the core API passes, the local port fails, the apps' traffic is fine — no switch; the probe is in the shared store", (tester) async {
    await connect(tester, selected: _prague, saved: _prague, fast: true, port: () async => false);
    await tester.pump(const Duration(seconds: 40));
    expect(repository.selects, isEmpty, reason: "the core's own test (what «Проверить подключение» shows) says alive");
    expect(runtime.machine.level, HappLiveness.ok);
    expect(container.read(happProbeStore)[happGeminiKey('p', _prague)]?.ms, 100);
    await disconnect(tester);
  });

  testWidgets('build-112: every API probe fails while the server in use is dead — candidates are tried by switching through the port', (tester) async {
    late _Repository repo;
    await connect(
      tester,
      selected: _prague,
      saved: _prague,
      fast: true,
      setUp: (a) => a.dead.addAll({happMainSelectorTag, _prague, _helsinki, _stockholm}),
      // only Стокгольм carries traffic
      port: () async => repo.selects.isNotEmpty && repo.selects.last == _stockholm,
    );
    repo = repository;
    for (var i = 0; i < 40 && runtime.machine.current != _stockholm; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(repository.selects, containsAllInOrder([_helsinki, _stockholm]));
    expect(runtime.machine.current, _stockholm);
    await tester.pump(const Duration(seconds: 10));
    expect(runtime.machine.current, _stockholm, reason: 'verified through the port, kept');
    expect(container.read(happProbeStore)[happGeminiKey('p', _helsinki)]?.ms, -1);
    await disconnect(tester);
  });

  testWidgets('build-112 root cause: the direct check fails but other servers answer — switched, not «no internet»', (tester) async {
    await connect(
      tester,
      selected: _prague,
      saved: _prague,
      fast: true,
      setUp: (a) => a.dead.addAll({happMainSelectorTag, _prague, happCoreDirectTag}),
      direct: (urls, {timeout = Duration.zero}) async => (ok: false, validated: false, networks: 1, detail: 'no answer'),
    );
    for (var i = 0; i < 40 && runtime.machine.current == _prague; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(runtime.machine.current, isNot(_prague));
    expect(runtime.machine.level, isNot(HappLiveness.noInternet));
    expect(repository.selects, isNotEmpty);
    await disconnect(tester);
  });

  testWidgets('build-112: nothing answers anywhere — «no internet», the server stays', (tester) async {
    await connect(
      tester,
      selected: _prague,
      saved: _prague,
      fast: true,
      setUp: (a) => a.dead.addAll({happMainSelectorTag, _prague, _helsinki, _stockholm, happCoreDirectTag}),
      direct: (urls, {timeout = Duration.zero}) async => (ok: false, validated: false, networks: 1, detail: 'no answer'),
    );
    for (var i = 0; i < 40 && runtime.machine.level != HappLiveness.noInternet; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(runtime.machine.level, HappLiveness.noInternet);
    expect(repository.selects, isEmpty);
    await disconnect(tester);
  });

  testWidgets("build-112: the phone's own network answers directly though the core's direct does not — switched", (tester) async {
    await connect(
      tester,
      selected: _prague,
      saved: _prague,
      fast: true,
      setUp: (a) => a.dead.addAll({happMainSelectorTag, _prague, happCoreDirectTag}),
      direct: (urls, {timeout = Duration.zero}) async => (ok: true, validated: true, networks: 1, detail: 'https://ya.ru → 200'),
    );
    for (var i = 0; i < 40 && runtime.machine.current == _prague; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(runtime.machine.current, isNot(_prague));
    await disconnect(tester);
  });

  testWidgets('build-114: the direct check answering first calls the candidate race off — never two races at once', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, setUp: (a) => a.dead.add(happMainSelectorTag));
    // the candidates never answer by themselves: only a call-off ends their probes
    api.hold[_helsinki] = Completer<int?>();
    api.hold[_stockholm] = Completer<int?>();
    await tester.pump(const Duration(seconds: 5));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(api.count(_helsinki), greaterThanOrEqualTo(2), reason: 'raced in the decision and in the search');
    expect(api.cancelled, greaterThanOrEqualTo(2), reason: "the decision's race called off");
    expect(api.maxInFlight, lessThanOrEqualTo(2), reason: 'the search never overlaps the race before it');
    expect(api.maxInFlight, lessThanOrEqualTo(happRaceBatch));
    await disconnect(tester);
  });

  testWidgets('build-114: the server the user picked is held 60 s — dead meanwhile, never switched; replaced after', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, groups: true);
    container.read(happUserPickProvider.notifier).state = HappUserPick(happMainSelectorTag, _helsinki);
    await core(tester, _helsinki);
    api.dead.add(happMainSelectorTag);
    for (var i = 0; i < 55; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(repository.selects, isEmpty, reason: 'held: nothing selected by itself within the hold');
    expect(runtime.machine.current, _helsinki);
    expect(runtime.machine.level, HappLiveness.warn);
    // the hold runs on the wall clock, which a widget test does not move: it ends here
    runtime.machine.userHoldUntil = DateTime.now();
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(repository.selects, isNotEmpty, reason: 'still dead after the hold: replaced');
    expect(repository.selects, everyElement(isIn([_prague, _stockholm])), reason: 'a real server, never lowest/balance');
    expect(api.calls, isNot(contains('balance')));
    expect(api.calls, isNot(contains('lowest')));
    await disconnect(tester);
  });

  testWidgets("build-114: balance selected by something else seconds after the user's pick — the pick is put back", (tester) async {
    await connect(tester, selected: _prague, saved: _prague, groups: true);
    container.read(happUserPickProvider.notifier).state = HappUserPick(happMainSelectorTag, _helsinki);
    await core(tester, _helsinki);
    await tester.pump(const Duration(seconds: 4));
    await core(tester, 'balance');
    await tester.pump(const Duration(seconds: 3));
    expect(repository.selects, [_helsinki]);
    expect(runtime.machine.current, _helsinki);
    await disconnect(tester);
  });

  testWidgets('build-114: the user picking balance themselves — it stays balance', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, groups: true);
    // the core reports the group a moment before the pick itself arrives
    await core(tester, 'balance');
    container.read(happUserPickProvider.notifier).state = HappUserPick(happMainSelectorTag, 'balance');
    await tester.pump(const Duration(seconds: 5));
    expect(repository.selects, isEmpty);
    expect(runtime.machine.current, 'balance');
    expect(runtime.machine.preferred, 'balance');
    await disconnect(tester);
  });

  testWidgets("build-114: a reload putting the subscription's default (balance) back mid-connection — the user's server again", (tester) async {
    await connect(tester, selected: _prague, saved: _prague, groups: true);
    await tester.pump(const Duration(seconds: 10));
    await core(tester, 'balance');
    await tester.pump(const Duration(seconds: 3));
    expect(repository.selects, [_prague]);
    expect(runtime.machine.current, _prague);
    await disconnect(tester);
  });

  testWidgets("build-114: connected on balance (the subscription's default) while the user's pick is a server — back to it", (tester) async {
    await connect(tester, selected: 'balance', saved: _stockholm, groups: true);
    await tester.pump(const Duration(seconds: 1));
    expect(repository.selects, [_stockholm]);
    expect(runtime.machine.current, _stockholm);
    await disconnect(tester);
  });
  testWidgets('RPC without a matching stream report does not confirm the row', (tester) async {
    await connect(tester, selected: _prague);
    repository.echo = false;
    final selection = container.read(proxiesOverviewNotifierProvider.notifier)
        .changeProxy(happMainSelectorTag, _stockholm, requireReport: true);
    await tester.pump();
    for (var i = 0; i < 21; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(await selection, isFalse);
    expect(container.read(proxiesOverviewNotifierProvider).requireValue!.selected, _prague);
    expect(container.read(happUserPickProvider), isNull);
    await disconnect(tester);
  });

  testWidgets('unconfirmed automatic switch returns to the reported server and stays scheduled', (tester) async {
    await connect(tester, selected: _helsinki, saved: _prague);
    repository.echo = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 60));
    for (var i = 0; i < 33; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(runtime.machine.current, _helsinki);
    expect(runtime.machine.level, HappLiveness.warn);
    expect(runtime.probeScheduled, isTrue);
    await disconnect(tester);
  });

  testWidgets('switching off failover during a search cannot commit a late winner', (tester) async {
    await connect(tester, selected: _prague, fast: true);
    api.dead.add(happMainSelectorTag);
    api.hold[_helsinki] = Completer<int?>();
    api.hold[_stockholm] = Completer<int?>();
    for (var i = 0; i < 15 && runtime.machine.level != HappLiveness.switching; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(runtime.machine.level, HappLiveness.switching);
    await container.read(happFailoverPref.notifier).update(false);
    api.hold[_helsinki]!.complete(30);
    api.hold[_stockholm]!.complete(40);
    await tester.pump(const Duration(seconds: 2));
    expect(repository.selects, isEmpty);
    expect(runtime.machine.current, _prague);
    expect(runtime.probeScheduled, isTrue);
    await disconnect(tester);
  });

  testWidgets('old server failures do not count towards a burst on the next server', (tester) async {
    await connect(tester, selected: _prague);
    final now = DateTime.now();
    for (var i = 0; i < 3; i++) {
      runtime.burst.add(now, 'a');
    }
    await core(tester, _helsinki);
    expect(runtime.burst.add(now, 'b'), isFalse);
    for (var i = 0; i < 2; i++) {
      HappCoreLogTap.add('connection: open connection to old.invalid:443 using outbound/vless[$_prague]: i/o timeout');
    }
    expect(runtime.burst.add(now, 'c'), isFalse);
    await disconnect(tester);
  });

  testWidgets('screen off suppresses reserve probes but not liveness', (tester) async {
    await connect(tester, selected: _prague, fast: true, screenOn: false);
    await runtime.refreshWarm();
    await tester.pump(const Duration(seconds: 20));
    expect(api.count(_helsinki), 0);
    expect(api.count(_stockholm), 0);
    expect(runtime.probeScheduled, isTrue);
    screen.add(true);
    await tester.pump();
    await runtime.refreshWarm();
    expect(api.count(_helsinki), 1);
    await disconnect(tester);
  });

  testWidgets('late probe cannot record a failure during a pending manual choice', (tester) async {
    await connect(tester, selected: _prague, fast: true);
    final stale = api.hold[happMainSelectorTag] = Completer<int?>();
    await tester.pump(runtime.machine.timing.afterConnect);
    expect(api.count(happMainSelectorTag), 1);
    final pending = Completer<bool>();
    final pick = container.read(happSelectorProvider).manual(() => pending.future);
    await tester.pump();
    stale.complete(null);
    await tester.pump();
    expect(runtime.machine.fails, 0);
    expect(runtime.probeScheduled, isTrue);
    pending.complete(false);
    await tester.pump();
    expect(await pick, isFalse);
    await disconnect(tester);
  });

}
