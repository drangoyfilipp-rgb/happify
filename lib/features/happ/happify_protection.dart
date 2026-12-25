import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hiddify/core/utils/preferences_utils.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
import 'package:hiddify/features/happ/reliability/happ_core_log.dart';
import 'package:hiddify/features/happ/reliability/happ_platform.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// «Защита (экспериментально)»: an app firewall, a tracker block and traffic by app, in the
// settings only, all off by default.
//
// The idea and the screens follow Rethink (celzero/rethink-app, Apache-2.0): its app firewall
// (a searchable list of apps, each with a "block internet" switch) and its per-app network
// statistics. Rethink is Kotlin with its own Go engine (firestack), so none of its code fits here
// and none was copied; everything below is Happify's, done with sing-box route rules and the
// core's local control API.

abstract final class HappProtectionPrefs {
  /// «Блокировать интернет приложениям»: the apps chosen get no internet through the VPN.
  static final firewall = PreferencesNotifier.create<bool, bool>("happify_firewall", false);

  /// The apps the firewall blocks, one package per line.
  static final firewallApps = PreferencesNotifier.create<String, String>("happify_firewall_apps", "");

  /// «Блокировать трекеры»: analytics, telemetry and tracking domains, apart from the ad block.
  static final blockTrackers = PreferencesNotifier.create<bool, bool>("happify_block_trackers", false);

  /// «Статистика по приложениям»: the open connections read every few seconds, while its screen
  /// is open, to add up the traffic of each app.
  static final stats = PreferencesNotifier.create<bool, bool>("happify_protection_stats", false);
}

List<String> happFirewallList(String raw) =>
    raw.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet().toList();

/// The firewall rule: every connection of the apps chosen is refused («block» in Hiddify's rules,
/// the core's reject). Null when the firewall is off or no app is chosen. Android tells the core
/// which app opened each connection (Android 10 and later); an app left out of the VPN («Мимо VPN»,
/// per-app settings) never reaches it, so it is not blocked.
Rule? happFirewallRule({required bool enabled, required List<String> apps}) {
  if (!enabled || apps.isEmpty) return null;
  return Rule(name: 'happify:firewall', enabled: true, outbound: Outbound.block, packageNames: apps);
}

/// The tracker lists (sing-box binary rule sets, rebuilt daily from the original lists by
/// razaxq/dns-blocklists-sing-box): Mullvad's privacy list (trackers, analytics) and HaGeZi's lists
/// of the trackers built into phones and their apps. Not ads: those are «Блокировать рекламу».
const happTrackerRuleSets = [
  'https://raw.githubusercontent.com/razaxq/dns-blocklists-sing-box/rule-set/mullvad-privacy.srs',
  'https://raw.githubusercontent.com/razaxq/dns-blocklists-sing-box/rule-set/hagezi-tracker-xiaomi.srs',
  'https://raw.githubusercontent.com/razaxq/dns-blocklists-sing-box/rule-set/hagezi-tracker-samsung.srs',
  'https://raw.githubusercontent.com/razaxq/dns-blocklists-sing-box/rule-set/hagezi-tracker-huawei.srs',
  'https://raw.githubusercontent.com/razaxq/dns-blocklists-sing-box/rule-set/hagezi-tracker-oppo-realme.srs',
  'https://raw.githubusercontent.com/razaxq/dns-blocklists-sing-box/rule-set/hagezi-tracker-vivo.srs',
  'https://raw.githubusercontent.com/razaxq/dns-blocklists-sing-box/rule-set/hagezi-tracker-tiktok.srs',
];

Rule? happTrackersRule({required bool enabled}) =>
    enabled ? Rule(name: 'happify:block-trackers', enabled: true, outbound: Outbound.block, ruleSets: happTrackerRuleSets) : null;

/// The traffic of one app since the statistics screen was opened.
class HappAppTraffic {
  HappAppTraffic(this.package);

  final String package;
  int upload = 0;
  int download = 0;
  int connections = 0;

  int get total => upload + download;
}

