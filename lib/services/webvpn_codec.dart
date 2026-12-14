import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// 合肥工业大学 WebVPN 链接本地 AES-128-CFB (NoPadding) 加解密转换器。
/// 对齐 HFUTone `src/webvpn.py`：
/// - key = iv = 'wrdvpnisthebest!'（16 字节）
/// - 格式：https://webvpn.hfut.edu.cn/{proto}/{keyHex}{cipherHex}{path}
class WebVpnCodec {
  static const String webVpnHost = 'webvpn.hfut.edu.cn';
  static const String webVpnOrigin = 'https://$webVpnHost';
  static const String defaultKey = 'wrdvpnisthebest!';

  static String get defaultKeyHex => _toHex(utf8.encode(defaultKey));

  static bool isWebVpnUrl(String url) {
    final s = url.trim();
    if (s.isEmpty) return false;
    final uri = Uri.tryParse(s);
    return uri != null && uri.host.toLowerCase() == webVpnHost;
  }

  /// 智能互转：WebVPN 链接还原明文，校内明文转 WebVPN
  static String smartConvert(String url) {
    final s = url.trim();
    if (s.isEmpty) return '';
    return isWebVpnUrl(s) ? fromWebVpn(s) : toWebVpn(s);
  }

  /// 将校内明文 URL 转为 HFUT WebVPN 加密链接
  static String toWebVpn(String url) {
    var s = url.trim();
    if (s.isEmpty) return '';
    if (!s.contains('://')) {
      s = 'http://$s';
    }
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.trim().isEmpty) return s;
    final host = uri.host.trim();
    if (host.toLowerCase() == webVpnHost) return s;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return s;

    final hasCustomPort = uri.hasPort &&
        !((scheme == 'http' && uri.port == 80) ||
            (scheme == 'https' && uri.port == 443));
    final proto = hasCustomPort ? '$scheme-${uri.port}' : scheme;

    final cipherHex = _aesCfb128Hex(
      utf8.encode(host),
      utf8.encode(defaultKey),
      utf8.encode(defaultKey),
      encrypt: true,
    );
    var path = uri.path.isEmpty ? '/' : uri.path;
    if (!path.startsWith('/')) path = '/$path';
    final buf = StringBuffer('$webVpnOrigin/$proto/$defaultKeyHex$cipherHex$path');
    if (uri.hasQuery) buf.write('?${uri.query}');
    if (uri.hasFragment) buf.write('#${uri.fragment}');
    return buf.toString();
  }

  /// 将 HFUT WebVPN 加密链接还原为校内明文 URL
  static String fromWebVpn(String url) {
    final s = url.trim();
    if (s.isEmpty) return '';
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.toLowerCase() != webVpnHost) return s;

    final parts = uri.path.split('/').where((e) => e.isNotEmpty).toList();
    if (parts.length < 2) return s;
    final protoRaw = parts[0].toLowerCase();
    final encHost = parts[1];
    if (encHost.length <= 32 || encHost.length.isOdd) return s;

    String scheme;
    String portStr = '';
    final dash = protoRaw.indexOf('-');
    if (dash >= 0) {
      scheme = protoRaw.substring(0, dash);
      portStr = protoRaw.substring(dash + 1);
    } else {
      scheme = protoRaw;
    }
    if (scheme != 'http' && scheme != 'https') return s;

    try {
      final ivBytes = _fromHex(encHost.substring(0, 32));
      final cipherBytes = _fromHex(encHost.substring(32));
      final plainBytes = _aesCfb128(
        cipherBytes,
        Uint8List.fromList(utf8.encode(defaultKey)),
        ivBytes,
        encrypt: false,
      );
      final host = utf8.decode(plainBytes);
      final hasPort = portStr.isNotEmpty && RegExp(r'^\d+$').hasMatch(portStr);
      final netloc = hasPort ? '$host:$portStr' : host;
      var rest = parts.length > 2 ? '/${parts.sublist(2).join('/')}' : '/';
      if (uri.path.endsWith('/') && !rest.endsWith('/')) {
        rest = '$rest/';
      }
      final buf = StringBuffer('$scheme://$netloc$rest');
      if (uri.hasQuery) buf.write('?${uri.query}');
      if (uri.hasFragment) buf.write('#${uri.fragment}');
      return buf.toString();
    } catch (_) {
      return s;
    }
  }

  /// AES-128-CFB-128（segment size = 128 bit = 16 bytes，与 WebVPN 服务端 / Python 实现逐字节一致）
  static Uint8List _aesCfb128(
    Uint8List input,
    Uint8List key,
    Uint8List iv, {
    required bool encrypt,
  }) {
    final cipher = AESEngine()..init(true, KeyParameter(key));
    final out = Uint8List(input.length);
    var feedback = Uint8List.fromList(iv);
    final keystream = Uint8List(16);

    var offset = 0;
    while (offset < input.length) {
      cipher.processBlock(feedback, 0, keystream, 0);
      final take = (input.length - offset) < 16 ? (input.length - offset) : 16;
      final nextFeedback = Uint8List(16);
      for (var i = 0; i < take; i++) {
        final c = input[offset + i] ^ keystream[i];
        out[offset + i] = c;
        nextFeedback[i] = encrypt ? c : input[offset + i];
      }
      feedback = nextFeedback;
      offset += take;
    }
    return out;
  }

  static String _aesCfb128Hex(
    List<int> input,
    List<int> key,
    List<int> iv, {
    required bool encrypt,
  }) {
    final out = _aesCfb128(
      Uint8List.fromList(input),
      Uint8List.fromList(key),
      Uint8List.fromList(iv),
      encrypt: encrypt,
    );
    return _toHex(out);
  }

  static String _toHex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static Uint8List _fromHex(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}
