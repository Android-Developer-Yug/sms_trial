import 'package:flutter/material.dart';

import 'screens/home_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SmsTrialApp());
}

/// Root widget: Material 3, light/dark (follows the system, user can override).
class SmsTrialApp extends StatefulWidget {
  const SmsTrialApp({super.key});

  @override
  State<SmsTrialApp> createState() => _SmsTrialAppState();
}

class _SmsTrialAppState extends State<SmsTrialApp> {
  ThemeMode _mode = ThemeMode.system;

  static const Color _seed = Color(0xFF1565C0);

  ThemeData _theme(Brightness b) => ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: _seed, brightness: b),
        cardTheme: const CardThemeData(elevation: 0.5),
        inputDecorationTheme: const InputDecorationTheme(isDense: true),
      );

  void _toggle(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    setState(() => _mode = isDark ? ThemeMode.light : ThemeMode.dark);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'VaniBlast Pro',
      debugShowCheckedModeBanner: false,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      themeMode: _mode,
      home: Builder(
        builder: (ctx) => HomeScreen(themeMode: _mode, onToggleTheme: () => _toggle(ctx)),
      ),
    );
  }
}