/// Adds the connections of one read of the core's list to [byApp]: each connection counted once by
/// its id, its bytes as the core counts them so far ([seen] keeps what was already added).
void happAddConnections(
  List<Map<String, dynamic>> list,
  Map<String, HappAppTraffic> byApp,
  Map<String, ({int up, int down})> seen,
) {
  for (final c in list) {
    final id = c['id'];
    final meta = c['metadata'];
    if (id is! String || meta is! Map) continue;
    final package = happPackageOfProcessPath(meta['processPath'] as String?) ?? '';
    final up = (c['upload'] as num?)?.toInt() ?? 0;
    final down = (c['download'] as num?)?.toInt() ?? 0;
    final before = seen[id];
    final app = byApp.putIfAbsent(package, () => HappAppTraffic(package));
    if (before == null) app.connections++;
    app.upload += up - (before?.up ?? 0);
    app.download += down - (before?.down ?? 0);
    seen[id] = (up: up, down: down);
  }
}

String happBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
}

/// Settings → «Защита (экспериментально)».
class HappProtectionSection extends ConsumerWidget {
  const HappProtectionSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final apps = happFirewallList(ref.watch(HappProtectionPrefs.firewallApps));
    void open(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 4),
          child: Text(
            hr(context, 'Защита · Экспериментально', 'Protection · Experimental'),
            style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.primary),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Text(
            hr(
              context,
              'По образцу Rethink. Пока проверяется: если что-то перестало работать — выключи. Работает, только когда VPN включён.',
              'Modelled on Rethink. Still being tested: turn it off if something stops working. Works only while the VPN is on.',
            ),
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
        SwitchListTile.adaptive(
          secondary: const Icon(Icons.app_blocking_rounded),
          title: Text(hr(context, 'Блокировать интернет приложениям', 'Block internet for apps')),
          subtitle: Text(
            hr(
              context,
              'Выбранные приложения не получат интернет через VPN. Android 10 и новее. Приложения «Мимо VPN» не блокируются',
              'The apps chosen get no internet through the VPN. Android 10 and later. Apps that bypass the VPN are not blocked',
            ),
          ),
          value: ref.watch(HappProtectionPrefs.firewall),
          onChanged: ref.read(HappProtectionPrefs.firewall.notifier).update,
        ),
        ListTile(
          contentPadding: const EdgeInsetsDirectional.only(start: 72, end: 16),
          title: Text(hr(context, 'Приложения', 'Apps')),
          subtitle: Text(
            apps.isEmpty ? hr(context, 'Не выбраны', 'None chosen') : hr(context, 'Заблокировано: ${apps.length}', 'Blocked: ${apps.length}'),
          ),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => open(const HappFirewallPage()),
        ),
        SwitchListTile.adaptive(
          secondary: const Icon(Icons.visibility_off_rounded),
          title: Text(hr(context, 'Блокировать трекеры', 'Block trackers')),
          subtitle: Text(
            hr(
              context,
              'Аналитика, телеметрия и слежка приложений и телефона (списки Mullvad и HaGeZi). Отдельно от рекламы',
              "Analytics, telemetry and tracking by apps and the phone (Mullvad and HaGeZi lists). Apart from ads",
            ),
          ),
          value: ref.watch(HappProtectionPrefs.blockTrackers),
          onChanged: ref.read(HappProtectionPrefs.blockTrackers.notifier).update,
        ),
        SwitchListTile.adaptive(
          secondary: const Icon(Icons.query_stats_rounded),
          title: Text(hr(context, 'Статистика по приложениям', 'Traffic by app')),
          subtitle: Text(
            hr(
              context,
              'Сколько трафика у каждого приложения через VPN и что заблокировано правилами',
              'How much traffic each app sends through the VPN, and what the rules block',
            ),
          ),
          value: ref.watch(HappProtectionPrefs.stats),
          onChanged: ref.read(HappProtectionPrefs.stats.notifier).update,
        ),
        if (ref.watch(HappProtectionPrefs.stats))
          ListTile(
            contentPadding: const EdgeInsetsDirectional.only(start: 72, end: 16),
            title: Text(hr(context, 'Открыть статистику', 'Open the statistics')),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => open(const HappProtectionStatsPage()),
          ),
      ],
    );
  }
}

