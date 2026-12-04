import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hiddify/core/router/go_router/go_router_notifier.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_home.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/reliability/happ_check_log.dart';
import 'package:hiddify/features/happ/reliability/happ_platform.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// Build-117: why the Gemini APP can say «Gemini пока недоступен в вашем регионе (1060)» while the
// check says OK, and what Happify does about each reason.
//
// The check asks gemini.google.com (signed out) through the server over IPv4: Google's answer is
// about the server's IPv4 address only. The app is signed in and is a shell over the Google app and
// Play services; what Google sees from it can differ:
// 1. IPv6 outside the tunnel (fixed here): the Gemini mode asks the core for IPv4 only; below
//    Android 13 the tunnel then had no IPv6 route at all, so IPv6 to Google left by Wi-Fi / mobile
//    with the phone's own, Russian address. Now IPv6 always enters the tunnel and is dropped there.
// 2. Google's apps outside the tunnel (fixed here): «Мимо VPN» or a per-app list could leave out
//    the Google app / Play services, which carry the Gemini app's requests. In the Gemini mode they
//    are always in the tunnel.
// 3. The phone's location (shown here, cannot be fixed from a VPN): with location access the Gemini
//    and Google apps send Wi-Fi networks and cell towers to Google, which place the phone in Russia
//    whatever the address is.
// 4. The signed-in account (cannot be seen from outside): Google decides a signed-in user's region
//    from the account (its country, payments profile, recent activity) together with the address;
//    the signed-out page knows nothing of it. «Gemini не работает здесь» marks such a server by hand.
// 5. The app remembers the refusal for a while: after a switch it has to be closed and opened again.

/// What [HappPlatform.routingReport] says about one of Google's apps.
typedef HappGoogleApp = ({String package, bool installed, bool? inTunnel, bool fineLocation, bool coarseLocation});

/// The parts of the report the findings use.
typedef HappPhoneReport = ({
  int sdk,
  bool connected,
  bool? geminiMode,
  bool? v6Routed,
  bool? v6Blackholed,
  bool locationOn,
  bool underlyingIpv6,
  String? privateDns,
  List<HappGoogleApp> apps,
});

HappPhoneReport happPhoneReportOf(Map<String, Object?> r) => (
  sdk: (r['sdk'] as num?)?.toInt() ?? 0,
  connected: r['connected_routing'] == true,
  geminiMode: r['gemini_mode'] as bool?,
  v6Routed: r['v6_routed'] as bool?,
  v6Blackholed: r['v6_blackholed'] as bool?,
  locationOn: r['location_on'] == true,
  underlyingIpv6: r['underlying_ipv6'] == true,
  privateDns: r['private_dns'] as String?,
  apps: [
    for (final a in (r['apps'] as List?) ?? const [])
      if (a is Map && a['package'] is String)
        (
          package: a['package'] as String,
          installed: a['installed'] == true,
          inTunnel: a['in_tunnel'] as bool?,
          fineLocation: a['fine_location'] == true,
          coarseLocation: a['coarse_location'] == true,
        ),
  ],
);

/// How serious a finding is: [problem] can make the app say «недоступен», [fixed] Happify took care
/// of it, [ok] nothing to do.
enum HappFindingLevel { problem, fixed, ok }

typedef HappFinding = ({HappFindingLevel level, String ru, String en});

const _names = {
  'com.google.android.apps.bard': 'Gemini',
  'com.google.android.googlequicksearchbox': 'Google',
  'com.google.android.gms': 'Сервисы Google Play',
  'com.google.android.gsf': 'Google Services Framework',
  'com.android.vending': 'Google Play',
  'com.android.chrome': 'Chrome',
  'com.google.android.webview': 'Android WebView',
};

/// The apps whose location access matters (Play services always has it; it is the system's).
const happGeminiLocationApps = {'com.google.android.apps.bard', 'com.google.android.googlequicksearchbox'};

