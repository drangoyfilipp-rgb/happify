// «Автопереключение при сбое»: the decisions, without timers, I/O or Flutter, so every rule is
// covered by unit tests (test/features/happ/happ_failover_machine_test.dart). The runtime
// (happ_failover_runtime.dart) feeds it probe results and does what each step says.
//
// The scheme, as agreed with the user:
// - a probe = an HTTP 204 request through the server in use (the core's URL test);
// - every 30 s while the screen is on, every [HappFailoverTiming.periodicScreenOff] with the screen
//   off (build-111: before, the screen off meant no timer at all and only the core's log could start
//   a check — and the app stops reading that log once it leaves the screen, so a server that died
//   in the background was never checked); the apps' own failing connections (a passive signal
//   from the core's log) and events (a connection, a switch, the network, the app back) check at once;
// - a failed probe is checked again after 10 s; three in a row (~30 s) and the internet is
//   checked without the tunnel: it works → the best live server of the same subscription (another
//   protocol, Reality first, when every server of this one fails); it does not → «нет интернета»,
//   nothing is switched;
// - the server the user picked is remembered; once it answers two probes in a row (and enough time
//   has passed since it failed) it is picked again; a server that fails again soon after such a
//   return waits twice as long before the next one (no flapping);
// - a replacement is only a server that answered just now: every candidate is probed, the best
//   ones re-tested twice right before the switch, a server that failed in the last few minutes is
//   skipped; after the switch it is verified, and if it fails twice it is marked bad and the next
//   one is tried (at most [HappFailoverTiming.maxHops] in a row), never back and forth forever;
// - lowest and balance are never switched away from: the core picks inside them; it is only asked
//   to test again.

/// What the indicator shows: green, yellow, red, red, red; nothing while idle.
enum HappLiveness {
  /// Not connected, or nothing measured yet.
  idle,

  /// The last probe got through.
  ok,

  /// One or two probes in a row failed: being checked again.
  warn,

  /// Three in a row failed and nothing could be done (no other server answers, or switching is off).
  bad,

  /// Looking for another server, or just switched to it and checking it.
  switching,

  /// The internet does not work without the tunnel either: not the server's fault.
  noInternet;

  /// The traffic light: 0 none, 1 green, 2 yellow, 3 red.
  int get light => switch (this) {
    idle => 0,
    ok => 1,
    warn => 2,
    bad || switching || noInternet => 3,
  };
}

class HappFailoverTiming {
  const HappFailoverTiming({
    // Build-110: a dead server is found and replaced within ~10–15 s of the first failed probe:
    // rechecked every 2.5 s (3 s timeout), two misses in a row + the direct internet working ⇒ the
    // switch, to a candidate verified in the background beforehand (HappWarmList)
    this.periodic = const Duration(seconds: 30),
    this.periodicScreenOff = const Duration(seconds: 60),
    this.recheck = const Duration(milliseconds: 2500),
    this.afterConnect = const Duration(seconds: 5),
    this.verifySwitch = const Duration(seconds: 3),
    this.failuresToAct = 2,
    this.okToReturn = 2,
    this.returnHoldBase = const Duration(minutes: 2),
    this.returnHoldMax = const Duration(minutes: 30),
    this.flapWindow = const Duration(minutes: 10),
    this.stableAfterReturn = const Duration(minutes: 30),
    this.noInternetRecheck = const Duration(seconds: 30),
    this.allDeadRecheck = const Duration(seconds: 30),
    this.badServerFor = const Duration(minutes: 5),
    this.passiveMinGap = const Duration(seconds: 8),
    this.groupRefreshGap = const Duration(seconds: 60),
    this.screenOnStale = const Duration(seconds: 15),
    this.networkSettle = const Duration(seconds: 2),
    this.verifyRecheck = const Duration(seconds: 3),
    this.verifyFailures = 2,
    this.maxHops = 3,
    this.userHold = const Duration(seconds: 60),
    this.userHoldRecheck = const Duration(seconds: 10),
  });

  /// Build-114: a server the user just picked by hand is never switched away from by itself this
  /// long (a slow first handshake, a moment of loss); probed every [userHoldRecheck] meanwhile, and
  /// replaced after it only when it still does not answer.
  final Duration userHold;
  final Duration userHoldRecheck;

