import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happ_switch_guard.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_offline_ping.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
import 'package:hiddify/features/happ/reliability/happ_user_pick.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_data_providers.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// «Лучшие для Gemini»: every server of a subscription tested THROUGH that server for Gemini — the
// web app, the Android app's API — and for its ping (the median of 3). Google decides by the
// address it sees: a server in a country Gemini does not serve gets a 403, a redirect to «not
// available in your country», or an error naming the location; that server is marked failed.
//
// Two ways through a server:
// - a real HTTP request (status, redirect, body) through the core's local proxy port. The port goes
//   through the selector, so it reaches the server in use: while connected that is the active one
//   only; while disconnected a proxy-only test core is started (as the offline ping does) and each
//   server is selected in it in turn — the user's connection is never touched;
// - while connected, the other servers by the core's API (/proxies/{name}/delay): the ping, and
//   whether Gemini's hosts answer through them at all. The API does not show the answer's status,
//   so such a server is only «reachable» (its exit country, when the core knows it, can still fail
//   it); disconnect for the full check of every one.

/// Everything the check asks, in one place.
abstract final class HappGeminiConfig {
  /// The web app: a full answer is judged (status, redirect, body).
  static const pageUrl = 'https://gemini.google.com/app';

  /// The API the apps use: any HTTP answer is fine (without a key it is a 403 «unregistered
  /// callers»), unless it names the location.
  static const apiUrl = 'https://generativelanguage.googleapis.com/v1beta/models';

  /// Hosts probed through the core's API for servers that can not get the full check.
  static const reachUrls = [pageUrl, 'https://generativelanguage.googleapis.com/'];

  /// Lower-case text in a redirect's target or the page that says Gemini is not served there.
  static const blockedMarkers = [
    'not supported in your country',
    'not available in your country',
    "isn't available in your country",
    'isn’t available in your country',
    "isn't supported in your country",
    'isn’t supported in your country',
    "isn't currently supported in your country",
    'isn’t currently supported in your country',
    'not available in your region',
    'unavailable in your region',
    'unsupported country',
    'unsupported_country',
    'unsupported-country',
    'unsupported_location',
    'user location is not supported',
    'location is not supported',
    'недоступен в вашей стране',
    'недоступно в вашей стране',
    'не поддерживается в вашей стране',
    'answer/13575153',
  ];

  /// Redirect targets that mean «not here» even without words: Google's block page and Gemini's
  /// FAQ, where an unsupported country is sent.
  static const blockedRedirects = ['/sorry/', 'gemini.google.com/faq', 'support.google.com/gemini'];

  /// Where Gemini apps are not offered (exit country by the core's IP info).
  static const unsupportedCountries = {'RU', 'BY', 'CN', 'HK', 'MO', 'IR', 'KP', 'SY', 'CU'};

  static const timeout = Duration(seconds: 4);
  static const parallel = 6;
  static const pings = 3;
  static const cacheFor = Duration(minutes: 15);
  static const bodyLimit = 256 * 1024;
}

enum HappGeminiVerdict {
  /// A real answer from Gemini through the server, and it serves there.
  ok,

  /// Gemini's hosts answer through the server; the region could not be checked (connected, not
  /// the server in use).
  reachable,

  /// Not through this server: blocked region, a 403, an error or no answer in time.
  fail,
}

/// One server's result: [ping] in ms (-1 no answer), when it was measured.
typedef HappGeminiResult = ({HappGeminiVerdict verdict, int ping, DateTime at});

/// The two kinds of address checked.
enum HappGeminiTarget { page, api }

bool _hasMarker(String text, List<String> markers) {
  final t = text.toLowerCase();
  return markers.any(t.contains);
}

/// Whether one HTTP answer through a server says Gemini works there. [status] 0: no answer
/// (timeout, refused, TLS error). [location]: a redirect's target; [body]: the start of the page.
bool happGeminiAnswerOk(HappGeminiTarget target, {required int status, String? location, String body = ''}) {
  if (status <= 0) return false;
  if (status == 451) return false;
  if (_hasMarker(body, HappGeminiConfig.blockedMarkers)) return false;
  final loc = location ?? '';
  if (loc.isNotEmpty &&
      (_hasMarker(loc, HappGeminiConfig.blockedMarkers) || _hasMarker(loc, HappGeminiConfig.blockedRedirects))) {
    return false;
  }
  if (status >= 500) return false;
  return switch (target) {
    // the API answers a call without a key with 400/401/403 wherever it is served
    HappGeminiTarget.api => true,
    // the page: served (200) or sent on to sign in (3xx); a 4xx is Google refusing this address
    HappGeminiTarget.page => status < 400,
  };
}

