// Unit tests for the walkie-talkie auth module.

import 'package:pure_dart_webrtc_ion_style_sfu/src/auth.dart';
import 'package:test/test.dart';

void main() {
  group('PasswordHasher', () {
    // Use very low iterations so the test suite stays fast. Production
    // callers should keep the default (120k).
    final hasher = PasswordHasher(iterations: 1000);

    test('verifies a correct password', () {
      final h = hasher.hash('hunter2');
      expect(hasher.verify('hunter2', h), isTrue);
    });

    test('rejects a wrong password', () {
      final h = hasher.hash('hunter2');
      expect(hasher.verify('hunter3', h), isFalse);
    });

    test('produces unique hashes for the same password (random salt)', () {
      final a = hasher.hash('same');
      final b = hasher.hash('same');
      expect(a, isNot(equals(b)));
      expect(hasher.verify('same', a), isTrue);
      expect(hasher.verify('same', b), isTrue);
    });

    test('rejects malformed encoded hash', () {
      expect(hasher.verify('whatever', 'not-a-hash'), isFalse);
      expect(hasher.verify('whatever', r'pbkdf2$abc$xx$yy'), isFalse);
    });
  });

  group('JwtCodec', () {
    final jwt = JwtCodec(secret: 'test-secret-key');

    test('round-trips a uid', () {
      final t = jwt.mint('alice');
      expect(jwt.verify(t), equals('alice'));
    });

    test('rejects a tampered signature', () {
      final t = jwt.mint('alice');
      final parts = t.split('.');
      final bad = '${parts[0]}.${parts[1]}.${'A' * parts[2].length}';
      expect(() => jwt.verify(bad), throwsA(isA<AuthError>()));
    });

    test('rejects a malformed token', () {
      expect(() => jwt.verify('not.a.jwt.extra'), throwsA(isA<AuthError>()));
      expect(() => jwt.verify('one.two'), throwsA(isA<AuthError>()));
    });

    test('rejects a token signed with a different secret', () {
      final other = JwtCodec(secret: 'other-secret');
      final t = other.mint('alice');
      expect(() => jwt.verify(t), throwsA(isA<AuthError>()));
    });

    test('rejects expired tokens', () {
      final t = jwt.mint('alice', overrideTtl: const Duration(seconds: -1));
      expect(
        () => jwt.verify(t),
        throwsA(predicate((e) => e is AuthError && e.code == 'expired')),
      );
    });
  });

  group('UserStore', () {
    test('register + login happy path', () {
      final s = UserStore(hasher: PasswordHasher(iterations: 1000));
      s.register('alice', 'password1');
      final u = s.login('alice', 'password1');
      expect(u.uid, equals('alice'));
    });

    test('duplicate registration throws userExists', () {
      final s = UserStore(hasher: PasswordHasher(iterations: 1000));
      s.register('alice', 'password1');
      expect(
        () => s.register('alice', 'password1'),
        throwsA(predicate((e) => e is AuthError && e.code == 'userExists')),
      );
    });

    test('login with wrong password throws invalidCredentials', () {
      final s = UserStore(hasher: PasswordHasher(iterations: 1000));
      s.register('alice', 'password1');
      expect(
        () => s.login('alice', 'wrong'),
        throwsA(
            predicate((e) => e is AuthError && e.code == 'invalidCredentials')),
      );
    });

    test('login for unknown user throws invalidCredentials', () {
      final s = UserStore(hasher: PasswordHasher(iterations: 1000));
      expect(
        () => s.login('ghost', 'password1'),
        throwsA(
            predicate((e) => e is AuthError && e.code == 'invalidCredentials')),
      );
    });
  });

  group('AuthValidators', () {
    test('rejects short / long / bad-char uids', () {
      expect(() => AuthValidators.validateUid(null), throwsA(isA<AuthError>()));
      expect(() => AuthValidators.validateUid('ab'), throwsA(isA<AuthError>()));
      expect(() => AuthValidators.validateUid('x' * 33),
          throwsA(isA<AuthError>()));
      expect(() => AuthValidators.validateUid('has space'),
          throwsA(isA<AuthError>()));
      expect(() => AuthValidators.validateUid('inv@lid'),
          throwsA(isA<AuthError>()));
    });

    test('accepts valid uids', () {
      AuthValidators.validateUid('alice');
      AuthValidators.validateUid('Alice.1_2-3');
    });

    test('rejects short / long passwords', () {
      expect(() => AuthValidators.validatePassword(null),
          throwsA(isA<AuthError>()));
      expect(() => AuthValidators.validatePassword('abc'),
          throwsA(isA<AuthError>()));
      expect(() => AuthValidators.validatePassword('x' * 257),
          throwsA(isA<AuthError>()));
    });
  });
}