  final Duration periodic;

  /// The pace with the screen off (build-111): never «no timer», which left a dead server unchecked.
  final Duration periodicScreenOff;
  final Duration recheck;
  final Duration afterConnect;
  final Duration verifySwitch;
  final int failuresToAct;
  final int okToReturn;
  final Duration returnHoldBase;
  final Duration returnHoldMax;
  final Duration flapWindow;
  final Duration stableAfterReturn;
  final Duration noInternetRecheck;
  final Duration allDeadRecheck;
  final Duration badServerFor;
  final Duration passiveMinGap;
  final Duration groupRefreshGap;
  final Duration screenOnStale;

  /// A network change (Wi-Fi ⇄ mobile): probed this soon after, once the new route is up.
  final Duration networkSettle;

  /// After a switch made by the failover: how soon a failed verification is repeated, and how many
  /// failures in a row make the new server count as dead (then the next one is tried).
  final Duration verifyRecheck;
  final int verifyFailures;

  /// Replacements tried one after another for one outage before giving up for a while.
  final int maxHops;
}

/// What the runtime does after an event. [probeIn] replaces whatever probe was scheduled: null
/// cancels it (nothing runs until the next event).
class HappFailoverStep {
  const HappFailoverStep({
    required this.level,
    this.probeIn,
    this.checkDirect = false,
    this.pickReplacement = false,
    this.switchTo,
    this.returning = false,
    this.probePreferred = false,
    this.refreshGroup = false,
  });

  final HappLiveness level;
  final Duration? probeIn;

  /// Check the internet without the tunnel, then call [HappFailoverMachine.onDirect].
  final bool checkDirect;

  /// Test the subscription's servers, choose with [happChooseReplacement], then call
  /// [HappFailoverMachine.onReplacement].
  final bool pickReplacement;

  /// Select this server in the core (never written as the user's choice).
  final String? switchTo;

  /// [switchTo] is the user's own server coming back.
  final bool returning;

  /// Probe the user's server too, then call [HappFailoverMachine.onPreferredProbe].
  final bool probePreferred;

  /// Ask the core to test lowest/balance again, so it moves off what failed.
  final bool refreshGroup;

  @override
  String toString() =>
      'Step($level, in: $probeIn${checkDirect ? ', direct' : ''}${pickReplacement ? ', pick' : ''}'
      '${switchTo != null ? ', to: $switchTo${returning ? ' (back)' : ''}' : ''}'
      '${probePreferred ? ', probe preferred' : ''}${refreshGroup ? ', refresh group' : ''})';
}

class HappFailoverMachine {
  HappFailoverMachine({this.timing = const HappFailoverTiming(), this.autoSwitch = true})
    : returnHold = timing.returnHoldBase;

  final HappFailoverTiming timing;

  /// «Автопереключение при сбое»: off, the indicator still works, nothing is switched.
  bool autoSwitch;
  bool screenOn = true;

  /// The server (or group) the user picked; null until known.
  String? preferred;
  bool preferredIsGroup = false;

  /// The server (or group) selected in the core now.
  String? current;
  bool currentIsGroup = false;

  int fails = 0;
  int preferredOk = 0;

  /// When the connection moved off [preferred] by itself; null while on it.
  DateTime? autoSince;

  /// How long [preferred] has to wait before it may come back.
  Duration returnHold;
  DateTime? returnedAt;
  DateTime? lastProbeAt;
  DateTime? lastGroupRefresh;

  /// Servers that failed recently, not chosen as a replacement until then.
  final Map<String, DateTime> badUntil = {};

  HappLiveness level = HappLiveness.idle;

  /// The server in use is a replacement this machine just switched to, not answered a probe yet.
  bool verifying = false;

  /// Replacements tried in a row for the current outage.
  int hops = 0;

  /// Build-114: until when the user's hand pick is held (see [HappFailoverTiming.userHold]).
  DateTime? userHoldUntil;

  /// The pick held now was put back once already after something else selected another server.
  bool _userPickReasserted = false;

