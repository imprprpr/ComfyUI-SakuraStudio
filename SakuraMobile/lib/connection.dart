import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum ConnectionMode {
  lan('局域网'),
  tailnet('组网隧道'),
  https('HTTPS 远程');

  const ConnectionMode(this.label);
  final String label;
}

class StudioEndpoint {
  const StudioEndpoint._(this.baseUri, this.mode, this.display);

  final Uri baseUri;
  final ConnectionMode mode;
  final String display;

  bool get isRemote => mode != ConnectionMode.lan;

  static ConnectionMode? _classifyPrivateIpv4(String host) {
    final parts = host.split('.');
    if (parts.length != 4) return null;
    final bytes = <int>[];
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null || n < 0 || n > 255) return null;
      bytes.add(n);
    }
    final a = bytes[0], b = bytes[1];
    final isLan =
        a == 10 ||
        a == 127 ||
        (a == 192 && b == 168) ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 169 && b == 254);
    if (isLan) return ConnectionMode.lan;
    if (a == 100 && b >= 64 && b <= 127) return ConnectionMode.tailnet;
    return null;
  }

  static bool _isIpv4Literal(String host) {
    final parts = host.split('.');
    if (parts.length != 4) return false;
    return parts.every((p) {
      final n = int.tryParse(p);
      return n != null && n >= 0 && n <= 255;
    });
  }

  static StudioEndpoint parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || RegExp(r'[\s\x00-\x1F]').hasMatch(trimmed)) {
      throw const FormatException('请输入局域网 IP、Tailscale IP 或 HTTPS 远程域名');
    }
    final hasScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(trimmed);
    var candidate = trimmed;
    if (!hasScheme) {
      final hostPart = trimmed.split('/').first.split(':').first;
      final privateMode = _classifyPrivateIpv4(hostPart);
      candidate = privateMode != null ? 'http://$trimmed' : 'https://$trimmed';
    }
    final parsed = Uri.tryParse(candidate);
    if (parsed == null ||
        parsed.host.isEmpty ||
        parsed.hasQuery ||
        parsed.hasFragment ||
        parsed.userInfo.isNotEmpty) {
      throw const FormatException('连接地址格式无效');
    }
    final scheme = parsed.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw const FormatException('仅支持 http://（局域网/组网）或 https://（远程穿透）');
    }
    final host = parsed.host;
    final privateMode = _classifyPrivateIpv4(host);
    if (_isIpv4Literal(host) && privateMode == null && scheme == 'http') {
      throw const FormatException('公网 IP 必须使用 https:// 加密连接');
    }
    if (!hasScheme && privateMode != null && !parsed.hasPort) {
      candidate = 'http://$host:8766${parsed.path}';
    }
    final normalizedUri = Uri.parse(candidate);
    if (normalizedUri.hasPort &&
        (normalizedUri.port < 1 || normalizedUri.port > 65535)) {
      throw const FormatException('端口须在 1～65535 之间');
    }
    if (scheme == 'http' && privateMode == null) {
      throw const FormatException('公网地址必须使用 https:// 加密连接，以保护配对码安全');
    }
    final mode = scheme == 'https'
        ? (privateMode ?? ConnectionMode.https)
        : (privateMode ?? ConnectionMode.lan);

    var cleanPath = normalizedUri.path;
    while (cleanPath.endsWith('/')) {
      cleanPath = cleanPath.substring(0, cleanPath.length - 1);
    }
    final finalUri = normalizedUri.replace(path: cleanPath);
    final display = mode != ConnectionMode.https && scheme == 'http'
        ? '${finalUri.host}:${finalUri.hasPort ? finalUri.port : 8766}$cleanPath'
        : finalUri.toString();
    return StudioEndpoint._(finalUri, mode, display);
  }
}

class StudioConnection {
  StudioConnection(this.endpoint, this.code)
    : _http = HttpClient()
        ..connectionTimeout = endpoint.isRemote
            ? const Duration(seconds: 10)
            : const Duration(seconds: 4)
        ..idleTimeout = const Duration(seconds: 15)
        ..maxConnectionsPerHost = 4;