/// The median of the answered pings; -1 when none answered.
int happMedianPing(List<int?> pings) {
  final ok = [
    for (final p in pings)
      if (p != null && p > 0) p,
  ]..sort();
  if (ok.isEmpty) return -1;
  final mid = ok.length ~/ 2;
  return ok.length.isOdd ? ok[mid] : ((ok[mid - 1] + ok[mid]) / 2).round();
}

/// A server checked through the core's API only: [reach] the delays of [HappGeminiConfig.reachUrls]
/// (null: no answer), [country] its exit country when known.
HappGeminiVerdict happGeminiFromReach({required List<int?> reach, String? country}) {
  if (reach.isEmpty || reach.any((d) => d == null || d <= 0)) return HappGeminiVerdict.fail;
  if (country != null && HappGeminiConfig.unsupportedCountries.contains(country.toUpperCase())) {
    return HappGeminiVerdict.fail;
  }
  return HappGeminiVerdict.reachable;
}

/// The cache key of a server: per subscription, by a hash of its tag.
String happGeminiKey(String profileId, String tag) => '$profileId|${clipHash(tag)}';

/// [cache]'s result for [tag] of [profileId], while it is fresh.
HappGeminiResult? happGeminiOf(Map<String, HappGeminiResult> cache, String profileId, String tag, DateTime now) {
  final r = cache[happGeminiKey(profileId, tag)];
  if (r == null || now.difference(r.at) > HappGeminiConfig.cacheFor) return null;
  return r;
}

/// The results of the last 15 minutes, in memory.
final happGeminiCache = StateProvider<Map<String, HappGeminiResult>>((ref) => const {});

/// The servers being checked now, per profile id.
final happGeminiPending = StateProvider<Map<String, Set<String>>>((ref) => const {});

/// The subscriptions sorted «Лучшие для Gemini» (until their results go stale).
final happGeminiSorted = StateProvider<Set<String>>((ref) => const {});

void _pending(ProviderContainer ref, String profileId, Set<String>? tags) {
  final all = {...ref.read(happGeminiPending)};
  if (tags == null || tags.isEmpty) {
    all.remove(profileId);
  } else {
    all[profileId] = tags;
  }
  ref.read(happGeminiPending.notifier).state = all;
}

void _store(ProviderContainer ref, String profileId, String tag, HappGeminiResult result) {
  ref.read(happGeminiCache.notifier).state = {...ref.read(happGeminiCache), happGeminiKey(profileId, tag): result};
  final p = ref.read(happGeminiPending)[profileId];
  if (p != null) _pending(ref, profileId, {...p}..remove(tag));
}

void _snack(BuildContext context, String ru, String en) {
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(duration: const Duration(seconds: 3), content: Text(hr(context, ru, en))));
}

/// One GET through the local proxy port [port] ([secret]: its password, empty for none). Returns
/// the status (0 for no answer), the redirect target and the start of the body.
Future<({int status, String? location, String body, int ms})> happGeminiFetch(
  String url, {
  required int port,
  String secret = '',
  Duration timeout = HappGeminiConfig.timeout,
}) async {
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..findProxy = ((_) => secret.isEmpty ? 'PROXY 127.0.0.1:$port' : 'PROXY hiddify:$secret@127.0.0.1:$port')
    ..userAgent =
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';
  final watch = Stopwatch()..start();
  try {
    final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
    request
      ..followRedirects = false
      ..headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.8');
    final response = await request.close().timeout(timeout);
    final ms = watch.elapsedMilliseconds;
    final bytes = <int>[];
    await for (final chunk in response.timeout(timeout)) {
      bytes.addAll(chunk);
      if (bytes.length >= HappGeminiConfig.bodyLimit) break;
    }
    return (
      status: response.statusCode,
      location: response.headers.value(HttpHeaders.locationHeader),
      body: utf8.decode(bytes, allowMalformed: true),
      ms: ms,
    );
  } catch (_) {
    return (status: 0, location: null, body: '', ms: -1);
  } finally {
    client.close(force: true);
  }
}

