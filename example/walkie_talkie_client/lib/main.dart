// Walkie-talkie demo app — minimal multi-platform front end for the
// ion-style SFU running with `walkieAuth` enabled.

import 'package:flutter/material.dart';

import 'screens/auth_screen.dart';
import 'screens/channel_list_screen.dart';
import 'src/app_session.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final session = AppSession();
  await session.load();
  runApp(WalkieApp(session: session));
}

class WalkieApp extends StatelessWidget {
  final AppSession session;
  const WalkieApp({super.key, required this.session});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Walkie-Talkie',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepOrange),
        useMaterial3: true,
      ),
      home: AnimatedBuilder(
        animation: session,
        builder: (_, _) => session.isAuthenticated
            ? ChannelListScreen(session: session)
            : AuthScreen(session: session),
      ),
    );
  }
}
