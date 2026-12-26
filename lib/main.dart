import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'services/itell_controller.dart';
import 'ui/screens/pairing_screen.dart';
import 'ui/screens/home_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ItellIosApp());
}

class ItellIosApp extends StatefulWidget {
  const ItellIosApp({super.key});

  @override
  State<ItellIosApp> createState() => _ItellIosAppState();
}

class _ItellIosAppState extends State<ItellIosApp> {
  late final ItellController controller;

  @override
  void initState() {
    super.initState();
    controller = ItellController()..init();
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // MaterialApp is built once; only the screen below it listens to the controller.
    return MaterialApp(
      title: 'iTell iOS',
      debugShowCheckedModeBanner: false,
      locale: const Locale('fa', 'IR'),
      supportedLocales: const [Locale('fa', 'IR'), Locale('en', 'US')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      themeMode: ThemeMode.system,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0F766E),
          brightness: Brightness.light,
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF14B8A6),
          brightness: Brightness.dark,
        ),
      ),
      home: _Root(controller: controller),
    );
  }
}

class _Root extends StatelessWidget {
  final ItellController controller;

  const _Root({required this.controller});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        return controller.paired
            ? HomeScreen(controller: controller)
            : PairingScreen(controller: controller);
      },
    );
  }
}
