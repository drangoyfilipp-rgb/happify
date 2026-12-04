import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happ_switch_guard.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_gemini_probe.dart';
import 'package:hiddify/features/happ/happify_offline_ping.dart';
import 'package:hiddify/features/happ/reliability/happ_check_log.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
import 'package:hiddify/features/happ/reliability/happ_user_pick.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_data_providers.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/grpc_stream_cancel.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

// «Лучшие для Gemini»: every server of a subscription tested THROUGH that server for Gemini — the
// web app and the Android app's API, both at once — and for its ping. Google decides by the address
// it sees: a server in a country Gemini does not serve gets a 403/451, a redirect to «not available
// in your country», or an API error naming the location; only such positive evidence marks a
// server blocked (grey). A server that does not answer in time is «нет ответа» (red), never grey.
//
// Two ways through a server:
// - a real HTTP request (status, redirect, body) through the core's local proxy port. The port goes
//   through the selector, so it reaches the server in use: while connected that is the active one
//   only; while disconnected a proxy-only test core is started (as the offline ping does): the
//   core's own URL test runs over every server at once first, then each server is selected in turn
//   (the ones that answered first, fastest first) — the user's connection is never touched;
// - while connected, the other servers by the core's API (/proxies/{name}/delay), in parallel: the
//   ping, and whether Gemini's hosts answer through them at all. The API does not show the answer's
//   status, so such a server is only «reachable»; disconnect for the full check of every one.
//
// Build-106: what made build-105 slow and grey for servers that work —
// - a 4 s budget for TLS through a proxy plus reading up to 256 KB of the page: a slow but working
//   server ran out of time, and any exception counted as «blocked»;
// - the page's body was searched for 'answer/13575153' / 'support.google.com/gemini' and generic
//   phrases, which the normal Gemini page carries in its footer and embedded strings;
// - a failed ping to the connection-test URL failed Gemini without asking it;
// - 3 pings + 2 requests one after another per server (connected: 5 probes in a row).

/// Everything the check asks, in one place.
abstract final class HappGeminiConfig {
  /// The web app: a full answer is judged (status, redirect, body).
  static const pageUrl = 'https://gemini.google.com/app';

  /// The API the apps use: any HTTP answer is fine (without a key it is a 403 «unregistered
  /// callers»), unless it names the location.
  static const apiUrl = 'https://generativelanguage.googleapis.com/v1beta/models';

  /// Hosts probed through the core's API for servers that can not get the full check.
  static const reachUrls = [pageUrl, 'https://generativelanguage.googleapis.com/'];

  /// Lower-case phrases that say Gemini is not served here. Only words: links (Gemini's help
  /// article, support.google.com/gemini) are on every normal page too.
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
  ];

  /// Redirect targets that mean «not here» even without words: Google's block page, Gemini's FAQ
  /// and the help article an unsupported country is sent to. Only a redirect's target is read for
  /// them, never the page.
  static const blockedRedirects = [
    '/sorry/',
    'gemini.google.com/faq',
    'support.google.com/gemini',
    'answer/13575153',
    'unsupported',
  ];

  /// A page body is judged by its words only when it is this small and was read whole: the real
  /// Gemini app is hundreds of KB, an error page a few.
  static const smallBody = 24 * 1024;

  /// One Gemini request (connect, TLS through the server, headers, the start of the body).
  static const timeout = Duration(seconds: 7);

  /// The quick probe that tells a dead server; a server with nothing at all by then is let go.
  static const probeTimeout = Duration(milliseconds: 2500);

  /// After a failed probe, how long a Gemini answer is still waited for.
  static const probeGrace = Duration(milliseconds: 1500);

  /// The core's own URL test over every server before the offline check (at most).
  static const prefilterBudget = Duration(seconds: 8);
  static const parallel = 6;
  static const cacheFor = Duration(minutes: 15);
  static const bodyLimit = 32 * 1024;
}

enum HappGeminiVerdict {
  /// A real answer from Gemini through the server, and it serves there.
  ok,

  /// Gemini's hosts answer through the server; the region could not be checked (connected, not
  /// the server in use).
  reachable,

  /// The server (or Gemini through it) did not answer in time: nothing known about the region.
  noAnswer,

  /// Google said, through this server, that Gemini is not served in its region.
  blocked,

  /// Build-113: Google's page answered but said neither yes nor no (no availability flag in it):
  /// never counted as working.
  unknown,
}

/// What one answer says.
enum HappGeminiAnswer { ok, blocked, none }

/// One server's result: [ping] in ms (-1 no answer), when it was measured.
typedef HappGeminiResult = ({HappGeminiVerdict verdict, int ping, DateTime at});

/// The two kinds of address checked.
enum HappGeminiTarget { page, api }

bool _hasMarker(String text, List<String> markers) {
  final t = text.toLowerCase();
  return markers.any(t.contains);
}

bool _isSignIn(String location) {
  final uri = Uri.tryParse(location);
  final host = uri?.host.toLowerCase() ?? '';
  return host == 'accounts.google.com' || host.endsWith('.accounts.google.com');
}

