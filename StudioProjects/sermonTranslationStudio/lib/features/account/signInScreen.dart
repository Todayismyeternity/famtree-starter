import 'package:flutter/material.dart';

import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';
import '../../config/sermoBrand.dart';

typedef StudioSignIn = Future<bool> Function({required String email, required String password});
typedef StudioSignUp = Future<bool> Function({required String displayName,
    required String email, required String password});

/// The speaker uses Studio-managed tenant authentication. Listeners bypass it.
class SignInScreen extends StatefulWidget {
  const SignInScreen({super.key, required this.onSignIn, required this.onSignUp});

  final StudioSignIn onSignIn;
  final StudioSignUp onSignUp;

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  final email = TextEditingController();
  final password = TextEditingController();
  final displayName = TextEditingController();
  bool isSignUp = false;
  bool busy = false;
  String? error;
  String? notice;

  @override
  void dispose() {
    email.dispose();
    password.dispose();
    displayName.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (busy) return;
    final address = email.text.trim();
    if (address.isEmpty || password.text.isEmpty ||
        isSignUp && displayName.text.trim().isEmpty) {
      setState(() => error = 'Enter the required account information.');
      return;
    }
    setState(() { busy = true; error = null; notice = null; });
    try {
      final success = isSignUp
          ? await widget.onSignUp(displayName: displayName.text.trim(),
              email: address, password: password.text)
          : await widget.onSignIn(email: address, password: password.text);
      if (!mounted) return;
      if (!success) {
        setState(() => notice = isSignUp
            ? 'Check your email for account verification, then sign in.'
            : 'Studio did not issue a speaker session. Verify your email and try again.');
      }
    } catch (exception) {
      if (mounted) setState(() => error = exception.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 760;
    return Scaffold(body: SafeArea(child: Center(child: SingleChildScrollView(
      padding: EdgeInsets.all(narrow ? 22 : 35),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1080),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          ShellHeader(onHome: () {
            if (!busy) setState(() { isSignUp = false; error = null; notice = null; });
          }),
          const SizedBox(height: 38),
          Flex(direction: narrow ? Axis.vertical : Axis.horizontal,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(flex: narrow ? 0 : 6,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const SanctuaryHero(
                    eyebrow: 'Welcome to ${SermoBrand.name}',
                    title: SermoBrand.tagline,
                    subtitle: 'Share the spoken message through live captions and translation, so every listener can follow in their own language.',
                    icon: Icons.graphic_eq_rounded,
                  ),
                  const SizedBox(height: 23),
                  const Wrap(spacing: 15, runSpacing: 13, children: [
                    _Promise(Icons.mic_none_rounded, 'Live transcription'),
                    _Promise(Icons.translate_rounded, 'Multiple languages'),
                    _Promise(Icons.qr_code_2_rounded, 'No guest account'),
                  ]),
                ]),
              ),
              if (!narrow) const SizedBox(width: 30),
              if (narrow) const SizedBox(height: 25),
              Flexible(flex: narrow ? 0 : 5,
                child: StudioPanel(highlighted: true,
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    SanctuaryEyebrow('Speaker access', color: context.studioColors.mint),
                    const SizedBox(height: 9),
                    Text(isSignUp ? 'Create your account' : 'Welcome back', style: context.sermoType.heading),
                    const SizedBox(height: 13),
                    Text('Your speaker workspace is secured by IntegriByte Studio.',
                      style: TextStyle(color: context.studioColors.parchment, height: 1.6)),
                    const SizedBox(height: 18),
                    if (isSignUp) ...[
                      TextField(controller: displayName, enabled: !busy,
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(labelText: 'Name')),
                      const SizedBox(height: 12),
                    ],
                    TextField(key: const Key('studioEmail'), controller: email,
                      enabled: !busy, keyboardType: TextInputType.emailAddress,
                      autofillHints: const [AutofillHints.email],
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(labelText: 'Email')),
                    const SizedBox(height: 12),
                    TextField(key: const Key('studioPassword'), controller: password,
                      enabled: !busy, obscureText: true,
                      autofillHints: [isSignUp ? AutofillHints.newPassword : AutofillHints.password],
                      onSubmitted: (_) => submit(),
                      decoration: const InputDecoration(labelText: 'Password')),
                    if (error != null) ...[
                      const SizedBox(height: 12), InfoBanner(error!, warning: true),
                    ],
                    if (notice != null) ...[
                      const SizedBox(height: 12), InfoBanner(notice!),
                    ],
                    const SizedBox(height: 24),
                    FilledButton.icon(
                      key: const Key('studioAuthSubmit'),
                      onPressed: busy ? null : submit,
                      icon: const Icon(Icons.arrow_forward_rounded),
                      label: Text(busy ? 'Connecting…' : isSignUp ? 'Create account' : 'Sign in'),
                    ),
                    const SizedBox(height: 13),
                    TextButton(
                      key: const Key('studioAuthToggle'),
                      onPressed: busy ? null : () => setState(() {
                        isSignUp = !isSignUp; error = null; notice = null;
                      }),
                      child: Text(isSignUp ? 'Have an account? Sign in' : 'New here? Sign up'),
                    ),
                  ])),
              ),
            ],
          ),
        ]),
      ),
    ))));
  }
}

class _Promise extends StatelessWidget {
  const _Promise(this.icon, this.title);
  final IconData icon;
  final String title;

  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
    Icon(icon, size: 18, color: context.studioColors.mint),
    const SizedBox(width: 8),
    Text(title, style: TextStyle(color: context.studioColors.parchment, fontSize: 14)),
  ]);
}