/// The app firewall: every app with a «block» switch, the blocked ones first, as in Rethink.
class HappFirewallPage extends ConsumerStatefulWidget {
  const HappFirewallPage({super.key});

  @override
  ConsumerState<HappFirewallPage> createState() => _HappFirewallPageState();
}

class _HappFirewallPageState extends ConsumerState<HappFirewallPage> {
  List<({String package, String name})>? _apps;
  String _filter = '';

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    var apps = const <({String package, String name})>[];
    try {
      apps = await HappPlatform.launchableApps().timeout(const Duration(seconds: 20));
    } catch (_) {}
    if (!mounted) return;
    setState(() => _apps = [...apps]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase())));
  }

  Future<void> _set(String package, bool blocked) async {
    final list = happFirewallList(ref.read(HappProtectionPrefs.firewallApps));
    if (blocked) {
      if (!list.contains(package)) list.add(package);
    } else {
      list.remove(package);
    }
    await ref.read(HappProtectionPrefs.firewallApps.notifier).update(list.join('\n'));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final blocked = happFirewallList(ref.watch(HappProtectionPrefs.firewallApps)).toSet();
    final enabled = ref.watch(HappProtectionPrefs.firewall);
    final apps = _apps;
    final shown = apps == null
        ? const <({String package, String name})>[]
        : [
            ...apps.where((a) => blocked.contains(a.package)),
            ...apps.where((a) => !blocked.contains(a.package)),
          ].where((a) => _filter.isEmpty || a.name.toLowerCase().contains(_filter) || a.package.toLowerCase().contains(_filter)).toList();
    // packages chosen before that are no longer launchable stay listed, to be unblocked
    final missing = apps == null ? const <String>[] : blocked.where((p) => !apps.any((a) => a.package == p)).toList();
    return Scaffold(
      appBar: AppBar(title: Text(hr(context, 'Блокировка приложений', 'App firewall'))),
      body: ListView(
        children: [
          if (!enabled)
            MaterialBanner(
              content: Text(hr(context, 'Блокировка выключена: список сохранится, но не действует', 'The firewall is off: the list is kept but not applied')),
              actions: [
                TextButton(
                  onPressed: () => ref.read(HappProtectionPrefs.firewall.notifier).update(true),
                  child: Text(hr(context, 'Включить', 'Turn on')),
                ),
              ],
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search_rounded),
                hintText: hr(context, 'Поиск', 'Search'),
                border: const OutlineInputBorder(),
              ),
              onChanged: (v) => setState(() => _filter = v.trim().toLowerCase()),
            ),
          ),
          if (apps == null)
            const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
          else ...[
            if (apps.isEmpty)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(hr(context, 'Не удалось получить список приложений', 'Could not get the list of apps'), textAlign: TextAlign.center),
              ),
            for (final p in missing)
              SwitchListTile.adaptive(
                title: Text(p),
                value: true,
                onChanged: (v) => _set(p, v),
              ),
            for (final a in shown)
              SwitchListTile.adaptive(
                secondary: Icon(blocked.contains(a.package) ? Icons.block_rounded : Icons.apps_rounded,
                    color: blocked.contains(a.package) ? theme.colorScheme.error : null),
                title: Text(a.name),
                subtitle: Text(a.package, maxLines: 1, overflow: TextOverflow.ellipsis),
                value: blocked.contains(a.package),
                onChanged: (v) => _set(a.package, v),
              ),
          ],
        ],
      ),
    );
  }
}

/// Traffic by app while the screen is open, from the core's list of open connections (its local
/// control API), and what the protection rules block now.
class HappProtectionStatsPage extends ConsumerStatefulWidget {
  const HappProtectionStatsPage({super.key});

  @override
  ConsumerState<HappProtectionStatsPage> createState() => _HappProtectionStatsPageState();
}

