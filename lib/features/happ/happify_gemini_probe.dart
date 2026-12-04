import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Build-113: the exact Gemini check — Google itself asked, through the server, the way the
// RegionRestrictionCheck script does it, and decided by the page's content, never by an HTTP status.
//
// Why build-105…112 could say «Gemini OK» while the browser said «Gemini недоступен в вашей стране»:
// - the page check passed any 200/3xx answer: the big Gemini page was never read for what it says
//   (only its first 32 KB, and words only in small pages), and Gemini serves its page — with the
//   «not available» state inside — to unsupported countries too; the API answers a call without a
//   key with 403 everywhere, so it «passed» as well;
// - the check went through the local proxy port by DOMAIN: the server resolved gemini.google.com
//   itself and could leave over IPv6, while the phone's apps (the TUN, IPv4 only) reach Google over
//   the server's IPv4 — two exits Google may place in different countries;
// - Chrome talks to Google over QUIC (UDP 443), which some servers carry by another exit, or not
//   through the tunnel at all.
// Now: the page is fetched over the server's IPv4 (the host resolved here, CONNECT to the address,
// TLS with the real name), redirects followed, the body read until Google's own answer is found:
// the availability flag 45631641 and the country Google placed the address in. No flag: «unknown»,
// never OK. The Gemini mode also routes Google's domains IPv4-only and without QUIC (see
// happGeminiModeRules).

/// What Google's page says: [available] the flag (null: not found), [country] Google's own country
/// of the address (ISO alpha-2 when known, else alpha-3; null: not found).
typedef HappGeminiPage = ({bool? available, String? country});

final _flagRe = RegExp(r'45631641(?:\\*")?\s*(?::|,\s*null\s*,)\s*(true|false)');
// WIZ_global_data: "vXmutd":"%.@.\"IE\",\"ZZ\",...
final _countryWizRe = RegExp(r'"vXmutd"\s*:\s*"%\.@\.\\*"([A-Z]{2})\\*"');
// the Google bar's config (what RegionRestrictionCheck reads): ...,2,1,200,"IRL",...
final _countryBarRe = RegExp(r',2,1,200,"([A-Z]{3})"');

/// Alpha-3 → alpha-2 for the countries a Gemini check meets most (the rest shown as alpha-3).
const _alpha3 = {
  'RUS': 'RU', 'BLR': 'BY', 'CHN': 'CN', 'HKG': 'HK', 'MAC': 'MO', 'IRN': 'IR', 'PRK': 'KP',
  'SYR': 'SY', 'CUB': 'CU', 'UKR': 'UA', 'KAZ': 'KZ', 'TUR': 'TR', 'DEU': 'DE', 'NLD': 'NL',
  'FIN': 'FI', 'SWE': 'SE', 'POL': 'PL', 'FRA': 'FR', 'GBR': 'GB', 'IRL': 'IE', 'USA': 'US',
  'CAN': 'CA', 'LVA': 'LV', 'LTU': 'LT', 'EST': 'EE', 'GEO': 'GE', 'ARM': 'AM', 'AZE': 'AZ',
  'UZB': 'UZ', 'KGZ': 'KG', 'SRB': 'RS', 'BGR': 'BG', 'ROU': 'RO', 'MDA': 'MD', 'CZE': 'CZ',
  'AUT': 'AT', 'CHE': 'CH', 'ITA': 'IT', 'ESP': 'ES', 'PRT': 'PT', 'JPN': 'JP', 'SGP': 'SG',
  'ARE': 'AE', 'ISR': 'IL', 'IND': 'IN', 'KOR': 'KR', 'HUN': 'HU', 'NOR': 'NO', 'DNK': 'DK',
  'BEL': 'BE', 'LUX': 'LU', 'GRC': 'GR', 'CYP': 'CY', 'AUS': 'AU', 'BRA': 'BR', 'MNG': 'MN',
};

/// Where Gemini is not served (Google's own list leaves these out): Google placing the server here
/// is a block whatever the page's flag says.
const happGeminiUnsupportedCountries = {'RU', 'BY', 'CN', 'HK', 'MO', 'IR', 'KP', 'SY', 'CU'};

