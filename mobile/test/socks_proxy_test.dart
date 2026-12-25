import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/socks_proxy.dart';
import 'package:mobile/services/proxy_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A tiny SOCKS5 server on loopback. It records what the client sent, and
/// either refuses with [replyCode] or pipes the connection to [forwardPort].
class FakeSocks {
  final ServerSocket server;
  final int replyCode;
  final int? forwardPort;
  final greetings = <List<int>>[];
  final requests = <List<int>>[];

  FakeSocks._(this.server, this.replyCode, this.forwardPort) {
    server.listen(_handle);
  }

  static Future<FakeSocks> start({int replyCode = 0, int? forwardPort}) async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return FakeSocks._(s, replyCode, forwardPort);
  }

  int get port => server.port;

  Future<void> _handle(Socket client) async {
    final buf = <int>[];
    var stage = 0;
    Socket? upstream;
    client.listen((data) async {
      if (stage == 2) {
        upstream?.add(data);
        return;
      }
      buf.addAll(data);
      if (stage == 0 && buf.length >= 3) {
        greetings.add(buf.sublist(0, 3));
        buf.removeRange(0, 3);
        client.add([5, 0]);
        stage = 1;
      }
      if (stage == 1 && buf.length >= 5 && buf.length >= 7 + buf[4]) {
        final len = 7 + buf[4];
        requests.add(buf.sublist(0, len));
        buf.removeRange(0, len);
        if (replyCode != 0) {
          client.add([5, replyCode, 0, 1, 0, 0, 0, 0, 0, 0]);
          await client.close();
          return;
        }
        stage = 2;
        upstream = await Socket.connect(
          InternetAddress.loopbackIPv4,
          forwardPort!,
        );
        upstream!.listen(client.add, onDone: () => client.close());
        client.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
        if (buf.isNotEmpty) upstream!.add(List.of(buf));
      }
    }, onDone: () => upstream?.close());
  }

  Future<void> close() => server.close();
}

void main() {
  test('the CONNECT request carries the host name, not an address', () {
    expect(socks5ConnectRequest('example.org', 443), [
      5, 1, 0, 3, 11, ...utf8.encode('example.org'), 1, 187, //
    ]);
  });

  test('an HTTP request goes through the proxy to the server', () async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((req) {
      req.response
        ..write('hello ${req.uri.path}')
        ..close();
    });
    final socks = await FakeSocks.start(forwardPort: http.port);
    final results = <Object?>[];
    final client = socksHttpClient(
      proxyHost: '127.0.0.1',
      proxyPort: socks.port,
      onResult: results.add,
    );

    final req = await client.getUrl(
      Uri.parse('http://server.example:${http.port}/ping'),
    );
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();

    expect(body, 'hello /ping');
    expect(socks.greetings.single, [5, 1, 0]);
    expect(
      socks.requests.single,
      socks5ConnectRequest('server.example', http.port),
    );
    expect(results, [null]);

    client.close(force: true);
    await socks.close();
    await http.close(force: true);
  });

  test('a refusal from the proxy is a clear error, not a direct try', () async {
    final socks = await FakeSocks.start(replyCode: 5);
    final results = <Object?>[];
    final client = socksHttpClient(
      proxyHost: '127.0.0.1',
      proxyPort: socks.port,
      onResult: results.add,
    );

    await expectLater(
      client.getUrl(Uri.parse('http://server.example:80/')),
      throwsA(
        isA<SocksProxyException>().having(
          (e) => e.message,
          'message',
          contains('connection refused'),
        ),
      ),
    );
    expect(results.single, isA<SocksProxyException>());

    client.close(force: true);
    await socks.close();
  });

  test('no proxy listening is a clear error', () async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();

    await expectLater(
      socks5Connect(
        proxyHost: '127.0.0.1',
        proxyPort: port,
        host: 'server.example',
        port: 443,
      ),
      throwsA(
        isA<SocksProxyException>().having(
          (e) => e.message,
          'message',
          contains("Can't reach the proxy at 127.0.0.1:$port"),
        ),
      ),
    );
  });

  group('ProxySettings', () {
    test('is off by default with the Orbot address', () async {
      SharedPreferences.setMockInitialValues({});
      final s = ProxySettings();
      await s.load();
      expect(s.enabled, isFalse);
      expect(s.host, '127.0.0.1');
      expect(s.port, 9050);
      expect(s.status, ProxyStatus.off);
      expect(s.chipLabel, 'Direct');
      expect(s.httpClient(), isNull);
    });

    test('keeps the choice across restarts', () async {
      SharedPreferences.setMockInitialValues({});
      await ProxySettings().set(enabled: true, host: '10.0.0.2', port: 9150);

      final again = ProxySettings();
      await again.load();
      expect(again.enabled, isTrue);
      expect(again.host, '10.0.0.2');
      expect(again.port, 9150);
      expect(again.httpClient(), isNotNull);
    });

    test('rejects a bad port', () async {
      SharedPreferences.setMockInitialValues({});
      expect(
        () => ProxySettings().set(enabled: true, port: 70000),
        throwsArgumentError,
      );
    });

    test('the chip follows how the last connection went', () async {
      SharedPreferences.setMockInitialValues({});
      final s = ProxySettings();
      await s.set(enabled: true);
      expect(s.status, ProxyStatus.waiting);
      expect(s.chipLabel, 'Proxy on');

      s.report(null);
      expect(s.status, ProxyStatus.working);
      expect(s.chipLabel, 'Through proxy');

      s.report(const SocksProxyException('no'));
      expect(s.status, ProxyStatus.failed);
      expect(s.chipLabel, 'Proxy unreachable');
      expect(s.error, 'no');

      await s.set(enabled: false);
      s.report(null);
      expect(s.status, ProxyStatus.off);
    });
  });
}
