import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_machine.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_runtime.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';

void main() {
  group('the protocol label comes from the config, never the name (build-114)', () {
    Map<String, Object?> sb(String type, {String? transport, String? security}) => {
      'type': type,
      'tag': 'Лондон VLESS gRPC Reality',
      'transport': ?(transport == null ? null : {'type': transport}),
      'tls': ?(security == null
          ? null
          : {
              'enabled': true,
              if (security == 'reality') 'reality': {'enabled': true},
            }),
    };

    test('VLESS with every transport and security', () {
      expect(happSubtitle(sb('vless', transport: 'grpc', security: 'reality')), 'VLESS · gRPC · Reality');
      expect(happSubtitle(sb('vless', security: 'reality')), 'VLESS · TCP · Reality');
      expect(happSubtitle(sb('vless', transport: 'ws', security: 'tls')), 'VLESS · WS · TLS');
      expect(happSubtitle(sb('vless', transport: 'xhttp', security: 'reality')), 'VLESS · XHTTP · Reality');
      expect(happSubtitle(sb('vless', transport: 'httpupgrade', security: 'tls')), 'VLESS · HTTPUpgrade · TLS');
      expect(happSubtitle(sb('vless')), 'VLESS · TCP');
      expect(happSubtitle(sb('vmess', transport: 'ws')), 'VMess · WS');
      expect(happSubtitle(sb('trojan', security: 'tls')), 'Trojan · TCP · TLS');
    });

    test('protocols without a transport choice: the name alone', () {
      expect(happSubtitle(sb('hysteria2', security: 'tls')), 'Hysteria2');
      expect(happSubtitle(sb('shadowsocks')), 'Shadowsocks');
      expect(happSubtitle(sb('tuic', security: 'tls')), 'TUIC');
      expect(happSubtitle(sb('wireguard')), 'WireGuard');
    });

    test('the Xray shape (protocol, streamSettings) and an «xray» outbound holding one', () {
      final x = {
        'protocol': 'vless',
        'streamSettings': {'network': 'grpc', 'security': 'reality'},
      };
      expect(happSubtitle(x), 'VLESS · gRPC · Reality');
      expect(
        happSubtitle({
          'type': 'xray',
          'tag': 'a',
          'xconfig': {
            'outbounds': [x, {'protocol': 'freedom'}],
          },
        }),
        'VLESS · gRPC · Reality',
      );
      expect(happSubtitle({'protocol': 'vless', 'streamSettings': {'network': 'splithttp', 'security': 'tls'}}), 'VLESS · XHTTP · TLS');
    });

    test('unknown: the raw type, never nothing', () {
      expect(happSubtitle({'type': 'naive'}), 'NAIVE · TCP');
      expect(happSubtitle({'type': ''}), '—');
    });

    test('a gRPC server in a subscription gets its label and transport detail', () {
      final servers = happServersOf(
        '{"outbounds":[{"type":"vless","tag":"Лондон VLESS gRPC Reality","server":"1.2.3.4","server_port":443,'
        '"transport":{"type":"grpc","service_name":"x"},"tls":{"enabled":true,"reality":{"enabled":true}}}]}',
      );
      expect(servers.single.subtitle, 'VLESS · gRPC · Reality');
      expect(servers.single.detail, 'gRPC');
      expect(servers.single.type, 'vless');
    });

    test('the failover still tells the families apart from the new labels', () {
      expect(happProtocolFamily('vless', 'VLESS · gRPC · Reality'), 'reality');
      expect(happProtocolFamily('vless', 'VLESS · WS · TLS'), 'vless-tls');
      expect(happProtocolFamily('trojan', 'Trojan · TCP · TLS'), 'trojan-tls');
      expect(happProtocolFamily('vless', 'VLESS · TCP'), 'vless');
      expect(happProtocolFamily('vless', 'VLESS · XHTTP'), 'vless');
    });
  });

  group('the order candidates are raced in (build-114)', () {
    test('fastest answered first, unmeasured next, dead by the list after, stale-bad last but kept', () {
      expect(
        happCandidateOrder(
          tags: ['a', 'b', 'c', 'd', 'e'],
          ms: {'a': 300, 'b': 120, 'c': null, 'd': null, 'e': 50},
          dead: {'d'},
          bad: {'e'},
        ),
        ['b', 'a', 'c', 'd', 'e'],
      );
    });

    test('the Gemini mode: Gemini-OK first, blocked never', () {
      expect(
        happCandidateOrder(tags: ['a', 'b', 'c'], ms: {'a': 50, 'b': 400, 'c': 10}, gemini: {'b'}, blocked: {'c'}),
        ['b', 'a'],
      );
    });

    test('the race is small and quick', () {
      expect(happRaceBatch, lessThanOrEqualTo(4));
      expect(happRaceTimeout, lessThanOrEqualTo(const Duration(seconds: 3)));
      expect(happPickBudget, lessThanOrEqualTo(const Duration(seconds: 15)));
      expect(happTrialMax, lessThanOrEqualTo(3));
    });
  });

  group('a manual pick and the groups (build-114, screenshots 17:26)', () {
    OutboundInfo item(String tag, {bool group = false, String type = 'vless'}) =>
        OutboundInfo(tag: tag, type: type, isGroup: group, isVisible: true, urlTestDelay: 100);

    test('groups are never failover candidates: lowest, balance, a subscription\'s own auto-select', () {
      final items = [
        item('lowest', group: true, type: 'urltest'),
        item('balance', group: true, type: 'loadbalance'),
        // the core may not flag a subscription's own groups
        item('🤖 Автовыбор', type: 'urltest'),
        item('RU→EU', type: 'selector'),
        item('balance'),
        item('Лондон'),
        item('Стокгольм'),
        OutboundInfo(tag: 'скрытый §hide§', type: 'vless', isVisible: false),
      ];
      expect(happFailoverPool(items, current: 'Лондон'), ['Стокгольм']);
      expect(happIsGroupItem(item('balance')), isTrue);
      expect(happIsGroupItem(item('Лондон')), isFalse);
    });

    test('a pick by hand is held 60 s: misses never switch meanwhile, only after the hold', () {
      final m = HappFailoverMachine();
      final t0 = DateTime(2026, 12, 4, 17, 26);
      m.start(current: 'Прага', currentIsGroup: false);
      m.userSelected('Лондон', isGroup: false, now: t0);
      var now = t0;
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(seconds: 10));
        final step = m.onProbe(ok: false, now: now);
        expect(step.checkDirect, isFalse, reason: 'held at ${now.difference(t0).inSeconds} s');
        expect(step.pickReplacement, isFalse);
        expect(step.switchTo, isNull);
        expect(m.current, 'Лондон');
        expect(step.probeIn, lessThanOrEqualTo(const Duration(seconds: 10)));
      }
      // past the hold and still dead: now the usual way (is it the server or the internet?)
      now = t0.add(const Duration(seconds: 61));
      expect(m.userHeld(now), isFalse);
      final step = m.onProbe(ok: false, now: now);
      expect(step.checkDirect, isTrue);
    });

    test('something selecting another server seconds after the pick: the pick is put back, once', () {
      final m = HappFailoverMachine();
      final t0 = DateTime(2026, 12, 4, 17, 26);
      m.start(current: 'Прага', currentIsGroup: false);
      m.userSelected('Лондон', isGroup: false, now: t0);
      m.coreSelected('balance', isGroup: true, now: t0.add(const Duration(seconds: 3)));
      final back = m.reassertPick(now: t0.add(const Duration(seconds: 5)))!;
      expect(back.switchTo, 'Лондон');
      expect(back.returning, isTrue);
      expect(m.current, 'Лондон');
      // never a tug of war
      m.coreSelected('balance', isGroup: true, now: t0.add(const Duration(seconds: 8)));
      expect(m.reassertPick(now: t0.add(const Duration(seconds: 10))), isNull);
      expect(m.current, 'balance');
    });

    test('after the hold another selection is just the server in use', () {
      final m = HappFailoverMachine();
      final t0 = DateTime(2026, 12, 4, 17, 26);
      m.start(current: 'Прага', currentIsGroup: false);
      m.userSelected('Лондон', isGroup: false, now: t0);
      m.coreSelected('Стокгольм', isGroup: false, now: t0.add(const Duration(seconds: 61)));
      expect(m.reassertPick(now: t0.add(const Duration(seconds: 63))), isNull);
      expect(m.current, 'Стокгольм');
    });

    test('the core up on balance while the user\'s pick is a server: back to the server at once', () {
      final m = HappFailoverMachine();
      final step = m.start(current: 'balance', currentIsGroup: true, preferred: 'Лондон', preferredIsGroup: false, restoreFromGroup: true);
      expect(step.switchTo, 'Лондон');
      expect(m.current, 'Лондон');
      expect(m.currentIsGroup, isFalse);
      // the user's own balance stays balance
      final own = HappFailoverMachine();
      expect(own.start(current: 'balance', currentIsGroup: true, preferred: 'balance', preferredIsGroup: true, restoreFromGroup: true).switchTo, isNull);
      // «Запоминать сервер» off: nothing restored
      expect(HappFailoverMachine().start(current: 'balance', currentIsGroup: true, preferred: 'Лондон', preferredIsGroup: false).switchTo, isNull);
    });

    test('a dead group the user did not choose is replaced by a real server; their own group is left to itself', () {
      final t = DateTime(2026, 12, 4, 17, 30);
      final m = HappFailoverMachine();
      m.start(current: 'balance', currentIsGroup: true, preferred: 'Лондон', preferredIsGroup: false);
      expect(m.onDirect(ok: true, now: t).pickReplacement, isTrue);
      final own = HappFailoverMachine();
      own.start(current: 'balance', currentIsGroup: true);
      final step = own.onDirect(ok: true, now: t);
      expect(step.pickReplacement, isFalse);
      expect(step.refreshGroup, isTrue);
    });

    test('the restore waits out the old subscription\'s list (at most 30 s), never takes it as done', () {
      final t = DateTime(2026, 12, 4, 17, 26);
      final until = t.add(happRestoreWaitMax);
      expect(happRestoreWait(tags: ['lowest', 'balance', 'DoDo 1'], want: 'Lite 1', now: t, until: until), isTrue);
      expect(happRestoreWait(tags: ['lowest', 'balance', 'Lite 1'], want: 'Lite 1', now: t, until: until), isFalse);
      expect(happRestoreWait(tags: ['DoDo 1'], want: 'Lite 1', now: until.add(const Duration(seconds: 1)), until: until), isFalse);
      expect(happRestoreWait(tags: ['DoDo 1'], want: null, now: t, until: until), isFalse);
    });
  });

  group('labels for every subscription shape (build-114: «VLESS | JSON» on LiteVPN)', () {
    test('an Xray JSON array (each config named by its remarks)', () {
      final servers = happServersOf(
        '[{"remarks":"🇳🇱 Амстердам","outbounds":[{"protocol":"vless","tag":"proxy",'
        '"settings":{"vnext":[{"address":"1.2.3.4","port":443}]},'
        '"streamSettings":{"network":"xhttp","security":"tls"}},{"protocol":"freedom","tag":"direct"}]},'
        '{"remarks":"🇫🇮 Хельсинки","outbounds":[{"protocol":"vless","streamSettings":{"network":"grpc","security":"reality"}}]}]',
      );
      expect(servers.map((s) => s.tag), ['🇳🇱 Амстердам', '🇫🇮 Хельсинки']);
      expect(servers.map((s) => s.subtitle), ['VLESS · XHTTP · TLS', 'VLESS · gRPC · Reality']);
      expect(servers.first.host, '1.2.3.4');
      expect(servers.first.port, 443);
      for (final s in servers) {
        expect(s.subtitle, isNot(contains('JSON')));
      }
    });

    test('share links, plain or base64', () {
      const links =
          'vless://uuid@5.6.7.8:443?type=xhttp&security=tls&sni=x#%F0%9F%87%A9%F0%9F%87%AA%20Франкфурт\n'
          'vless://uuid@[2001:db8::1]:8443?type=grpc&security=reality#Лондон\n'
          'trojan://pw@9.9.9.9:443#Trojan%201\n'
          'hysteria2://pw@1.1.1.1:443#Hy\n'
          'ss://YWVzLTI1Ni1nY206cHc@2.2.2.2:8388#SS';
      for (final text in [links, base64.encode(utf8.encode(links))]) {
        final servers = happServersOf(text);
        expect(servers.map((s) => s.tag), ['🇩🇪 Франкфурт', 'Лондон', 'Trojan 1', 'Hy', 'SS']);
        expect(servers.map((s) => s.subtitle), ['VLESS · XHTTP · TLS', 'VLESS · gRPC · Reality', 'Trojan · TCP · TLS', 'Hysteria2', 'Shadowsocks']);
        expect(servers[0].host, '5.6.7.8');
        expect(servers[1].host, '2001:db8::1');
        expect(servers[1].port, 8443);
      }
    });

    test('vmess links', () {
      final body = base64.encode(utf8.encode(jsonEncode({'ps': 'VM', 'add': '3.3.3.3', 'port': '443', 'net': 'ws', 'tls': 'tls'})));
      final s = happServersOf('vmess://$body').single;
      expect(s.tag, 'VM');
      expect(s.subtitle, 'VMess · WS · TLS');
    });

    test('a row finds its label by the core\'s tag with a suffix or without the flag', () {
      final servers = happServersOf('vless://u@1.1.1.1:443?type=xhttp&security=tls#%F0%9F%87%A9%F0%9F%87%AA%20Франкфурт');
      final byTag = {for (final s in servers) s.tag: s};
      final byName = {for (final s in servers) happCleanName(s.tag): s};
      expect(happServerDetail(byTag, byName, '🇩🇪 Франкфурт')?.subtitle, 'VLESS · XHTTP · TLS');
      expect(happServerDetail(byTag, byName, '🇩🇪 Франкфурт § 1')?.subtitle, 'VLESS · XHTTP · TLS');
      expect(happServerDetail(byTag, byName, 'Другой'), isNull);
    });

    test('the sing-box shape still reads as before', () {
      final s = happServersOf('{"outbounds":[{"type":"vless","tag":"A","transport":{"type":"xhttp"},"tls":{"enabled":true}},'
          '{"type":"urltest","tag":"auto"},{"type":"direct","tag":"direct"}]}');
      expect(s.map((e) => e.tag), ['A']);
      expect(s.single.subtitle, 'VLESS · XHTTP · TLS');
    });
  });

  test('the rows the core listed last stay while its list reloads; nothing when not running', () {
    final a = OutboundGroup(tag: 'select', selected: 'A', items: [OutboundInfo(tag: 'A', isVisible: true)]);
    final b = OutboundGroup(tag: 'select', selected: 'B', items: [OutboundInfo(tag: 'B', isVisible: true)]);
    expect(happLiveOrLast(live: null, last: a, activeAndRunning: true), same(a));
    expect(happLiveOrLast(live: OutboundGroup(tag: 'select'), last: a, activeAndRunning: true), same(a));
    expect(happLiveOrLast(live: b, last: a, activeAndRunning: true), same(b));
    expect(happLiveOrLast(live: null, last: a, activeAndRunning: false), isNull);
  });
}
