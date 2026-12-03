import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// «Журнал проверки» (build-112): the last [HappCheckLog.capacity] lines of what the failover and the
/// Gemini checks measured and decided, so the user can copy it and send it when something goes
/// wrong. Kept in memory and mirrored to the prefs (a couple of seconds later), so it survives the
/// app being restarted by Android. Nothing in it leaves the phone unless the user copies it.
abstract final class HappCheckLog {
  static const capacity = 200;

  /// Not «happify_gemini_…»: those are dropped at start.
  static const prefKey = 'happify_check_log';

  static final List<String> _lines = [];
  static SharedPreferences? _prefs;
  static Timer? _flush;

  /// For tests: a fixed clock.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// Reads back what was kept before the app restarted.
  static void attach(SharedPreferences prefs) {
    _prefs = prefs;
    final kept = prefs.getStringList(prefKey) ?? const <String>[];
    if (_lines.isEmpty) _lines.addAll(kept.length > capacity ? kept.sublist(kept.length - capacity) : kept);
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  /// One line, «HH:MM:SS [area] text».
  static void add(String area, String text) {
    final t = now();
    final line = '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)} [$area] ${text.replaceAll('\n', ' ')}';
    _lines.add(line);
    if (_lines.length > capacity) _lines.removeRange(0, _lines.length - capacity);
    final prefs = _prefs;
    if (prefs == null) return;
    _flush ??= Timer(const Duration(seconds: 2), () {
      _flush = null;
      unawaited(prefs.setStringList(prefKey, List.of(_lines)));
    });
  }

  static List<String> get lines => List.unmodifiable(_lines);

  static String get text => _lines.join('\n');

  @visibleForTesting
  static void clear() {
    _lines.clear();
    _flush?.cancel();
    _flush = null;
  }
}

/// The settings' «Журнал проверки»: the log, newest at the bottom, with «Скопировать».
Future<void> happShowCheckLog(BuildContext context) {
  final isRu = Localizations.localeOf(context).languageCode == 'ru';
  String hr(String ru, String en) => isRu ? ru : en;
  final lines = HappCheckLog.lines;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: SizedBox(
        height: MediaQuery.of(sheet).size.height * .8,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      hr('Журнал проверки (${lines.length})', 'Check log (${lines.length})'),
                      style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                    ),
                  ),
                  TextButton.icon(
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: Text(hr('Скопировать', 'Copy')),
                    onPressed: lines.isEmpty
                        ? null
                        : () async {
                            await Clipboard.setData(ClipboardData(text: HappCheckLog.text));
                            if (!sheet.mounted) return;
                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                              SnackBar(
                                duration: const Duration(seconds: 2),
                                content: Text(hr('Журнал скопирован — пришлите его', 'Log copied — send it')),
                              ),
                            );
                          },
                  ),
                ],
              ),
            ),
            Expanded(
              child: lines.isEmpty
                  ? Center(child: Text(hr('Пока пусто', 'Empty so far')))
                  : ListView.builder(
                      reverse: true,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      itemCount: lines.length,
                      itemBuilder: (_, i) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: SelectableText(
                          lines[lines.length - 1 - i],
                          style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace'),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    ),
  );
}
