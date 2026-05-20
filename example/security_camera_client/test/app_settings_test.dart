import 'package:flutter_test/flutter_test.dart';
import 'package:security_camera_client/src/app_settings.dart';

void main() {
  group('AppSettings.whipUri', () {
    AppSettings make(String url, String name) {
      final s = AppSettings()
        ..serverUrl = url
        ..cameraName = name;
      return s;
    }

    test('appends /whip and ?name', () {
      final u = make('http://10.0.0.5:8080', 'lobby').whipUri;
      expect(u.scheme, 'http');
      expect(u.host, '10.0.0.5');
      expect(u.port, 8080);
      expect(u.path, '/whip');
      expect(u.queryParameters['name'], 'lobby');
    });

    test('preserves trailing slash', () {
      final u = make('http://example.test/', 'cam').whipUri;
      expect(u.path, '/whip');
    });

    test('preserves https + path prefix', () {
      final u = make('https://ops.example/ingest', 'gate-1').whipUri;
      expect(u.toString(), 'https://ops.example/ingest/whip?name=gate-1');
    });
  });

  group('AppSettings.isConfigured', () {
    test('false for empty', () {
      expect(AppSettings().isConfigured, isFalse);
    });
    test('false for non-http', () {
      final s = AppSettings()..serverUrl = 'ftp://foo';
      expect(s.isConfigured, isFalse);
    });
    test('true for http url', () {
      final s = AppSettings()..serverUrl = 'http://10.0.0.5:8080';
      expect(s.isConfigured, isTrue);
    });
  });
}
