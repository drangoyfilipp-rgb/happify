import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happ_self_update.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_routing.dart';
import 'package:hiddify/features/happ/happify_server_sort.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_machine.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('update check (build-44)', () {
    test('reads the happify repo, not the old Happ one', () {
      expect(happReleasesLatestApiUrl, 'https://api.github.com/repos/drangoyfilipp-rgb/happify/releases/latest');
      expect(happReleasesPageUrl, contains('/drangoyfilipp-rgb/happify/'));
    });

    test('CI tags the release with the same number the APK is built with', () {
      final yml = File('.github/workflows/android.yml').readAsStringSync();
      expect(yml, contains(r'--build-number ${{ steps.build.outputs.number }}'));
      expect(yml, contains(r'tag_name: build-${{ steps.build.outputs.number }}'));
      expect(yml, contains(r'number=$((${{ github.run_number }} + 100))'));
      expect(yml, contains('prerelease: false'));
      expect(yml, contains("make_latest: 'true'"));
      expect(yml, isNot(contains(r'tag_name: build-${{ github.run_number }}')));
    });

    test('a release tagged with the running build number is not newer; the next one is', () {
      // run 6 builds versionCode 106 and tags build-106
      expect(happIsNewerBuild(remote: happBuildFromTag('build-106'), current: happRunningBuild('106')), isFalse);
      expect(happIsNewerBuild(remote: happBuildFromTag('build-107'), current: happRunningBuild('106')), isTrue);
    });
  });

  group('last server: the core is the truth while running', () {
    test('a tunnel already up when the app opened is never re-selected', () {
      final gate = HappRestoreGate();
      expect(gate.take(0, 'p1'), isFalse, reason: 'attached to a running core');
      // the restart signal on every return to the app: still nothing
      expect(gate.take(0, 'p1'), isFalse);
    });

    test('a connection the app started is restored once, not again on resume', () {
      final gate = HappRestoreGate();
      expect(gate.take(1, 'p1'), isTrue);
      expect(gate.take(1, 'p1'), isFalse, reason: 'the core restart signal of a resume');
      expect(gate.take(2, 'p1'), isTrue, reason: 'a new connection');
    });

    test('switching the profile while attached restores that profile', () {
      final gate = HappRestoreGate();
      expect(gate.take(0, 'p1'), isFalse);
      expect(gate.take(0, 'p2'), isTrue);
    });

    test('the target: pick-next first, never a tag of another profile, nothing when already in use', () {
      const tags = ['A', 'B', 'C'];
      expect(happRestoreTarget(tags: tags, selected: 'A', saved: 'B'), 'B');
      expect(happRestoreTarget(tags: tags, selected: 'B', saved: 'B'), isNull);
      expect(happRestoreTarget(tags: tags, selected: 'A', saved: 'B', pickNext: 'C'), 'C');
      expect(happRestoreTarget(tags: tags, selected: 'A', saved: 'X from another profile'), isNull);
      expect(happRestoreTarget(tags: tags, selected: 'A'), isNull);
    });

    test('the highlight: the core while running, the prefs only while disconnected; pins never', () {
      expect(happHighlightedServer(running: true, coreSelected: 'B', saved: 'A'), 'B');
      expect(happHighlightedServer(running: true, coreSelected: null, saved: 'A'), isNull);
      expect(happHighlightedServer(running: false, coreSelected: null, saved: 'A'), 'A');
    });

    test('pinning only orders: the pinned server is first, the selection is untouched', () {
      final order = happSortServers(
        [
          (tag: 'B', name: 'B', index: 0, ping: 50, country: null),
          (tag: 'A', name: 'A', index: 1, ping: 90, country: null),
        ],
        ProxiesSort.unsorted,
        {'A'},
      );
      expect(order, ['A', 'B']);
      expect(happHighlightedServer(running: true, coreSelected: 'B', saved: 'A'), 'B');
    });
  });

  group('Gemini check', () {
    test('a served page or a sign-in redirect is ok', () {
      expect(happGeminiAnswerOk(HappGeminiTarget.page, status: 200, body: '<html>Gemini</html>'), isTrue);
      expect(
        happGeminiAnswerOk(
          HappGeminiTarget.page,
          status: 302,
          location: 'https://accounts.google.com/ServiceLogin?continue=x',
        ),
        isTrue,
      );
    });

    test('403, 451, 5xx, no answer and region pages are not ok (build-106: only some of them blocked)', () {
      expect(happGeminiAnswerOk(HappGeminiTarget.page, status: 403), isFalse);
      expect(happGeminiAnswerOk(HappGeminiTarget.page, status: 451), isFalse);
      expect(happGeminiAnswerOk(HappGeminiTarget.page, status: 503), isFalse);
      expect(happGeminiAnswerOk(HappGeminiTarget.page, status: 0), isFalse, reason: 'timeout');
      expect(happGeminiJudge(HappGeminiTarget.page, status: 0), HappGeminiAnswer.none, reason: 'a timeout is not a block');
      expect(happGeminiJudge(HappGeminiTarget.page, status: 503), HappGeminiAnswer.none);
      expect(
        happGeminiAnswerOk(
          HappGeminiTarget.page,
          status: 302,
          location: 'https://gemini.google.com/faq?hl=ru#unsupported',
        ),
        isFalse,
      );
      expect(
        happGeminiAnswerOk(
          HappGeminiTarget.page,
          status: 302,
          location: 'https://www.google.com/sorry/index?continue=',
        ),
        isFalse,
      );
      expect(
        happGeminiAnswerOk(
          HappGeminiTarget.page,
          status: 200,
          body: "Gemini isn't currently supported in your country.",
        ),
        isFalse,
      );
      expect(happGeminiAnswerOk(HappGeminiTarget.page, status: 200, body: 'Gemini недоступен в вашей стране'), isFalse);
    });

    test('the API: a 403 for a call without a key is fine, a location error is not', () {
      expect(
        happGeminiAnswerOk(HappGeminiTarget.api, status: 403, body: '{"error":{"status":"PERMISSION_DENIED"}}'),
        isTrue,
      );
      expect(
        happGeminiAnswerOk(
          HappGeminiTarget.api,
          status: 400,
          body:
              '{"error":{"message":"User location is not supported for the API use.","status":"FAILED_PRECONDITION"}}',
        ),
        isFalse,
      );
      expect(happGeminiAnswerOk(HappGeminiTarget.api, status: 0), isFalse);
    });

    test('ping is the median of the answers', () {
      expect(happMedianPing([120, 80, 100]), 100);
      expect(happMedianPing([120, null, 80]), 100);
      expect(happMedianPing([null, null, null]), -1);
      expect(happMedianPing([-1, 0, 300]), 300);
    });

    test('a server checked through the API only: reachable when a Gemini host answers, else no answer', () {
      expect(happGeminiFromReach(reach: [120, 200]), HappGeminiVerdict.reachable);
      expect(happGeminiFromReach(reach: [120, null]), HappGeminiVerdict.reachable);
      expect(happGeminiFromReach(reach: [null, null]), HappGeminiVerdict.noAnswer);
    });

    test('results last 15 minutes, per subscription', () {
      final at = DateTime(2026, 12, 3, 12);
      final cache = {happGeminiKey('p1', 'A'): (verdict: HappGeminiVerdict.ok, ping: 90, at: at)};
      expect(happGeminiOf(cache, 'p1', 'A', at.add(const Duration(minutes: 14)))?.ping, 90);
      expect(happGeminiOf(cache, 'p1', 'A', at.add(const Duration(minutes: 16))), isNull);
      expect(happGeminiOf(cache, 'p2', 'A', at), isNull);
    });

    test('sort: pinned first, then Gemini ok, reachable, untested, failed; then ping; then order', () {
      final items = <HappSortItem>[
        (tag: 'fail-fast', name: 'a', index: 0, ping: 10, country: null),
        (tag: 'ok-slow', name: 'b', index: 1, ping: 300, country: null),
        (tag: 'ok-fast', name: 'c', index: 2, ping: 50, country: null),
        (tag: 'untested', name: 'd', index: 3, ping: 20, country: null),
        (tag: 'reach', name: 'e', index: 4, ping: 40, country: null),
        (tag: 'pinned-fail', name: 'f', index: 5, ping: 500, country: null),
      ];
      final g = {'fail-fast': 3, 'ok-slow': 0, 'ok-fast': 0, 'reach': 1, 'pinned-fail': 3};
      expect(happSortServersGemini(items, g, {'pinned-fail'}), [
        'pinned-fail',
        'ok-fast',
        'ok-slow',
        'reach',
        'untested',
        'fail-fast',
      ]);
    });

    test('the request really goes through the proxy port, redirects are not followed', () async {
      // a stand-in for the core's local port: answers a plain-HTTP proxy request with a redirect
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final seen = <String>[];
      proxy.listen((req) async {
        seen.add(req.uri.toString());
        req.response
          ..statusCode = 302
          ..headers.set(HttpHeaders.locationHeader, 'https://gemini.google.com/faq?unsupported');
        await req.response.close();
      });
      try {
        final r = await happGeminiFetch('http://gemini.test/app', port: proxy.port);
        expect(seen, ['http://gemini.test/app'], reason: 'the absolute URL reached the proxy');
        expect(r.status, 302);
        expect(
          happGeminiAnswerOk(HappGeminiTarget.page, status: r.status, location: r.location, body: r.body),
          isFalse,
        );
        expect(r.ms, greaterThanOrEqualTo(0));
        expect(
          happGeminiJudge(HappGeminiTarget.page, status: r.status, location: r.location, body: r.body),
          HappGeminiAnswer.blocked,
        );
      } finally {
        await proxy.close(force: true);
      }
    });

    test('no answer from the proxy is a failure, within the timeout', () async {
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      final r = await happGeminiFetch('http://gemini.test/app', port: port, timeout: const Duration(seconds: 1));
      expect(r.status, 0);
      expect(happGeminiAnswerOk(HappGeminiTarget.page, status: r.status), isFalse);
    });

    test('routing: Gemini goes through the VPN ahead of any direct list', () {
      final rules = happRoutingRules({
        'RouteOrder': 'block-proxy-direct',
        'DirectSites': ['geosite:category-ru'],
        'DirectIp': ['geoip:direct'],
      });
      final names = [for (final r in rules) r.name];
      final gemini = names.indexOf('happify:gemini-proxy');
      expect(gemini, greaterThanOrEqualTo(0));
      expect(gemini, lessThan(names.indexOf('happify:direct-sites')));
      expect(rules[gemini].outbound, Outbound.proxy);
      expect(rules[gemini].domainSuffixes, contains('gemini.google.com'));
    });
  });

  group('hidden servers', () {
    test('per subscription, the active one always stays', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await happSetHiddenServers(prefs, 'p1', {'A', 'B'});
      expect(happHiddenServers(prefs, 'p1'), {'A', 'B'});
      expect(happHiddenServers(prefs, 'p2'), isEmpty);
      expect(happVisibleServers(['A', 'B', 'C'], happHiddenServers(prefs, 'p1'), active: 'B'), ['B', 'C']);
      await happSetHiddenServers(prefs, 'p1', {});
      expect(prefs.getString(happHiddenServersKey('p1')), isNull);
    });
  });

  group('failover: replacements are verified', () {
    HappFailoverMachine downAndSwitched(String to) {
      final m = HappFailoverMachine();
      final now = DateTime(2026, 12, 3, 12);
      m.start(current: 'Прага', currentIsGroup: false);
      for (var i = 0; i < 3; i++) {
        m.onProbe(ok: false, now: now);
      }
      expect(m.onDirect(ok: true, now: now).pickReplacement, isTrue);
      final step = m.onReplacement(to, now: now);
      expect(step.switchTo, to);
      expect(m.verifying, isTrue);
      return m;
    }

    test('one blip on the user\'s server never switches', () {
      final m = HappFailoverMachine();
      final now = DateTime(2026, 12, 3, 12);
      m.start(current: 'Прага', currentIsGroup: false);
      final s = m.onProbe(ok: false, now: now);
      expect(s.pickReplacement, isFalse);
      expect(s.checkDirect, isFalse);
      expect(m.onProbe(ok: true, now: now).level, HappLiveness.ok);
      expect(m.current, 'Прага');
    });

    test('a replacement that answers stays', () {
      final m = downAndSwitched('Хельсинки');
      final s = m.onProbe(ok: true, now: DateTime(2026, 12, 3, 12, 1));
      expect(s.level, HappLiveness.ok);
      expect(m.verifying, isFalse);
      expect(m.current, 'Хельсинки');
    });

    test('a dead replacement: rechecked once quickly, then marked bad and the next one is picked', () {
      final m = downAndSwitched('Хельсинки');
      final now = DateTime(2026, 12, 3, 12, 0, 10);
      final first = m.onProbe(ok: false, now: now);
      expect(first.pickReplacement, isFalse);
      expect(first.probeIn, const Duration(seconds: 3));
      final second = m.onProbe(ok: false, now: now);
      expect(second.pickReplacement, isTrue, reason: 'the internet was checked moments ago');
      expect(second.checkDirect, isFalse);
      expect(m.isBad('Хельсинки', now), isTrue);
      expect(m.isBad('Прага', now), isTrue);
    });

    test('at most maxHops replacements in a row, then it waits', () {
      final m = downAndSwitched('B');
      var now = DateTime(2026, 12, 3, 12);
      for (final next in ['C', 'D']) {
        m.onProbe(ok: false, now: now);
        expect(m.onProbe(ok: false, now: now).pickReplacement, isTrue);
        m.onReplacement(next, now: now);
        now = now.add(const Duration(seconds: 10));
      }
      m.onProbe(ok: false, now: now);
      final giveUp = m.onProbe(ok: false, now: now);
      expect(giveUp.pickReplacement, isFalse);
      expect(giveUp.level, HappLiveness.bad);
      expect(giveUp.probeIn, isNotNull);
    });

    test('ranking: every live server best first, the dead and excluded ones never', () {
      const servers = <HappFailoverServer>[
        (tag: 'cur', family: 'reality', country: 'CZ'),
        (tag: 'fast', family: 'reality', country: 'FI'),
        (tag: 'slow', family: 'reality', country: 'SE'),
        (tag: 'dead', family: 'reality', country: 'DE'),
        (tag: 'bad', family: 'reality', country: 'NL'),
      ];
      final ranked = happRankReplacements(
        current: 'cur',
        servers: servers,
        delays: {'fast': 80, 'slow': 300, 'dead': null, 'bad': 50},
        exclude: {'bad'},
      );
      expect([for (final r in ranked) r.tag], ['fast', 'slow']);
    });

    test('a candidate is confirmed only when every re-test answered', () {
      expect(happCandidateConfirmed([90, 110]), isTrue);
      expect(happCandidateConfirmed([90, null]), isFalse);
      expect(happCandidateConfirmed([]), isFalse);
    });

    test('a user pick ends any verification', () {
      final m = downAndSwitched('Хельсинки');
      m.userSelected('Стокгольм', isGroup: false);
      expect(m.verifying, isFalse);
      expect(m.hops, 0);
    });
  });
}
