import 'dart:convert';
import 'dart:io';

import 'package:cookie_jar/cookie_jar.dart';

import '../cli/store.dart';
import 'models.dart';

/// Cookie 存储槽位（隔离网页扫码与 App 凭据，防止互相顶号）
enum CookieSlot { web, app }

/// 课程助手多账号与平台隔离 Cookie 存储（100% 纯 Dart）
class HelperStore {
  static const String _accountsFile = 'helper-accounts.json';

  final AgentStore store;

  HelperStore(this.store);

  String _safeUid(String uid) =>
      uid.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');

  String cookieFilePath(String uid, {CookieSlot slot = CookieSlot.web}) {
    final safe = _safeUid(uid);
    return slot == CookieSlot.app
        ? store.path('helper-cookies-$safe-app.json')
        : store.path('helper-cookies-$safe.json');
  }

  /// 雨课堂 1.3.7 设备 uuid：首次生成后落盘，跨进程/重启长期复用。
  String get deviceUuid {
    final file = File(store.path('helper-device-uuid.txt'));
    try {
      if (file.existsSync()) {
        final saved = file.readAsStringSync().trim();
        if (saved.isNotEmpty) return saved;
      }
    } catch (_) {}
    final created = nonce();
    try {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(created, flush: true);
    } catch (_) {}
    return created;
  }

