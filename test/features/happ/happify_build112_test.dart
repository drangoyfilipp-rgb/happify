import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happ_server_health.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/reliability/happ_check_log.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_runtime.dart';
import 'package:hiddify/hiddifycore/generated/google/protobuf/timestamp.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';

// Build-112: «Не меняет»: the rows painted every server red (a Gemini «no answer» hid the core's
// fresh ping), the failover trusted one path only, and a round where every probe failed at once
// was taken as «every server is dead».

const _names = [
  '🏴‍☠️ Игровой #1',
  '🏳️ Мобильный интернет #3 | VLESS',
  '🇹🇷 Стамбул #1 | Hysteria2',
  'Лондон #1 / gRPC ? x=1&y=2 §hide§',
  '100% speed',
];

void main() {
  group('the core API path for names with emoji, #, |, /, ?, %', () {
    late HttpServer server;
    final seen = <String>[];

    setUp(() async {
      seen.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final segments = req.uri.pathSegments;
        seen.add(segments.length == 3 ? segments[1] : '<bad path ${req.uri}>');
        final ok = segments.length == 3 && segments[0] == 'proxies' && segments[2] == 'delay' && _names.contains(segments[1]);
        req.response.statusCode = ok ? 200 : 404;
        req.response.write(jsonEncode(ok ? {'delay': 123} : {'message': 'not found'}));
        await req.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    for (final name in _names) {
      test('«$name» reaches the core as one path segment', () async {
        final api = HappClashApi(port: server.port, secret: 's');
        final d = await api.delay(name, url: 'http://www.gstatic.com/generate_204', timeout: const Duration(seconds: 2));
        expect(d, 123);
        expect(seen.single, name);
      });
    }
  });

  group('one rule for the rows: the newest measurement wins', () {
    final t0 = DateTime(2026, 12, 3, 20, 40);
    final t1 = t0.add(const Duration(minutes: 2));

    test('a fresh core ping clears an older Gemini «no answer» (the red dash)', () {
      final gem = (verdict: HappGeminiVerdict.noAnswer, ping: -1, at: t0);
      final core = (ms: 180, at: t1);
      expect(happRowPing(gemini: gem, core: core, cached: null), 180);
      expect(happRowGemini(gem, core: core), isNull, reason: 'no red ✦ over a server that answers');
    });

    test('a newer failure still shows as failed', () {
      final gem = (verdict: HappGeminiVerdict.noAnswer, ping: -1, at: t1);
      final core = (ms: 180, at: t0);
      expect(happRowPing(gemini: gem, core: core), -1);
      expect(happRowGemini(gem, core: core), HappGeminiVerdict.noAnswer);
    });

    test('the failover\'s probe counts like any other measurement', () {
      final gem = (verdict: HappGeminiVerdict.noAnswer, ping: -1, at: t0);
      expect(happRowPing(gemini: gem, probe: (ms: 95, at: t1)), 95);
      expect(happRowGemini(gem, probe: (ms: 95, at: t1)), isNull);
    });

    test('a blocked verdict is never hidden; the cached ping only when nothing was measured', () {
      final gem = (verdict: HappGeminiVerdict.blocked, ping: 300, at: t0);
      expect(happRowGemini(gem, core: (ms: 100, at: t1)), HappGeminiVerdict.blocked);
      expect(happRowPing(cached: 77), 77);
      expect(happRowPing(), isNull);
    });

    test('the core\'s URL test carries its own time', () {
      final ok = OutboundInfo(tag: 'a', urlTestDelay: 150, urlTestTime: Timestamp.fromDateTime(t1.toUtc()));
      final failed = OutboundInfo(tag: 'b', urlTestDelay: 65535, urlTestTime: Timestamp.fromDateTime(t1.toUtc()));
      expect(happCoreMeasure(ok), (ms: 150, at: t1));
      expect(happCoreMeasure(failed)?.ms, -1);
      expect(happCoreMeasure(OutboundInfo(tag: 'c')), isNull);
    });

    test('the failover and the rows read the same store (by subscription and tag)', () {
      final items = [
        OutboundInfo(tag: _names[0], urlTestDelay: 65535, urlTestTime: Timestamp.fromDateTime(t0.toUtc())),
        OutboundInfo(tag: _names[1], urlTestDelay: 210, urlTestTime: Timestamp.fromDateTime(t0.toUtc())),
        OutboundInfo(tag: _names[2]),
      ];
      final gemini = {happGeminiKey('p1', _names[2]): (verdict: HappGeminiVerdict.noAnswer, ping: -1, at: t0)};
      final probes = {happGeminiKey('p1', _names[2]): (ms: 90, at: t1)};
      final m = happMeasuresOf(items, profileId: 'p1', gemini: gemini, probes: probes, now: t1);
      expect(m[_names[0]]?.ms, -1);
      expect(m[_names[1]]?.ms, 210);
      expect(m[_names[2]]?.ms, 90);
      // the other «DoDo VPN» subscription with the same names sees nothing of these
      final other = happMeasuresOf(items.sublist(2), profileId: 'p2', gemini: gemini, probes: probes, now: t1);
      expect(other[_names[2]], isNull);
      expect(happAliveByRows(m), [_names[2], _names[1]]);
      expect(happAliveByRows(m, exclude: {_names[2]}), [_names[1]]);
    });
  });

  group('the liveness probe: the core API and the local port together', () {
    test('both answer: ok', () {
      expect(happJudgeProbe(apiAnswered: true, apiDelay: 100, viaPort: true).outcome, HappProbeOutcome.ok);
    });
    test('the API passes, the port fails, the apps\' traffic is fine: kept (the core\'s test decides)', () {
      expect(happJudgeProbe(apiAnswered: true, apiDelay: 100, viaPort: false).outcome, HappProbeOutcome.ok);
    });
    test('the API passes, the port fails and the apps\' connections fail: dead', () {
      final j = happJudgeProbe(apiAnswered: true, apiDelay: 100, viaPort: false, realTrafficFailing: true);
      expect(j.outcome, HappProbeOutcome.dead);
      expect(j.pathOnly, isTrue);
    });
    test('the port distrusted: the API decides', () {
      expect(
        happJudgeProbe(apiAnswered: true, apiDelay: 100, viaPort: false, realTrafficFailing: true, portDistrusted: true).outcome,
        HappProbeOutcome.ok,
      );
    });
    test('the API test fails but the port carries traffic: ok', () {
      expect(happJudgeProbe(apiAnswered: true, apiDelay: null, viaPort: true).outcome, HappProbeOutcome.ok);
    });
    test('both fail: dead; the API unavailable and no port: unknown', () {
      expect(happJudgeProbe(apiAnswered: true, apiDelay: null, viaPort: false).outcome, HappProbeOutcome.dead);
      expect(happJudgeProbe(apiAnswered: true, apiDelay: null, viaPort: null).outcome, HappProbeOutcome.dead);
      expect(happJudgeProbe(apiAnswered: false, apiDelay: null, viaPort: null).outcome, HappProbeOutcome.unknown);
      expect(happJudgeProbe(apiAnswered: false, apiDelay: null, viaPort: false).outcome, HappProbeOutcome.dead);
    });
    test('the port failing on two servers is the phone\'s path, not the servers', () {
      final w = HappPathWatch();
      final now = DateTime(2026, 12, 3, 21);
      expect(w.onPathOnly('a', now), isFalse);
      expect(w.onPathOnly('a', now.add(const Duration(seconds: 5))), isFalse);
      expect(w.onPathOnly('b', now.add(const Duration(seconds: 10))), isTrue);
      expect(w.distrusted(now.add(const Duration(minutes: 5))), isTrue);
      expect(w.distrusted(now.add(const Duration(minutes: 11))), isFalse);
      w
        ..onPathOnly('c', now)
        ..onPortOk();
      expect(w.distrusted(now), isFalse);
    });
  });

  group('every probe failing at once is a measurement failure', () {
    test('the failover round', () {
      expect(happAllProbesFailed({'a': null, 'b': null, 'c': -1}), isTrue);
      expect(happAllProbesFailed({'a': null, 'b': 120, 'c': null}), isFalse);
      expect(happAllProbesFailed({'a': null, 'b': null}), isFalse, reason: 'two servers can both be down');
    });
    test('the Gemini check while connected', () {
      expect(happGeminiMeasurementFailed(viaApi: 6, silent: 6), isTrue);
      expect(happGeminiMeasurementFailed(viaApi: 6, silent: 5), isFalse);
      expect(happGeminiMeasurementFailed(viaApi: 2, silent: 2), isFalse);
    });
    test('UDP protocols are not judged by a TCP connection', () {
      expect(happIsUdpOnly('hysteria2'), isTrue);
      expect(happIsUdpOnly('vless'), isFalse);
    });
    test('a TCP connection to an open port answers, to a closed one not', () async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final open = s.port;
      unawaited(s.first.then((c) => c.destroy()));
      expect(await happTcpReach('127.0.0.1', open), isNotNull);
      await s.close();
      expect(await happTcpReach('127.0.0.1', open, timeout: const Duration(milliseconds: 500)), isNull);
    });
  });

  group('the Gemini mode with a dead server in use', () {
    final now = DateTime(2026, 12, 3, 21);
    final tags = ['dead', 'alive', 'gem', 'blocked'];
    final cache = {
      happGeminiKey('p', 'dead'): (verdict: HappGeminiVerdict.noAnswer, ping: -1, at: now),
      happGeminiKey('p', 'blocked'): (verdict: HappGeminiVerdict.blocked, ping: 50, at: now),
    };

    test('no Gemini server known: the servers that answer are tried (not «the server stays»)', () {
      final c = happGeminiModeChoice(
        cache: cache,
        profileId: 'p',
        tags: tags,
        current: 'dead',
        now: now,
        currentDead: true,
        alive: {'alive': (ms: 120, at: now), 'blocked': (ms: 40, at: now), 'dead': (ms: -1, at: now)},
      );
      expect(c.keep, isFalse);
      expect(c.order, ['alive'], reason: 'never a server Google said no to');
    });

    test('Gemini servers first, then the merely alive ones', () {
      final withGem = {...cache, happGeminiKey('p', 'gem'): (verdict: HappGeminiVerdict.ok, ping: 300, at: now)};
      final c = happGeminiModeChoice(
        cache: withGem,
        profileId: 'p',
        tags: tags,
        current: 'dead',
        now: now,
        currentDead: true,
        alive: {'alive': (ms: 120, at: now), 'gem': (ms: 300, at: now)},
      );
      expect(c.order, ['gem', 'alive']);
    });

    test('a live server in use without Gemini results: nothing to switch to blindly', () {
      final c = happGeminiModeChoice(cache: const {}, profileId: 'p', tags: tags, current: 'alive', now: now, alive: {'gem': (ms: 10, at: now)});
      expect(c.order, isEmpty);
    });
  });

  test('«Журнал проверки» keeps the last 200 lines', () {
    HappCheckLog.clear();
    HappCheckLog.now = () => DateTime(2026, 12, 3, 20, 47, 5);
    for (var i = 0; i < 250; i++) {
      HappCheckLog.add('failover', 'line $i');
    }
    expect(HappCheckLog.lines.length, HappCheckLog.capacity);
    expect(HappCheckLog.lines.first, '20:47:05 [failover] line 50');
    expect(HappCheckLog.text.split('\n').last, '20:47:05 [failover] line 249');
    HappCheckLog.clear();
  });

  group('the direct-internet gate (build-112)', () {
    test('never blocks the switch while other servers answer', () {
      expect(happDirectDecision(directOk: false, serversAnswering: 2), isTrue);
      expect(happDirectDecision(directOk: true, serversAnswering: 0), isTrue);
      expect(happDirectDecision(directOk: false, serversAnswering: 0), isFalse);
    });
    test('asks sites reachable from Russia first, the test URL last, no duplicates', () {
      expect(happDirectUrls('http://www.gstatic.com/generate_204'), [
        'https://ya.ru',
        'https://vk.com',
        'https://www.gosuslugi.ru',
        'http://www.gstatic.com/generate_204',
      ]);
      expect(happDirectUrls('https://ya.ru'), ['https://ya.ru', 'https://vk.com', 'https://www.gosuslugi.ru']);
    });
  });
}
