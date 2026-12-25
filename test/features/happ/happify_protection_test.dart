import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happify_protection.dart';
import 'package:hiddify/features/happ/happify_routing.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';

void main() {
  final preset = [Rule(name: 'proxy-sites', enabled: true, outbound: Outbound.proxy, domains: ['youtube.com'])];

  group('«Защита (экспериментально)»', () {
    test('the firewall refuses every connection of the apps chosen, and nothing when off or empty', () {
      final rule = happFirewallRule(enabled: true, apps: ['com.example.a', 'com.example.b'])!;
      expect(rule.outbound, Outbound.block);
      expect(rule.packageNames, ['com.example.a', 'com.example.b']);
      expect(happFirewallRule(enabled: false, apps: ['com.example.a']), isNull);
      expect(happFirewallRule(enabled: true, apps: const []), isNull);
    });

    test('the list keeps one line per app', () {
      expect(happFirewallList(' a\n\nb\na \n'), ['a', 'b']);
    });

    test('the tracker rule blocks its lists only when on', () {
      expect(happTrackersRule(enabled: false), isNull);
      final rule = happTrackersRule(enabled: true)!;
      expect(rule.outbound, Outbound.block);
      expect(rule.ruleSets, happTrackerRuleSets);
      expect(rule.ruleSets.every((u) => u.endsWith('.srs')), isTrue);
    });

    test('the firewall goes first, the trackers right after the ads, before the routing profile', () {
      final rules = happComposeRouteRules(
        geminiMode: false,
        blockAds: true,
        preset: preset,
        own: const [],
        firewall: happFirewallRule(enabled: true, apps: ['com.example.a']),
        trackers: happTrackersRule(enabled: true),
      );
      expect(rules.map((r) => r.name), ['happify:firewall', 'happify:block-ads', 'happify:block-trackers', 'proxy-sites']);
      expect(rules.map((r) => r.listOrder), [0, 1, 2, 3]);
    });

    test('off, nothing changes', () {
      final rules = happComposeRouteRules(geminiMode: false, blockAds: false, preset: preset, own: const []);
      expect(rules.map((r) => r.name), ['proxy-sites']);
    });

    test('traffic by app counts each connection once and only what it added since', () {
      final byApp = <String, HappAppTraffic>{};
      final seen = <String, ({int up, int down})>{};
      Map<String, dynamic> c(String id, String? path, int up, int down) => {
        'id': id,
        'upload': up,
        'download': down,
        'metadata': {'processPath': path},
      };
      happAddConnections([c('1', 'com.example.a', 10, 100), c('2', null, 1, 1)], byApp, seen);
      happAddConnections([c('1', 'com.example.a', 30, 150)], byApp, seen);
      expect(byApp['com.example.a']!.upload, 30);
      expect(byApp['com.example.a']!.download, 150);
      expect(byApp['com.example.a']!.connections, 1);
      expect(byApp['']!.total, 2);
    });
  });
}