/// What one HTTP answer through a server says about Gemini there. [status] 0: no answer
/// (timeout, refused, TLS error). [location]: a redirect's target; [body]: the start of the answer,
/// [bodyComplete] when it was read to its end (not cut at [HappGeminiConfig.bodyLimit]).
HappGeminiAnswer happGeminiJudge(
  HappGeminiTarget target, {
  required int status,
  String? location,
  String body = '',
  bool bodyComplete = true,
}) {
  if (status <= 0) return HappGeminiAnswer.none;
  if (status == 451) return HappGeminiAnswer.blocked;
  final loc = location ?? '';
  if (loc.isNotEmpty && status >= 300 && status < 400) {
    // sent on to sign in: Gemini is served here (the continue= link may name anything)
    if (_isSignIn(loc)) return HappGeminiAnswer.ok;
    if (_hasMarker(loc, HappGeminiConfig.blockedMarkers) || _hasMarker(loc, HappGeminiConfig.blockedRedirects)) {
      return HappGeminiAnswer.blocked;
    }
  }
  // the words of an answer count only when it is a small, whole one: the API's JSON error, an
  // error page; never the big Gemini page with its footer and embedded strings
  final judgeBody =
      target == HappGeminiTarget.api || status >= 400 || (bodyComplete && body.length <= HappGeminiConfig.smallBody);
  if (judgeBody && _hasMarker(body, HappGeminiConfig.blockedMarkers)) return HappGeminiAnswer.blocked;
  // overloaded or rate-limited: an answer, but nothing about the region
  if (status == 429 || status >= 500) return HappGeminiAnswer.none;
  return switch (target) {
    // the API answers a call without a key with 400/401/403 wherever it is served
    HappGeminiTarget.api => HappGeminiAnswer.ok,
    // the page: served (200) or sent on (3xx); a 403 is Google refusing this address
    HappGeminiTarget.page => status < 400
        ? HappGeminiAnswer.ok
        : (status == 403 ? HappGeminiAnswer.blocked : HappGeminiAnswer.none),
  };
}

/// Whether one HTTP answer through a server says Gemini works there (see [happGeminiJudge]).
bool happGeminiAnswerOk(
  HappGeminiTarget target, {
  required int status,
  String? location,
  String body = '',
  bool bodyComplete = true,
}) =>
    happGeminiJudge(target, status: status, location: location, body: body, bodyComplete: bodyComplete) ==
    HappGeminiAnswer.ok;

