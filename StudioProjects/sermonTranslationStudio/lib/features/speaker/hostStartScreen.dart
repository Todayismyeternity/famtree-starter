import 'package:flutter/material.dart';

import '../../models/channelModel.dart';
import '../../services/channelApi.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import 'speakerScreen.dart';
import '../listener/listenerScreen.dart';
import '../../config/sermoBrand.dart';

class HostStartScreen extends StatefulWidget {
  const HostStartScreen({super.key, required this.api});
  final ChannelApi api;

  @override
  State<HostStartScreen> createState() => _HostStartScreenState();
}

class _HostStartScreenState extends State<HostStartScreen> {
  final displayName = TextEditingController();
  final email = TextEditingController();
  final password = TextEditingController();
  final joinChannel = TextEditingController();
  final title = TextEditingController(text: 'Abiding in Christ');
  final passage = TextEditingController(text: 'John 15:1–14');
  String sourceLanguage = 'en';
  String localRole = 'speaker';
  bool loginMode = false;
  bool busy = false;
  String? error;
  String? notice;
  String? backendStatus;

  @override
  void initState() {
    super.initState();
    if (widget.api.localTestProfilesEnabled) widget.api.selectLocalTestRole('speaker');
    checkBackend();
  }

  Future<void> checkBackend() async {
    try {
      final value = await widget.api.checkConnection();
      try {
        final fanout = await widget.api.checkWebSocket();
        if (mounted) setState(() => backendStatus =
            '${SermoBrand.name} HTTP + WebSocket connected · $fanout fan-out · '
            'local demo ${value['local_test_mode'] == true ? 'enabled' : 'DISABLED on backend'}');
      } catch (socketError) {
        if (mounted) setState(() => backendStatus =
            'HTTP health passed, but the WebSocket test failed: $socketError');
      }
    } catch (exception) {
      if (mounted) setState(() => backendStatus = exception.toString());
    }
  }

  @override
  void dispose() {
    displayName.dispose(); email.dispose(); password.dispose();
    title.dispose(); passage.dispose(); joinChannel.dispose();
    super.dispose();
  }