  /// Whether the user's hand pick is still held at [now].
  bool userHeld(DateTime now) => onPreferred && _pickFresh(now);

  bool _pickFresh(DateTime now) {
    final until = userHoldUntil;
    return until != null && now.isBefore(until);
  }

  /// Build-114: something else moved the core off the server the user picked moments ago (seen a
  /// moment later, still so): the pick is put back — once per pick, never a tug of war.
  HappFailoverStep? reassertPick({required DateTime now}) {
    final pref = preferred;
    if (!autoSwitch || pref == null || onPreferred || !_pickFresh(now) || _userPickReasserted) return null;
    _userPickReasserted = true;
    return backToUser(pref, isGroup: preferredIsGroup);
  }

  /// Build-114: the user's own [tag] selected again (a group they did not pick was in use).
  HappFailoverStep backToUser(String tag, {bool isGroup = false}) {
    current = tag;
    currentIsGroup = isGroup;
    preferred = tag;
    preferredIsGroup = isGroup;
    autoSince = null;
    fails = 0;
    preferredOk = 0;
    verifying = false;
    return HappFailoverStep(level: level, switchTo: tag, returning: true, probeIn: timing.verifySwitch);
  }

  bool get onPreferred => current != null && current == preferred;

  /// The next look when nothing is wrong: the screen's pace, never none.
  Duration get idleNext => screenOn ? timing.periodic : timing.periodicScreenOff;

  /// The wait [d] after a failure state; with the screen off at least the slower pace.
  Duration _paced(Duration d) => screenOn ? d : (d > timing.periodicScreenOff ? d : timing.periodicScreenOff);

  /// Connected: [current] is what the core has selected, [preferred] what the user picked last.
  /// [restoreFromGroup]: a group in use that the user did not pick goes back to their server at once.
  HappFailoverStep start({
    required String current,
    required bool currentIsGroup,
    String? preferred,
    bool? preferredIsGroup,
    bool restoreFromGroup = false,
  }) {
    this.current = current;
    this.currentIsGroup = currentIsGroup;
    this.preferred = preferred ?? current;
    this.preferredIsGroup = preferredIsGroup ?? (this.preferred == current ? currentIsGroup : false);
    fails = 0;
    preferredOk = 0;
    autoSince = this.preferred == current ? null : DateTime.fromMillisecondsSinceEpoch(0);
    returnHold = timing.returnHoldBase;
    returnedAt = null;
    verifying = false;
    hops = 0;
    level = HappLiveness.idle;
    userHoldUntil = null;
    _userPickReasserted = false;
    final pref = this.preferred;
    if (restoreFromGroup && currentIsGroup && pref != null && pref != current && !this.preferredIsGroup) {
      // build-114: the core came up on lowest/balance (its default after a restart or a profile
      // switch) while the user's own pick is a server: the user's server, never a group they did
      // not choose
      this.current = pref;
      this.currentIsGroup = false;
      autoSince = null;
      return HappFailoverStep(level: level, switchTo: pref, returning: true, probeIn: timing.afterConnect);
    }
    return HappFailoverStep(level: level, probeIn: timing.afterConnect);
  }

  /// The user picked [tag] (a tap, here or on the servers page): it is the one to keep and return to.
  HappFailoverStep userSelected(String tag, {required bool isGroup, DateTime? now}) {
    userHoldUntil = (now ?? DateTime.now()).add(timing.userHold);
    _userPickReasserted = false;
    preferred = tag;
    preferredIsGroup = isGroup;
    current = tag;
    currentIsGroup = isGroup;
    fails = 0;
    preferredOk = 0;
    autoSince = null;
    returnHold = timing.returnHoldBase;
    returnedAt = null;
    badUntil.remove(tag);
    verifying = false;
    hops = 0;
    if (level != HappLiveness.noInternet) level = HappLiveness.idle;
    return HappFailoverStep(level: level, probeIn: timing.verifySwitch);
  }

