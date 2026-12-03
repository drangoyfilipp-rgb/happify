import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

// Build-112: one answer to «is this server alive, and its ping» for the rows, the Gemini mode and
// the failover. Before, the row took the Gemini check's ping first (`gem?.ping ?? core`), so a
// Gemini «no answer» (-1) from minutes ago hid a fresh, working ping the core had just measured:
// «пишет что сервер рабочий, пинг пишет, а показывает минус и красный значок». Now every
// measurement carries its time and the newest one wins, whoever made it; the failover writes its
// own probes here too, and takes its candidates from the same data the rows show.

/// One measurement: [ms] > 0 the server answered in that time, -1 it did not; [at] when.
typedef HappMeasure = ({int ms, DateTime at});

/// The failover's own probes (the server in use, the candidates, the background round), per
/// subscription and server: key [happGeminiKey] (the subscription id and a hash of the tag).
final happProbeStore = StateProvider<Map<String, HappMeasure>>((ref) => const {});

/// Keeps [ms] (null or ≤0: no answer) for [tag] of [profileId], measured now.
void happRecordProbe(StateController<Map<String, HappMeasure>> store, String profileId, String tag, int? ms, {DateTime? at}) {
  store.state = {
    ...store.state,
    happGeminiKey(profileId, tag): (ms: ms != null && ms > 0 ? ms : -1, at: at ?? DateTime.now()),
  };
}

/// The core's own URL test of [p], with its time; null when it never tested it.
HappMeasure? happCoreMeasure(OutboundInfo p) {
  final d = p.urlTestDelay;
  if (d <= 0) return null;
  final at = p.hasUrlTestTime() ? p.urlTestTime.toDateTime(toLocal: true) : null;
  // a delay without a time: as old as can be (any dated measurement is newer)
  final when = at ?? DateTime.fromMillisecondsSinceEpoch(0);
  if (d > 0 && d < 65000) return (ms: d, at: when);
  return (ms: -1, at: when);
}

/// The newest of [measures]; null when there is none. On the same instant a success wins.
HappMeasure? happNewestMeasure(Iterable<HappMeasure?> measures) {
  HappMeasure? best;
  for (final m in measures) {
    if (m == null) continue;
    if (best == null || m.at.isAfter(best.at) || (m.at == best.at && m.ms > 0 && best.ms <= 0)) best = m;
  }
  return best;
}

/// What a row shows and what the failover goes by: the newest measurement among the Gemini check
/// [gemini], the core's URL test [core] and the failover's probe [probe]; [cached] (an undated ping
/// from an earlier run) only when none of them exists. Null: never measured.
int? happRowPing({HappGeminiResult? gemini, HappMeasure? core, HappMeasure? probe, int? cached}) {
  final newest = happNewestMeasure([
    if (gemini != null) (ms: gemini.ping > 0 ? gemini.ping : -1, at: gemini.at),
    core,
    probe,
  ]);
  return newest?.ms ?? cached;
}

/// The Gemini mark of a row: Gemini's own verdict, except a «no answer» that a newer successful
/// measurement contradicts (the server answers; what Gemini does through it is not known now) —
/// then no mark rather than a red one that reads as «dead».
HappGeminiVerdict? happRowGemini(HappGeminiResult? gemini, {HappMeasure? core, HappMeasure? probe}) {
  if (gemini == null) return null;
  if (gemini.verdict != HappGeminiVerdict.noAnswer) return gemini.verdict;
  final newer = [core, probe].any((m) => m != null && m.ms > 0 && m.at.isAfter(gemini.at));
  return newer ? null : gemini.verdict;
}

/// Every server's newest measurement in [items] of [profileId] (the same data the rows show), for
/// the failover and the Gemini mode; older than [maxAge] counts as none.
Map<String, HappMeasure?> happMeasuresOf(
  Iterable<OutboundInfo> items, {
  required String profileId,
  required Map<String, HappGeminiResult> gemini,
  required Map<String, HappMeasure> probes,
  required DateTime now,
  Duration maxAge = const Duration(minutes: 10),
}) => {
  for (final p in items)
    if (!p.isGroup)
      p.tag: () {
        final g = happGeminiOf(gemini, profileId, p.tag, now);
        final m = happNewestMeasure([
          if (g != null) (ms: g.ping > 0 ? g.ping : -1, at: g.at),
          happCoreMeasure(p),
          probes[happGeminiKey(profileId, p.tag)],
        ]);
        return m != null && now.difference(m.at) <= maxAge ? m : null;
      }(),
};
