import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/router/go_router/go_router_notifier.dart';
import 'package:hiddify/features/happ/happ_self_update.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

// «Что нового»: CI writes each release's notes in Russian (.github/scripts/happify_release_notes.py,
// from the commits' «Что нового:» blocks). The new-version dialog shows them before the download;
// after the update, the first start of the new build shows them once («Что нового в build-N»).

/// The releases, newest first (the notes of every build between the old one and this).
const happReleasesListApiUrl = 'https://api.github.com/repos/drangoyfilipp-rgb/happify/releases?per_page=30';

/// The build whose notes were last shown (or that was installed fresh).
const happLastSeenBuildKey = 'happify_last_seen_build';

String happWhatsNewCacheKey(int build) => 'happify_whats_new_$build';

/// A release body as plain text for the app: no HTML comments, no «## Что нового» heading (the
/// sheet has its own title), no download section, bullets as «•», at most [max] characters.
String happCleanNotes(String body, {int max = 4000}) {
  var text = body.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '').replaceAll('\r\n', '\n');
  final lines = <String>[];
  for (final raw in text.split('\n')) {
    final line = raw.trimRight();
    final t = line.trim();
    if (RegExp(r'^#+\s*(что нового|what.?s new)\s*$', caseSensitive: false).hasMatch(t)) continue;
    // a download section a release may carry is not news
    if (RegExp(r'^#+\s*(downloads?|скачать)', caseSensitive: false).hasMatch(t)) break;
    if (t.startsWith('- ') || t.startsWith('* ')) {
      lines.add('• ${t.substring(2).trim()}');
    } else if (t.startsWith('#')) {
      lines.add(t.replaceFirst(RegExp(r'^#+\s*'), ''));
    } else {
      lines.add(line);
    }
  }
  text = lines.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').replaceAll('**', '').trim();
  if (text.length > max) text = '${text.substring(0, max).trimRight()}…';
  return text;
}

/// The builds whose notes to show on this start: (from, to] — none on a fresh install, on the same
/// build, or when the build is unknown. [lastSeen] null with [usedBefore]: the app was in use before
/// this feature came, so this build's own notes.
({int from, int to})? happWhatsNewRange({required int? lastSeen, required int? current, required bool usedBefore}) {
  if (current == null) return null;
  if (lastSeen == null) return usedBefore ? (from: current - 1, to: current) : null;
  if (lastSeen >= current) return null;
  return (from: lastSeen, to: current);
}

/// The notes of the releases in [range] from the releases list JSON, newest first; with more than
/// one build each under its own «build-N». Empty when none has notes.
String happComposeWhatsNew(List<dynamic> releases, ({int from, int to}) range) {
  final found = <(int, String)>[];
  for (final r in releases) {
    if (r is! Map || r['draft'] == true || r['prerelease'] == true) continue;
    final n = happBuildFromTag(r['tag_name'] as String?);
    if (n == null || n <= range.from || n > range.to) continue;
    final notes = happCleanNotes(r['body'] as String? ?? '');
    if (notes.isNotEmpty) found.add((n, notes));
  }
  found.sort((a, b) => b.$1.compareTo(a.$1));
  if (found.length == 1) return found.first.$2;
  return [for (final (n, notes) in found) 'build-$n\n$notes'].join('\n\n');
}

Future<List<dynamic>?> _fetchReleases() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final request = await client.getUrl(Uri.parse(happReleasesListApiUrl)).timeout(const Duration(seconds: 8));
    request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
    final response = await request.close().timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      await response.drain<void>();
      return null;
    }
    final body = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
    final json = jsonDecode(body);
    return json is List ? json : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

var _checked = false;

/// On the first start of a newer build: «Что нового в build-N», once. Offline or on any error it
/// says nothing and tries again on the next start.
Future<void> happShowWhatsNewIfUpdated() async {
  if (_checked) return;
  _checked = true;
  try {
    final context = rootNavKey.currentContext;
    if (context == null || !context.mounted) return;
    final ref = ProviderScope.containerOf(context, listen: false);
    final prefs = await ref.read(sharedPreferencesProvider.future);
    final info = await ref.read(appInfoProvider.future);
    final current = happRunningBuild(info.buildNumber);
    final range = happWhatsNewRange(
      lastSeen: prefs.getInt(happLastSeenBuildKey),
      current: current,
      usedBefore: ref.read(Preferences.introCompleted),
    );
    if (range == null) {
      if (current != null && prefs.getInt(happLastSeenBuildKey) != current) {
        await prefs.setInt(happLastSeenBuildKey, current);
      }
      return;
    }
    var text = prefs.getString(happWhatsNewCacheKey(range.to));
    if (text == null) {
      final releases = await _fetchReleases();
      if (releases == null) return; // offline: next start
      text = happComposeWhatsNew(releases, range);
      await prefs.setString(happWhatsNewCacheKey(range.to), text);
    }
    if (text.isEmpty) {
      await _seen(prefs, range.to);
      return;
    }
    final now = rootNavKey.currentContext;
    if (now == null || !now.mounted) return;
    await happShowWhatsNewSheet(now, build: range.to, notes: text);
    await _seen(prefs, range.to);
  } catch (_) {
    // never in the way of the app
  }
}

Future<void> _seen(SharedPreferences prefs, int build) async {
  await prefs.setInt(happLastSeenBuildKey, build);
  await prefs.remove(happWhatsNewCacheKey(build));
}

Future<void> happShowWhatsNewSheet(BuildContext context, {required int build, required String notes}) =>
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .7),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                hr(sheet, 'Что нового в build-$build', 'What\'s new in build-$build'),
                style: Theme.of(sheet).textTheme.titleLarge,
              ),
              const SizedBox(height: 12),
              Flexible(
                child: SingleChildScrollView(child: SelectableText(notes, style: const TextStyle(fontSize: 14, height: 1.35))),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(onPressed: () => Navigator.of(sheet).pop(), child: Text(hr(sheet, 'Понятно', 'Got it'))),
              ),
            ],
          ),
        ),
      ),
    );