  /// The core reports [tag] selected, and it was neither the user (a [userSelected]) nor this
  /// machine's own switch: a restore on connecting, another app part. The server in use, never the
  /// user's choice: off the user's server, it is returned to once it answers again.
  HappFailoverStep? coreSelected(String tag, {required bool isGroup, required DateTime now}) {
    if (tag == current) return null;
    current = tag;
    currentIsGroup = isGroup;
    fails = 0;
    preferredOk = 0;
    if (onPreferred) {
      autoSince = null;
    } else {
      autoSince ??= now;
    }
    return HappFailoverStep(level: level, probeIn: timing.verifySwitch);
  }

  /// The core refused the switch to [current] asked for by the last step: [previous] stays in use.
  HappFailoverStep switchFailed({required String previous, required bool previousIsGroup, required DateTime now}) {
    final returning = onPreferred;
    current = previous;
    currentIsGroup = previousIsGroup;
    preferredOk = 0;
    fails = 0;
    verifying = false;
    if (onPreferred) {
      autoSince = null;
    } else {
      // a return that did not happen: the user's server is still away (since now, for the hold)
      if (returning || autoSince == null) autoSince = now;
      if (returning) returnedAt = null;
    }
    level = HappLiveness.warn;
    return HappFailoverStep(level: level, probeIn: timing.recheck);
  }

  /// A probe through the server in use answered ([ok]) or not.
  HappFailoverStep onProbe({required bool ok, required DateTime now}) {
    lastProbeAt = now;
    _forgetExpired(now);
    if (ok) {
      fails = 0;
      verifying = false;
      hops = 0;
      level = HappLiveness.ok;
      if (onPreferred && returnedAt != null && now.difference(returnedAt!) >= timing.stableAfterReturn) {
        // back on it and it held: the next return needs only the usual wait
        returnHold = timing.returnHoldBase;
        returnedAt = null;
      }
      return HappFailoverStep(
        level: level,
        probeIn: idleNext,
        probePreferred: canReturn(now),
      );
    }
    fails++;
    preferredOk = 0;
    if (verifying) {
      // the server just switched to: rechecked quickly; dead after [verifyFailures] misses
      if (fails < timing.verifyFailures) {
        level = HappLiveness.switching;
        return HappFailoverStep(level: level, probeIn: timing.verifyRecheck);
      }
      return _replacementDead(now);
    }
    if (userHeld(now)) {
      // build-114: the user's pick of moments ago is not left by itself before the hold is over
      level = HappLiveness.warn;
      final left = userHoldUntil!.difference(now);
      return HappFailoverStep(level: level, probeIn: left < timing.userHoldRecheck ? left : timing.userHoldRecheck);
    }
    if (fails < timing.failuresToAct) {
      level = HappLiveness.warn;
      return HappFailoverStep(level: level, probeIn: timing.recheck);
    }
    // three in a row: is it the server, or the internet?
    level = HappLiveness.bad;
    return HappFailoverStep(level: level, checkDirect: true);
  }

  /// The internet without the tunnel works ([ok]) or not, after three failed probes.
  HappFailoverStep onDirect({required bool ok, required DateTime now}) {
    if (!ok) {
      // nothing a server could fix: wait for the network
      level = HappLiveness.noInternet;
      fails = 0;
      return HappFailoverStep(level: level, probeIn: _paced(timing.noInternetRecheck));
    }
    if (!autoSwitch) {
      level = HappLiveness.bad;
      fails = 0;
      return HappFailoverStep(level: level, probeIn: _paced(timing.allDeadRecheck));
    }
    // build-114: only a group the user chose themselves is left to pick inside itself; one the core
    // fell back to (a reload, a default) is replaced by a real server like any dead one
    if (currentIsGroup && (onPreferred || preferred == null || preferredIsGroup)) {
      // lowest and balance pick inside themselves: the core is asked to test again, never overridden
      fails = 0;
      level = HappLiveness.warn;
      final refresh = lastGroupRefresh == null || now.difference(lastGroupRefresh!) >= timing.groupRefreshGap;
      if (refresh) lastGroupRefresh = now;
      return HappFailoverStep(level: level, probeIn: _paced(timing.recheck), refreshGroup: refresh);
    }
    final failed = current;
    if (failed != null) badUntil[failed] = now.add(timing.badServerFor);
    level = HappLiveness.switching;
    return HappFailoverStep(level: level, pickReplacement: true);
  }