/// The full check of the server the local port [port] goes through now: the ping (median of 3
/// requests to [testUrl]) and the Gemini page and API.
Future<HappGeminiResult> _fullCheck({required int port, required String secret, required String testUrl}) async {
  final pings = <int?>[];
  for (var i = 0; i < HappGeminiConfig.pings; i++) {
    final r = await happGeminiFetch(testUrl, port: port, secret: secret);
    pings.add(r.status > 0 ? r.ms : null);
    // a server that does not answer at all is not waited for three times
    if (i == 0 && r.status <= 0) break;
  }
  final ping = happMedianPing(pings);
  if (ping < 0) return (verdict: HappGeminiVerdict.fail, ping: -1, at: DateTime.now());
  final page = await happGeminiFetch(HappGeminiConfig.pageUrl, port: port, secret: secret);
  var ok = happGeminiAnswerOk(HappGeminiTarget.page, status: page.status, location: page.location, body: page.body);
  if (ok) {
    final api = await happGeminiFetch(HappGeminiConfig.apiUrl, port: port, secret: secret);
    ok = happGeminiAnswerOk(HappGeminiTarget.api, status: api.status, location: api.location, body: api.body);
  }
  return (verdict: ok ? HappGeminiVerdict.ok : HappGeminiVerdict.fail, ping: ping, at: DateTime.now());
}

String _secretOf(ProviderContainer ref) =>
    ref.read(ConfigOptions.localProxyAuth) ? ref.read(ConfigOptions.lanSharingPassword) : '';

final _inFlight = <String>{};

/// «Лучшие для Gemini» on a subscription card ([only]: one server, from its row's swipe). The rows
/// are sorted once, at the end, when the whole subscription was checked.
Future<void> happGeminiTest(BuildContext context, ProfileEntity profile, {String? only}) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  final runKey = '${profile.id}|${only ?? '*'}';
  if (!_inFlight.add(runKey)) return;
  try {
    final status = ref.read(connectionNotifierProvider).valueOrNull;
    final connected = status != null && status is! Disconnected;
    final active = ref.read(activeProfileProvider).valueOrNull;
    if (connected && active?.id != profile.id) {
      _snack(
        context,
        'Сейчас подключена другая подписка. Отключитесь, чтобы проверить эту',
        'Another subscription is connected. Disconnect to test this one',
      );
      return;
    }
    // a server pick in flight goes first (≤5 s)
    await HappSwitchActivity.waitIdle();
    final bool done;
    if (connected) {
      done = await _connected(context, ref, profile, only);
    } else {
      done = await _offline(context, ref, profile, only, active);
    }
    if (done && only == null) {
      ref.read(happGeminiSorted.notifier).state = {...ref.read(happGeminiSorted), profile.id};
      final now = DateTime.now();
      final cache = ref.read(happGeminiCache);
      final good = cache.entries.where(
        (e) => e.key.startsWith('${profile.id}|') && now.difference(e.value.at) < HappGeminiConfig.cacheFor,
      );
      final ok = good.where((e) => e.value.verdict != HappGeminiVerdict.fail).length;
      if (context.mounted) {
        _snack(
          context,
          ok == 0 ? 'Gemini не работает ни через один сервер' : 'Gemini работает через серверов: $ok. Лучшие сверху',
          ok == 0 ? 'Gemini works through no server' : 'Gemini works through $ok servers. Best on top',
        );
      }
    }
  } finally {
    _inFlight.remove(runKey);
    _pending(ref, profile.id, null);
  }
}