  Future<bool> hasSlotCookies(String uid, CookieSlot slot) async {
    final file = File(cookieFilePath(uid, slot: slot));
    if (!await file.exists()) return false;
    try {
      final raw = jsonDecode(await file.readAsString());
      return raw is Map && raw.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> _readAccountDoc() async {
    final raw = await store.read(_accountsFile);
    if (raw is Map) {
      return Map<String, dynamic>.from(raw);
    }
    return <String, dynamic>{};
  }

  Future<List<HelperAccount>> loadAccounts() async {
    final doc = await _readAccountDoc();
    final list = doc['accounts'];
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((e) => HelperAccount.fromJson(Map<String, dynamic>.from(e)))
        .where((a) => a.uid.isNotEmpty)
        .toList();
  }

  Future<void> saveAccount(
    HelperAccount account, {
    bool setActive = true,
  }) async {
    await store.locked('helper-accounts', () async {
      final doc = await _readAccountDoc();
      final accounts = (doc['accounts'] is List ? doc['accounts'] as List : [])
          .whereType<Map>()
          .map((e) => HelperAccount.fromJson(Map<String, dynamic>.from(e)))
          .where((a) => a.uid.isNotEmpty)
          .toList();

      final idx = accounts.indexWhere(
        (a) => a.uid == account.uid && a.platform == account.platform,
      );
      if (idx >= 0) {
        accounts[idx] = account;
      } else {
        accounts.add(account);
      }

      final active = doc['active'] is Map
          ? Map<String, dynamic>.from(doc['active'] as Map)
          : <String, dynamic>{};
      if (setActive || !active.containsKey(account.platform.name)) {
        active[account.platform.name] = account.uid;
      }

      await store.write(_accountsFile, {
        'active': active,
        'accounts': accounts.map((a) => a.toJson()).toList(),
      });
    });
  }

  Future<void> removeAccount(
    String uid, {
    HelperPlatform? platform,
  }) async {
    await store.locked('helper-accounts', () async {
      final doc = await _readAccountDoc();
      final accounts = (doc['accounts'] is List ? doc['accounts'] as List : [])
          .whereType<Map>()
          .map((e) => HelperAccount.fromJson(Map<String, dynamic>.from(e)))
          .where(
            (a) =>
                a.uid != uid ||
                (platform != null && a.platform != platform),
          )
          .toList();

      final active = doc['active'] is Map
          ? Map<String, dynamic>.from(doc['active'] as Map)
          : <String, dynamic>{};
      for (final p in HelperPlatform.values) {
        if (platform != null && p != platform) continue;
        if (active[p.name] == uid) {
          final next = accounts.where((a) => a.platform == p).firstOrNull;
          if (next != null) {
            active[p.name] = next.uid;
          } else {
            active.remove(p.name);
          }
        }
      }

      await store.write(_accountsFile, {
        'active': active,
        'accounts': accounts.map((a) => a.toJson()).toList(),
      });
    });

    // 若该 uid 在其他平台已无账号，清理对应 cookie 文件
    final remaining = await loadAccounts();
    if (!remaining.any((a) => a.uid == uid)) {
      await clearCookies(uid);
    }
  }

  Future<HelperAccount?> activeAccount(HelperPlatform platform) async {
    final doc = await _readAccountDoc();
    final list = await accountsFor(platform);
    if (list.isEmpty) return null;
    final active = doc['active'];
    final activeUid = active is Map ? active[platform.name]?.toString() : null;
    if (activeUid != null && activeUid.isNotEmpty) {
      final matched = list.where((a) => a.uid == activeUid).firstOrNull;
      if (matched != null) return matched;
    }
    return list.first;
  }

  Future<List<HelperAccount>> accountsFor(
    HelperPlatform platform, {
    RainServer? server,
  }) async {
    final all = await loadAccounts();
    return all.where((a) {
      if (a.platform != platform) return false;
      if (server != null && platform == HelperPlatform.rainClassroom) {
        return a.effectiveServer == server;
      }
      return true;
    }).toList();
  }

  /// 获取按账号、平台域名与槽位严格隔离的 CookieJar
  Future<CookieJar> cookieJarFor(
    String uid,
    HelperPlatform platform, {
    RainServer? server,
    CookieSlot slot = CookieSlot.web,
  }) async {
    final lockSuffix = slot == CookieSlot.app ? '-app' : '';
    return _ScopedJsonCookieJar(
      file: File(cookieFilePath(uid, slot: slot)),
      lockOp: (op) =>
          store.locked('helper-cookies-${_safeUid(uid)}$lockSuffix', op),
      isAllowedHost: (host) => _isHostAllowed(host, platform, server: server),
    );
  }

  /// 直接写入指定账号的 Cookie（按平台域名与槽位隔离过滤）
  Future<void> saveCookies(
    String uid,
    Uri uri,
    List<Cookie> cookies, {
    HelperPlatform? platform,
    RainServer? server,
    CookieSlot slot = CookieSlot.web,
  }) async {
    final inferredPlatform = platform ?? _inferPlatformFromHost(uri.host);
    final jar = await cookieJarFor(
      uid,
      inferredPlatform,
      server: server,
      slot: slot,
    );
    await jar.saveFromResponse(uri, cookies);
  }

  Future<void> clearCookies(String uid, {CookieSlot? slot}) async {
    final targets = slot == null ? CookieSlot.values : [slot];
    for (final target in targets) {
      final file = File(cookieFilePath(uid, slot: target));
      if (await file.exists()) {
        await file.delete();
      }
    }
  }

  static HelperPlatform _inferPlatformFromHost(String host) {
    final h = host.toLowerCase();
    if (h.endsWith('yuketang.cn')) return HelperPlatform.rainClassroom;
    return HelperPlatform.chaoxing;
  }

  static bool _isHostAllowed(
    String host,
    HelperPlatform platform, {
    RainServer? server,
  }) {
    final h = host.toLowerCase();
    if (h.isEmpty) return false;
    switch (platform) {
      case HelperPlatform.chaoxing:
        return h == 'chaoxing.com' || h.endsWith('.chaoxing.com');
      case HelperPlatform.rainClassroom:
        if (!h.endsWith('yuketang.cn')) return false;
        if (server == null) return true;
        return h == server.host || h == 'yuketang.cn' || h == '.yuketang.cn';
    }
  }
}

class _ScopedJsonCookieJar implements CookieJar {
  final File file;
  final Future<void> Function(Future<void> Function() op) lockOp;
  final bool Function(String host) isAllowedHost;

  _ScopedJsonCookieJar({
    required this.file,
    required this.lockOp,
    required this.isAllowedHost,
  });

  @override
  bool get ignoreExpires => false;

  Future<Map<String, dynamic>> _readAll() async {
    if (!await file.exists()) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return <String, dynamic>{};
  }

  Future<void> _writeAll(Map<String, dynamic> data) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.${nonce()}.tmp');
    try {
      await temp.writeAsString(jsonEncode(data), flush: true);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  @override
  Future<List<Cookie>> loadForRequest(Uri uri) async {
    final host = uri.host.toLowerCase();
    if (!isAllowedHost(host)) return const [];

    final data = await _readAll();
    final now = DateTime.now().toUtc();
    final reqPath = uri.path.isEmpty ? '/' : uri.path;
    final result = <Cookie>[];

    for (final domainEntry in data.entries) {
      final domain = domainEntry.key.toLowerCase();
      if (!_domainMatches(host, domain)) continue;
      if (!isAllowedHost(domain.startsWith('.') ? domain.substring(1) : domain)) {
        continue;
      }
      final pathMap = domainEntry.value;
      if (pathMap is! Map) continue;

      for (final pathEntry in pathMap.entries) {
        final cookiePath = pathEntry.key.toString();
        if (!reqPath.startsWith(cookiePath)) continue;
        final cookieMap = pathEntry.value;
        if (cookieMap is! Map) continue;

        for (final entry in cookieMap.entries) {
          final raw = entry.value;
          if (raw is! Map) continue;
          final expiresStr = raw['expires']?.toString();
          if (expiresStr != null && expiresStr.isNotEmpty) {
            final exp = DateTime.tryParse(expiresStr)?.toUtc();
            if (exp != null && exp.isBefore(now)) continue;
          }
          final secure = raw['secure'] == true;
          if (secure && uri.scheme != 'https') continue;

          final c = Cookie(entry.key.toString(), (raw['value'] ?? '').toString())
            ..domain = raw['domain']?.toString()
            ..path = raw['path']?.toString()
            ..httpOnly = raw['httpOnly'] == true
            ..secure = secure;
          result.add(c);
        }
      }
    }
    return result;
  }

  @override
  Future<void> saveFromResponse(Uri uri, List<Cookie> cookies) async {
    final host = uri.host.toLowerCase();
    if (!isAllowedHost(host) || cookies.isEmpty) return;

    await lockOp(() async {
      final data = await _readAll();
      for (final cookie in cookies) {
        final rawDomain = (cookie.domain ?? host).toLowerCase();
        final normalizedDomain =
            rawDomain.startsWith('.') ? rawDomain.substring(1) : rawDomain;
        if (!isAllowedHost(normalizedDomain)) continue;

        final domainKey = rawDomain;
        final pathKey = (cookie.path == null || cookie.path!.isEmpty)
            ? '/'
            : cookie.path!;

        final domainBucket = data[domainKey] is Map
            ? Map<String, dynamic>.from(data[domainKey] as Map)
            : <String, dynamic>{};
        final pathBucket = domainBucket[pathKey] is Map
            ? Map<String, dynamic>.from(domainBucket[pathKey] as Map)
            : <String, dynamic>{};

        if (cookie.maxAge == 0 ||
            (cookie.expires != null &&
                cookie.expires!.toUtc().isBefore(DateTime.now().toUtc()))) {
          pathBucket.remove(cookie.name);
        } else {
          pathBucket[cookie.name] = {
            'value': cookie.value,
            'domain': cookie.domain ?? host,
            'path': pathKey,
            'httpOnly': cookie.httpOnly,
            'secure': cookie.secure,
            if (cookie.expires != null)
              'expires': cookie.expires!.toUtc().toIso8601String(),
          };
        }

        domainBucket[pathKey] = pathBucket;
        data[domainKey] = domainBucket;
      }
      await _writeAll(data);
    });
  }

  @override
  Future<void> delete(Uri uri, [bool withDomainSharedCookie = false]) async {
    final host = uri.host.toLowerCase();
    await lockOp(() async {
      final data = await _readAll();
      data.remove(host);
      if (withDomainSharedCookie) {
        data.remove('.$host');
      }
      await _writeAll(data);
    });
  }

  @override
  Future<void> deleteAll() async {
    await lockOp(() async {
      if (await file.exists()) await file.delete();
    });
  }

  static bool _domainMatches(String host, String cookieDomain) {
    final clean = cookieDomain.startsWith('.')
        ? cookieDomain.substring(1)
        : cookieDomain;
    return host == clean || host.endsWith('.$clean');
  }
}