/// The server's verdict from its answers: any positive block wins, then any working answer; with
/// neither the server is «no answer», never blocked.
HappGeminiVerdict happGeminiCombine(Iterable<HappGeminiAnswer> answers) {
  if (answers.contains(HappGeminiAnswer.blocked)) return HappGeminiVerdict.blocked;
  if (answers.contains(HappGeminiAnswer.ok)) return HappGeminiVerdict.ok;
  return HappGeminiVerdict.noAnswer;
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
/// (null: no answer). Any of Gemini's hosts answering makes it «reachable»; none, «no answer». The
/// core's IP info is not used to fail it: it may be the server's entry address, not its exit.
HappGeminiVerdict happGeminiFromReach({required List<int?> reach}) {
  if (reach.any((d) => d != null && d > 0)) return HappGeminiVerdict.reachable;
  return HappGeminiVerdict.noAnswer;
}

/// Whether a result means Gemini works through the server (for picking one).
bool happGeminiUsable(HappGeminiVerdict v) => v == HappGeminiVerdict.ok || v == HappGeminiVerdict.reachable;

/// The sort rank of a verdict: works, reachable, (untested = 2), no answer, blocked.
int happGeminiRank(HappGeminiVerdict v) => switch (v) {
  HappGeminiVerdict.ok => 0,
  HappGeminiVerdict.reachable => 1,
  HappGeminiVerdict.unknown => 2,
  HappGeminiVerdict.noAnswer => 3,
  HappGeminiVerdict.blocked => 4,
};

/// Build-117: the class of a verdict in the list's Gemini order (see happLiveGeminiOrder): OK,
/// reachable, unknown, blocked, no answer — a server that does not answer at all goes last.
int happGeminiSortRank(HappGeminiVerdict v) => switch (v) {
  HappGeminiVerdict.ok => 0,
  HappGeminiVerdict.reachable => 1,
  HappGeminiVerdict.unknown => 2,
  HappGeminiVerdict.blocked => 3,
  HappGeminiVerdict.noAnswer => 4,
};

/// The best server of [cache] for Gemini in [profileId], among [tags]: a fully checked one first,
/// then a reachable one; the lowest ping within each. Null when none works.
String? happGeminiBest(
  Map<String, HappGeminiResult> cache,
  String profileId,
  Iterable<String> tags,
  DateTime now, {
  Set<String> exclude = const {},
  bool okOnly = false,
}) {
  String? best;
  HappGeminiResult? bestR;
  for (final t in tags) {
    if (exclude.contains(t)) continue;
    final r = happGeminiOf(cache, profileId, t, now);
    if (r == null || !happGeminiUsable(r.verdict)) continue;
    if (okOnly && r.verdict != HappGeminiVerdict.ok) continue;
    if (bestR == null) {
      best = t;
      bestR = r;
      continue;
    }
    final rank = happGeminiRank(r.verdict).compareTo(happGeminiRank(bestR.verdict));
    final pa = r.ping > 0 ? r.ping : 1 << 30;
    final pb = bestR.ping > 0 ? bestR.ping : 1 << 30;
    if (rank < 0 || (rank == 0 && pa < pb)) {
      best = t;
      bestR = r;
    }
  }
  return best;
}

/// The cache key of a server: per subscription, by a hash of its tag.
String happGeminiKey(String profileId, String tag) => '$profileId|${clipHash(tag)}';

/// [cache]'s result for [tag] of [profileId], while it is fresh.
HappGeminiResult? happGeminiOf(Map<String, HappGeminiResult> cache, String profileId, String tag, DateTime now) {
  final key = happGeminiKey(profileId, tag);
  final r = cache[key];
  // build-117: «Gemini не работает здесь» outweighs any check while it lasts
  if (happGeminiManuallyBlocked(key, now)) return (verdict: HappGeminiVerdict.blocked, ping: r?.ping ?? 0, at: now);
  if (r == null || now.difference(r.at) > HappGeminiConfig.cacheFor) return null;
  return r;
}

/// Build-117 «Gemini не работает здесь»: the servers the user marked by hand (the Gemini app said
/// «недоступен в вашем регионе» there while the check said OK), [happGeminiKey] → until when.
/// Not «happify_gemini_…»: happRemoveObsoletePrefs drops those at start.
const happGeminiManualPrefKey = 'happify_gem_manual';

/// How long a hand mark holds.
const happGeminiManualFor = Duration(hours: 6);

/// The marks in force (loaded with [happGeminiCache]; kept in [happGeminiManualPrefKey]).
final Map<String, DateTime> happGeminiManualMarks = {};

bool happGeminiManuallyBlocked(String key, DateTime now) {
  final until = happGeminiManualMarks[key];
  return until != null && now.isBefore(until);
}

/// The marks as kept: key → ms since epoch of the end; ended ones left out.
String happGeminiManualEncode(Map<String, DateTime> marks, DateTime now) => jsonEncode({
  for (final e in marks.entries)
    if (now.isBefore(e.value)) e.key: e.value.millisecondsSinceEpoch,
});

Map<String, DateTime> happGeminiManualDecode(String? raw, DateTime now) {
  if (raw == null || raw.isEmpty) return {};
  try {
    final json = jsonDecode(raw);
    if (json is! Map) return {};
    return {
      for (final e in json.entries)
        if (e.key is String && e.value is int)
          if (DateTime.fromMillisecondsSinceEpoch(e.value as int) case final until
              when now.isBefore(until) && until.difference(now) <= happGeminiManualFor + const Duration(minutes: 5))
            e.key as String: until,
    };
  } catch (_) {
    return {};
  }
}

Future<void> _saveManual() async {
  final prefs = await SharedPreferences.getInstance();
  final raw = happGeminiManualEncode(happGeminiManualMarks, DateTime.now());
  if (raw == '{}') {
    await prefs.remove(happGeminiManualPrefKey);
  } else {
    await prefs.setString(happGeminiManualPrefKey, raw);
  }
}

/// Marks [tag] of [profileId] as «Gemini не работает здесь» for [happGeminiManualFor]; the lists and
/// the Gemini mode see it at once.
Future<void> happGeminiMarkBlocked(ProviderContainer ref, String profileId, String tag) async {
  happGeminiManualMarks[happGeminiKey(profileId, tag)] = DateTime.now().add(happGeminiManualFor);
  ref.read(happGeminiCache.notifier).state = {...ref.read(happGeminiCache)};
  HappCheckLog.add('gemini', 'marked by hand: [$tag] Gemini does not work here (6 h)');
  await _saveManual();
}

/// Removes the hand mark of [tag] of [profileId].
Future<void> happGeminiUnmark(ProviderContainer ref, String profileId, String tag) async {
  happGeminiManualMarks.remove(happGeminiKey(profileId, tag));
  ref.read(happGeminiCache.notifier).state = {...ref.read(happGeminiCache)};
  await _saveManual();
}

/// «Сбросить отметки»: drops every hand mark (of [profileId], or all).
Future<int> happGeminiClearMarks(ProviderContainer ref, {String? profileId}) async {
  final before = happGeminiManualMarks.length;
  if (profileId == null) {
    happGeminiManualMarks.clear();
  } else {
    happGeminiManualMarks.removeWhere((k, _) => k.startsWith('$profileId|'));
  }
  ref.read(happGeminiCache.notifier).state = {...ref.read(happGeminiCache)};
  await _saveManual();
  return before - happGeminiManualMarks.length;
}

/// How many hand marks are in force now.
int happGeminiManualCount(DateTime now) => happGeminiManualMarks.values.where(now.isBefore).length;

/// Where the results are kept between app starts (the Gemini mode and its failover need them
/// after Android restarted the app; the list shows only the last 15 minutes).
/// Not «happify_gemini_…»: happRemoveObsoletePrefs drops those at start.
const happGeminiCachePrefKey = 'happify_gem_results';

/// How long a kept result is worth keeping at all.
const happGeminiKeepFor = Duration(hours: 6);

/// The results as kept in the prefs: key → [verdict, ping, ms since epoch]; older than
/// [happGeminiKeepFor] left out.
String happGeminiEncode(Map<String, HappGeminiResult> cache, DateTime now) => jsonEncode({
  for (final e in cache.entries)
    if (now.difference(e.value.at) <= happGeminiKeepFor)
      e.key: [e.value.verdict.name, e.value.ping, e.value.at.millisecondsSinceEpoch],
});

Map<String, HappGeminiResult> happGeminiDecode(String? raw, DateTime now) {
  if (raw == null || raw.isEmpty) return const {};
  try {
    final json = jsonDecode(raw);
    if (json is! Map) return const {};
    final out = <String, HappGeminiResult>{};
    for (final e in json.entries) {
      final v = e.value;
      if (e.key is! String || v is! List || v.length != 3) continue;
      final verdict = HappGeminiVerdict.values.where((x) => x.name == v[0]).firstOrNull;
      if (verdict == null || v[1] is! int || v[2] is! int) continue;
      final at = DateTime.fromMillisecondsSinceEpoch(v[2] as int);
      if (now.difference(at) > happGeminiKeepFor || at.isAfter(now.add(const Duration(minutes: 5)))) continue;
      out[e.key as String] = (verdict: verdict, ping: v[1] as int, at: at);
    }
    return out;
  } catch (_) {
    return const {};
  }
}

/// The results (the list shows the last 15 minutes of them), kept between app starts.
final happGeminiCache = StateProvider<Map<String, HappGeminiResult>>((ref) {
  final prefs = ref.read(sharedPreferencesProvider).valueOrNull;
  final now = DateTime.now();
  // build-117: the hand marks come back with the results
  happGeminiManualMarks
    ..clear()
    ..addAll(happGeminiManualDecode(prefs?.getString(happGeminiManualPrefKey), now));
  return happGeminiDecode(prefs?.getString(happGeminiCachePrefKey), now);
});

/// Build-113: the country Google itself placed each server in (from the exact check), by
/// [happGeminiKey]; shown beside the row's Gemini mark. Kept between starts like the results.
const happGeminiCountryPrefKey = 'happify_gem_country';

final happGeminiCountries = StateProvider<Map<String, String>>((ref) {
  try {
    final raw = ref.read(sharedPreferencesProvider).valueOrNull?.getString(happGeminiCountryPrefKey);
    if (raw == null || raw.isEmpty) return const {};
    final json = jsonDecode(raw);
    if (json is! Map) return const {};
    return {
      for (final e in json.entries)
        if (e.key is String && e.value is String && (e.value as String).length <= 3) e.key as String: e.value as String,
    };
  } catch (_) {
    return const {};
  }
});

/// Google's country of [tag] of [profileId], when the exact check found one.
String? happGeminiCountryOf(Map<String, String> countries, String profileId, String tag) =>
    countries[happGeminiKey(profileId, tag)];

/// The servers being checked now, per profile id.
final happGeminiPending = StateProvider<Map<String, Set<String>>>((ref) => const {});

/// How many servers the running check covers, per profile id («Проверено X из N»).
final happGeminiTotal = StateProvider<Map<String, int>>((ref) => const {});

/// «Gemini: проверено X из N» while a check of [profileId] runs; null otherwise.
({int done, int total})? happGeminiProgressOf(Map<String, Set<String>> pending, Map<String, int> totals, String id) {
  final p = pending[id];
  final total = totals[id];
  if (p == null || total == null || total <= 1) return null;
  return (done: (total - p.length).clamp(0, total), total: total);
}

/// The subscriptions sorted «Лучшие для Gemini» (until their results go stale).
final happGeminiSorted = StateProvider<Set<String>>((ref) => const {});

void _pending(ProviderContainer ref, String profileId, Set<String>? tags) {
  final all = {...ref.read(happGeminiPending)};
  final totals = {...ref.read(happGeminiTotal)};
  if (tags == null || tags.isEmpty) {
    all.remove(profileId);
    totals.remove(profileId);
  } else {
    all[profileId] = tags;
    totals.putIfAbsent(profileId, () => tags.length);
  }
  ref.read(happGeminiPending.notifier).state = all;
  ref.read(happGeminiTotal.notifier).state = totals;
}

void _store(ProviderContainer ref, String profileId, String tag, HappGeminiResult result, {String? country}) {
  if (country != null) {
    final c = {...ref.read(happGeminiCountries), happGeminiKey(profileId, tag): country};
    ref.read(happGeminiCountries.notifier).state = c;
    final prefs = ref.read(sharedPreferencesProvider).valueOrNull;
    if (prefs != null) unawaited(prefs.setString(happGeminiCountryPrefKey, jsonEncode(c)));
  }
  final next = {...ref.read(happGeminiCache), happGeminiKey(profileId, tag): result};
  ref.read(happGeminiCache.notifier).state = next;
  final prefs = ref.read(sharedPreferencesProvider).valueOrNull;
  if (prefs != null) unawaited(prefs.setString(happGeminiCachePrefKey, happGeminiEncode(next, DateTime.now())));
  final p = ref.read(happGeminiPending)[profileId];
  // the card stays «checking» until the run ends (and sorts), even with nothing left
  if (p != null) ref.read(happGeminiPending.notifier).state = {...ref.read(happGeminiPending), profileId: {...p}..remove(tag)};
}

/// Clears «Gemini: проверено X из N» of [profileId] at once (build-111: the mode's check called off).
void happGeminiClearProgress(ProviderContainer ref, String profileId) => _pending(ref, profileId, null);

/// Keeps [result] for [tag] of [profileId] (the watchdog's checks too).
void happGeminiStore(ProviderContainer ref, String profileId, String tag, HappGeminiResult result, {String? country}) =>
    _store(ref, profileId, tag, result, country: country);

void _snack(BuildContext context, String ru, String en, {bool legend = false}) {
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        duration: Duration(seconds: legend ? 5 : 3),
        content: Text(hr(context, ru, en)),
        action: legend
            ? SnackBarAction(label: hr(context, 'Цвета', 'Colours'), onPressed: () => happShowGeminiLegend(context))
            : null,
      ),
    );
}