  /// The replacement chosen after [onDirect] asked for one; null when no server answered.
  HappFailoverStep onReplacement(String? chosen, {required DateTime now}) {
    fails = 0;
    preferredOk = 0;
    if (chosen == null || chosen == current) {
      level = HappLiveness.bad;
      verifying = false;
      hops = 0;
      return HappFailoverStep(level: level, probeIn: _paced(timing.allDeadRecheck));
    }
    if (onPreferred) {
      autoSince = now;
      final back = returnedAt;
      if (back != null && now.difference(back) < timing.flapWindow) {
        // it came back and failed again soon: it waits longer next time
        final doubled = returnHold * 2;
        returnHold = doubled > timing.returnHoldMax ? timing.returnHoldMax : doubled;
      }
      returnedAt = null;
    }
    current = chosen;
    currentIsGroup = false;
    // the user's own server came up as the best one: back on it
    if (onPreferred) autoSince = null;
    verifying = true;
    hops++;
    level = HappLiveness.switching;
    return HappFailoverStep(level: level, switchTo: chosen, probeIn: timing.verifySwitch);
  }

  /// The server switched to does not work either: it waits as a bad one, and the next is tried
  /// (the internet was checked moments ago), unless [HappFailoverTiming.maxHops] were tried already.
  HappFailoverStep _replacementDead(DateTime now) {
    final dead = current;
    if (dead != null) badUntil[dead] = now.add(timing.badServerFor);
    fails = 0;
    verifying = false;
    if (hops >= timing.maxHops || !autoSwitch) {
      hops = 0;
      level = HappLiveness.bad;
      return HappFailoverStep(level: level, probeIn: _paced(timing.allDeadRecheck));
    }
    level = HappLiveness.switching;
    return HappFailoverStep(level: level, pickReplacement: true);
  }

  /// Marks [tags] as failed just now (a candidate that did not answer): skipped for a while.
  void markBad(Iterable<String> tags, DateTime now) {
    for (final t in tags) {
      badUntil[t] = now.add(timing.badServerFor);
    }
  }

  /// Whether the user's server may be tried again now.
  bool canReturn(DateTime now) {
    final since = autoSince;
    if (!autoSwitch || preferred == null || onPreferred || since == null) return false;
    return now.difference(since) >= returnHold;
  }

  /// A probe through the user's server, asked for by [HappFailoverStep.probePreferred]. Null: no
  /// change to what is scheduled.
  HappFailoverStep? onPreferredProbe({required bool ok, required DateTime now}) {
    if (!canReturn(now)) return null;
    if (!ok) {
      preferredOk = 0;
      return null;
    }
    preferredOk++;
    if (preferredOk < timing.okToReturn) return null;
    final back = preferred!;
    current = back;
    currentIsGroup = preferredIsGroup;
    preferredOk = 0;
    fails = 0;
    autoSince = null;
    returnedAt = now;
    badUntil.remove(back);
    // the user's own server back: checked as usual (three misses), not as a fresh replacement
    verifying = false;
    hops = 0;
    level = HappLiveness.switching;
    return HappFailoverStep(level: level, switchTo: back, returning: true, probeIn: timing.verifySwitch);
  }

  /// The apps' own connections are failing: probe at once, unless a check is already running or
  /// one ran a moment ago. Null: ignored.
  HappFailoverStep? onPassiveSignal({required DateTime now}) {
    if (fails > 0 || level == HappLiveness.switching) return null;
    final last = lastProbeAt;
    if (last != null && now.difference(last) < timing.passiveMinGap) return null;
    return HappFailoverStep(level: level, probeIn: Duration.zero);
  }

  /// The screen went on or off. Off: the slower pace (a check under way still finishes). On: a
  /// probe soon, if the last one is old. Null: no change to what is scheduled.
  HappFailoverStep? onScreen({required bool on, required DateTime now}) {
    screenOn = on;
    if (fails > 0 || level == HappLiveness.switching) return null;
    final last = lastProbeAt;
    if (!on) {
      final left = last == null ? timing.periodicScreenOff : timing.periodicScreenOff - now.difference(last);
      return HappFailoverStep(level: level, probeIn: left.isNegative ? Duration.zero : left);
    }
    if (last == null || now.difference(last) >= timing.screenOnStale) {
      return HappFailoverStep(level: level, probeIn: const Duration(seconds: 1));
    }
    final left = timing.periodic - now.difference(last);
    return HappFailoverStep(level: level, probeIn: left.isNegative ? Duration.zero : left);
  }

