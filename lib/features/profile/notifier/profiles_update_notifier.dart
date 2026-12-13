import 'dart:convert';

import 'package:dartx/dartx.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/happ/happ_sub_update.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/features/happ/happify_traffic_saving.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/profile_notifier.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:meta/meta.dart';
import 'package:neat_periodic_task/neat_periodic_task.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'profiles_update_notifier.g.dart';

typedef ProfileUpdateStatus = ({String name, bool success});

@Riverpod(keepAlive: true)
class ForegroundProfilesUpdateNotifier extends _$ForegroundProfilesUpdateNotifier with AppLogger {
  static const prefKey = "profiles_update_check";
  static const interval = Duration(minutes: 15);

  /// When each profile began to fail its updates, by id: until one succeeds.
  static const failingKey = "profiles_update_failing_since";

  /// A profile whose updates failed this long is no longer updated on its own; a manual update
  /// still runs, and one that succeeds starts over.
  static const giveUpAfter = Duration(days: 3);

  @override
  Stream<ProfileUpdateStatus?> build() {
    var cycleCount = 0;
    _scheduler = NeatPeriodicTaskScheduler(
      name: 'profiles update worker',
      interval: interval,
      timeout: const Duration(minutes: 5),
      task: () async {
        loggy.debug("cycle [${cycleCount++}]");
        await updateProfiles();
      },
    );

    ref.onDispose(() async {
      await _scheduler?.stop();
      _scheduler = null;
    });

    if (ref.watch(Preferences.introCompleted)) {
      loggy.debug("intro done, starting");
      _scheduler?.start();
    } else {
      loggy.debug("intro in process, skipping");
    }
    return const Stream.empty();
  }

  NeatPeriodicTaskScheduler? _scheduler;
  bool _forceNextRun = false;
  bool _catchUpNextRun = false;
  bool _openNextRun = false;
  DateTime? _lastCatchUp;
  DateTime? _lastOpen;

  /// Happify: the app came back (or the VPN started) after a while: every subscription whose own
  /// interval has passed is updated now, in the background, instead of waiting for the next 15-min
  /// tick, which never came while Android kept the app asleep. Not forced: a subscription that is
  /// not due is left alone, and nothing is reported. At most once a minute.
  Future<void> catchUp({bool opened = false}) async {
    final now = DateTime.now();
    final last = _lastCatchUp;
    if (!opened && last != null && now.difference(last) < const Duration(minutes: 1)) return;
    if (opened) {
      final previous = _lastOpen;
      if (previous != null && now.difference(previous) < const Duration(minutes: 1)) return;
      _lastOpen = now;
      _openNextRun = true;
    }
    _lastCatchUp = now;
    loggy.debug("catching up on due updates");
    _catchUpNextRun = true;
    await _scheduler?.trigger();
  }

  Future<void> trigger() async {
    loggy.debug("triggering update");
    _forceNextRun = true;
    await _scheduler?.trigger();
  }

  /// Whether a profile failing since [since] is no longer updated on its own at [now].
  @visibleForTesting
  static bool gaveUp(DateTime? since, DateTime now) => since != null && now.difference(since) >= giveUpAfter;