/// What the colours of the Gemini mark mean.
void happShowGeminiLegend(BuildContext context) {
  if (!context.mounted) return;
  Widget line(Widget mark, String ru, String en) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 2), child: mark),
        const SizedBox(width: 12),
        Expanded(child: Text(hr(context, ru, en), style: const TextStyle(fontSize: 14))),
      ],
    ),
  );
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              hr(context, 'Значок Gemini у сервера', 'The Gemini mark of a server'),
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            line(
              const HappGeminiMark(HappGeminiVerdict.ok),
              'Синий — вероятно, работает: Google без входа в аккаунт ответил через этот сервер, что Gemini доступен, и страна сервера есть в списке стран приложения Gemini (рядом — эта страна). Приложение со входом в аккаунт может решить иначе — тогда «Gemini не работает здесь» в режиме Gemini',
              'Blue — probably works: signed out, Google answered through this server that Gemini is available, and the server\'s country is on the Gemini app\'s list (shown beside it). The signed-in app may decide otherwise — then «Gemini does not work here» in the Gemini mode',
            ),
            line(
              const HappGeminiMark(HappGeminiVerdict.unknown),
              'Жёлтый контур — Google ответил, но не сказал «да» или «нет»: не считается рабочим',
              'Amber outline — Google answered but said neither yes nor no: not counted as working',
            ),
            line(
              const HappGeminiMark(HappGeminiVerdict.reachable),
              'Жёлтый — сервер отвечает, регион не проверен (вы подключены, проверка через API ядра; отключитесь для полной проверки)',
              'Amber — the server answers, the region was not checked (connected, checked through the core; disconnect for the full check)',
            ),
            line(
              const HappGeminiMark(HappGeminiVerdict.blocked),
              'Серый — Google ответил, что Gemini для этого сервера недоступен (рядом — страна, в которой Google его видит), или вы отметили «Gemini не работает здесь» (6 ч)',
              'Grey — Google answered that Gemini is not available in the server\'s region',
            ),
            line(
              const HappGeminiMark(HappGeminiVerdict.noAnswer),
              'Красный контур — сервер не ответил вовремя (о регионе ничего не известно)',
              'Red outline — the server did not answer in time (nothing known about the region)',
            ),
            const SizedBox(height: 4),
            Text(
              hr(
                context,
                'Результаты хранятся 15 минут; в режиме Gemini сервер перепроверяется при подключении и каждые ~7 минут. Долгое нажатие на ✦ в заголовке подписки — эта подсказка.',
                'Results are kept for 15 minutes; in the Gemini mode the server is re-checked on connect and every ~7 minutes. Long-press ✦ in the subscription header for this help.',
              ),
              style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
            ),
          ],
        ),
      ),
    ),
  );
}

