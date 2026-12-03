import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/happ/happify_gemini.dart';
import 'package:hiddify/features/happ/happify_gemini_mode.dart';
import 'package:hiddify/features/happ/reliability/happ_clash_api.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_machine.dart';
import 'package:hiddify/features/happ/reliability/happ_failover_runtime.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

HappGeminiResult _r(HappGeminiVerdict v, int ping, DateTime at) => (verdict: v, ping: ping, at: at);

void main() {
  final now = DateTime(2026, 12, 3, 20);
  Map<String, HappGeminiResult> cache(Map<String, HappGeminiResult> byTag) => {
    for (final e in byTag.entries) happGeminiKey('p', e.key): e.value,
  };

  group('build-111: the Gemini mode connects to the best server after its check', () {
    test('the server in use stays when Gemini works there and its ping is close to the best', () {
      final c = cache({
        'Прага': _r(HappGeminiVerdict.ok, 120, now),
        'Хельсинки': _r(HappGeminiVerdict.reachable, 100, now),
        'Стокгольм': _r(HappGeminiVerdict.blocked, 50, now),
      });
      final choice = happGeminiModeChoice(cache: c, profileId: 'p', tags: ['Прага', 'Хельсинки', 'Стокгольм'], current: 'Прага', now: now);
      expect(choice.keep, isTrue);
      expect(choice.order, ['Хельсинки'], reason: 'a blocked server is never a candidate');
    });

    test('a much faster Gemini server wins over the one in use', () {
      final c = cache({
        'Прага': _r(HappGeminiVerdict.ok, 400, now),
        'Хельсинки': _r(HappGeminiVerdict.reachable, 90, now),
        'Стокгольм': _r(HappGeminiVerdict.reachable, 60, now),
      });
      final choice = happGeminiModeChoice(cache: c, profileId: 'p', tags: ['Прага', 'Хельсинки', 'Стокгольм'], current: 'Прага', now: now);
      expect(choice.keep, isFalse);
      expect(choice.order, ['Стокгольм', 'Хельсинки'], reason: 'lowest ping first');
    });

    test('Gemini blocked or silent on the server in use: the best other one, never kept', () {
      for (final v in [HappGeminiVerdict.blocked, HappGeminiVerdict.noAnswer]) {
        final c = cache({'Прага': _r(v, 50, now), 'Хельсинки': _r(HappGeminiVerdict.reachable, 300, now)});
        final choice = happGeminiModeChoice(cache: c, profileId: 'p', tags: ['Прага', 'Хельсинки'], current: 'Прага', now: now);
        expect(choice.keep, isFalse);
        expect(choice.order, ['Хельсинки']);
      }
    });

    test('no Gemini server at all: nothing to try', () {
      final c = cache({'Прага': _r(HappGeminiVerdict.blocked, 50, now), 'Хельсинки': _r(HappGeminiVerdict.noAnswer, -1, now)});
      final choice = happGeminiModeChoice(cache: c, profileId: 'p', tags: ['Прага', 'Хельсинки'], current: 'Прага', now: now);
      expect(choice.keep, isFalse);
      expect(choice.order, isEmpty);
    });

    test('old results do not count', () {
      final old = now.subtract(const Duration(hours: 2));
      final c = cache({'Прага': _r(HappGeminiVerdict.ok, 50, old), 'Хельсинки': _r(HappGeminiVerdict.ok, 40, old)});
      final choice = happGeminiModeChoice(cache: c, profileId: 'p', tags: ['Прага', 'Хельсинки'], current: 'Прага', now: now);
      expect(choice.keep, isFalse);
      expect(choice.order, isEmpty);
    });

    test('«Отменить» / the mode off clears the check and its progress at once', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(happGeminiModeChecking.notifier).state = 'p';
      container.read(happGeminiPending.notifier).state = {
        'p': {'Прага', 'Хельсинки'},
      };
      container.read(happGeminiTotal.notifier).state = {'p': 5};
      expect(happGeminiProgressOf(container.read(happGeminiPending), container.read(happGeminiTotal), 'p'), (done: 3, total: 5));
      happGeminiModeCancel(container);
      expect(container.read(happGeminiModeChecking), isNull);
      expect(container.read(happGeminiPending), isEmpty);
      expect(happGeminiProgressOf(container.read(happGeminiPending), container.read(happGeminiTotal), 'p'), isNull);
    });
  });

  test('build-111: a probe through the core\'s API is dropped at once when called off', () async {
    // an API that takes the request and never answers (a probe hanging on a dead server)
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((_) {});
    final api = HappClashApi(port: server.port, secret: 's');
    final cancel = Completer<void>();
    final watch = Stopwatch()..start();
    final probe = api.delay('Прага', url: 'https://test/204', timeout: const Duration(seconds: 20), cancel: cancel.future);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    cancel.complete();
    await expectLater(probe, throwsA(isA<HappClashUnavailable>()));
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
  });

  test('build-111: the notification and the home line say what is going on', () {
    expect(happLivenessNote(HappLiveness.warn, isRu: true), 'Проверка соединения…');
    expect(happLivenessNote(HappLiveness.switching, isRu: true), 'Сервер не отвечает — переключаю…');
    expect(happLivenessNote(HappLiveness.bad, isRu: true), 'Сервер не отвечает');
    expect(happLivenessNote(HappLiveness.noInternet, isRu: true), 'Нет интернета');
    expect(happLivenessNote(HappLiveness.ok, isRu: true), isNull);
  });
}