/// Connected to [profile]: the server in use gets the full check through the local port; every
/// other one is probed through the core's API, six at a time.
Future<bool> _connected(BuildContext context, ProviderContainer ref, ProfileEntity profile, String? only) async {
  final live = ref.read(proxiesOverviewNotifierProvider).valueOrNull;
  if (live == null || live.items.isEmpty) return false;
  final options = ref.read(ConfigOptions.singboxConfigOptions);
  final servers = [
    for (final p in live.items)
      if (!p.isGroup && p.isVisible && (only == null || p.tag == only)) p,
  ];
  if (servers.isEmpty) return false;
  _pending(ref, profile.id, {for (final s in servers) s.tag});
  final selected = live.selected;
  bool stillHere() => ref.read(serviceRunningProvider) && ref.read(activeProfileProvider).valueOrNull?.id == profile.id;

  final api = options.enableClashApi && options.webSecret.isNotEmpty
      ? HappClashApi(port: options.clashApiPort, secret: options.webSecret)
      : null;
  if (api == null && servers.any((s) => s.tag != selected)) {
    if (context.mounted) {
      _snack(
        context,
        'Проверю только текущий сервер. Отключитесь, чтобы проверить все',
        'Only the current server can be checked now. Disconnect to check every one',
      );
    }
  }

  Future<void> one(OutboundInfo s) async {
    if (!stillHere()) return;
    if (s.tag == selected && options.enableMixedPort) {
      _store(
        ref,
        profile.id,
        s.tag,
        await _fullCheck(port: options.mixedPort, secret: _secretOf(ref), testUrl: options.connectionTestUrl),
      );
      return;
    }
    if (api == null) return;
    Future<int?> probe(String url) async {
      try {
        return await api.delay(s.tag, url: url, timeout: HappGeminiConfig.timeout);
      } on HappClashUnavailable {
        return null;
      }
    }

    final pings = <int?>[];
    for (var i = 0; i < HappGeminiConfig.pings; i++) {
      final d = await probe(options.connectionTestUrl);
      pings.add(d);
      if (i == 0 && d == null) break;
    }
    final ping = happMedianPing(pings);
    if (ping < 0) {
      _store(ref, profile.id, s.tag, (verdict: HappGeminiVerdict.fail, ping: -1, at: DateTime.now()));
      return;
    }
    final reach = <int?>[for (final url in HappGeminiConfig.reachUrls) await probe(url)];
    final country = s.ipinfo.countryCode.isEmpty ? null : s.ipinfo.countryCode;
    _store(ref, profile.id, s.tag, (
      verdict: happGeminiFromReach(reach: reach, country: country),
      ping: ping,
      at: DateTime.now(),
    ));
  }

  var next = 0;
  Future<void> worker() async {
    while (next < servers.length && stillHere()) {
      final s = servers[next++];
      try {
        await one(s);
      } catch (_) {
        // one server's trouble never stops the rest
      }
    }
  }

  await Future.wait([for (var i = 0; i < HappGeminiConfig.parallel; i++) worker()]);
  return stillHere();
}

/// Nothing connected: a proxy-only test core with [profile]'s servers; each one selected in it in
/// turn and checked through its local port. The user's own connection does not exist meanwhile,
/// and connecting calls the test off at once.
Future<bool> _offline(
  BuildContext context,
  ProviderContainer ref,
  ProfileEntity profile,
  String? only,
  ProfileEntity? active,
) async {
  final core = ref.read(hiddifyCoreServiceProvider);
  if (!core.offlineTestSupported) {
    _snack(context, 'Подключитесь, чтобы проверить Gemini', 'Connect to test Gemini');
    return false;
  }
  if (core.offlineTest.busy) {
    _snack(context, 'Идёт другая проверка, подождите немного', 'Another test is running, wait a moment');
    return false;
  }
  final serversSub = ref.listen(happServersProvider(profile.id).future, (_, _) {});
  final List<HappServer> servers;
  try {
    servers = await serversSub.read();
  } catch (_) {
    return false;
  } finally {
    serversSub.close();
  }
  final tags = [
    for (final s in servers)
      if (only == null || s.tag == only) s.tag,
  ];
  if (tags.isEmpty) return false;
  final repo = ref.read(configOptionRepositoryProvider);
  final tested = repo.fullOptionsOverrided(profile.profileOverride()).toNullable();
  final restore = repo.fullOptionsOverrided((active ?? profile).profileOverride()).toNullable();
  if (tested == null || restore == null) return false;
  final SingboxConfigOption options = happOfflineTestOptions(tested).copyWith(enableMixedPort: true);
  final secret = _secretOf(ref);
  _pending(ref, profile.id, tags.toSet());
  final result = await core.offlineTestCore<bool>(
    path: ref.read(profilePathResolverProvider).file(profile.id).path,
    name: profile.name,
    testOptions: options,
    restoreOptions: restore,
    partial: () => true,
    body: (fg) async {
      for (final tag in tags) {
        if (core.offlineTest.cancelled) return true;
        try {
          final picked = await fg.selectOutbound(
            SelectOutboundRequest(groupTag: happMainSelectorTag, outboundTag: tag),
          );
          if (picked.code != ResponseCode.OK) {
            _store(ref, profile.id, tag, (verdict: HappGeminiVerdict.fail, ping: -1, at: DateTime.now()));
            continue;
          }
          _store(
            ref,
            profile.id,
            tag,
            await _fullCheck(port: options.mixedPort, secret: secret, testUrl: options.connectionTestUrl),
          );
        } catch (_) {
          // the next server
        }
      }
      return true;
    },
  );
  if (result == null && context.mounted && ref.read(connectionNotifierProvider).valueOrNull is Disconnected) {
    _snack(context, 'Не удалось проверить. Попробуйте подключиться', 'Could not test. Try connecting');
  }
  return result ?? false;
}
