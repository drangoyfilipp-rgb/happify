import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/features/app_update/notifier/app_update_notifier.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/happ/happ_ping_plan.dart';
import 'package:hiddify/features/happ/happ_switch_guard.dart';
import 'package:hiddify/features/happ/happ_whats_new.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/happify_last_server.dart';
import 'package:hiddify/features/happ/happify_offline_ping.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_traffic_saving.dart';
import 'package:hiddify/features/happ/reliability/happ_bypass.dart';
import 'package:hiddify/features/happ/reliability/happ_diagnostics.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_runtime.dart';
import 'package:hiddify/features/happ/reliability/happ_notifications.dart';
import 'package:hiddify/features/happ/reliability/happ_platform.dart';
import 'package:hiddify/features/happ/reliability/happ_profile_sort_state.dart';
import 'package:hiddify/features/happ/reliability/happ_user_pick.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/profile/notifier/profiles_update_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _platform = MethodChannel('com.hiddify.app/platform');

/// Updates every subscription that is due, in the background; never throws, never blocks the UI.
Future<void> happCatchUpSubscriptions(WidgetRef ref, {bool opened = false}) async {
  try {
    if (!ref.read(Preferences.introCompleted)) return;
    await ref.read(foregroundProfilesUpdateNotifierProvider.notifier).catchUp(opened: opened);
  } catch (_) {
    // the next open or the 15-min tick tries again
  }
}

/// The kill switch as Android sees it: whether the system keeps Happify always on and blocks
/// traffic without it. Unknown while the VPN is off or before Android 10.
Future<({bool known, bool alwaysOn, bool lockdown})> killSwitchState() async {
  try {
    final map = await _platform.invokeMapMethod<String, dynamic>('kill_switch_state');
    return (
      known: map?['known'] == true,
      alwaysOn: map?['alwaysOn'] == true,
      lockdown: map?['lockdown'] == true,
    );
  } catch (_) {
    return (known: false, alwaysOn: false, lockdown: false);
  }
}

/// What Happify does around the app's life, wrapping the app:
/// - on open: updates due subscriptions, then tests one stale batch, so a
///   ping of the old list never shows over the new one;
/// - "Keep VPN on": when the tunnel fails on its own, connects again, waiting longer each time.
///   A stop by the user (the button, the notification, the tile) is never undone.
/// - remembers the last server of each profile.
class HappifyLifecycle extends HookConsumerWidget {
  const HappifyLifecycle({super.key, required this.child});

