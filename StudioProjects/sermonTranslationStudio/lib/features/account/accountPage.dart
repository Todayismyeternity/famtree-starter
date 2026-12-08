import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/channelModel.dart';
import '../../services/channelApi.dart';
import '../../services/micBridge.dart';
import '../../services/recordingPreferences.dart';
import '../../services/studioPasswordClient.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';
import 'accountUsagePanel.dart';
import 'paymentPreflightPanel.dart';

class AccountPage extends StatefulWidget {
  const AccountPage({super.key, required this.api, this.onPasswordSessionEnded});
  final ChannelApi api;
  final ValueChanged<StudioPasswordChangeOutcome>? onPasswordSessionEnded;
  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  late RecordingPreferences preferences;
  Map<String, String> microphones = {};
  bool loading = false;
  String? deviceNotice;
  String? savedNotice;

  @override
  void initState() {
    super.initState();
    preferences = RecordingPreferences.load(widget.api.studioEmail);
    loadMicrophones();
  }

  Future<void> loadMicrophones({bool requestAccess = false}) async {
    if (loading) return;
    setState(() { loading = true; deviceNotice = null; });
    try {
      final inputs = await MicBridge.inputs(requestAccess: requestAccess);
      if (mounted) setState(() => microphones = inputs);
    } catch (_) {
      if (mounted) setState(() => deviceNotice = 'Microphones could not be listed. Allow microphone access and try again.');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void save(RecordingPreferences next) {
    final persisted = next.save(widget.api.studioEmail);
    setState(() {
      preferences = next;
      savedNotice = persisted ? 'Saved on this device.' : 'Saved for this session only.';
    });
  }

  Future<void> changePassword() async {
    final onSessionEnded = widget.onPasswordSessionEnded;
    final result = await showDialog<StudioPasswordChangeOutcome>(context: context, barrierDismissible: false,
      builder: (_) => _PasswordDialog(api: widget.api));
    if (result != null) onSessionEnded?.call(result);
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.api.speakerName?.trim();
    final email = widget.api.studioEmail?.trim();
    final savedMic = preferences.microphone;
    final micAvailable = savedMic.isEmpty || microphones.containsKey(savedMic);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SanctuaryHero(eyebrow: 'Your workspace', title: 'Account',
        subtitle: 'Your profile, password, recording preferences and credits.', icon: Icons.account_circle_outlined),
      const SizedBox(height: 16),
      const AppearanceSettingsPanel(),
      const SizedBox(height: 16),
      StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SanctuaryEyebrow('Personal profile', color: context.studioColors.mint),
        const SizedBox(height: 14),
        Row(children: [
          CircleAvatar(radius: 24, backgroundColor: context.studioColors.elevated,
            child: Icon(Icons.person_outline_rounded, color: context.studioColors.gold)),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name == null || name.isEmpty ? 'Speaker' : name, style: context.sermoType.title),
            if (email != null && email.isNotEmpty) SelectableText(email, style: _detailStyle(context)),
          ])),
        ]),
      ])),
      const SizedBox(height: 15),
      StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SanctuaryEyebrow('Password', color: context.studioColors.mint),
        const SizedBox(height: 12),
        Text('Change your account password.', style: _detailStyle(context)),
        const SizedBox(height: 10),
        OutlinedButton.icon(key: const Key('accountChangePassword'),
          onPressed: widget.api.hasStudioSession && widget.onPasswordSessionEnded != null ? changePassword : null,
          icon: const Icon(Icons.lock_outline), label: const Text('Change password')),
      ])),
      const SizedBox(height: 15),
      StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SanctuaryEyebrow('Recording preferences', color: context.studioColors.mint),
        const SizedBox(height: 14),
        DropdownButtonFormField<String>(key: ValueKey('language-${preferences.language}'),
          initialValue: preferences.language, isExpanded: true,
          decoration: const InputDecoration(labelText: 'Default spoken language', prefixIcon: Icon(Icons.translate)),
          items: [for (final code in languageLabels.keys) DropdownMenuItem(value: code, child: Text(languageName(code)))],
          onChanged: (code) { if (code != null) save(RecordingPreferences(language: code, microphone: savedMic, reduceNoise: preferences.reduceNoise)); }),
        const SizedBox(height: 14),
        DropdownButtonFormField<String>(key: ValueKey('account-mic-$savedMic-$micAvailable'),
          initialValue: micAvailable ? savedMic : '', isExpanded: true,
          decoration: const InputDecoration(labelText: 'Preferred microphone', prefixIcon: Icon(Icons.mic_none)),
          items: [const DropdownMenuItem(value: '', child: Text('System default')),
            for (final entry in microphones.entries) if (entry.key.isNotEmpty)
              DropdownMenuItem(value: entry.key, child: Text(entry.value.isEmpty ? 'Microphone' : entry.value, overflow: TextOverflow.ellipsis))],
          onChanged: loading ? null : (value) { if (value != null) save(RecordingPreferences(language: preferences.language, microphone: value, reduceNoise: preferences.reduceNoise)); }),
        if (!micAvailable) Text('Preferred microphone is unavailable. System default will be used until it is connected.', style: _detailStyle(context)),
        Align(alignment: Alignment.centerLeft, child: TextButton.icon(
          onPressed: loading ? null : () => loadMicrophones(requestAccess: true),
          icon: const Icon(Icons.refresh), label: Text(loading ? 'Checking microphones…' : 'Refresh microphones'))),
        if (deviceNotice != null) Text(deviceNotice!, style: _detailStyle(context)),
        SwitchListTile.adaptive(contentPadding: EdgeInsets.zero,
          title: const Text('Reduce room noise'), value: preferences.reduceNoise,
          onChanged: (value) => save(RecordingPreferences(language: preferences.language, microphone: savedMic, reduceNoise: value))),
        Text(savedNotice ?? 'Preferences apply to new recordings on this device.', style: _detailStyle(context)),
      ])),
      const SizedBox(height: 15),
      AccountUsagePanel(api: widget.api),
      if (widget.api.isLocalFrontend && widget.api.hasStudioSession) ...[
        const SizedBox(height: 15),
        PaymentPreflightPanel(api: widget.api),
      ],
    ]);
  }
}

