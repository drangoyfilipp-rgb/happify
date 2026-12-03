import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happ_self_update.dart';
import 'package:hiddify/features/happ/happ_whats_new.dart';

void main() {
  group('«Что нового»', () {
    test('a fresh install shows nothing; an update shows the builds in between; the same build nothing', () {
      expect(happWhatsNewRange(lastSeen: null, current: 108, usedBefore: false), isNull);
      expect(happWhatsNewRange(lastSeen: null, current: 108, usedBefore: true), (from: 107, to: 108));
      expect(happWhatsNewRange(lastSeen: 105, current: 108, usedBefore: true), (from: 105, to: 108));
      expect(happWhatsNewRange(lastSeen: 108, current: 108, usedBefore: true), isNull);
      expect(happWhatsNewRange(lastSeen: 109, current: 108, usedBefore: true), isNull);
      expect(happWhatsNewRange(lastSeen: 105, current: null, usedBefore: true), isNull);
    });

    test('notes: the heading, comments and downloads go, bullets stay', () {
      const body = '## Что нового\n\n- Gemini: серверы без ответа больше не серые\n* Быстрее в 3 раза\n<!-- x -->\n## Downloads\n- app.apk';
      expect(happCleanNotes(body), '• Gemini: серверы без ответа больше не серые\n• Быстрее в 3 раза');
      expect(happCleanNotes('a' * 5000).length, 4001);
    });

    test('composed from the releases in range, newest first; drafts and other tags left out', () {
      final releases = [
        {'tag_name': 'build-108', 'body': '## Что нового\n- C'},
        {'tag_name': 'build-107', 'body': '- B'},
        {'tag_name': 'build-106', 'body': ''},
        {'tag_name': 'build-105', 'body': '- A'},
        {'tag_name': 'build-109', 'body': '- draft', 'draft': true},
        {'tag_name': 'v2.0', 'body': '- other'},
      ];
      expect(happComposeWhatsNew(releases, (from: 105, to: 108)), 'build-108\n• C\n\nbuild-107\n• B');
      expect(happComposeWhatsNew(releases, (from: 107, to: 108)), '• C');
      expect(happComposeWhatsNew(releases, (from: 108, to: 109)), '');
    });

    test('the update check keeps a release\'s notes for the dialog', () {
      happParseRelease({'tag_name': 'build-200', 'body': '## Что нового\n- X', 'assets': <Object>[]});
      expect(happCleanNotes(happReleaseNotes['build-200']!), '• X');
    });
  });

  group('release notes in CI', () {
    test('the workflow writes them from the script, with every tag at hand', () {
      final yml = File('.github/workflows/android.yml').readAsStringSync();
      expect(yml, contains('fetch-depth: 0'));
      expect(yml, contains('happify_release_notes.py release_notes.md'));
      expect(yml, contains('body_path: release_notes.md'));
    });

    test('the «Что нового:» blocks since the last build tag; subjects when there are none', () async {
      final script = File('.github/scripts/happify_release_notes.py').absolute.path;
      final dir = await Directory.systemTemp.createTemp('notes');
      Future<String> git(List<String> args) async {
        final r = await Process.run('git', [
          '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', ...args,
        ], workingDirectory: dir.path);
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return '${r.stdout}';
      }

      Future<String> notes() async {
        final r = await Process.run('python3', [script], workingDirectory: dir.path);
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return '${r.stdout}';
      }

      try {
        await git(['init', '-q']);
        await git(['commit', '-q', '--allow-empty', '-m', 'old\n\nЧто нового:\n- Старое']);
        await git(['tag', 'build-105']);
        await git(['commit', '-q', '--allow-empty', '-m', 'English subject']);
        await git(['commit', '-q', '--allow-empty', '-m', 'Gemini fix\n\nЧто нового:\n- Пункт один\n* Пункт два\n\nTechnical details']);
        expect(await notes(), '## Что нового\n\n- Пункт один\n- Пункт два\n');
        await git(['tag', 'build-106']);
        await git(['commit', '-q', '--allow-empty', '-m', 'Только заголовок']);
        expect(await notes(), '## Что нового\n\n- Только заголовок\n');
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}