  Future<void> authenticate() async {
    setState(() { busy = true; error = null; notice = null; });
    try {
      final signedIn = loginMode
          ? await widget.api.login(email: email.text.trim(), password: password.text)
          : await widget.api.signup(displayName: displayName.text.trim(),
              email: email.text.trim(), password: password.text);
      password.clear();
      if (mounted) setState(() {
        if (!signedIn) notice = 'Studio received the account request. Check your email to verify your address, then sign in.';
      });
    } catch (exception) {
      if (mounted) setState(() => error = exception.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void chooseLocalRole(String role) {
    widget.api.selectLocalTestRole(role);
    setState(() { localRole = role; error = null; notice = null; });
  }

  void joinAsListener() {
    final raw = joinChannel.text.trim();
    final parsed = Uri.tryParse(raw);
    final channelId = parsed?.queryParameters['channel'] ?? raw;
    if (channelId.isEmpty || channelId.contains('/') || channelId.contains(' ')) {
      setState(() => error = 'Paste the listener link or enter a valid channel ID.');
      return;
    }
    Navigator.push(context, MaterialPageRoute<void>(builder: (_) =>
        ListenerScreen(channelId: channelId, api: widget.api)));
  }

  Future<void> createChannel() async {
    setState(() { busy = true; error = null; });
    try {
      final result = await widget.api.createChannel(
        title: title.text.trim(), passage: passage.text.trim(),
        speaker: widget.api.speakerName ?? '', sourceLanguage: sourceLanguage,
      );
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute<void>(builder: (_) =>
          SpeakerScreen(channel: result.channel, api: widget.api)));
    } catch (exception) {
      if (mounted) setState(() => error = exception.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isNarrow = MediaQuery.sizeOf(context).width < 840;
    final signedIn = widget.api.accessToken != null;
    final local = widget.api.localTestProfilesEnabled;
    return Scaffold(body: SafeArea(child: SingleChildScrollView(child: Center(
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1050),
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const ShellHeader(),
        const SizedBox(height: 38),
        Text('THE GOSPEL · EVERY LANGUAGE',
          style: TextStyle(fontSize: 14, color: context.studioColors.mint, fontWeight: FontWeight.bold, letterSpacing: 2)),
        const SizedBox(height: 14),
        Text(local ? (localRole == 'speaker' ? 'Start translating.' : 'Listen to a sermon.')
            : signedIn ? 'Open your sermon.' : 'Create your speaker account.',
          style: TextStyle(fontSize: isNarrow ? 31 : 44, fontWeight: FontWeight.w900)),
        const SizedBox(height: 8),
        Text('Listeners join free with a QR code, without registration. Each chooses their own language.',
          style: TextStyle(color: context.studioColors.muted)),
        const SizedBox(height: 26),
        if (backendStatus != null) ...[
          InfoBanner(backendStatus!, warning: !backendStatus!.startsWith('${SermoBrand.name} HTTP + WebSocket connected')),
          const SizedBox(height: 16),
        ],
        StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (local) ...[
            const SectionHeading('Local test profiles',
              subtitle: 'Hardcoded demo identities. No sign-in, Studio, or Firebase requests.'),
            const SizedBox(height: 12),
            Wrap(spacing: 10, runSpacing: 8, children: [
              FilledButton.tonalIcon(
                onPressed: busy ? null : () => chooseLocalRole('speaker'),
                icon: const Icon(Icons.mic_rounded),
                label: const Text('Test Speaker')),
              OutlinedButton.icon(
                onPressed: busy ? null : () => chooseLocalRole('listener'),
                icon: const Icon(Icons.headphones_rounded),
                label: const Text('Test Listener')),
            ]),
            const SizedBox(height: 12),
            Text(localRole == 'speaker'
                ? 'Speaker: ${LocalTestProfiles.speakerEmail}'
                : 'Listener: ${LocalTestProfiles.listenerEmail}',
              style: TextStyle(color: context.studioColors.muted)),
            const SizedBox(height: 20),
            if (localRole == 'listener') ...[
              const SectionHeading('Join a live channel',
                subtitle: 'Use the QR link from the speaker, or paste its channel ID.'),
              const SizedBox(height: 18),
              TextField(controller: joinChannel,
                decoration: const InputDecoration(labelText: 'Listener link or channel ID')),
              const SizedBox(height: 14),
              SizedBox(width: double.infinity, child: FilledButton.icon(
                onPressed: busy ? null : joinAsListener,
                icon: const Icon(Icons.play_arrow_rounded),
                label: const Text('Start listening'))),
            ] else ...[
              SectionHeading('Prepare a sermon',
                subtitle: 'Test speaker · ${LocalTestProfiles.speakerName}'),
              const SizedBox(height: 20),
              TextField(controller: title, decoration: const InputDecoration(labelText: 'Sermon title')),
              const SizedBox(height: 12),
              TextField(controller: passage, decoration: const InputDecoration(labelText: 'Scripture / reference')),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: sourceLanguage,
                decoration: const InputDecoration(labelText: 'Language being spoken'),
                items: languageLabels.keys.map((code) => DropdownMenuItem(
                  value: code, child: Text(languageName(code)))).toList(),
                onChanged: busy ? null : (code) => setState(() => sourceLanguage = code ?? 'en'),
              ),
              const SizedBox(height: 15),
              const InfoBanner('Listeners choose their own languages. Open a channel to test WebSocket captions and microphone streaming.'),
              const SizedBox(height: 16),
              SizedBox(width: double.infinity, child: FilledButton.icon(
                onPressed: busy ? null : createChannel,
                icon: const Icon(Icons.radio_rounded),
                label: Text(busy ? 'Opening…' : 'Open Channel'))),
            ],
          ] else if (!signedIn) ...[
            SectionHeading(loginMode ? 'Speaker sign-in' : 'Speaker sign-up',
              subtitle: 'IntegriByte Studio manages your speaker account and email verification.'),
            const SizedBox(height: 20),
            if (!loginMode) ...[
              TextField(controller: displayName, decoration: const InputDecoration(labelText: 'Name')),
              const SizedBox(height: 12),
            ],
            TextField(controller: email, keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: 'Email')),
            const SizedBox(height: 12),
            TextField(controller: password, obscureText: true,
              decoration: const InputDecoration(labelText: 'Password · 8 characters minimum')),
            const SizedBox(height: 16),
            SizedBox(width: double.infinity, child: FilledButton.icon(
              onPressed: busy ? null : authenticate,
              icon: const Icon(Icons.arrow_forward_rounded),
              label: Text(busy ? 'Please wait…' : loginMode ? 'Sign in' : 'Create account'),
            )),
            TextButton(onPressed: busy ? null : () => setState(() => loginMode = !loginMode),
              child: Text(loginMode ? 'Create a speaker account' : 'Already have an account? Sign in')),
          ] else ...[
            SectionHeading('Prepare a sermon', subtitle: 'Signed in as ${widget.api.speakerName ?? 'Speaker'}'),
            const SizedBox(height: 20),
            TextField(controller: title, decoration: const InputDecoration(labelText: 'Sermon title')),
            const SizedBox(height: 12),
            TextField(controller: passage, decoration: const InputDecoration(labelText: 'Scripture / reference')),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: sourceLanguage,
              decoration: const InputDecoration(labelText: 'Language being spoken'),
              items: languageLabels.keys.map((code) => DropdownMenuItem(
                value: code, child: Text(languageName(code)))).toList(),
              onChanged: busy ? null : (code) => setState(() => sourceLanguage = code ?? 'en'),
            ),
            const SizedBox(height: 15),
            const InfoBanner('The speaker controls the source language only. Listeners choose translations independently.'),
            const SizedBox(height: 16),
            SizedBox(width: double.infinity, child: FilledButton.icon(
              onPressed: busy ? null : createChannel,
              icon: const Icon(Icons.radio_rounded),
              label: Text(busy ? 'Opening…' : 'Open Channel'),
            )),
          ],
          if (notice != null) ...[
            const SizedBox(height: 12), InfoBanner(notice!),
          ],
          if (error != null) ...[
            const SizedBox(height: 12), InfoBanner(error!, warning: true),
          ],
        ])),
        const SizedBox(height: 24),
        InfoBanner(local
          ? 'LOCAL DEMO ONLY: Speaker and listener profiles are hardcoded test identities. '
            'The backend must have SERMON_LOCAL_TEST_MODE=true. Do not enable this mode publicly.'
          : 'Studio verifies speaker identity. QR listeners do not need accounts.'),
      ])),
    )))));
  }
}