TextStyle _detailStyle(BuildContext context) => TextStyle(color: context.studioColors.muted, fontSize: 15, height: 1.5);

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.api});
  final ChannelApi api;
  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final current = TextEditingController();
  final next = TextEditingController();
  final confirm = TextEditingController();
  bool busy = false;
  final visible = <TextEditingController>{};
  String? error;
  @override
  void dispose() { current.dispose(); next.dispose(); confirm.dispose(); super.dispose(); }

  void clearPasswords() {
    current.clear(); next.clear(); confirm.clear(); visible.clear();
  }

  Future<void> submit() async {
    if (busy) return;
    final validation = StudioPasswordClient.validateNewPassword(current.text, next.text, confirm.text);
    if (validation != null) { setState(() => error = validation); return; }
    setState(() { busy = true; error = null; visible.clear(); });
    try {
      final result = await widget.api.changePassword(current.text, next.text);
      if (!mounted) return;
      clearPasswords();
      Navigator.of(context).pop(result);
    } on StudioPasswordException catch (exception) {
      if (mounted) setState(() { busy = false; error = exception.message; });
    } catch (_) {
      // Do not display arbitrary exception bodies (they may contain credentials).
      if (mounted) setState(() { busy = false; error = 'Could not complete the account operation.'; });
    }
  }

  Widget passwordField(TextEditingController controller, String label, String hint, String key) => TextField(
    key: Key(key), controller: controller, enabled: !busy, obscureText: !visible.contains(controller),
    autocorrect: false, enableSuggestions: false, autofillHints: [hint],
    decoration: InputDecoration(labelText: label, suffixIcon: IconButton(
      tooltip: visible.contains(controller) ? 'Hide $label' : 'Show $label',
      onPressed: busy ? null : () => setState(() {
        if (!visible.add(controller)) visible.remove(controller);
      }), icon: Icon(visible.contains(controller) ? Icons.visibility_off_outlined : Icons.visibility_outlined))));

  @override
  Widget build(BuildContext context) => PopScope(canPop: !busy, child: AlertDialog(
    title: const Text('Change password'),
    content: SingleChildScrollView(child: AutofillGroup(onDisposeAction: AutofillContextAction.cancel, child: Column(mainAxisSize: MainAxisSize.min, children: [
      passwordField(current, 'Current password', AutofillHints.password, 'currentPassword'), const SizedBox(height: 12),
      passwordField(next, 'New password', AutofillHints.newPassword, 'newPassword'), const SizedBox(height: 12),
      passwordField(confirm, 'Confirm new password', AutofillHints.newPassword, 'confirmPassword'),
      const SizedBox(height: 12), Text('Use at least 12 characters. A long passphrase is recommended. You will need to sign in again after changing your password.', style: _detailStyle(context)),
      if (error != null) ...[const SizedBox(height: 10), InfoBanner(error!, warning: true)],
    ]))),
    actions: [TextButton(onPressed: busy ? null : () { clearPasswords(); Navigator.of(context).pop(); }, child: const Text('Cancel')),
      FilledButton(onPressed: busy ? null : submit, child: Text(busy ? 'Changing…' : 'Change password'))],
  ));
}
