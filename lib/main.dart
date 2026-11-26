import 'package:cupertino_ui/cupertino_ui.dart' show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart' show GlobalWidgetsLocalizations;
import 'package:material_ui/material_ui.dart';

import 'models/pairing_config.dart';
import 'services/app_controller.dart';
import 'ui/screens/android_gateway_screen.dart';
import 'ui/screens/ios_home_screen.dart';
import 'ui/screens/onboarding_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const PhoneBridgeApp());
}

class PhoneBridgeApp extends StatefulWidget {
  final AppController? controller;

  const PhoneBridgeApp({super.key, this.controller});

  @override
  State<PhoneBridgeApp> createState() => _PhoneBridgeAppState();
}

class _PhoneBridgeAppState extends State<PhoneBridgeApp> with WidgetsBindingObserver {
  late final AppController _controller;
  late final bool _ownsController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsController = widget.controller == null;
    _controller = widget.controller ?? AppController();
    _controller.init();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _controller.onAppLifecycleChanged(true);
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      _controller.onAppLifecycleChanged(false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        return MaterialApp(
          title: 'PhoneBridge',
          debugShowCheckedModeBanner: false,
          locale: const Locale('fa', 'IR'),
          supportedLocales: const [
            Locale('fa', 'IR'),
            Locale('en', 'US'),
          ],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          themeMode: ThemeMode.system,
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF2563EB),
              brightness: Brightness.light,
            ),
          ),
          darkTheme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF3B82F6),
              brightness: Brightness.dark,
            ),
          ),
          home: !_controller.initialized
              ? const Scaffold(
                  body: Center(child: CircularProgressIndicator()),
                )
              : switch (_controller.role) {
                  DeviceRole.unset => OnboardingScreen(controller: _controller),
                  DeviceRole.androidGateway => AndroidGatewayScreen(controller: _controller),
                  DeviceRole.iosRemote => IosHomeScreen(controller: _controller),
                },
        );
      },
    );
  }
}
