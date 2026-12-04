import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_server_health.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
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

  @override
  Stream<Either<ProxyFailure, OutboundGroup?>> watchProxies() => updates.stream;

  @override
  TaskEither<ProxyFailure, Unit> selectProxy(String groupTag, String outboundTag) {
    selects.add(outboundTag);
    return selectFails ? TaskEither.left(const ProxyFailure.unexpected()) : TaskEither.right(unit);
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
    return hold[tag]?.future ?? Future.value(100);
  }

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

OutboundGroup _group(String selected) => OutboundGroup(
  tag: happMainSelectorTag,
  selected: selected,
  items: [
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
    Future<bool?> Function()? port,
    void Function(_Api api)? setUp,
    Future<HappDirectProbe?> Function(List<String> urls, {Duration timeout})? direct,
  }) async {
    SharedPreferences.setMockInitialValues({
      'haptic_feedback': false,
      if (saved != null) happLastServerKey('p'): saved,
    });
    repository = _Repository();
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

  /// Moved off the user's Прага to Хельсинки by the failover earlier, Прага answering again: the
  /// failover returns to Прага at the second probe (5 s after connecting, then 60 s later).
  Future<void> returnToPrague(WidgetTester tester) async {
    await connect(tester, selected: _helsinki, saved: _prague);
    expect(runtime.machine.preferred, _prague);
    expect(runtime.machine.current, _helsinki);
    await tester.pump(const Duration(seconds: 5));
    expect(repository.selects, isEmpty, reason: 'one good probe of Прага is not enough');
    await tester.pump(const Duration(seconds: 60));
    expect(repository.selects, [_prague]);
    expect(runtime.machine.current, _prague);
  }

  testWidgets('the core echoing the old server during its own switch is not a choice', (tester) async {
    await returnToPrague(tester);
    // the core keeps reporting Хельсинки for a few seconds
    await core(tester, _helsinki);
    await tester.pump(const Duration(seconds: 2));
    await core(tester, _helsinki);
    expect(runtime.machine.current, _prague);
    expect(runtime.machine.preferred, _prague);
    expect(runtime.machine.onPreferred, isTrue);
    expect(repository.selects, [_prague], reason: 'nothing selected again');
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

  testWidgets('a tap on the server the failover chose makes it the user\'s: no return', (tester) async {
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

  testWidgets('a probe that comes while another check runs is tried again in 3 s', (tester) async {
    await connect(tester, selected: _prague);
    final direct = api.hold[happCoreDirectTag] = Completer<int?>();
    api.hold[happMainSelectorTag] = Completer<int?>()..complete(null);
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
    expect(api.count(happMainSelectorTag), probes, reason: 'busy: not run now');
    expect(runtime.probeScheduled, isTrue, reason: 'but not lost either');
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

  testWidgets('build-111: the core\'s API not answering — probed through the local port, retried with the screen off', (tester) async {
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
    // the direct check hangs forever (as a lookup that never returned could)
    api.hold[happCoreDirectTag] = Completer<int?>();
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

  test('a pick is saved as the profile\'s last server', () async {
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

  testWidgets('build-112: the core API passes, the local port fails, the apps\' traffic is fine — no switch; the probe is in the shared store', (tester) async {
    await connect(tester, selected: _prague, saved: _prague, fast: true, port: () async => false);
    await tester.pump(const Duration(seconds: 40));
    expect(repository.selects, isEmpty, reason: 'the core\'s own test (what «Проверить подключение» shows) says alive');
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

  testWidgets('build-112: the phone\'s own network answers directly though the core\'s direct does not — switched', (tester) async {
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
}
