// Walkie-talkie auth — in-memory user store + HS256 JWT.
//
// Dev-grade: users live only in process memory. Replace [UserStore]
// with a database-backed implementation for production.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class AuthError implements Exception {
  final String code;
  final String message;
  AuthError(this.code, this.message);
  @override
  String toString() => 'AuthError($code): $message';
}

/// PBKDF2-HMAC-SHA256 password hash, base64-encoded as
/// `pbkdf2$<iterations>$<saltB64>$<hashB64>`.
class PasswordHasher {
  final int iterations;
  final int saltBytes;
  final int hashBytes;
  final Random _rng;

  PasswordHasher({
    this.iterations = 120000,
    this.saltBytes = 16,
    this.hashBytes = 32,
    Random? rng,
  }) : _rng = rng ?? Random.secure();

  String hash(String password) {
    final salt = Uint8List(saltBytes);
    for (var i = 0; i < saltBytes; i++) {
      salt[i] = _rng.nextInt(256);
    }
    final h = _pbkdf2(utf8.encode(password), salt, iterations, hashBytes);
    return 'pbkdf2\$$iterations\$${base64Url.encode(salt)}\$${base64Url.encode(h)}';
  }

  bool verify(String password, String encoded) {
    final parts = encoded.split(r'$');
    if (parts.length != 4 || parts[0] != 'pbkdf2') return false;
    final iter = int.tryParse(parts[1]);
    if (iter == null) return false;
    final salt = base64Url.decode(parts[2]);
    final expected = base64Url.decode(parts[3]);
    final got = _pbkdf2(utf8.encode(password), salt, iter, expected.length);
    return _ctEq(got, expected);
  }
}

Uint8List _pbkdf2(List<int> password, List<int> salt, int iter, int dkLen) {
  final hmac = Hmac(sha256, password);
  final blocks = (dkLen + 31) ~/ 32;
  final out = Uint8List(blocks * 32);
  for (var i = 1; i <= blocks; i++) {
    final block = Uint8List(salt.length + 4)
      ..setRange(0, salt.length, salt)
      ..[salt.length] = (i >> 24) & 0xff
      ..[salt.length + 1] = (i >> 16) & 0xff
      ..[salt.length + 2] = (i >> 8) & 0xff
      ..[salt.length + 3] = i & 0xff;
    var u = Uint8List.fromList(hmac.convert(block).bytes);
    final t = Uint8List.fromList(u);
    for (var j = 1; j < iter; j++) {
      u = Uint8List.fromList(hmac.convert(u).bytes);
      for (var k = 0; k < t.length; k++) {
        t[k] ^= u[k];
      }
    }
    out.setRange((i - 1) * 32, i * 32, t);
  }
  return Uint8List.sublistView(out, 0, dkLen);
}

bool _ctEq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// Minimal HS256 JWT (no library dep). Claims: `sub` (uid), `iat`, `exp`.
class JwtCodec {
  final List<int> _key;
  final Duration ttl;

  JwtCodec({required String secret, this.ttl = const Duration(hours: 12)})
      : _key = utf8.encode(secret);

  String mint(String uid, {Duration? overrideTtl}) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final exp = now + (overrideTtl ?? ttl).inSeconds;
    final header =
        _b64u(utf8.encode(jsonEncode({'alg': 'HS256', 'typ': 'JWT'})));
    final payload =
        _b64u(utf8.encode(jsonEncode({'sub': uid, 'iat': now, 'exp': exp})));
    final signingInput = '$header.$payload';
    final sig =
        _b64u(Hmac(sha256, _key).convert(utf8.encode(signingInput)).bytes);
    return '$signingInput.$sig';
  }

  /// Returns the `sub` claim on success, throws [AuthError] otherwise.
  String verify(String token) {
    final parts = token.split('.');
    if (parts.length != 3) throw AuthError('badToken', 'malformed');
    final signingInput = '${parts[0]}.${parts[1]}';
    final expected =
        _b64u(Hmac(sha256, _key).convert(utf8.encode(signingInput)).bytes);
    if (!_ctEq(utf8.encode(expected), utf8.encode(parts[2]))) {
      throw AuthError('badSignature', 'signature mismatch');
    }
    final Map<String, Object?> claims;
    try {
      claims = jsonDecode(utf8.decode(_b64uDecode(parts[1])))
          as Map<String, Object?>;
    } catch (_) {
      throw AuthError('badToken', 'payload not JSON');
    }
    final exp = claims['exp'];
    if (exp is! int) throw AuthError('badToken', 'missing exp');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (now >= exp) throw AuthError('expired', 'token expired');
    final sub = claims['sub'];
    if (sub is! String || sub.isEmpty) {
      throw AuthError('badToken', 'missing sub');
    }
    return sub;
  }
}

String _b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

List<int> _b64uDecode(String s) {
  final pad = (4 - s.length % 4) % 4;
  return base64Url.decode(s + ('=' * pad));
}

class User {
  final String uid;
  final String passwordHash;
  final DateTime createdAt;
  User(this.uid, this.passwordHash, this.createdAt);
}

/// Process-local user store. Thread-safe by virtue of Dart's single-
/// isolate event loop on the main isolate (auth lives there, not in
/// session shards).
class UserStore {
  final Map<String, User> _users = {};
  final PasswordHasher _hasher;

  UserStore({PasswordHasher? hasher}) : _hasher = hasher ?? PasswordHasher();

  int get count => _users.length;

  bool exists(String uid) => _users.containsKey(uid);

  User register(String uid, String password) {
    if (_users.containsKey(uid)) {
      throw AuthError('userExists', 'user already registered');
    }
    final user = User(uid, _hasher.hash(password), DateTime.now());
    _users[uid] = user;
    return user;
  }

  User login(String uid, String password) {
    final u = _users[uid];
    if (u == null) throw AuthError('invalidCredentials', 'invalid credentials');
    if (!_hasher.verify(password, u.passwordHash)) {
      throw AuthError('invalidCredentials', 'invalid credentials');
    }
    return u;
  }
}

/// Bundle held by the SFU server.
class AuthService {
  final UserStore users;
  final JwtCodec jwt;
  AuthService({UserStore? users, required this.jwt})
      : users = users ?? UserStore();

  factory AuthService.devRandomSecret(
      {Duration ttl = const Duration(hours: 12)}) {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return AuthService(
        jwt: JwtCodec(secret: base64Url.encode(bytes), ttl: ttl));
  }
}

/// Validation rules for the public auth endpoints.
class AuthValidators {
  static const int minUidLen = 3;
  static const int maxUidLen = 32;
  static const int minPasswordLen = 6;
  static const int maxPasswordLen = 256;
  static final RegExp _uidPattern = RegExp(r'^[a-zA-Z0-9._\-]+$');

  static void validateUid(String? uid) {
    if (uid == null || uid.length < minUidLen || uid.length > maxUidLen) {
      throw AuthError('invalidUid', 'uid length must be $minUidLen-$maxUidLen');
    }
    if (!_uidPattern.hasMatch(uid)) {
      throw AuthError('invalidUid', 'uid contains invalid characters');
    }
  }

  static void validatePassword(String? password) {
    if (password == null ||
        password.length < minPasswordLen ||
        password.length > maxPasswordLen) {
      throw AuthError('invalidPassword',
          'password length must be $minPasswordLen-$maxPasswordLen');
    }
  }
}