/// The mark itself (the row's badge without its tooltip and tap).
class HappGeminiMark extends StatelessWidget {
  const HappGeminiMark(this.verdict, {super.key, this.size = 15});
  final HappGeminiVerdict verdict;
  final double size;

  static Color colorOf(HappGeminiVerdict v) => switch (v) {
    HappGeminiVerdict.ok => const Color(0xFF4F8BF9),
    HappGeminiVerdict.reachable => const Color(0xFFE3A63A),
    HappGeminiVerdict.blocked => const Color(0xFF9AA0A6),
    HappGeminiVerdict.noAnswer => const Color(0xFFE5484D),
    HappGeminiVerdict.unknown => const Color(0xFFE3A63A),
  };

  @override
  Widget build(BuildContext context) => Icon(
    switch (verdict) {
      HappGeminiVerdict.ok || HappGeminiVerdict.reachable || HappGeminiVerdict.blocked => Icons.auto_awesome_rounded,
      HappGeminiVerdict.noAnswer || HappGeminiVerdict.unknown => Icons.auto_awesome_outlined,
    },
    size: size,
    color: colorOf(verdict),
  );
}

/// One GET's answer: the status (0 for no answer), the redirect target, the start of the body and
/// whether it was read to its end, the time to the answer's headers.
typedef HappGeminiFetchResult = ({int status, String? location, String body, bool complete, int ms});

const HappGeminiFetchResult _noAnswer = (status: 0, location: null, body: '', complete: false, ms: -1);

/// One GET through the local proxy port [port] ([secret]: its password, empty for none), within
/// [timeout] in all; [cancel] drops it at once (as no answer).
Future<HappGeminiFetchResult> happGeminiFetch(
  String url, {
  required int port,
  String secret = '',
  Duration timeout = HappGeminiConfig.timeout,
  Future<void>? cancel,
}) async {
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..findProxy = ((_) => secret.isEmpty ? 'PROXY 127.0.0.1:$port' : 'PROXY hiddify:$secret@127.0.0.1:$port')
    ..userAgent =
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';
  var closed = false;
  void close() {
    if (closed) return;
    closed = true;
    client.close(force: true);
  }

  unawaited(cancel?.then((_) => close()));
  final watch = Stopwatch()..start();
  Duration left() {
    final l = timeout - watch.elapsed;
    return l > const Duration(milliseconds: 50) ? l : const Duration(milliseconds: 50);
  }

  try {
    final request = await client.getUrl(Uri.parse(url)).timeout(left());
    request
      ..followRedirects = false
      ..headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.8');
    final response = await request.close().timeout(left());
    final ms = watch.elapsedMilliseconds;
    final bytes = BytesBuilder(copy: false);
    var complete = false;
    try {
      await () async {
        await for (final chunk in response) {
          bytes.add(chunk);
          if (bytes.length >= HappGeminiConfig.bodyLimit) return;
        }
        complete = true;
      }().timeout(left());
    } catch (_) {
      // the headers came: a cut body is still an answer
    }
    return (
      status: response.statusCode,
      location: response.headers.value(HttpHeaders.locationHeader),
      body: utf8.decode(
        bytes.length > HappGeminiConfig.bodyLimit
            ? bytes.takeBytes().sublist(0, HappGeminiConfig.bodyLimit)
            : bytes.takeBytes(),
        allowMalformed: true,
      ),
      complete: complete,
      ms: ms,
    );
  } catch (_) {
    return _noAnswer;
  } finally {
    close();
  }
}