String _norm(String code) => code.length == 3 ? (_alpha3[code] ?? code) : code;

/// Reads Google's answer out of the Gemini page (any part of it, the start is enough when both are
/// in it).
HappGeminiPage happGeminiParsePage(String body) {
  final flag = _flagRe.firstMatch(body)?.group(1);
  final wiz = _countryWizRe.firstMatch(body)?.group(1);
  final bar = _countryBarRe.firstMatch(body)?.group(1);
  // two readings: an unsupported one wins (it is what blocks), else the alpha-2 one
  final codes = [if (wiz != null) _norm(wiz), if (bar != null) _norm(bar)];
  final country = codes.firstWhere(happGeminiUnsupportedCountries.contains, orElse: () => codes.firstOrNull ?? '');
  return (available: flag == null ? null : flag == 'true', country: country.isEmpty ? null : country);
}

/// Whether [happGeminiParsePage] has all it needs (the flag and a country): reading can stop.
bool happGeminiPageComplete(String body) {
  final p = happGeminiParsePage(body);
  return p.available != null && p.country != null;
}

/// The exact verdict.
enum HappGeminiExact {
  /// Google's page says Gemini is available for this address.
  ok,

  /// Google said no: the flag off, an unsupported country, a «not in your country» page or redirect.
  blocked,

  /// Google's page answered but says neither (a new page layout, a sign-in page): not OK.
  unknown,

  /// Nothing came back in time.
  noAnswer,
}

/// Words Google uses when Gemini is not served (the whole body is read: a served page has none).
const happGeminiBlockedPhrases = [
  'not supported in your country',
  'not available in your country',
  "isn't available in your country",
  'isn’t available in your country',
  "isn't supported in your country",
  'isn’t supported in your country',
  "isn't currently supported in your country",
  'isn’t currently supported in your country',
  'not available in your region',
  'unavailable in your region',
  'недоступен в вашей стране',
  'недоступно в вашей стране',
  'не поддерживается в вашей стране',
];

/// Redirect targets that mean «not here».
const happGeminiBlockedRedirects = ['/sorry/', 'gemini.google.com/faq', 'support.google.com/gemini', 'answer/13575153', 'unsupported'];

/// The verdict of one fetch of the Gemini page: [status] of the last answer (0: none), [redirects]
/// the targets followed, [body] what was read of the last answer.
({HappGeminiExact verdict, String? country, String why}) happGeminiJudgeExact({
  required int status,
  List<String> redirects = const [],
  String body = '',
}) {
  for (final r in redirects) {
    final l = r.toLowerCase();
    if (happGeminiBlockedRedirects.any(l.contains)) return (verdict: HappGeminiExact.blocked, country: null, why: 'redirect $r');
  }
  if (status <= 0) return (verdict: HappGeminiExact.noAnswer, country: null, why: 'no answer');
  final page = happGeminiParsePage(body);
  final c = page.country;
  if (status == 451) return (verdict: HappGeminiExact.blocked, country: c, why: 'HTTP 451');
  final lower = body.toLowerCase();
  final phrase = happGeminiBlockedPhrases.where(lower.contains).firstOrNull;
  if (phrase != null) return (verdict: HappGeminiExact.blocked, country: c, why: 'page says «$phrase»');
  if (c != null && happGeminiUnsupportedCountries.contains(c)) {
    return (verdict: HappGeminiExact.blocked, country: c, why: 'Google places the server in $c');
  }
  if (page.available == false) return (verdict: HappGeminiExact.blocked, country: c, why: 'flag 45631641 false');
  if (page.available == true) return (verdict: HappGeminiExact.ok, country: c, why: 'flag 45631641 true');
  if (status == 403) return (verdict: HappGeminiExact.blocked, country: c, why: 'HTTP 403');
  if (status == 429 || status >= 500) return (verdict: HappGeminiExact.noAnswer, country: c, why: 'HTTP $status');
  return (verdict: HappGeminiExact.unknown, country: c, why: 'HTTP $status, no flag in ${body.length} chars');
}

