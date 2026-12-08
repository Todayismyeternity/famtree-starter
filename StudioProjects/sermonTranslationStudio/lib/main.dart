import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import 'config/sermoBrand.dart';
import 'features/home/dashboardScreen.dart';
import 'features/listener/listenerScreen.dart';
import 'features/listener/projectionScreen.dart';
import 'features/account/signInScreen.dart';
import 'services/channelApi.dart';
import 'services/appearancePreferences.dart';
import 'services/studioPasswordClient.dart';
import 'services/listenerLink.dart';
import 'widgets/appTheme.dart';
import 'widgets/commonWidgets.dart';
import 'services/listenerExitStub.dart'
    if (dart.library.html) 'services/listenerExitWeb.dart' as listenerExit;

void main() {
  final channelId = listenerChannelFromUri(Uri.base);
  WidgetsFlutterBinding.ensureInitialized();
  // The web inspector's structured error renderer can itself throw during
  // hot restart. Print the original exception without serializing widget trees.
  // This is debug-web only; never silence framework errors in production.
  if (kDebugMode && kIsWeb) {
    FlutterError.onError = (details) {
      String message;
      try {
        message = details.exceptionAsString();
      } catch (_) {
        message = 'Exception text unavailable (${details.exception.runtimeType})';
      }
      debugPrint('[sermo-framework-error] ${details.library ?? 'framework'}: $message');
      final stack = details.stack;
      if (stack != null) debugPrint(stack.toString());
    };
  }
  runApp(SermonTranslationApp(listenerChannelId: channelId, projection: isProjectionUri(Uri.base)));
}

class SermonTranslationApp extends StatefulWidget {
  const SermonTranslationApp({super.key, this.listenerChannelId, this.projection = false});
  final bool projection;
  final String? listenerChannelId;

  @override
  State<SermonTranslationApp> createState() => _SermonTranslationAppState();
}

class _SermonTranslationAppState extends State<SermonTranslationApp> {
  late final ChannelApi api = ChannelApi();
  final navigatorKey = GlobalKey<NavigatorState>();
  final dashboardKey = GlobalKey<DashboardScreenState>();
  late String? listenerChannelId = widget.listenerChannelId;
  ThemeMode appearanceMode = AppearancePreferences.load();
  bool leavingListener = false;
  bool entered = false;
  bool signOutWarning = false;
  StudioPasswordChangeOutcome? passwordOutcome;

  void changeAppearance(ThemeMode mode) {
    if (appearanceMode == mode) return;
    AppearancePreferences.save(mode);
    setState(() => appearanceMode = mode);
  }

  Future<bool> signIn({required String email, required String password}) async {
    final authorized = await api.login(email: email, password: password);
    if (authorized && mounted) setState(() { entered = true; passwordOutcome = null; });
    return authorized;
  }

  Future<bool> signUp({required String displayName,
      required String email, required String password}) async {
    final authorized = await api.signup(displayName: displayName, email: email, password: password);
    if (authorized && mounted) setState(() { entered = true; passwordOutcome = null; });
    return authorized;
  }

  Future<void> signOut() async {
    try { await api.signOut(); }
    catch (_) {
      // Local session is cleared even if Studio cannot confirm remote revocation.
      if (mounted) setState(() => signOutWarning = true);
    }
    if (mounted) setState(() => entered = false);
  }

  void passwordSessionEnded(StudioPasswordChangeOutcome result) {
    if (!mounted) return;
    // ChannelApi has already erased the revoked/uncertain session. Do not call
    // normal signOut (which would attempt another Studio authentication action).
    navigatorKey.currentState?.popUntil((route) => route.isFirst);
    setState(() { entered = false; signOutWarning = false; passwordOutcome = result; });
  }

  void goHome() {
    if (listenerChannelId != null) { goToSpeakerSignIn(); return; }
    navigatorKey.currentState?.popUntil((route) => route.isFirst);
    if (entered && api.hasStudioSession) {
      dashboardKey.currentState?.selectPage(DashboardPage.home);
    } else if (entered) {
      signOut();
    }
  }

  Future<void> goToSpeakerSignIn() async {
    if (leavingListener) return;
    leavingListener = true;
    // A listener always exits through sign-in, even if opened from a legacy
    // speaker/test route. Do not reuse an authenticated workspace.
    if (entered || api.hasStudioSession || api.accessToken != null) await signOut();
    if (!mounted) return;
    if (listenerExit.leaveListenerUrl(listenerBaseUri(Uri.base))) return;
    navigatorKey.currentState?.popUntil((route) => route.isFirst);
    setState(() { listenerChannelId = null; entered = false; leavingListener = false; });
  }

  @override
  void dispose() {
    api.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final channelId = listenerChannelId;
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: SermoBrand.browserTitle,
      theme: makeStudioTheme(brightness: Brightness.light),
      darkTheme: makeStudioTheme(brightness: Brightness.dark),
      themeMode: appearanceMode,
      themeAnimationDuration: Duration.zero,
      debugShowCheckedModeBanner: false,
      builder: (context, child) => SermoNavigation(onHome: goHome, onSpeakerSignIn: goToSpeakerSignIn,
        appearanceMode: appearanceMode, onAppearanceChanged: changeAppearance,
        child: Column(children: [
        if (signOutWarning) Material(child: MaterialBanner(content: const Text('Signed out locally. Studio could not confirm remote session revocation.'),
          actions: [TextButton(onPressed: () => setState(() => signOutWarning = false), child: const Text('Dismiss'))])),
        if (!entered && channelId == null && passwordOutcome != null)
          Material(child: MaterialBanner(content: Text(passwordOutcome!.notice),
            actions: [TextButton(onPressed: () => setState(() => passwordOutcome = null), child: const Text('Dismiss'))])),
        Expanded(child: child ?? const SizedBox.shrink()),
      ])),
      home: channelId != null && channelId.isNotEmpty
          ? (widget.projection
              ? ProjectionScreen(channelId: channelId, api: api)
              : ListenerScreen(channelId: channelId, api: api))
          : entered
              ? DashboardScreen(key: dashboardKey, api: api, onSignOut: signOut, onPasswordSessionEnded: passwordSessionEnded)
              : SignInScreen(onSignIn: signIn, onSignUp: signUp),
    );
  }
}
