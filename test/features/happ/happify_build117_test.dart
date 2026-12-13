import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/happify_gemini_phone.dart';
import 'package:hiddify/features/happ/happify_gemini_probe.dart';
import 'package:hiddify/features/happ/happify_server_sort.dart';

HappSortItem _s(String tag, int index, int? ping) => (tag: tag, name: tag, index: index, ping: ping, country: null);

HappGoogleApp _app(String pkg, {bool installed = true, bool? inTunnel = true, bool fine = false, bool coarse = false}) =>
    (package: pkg, installed: installed, inTunnel: inTunnel, fineLocation: fine, coarseLocation: coarse);

HappPhoneReport _report({
  int sdk = 34,
  bool connected = true,
  bool? v6Routed = true,
  bool? v6Blackholed = false,
  bool locationOn = false,
  bool underlyingIpv6 = false,
  List<HappGoogleApp>? apps,
}) => (
  sdk: sdk,
  connected: connected,
  geminiMode: true,
  v6Routed: v6Routed,
  v6Blackholed: v6Blackholed,
  locationOn: locationOn,
  underlyingIpv6: underlyingIpv6,
  privateDns: null,
  apps: apps ?? [_app('com.google.android.apps.bard'), _app('com.google.android.gms')],
);

// build-117: the Gemini order is live like the ping order; the check no longer says a definite OK
// on the web flag alone; hand marks; what the phone itself gives away
void main() {
  group('the live Gemini order', () {
    final rank = {
      'ok-slow': happGeminiSortRank(HappGeminiVerdict.ok),
      'ok-fast': happGeminiSortRank(HappGeminiVerdict.ok),
      'reach': happGeminiSortRank(HappGeminiVerdict.reachable),
      'unknown': happGeminiSortRank(HappGeminiVerdict.unknown),
      'blocked': happGeminiSortRank(HappGeminiVerdict.blocked),
      'silent': happGeminiSortRank(HappGeminiVerdict.noAnswer),
    };

    test('Gemini OK by ping, reachable, unknown / untested, blocked, then no answer', () {
      final items = [
        _s('silent', 0, -1),
        _s('blocked', 1, 30),
        _s('untested', 2, 50),
        _s('ok-slow', 3, 400),
        _s('unknown', 4, 20),
        _s('ok-fast', 5, 90),
        _s('reach', 6, 60),
        _s('dead-untested', 7, -1),
        _s('untested-noping', 8, null),
      ];
      expect(happLiveGeminiOrder(items, rank, const {}), [
        'ok-fast',
        'ok-slow',
        'reach',
        'unknown',
        'untested',
        'untested-noping',
        'blocked',
        'silent',
        'dead-untested',
      ]);
    });

    test('pinned servers stay first, by the same rule among them', () {
      final items = [_s('ok-fast', 0, 90), _s('blocked', 1, 30), _s('silent', 2, -1), _s('ok-slow', 3, 400)];
      expect(happLiveGeminiOrder(items, rank, {'silent', 'blocked'}), ['blocked', 'silent', 'ok-fast', 'ok-slow']);
    });

    test('nothing checked yet: the plain ping order', () {
      final items = [_s('a', 0, 300), _s('b', 1, -1), _s('c', 2, 50), _s('d', 3, null)];
      expect(happLiveGeminiOrder(items, const {}, const {}), happLivePingOrder(items, const {}));
    });

    test('blocked goes above no answer in the list (the failover rank keeps its own order)', () {
      expect(happGeminiSortRank(HappGeminiVerdict.blocked), lessThan(happGeminiSortRank(HappGeminiVerdict.noAnswer)));
      expect(happGeminiSortRank(HappGeminiVerdict.ok), 0);
    });
  });

  group('the rows move by themselves when results arrive', () {
    final t = DateTime(2026, 12, 4, 19);

    test('automatic pings or Gemini results that change the order move the rows, at most every 300 ms', () {
      expect(happLiveSortDue(sameKey: true, testing: false, wasTesting: false, lastAt: t, now: t.add(const Duration(seconds: 2)), changed: true), isTrue);
      expect(happLiveSortDue(sameKey: true, testing: false, wasTesting: false, lastAt: t, now: t.add(const Duration(milliseconds: 100)), changed: true), isFalse);
    });

    test('nothing changed: the rows stay', () {
      expect(happLiveSortDue(sameKey: true, testing: false, wasTesting: false, lastAt: t, now: t.add(const Duration(minutes: 5))), isFalse);
    });

    test('a tap on a row holds the rows still for a moment (outside a test)', () {
      expect(
        happLiveSortDue(sameKey: true, testing: false, wasTesting: false, lastAt: t, now: t.add(const Duration(seconds: 2)), changed: true, held: true),
        isFalse,
      );
      final now = t.add(const Duration(seconds: 1));
      expect(happLiveSortWait(now: now, lastAt: t, tapAt: now, testing: false), happTapHold);
      expect(happLiveSortWait(now: now, lastAt: t, tapAt: now, testing: true), happTapHold);
      expect(happLiveSortWait(now: t.add(const Duration(milliseconds: 100)), lastAt: t, tapAt: null, testing: false), const Duration(milliseconds: 200));
    });

    test('a running test and its last result cannot move a row under a finger', () {
      expect(happLiveSortDue(sameKey: true, testing: true, wasTesting: true, lastAt: t, now: t.add(happLiveSortEvery), held: true), isFalse);
      expect(happLiveSortDue(sameKey: true, testing: false, wasTesting: true, lastAt: t, now: t.add(happLiveSortEvery), held: true), isFalse);
      expect(happLiveSortDue(sameKey: true, testing: true, wasTesting: true, lastAt: t, now: t.add(happLiveSortEvery)), isTrue);
    });
  });

  group('the check says OK only when every signal agrees', () {
    const flag = r'\"45631641\":true';
    test('the flag, one country in both readings, a country the app is served in: OK', () {
      final v = happGeminiJudgeExact(status: 200, body: '$flag "vXmutd":"%.@.\\"NL\\"" ,2,1,200,"NLD"');
      expect(v.verdict, HappGeminiExact.ok);
      expect(v.country, 'NL');
    });

    test('two different countries: unknown, not OK', () {
      final v = happGeminiJudgeExact(status: 200, body: '$flag "vXmutd":"%.@.\\"NL\\"" ,2,1,200,"DEU"');
      expect(v.verdict, HappGeminiExact.unknown);
    });

    test('no country in the page: unknown, not OK', () {
      expect(happGeminiJudgeExact(status: 200, body: flag).verdict, HappGeminiExact.unknown);
    });

    test('a country the web app is served in but the Gemini app is not: unknown, not OK', () {
      expect(happGeminiAppCountries.contains('AF'), isFalse);
      expect(happGeminiJudgeExact(status: 200, body: '$flag ,2,1,200,"AFG"').verdict, HappGeminiExact.unknown);
    });

    test('the app list has the usual server countries and Türkiye, and not Russia', () {
      for (final c in ['TR', 'NL', 'DE', 'FI', 'US', 'GB', 'KZ', 'PL', 'SE', 'EE', 'LV', 'AE']) {
        expect(happGeminiAppCountries, contains(c));
      }
      for (final c in ['RU', 'BY', 'CN', 'IR']) {
        expect(happGeminiAppCountries, isNot(contains(c)));
      }
    });

    test('alpha-3 countries of the whole world are read', () {
      expect(happGeminiParsePage(',2,1,200,"MNE"').country, 'ME');
      expect(happGeminiParsePage(',2,1,200,"SRB"').country, 'RS');
    });
  });

  group('«Gemini не работает здесь»', () {
    tearDown(happGeminiManualMarks.clear);
    final now = DateTime(2026, 12, 4, 19);

    test('a hand mark makes the server blocked for the list and the Gemini mode, whatever the check said', () {
      final key = happGeminiKey('p', 'srv');
      final cache = {key: (verdict: HappGeminiVerdict.ok, ping: 80, at: now)};
      expect(happGeminiOf(cache, 'p', 'srv', now)?.verdict, HappGeminiVerdict.ok);
      happGeminiManualMarks[key] = now.add(happGeminiManualFor);
      expect(happGeminiOf(cache, 'p', 'srv', now)?.verdict, HappGeminiVerdict.blocked);
      expect(happGeminiWithin(cache, 'p', 'srv', now, const Duration(minutes: 20))?.verdict, HappGeminiVerdict.blocked);
      expect(happGeminiOf(cache, 'p', 'srv', now.add(const Duration(hours: 7)))?.verdict, isNot(HappGeminiVerdict.blocked));
    });

    test('the marks are kept between starts, ended ones dropped; the key is not «happify_gemini_…»', () {
      expect(happGeminiManualPrefKey.startsWith('happify_gemini_'), isFalse);
      final raw = happGeminiManualEncode({'a': now.add(const Duration(hours: 1)), 'b': now.subtract(const Duration(minutes: 1))}, now);
      final back = happGeminiManualDecode(raw, now);
      expect(back.keys, ['a']);
      expect(happGeminiManualDecode('garbage', now), isEmpty);
    });

    test('6 hours', () => expect(happGeminiManualFor, const Duration(hours: 6)));
  });

  group('what the phone itself gives away', () {
    test("Google's apps outside the tunnel: a problem", () {
      final f = happGeminiPhoneFindings(_report(apps: [_app('com.google.android.apps.bard'), _app('com.google.android.gms', inTunnel: false)]));
      expect(f.where((x) => x.level == HappFindingLevel.problem && x.ru.contains('мимо VPN')), isNotEmpty);
    });

    test('location access for Gemini / Google with location on: a problem; with location off: none', () {
      final apps = [_app('com.google.android.apps.bard', fine: true), _app('com.google.android.gms', fine: true)];
      expect(happGeminiPhoneFindings(_report(locationOn: true, apps: apps)).where((x) => x.ru.contains('геолокац')), isNotEmpty);
      expect(happGeminiPhoneFindings(_report(apps: apps)).where((x) => x.ru.contains('геолокац')), isEmpty);
      // Play services alone always has it: not reported
      expect(
        happGeminiPhoneFindings(_report(locationOn: true, apps: [_app('com.google.android.apps.bard'), _app('com.google.android.gms', fine: true)]))
            .where((x) => x.ru.contains('геолокац')),
        isEmpty,
      );
    });

    test('IPv6 kept in the tunnel below Android 13: shown as fixed; IPv6 outside with an IPv6 network: a problem', () {
      expect(happGeminiPhoneFindings(_report(sdk: 31, v6Blackholed: true)).where((x) => x.level == HappFindingLevel.fixed), isNotEmpty);
      expect(
        happGeminiPhoneFindings(_report(sdk: 31, v6Routed: false, underlyingIpv6: true)).where((x) => x.level == HappFindingLevel.problem),
        isNotEmpty,
      );
    });

    test('connected before the mode was turned on: reconnect', () {
      final r = happPhoneReportOf({'sdk': 34, 'connected_routing': true, 'gemini_mode': false, 'apps': <Object>[]});
      expect(happGeminiPhoneFindings(r).where((x) => x.ru.contains('переподключите')), isNotEmpty);
      expect(happGeminiPhoneFindings(r, modeOn: false).where((x) => x.ru.contains('переподключите')), isEmpty);
    });

    test('everything in order: no problem', () {
      expect(happGeminiPhoneFindings(_report()).where((x) => x.level == HappFindingLevel.problem), isEmpty);
    });

    test("the report is read from the channel's map", () {
      final r = happPhoneReportOf({
        'sdk': 31,
        'connected_routing': true,
        'v6_blackholed': true,
        'location_on': true,
        'apps': [
          {'package': 'com.google.android.apps.bard', 'installed': true, 'in_tunnel': true, 'fine_location': true},
        ],
      });
      expect(r.sdk, 31);
      expect(r.apps.single.fineLocation, isTrue);
      expect(r.v6Blackholed, isTrue);
    });
  });
}