/// The full check of the server the local port [port] goes through now (build-113: exact): the
/// Gemini page fetched over the server's IPv4 and read for Google's own answer
/// ([happGeminiFetchPage], [happGeminiJudgeExact]), retried once when nothing came; a quick probe of
/// [testUrl] beside it lets a dead server go after ~4 s. [knownPing]: a delay the core just
/// measured for this server, used instead of the probe. The ping is the median of the timings.
Future<HappGeminiResult> happGeminiFullCheck({
  required int port,
  required String secret,
  required String testUrl,
  int? knownPing,
  bool Function()? cancelled,
  Future<void>? cancel,
}) async => (await happGeminiExactCheck(
  port: port,
  secret: secret,
  testUrl: testUrl,
  knownPing: knownPing,
  cancelled: cancelled,
  cancel: cancel,
)).result;

/// One exact check: the verdict, the country Google placed the server in, and why.
typedef HappGeminiExactResult = ({HappGeminiResult result, String? country, String why});

/// The verdict of the exact check as the app keeps it.
HappGeminiVerdict happGeminiVerdictOf(HappGeminiExact e) => switch (e) {
  HappGeminiExact.ok => HappGeminiVerdict.ok,
  HappGeminiExact.blocked => HappGeminiVerdict.blocked,
  HappGeminiExact.unknown => HappGeminiVerdict.unknown,
  HappGeminiExact.noAnswer => HappGeminiVerdict.noAnswer,
};

/// See [happGeminiFullCheck]; with Google's country and the reason, for the row and the log.
Future<HappGeminiExactResult> happGeminiExactCheck({
  required int port,
  required String secret,
  required String testUrl,
  int? knownPing,
  bool Function()? cancelled,
  Future<void>? cancel,
}) async {
  final drop = Completer<void>();
  // build-111: the Gemini mode turned off drops the requests under way at once
  unawaited(
    cancel?.then((_) {
      if (!drop.isCompleted) drop.complete();
    }),
  );
  final answered = Completer<void>();
  Future<HappGeminiPageFetch> gemini() async {
    HappGeminiPageFetch? last;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (drop.isCompleted || (cancelled?.call() ?? false)) break;
      final r = await happGeminiFetchPage(port: port, secret: secret, cancel: drop.future);
      last = r;
      if (r.status > 0) {
        if (!answered.isCompleted) answered.complete();
        return r;
      }
    }
    return last ?? (status: 0, redirects: const <String>[], body: '', ms: -1, via: '');
  }

  final pageF = gemini();
  int? probeMs = knownPing != null && knownPing > 0 ? knownPing : null;
  if (probeMs == null) {
    final probe = await happGeminiFetch(
      testUrl,
      port: port,
      secret: secret,
      timeout: HappGeminiConfig.probeTimeout,
      cancel: drop.future,
    );
    if (probe.status > 0) {
      probeMs = probe.ms;
    } else if (!answered.isCompleted) {
      // the test URL did not answer: Gemini still gets a moment (the URL may be blocked there)
      final got = await Future.any([
        answered.future.then((_) => true),
        Future<bool>.delayed(HappGeminiConfig.probeGrace, () => false),
      ]);
      if (!got) {
        drop.complete();
        await pageF;
        return (
          result: (verdict: HappGeminiVerdict.noAnswer, ping: -1, at: DateTime.now()),
          country: null,
          why: 'server silent (test URL and Gemini)',
        );
      }
    }
  }
  final page = await pageF;
  final judged = happGeminiJudgeExact(status: page.status, redirects: page.redirects, body: page.body);
  final ping = happMedianPing([probeMs, if (page.status > 0) page.ms]);
  return (
    result: (verdict: happGeminiVerdictOf(judged.verdict), ping: ping, at: DateTime.now()),
    country: judged.country,
    why: '${judged.why} [${page.via}${page.redirects.isEmpty ? '' : ', ${page.redirects.length} redirect(s)'}]',
  );
}

String _secretOf(ProviderContainer ref) =>
    ref.read(ConfigOptions.localProxyAuth) ? ref.read(ConfigOptions.lanSharingPassword) : '';

/// The subscriptions a Gemini check runs on now: one at a time each (a row's swipe during the
/// whole card's check, the watchdog's search during either), or one's end cleared the other's
/// «checking» and counter.
final _busyProfiles = <String>{};

/// Whether a check of [profileId] runs now.
bool happGeminiRunning(String profileId) => _busyProfiles.contains(profileId);

/// Takes [profileId] for a check of its own (the watchdog, «Подключить лучший»); false when one runs.
bool happGeminiLock(String profileId) => _busyProfiles.add(profileId);

/// Gives [profileId] back, with its «checking» cleared.
void happGeminiUnlock(ProviderContainer ref, String profileId) {
  _busyProfiles.remove(profileId);
  _pending(ref, profileId, null);
}

