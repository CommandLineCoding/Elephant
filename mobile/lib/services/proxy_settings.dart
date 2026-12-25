import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/socks_proxy.dart';

/// Whether traffic is going through the proxy.
enum ProxyStatus {
  /// The proxy setting is off; traffic goes direct.
  off,

  /// On, but nothing has gone through it yet.
  waiting,

  /// The last connection went through the proxy.
  working,

  /// The last connection could not go through the proxy.
  failed,
}

/// Sends the app's traffic (API, WebSocket, push registration) through a
/// SOCKS5 proxy such as Orbot. Off by default. Kept on the phone only.
class ProxySettings extends ChangeNotifier {
  /// The one the app uses. Tests replace it.
  static ProxySettings instance = ProxySettings();

  static const defaultHost = '127.0.0.1';
  static const defaultPort = 9050;

  static const _enabledKey = 'socks_proxy_enabled';
  static const _hostKey = 'socks_proxy_host';
  static const _portKey = 'socks_proxy_port';

  bool _enabled = false;
  String _host = defaultHost;
  int _port = defaultPort;
  ProxyStatus _status = ProxyStatus.off;
  String? _error;

  /// Bumps when the proxy is turned on or off or moved, not on status changes.
  final ValueNotifier<int> generation = ValueNotifier(0);

  bool get enabled => _enabled;
  String get host => _host;
  int get port => _port;
  ProxyStatus get status => _status;

  /// Why the last connection failed, when [status] is failed.
  String? get error => _error;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_enabledKey) ?? false;
    _host = prefs.getString(_hostKey) ?? defaultHost;
    _port = prefs.getInt(_portKey) ?? defaultPort;
    _status = _enabled ? ProxyStatus.waiting : ProxyStatus.off;
    _error = null;
    generation.value++;
    notifyListeners();
  }

  /// Turns the proxy on or off and sets where it is.
  Future<void> set({required bool enabled, String? host, int? port}) async {
    final h = (host ?? _host).trim();
    final p = port ?? _port;
    if (h.isEmpty) throw ArgumentError('Enter the proxy address.');
    if (p < 1 || p > 65535) {
      throw ArgumentError('Enter a port from 1 to 65535.');
    }
    _enabled = enabled;
    _host = h;
    _port = p;
    _status = enabled ? ProxyStatus.waiting : ProxyStatus.off;
    _error = null;
    generation.value++;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
    await prefs.setString(_hostKey, h);
    await prefs.setInt(_portKey, p);
  }

  /// Records how the last proxied connection went.
  void report(Object? error) {
    if (!_enabled) return;
    final next = error == null ? ProxyStatus.working : ProxyStatus.failed;
    final message = error?.toString();
    if (next == _status && message == _error) return;
    _status = next;
    _error = message;
    notifyListeners();
  }

  /// A new HttpClient for the current setting: through the proxy when it's
  /// on, otherwise null (use the platform default).
  HttpClient? httpClient() {
    if (!_enabled) return null;
    return socksHttpClient(
      proxyHost: _host,
      proxyPort: _port,
      onResult: report,
    );
  }

  /// Makes [dio] follow this setting, now and whenever it changes.
  Dio route(Dio dio) {
    void apply() {
      final old = dio.httpClientAdapter;
      dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () => httpClient() ?? HttpClient(),
      );
      old.close();
    }

    apply();
    generation.addListener(apply);
    return dio;
  }

  /// Short text for the status chip.
  String get chipLabel => switch (_status) {
    ProxyStatus.off => 'Direct',
    ProxyStatus.waiting => 'Proxy on',
    ProxyStatus.working => 'Through proxy',
    ProxyStatus.failed => 'Proxy unreachable',
  };
}