/// What a fetch of the page got.
typedef HappGeminiPageFetch = ({int status, List<String> redirects, String body, int ms, String via});

/// A realistic phone browser, as the user's Chrome sends it.
const happGeminiUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';
const happGeminiAcceptLanguage = 'ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7';

/// The exact check's page (signed out: the account's own region is not part of it).
const happGeminiExactUrl = 'https://gemini.google.com/';

/// How much of a page is read at most (the real one is ~1 MB; the flag sits near 70 KB and the
/// country near 140 KB, so reading stops much earlier).
const happGeminiReadMax = 1536 * 1024;

/// IPv4 of [host] (the address the phone's own apps reach Google at), null when it has none.
Future<String?> happLookupIPv4(String host) async {
  if (InternetAddress.tryParse(host) != null) return host;
  try {
    final list = await InternetAddress.lookup(host, type: InternetAddressType.IPv4).timeout(const Duration(seconds: 3));
    return list.where((a) => a.type == InternetAddressType.IPv4).firstOrNull?.address;
  } catch (_) {
    return null;
  }
}

/// Opens a tunnel through the HTTP proxy at 127.0.0.1:[port] to [target]:[targetPort] (CONNECT) and
/// starts TLS on it for [sniHost]. Throws when the proxy refuses.
Future<SecureSocket> happProxyTunnel({
  required int port,
  required String secret,
  required String target,
  required int targetPort,
  required String sniHost,
  required Duration timeout,
  String proxyHost = '127.0.0.1',
}) async {
  final socket = await Socket.connect(proxyHost, port, timeout: timeout);
  // a write to a proxy that reset the connection fails through `done`: never left unhandled
  unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
  try {
    final hostPort = target.contains(':') ? '[$target]:$targetPort' : '$target:$targetPort';
    final auth = secret.isEmpty ? '' : 'Proxy-Authorization: Basic ${base64.encode(utf8.encode('hiddify:$secret'))}\r\n';
    socket.write('CONNECT $hostPort HTTP/1.1\r\nHost: $hostPort\r\n$auth\r\n');
    final head = <int>[];
    final done = Completer<void>();
    late StreamSubscription<List<int>> sub;
    sub = socket.listen(
      (data) {
        head.addAll(data);
        final s = latin1.decode(head, allowInvalid: true);
        if (s.contains('\r\n\r\n') && !done.isCompleted) {
          sub.pause();
          done.complete();
        }
      },
      onError: (Object e) {
        if (!done.isCompleted) done.completeError(e);
      },
      onDone: () {
        if (!done.isCompleted) done.completeError(const SocketException('proxy closed'));
      },
    );
    await done.future.timeout(timeout);
    final line = latin1.decode(head, allowInvalid: true).split('\r\n').first;
    if (!RegExp(r'^HTTP/1\.[01] 2\d\d').hasMatch(line)) throw SocketException('proxy: $line');
    return await SecureSocket.secure(socket, host: sniHost).timeout(timeout);
  } catch (_) {
    socket.destroy();
    rethrow;
  }
}

/// The Gemini page fetched through the local proxy port [port] the way a browser on the phone sees
/// it: over IPv4 (the host resolved here and CONNECT to the address; [ipv4] false: by name),
/// redirects followed (at most 5), the body read until Google's answer is found or
/// [happGeminiReadMax]. [cancel] drops it at once.
Future<HappGeminiPageFetch> happGeminiFetchPage({
  required int port,
  String secret = '',
  String url = happGeminiExactUrl,
  Duration timeout = const Duration(seconds: 10),
  Future<void>? cancel,
  bool ipv4 = true,
  String proxyHost = '127.0.0.1',
}) {
  final work = _fetchPage(port: port, secret: secret, url: url, timeout: timeout, cancel: cancel, ipv4: ipv4, proxyHost: proxyHost);
  if (cancel == null) return work;
  // a tunnel still being opened is not the client's yet: called off, the answer is «none» at once
  return Future.any([
    work,
    cancel.then<HappGeminiPageFetch>((_) => (status: 0, redirects: const <String>[], body: '', ms: -1, via: 'cancelled')),
  ]);
}