/// What the phone itself may tell Google, beyond the server's address. Pure, for the tests.
List<HappFinding> happGeminiPhoneFindings(HappPhoneReport r, {bool modeOn = true}) {
  final out = <HappFinding>[];
  final bard = r.apps.where((a) => a.package == 'com.google.android.apps.bard' && a.installed).firstOrNull;
  if (bard == null) {
    out.add((level: HappFindingLevel.ok, ru: 'Приложение Gemini не установлено', en: 'The Gemini app is not installed'));
  }
  if (r.connected && r.geminiMode == false && modeOn) {
    out.add((
      level: HappFindingLevel.problem,
      ru: 'VPN подключён до включения режима Gemini — переподключите VPN, чтобы Google-приложения и IPv6 пошли по правилам режима',
      en: 'The VPN was connected before the Gemini mode — reconnect it so Google\'s apps and IPv6 follow the mode\'s rules',
    ));
  }
  if (r.connected) {
    final outside = [
      for (final a in r.apps)
        if (a.installed && a.inTunnel == false) _names[a.package] ?? a.package,
    ];
    if (outside.isNotEmpty) {
      out.add((
        level: HappFindingLevel.problem,
        ru: 'Идут мимо VPN: ${outside.join(', ')} — Google видит ваш настоящий адрес. Включите режим Gemini (он заводит их в VPN) или уберите их из «Мимо VPN» и списка приложений',
        en: 'Outside the VPN: ${outside.join(', ')} — Google sees your real address. Turn on the Gemini mode (it keeps them in the VPN) or remove them from «Bypass VPN» and the app list',
      ));
    } else {
      out.add((level: HappFindingLevel.ok, ru: 'Gemini, Google и сервисы Google Play идут через VPN', en: 'Gemini, Google and Play services go through the VPN'));
    }
    if (r.v6Blackholed == true) {
      out.add((
        level: HappFindingLevel.fixed,
        ru: 'IPv6 заперт в VPN (на Android ${_android(r.sdk)} он раньше шёл мимо сервера)',
        en: 'IPv6 is kept inside the VPN (on Android ${_android(r.sdk)} it used to bypass the server)',
      ));
    } else if (r.v6Routed == false && r.underlyingIpv6) {
      out.add((
        level: HappFindingLevel.problem,
        ru: 'IPv6 идёт мимо VPN, а у сети есть IPv6 — Google может видеть российский адрес. Включите режим Gemini',
        en: 'IPv6 bypasses the VPN and the network has IPv6 — Google may see a Russian address. Turn on the Gemini mode',
      ));
    }
  } else {
    out.add((level: HappFindingLevel.ok, ru: 'VPN не подключён — маршруты проверю после подключения', en: 'Not connected — routes are checked once connected'));
  }
  final located = [
    for (final a in r.apps)
      if (a.installed && happGeminiLocationApps.contains(a.package) && (a.fineLocation || a.coarseLocation))
        _names[a.package] ?? a.package,
  ];
  if (r.locationOn && located.isNotEmpty) {
    out.add((
      level: HappFindingLevel.problem,
      ru: 'У приложений ${located.join(' и ')} есть доступ к геолокации: по Wi-Fi и вышкам Google видит, что телефон в России, и VPN это не скрывает. Отключите им доступ к местоположению (Настройки → Приложения → … → Разрешения) или выключите геолокацию на время',
      en: '${located.join(' and ')} may read the location: by Wi-Fi and cell towers Google sees the phone in Russia, and a VPN does not hide it. Turn their location access off (Settings → Apps → … → Permissions) or turn location off for a while',
    ));
  }
  if (r.privateDns != null) {
    out.add((
      level: HappFindingLevel.ok,
      ru: 'Частный DNS (${r.privateDns}) идёт через VPN',
      en: 'Private DNS (${r.privateDns}) goes through the VPN',
    ));
  }
  return out;
}

String _android(int sdk) => switch (sdk) {
  >= 35 => '15+',
  34 => '14',
  33 => '13',
  32 || 31 => '12',
  30 => '11',
  29 => '10',
  28 => '9',
  _ => 'SDK $sdk',
};

/// The text after a switch: the Gemini app remembers a refusal for a while.
const happGeminiAppRestartHint = (
  ru: 'Приложение Gemini может помнить ошибку региона: остановите его (Настройки → Приложения → Gemini → Остановить) и откройте снова',
  en: 'The Gemini app may remember the region error: force-stop it (Settings → Apps → Gemini → Force stop) and open it again',
);

/// Asks the phone and writes the findings to «Журнал проверки».
Future<List<HappFinding>?> happGeminiPhoneCheck({bool modeOn = true}) async {
  final raw = await HappPlatform.routingReport();
  if (raw == null) return null;
  final report = happPhoneReportOf(raw);
  final findings = happGeminiPhoneFindings(report, modeOn: modeOn);
  HappCheckLog.add(
    'gemini',
    'phone: sdk ${report.sdk}, mode ${raw['mode']}, v6 routed ${report.v6Routed}, v6 blackholed ${report.v6Blackholed}, '
        'underlying v6 ${report.underlyingIpv6}, private dns ${report.privateDns ?? 'off'}, location ${report.locationOn}; apps: '
        '${report.apps.where((a) => a.installed).map((a) => '${_names[a.package] ?? a.package}=${a.inTunnel == null ? '?' : a.inTunnel! ? 'VPN' : 'BYPASS'}${a.fineLocation || a.coarseLocation ? '+loc' : ''}').join(', ')}',
  );
  return findings;
}

