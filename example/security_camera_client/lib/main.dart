import 'package:flutter/material.dart';

import 'src/app_settings.dart';
import 'screens/broadcast_screen.dart';
import 'screens/settings_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = AppSettings();
  await settings.load();
  runApp(SecurityCameraApp(settings: settings));
}

class SecurityCameraApp extends StatelessWidget {
  const SecurityCameraApp({super.key, required this.settings});
  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: settings,
      builder: (_, _) => MaterialApp(
        title: 'Security Camera',
        theme: ThemeData.dark(useMaterial3: true).copyWith(
          colorScheme: ColorScheme.fromSeed(
            seedColor: Colors.redAccent,
            brightness: Brightness.dark,
          ),
        ),
        home: settings.isConfigured
            ? BroadcastScreen(settings: settings)
            : SettingsScreen(settings: settings),
      ),
    );
  }
}
