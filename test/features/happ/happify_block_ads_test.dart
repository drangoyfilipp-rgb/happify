import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happify_routing.dart';
import 'package:hiddify/features/route_rules/notifier/rules_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';

void main() {
  final roscom = happRoutingRules({
    'RouteOrder': 'block-proxy-direct',
    'BlockSites': ['geosite:category-ads'],
    'ProxySites': ['geosite:youtube'],
    'DirectSites': ['geosite:category-ru'],
    'DirectIp': ['geoip:direct'],
  });
  final own = [
    BuiltinRule.bypassLan.rule..enabled = true,
    BuiltinRule.blockAds.rule..enabled = true,
    BuiltinRule.bypassRegion.rule..enabled = true,
    Rule(name: 'mine', enabled: true, outbound: Outbound.direct, domains: ['example.com']),
  ];

  group('«Блокировать рекламу»', () {
    test('the ad rule refuses the ad, malware and phishing lists', () {
      final rule = happBlockAdsRule();
      expect(rule.name, 'happify:block-ads');
      expect(rule.enabled, isTrue);
      expect(rule.outbound, Outbound.block);
      expect(rule.ruleSets, BuiltinRule.blockAds.rule.ruleSets);
      expect(rule.ruleSets.any((u) => u.endsWith('/geosite-category-ads-all.srs')), isTrue);
    });

    test('goes before the routing profile and the user rules, after the Gemini mode', () {
      final rules = happComposeRouteRules(geminiMode: true, blockAds: true, preset: roscom, own: own);
      final names = rules.map((r) => r.name).toList();
      expect(names.take(3), ['happify:gemini-mode-no-quic', 'happify:gemini-mode-google', 'happify:block-ads']);
      expect(names.indexOf('happify:block-ads'), lessThan(names.indexOf('happify:direct-sites')));
      // the built-in «Block ads» row is the same rule, so it is not sent twice
      expect(names, isNot(contains(BuiltinRule.blockAds.key)));
      // the profile replaces the region rule, as before
      expect(names, isNot(contains(BuiltinRule.bypassRegion.key)));
      expect(names, containsAll([BuiltinRule.bypassLan.key, 'mine']));
      expect([for (final r in rules) r.listOrder], List.generate(rules.length, (i) => i));
    });

    test("off: nothing added, the built-in row stays the user's", () {
      final rules = happComposeRouteRules(geminiMode: false, blockAds: false, preset: roscom, own: own);
      final names = rules.map((r) => r.name).toList();
      expect(names, isNot(contains('happify:block-ads')));
      expect(names, contains(BuiltinRule.blockAds.key));
      expect(names.first, roscom.first.name);
    });

    test('works without a routing profile too; the region rule stays then', () {
      final rules = happComposeRouteRules(geminiMode: false, blockAds: true, preset: const [], own: own);
      final names = rules.map((r) => r.name).toList();
      expect(names.first, 'happify:block-ads');
      expect(names, contains(BuiltinRule.bypassRegion.key));
    });

    test('the diagnostics rule stays last', () {
      final diag = Rule(name: 'happify:diag', enabled: true, outbound: Outbound.proxy);
      final rules = happComposeRouteRules(geminiMode: false, blockAds: true, preset: roscom, own: own, diag: diag);
      expect(rules.last.name, 'happify:diag');
    });
  });
}
