import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Raised when traffic can't go through the SOCKS proxy. The app never falls
/// back to a direct connection when this happens.
class SocksProxyException implements IOException {
  final String message;
  const SocksProxyException(this.message);

  @override
  String toString() => message;
}

/// Reads exact byte counts off a socket during the SOCKS5 handshake.
class _Reader {
  final _buffer = Queue<int>();
  final _waiters = <_Wait>[];
  Object? _error;
  bool _closed = false;

  void add(List<int> data) {
    _buffer.addAll(data);
    _wake();
  }

  void close([Object? error]) {
    _closed = true;
    _error = error;
    _wake();
  }

  void _wake() {
    while (_waiters.isNotEmpty) {
      final w = _waiters.first;
      if (_buffer.length >= w.count) {
        _waiters.removeAt(0);
        w.completer.complete(_take(w.count));
      } else if (_closed) {
        _waiters.removeAt(0);
        w.completer.completeError(
          _error ??
              const SocksProxyException('The proxy closed the connection.'),
        );
      } else {
        return;
      }
    }
  }

  Uint8List _take(int n) =>
      Uint8List.fromList(List.generate(n, (_) => _buffer.removeFirst()));

  Future<Uint8List> read(int n) {
    final c = Completer<Uint8List>();
    _waiters.add(_Wait(n, c));
    _wake();
    return c.future;
  }

  /// Whatever arrived after the handshake.
  Uint8List rest() => _take(_buffer.length);
}

class _Wait {
  final int count;
  final Completer<Uint8List> completer;
  _Wait(this.count, this.completer);
}

const _replyText = {
  1: 'general failure',
  2: 'connection not allowed',
  3: 'network unreachable',
  4: 'host unreachable',
  5: 'connection refused',
  6: 'TTL expired',
  7: 'command not supported',
  8: 'address type not supported',
};

/// The CONNECT request for [host]:[port]. The name is sent as is (address
/// type 3) so the proxy looks it up, and no DNS query leaves the phone.
Uint8List socks5ConnectRequest(String host, int port) {
  final name = utf8.encode(host);
  if (name.isEmpty || name.length > 255) {
    throw const SocksProxyException('That server name is too long.');
  }
  return Uint8List.fromList([
    5, 1, 0, 3, name.length, ...name, (port >> 8) & 0xff, port & 0xff, //
  ]);
}

/// Runs the SOCKS5 greeting and CONNECT on [reader] / [socket].
Future<void> _handshake(
  Socket socket,
  _Reader reader,
  String host,
  int port,
) async {
  // Greeting: version 5, one method, "no authentication".
  socket.add(const [5, 1, 0]);
  final choice = await reader.read(2);
  if (choice[0] != 5 || choice[1] != 0) {
    throw const SocksProxyException(
      'The proxy did not accept the connection. Is it a SOCKS5 proxy?',
    );
  }
  socket.add(socks5ConnectRequest(host, port));
  final head = await reader.read(4);
  if (head[0] != 5) {
    throw const SocksProxyException('The proxy sent a reply it should not.');
  }
  if (head[1] != 0) {
    final why = _replyText[head[1]] ?? 'error ${head[1]}';
    throw SocksProxyException('The proxy could not reach the server: $why.');
  }
  // Skip the bound address and port.
  switch (head[3]) {
    case 1:
      await reader.read(4 + 2);
    case 4:
      await reader.read(16 + 2);
    case 3:
      final len = await reader.read(1);
      await reader.read(len[0] + 2);
    default:
      throw const SocksProxyException('The proxy sent a reply it should not.');
  }
}

/// Opens a connection to [host]:[port] through the SOCKS5 proxy at
/// [proxyHost]:[proxyPort]. With [secure], the connection is wrapped in TLS
/// for [host] once the tunnel is up.
Future<Socket> socks5Connect({
  required String proxyHost,
  required int proxyPort,
  required String host,
  required int port,
  bool secure = false,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final Socket socket;
  try {
    socket = await Socket.connect(proxyHost, proxyPort, timeout: timeout);
  } on SocketException {
    throw SocksProxyException(
      "Can't reach the proxy at $proxyHost:$proxyPort. Is it running?",
    );
  }
  final reader = _Reader();
  final sub = socket.listen(
    reader.add,
    onError: (Object e) => reader.close(e),
    onDone: reader.close,
  );
  try {
    await _handshake(socket, reader, host, port).timeout(timeout);
  } on TimeoutException {
    socket.destroy();
    throw const SocksProxyException('The proxy took too long to answer.');
  } catch (_) {
    socket.destroy();
    rethrow;
  }
  if (secure) {
    // Stop reading here; the TLS layer takes the raw socket over.
    sub.pause();
    return SecureSocket.secure(socket, host: host);
  }
  return _TunnelSocket(socket, sub, reader.rest());
}

/// An HttpClient that sends every connection through the SOCKS5 proxy at
/// [proxyHost]:[proxyPort]. Errors reach [onResult] so the app can show
/// whether the proxy is working.
HttpClient socksHttpClient({
  required String proxyHost,
  required int proxyPort,
  void Function(Object? error)? onResult,
}) {
  final client = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, _, _) async {
      final secure = uri.scheme == 'https' || uri.scheme == 'wss';
      final future = socks5Connect(
        proxyHost: proxyHost,
        proxyPort: proxyPort,
        host: uri.host,
        port: uri.hasPort ? uri.port : (secure ? 443 : 80),
        secure: secure,
      );
      future.then((_) => onResult?.call(null), onError: onResult);
      return ConnectionTask.fromSocket(future, () {});
    };
  return client;
}

/// A socket whose first bytes were the SOCKS reply; it hands on everything
/// that came after.
class _TunnelSocket extends Stream<Uint8List> implements Socket {
  final Socket _inner;
  final _controller = StreamController<Uint8List>();

  _TunnelSocket(
    this._inner,
    StreamSubscription<Uint8List> sub,
    Uint8List rest,
  ) {
    if (rest.isNotEmpty) _controller.add(rest);
    sub
      ..onData(_controller.add)
      ..onError(_controller.addError)
      ..onDone(_controller.close);
    _controller
      ..onPause = sub.pause
      ..onResume = sub.resume
      ..onCancel = sub.cancel;
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _controller.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Encoding get encoding => _inner.encoding;
  @override
  set encoding(Encoding value) => _inner.encoding = value;
  @override
  void add(List<int> data) => _inner.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);
  @override
  Future addStream(Stream<List<int>> stream) => _inner.addStream(stream);
  @override
  Future close() => _inner.close();
  @override
  Future get done => _inner.done;
  @override
  Future flush() => _inner.flush();
  @override
  void write(Object? object) => _inner.write(object);
  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      _inner.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _inner.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _inner.writeln(object);
  @override
  InternetAddress get address => _inner.address;
  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;
  @override
  int get port => _inner.port;
  @override
  int get remotePort => _inner.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _inner.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _inner.setRawOption(option);
  @override
  void destroy() => _inner.destroy();
}