/// The server really in use of [group]: through lowest / balance, the one they picked.
String? _inUse(ProviderContainer ref) {
  final group = ref.read(proxiesOverviewNotifierProvider).valueOrNull;
  if (group == null) return null;
  final sel = group.items.where((e) => e.tag == group.selected).firstOrNull;
  if (sel != null && sel.isGroup && sel.hasGroupSelectedTag()) return sel.groupSelectedTag;
  return group.selected.isEmpty ? null : group.selected;
}

/// Build-117 «Gemini не работает здесь»: the server in use is marked blocked for 6 h and the best
/// other server Gemini works through is connected at once.
Future<void> happGeminiNotWorkingHere(BuildContext context, ProviderContainer ref) async {
  void say(String ru, String en, {int seconds = 4}) {
    final ctx = context.mounted ? context : rootNavKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    ScaffoldMessenger.maybeOf(ctx)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(duration: Duration(seconds: seconds), content: Text(hr(ctx, ru, en))));
  }

  final profile = ref.read(activeProfileProvider).valueOrNull;
  final current = _inUse(ref);
  if (profile == null || !ref.read(serviceRunningProvider) || current == null) {
    say('Сначала подключитесь к серверу', 'Connect to a server first');
    return;
  }
  await happGeminiMarkBlocked(ref, profile.id, current);
  say('Отметил: Gemini не работает на ${happCleanName(current)} (6 ч). Ищу другой сервер…',
      'Marked: Gemini does not work on ${happCleanName(current)} (6 h). Looking for another server…');
  final to = await happGeminiSwitchToBest(ref, profile.id, from: current, notify: false);
  if (to == null) {
    say('Другого сервера с Gemini не нашёл. Отметки можно сбросить в режиме Gemini',
        'Found no other server with Gemini. The marks can be reset in the Gemini mode');
  } else {
    say('Переключил на ${happCleanName(to)}. ${happGeminiAppRestartHint.ru}',
        'Switched to ${happCleanName(to)}. ${happGeminiAppRestartHint.en}', seconds: 8);
  }
  unawaited(happGeminiPhoneCheck(modeOn: ref.read(HappifyPrefs.geminiMode)));
}

/// «Проверка телефона» in the Gemini mode's sheet: what besides the server may give the phone away.
class HappGeminiPhoneCheckView extends StatefulWidget {
  const HappGeminiPhoneCheckView({super.key});

  @override
  State<HappGeminiPhoneCheckView> createState() => _HappGeminiPhoneCheckViewState();
}

class _HappGeminiPhoneCheckViewState extends State<HappGeminiPhoneCheckView> {
  late Future<List<HappFinding>?> _findings = happGeminiPhoneCheck();

  @override
  Widget build(BuildContext context) => FutureBuilder<List<HappFinding>?>(
    future: _findings,
    builder: (context, snap) {
      final list = snap.data;
      if (snap.connectionState != ConnectionState.done) {
        return const Padding(padding: EdgeInsets.all(8), child: LinearProgressIndicator());
      }
      if (list == null) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(hr(context, 'Проверка телефона', 'Phone check'), style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
              IconButton(
                icon: const Icon(Icons.refresh_rounded, size: 18),
                visualDensity: VisualDensity.compact,
                onPressed: () => setState(() => _findings = happGeminiPhoneCheck()),
              ),
            ],
          ),
          for (final f in list)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    switch (f.level) {
                      HappFindingLevel.problem => Icons.warning_amber_rounded,
                      HappFindingLevel.fixed => Icons.build_circle_outlined,
                      HappFindingLevel.ok => Icons.check_circle_outline_rounded,
                    },
                    size: 16,
                    color: switch (f.level) {
                      HappFindingLevel.problem => Colors.orange,
                      HappFindingLevel.fixed => const Color(0xFF4F8BF9),
                      HappFindingLevel.ok => Colors.green,
                    },
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(hr(context, f.ru, f.en), style: const TextStyle(fontSize: 12))),
                ],
              ),
            ),
        ],
      );
    },
  );
}