class _HappProtectionStatsPageState extends ConsumerState<HappProtectionStatsPage> {
  final _byApp = <String, HappAppTraffic>{};
  final _seen = <String, ({int up, int down})>{};
  Map<String, String> _labels = const {};
  Timer? _timer;
  String? _error;
  bool _reading = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_read()));
    unawaited(_read());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _read() async {
    if (_reading || !ref.read(serviceRunningProvider)) return;
    final options = ref.read(ConfigOptions.singboxConfigOptions);
    if (!options.enableClashApi || options.webSecret.isEmpty) {
      setState(() => _error = hr(context, 'Нужен API ядра (включён по умолчанию)', "Needs the core's API (on by default)"));
      return;
    }
    _reading = true;
    try {
      final list = await HappClashApi(port: options.clashApiPort, secret: options.webSecret).connections();
      happAddConnections(list, _byApp, _seen);
      final unknown = _byApp.keys.where((p) => p.isNotEmpty && !_labels.containsKey(p)).toList();
      if (unknown.isNotEmpty) _labels = {..._labels, ...await HappPlatform.appLabels(unknown)};
      if (mounted) setState(() => _error = null);
    } on HappClashUnavailable {
      if (mounted) setState(() => _error = hr(context, 'Ядро ещё не готово', 'The core is not ready yet'));
    } catch (_) {
      // a list that could not be read this time
    } finally {
      _reading = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final running = ref.watch(serviceRunningProvider);
    final apps = _byApp.values.toList()..sort((a, b) => b.total.compareTo(a.total));
    final blockedApps = ref.watch(HappProtectionPrefs.firewall) ? happFirewallList(ref.watch(HappProtectionPrefs.firewallApps)) : const <String>[];
    final trackers = ref.watch(HappProtectionPrefs.blockTrackers);
    final small = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Scaffold(
      appBar: AppBar(
        title: Text(hr(context, 'Статистика', 'Statistics')),
        actions: [
          IconButton(
            tooltip: hr(context, 'Сбросить', 'Reset'),
            icon: const Icon(Icons.restart_alt_rounded),
            onPressed: () => setState(() {
              _byApp.clear();
              _seen.clear();
            }),
          ),
        ],
      ),
      body: ListView(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(hr(context, 'Что блокируется', 'What is blocked'), style: theme.textTheme.titleSmall),
          ),
          ListTile(
            leading: const Icon(Icons.app_blocking_rounded),
            title: Text(hr(context, 'Приложений без интернета: ${blockedApps.length}', 'Apps without internet: ${blockedApps.length}')),
          ),
          ListTile(
            leading: const Icon(Icons.visibility_off_rounded),
            title: Text(trackers
                ? hr(context, 'Трекеры: ${happTrackerRuleSets.length} списков', 'Trackers: ${happTrackerRuleSets.length} lists')
                : hr(context, 'Трекеры не блокируются', 'Trackers are not blocked')),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              hr(
                context,
                'Число отдельных заблокированных соединений ядро пока не сообщает (оно пишет их только в подробный журнал), поэтому здесь — что включено, а ниже — трафик приложений, которые выходят в интернет.',
                "The core does not report each blocked connection yet (it logs them only at the debug level), so this shows what is on, and below, the traffic of the apps that do go online.",
              ),
              style: small,
            ),
          ),
          const Divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(hr(context, 'Трафик по приложениям (с открытия экрана)', 'Traffic by app (since this screen opened)'), style: theme.textTheme.titleSmall),
          ),
          if (!running)
            Padding(padding: const EdgeInsets.all(16), child: Text(hr(context, 'VPN выключен', 'The VPN is off')))
          else if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_error!))
          else if (apps.isEmpty)
            Padding(padding: const EdgeInsets.all(16), child: Text(hr(context, 'Пока нет соединений', 'No connections yet'))),
          for (final a in apps)
            ListTile(
              leading: const Icon(Icons.apps_rounded),
              title: Text(a.package.isEmpty ? hr(context, 'Приложение не определено', 'Unknown app') : (_labels[a.package] ?? a.package)),
              subtitle: Text('↑ ${happBytes(a.upload)}  ↓ ${happBytes(a.download)}  ·  ${hr(context, 'соединений', 'connections')}: ${a.connections}'),
            ),
        ],
      ),
    );
  }
}