  Map<String, DateTime> _failingSince() {
    final raw = ref.read(sharedPreferencesProvider).requireValue.getString(failingKey);
    if (raw == null) return {};
    try {
      return {
        for (final MapEntry(:key, :value) in (jsonDecode(raw) as Map).cast<String, String>().entries)
          if (DateTime.tryParse(value) case final since?) key: since,
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveFailing(Map<String, DateTime> failing) => ref
      .read(sharedPreferencesProvider)
      .requireValue
      .setString(failingKey, jsonEncode({for (final e in failing.entries) e.key: e.value.toIso8601String()}));

  @visibleForTesting
  Future<void> updateProfiles() async {
    do {
      await _updateOnce();
    } while (_catchUpNextRun || _forceNextRun);
  }

  Future<void> _updateOnce() async {
    final opened = _openNextRun;
    _openNextRun = false;
    var force = false;
    if (_forceNextRun) {
      force = true;
      _forceNextRun = false;
    }
    final catchUp = _catchUpNextRun;
    _catchUpNextRun = false;

    final previousRun = DateTime.tryParse(ref.read(sharedPreferencesProvider).requireValue.getString(prefKey) ?? "");
    // Build-42: a skipped check no longer counts as a run, and a run is stamped with its start: before,
    // the end of a run that updated something made the next check (15 min after its start) "too soon",
    // and every skip stamped itself again, so an hourly subscription waited up to 1.5 h
    if (!force && !catchUp && !happUpdateCheckDue(previousRun, DateTime.now(), interval)) {
      loggy.debug("too soon! previous run: [$previousRun]");
      return;
    }
    final startedAt = DateTime.now();
    try {
      loggy.debug("${force ? "[FORCED] " : ""}running, previous run: [$previousRun]");

      final remoteProfiles = await ref
          .read(profileRepositoryProvider)
          .requireValue
          .watchAll()
          .map(
            (event) => event.getOrElse((f) {
              loggy.error("error getting profiles", f);
              throw f;
            }).whereType<RemoteProfileEntity>(),
          )
          .first;

      final failing = _failingSince();
      final now = DateTime.now();
      final saving = ref.read(happTrafficSavingProvider);
      // a profile updated since it began to fail works again (a manual update, say)
      failing.removeWhere(
        (id, since) =>
            remoteProfiles.none((p) => p.id == id) ||
            remoteProfiles.any((p) => p.id == id && p.lastUpdate.isAfter(since)),
      );
      final toUpdate = remoteProfiles.where((profile) {
        // the user is here (a catch-up on open): a subscription that kept failing is tried again
        if (!force && !catchUp && gaveUp(failing[profile.id], now)) {
          loggy.debug("skipping profile [${profile.id}] update: failing since [${failing[profile.id]}]");
          return false;
        }
        final ownInterval = profile.options?.updateInterval;
        // Happify: «Экономия трафика» updates on its own far less often
        final updateInterval = happEffectiveUpdateEvery(
          ownInterval, saving: saving, stretch: happSavingUpdateInterval,
        );
        final shouldUpdate = force || happDueOnWake(
          active: profile.active,
          updateOnOpen: opened && ref.read(HappifyPrefs.updateOnOpen),
          saving: saving,
          interval: updateInterval,
          lastUpdate: profile.lastUpdate,
          now: now,
        );
        if (!shouldUpdate) {
          loggy.debug(
            "skipping profile [${profile.id}] update. last successful update: [${profile.lastUpdate}] - interval: [${profile.options?.updateInterval}]",
          );
        }
        return shouldUpdate;
      }).toList();

      final activeIndex = toUpdate.indexWhere((profile) => profile.active);
      if (activeIndex > 0) toUpdate.insert(0, toUpdate.removeAt(activeIndex));
      var successCount = 0;
      final failedNames = <String>[];
      // Sequential on purpose: validation and the active-profile reconnect share
      // one native core that is not safe to call concurrently (it can hang).
      for (final profile in toUpdate) {
        await ref.read(updateProfileNotifierProvider(profile.id).notifier).updateProfile(profile, isBulk: true);
        final after = ref.read(updateProfileNotifierProvider(profile.id));
        // Happify: the user's own «Обновить» runs (or replaced this one): that one tells, not this
        if (after.isLoading) continue;
        if (after.hasError) {
          failedNames.add(profile.name);
          failing.putIfAbsent(profile.id, () => now);
        } else {
          successCount++;
          failing.remove(profile.id);
        }
      }
      await _saveFailing(failing);

      // Only a manual run (forced) reports; the periodic background run stays silent.
      if (force && (successCount > 0 || failedNames.isNotEmpty)) {
        final t = ref.read(translationsProvider).requireValue;
        final notification = ref.read(inAppNotificationControllerProvider);
        if (failedNames.isEmpty) {
          notification.showSuccessToast(t.pages.profiles.msg.update.bulkSuccess(count: successCount));
        } else {
          notification.showErrorToast(
            t.pages.profiles.msg.update.bulkPartial(
              success: successCount,
              failed: failedNames.length,
              names: failedNames.join(", "),
            ),
          );
        }
      }
    } finally {
      await ref.read(sharedPreferencesProvider).requireValue.setString(prefKey, startedAt.toIso8601String());
    }
  }
}