  factory StudioConnection.fromInput(String address, String code) =>
      StudioConnection(StudioEndpoint.parse(address), code);

  final StudioEndpoint endpoint;
  final String code;
  final HttpClient _http;

  String get address => endpoint.display;
  ConnectionMode get mode => endpoint.mode;
  bool get isRemote => endpoint.isRemote;
  Map<String, String> get headers => {'Authorization': 'Bearer $code'};

  static String validateAddress(String value) =>
      StudioEndpoint.parse(value).display;

  static Future<List<String>> discover() async {
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final found = <String>{};
    socket.broadcastEnabled = true;
    final listen = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? packet;
      while ((packet = socket.receive()) != null) {
        if (ascii.decode(packet!.data, allowInvalid: true) ==
            'SAKURA_MOBILE_V1') {
          try {
            found.add(
              validateAddress('${packet.address.address}:${packet.port}'),
            );
          } on FormatException {
            continue;
          }
        }
      }
    });
    try {
      for (var i = 0; i < 3; i++) {
        socket.send(
          ascii.encode('SAKURA_MOBILE_V1'),
          InternetAddress('255.255.255.255'),
          8766,
        );
        await Future<void>.delayed(const Duration(milliseconds: 420));
      }
      return found.toList()..sort();
    } finally {
      await listen.cancel();
      socket.close();
    }
  }

  Uri uri(String path) {
    final base = endpoint.baseUri.path;
    final suffix = path.startsWith('/') ? path : '/$path';
    return endpoint.baseUri.replace(path: '$base$suffix');
  }

  Future<Map<String, dynamic>> json(
    String path, {
    Map<String, Object?>? data,
    Duration? timeout,
  }) async {
    final effectiveTimeout =
        timeout ??
        (isRemote ? const Duration(seconds: 35) : const Duration(seconds: 20));
    final request = await _http
        .openUrl(data == null ? 'GET' : 'POST', uri(path))
        .timeout(effectiveTimeout);
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    if (data != null) {
      final payload = utf8.encode(jsonEncode(data));
      request.headers.contentType = ContentType.json;
      request.contentLength = payload.length;
      request.add(payload);
    }
    final response = await request.close().timeout(effectiveTimeout);
    final rawText = await response
        .transform(utf8.decoder)
        .join()
        .timeout(timeout ?? const Duration(seconds: 10));
    final decoded = jsonDecode(rawText);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('服务器返回格式异常');
    }
    if (response.statusCode >= 300) {
      throw StateError((decoded['error'] as String?) ?? '连接失败');
    }
    return decoded;
  }

  Stream<List<int>> imageBytes(String path, {required int limit}) async* {
    final timeout = Duration(seconds: isRemote ? 60 : 25);
    final request = await _http.getUrl(uri(path)).timeout(timeout);
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    final response = await request.close().timeout(
      timeout,
      onTimeout: () {
        request.abort();
        throw TimeoutException('图片服务器未响应');
      },
    );
    if (response.statusCode != 200 || response.contentLength > limit) {
      final subscription = response.listen(null);
      await subscription.cancel();
      throw StateError('无法读取图片，或图片超过大小限制');
    }
    var bytes = 0;
    await for (final chunk in response.timeout(timeout)) {
      bytes += chunk.length;
      if (bytes > limit) throw StateError('图片超过大小限制');
      yield chunk;
    }
  }

  Future<Uint8List> preview(String path) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in imageBytes(path, limit: 32 * 1024 * 1024)) {
      buffer.add(chunk);
    }
    return buffer.takeBytes();
  }

  Future<void> downloadPath(String path, File destination) async {
    final sink = destination.openWrite();
    try {
      await sink.addStream(imageBytes(path, limit: 128 * 1024 * 1024));
    } finally {
      await sink.close();
    }
  }

  Future<void> download(String job, File destination) =>
      downloadPath('/jobs/$job/image', destination);

  void close() => _http.close(force: true);
}