  final Widget child;


  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // counts the connections this app starts from the very beginning: a tunnel that was already
    // up when the app opened keeps the server the core has
    ref.listen(happConnectStartsProvider, (_, _) {});
    ref.listen(happifyLastServerProvider, (_, _) {});
    // the user picked a server: the one «Последний сервер» brings back in this profile (the
    // failover's own switches never emit this)
    ref.listen<HappUserPick?>(happUserPickProvider, (_, pick) {
      if (pick == null || pick.groupTag != happMainSelectorTag) return;
      unawaited(happSaveUserPick(ref.read(sharedPreferencesProvider).valueOrNull, ref.read(activeProfileProvider).valueOrNull?.id, pick));
    });
    // «Автопереключение при сбое» and the liveness indicator, while connected
    ref.listen(happFailoverRuntimeProvider, (_, _) {});
    // режим «Gemini»: the server in use checked for Gemini while connected (nothing in «Обычный»)
    ref.listen(happGeminiWatchdogProvider, (_, _) {});
    // build-111: the mode's own check on entering is called off the moment the mode goes off, by
    // whatever way, or the VPN under it stops or starts
    ref.listen<bool>(HappifyPrefs.geminiMode, (prev, on) {
      if (prev == true && !on) happGeminiModeCancel(ProviderScope.containerOf(context, listen: false));
    });
    ref.listen<bool>(serviceRunningProvider, (prev, next) {
      if (prev != null && prev != next) happGeminiModeOnConnectionChange(ProviderScope.containerOf(context, listen: false));
    });
    // «Уведомления» about the subscriptions and the VPN
    ref.listen(happNotificationsWatcherProvider, (_, _) {});
    // «Диагностика» records failures from the start
    ref.listen(happDiagnosticsProvider, (_, _) {});
    // each subscription's sort: the old shared rule handed over once; keys of deleted ones removed
    ref.listen(happProfilePrefsMaintenanceProvider, (_, _) {});
    // «Мимо VPN» from the VPN notification: the picker over whatever screen is open
    useEffect(() {
      final sub = HappPlatform.actions.listen((action) {
        if (action == 'bypass') unawaited(happShowBypassPicker());
        if (action == happGeminiShortcutAction) unawaited(happGeminiBestFromShortcut());
      });
      // asked for while the app was starting
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 800), () async {
          // «Что нового в build-N» once after an update (silent offline)
          unawaited(Future<void>.delayed(const Duration(seconds: 2), happShowWhatsNewIfUpdated));
          final pending = await HappPlatform.takePendingAction();
          if (pending == 'bypass') await happShowBypassPicker();
          if (pending == happGeminiShortcutAction) {
            // the subscriptions and the core list load first
            await Future<void>.delayed(const Duration(milliseconds: 1500));
            await happGeminiBestFromShortcut();
          }
        }),
      );
      return sub.cancel;
    }, const []);
    // kept alive: «Экономия трафика» follows mobile data by itself
    ref.listen(happTrafficSavingProvider, (_, _) {});
    final busy = useRef(false);
    final pingPending = useRef(false);
    final retries = useRef(0);
    final retryTimer = useRef<Timer?>(null);
    final lastPing = useRef<DateTime?>(null);

    final offset = useRef(0);
    Future<void> ping() async {
      if (!context.mounted || !happInForeground || !ref.read(HappifyPrefs.pingOnOpen) ||
          ref.read(happTrafficSavingProvider) || !ref.read(serviceRunningProvider) || HappSwitchActivity.busy) {
        return;
      }
      pingPending.value = false;
      final last = lastPing.value;
      final now = DateTime.now();
      if (last != null && now.difference(last) < const Duration(minutes: 2)) return;
      final id = ref.read(activeProfileProvider).valueOrNull?.id;
      if (id == null || ref.read(happPingPending).containsKey(id)) return;
      final group = ref.read(proxiesOverviewNotifierProvider).valueOrNull;
      if (group == null || group.items.isEmpty) {
        pingPending.value = true;
        return;
      }
      final tags = happResumePing([
        for (final p in group.items)
          (tag: p.tag, isGroup: p.isGroup, visible: p.isVisible, delay: p.urlTestDelay,
           testedAt: p.hasUrlTestTime() ? p.urlTestTime.toDateTime() : null),
      ], now, offset: offset.value);
      if (tags.isEmpty) return;
      lastPing.value = now;
      offset.value += tags.length;
      final repo = ref.read(proxyRepositoryProvider);
      await Future.wait([for (final tag in tags) repo.urlTest(tag).run()]);
    }
    ref.listen(proxiesOverviewNotifierProvider.select((g) => g.valueOrNull?.items.isNotEmpty ?? false), (_, ready) {
      if (ready && pingPending.value && !busy.value) unawaited(ping());
    });

    Future<void> onOpen() async {
      if (busy.value || !happInForeground || !ref.read(Preferences.introCompleted)) return;
      busy.value = true;
      try {
        await happCatchUpSubscriptions(ref, opened: true);
        if (!context.mounted) return;
        final saving = ref.read(happTrafficSavingProvider);
        if (ref.read(HappifyPrefs.pingOnOpen) && !saving) {
          if (ref.read(serviceRunningProvider)) {
            await ping();
          } else {
            // tested once the VPN is up
            pingPending.value = true;
          }
        }
      } catch (_) {
        // nothing to update or test now
      } finally {
        busy.value = false;
      }
    }

    // «Проверять обновления»: a newer Happify build, at most every 6 hours (checkOnStart throttles)
    final updatePrompt = useRef(false);
    Future<void> selfUpdate() async {
      if (updatePrompt.value || !ref.read(HappifyPrefs.checkUpdates) || !ref.read(Preferences.introCompleted)) return;
      updatePrompt.value = true;
      try {
        final release = await ref.read(appUpdateNotifierProvider.notifier).checkOnStart();
        if (release == null) return;
        await ref
            .read(dialogNotifierProvider.notifier)
            .showNewVersion(
              currentVersion: ref.read(appInfoProvider).requireValue.buildNumber,
              newVersion: release,
              canIgnore: true,
            );
      } catch (_) {
        // no network now: the next open tries again
      } finally {
        updatePrompt.value = false;
      }
    }

    ref.listen(connectionNotifierProvider, (previous, next) {
      final was = previous?.valueOrNull;
      final now = next.valueOrNull;
      if (now is Connected) {
        retries.value = 0;
        // the VPN came up (maybe started by the system while the app slept): stale subscriptions
        // are updated now, through the working tunnel
        if (was is! Connected && !busy.value) unawaited(happCatchUpSubscriptions(ref));
        if (pingPending.value && !busy.value) {
          unawaited(Future<void>.delayed(const Duration(seconds: 1), ping));
        }
      }
      // Keep VPN on: only a failure is retried, never a stop the user asked for
      final failed = now is Disconnected && now.connectionFailure != null && (was?.isRunning ?? false);
      if (failed && ref.read(HappifyPrefs.keepConnected) && ref.read(Preferences.startedByUser)) {
        if (retries.value >= 6) return;
        final wait = Duration(seconds: 3 << retries.value);
        retries.value++;
        retryTimer.value?.cancel();
        retryTimer.value = Timer(wait, () async {
          final status = ref.read(connectionNotifierProvider).valueOrNull;
          if (status is Disconnected && ref.read(Preferences.startedByUser) && ref.read(HappifyPrefs.keepConnected)) {
            await ref.read(connectionNotifierProvider.notifier).mayConnect();
          }
        });
      }
      // the user stopped it: nothing waits to bring it back
      if (now is Disconnected && now.connectionFailure == null) retryTimer.value?.cancel();
    });

    useOnAppLifecycleStateChange((_, state) {
      if (state == AppLifecycleState.resumed) {
        unawaited(onOpen());
        unawaited(selfUpdate());
      }
    });
    useEffect(() {
      final timer = Timer(const Duration(seconds: 4), () => unawaited(onOpen()));
      // after the subscription update and the VPN start have had their turn
      final updateTimer = Timer(const Duration(seconds: 10), () => unawaited(selfUpdate()));
      return () {
        timer.cancel();
        updateTimer.cancel();
        retryTimer.value?.cancel();
      };
    }, const []);
    return child;
  }
}
