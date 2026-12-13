import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// «Экономия трафика»: on mobile data (by itself) or when the user turns it on, Happify spends as
// little as it can on its own background work: no ping on open (pings on demand only), the
// subscription updated less often, no IP lookup. Nothing here touches the running VPN: the core's
// settings stay as they are, so the switch never reconnects.

const _platform = MethodChannel('com.hiddify.app/platform');

/// One sampler shared by traffic saving, failover and the Gemini watchdog.
/// Only foreground convenience work depends on this; the tunnel keeps its own probes.
final happOnMobileDataProvider = StreamProvider<bool>((ref) {
  if (kIsWeb || !PlatformUtils.isAndroid) return Stream.value(false);
  final changes = StreamController<bool>();
  Timer? timer;
  bool reading = false;
  bool? last;
  Future<void> sample() async {
    if (changes.isClosed || reading || !happInForeground) return;
    reading = true;
    try {
      final value = await _platform.invokeMethod<bool>('on_mobile_data').timeout(const Duration(seconds: 5));
      if (!changes.isClosed && value != null && value != last) {
        last = value;
        changes.add(value);
      }
    } catch (_) {
      // A missed read is not a network change.
    } finally {
      reading = false;
    }
  }
  void resume() {
    timer?.cancel();
    unawaited(sample());
    timer = Timer.periodic(const Duration(seconds: 15), (_) => unawaited(sample()));
  }
  final lifecycle = AppLifecycleListener(onResume: resume, onInactive: () => timer?.cancel());
  if (happInForeground) resume();
  ref.onDispose(() {
    lifecycle.dispose();
    timer?.cancel();
    unawaited(changes.close());
  });
  return changes.stream;
});

bool get happInForeground {
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null || state == AppLifecycleState.resumed;
}

enum HappTrafficSaving { auto, on, off }

HappTrafficSaving happTrafficSavingMode(String raw) =>
    HappTrafficSaving.values.firstWhere((e) => e.name == raw, orElse: () => HappTrafficSaving.auto);

/// Whether traffic saving is in effect right now.
final happTrafficSavingProvider = Provider<bool>((ref) {
  return switch (happTrafficSavingMode(ref.watch(HappifyPrefs.trafficSaving))) {
    HappTrafficSaving.on => true,
    HappTrafficSaving.off => false,
    HappTrafficSaving.auto => ref.watch(happOnMobileDataProvider).valueOrNull ?? false,
  };
});

/// How long a ping test waits for its results: longer while saving, when the internet is often slow.
Duration happPingBudget(bool saving) => saving ? const Duration(seconds: 30) : const Duration(seconds: 15);

/// A subscription's update interval while saving: three times as long, at least 6 hours.
Duration happSavingUpdateInterval(Duration interval) {
  final longer = interval * 3;
  return longer < const Duration(hours: 6) ? const Duration(hours: 6) : longer;
}