  /// The network changed (Wi-Fi ⇄ mobile data) or the app came back: the server in use is probed
  /// soon. Null while a switch is under way or a check already runs.
  HappFailoverStep? onTrouble({required DateTime now, Duration? after}) {
    if (level == HappLiveness.switching || fails > 0) return null;
    return HappFailoverStep(level: level, probeIn: after ?? timing.networkSettle);
  }

  /// A check that never ended (build-111: the runtime's guard gave up waiting for it), or the app
  /// back with no check pending: the state of the outage is dropped and the server in use is probed
  /// [after]. The servers marked bad stay marked.
  HappFailoverStep recover({Duration after = Duration.zero}) {
    fails = 0;
    preferredOk = 0;
    verifying = false;
    hops = 0;
    if (level == HappLiveness.switching) level = HappLiveness.warn;
    return HappFailoverStep(level: level, probeIn: after);
  }

  /// Whether [tag] failed recently.
  bool isBad(String tag, DateTime now) {
    final until = badUntil[tag];
    return until != null && now.isBefore(until);
  }

  void _forgetExpired(DateTime now) => badUntil.removeWhere((_, until) => !now.isBefore(until));
}

/// A server as the replacement choice sees it: [family] from [happProtocolFamily], [country] a
/// code such as "CZ" (null when unknown).
typedef HappFailoverServer = ({String tag, String family, String? country});

/// The server to move to when [current] stopped working.
///
/// [delays]: a fresh probe of each server, ms (null or ≤ 0: no answer). Among the servers that
/// answer, the fastest; one in the same country as [current] when it is nearly as fast. When no other
/// server of [current]'s protocol answers (the protocol is likely blocked), only other protocols are
/// left, and Reality goes first. [protocolFallback] says that happened. Null: none answers.
({String tag, bool protocolFallback})? happChooseReplacement({
  required String current,
  required List<HappFailoverServer> servers,
  required Map<String, int?> delays,
  Set<String> exclude = const {},
}) {
  final cur = servers.where((s) => s.tag == current).firstOrNull;
  int? delayOf(HappFailoverServer s) {
    final d = delays[s.tag];
    return d != null && d > 0 ? d : null;
  }

  final live = [
    for (final s in servers)
      if (s.tag != current && !exclude.contains(s.tag) && delayOf(s) != null) s,
  ];
  if (live.isEmpty) return null;
  final family = cur?.family;
  final sameFamilyLive = family == null ? live : live.where((s) => s.family == family).toList();
  var pool = live;
  var fallback = false;
  if (family != null && sameFamilyLive.isEmpty) {
    // every other server of this protocol is down too: a blocked protocol; another one, Reality first
    fallback = true;
    final reality = live.where((s) => s.family == 'reality').toList();
    if (family != 'reality' && reality.isNotEmpty) pool = reality;
  }
  HappFailoverServer fastest(Iterable<HappFailoverServer> list) =>
      list.reduce((a, b) => delayOf(b)! < delayOf(a)! ? b : a);
  final best = fastest(pool);
  final country = cur?.country;
  if (country != null) {
    final same = pool.where((s) => s.country == country).toList();
    if (same.isNotEmpty) {
      final near = fastest(same);
      // the same country is kept when it is nearly as fast: the user picked a place, not a number
      if (delayOf(near)! <= delayOf(best)! * 1.5 + 30) return (tag: near.tag, protocolFallback: fallback);
    }
  }
  return (tag: best.tag, protocolFallback: fallback);
}