/// «Лучшие для Gemini» on a subscription card ([only]: one server, from its row's swipe). The rows
/// are sorted once, at the end, when the whole subscription was checked. True when it ran.
Future<bool> happGeminiTest(BuildContext context, ProfileEntity profile, {String? only, bool quiet = false}) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  if (!_busyProfiles.add(profile.id)) {
    _snack(context, 'Gemini уже проверяется, подождите немного', 'Gemini is being checked, wait a moment');
    return false;
  }
  var done = false;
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
      return false;
    }
    // a server pick in flight goes first (≤5 s)
    await HappSwitchActivity.waitIdle();
    if (connected) {
      done = context.mounted && await happGeminiConnected(ref, profile.id, only: only, context: context, lock: false);
    } else {
      done = context.mounted && await _offline(context, ref, profile, only, active);
    }
    if (done && only == null) {
      ref.read(happGeminiSorted.notifier).state = {...ref.read(happGeminiSorted), profile.id};
      final now = DateTime.now();
      final results = [
        for (final e in ref.read(happGeminiCache).entries)
          if (e.key.startsWith('${profile.id}|') && now.difference(e.value.at) < HappGeminiConfig.cacheFor) e.value,
      ];
      // build-113: «works» only by Google's own answer; «reachable» (the core's API) is not a yes
      final ok = results.where((r) => r.verdict == HappGeminiVerdict.ok).length;
      final reach = results.where((r) => r.verdict == HappGeminiVerdict.reachable).length;
      final silent = results.where((r) => r.verdict == HappGeminiVerdict.noAnswer).length;
      final note = '${reach == 0 ? '' : ', регион не проверен: $reach'}${silent == 0 ? '' : ', не ответили: $silent'}';
      final noteEn = '${reach == 0 ? '' : ', region not checked: $reach'}${silent == 0 ? '' : ', no answer: $silent'}';
      if (context.mounted && !quiet) {
        _snack(
          context,
          ok == 0 ? 'Gemini не работает ни через один сервер$note' : 'Gemini, вероятно, работает (веб) через серверов: $ok$note. Лучшие сверху',
          ok == 0 ? 'Gemini works through no server$noteEn' : 'Gemini works through $ok servers$noteEn. Best on top',
          legend: true,
        );
      }
    }
    return done;
  } finally {
    _busyProfiles.remove(profile.id);
    _pending(ref, profile.id, null);
  }
}

/// Connected to [profileId]: the server in use gets the full check through the local port; every
/// other one is probed through the core's API, six at a time, its probes at once. True when it
/// ran to its end with the same subscription connected.
/// [cancelled] / [cancel] (build-111, the Gemini mode's own check): called off, nothing more is
/// stored and the requests under way are dropped at once.
Future<bool> happGeminiConnected(
  ProviderContainer ref,
  String profileId, {
  String? only,
  BuildContext? context,
  Set<String> skip = const {},
  bool lock = true,
  bool Function()? cancelled,
  Future<void>? cancel,
}) async {
  if (!lock) {
    return _connectedRun(ref, profileId, only: only, context: context, skip: skip, cancelled: cancelled, cancel: cancel);
  }
  if (!_busyProfiles.add(profileId)) return false;
  try {
    return await _connectedRun(ref, profileId, only: only, context: context, skip: skip, cancelled: cancelled, cancel: cancel);
  } finally {
    _busyProfiles.remove(profileId);
    _pending(ref, profileId, null);
  }
}

