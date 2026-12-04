import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/happify_gemini_probe.dart';
import 'package:hiddify/features/happ/happify_routing.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';

String fixture(String name) => File('test/fixtures/gemini/$name').readAsStringSync();

void main() {
  group('the exact Gemini check reads Google\'s own answer (fixtures)', () {
    test('available: the flag on, Google\'s country read', () {
      final v = happGeminiJudgeExact(status: 200, body: fixture('available.html'));
      expect(v.verdict, HappGeminiExact.ok);
      expect(v.country, 'IE');
    });

    test('available in the RegionRestrictionCheck layout (45631641,null,true; ,2,1,200,"TUR")', () {
      final v = happGeminiJudgeExact(status: 200, body: fixture('available_legacy.html'));
      expect(v.verdict, HappGeminiExact.ok);
      expect(v.country, 'TR');
    });

    test('blocked: Google places the server in Russia (whatever a public geoip says)', () {
      final v = happGeminiJudgeExact(status: 200, body: fixture('blocked_ru.html'));
      expect(v.verdict, HappGeminiExact.blocked);
      expect(v.country, 'RU');
    });

    test('blocked: the flag off, even in a supported country', () {
      final v = happGeminiJudgeExact(status: 200, body: fixture('blocked_flag.html'));
      expect(v.verdict, HappGeminiExact.blocked);
      expect(v.country, 'IE');
    });

    test('blocked: «Gemini недоступен в вашей стране» in the page', () {
      expect(happGeminiJudgeExact(status: 200, body: fixture('blocked_text.html')).verdict, HappGeminiExact.blocked);
    });

    test('unknown: a 200 page without Google\'s answer is never OK (the build-105…112 false positive)', () {
      final v = happGeminiJudgeExact(status: 200, body: fixture('unknown.html'));
      expect(v.verdict, HappGeminiExact.unknown);
      expect(happGeminiVerdictOf(v.verdict), isNot(HappGeminiVerdict.ok));
      expect(happGeminiJudgeExact(status: 200, body: 'x' * 400000).verdict, HappGeminiExact.unknown);
    });
  });

  group('the exact judge, transport cases', () {
    test('no answer, overload and rate limits say nothing', () {
      expect(happGeminiJudgeExact(status: 0).verdict, HappGeminiExact.noAnswer);
      expect(happGeminiJudgeExact(status: 503).verdict, HappGeminiExact.noAnswer);
      expect(happGeminiJudgeExact(status: 429).verdict, HappGeminiExact.noAnswer);
    });

    test('redirects to the FAQ, /sorry/ or the help article, 451 and 403 are blocks', () {
      expect(happGeminiJudgeExact(status: 200, redirects: ['https://gemini.google.com/faq?hl=ru']).verdict, HappGeminiExact.blocked);
      expect(happGeminiJudgeExact(status: 429, redirects: ['https://www.google.com/sorry/index?continue=x']).verdict, HappGeminiExact.blocked);
      expect(happGeminiJudgeExact(status: 451).verdict, HappGeminiExact.blocked);
      expect(happGeminiJudgeExact(status: 403).verdict, HappGeminiExact.blocked);
    });

    test('a sign-in page reached by redirects, without the flag: unknown, not OK', () {
      final v = happGeminiJudgeExact(
        status: 200,
        redirects: ['https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/app'],
        body: '<html>Sign in</html>',
      );
      expect(v.verdict, HappGeminiExact.unknown);
    });

    test('countries: alpha-3 mapped, an unsupported reading wins over a supported one', () {
      expect(happGeminiParsePage(r'"vXmutd":"%.@.\"DE\",\"ZZ\"').country, 'DE');
      expect(happGeminiParsePage(',2,1,200,"NLD"').country, 'NL');
      expect(happGeminiParsePage(r'"vXmutd":"%.@.\"DE\"" ,2,1,200,"RUS"').country, 'RU');
      expect(happGeminiParsePage(',2,1,200,"XYZ"').country, 'XYZ');
      expect(happGeminiParsePage('nothing').country, isNull);
      expect(happGeminiParsePage(r'\"45631641\":true').available, isTrue);
      expect(happGeminiParsePage('"45631641":false').available, isFalse);
      expect(happGeminiPageComplete(fixture('available.html')), isTrue);
      expect(happGeminiPageComplete(fixture('unknown.html')), isFalse);
    });
  });

  group('the page is fetched over IPv4 through the proxy, like the phone\'s apps', () {
    test('CONNECT goes to the IPv4 address with the proxy password; a refusal is no answer', () async {
      final server = await ServerSocket.bind('127.0.0.1', 0);
      final lines = <String>[];
      server.listen((s) {
        final buf = <int>[];
        s.listen((d) {
          buf.addAll(d);
          final t = latin1.decode(buf);
          if (t.contains('\r\n\r\n')) {
            lines.add(t);
            s.write('HTTP/1.1 403 Forbidden\r\n\r\n');
            unawaited(s.close());
          }
        }, onError: (_) {});
      });
      final f = await happGeminiFetchPage(
        port: server.port,
        secret: 'pw',
        url: 'https://localhost/',
        timeout: const Duration(seconds: 3),
      );
      await server.close();
      expect(f.status, 0);
      expect(f.via, 'ipv4');
      expect(lines.single, startsWith('CONNECT 127.0.0.1:443 HTTP/1.1'));
      expect(lines.single, contains('Proxy-Authorization: Basic ${base64.encode(utf8.encode('hiddify:pw'))}'));
      expect(happGeminiJudgeExact(status: f.status, redirects: f.redirects, body: f.body).verdict, HappGeminiExact.noAnswer);
    });

    test('a realistic phone Chrome and a Russian Accept-Language', () {
      expect(happGeminiUserAgent, contains('Android'));
      expect(happGeminiUserAgent, contains('Chrome/'));
      expect(happGeminiAcceptLanguage, startsWith('ru-RU'));
    });
  });

  group('the Gemini mode keeps only the exact OK', () {
    final now = DateTime(2026, 12, 4, 12);
    test('pools: only «ok» counts as Gemini; reachable and unknown are unknown; blocked kept 30 min', () {
      final cache = {
        happGeminiKey('p', 'a'): (verdict: HappGeminiVerdict.ok, ping: 100, at: now),
        happGeminiKey('p', 'b'): (verdict: HappGeminiVerdict.reachable, ping: 80, at: now),
        happGeminiKey('p', 'c'): (verdict: HappGeminiVerdict.unknown, ping: 90, at: now),
        happGeminiKey('p', 'd'): (verdict: HappGeminiVerdict.blocked, ping: 70, at: now),
      };
      final pools = happGeminiPools(cache, 'p', ['a', 'b', 'c', 'd'], now);
      expect(pools.gemini, {'a'});
      expect(pools.blocked, {'d'});
      final later = happGeminiPools(cache, 'p', ['a', 'b', 'c', 'd'], now.add(const Duration(minutes: 31)));
      expect(later.gemini, isEmpty);
      expect(later.blocked, isEmpty);
    });

    test('short lifetimes: «ok» 20 min, «blocked» 30 min', () {
      expect(HappGeminiModeConfig.okFor, const Duration(minutes: 20));
      expect(HappGeminiModeConfig.blockedFor, const Duration(minutes: 30));
    });

    test('an unknown verdict neither confirms nor clears a block in the watchdog', () {
      final w = HappGeminiWatch();
      expect(w.onVerdict(HappGeminiVerdict.blocked, now), HappGeminiWatchAction.recheck);
      expect(w.onVerdict(HappGeminiVerdict.unknown, now), HappGeminiWatchAction.none);
      expect(w.blockedStreak, 1);
      expect(happGeminiUsable(HappGeminiVerdict.unknown), isFalse);
    });

    test('an unknown verdict survives an app restart', () {
      final enc = happGeminiEncode({happGeminiKey('p', 'a'): (verdict: HappGeminiVerdict.unknown, ping: 5, at: now)}, now);
      expect(happGeminiDecode(enc, now).values.single.verdict, HappGeminiVerdict.unknown);
    });
  });

  group('the Gemini mode routing', () {
    test('QUIC to Google refused first, then every Google domain through the server', () {
      final rules = happGeminiModeRules();
      expect(rules, hasLength(2));
      final quic = rules[0];
      expect(quic.outbound, Outbound.block);
      expect(quic.network, Network.udp);
      expect(quic.portRanges, ['443']);
      expect(quic.domainSuffixes, containsAll(['google.com', 'gstatic.com', 'googleapis.com', 'gemini.google.com']));
      final google = rules[1];
      expect(google.outbound, Outbound.proxy);
      expect(google.network, Network.all);
      expect(google.domainSuffixes, quic.domainSuffixes);
    });

    test('the cache keys of the new Gemini data never start with happify_gemini_ (wiped at start)', () {
      expect(happGeminiCountryPrefKey.startsWith('happify_gemini_'), isFalse);
      expect(happGeminiCachePrefKey.startsWith('happify_gemini_'), isFalse);
    });
  });
}
