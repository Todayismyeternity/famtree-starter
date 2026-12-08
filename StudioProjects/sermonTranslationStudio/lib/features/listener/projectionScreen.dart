import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/channelModel.dart';
import '../../services/channelApi.dart';
import '../../services/channelController.dart';
import '../../services/projectionCaptionText.dart';
import '../../services/projectionWindowStub.dart'
    if (dart.library.html) '../../services/projectionWindowWeb.dart' as projectionWindow;

/// Public read-only projection of the existing listener stream. No microphone,
/// speaker authentication, new channel, or separate transcription session.
class ProjectionScreen extends StatefulWidget {
  const ProjectionScreen({super.key, required this.channelId, required this.api});
  final String channelId;
  final ChannelApi api;

  @override
  State<ProjectionScreen> createState() => _ProjectionScreenState();
}

class _ProjectionScreenState extends State<ProjectionScreen> {
  late final ChannelController controller;
  String? selectedLanguage;
  bool presenting = false;
  bool dark = true;
  double size = 1;

  @override
  void initState() {
    super.initState();
    controller = ChannelController(widget.api, widget.channelId);
    controller.selectedLanguage = 'en';
    controller.addListener(_updated);
    controller.start();
  }

  void _updated() {
    if (!mounted) return;
    final channel = controller.channel;
    if (selectedLanguage == null && channel != null) {
      selectedLanguage = languageLabels.containsKey(channel.sourceLanguage) ? channel.sourceLanguage : 'en';
      // Initial REST snapshot precedes the WebSocket hello.
      if (controller.connected) {
        controller.setLanguage(selectedLanguage!);
      } else {
        controller.selectedLanguage = selectedLanguage!;
      }
    }
    setState(() {});
  }

  void _present() {
    setState(() => presenting = true);
    projectionWindow.enterProjectionFullscreen();
  }

  void _showControls() {
    if (!presenting) return;
    setState(() => presenting = false);
    projectionWindow.exitProjectionFullscreen();
  }

  @override
  void dispose() {
    controller.removeListener(_updated);
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final channel = controller.channel;
    final language = selectedLanguage ?? 'en';
    final original = language == channel?.sourceLanguage;
    final ended = channel?.status == 'ended';
    final foreground = dark ? Colors.white : const Color(0xFF151515);
    final background = dark ? const Color(0xFF090909) : Colors.white;
    final captions = channel == null ? '' : projectionCaptionText(channel, language,
      partialText: controller.partialText);
    final message = controller.channelUnavailable ? 'Recording unavailable.'
      : ended ? 'Recording ended.'
      : !controller.connected ? 'Connecting to the recording…'
      : !original && channel?.translationEnabled == false ? 'Translation unavailable.'
      : !original && controller.listenerTranslationError != null ? 'Translation temporarily unavailable.'
      : captions.isEmpty ? (original ? 'Waiting for the speaker…' : 'Waiting for ${languageName(language)} captions…')
      : captions;
    final codes = languageLabels.keys.where((code) => channel?.translationEnabled != false || code == channel?.sourceLanguage).toList();
    return CallbackShortcuts(bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): _showControls,
    }, child: Focus(autofocus: true, child: Scaffold(backgroundColor: background,
      body: SafeArea(child: Column(children: [
        if (!presenting) ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .5),
          child: SingleChildScrollView(child: Material(color: Theme.of(context).colorScheme.surface,
          child: Padding(padding: const EdgeInsets.all(14), child: Wrap(
            alignment: WrapAlignment.center, crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 20, runSpacing: 10, children: [
              const Text('Projection settings', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
              if (channel != null) DropdownButton<String>(
                value: codes.contains(language) ? language : null,
                hint: const Text('Select language'),
                items: codes.map((code) => DropdownMenuItem(value: code, child: Text(languageName(code)))).toList(),
                onChanged: ended ? null : (value) {
                  if (value == null) return;
                  setState(() => selectedLanguage = value);
                  controller.setLanguage(value);
                }),
              Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(tooltip: 'Smaller text', onPressed: size > .75 ? () => setState(() => size = math.max(.75, size - .25)) : null,
                  icon: const Icon(Icons.text_decrease)),
                Text('${(size * 100).round()}%'),
                IconButton(tooltip: 'Larger text', onPressed: size < 2 ? () => setState(() => size = math.min(2.0, size + .25)) : null,
                  icon: const Icon(Icons.text_increase)),
              ]),
              OutlinedButton.icon(onPressed: () => setState(() => dark = !dark),
                icon: Icon(dark ? Icons.light_mode_outlined : Icons.dark_mode_outlined),
                label: Text(dark ? 'Light background' : 'Dark background')),
              if (!controller.connected && !ended && !controller.channelUnavailable)
                OutlinedButton(onPressed: controller.reconnect, child: const Text('Retry connection')),
              FilledButton.icon(onPressed: _present, icon: const Icon(Icons.fullscreen), label: const Text('Present')),
              const Text('Click the display or press Esc to show controls. Use browser fullscreen if needed.',
                style: TextStyle(fontSize: 13)),
            ],
          ))))),
        Expanded(child: GestureDetector(behavior: HitTestBehavior.opaque,
          onTap: presenting ? _showControls : null,
          child: ProjectionCaptionView(text: message, foreground: foreground, scale: size))),
      ])),
    )));
  }
}

/// Keep the newest lines visible as the caption stream grows, with no chrome.
class ProjectionCaptionView extends StatelessWidget {
  const ProjectionCaptionView({super.key, required this.text, required this.foreground, this.scale = 1});
  final String text;
  final Color foreground;
  final double scale;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, bounds) {
    final inset = math.min(bounds.maxWidth * .06, 100.0);
    final vertical = math.min(bounds.maxHeight * .05, 48.0);
    final font = math.min(bounds.maxWidth / 21, bounds.maxHeight / 8).clamp(26.0, 76.0).toDouble() * scale;
    return SizedBox.expand(child: SingleChildScrollView(reverse: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.symmetric(horizontal: inset, vertical: vertical),
      child: ConstrainedBox(constraints: BoxConstraints(minHeight: math.max(0.0, bounds.maxHeight - vertical * 2)),
        child: Center(child: Text(text, textAlign: TextAlign.center,
          textDirection: Directionality.of(context),
          style: TextStyle(fontSize: font, fontFamily: 'Arial', fontWeight: FontWeight.w600,
            height: 1.28, color: foreground, letterSpacing: .2))),
      ),
    ));
  });
}