Future<bool> _connectedRun(
  ProviderContainer ref,
  String profileId, {
  String? only,
  BuildContext? context,
  Set<String> skip = const {},
  bool Function()? cancelled,
  Future<void>? cancel,
}) async {
  final live = ref.read(proxiesOverviewNotifierProvider).valueOrNull;
  if (live == null || live.items.isEmpty) return false;
  final options = ref.read(ConfigOptions.singboxConfigOptions);
  final servers = [
    for (final p in live.items)
      if (!p.isGroup && p.isVisible && (only == null || p.tag == only) && !skip.contains(p.tag)) p,
  ];
  if (servers.isEmpty) return false;
  _pending(ref, profileId, {for (final s in servers) s.tag});
  final selected = live.selected;
  bool stillHere() =>
      !(cancelled?.call() ?? false) &&
      ref.read(serviceRunningProvider) &&
      ref.read(activeProfileProvider).valueOrNull?.id == profileId;

  final api = options.enableClashApi && options.webSecret.isNotEmpty
      ? HappClashApi(port: options.clashApiPort, secret: options.webSecret)
      : null;
  if (api == null && servers.any((s) => s.tag != selected) && context != null && context.mounted) {
    _snack(
      context,
      'Проверю только текущий сервер. Отключитесь, чтобы проверить все',
      'Only the current server can be checked now. Disconnect to check every one',
    );
  }

  // build-112: the servers the API heard nothing from, and how many went through the API at all
  final silent = <String, HappGeminiResult>{};
  var viaApi = 0;

  Future<void> one(OutboundInfo s) async {
    if (!stillHere()) return;
    if (s.tag == selected && options.enableMixedPort) {
      final x = await happGeminiExactCheck(
        port: options.mixedPort,
        secret: _secretOf(ref),
        testUrl: options.connectionTestUrl,
        cancelled: () => !stillHere(),
        cancel: cancel,
      );
      final r = x.result;
      if (stillHere()) _store(ref, profileId, s.tag, r, country: x.country);
      HappCheckLog.add('gemini', 'in use [${s.tag}] exact: ${r.verdict.name}, Google: ${x.country ?? '?'}, ${x.why}, ${r.ping}ms');
      return;
    }
    if (api == null) return;
    Future<int?> probe(String url) async {
      try {
        return await api.delay(s.tag, url: url, timeout: HappGeminiConfig.timeout, cancel: cancel);
      } on HappClashUnavailable {
        return null;
      }
    }

    // the ping and both of Gemini's hosts at once; the hosts once more when neither answered
    final first = await Future.wait([probe(options.connectionTestUrl), for (final u in HappGeminiConfig.reachUrls) probe(u)]);
    var reach = first.sublist(1);
    if (!reach.any((d) => d != null) && first[0] != null && stillHere()) {
      reach = await Future.wait([for (final u in HappGeminiConfig.reachUrls) probe(u)]);
    }
    if (!stillHere()) return;
    final result = (
      verdict: happGeminiFromReach(reach: reach),
      ping: happMedianPing(first[0] != null ? [first[0]] : reach),
      at: DateTime.now(),
    );
    viaApi++;
    if (result.ping <= 0 && result.verdict == HappGeminiVerdict.noAnswer) {
      // held back until the end: every server failing at once is the probe, not the servers
      silent[s.tag] = result;
      final p = ref.read(happGeminiPending)[profileId];
      if (p != null) ref.read(happGeminiPending.notifier).state = {...ref.read(happGeminiPending), profileId: {...p}..remove(s.tag)};
      return;
    }
    _store(ref, profileId, s.tag, result);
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
  if (!stillHere()) return false;
  if (happGeminiMeasurementFailed(viaApi: viaApi, silent: silent.length)) {
    // build-112: every server failed through the core's API at once — the API is what failed. The
    // rows are not painted red for it: the core's own URL test (the one «Проверить подключение»
    // uses) measures them instead, and its fresh results are what the rows show.
    HappCheckLog.add('gemini', 'all ${silent.length} API probes failed at once: measurement failure, none stored; core URL test instead');
    try {
      await ref.read(proxyRepositoryProvider).urlTest(live.tag).run();
    } catch (_) {}
  } else {
    for (final e in silent.entries) {
      _store(ref, profileId, e.key, e.value);
    }
    HappCheckLog.add('gemini', 'connected check: $viaApi via API, ${silent.length} no answer');
  }
  return stillHere();
}

/// Build-112: a connected check whose API probes all failed (at least 3 of them) learnt nothing.
bool happGeminiMeasurementFailed({required int viaApi, required int silent}) => viaApi >= 3 && silent == viaApi;

/// The order the offline check takes the servers in: the ones the core's URL test heard from,
/// fastest first, then the rest as listed (each of those gets the quick probe and is let go soon).
List<String> happGeminiOfflineOrder(List<String> tags, Map<String, int> prefilter) {
  final alive = [
    for (final t in tags)
      if ((prefilter[t] ?? 0) > 0) t,
  ]..sort((a, b) => prefilter[a]!.compareTo(prefilter[b]!));
  return [
    ...alive,
    for (final t in tags)
      if ((prefilter[t] ?? 0) <= 0) t,
  ];
}

/// Nothing connected: a proxy-only test core with [profile]'s servers. The core's own URL test
/// runs over all of them at once first; then each is selected in turn and gets the full check
/// through the local port, the ones that answered first. The user's own connection does not exist
/// meanwhile, and connecting calls the test off at once.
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
      // 1. every server at once by the core's own URL test (a few seconds for all of them)
      final prefilter = <String, int>{};
      if (tags.length > 1) {
        StreamSubscription<OutboundGroupList>? watch;
        try {
          watch = fg.outboundsInfo(Empty()).cancelOnUnsubscribe.listen((list) {
            for (final group in list.items) {
              for (final item in group.items) {
                if (item.isGroup || !tags.contains(item.tag)) continue;
                final d = item.urlTestDelay;
                if (d > 0 && d < 65000) prefilter[item.tag] = d;
                if (d >= 65000) prefilter[item.tag] = -1;
              }
            }
          }, onError: (Object _) {});
          try {
            await fg.urlTest(UrlTestRequest(tag: happMainSelectorTag));
          } catch (_) {}
          final until = DateTime.now().add(HappGeminiConfig.prefilterBudget);
          while (!core.offlineTest.cancelled && DateTime.now().isBefore(until) && !tags.every(prefilter.containsKey)) {
            await Future.any([Future<void>.delayed(const Duration(milliseconds: 200)), core.offlineTest.onCancel]);
          }
        } finally {
          await watch?.cancel();
        }
      }
      // 2. the full check, server by server (one selector in the test core)
      for (final tag in happGeminiOfflineOrder(tags, prefilter)) {
        if (core.offlineTest.cancelled) return true;
        try {
          final picked = await fg.selectOutbound(
            SelectOutboundRequest(groupTag: happMainSelectorTag, outboundTag: tag),
          );
          if (picked.code != ResponseCode.OK) {
            _store(ref, profile.id, tag, (verdict: HappGeminiVerdict.noAnswer, ping: -1, at: DateTime.now()));
            continue;
          }
          final known = prefilter[tag];
          final x = await happGeminiExactCheck(
            port: options.mixedPort,
            secret: secret,
            testUrl: options.connectionTestUrl,
            knownPing: known != null && known > 0 ? known : null,
            cancelled: () => core.offlineTest.cancelled,
          );
          _store(ref, profile.id, tag, x.result, country: x.country);
          HappCheckLog.add('gemini', 'offline [$tag] exact: ${x.result.verdict.name}, Google: ${x.country ?? '?'}, ${x.why}');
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
