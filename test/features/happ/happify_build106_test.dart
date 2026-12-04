import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hiddify/features/happ/happify_server_sort.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_machine.dart';
import 'package:hiddify/features/happ/reliability/happ_notify_rules.dart';

/// A normal Gemini page: big, with the help link and an embedded «not supported» string in it.
String _bigNormalPage() {
  final b = StringBuffer('<!doctype html><html><head><title>Gemini</title></head><body>');
  b.write('<a href="https://support.google.com/gemini/answer/13575153">Help</a>');
  b.write('<script>var i18n={"unsupported":"Gemini isn\'t currently supported in your country."};</script>');
  while (b.length < 120 * 1024) {
    b.write('<div class="x">lorem ipsum dolor sit amet</div>');
  }
  return b.toString();
}

HappGeminiResult _r(HappGeminiVerdict v, int ping, DateTime at) => (verdict: v, ping: ping, at: at);

void main() {
  group('Gemini verdict rules (build-106)', () {
    test('a big normal page with the help link is ok, read whole or cut', () {
      final page = _bigNormalPage();
      expect(happGeminiJudge(HappGeminiTarget.page, status: 200, body: page), HappGeminiAnswer.ok);
      expect(
        happGeminiJudge(HappGeminiTarget.page, status: 200, body: page.substring(0, 32 * 1024), bodyComplete: false),
        HappGeminiAnswer.ok,
      );
    });

    test('a help link alone is never a block, even in a small page', () {
      expect(
        happGeminiJudge(
          HappGeminiTarget.page,
          status: 200,
          body: '<a href="https://support.google.com/gemini/answer/13575153">Help</a>',
        ),
        HappGeminiAnswer.ok,
      );
    });

    test('a timeout is no answer, never blocked', () {
      expect(happGeminiJudge(HappGeminiTarget.page, status: 0), HappGeminiAnswer.none);
      expect(happGeminiJudge(HappGeminiTarget.api, status: 0), HappGeminiAnswer.none);
      expect(happGeminiCombine([HappGeminiAnswer.none, HappGeminiAnswer.none]), HappGeminiVerdict.noAnswer);
    });

    test('the API location error is blocked; a key error is ok', () {
      expect(
        happGeminiJudge(
          HappGeminiTarget.api,
          status: 400,
          body: '{"error":{"code":400,"message":"User location is not supported for the API use.","status":"FAILED_PRECONDITION"}}',
        ),
        HappGeminiAnswer.blocked,
      );
      expect(
        happGeminiJudge(HappGeminiTarget.api, status: 403, body: '{"error":{"status":"PERMISSION_DENIED"}}'),
        HappGeminiAnswer.ok,
      );
    });

    test('a sign-in redirect is ok, whatever its continue= link says', () {
      expect(
        happGeminiJudge(
          HappGeminiTarget.page,
          status: 302,
          location: 'https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/faq&passive=1',
        ),
        HappGeminiAnswer.ok,
      );
    });

    test('redirects to the FAQ, /sorry/ or the help article, 403 and 451 are blocked', () {
      for (final loc in [
        'https://gemini.google.com/faq?hl=ru',
        'https://www.google.com/sorry/index?continue=x',
        'https://support.google.com/gemini/answer/13575153',
      ]) {
        expect(happGeminiJudge(HappGeminiTarget.page, status: 302, location: loc), HappGeminiAnswer.blocked, reason: loc);
      }
      expect(happGeminiJudge(HappGeminiTarget.page, status: 403), HappGeminiAnswer.blocked);
      expect(happGeminiJudge(HappGeminiTarget.api, status: 451), HappGeminiAnswer.blocked);
    });

    test('a small region page is blocked; overload and rate limits are no answer', () {
      expect(
        happGeminiJudge(HappGeminiTarget.page, status: 200, body: "<p>Gemini isn't currently supported in your country.</p>"),
        HappGeminiAnswer.blocked,
      );
      expect(happGeminiJudge(HappGeminiTarget.page, status: 429), HappGeminiAnswer.none);
      expect(happGeminiJudge(HappGeminiTarget.api, status: 500), HappGeminiAnswer.none);
    });

    test('combining: a block wins, then any working answer, else no answer', () {
      expect(happGeminiCombine([HappGeminiAnswer.ok, HappGeminiAnswer.blocked]), HappGeminiVerdict.blocked);
      expect(happGeminiCombine([HappGeminiAnswer.ok, HappGeminiAnswer.none]), HappGeminiVerdict.ok);
      expect(happGeminiCombine([HappGeminiAnswer.none, HappGeminiAnswer.ok]), HappGeminiVerdict.ok);
    });

    test('ranks: ok, reachable, (untested), no answer, blocked', () {
      expect(happGeminiRank(HappGeminiVerdict.ok), lessThan(happGeminiRank(HappGeminiVerdict.reachable)));
      expect(happGeminiRank(HappGeminiVerdict.reachable), lessThan(2));
      expect(happGeminiRank(HappGeminiVerdict.noAnswer), greaterThan(2));
      expect(happGeminiRank(HappGeminiVerdict.blocked), greaterThan(happGeminiRank(HappGeminiVerdict.noAnswer)));
      final items = <HappSortItem>[
        (tag: 'blocked', name: 'a', index: 0, ping: 10, country: null),
        (tag: 'silent', name: 'b', index: 1, ping: null, country: null),
        (tag: 'ok', name: 'c', index: 2, ping: 90, country: null),
      ];
      expect(
        happSortServersGemini(items, {
          'blocked': happGeminiRank(HappGeminiVerdict.blocked),
          'silent': happGeminiRank(HappGeminiVerdict.noAnswer),
          'ok': happGeminiRank(HappGeminiVerdict.ok),
        }, const {}),
        ['ok', 'silent', 'blocked'],
      );
    });
  });

  group('Gemini fetch', () {
    test('reads only the start of a big answer and says it was cut', () async {
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final page = _bigNormalPage();
      proxy.listen((req) async {
        req.response
          ..statusCode = 200
          ..write(page);
        await req.response.close();
      });
      try {
        final r = await happGeminiFetch('http://gemini.test/app', port: proxy.port);
        expect(r.status, 200);
        expect(r.complete, isFalse);
        expect(r.body.length, lessThanOrEqualTo(HappGeminiConfig.bodyLimit));
        expect(happGeminiJudge(HappGeminiTarget.page, status: r.status, body: r.body, bodyComplete: r.complete), HappGeminiAnswer.ok);
      } finally {
        await proxy.close(force: true);
      }
    });

    test('a small answer is read whole', () async {
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      proxy.listen((req) async {
        req.response
          ..statusCode = 400
          ..write('{"error":{"message":"User location is not supported for the API use."}}');
        await req.response.close();
      });
      try {
        final r = await happGeminiFetch('http://gemini.test/v1beta/models', port: proxy.port);
        expect(r.complete, isTrue);
        expect(happGeminiJudge(HappGeminiTarget.api, status: r.status, body: r.body), HappGeminiAnswer.blocked);
      } finally {
        await proxy.close(force: true);
      }
    });

    test('headers that came before the time ran out still count', () async {
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      proxy.listen((req) async {
        req.response
          ..statusCode = 200
          ..bufferOutput = false
          ..write('<html>');
        await req.response.flush();
        // the rest never comes in time
        await Future<void>.delayed(const Duration(seconds: 3));
        try {
          await req.response.close();
        } catch (_) {}
      });
      try {
        final r = await happGeminiFetch('http://gemini.test/app', port: proxy.port, timeout: const Duration(seconds: 1));
        expect(r.status, 200);
        expect(r.complete, isFalse);
      } finally {
        await proxy.close(force: true);
      }
    });

    test('cancel drops a hanging request at once', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final held = <Socket>[];
      server.listen(held.add); // accepts and never answers
      final cancel = Completer<void>();
      final watch = Stopwatch()..start();
      final f = happGeminiFetch('http://gemini.test/app', port: server.port, cancel: cancel.future);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      cancel.complete();
      final r = await f;
      expect(r.status, 0);
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      for (final s in held) {
        s.destroy();
      }
      await server.close();
    });

    test('a dead server is let go after the quick probe, as no answer', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final held = <Socket>[];
      server.listen(held.add); // a proxy port whose server never answers
      final watch = Stopwatch()..start();
      final r = await happGeminiFullCheck(port: server.port, secret: '', testUrl: 'http://cp.test/generate_204');
      expect(r.verdict, HappGeminiVerdict.noAnswer);
      expect(r.ping, -1);
      expect(watch.elapsed, lessThan(const Duration(seconds: 6)));
      for (final s in held) {
        s.destroy();
      }
      await server.close();
    });

    test('the offline order: answered first (fastest first), then the rest as listed', () {
      expect(happGeminiOfflineOrder(['a', 'b', 'c', 'd'], {'a': -1, 'b': 300, 'd': 80}), ['d', 'b', 'a', 'c']);
    });

    test('progress: «проверено X из N»', () {
      expect(happGeminiProgressOf({'p': {'a', 'b'}}, {'p': 5}, 'p'), (done: 3, total: 5));
      expect(happGeminiProgressOf({}, {'p': 5}, 'p'), isNull);
      expect(happGeminiProgressOf({'p': {'a'}}, {'p': 1}, 'p'), isNull, reason: 'one server: no counter');
    });
  });

  group('Gemini mode: pools and candidates', () {
    final now = DateTime(2026, 12, 3, 18);
    Map<String, HappGeminiResult> cache(Map<String, HappGeminiResult> byTag) => {
      for (final e in byTag.entries) happGeminiKey('p', e.key): e.value,
    };

    test('candidates: fully checked by ping, then reachable by ping; blocked, silent, old and excluded left out', () {
      final c = cache({
        'ok-slow': _r(HappGeminiVerdict.ok, 300, now),
        'ok-fast': _r(HappGeminiVerdict.ok, 90, now),
        'reach-fast': _r(HappGeminiVerdict.reachable, 20, now),
        'blocked': _r(HappGeminiVerdict.blocked, 10, now),
        'silent': _r(HappGeminiVerdict.noAnswer, -1, now),
        'old': _r(HappGeminiVerdict.ok, 5, now.subtract(const Duration(hours: 2))),
        'current': _r(HappGeminiVerdict.ok, 1, now),
      });
      expect(
        happGeminiCandidates(c, 'p', ['ok-slow', 'ok-fast', 'reach-fast', 'blocked', 'silent', 'old', 'current'], now, exclude: {'current'}),
        ['ok-fast', 'ok-slow', 'reach-fast'],
      );
    });

    // build-113: both lifetimes short (Google re-places addresses): ok 20 min, blocked 30 min
    test('pools: blocked kept 30 minutes, Gemini-OK 20 minutes', () {
      final c = cache({
        'a': _r(HappGeminiVerdict.ok, 50, now.subtract(const Duration(minutes: 15))),
        'b': _r(HappGeminiVerdict.ok, 50, now.subtract(const Duration(minutes: 25))),
        'c': _r(HappGeminiVerdict.blocked, 50, now.subtract(const Duration(minutes: 25))),
        'd': _r(HappGeminiVerdict.blocked, 50, now.subtract(const Duration(minutes: 40))),
        'e': _r(HappGeminiVerdict.noAnswer, -1, now),
      });
      final pools = happGeminiPools(c, 'p', ['a', 'b', 'c', 'd', 'e', 'f'], now);
      expect(pools.gemini, {'a'});
      expect(pools.blocked, {'c'});
    });

    test('pools are per subscription', () {
      final c = {happGeminiKey('other', 'a'): _r(HappGeminiVerdict.blocked, 1, now)};
      expect(happGeminiPools(c, 'p', ['a'], now).blocked, isEmpty);
    });
  });

  group('Gemini mode: the failover', () {
    final servers = <HappFailoverServer>[
      (tag: 'cur', family: 'vless', country: 'NL'),
      (tag: 'gem-slow', family: 'vless', country: 'NL'),
      (tag: 'gem-fast', family: 'vless', country: 'DE'),
      (tag: 'blocked-fastest', family: 'vless', country: 'HK'),
      (tag: 'unknown', family: 'vless', country: 'FI'),
    ];
    final delays = <String, int?>{'gem-slow': 400, 'gem-fast': 150, 'blocked-fastest': 20, 'unknown': 60};
    const pools = (gemini: {'gem-slow', 'gem-fast'}, blocked: {'blocked-fastest'});

    test('the usual mode ranks every live server, the fastest first', () {
      final o = happGeminiFailoverOrder(geminiMode: false, current: 'cur', servers: servers, delays: delays, pools: pools);
      expect(o.primary.first.tag, 'blocked-fastest');
      expect(o.fallback, isEmpty);
    });

    test('the Gemini mode: Gemini servers first, then the unknown ones; never a blocked one', () {
      final o = happGeminiFailoverOrder(geminiMode: true, current: 'cur', servers: servers, delays: delays, pools: pools);
      expect([for (final c in o.primary) c.tag], ['gem-fast', 'gem-slow']);
      expect([for (final c in o.fallback) c.tag], ['unknown']);
      final all = [...o.primary, ...o.fallback].map((c) => c.tag);
      expect(all, isNot(contains('blocked-fastest')));
    });

    test('Gemini servers all dead: the fallback, never a blocked one', () {
      final dead = {...delays, 'gem-slow': null, 'gem-fast': null};
      final o = happGeminiFailoverOrder(geminiMode: true, current: 'cur', servers: servers, delays: dead, pools: pools);
      expect(o.primary, isEmpty);
      expect([for (final c in o.fallback) c.tag], ['unknown']);
      expect(
        happGeminiFellBack(geminiMode: true, pools: pools, chosen: 'unknown', primary: const {}),
        isTrue,
        reason: 'a notice: no live Gemini server',
      );
    });

    test('only blocked servers alive: no candidate at all', () {
      final onlyBlocked = {'blocked-fastest': 20, 'gem-slow': null, 'gem-fast': null, 'unknown': null};
      final o = happGeminiFailoverOrder(geminiMode: true, current: 'cur', servers: servers, delays: onlyBlocked, pools: pools);
      expect([...o.primary, ...o.fallback], isEmpty);
    });

    test('no notice when nothing was known about Gemini, or a Gemini server was chosen, or the usual mode', () {
      const none = (gemini: <String>{}, blocked: <String>{});
      expect(happGeminiFellBack(geminiMode: true, pools: none, chosen: 'unknown', primary: const {}), isFalse);
      expect(happGeminiFellBack(geminiMode: true, pools: pools, chosen: 'gem-fast', primary: const {'gem-fast'}), isFalse);
      expect(happGeminiFellBack(geminiMode: false, pools: pools, chosen: 'unknown', primary: const {}), isFalse);
    });

    test('never back to a user server where Gemini is blocked (only in the Gemini mode)', () {
      expect(happGeminiMayReturn(geminiMode: true, preferred: 'blocked-fastest', pools: pools), isFalse);
      expect(happGeminiMayReturn(geminiMode: true, preferred: 'gem-fast', pools: pools), isTrue);
      expect(happGeminiMayReturn(geminiMode: false, preferred: 'blocked-fastest', pools: pools), isTrue);
    });

    test('the failover is busy while it switches, sees a dead server or no internet', () {
      expect(happFailoverBusy((level: HappLiveness.switching, movedTo: null)), isTrue);
      expect(happFailoverBusy((level: HappLiveness.bad, movedTo: null)), isTrue);
      expect(happFailoverBusy((level: HappLiveness.noInternet, movedTo: null)), isTrue);
      expect(happFailoverBusy((level: HappLiveness.ok, movedTo: null)), isFalse);
      expect(happFailoverBusy((level: HappLiveness.idle, movedTo: null)), isFalse);
    });
  });

  group('Gemini watchdog decisions', () {
    final t0 = DateTime(2026, 12, 3, 18);

    test('blocked once: re-checked soon; blocked twice: replaced', () {
      final w = HappGeminiWatch();
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0), HappGeminiWatchAction.recheck);
      expect(w.nextIn(HappGeminiWatchAction.recheck, t0), w.recheckIn);
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0.add(const Duration(seconds: 40))), HappGeminiWatchAction.replace);
    });

    test('timeouts neither confirm nor clear a block', () {
      final w = HappGeminiWatch();
      expect(w.onVerdict(HappGeminiVerdict.noAnswer, t0), HappGeminiWatchAction.none);
      expect(w.onVerdict(HappGeminiVerdict.noAnswer, t0), HappGeminiWatchAction.none);
      expect(w.blockedStreak, 0, reason: 'never replaced on timeouts');
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0), HappGeminiWatchAction.recheck);
      expect(w.onVerdict(HappGeminiVerdict.noAnswer, t0), HappGeminiWatchAction.none);
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0), HappGeminiWatchAction.replace);
    });

    test('a working answer clears the count', () {
      final w = HappGeminiWatch();
      w.onVerdict(HappGeminiVerdict.blocked, t0);
      expect(w.onVerdict(HappGeminiVerdict.ok, t0), HappGeminiWatchAction.none);
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0), HappGeminiWatchAction.recheck);
    });

    test('a server picked by hand a moment ago is held, then replaced after the hold', () {
      final w = HappGeminiWatch()..onUserPick(t0);
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0.add(const Duration(seconds: 10))), HappGeminiWatchAction.recheck);
      final at = t0.add(const Duration(seconds: 50));
      expect(w.onVerdict(HappGeminiVerdict.blocked, at), HappGeminiWatchAction.hold);
      final wait = w.nextIn(HappGeminiWatchAction.hold, at);
      expect(wait, greaterThan(const Duration(minutes: 2)));
      expect(wait, lessThanOrEqualTo(w.userHold));
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0.add(const Duration(minutes: 4))), HappGeminiWatchAction.replace);
    });

    test('a pick by hand starts the count over', () {
      final w = HappGeminiWatch();
      w.onVerdict(HappGeminiVerdict.blocked, t0);
      w.onUserPick(t0.add(const Duration(minutes: 10)));
      expect(w.blockedStreak, 0);
    });

    test('never across the failover while it switches', () {
      final w = HappGeminiWatch();
      w.onVerdict(HappGeminiVerdict.blocked, t0);
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0, failoverBusy: true), HappGeminiWatchAction.hold);
    });

    test('entering the mode: one block is enough, even right after a pick', () {
      final w = HappGeminiWatch()..onUserPick(t0);
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0, entering: true), HappGeminiWatchAction.replace);
      final w2 = HappGeminiWatch();
      expect(w2.onVerdict(HappGeminiVerdict.ok, t0, entering: true), HappGeminiWatchAction.none);
      expect(w2.onVerdict(HappGeminiVerdict.noAnswer, t0, entering: true), HappGeminiWatchAction.none);
    });

    test('a new server in use starts the count over', () {
      final w = HappGeminiWatch();
      w.onVerdict(HappGeminiVerdict.blocked, t0);
      w.onServerChanged();
      expect(w.onVerdict(HappGeminiVerdict.blocked, t0), HappGeminiWatchAction.recheck);
    });

    test('the usual interval is 5–10 minutes; triggers wait for a gap', () {
      final w = HappGeminiWatch();
      expect(w.interval.inMinutes, inInclusiveRange(5, 10));
      expect(w.dueOnTrigger(t0), isTrue);
      w.onVerdict(HappGeminiVerdict.ok, t0);
      expect(w.dueOnTrigger(t0.add(const Duration(minutes: 1))), isFalse);
      expect(w.dueOnTrigger(t0.add(const Duration(minutes: 3))), isTrue);
    });
  });

  test('the Gemini notification is on by default and its id block is new', () {
    expect(HappNotifyType.geminiSwitched.defaultOn, isTrue);
    final ids = {for (final t in HappNotifyType.values) t.idFor()};
    expect(ids.length, HappNotifyType.values.length);
    expect(HappNotifyType.values.last, HappNotifyType.geminiSwitched, reason: 'appended: the others keep their ids');
  });

  group('build-105 review fixes', () {
    test('Gemini results survive an app restart (6 h), garbage is ignored', () {
      final now = DateTime(2026, 12, 3, 18);
      final cache = {
        happGeminiKey('p', 'a'): _r(HappGeminiVerdict.blocked, 120, now.subtract(const Duration(hours: 1))),
        happGeminiKey('p', 'b'): _r(HappGeminiVerdict.ok, 80, now),
        happGeminiKey('p', 'old'): _r(HappGeminiVerdict.ok, 80, now.subtract(const Duration(hours: 7))),
      };
      final back = happGeminiDecode(happGeminiEncode(cache, now), now);
      expect(back.length, 2);
      expect(back[happGeminiKey('p', 'a')]?.verdict, HappGeminiVerdict.blocked);
      expect(back[happGeminiKey('p', 'b')]?.ping, 80);
      expect(happGeminiDecode('not json', now), isEmpty);
      expect(happGeminiDecode('{"x":["nope",1,2]}', now), isEmpty);
      expect(happGeminiDecode(null, now), isEmpty);
    });

    test('one Gemini check per subscription at a time; the lock is given back with «checking» cleared', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(happGeminiLock('p'), isTrue);
      expect(happGeminiRunning('p'), isTrue);
      expect(happGeminiLock('p'), isFalse, reason: 'a second check waits');
      expect(happGeminiLock('q'), isTrue, reason: 'another subscription is free');
      container.read(happGeminiPending.notifier).state = {'p': {'a'}};
      happGeminiUnlock(container, 'p');
      happGeminiUnlock(container, 'q');
      expect(happGeminiRunning('p'), isFalse);
      expect(container.read(happGeminiPending), isEmpty);
    });
  });

  test('the start-up cleanup of the old Gemini check keeps the mode and the results', () async {
    SharedPreferences.setMockInitialValues({
      'happify_gemini_0b9c1d2e': 'old',
      happGeminiModeKey: true,
      happGeminiCachePrefKey: '{}',
    });
    final prefs = await SharedPreferences.getInstance();
    await happRemoveObsoletePrefs(prefs);
    expect(prefs.getKeys(), {happGeminiModeKey, happGeminiCachePrefKey});
  });
}