Future<HappGeminiPageFetch> _fetchPage({
  required int port,
  required String secret,
  required String url,
  required Duration timeout,
  required Future<void>? cancel,
  required bool ipv4,
  required String proxyHost,
}) async {
  final watch = Stopwatch()..start();
  Duration left() {
    final l = timeout - watch.elapsed;
    return l > const Duration(milliseconds: 50) ? l : const Duration(milliseconds: 50);
  }

  var via = ipv4 ? 'ipv4' : 'name';
  var closed = false;
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..userAgent = happGeminiUserAgent
    ..autoUncompress = true
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, _, _) async {
      final p = uri.hasPort && uri.port != 0 ? uri.port : 443;
      String target = uri.host;
      if (ipv4) {
        final ip = await happLookupIPv4(uri.host);
        if (ip != null) {
          target = ip;
        } else {
          via = 'name (no IPv4)';
        }
      }
      // a tunnel that ends after the client was closed (called off, timed out) is dropped quietly:
      // handing the client a late failure surfaces as an unhandled error inside it
      final socket = Completer<Socket>();
      happProxyTunnel(
        proxyHost: proxyHost,
        port: port,
        secret: secret,
        target: target,
        targetPort: p,
        sniHost: uri.host,
        timeout: left(),
      ).then(
        (s) {
          if (closed) {
            s.destroy();
          } else {
            socket.complete(s);
          }
        },
        onError: (Object e, StackTrace st) {
          if (!closed) socket.completeError(e, st);
        },
      );
      return ConnectionTask.fromSocket(socket.future, () {});
    };
  void close() {
    if (closed) return;
    closed = true;
    client.close(force: true);
  }

  unawaited(cancel?.then((_) => close()));
  final redirects = <String>[];
  var status = 0;
  var ms = -1;
  final text = StringBuffer();
  try {
    var uri = Uri.parse(url);
    for (var hop = 0; hop < 6; hop++) {
      final request = await _quiet(client.getUrl(uri)).timeout(left());
      request
        ..followRedirects = false
        ..headers.set(HttpHeaders.acceptLanguageHeader, happGeminiAcceptLanguage)
        ..headers.set(HttpHeaders.acceptHeader, 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8');
      final response = await _quiet(request.close()).timeout(left());
      status = response.statusCode;
      if (ms < 0) ms = watch.elapsedMilliseconds;
      final loc = response.headers.value(HttpHeaders.locationHeader);
      if (status >= 300 && status < 400 && loc != null && hop < 5) {
        await response.drain<void>().timeout(left()).catchError((Object _) {});
        final next = uri.resolve(loc);
        redirects.add(next.toString());
        if (next.scheme != 'https') break;
        uri = next;
        continue;
      }
      // the body as text (the markers are ASCII); reading stops once Google's answer is in it
      var read = 0;
      var checkedAt = 0;
      try {
        await () async {
          await for (final chunk in response.transform(const Utf8Decoder(allowMalformed: true))) {
            text.write(chunk);
            read += chunk.length;
            if (read >= happGeminiReadMax) return;
            // every ~48 KB, not every chunk: the page is about a megabyte
            if (read - checkedAt >= 48 * 1024) {
              checkedAt = read;
              if (happGeminiPageComplete(text.toString())) return;
            }
          }
        }().timeout(left());
      } catch (_) {
        // the headers came: what was read still counts
      }
      break;
    }
  } catch (_) {
    // no answer (or a cut one: status stays what came)
  } finally {
    close();
  }
  return (status: status, redirects: redirects, body: text.toString(), ms: ms, via: via);
}

/// [f] with its late failure (after a timeout gave up on it) kept from surfacing as unhandled.
Future<T> _quiet<T>(Future<T> f) {
  unawaited(f.then<void>((_) {}, onError: (Object _) {}));
  return f;
}