/// Every server [happChooseReplacement] would take, best first: the first is its choice, the next
/// the one it would take without it, and so on. Only servers that answered in [delays].
List<({String tag, bool protocolFallback})> happRankReplacements({
  required String current,
  required List<HappFailoverServer> servers,
  required Map<String, int?> delays,
  Set<String> exclude = const {},
  int limit = 6,
}) {
  final out = <({String tag, bool protocolFallback})>[];
  final skip = {...exclude};
  while (out.length < limit) {
    final next = happChooseReplacement(current: current, servers: servers, delays: delays, exclude: skip);
    if (next == null) break;
    out.add(next);
    skip.add(next.tag);
  }
  return out;
}

/// Whether a candidate is alive right before the switch: every one of its re-tests answered.
bool happCandidateConfirmed(List<int?> retests) => retests.isNotEmpty && retests.every((d) => d != null && d > 0);

/// The protocol family of a server, for the fallback: what a censor blocks together.
/// [type] the outbound type, [subtitle] as [happSubtitle] writes it («VLESS · TCP · Reality»).
String happProtocolFamily(String type, String subtitle) {
  final t = type.toLowerCase();
  final s = subtitle.toUpperCase();
  if (s.contains('REALITY')) return 'reality';
  return switch (t) {
    'hysteria' || 'hysteria2' => 'hysteria',
    'tuic' => 'tuic',
    'wireguard' || 'awg' => 'wireguard',
    'shadowsocks' || 'ss' => 'shadowsocks',
    // build-114: «VLESS · WS · TLS» (and the older «VLESS / WS / TLS | JSON»)
    _ => RegExp(r'(^|[^A-Z])TLS([^A-Z]|$)').hasMatch(s) ? '$t-tls' : t,
  };
}

/// Spots a burst of failing connections: [threshold] failures through a proxy within [window],
/// to at least [minHosts] different hosts (one broken site is not the tunnel). Fires once, then
/// counts again from zero.
class HappFailureBurst {
  HappFailureBurst({this.window = const Duration(seconds: 10), this.threshold = 4, this.minHosts = 2});

  final Duration window;
  final int threshold;
  final int minHosts;
  final List<({DateTime at, String host})> _recent = [];

  /// Adds a failure; true when it completes a burst.
  bool add(DateTime at, String host) {
    _recent
      ..add((at: at, host: host))
      ..removeWhere((e) => at.difference(e.at) > window);
    final hosts = _recent.map((e) => e.host).toSet();
    if (_recent.length >= threshold && hosts.length >= minHosts) {
      _recent.clear();
      return true;
    }
    return false;
  }

  void clear() => _recent.clear();
}


/// The servers verified alive in the background while connected, best first: a dead server is
/// replaced from here at once (one quick re-test), not after probing the whole subscription.
class HappWarmList {
  HappWarmList({this.maxAge = const Duration(minutes: 6)});

  /// How long a verified answer counts.
  final Duration maxAge;

  final _delays = <String, ({int delay, DateTime at})>{};
  DateTime? refreshedAt;

  /// The answers of a background round: [delays] null for no answer (the server leaves the list).
  void update(Map<String, int?> delays, DateTime now) {
    for (final e in delays.entries) {
      final d = e.value;
      if (d == null || d <= 0) {
        _delays.remove(e.key);
      } else {
        _delays[e.key] = (delay: d, at: now);
      }
    }
    refreshedAt = now;
  }

  /// A server found dead (failed its re-test, or the one that just died).
  void drop(String tag) => _delays.remove(tag);

  /// Whether a background round is due: never ran, or older than [every].
  bool due(DateTime now, {Duration every = const Duration(minutes: 3)}) {
    final at = refreshedAt;
    return at == null || now.difference(at) >= every;
  }

  /// The delays still fresh, for the ranking (as the probes of a fresh round would give them).
  Map<String, int?> fresh(DateTime now, {Set<String> exclude = const {}}) => {
    for (final e in _delays.entries)
      if (!exclude.contains(e.key) && now.difference(e.value.at) <= maxAge) e.key: e.value.delay,
  };

  /// The fresh ones, fastest first.
  List<String> ranked(DateTime now, {Set<String> exclude = const {}}) {
    final f = fresh(now, exclude: exclude).entries.toList()..sort((a, b) => a.value!.compareTo(b.value!));
    return [for (final e in f) e.key];
  }
}
