import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import '../../models/channelModel.dart';
import '../../services/channelApi.dart';
import '../../services/channelController.dart';
import '../../services/listenerTranscriptText.dart';
import '../../services/transcriptPdf.dart';
import '../../widgets/appTheme.dart';
import '../../services/appearancePreferences.dart';
import '../../widgets/commonWidgets.dart';

/// Public, text-only listener view. No account or microphone is required.
class ListenerScreen extends StatefulWidget {
  const ListenerScreen({super.key, required this.channelId, required this.api});
  final String channelId;
  final ChannelApi api;

  @override
  State<ListenerScreen> createState() => _ListenerScreenState();
}

class _ListenerScreenState extends State<ListenerScreen> {
  late final ChannelController controller;
  final ScrollController scroll = ScrollController();
  String? selectedLanguage;
  bool follow = true;
  bool scrollScheduled = false;
  double readingSize = AppearancePreferences.readingSize();
  bool downloading = false;

  @override
  void initState() {
    super.initState();
    controller = ChannelController(widget.api, widget.channelId);
    controller.addListener(_handleUpdate);
    controller.selectedLanguage = 'en';
    controller.start();
  }

  String get language {
    final preferred = selectedLanguage ?? controller.channel?.sourceLanguage ?? 'en';
    return languageLabels.containsKey(preferred) ? preferred : 'en';
  }

  void _handleUpdate() {
    if (!mounted) return;
    final channel = controller.channel;
    if (selectedLanguage == null && channel != null) {
      selectedLanguage = language;
      if (controller.connected) {
        controller.setLanguage(selectedLanguage!);
      } else {
        controller.selectedLanguage = selectedLanguage!;
      }
    }
    setState(() {});
    if (follow) _followLatest();
  }

  void _followLatest() {
    if (scrollScheduled) return;
    scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scrollScheduled = false;
      if (mounted && follow && scroll.hasClients) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
      }
    });
  }

  void _selectLanguage(String value) {
    if (language == value) return;
    setState(() { selectedLanguage = value; follow = true; });
    controller.setLanguage(value);
    _followLatest();
  }

  void _setFollow(bool value) {
    if (follow == value) return;
    setState(() => follow = value);
    if (value) _followLatest();
  }

  void _setReadingSize(double value) {
    setState(() => readingSize = value);
    AppearancePreferences.saveReadingSize(value);
    if (follow) _followLatest();
  }

  Future<void> _downloadTranscript() async {
    final channel = controller.channel;
    if (downloading || channel == null || controller.channelUnavailable) return;
    // Snapshot the selected language and finalized captions at click time.
    final selected = language;
    final content = composeListenerTranscript(channel, selected);
    if (content.isEmpty) return;
    final title = channel.title.isEmpty ? 'Live recording' : channel.title;
    setState(() => downloading = true);
    try {
      final bytes = await TranscriptPdf.build(title: title, content: content,
        passage: channel.passage, language: selected, translated: selected != channel.sourceLanguage);
      if (!mounted) return;
      final started = await TranscriptPdf.download(bytes, '$title - ${languageName(selected)}');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(
        started ? 'Transcript download requested.' : 'Download was not completed.')));
    } catch (error) {
      debugPrint('[sermo-listener-pdf] error=${error.runtimeType}');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Unable to download the transcript. Please try again.')));
    } finally {
      if (mounted) setState(() => downloading = false);
    }
  }

  @override
  void dispose() {
    controller.removeListener(_handleUpdate);
    controller.dispose();
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final channel = controller.channel;
    if (channel == null || controller.channelUnavailable) {
      return Scaffold(body: SafeArea(child: Center(child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 440),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const ShellHeader(listener: true), const SizedBox(height: 32),
            Text(controller.channelUnavailable ? 'Recording unavailable' : 'Connecting to the recording', style: context.sermoType.heading),
            const SizedBox(height: 12),
            if (controller.channelUnavailable)
              Text('Ask the speaker for a new listener link.', style: TextStyle(color: context.studioColors.muted))
            else if (controller.error == null)
              const LinearProgressIndicator()
            else ...[
              Text('Unable to connect. Check your connection and try again.', style: TextStyle(color: context.studioColors.muted)),
              const SizedBox(height: 16),
              OutlinedButton(onPressed: controller.reconnect, child: const Text('Retry connection')),
            ],
          ]),
        ),
      ))));
    }
    return Scaffold(body: SafeArea(child: ListenerReadingView(
      channel: channel, language: language, connected: controller.connected,
      partialText: controller.partialText, translationError: controller.listenerTranslationError != null,
      follow: follow, readingSize: readingSize, scroll: scroll,
      onLanguageChanged: _selectLanguage, onFollowChanged: _setFollow,
      onReadingSizeChanged: _setReadingSize, onRetry: controller.reconnect,
      downloading: downloading, onDownload: _downloadTranscript,
    )));
  }
}

/// Rendering is independent of the network controller so layout and language
/// filtering can be tested using deterministic caption snapshots.
class ListenerReadingView extends StatelessWidget {
  const ListenerReadingView({super.key, required this.channel, required this.language,
    required this.connected, this.partialText, this.translationError = false,
    required this.follow, required this.readingSize, required this.scroll,
    required this.onLanguageChanged, required this.onFollowChanged,
    required this.onReadingSizeChanged, required this.onRetry,
    this.downloading = false, this.onDownload});

  final SermonChannel channel;
  final String language;
  final bool connected;
  final String? partialText;
  final bool translationError;
  final bool follow;
  final double readingSize;
  final ScrollController scroll;
  final ValueChanged<String> onLanguageChanged;
  final ValueChanged<bool> onFollowChanged;
  final ValueChanged<double> onReadingSizeChanged;
  final VoidCallback onRetry;
  final VoidCallback? onDownload;
  final bool downloading;

  bool get _original => language == channel.sourceLanguage;
  bool get _ended => channel.status == 'ended';
  String get _status => _ended ? 'Ended' : !connected ? 'Connecting' : channel.status == 'live' ? 'Live' : 'Ready';

  String get _emptyMessage {
    if (_ended) return _original ? 'This recording has ended.' : 'No ${languageName(language)} captions are available for this recording.';
    if (!_original && channel.translationEnabled == false) return 'Translation is not available for this recording.';
    if (!_original && translationError) return 'Translation is temporarily unavailable.';
    if (!connected) return 'Connecting to the recording…';
    return _original ? 'Waiting for the speaker…' : 'Waiting for ${languageName(language)} captions…';
  }

  @override
  Widget build(BuildContext context) {
    final partial = _original ? (partialText?.trim() ?? '') : '';
    final rows = channel.segments.where(
      (segment) => listenerCaptionText(channel, segment, language).isNotEmpty,
    ).toList(growable: false);
    return LayoutBuilder(builder: (context, constraints) {
      final narrow = constraints.maxWidth < 600;
      final compact = constraints.maxHeight < 440;
      final inset = narrow ? 16.0 : 32.0;
      return Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 940),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // Bound the header in short landscape viewports and at large system
          // text scales, leaving a usable transcript viewport beneath it.
          ConstrainedBox(constraints: BoxConstraints(maxHeight: constraints.maxHeight * (compact ? .55 : .46)),
            child: SingleChildScrollView(primary: false,
              padding: EdgeInsets.fromLTRB(inset, compact ? 4 : 12, inset, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                ShellHeader(listener: true, trailing: StatusPill(_status)),
                SizedBox(height: compact ? 4 : 16),
                Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                  Expanded(child: Text(channel.title.isEmpty ? 'Live recording' : channel.title,
                    maxLines: compact ? 1 : 2, overflow: TextOverflow.ellipsis,
                    style: context.sermoType.heading.copyWith(fontSize: compact ? 18 : 24))),
                ]),
                if (!compact && (channel.speaker.isNotEmpty || channel.passage.isNotEmpty))
                  Padding(padding: const EdgeInsets.only(top: 3), child: Text(
                    [channel.speaker, channel.passage].where((s) => s.isNotEmpty).join(' · '),
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: context.studioColors.muted, fontSize: 13))),
                SizedBox(height: compact ? 4 : 14),
                _toolbar(context, canDownload: rows.isNotEmpty),
                if (!connected && !_ended)
                  Row(children: [Expanded(child: Text('Reconnecting…', style: TextStyle(color: context.studioColors.muted, fontSize: 13))),
                    TextButton(onPressed: onRetry, child: const Text('Retry'))])
                else if (rows.isNotEmpty && !_original && !_ended && (translationError || channel.translationEnabled == false))
                  Padding(padding: const EdgeInsets.only(top: 6), child: Text(
                    channel.translationEnabled == false ? 'Translation unavailable for this recording.' : 'Translation temporarily unavailable.',
                    style: TextStyle(color: context.studioColors.bronze, fontSize: 13))),
              ]),
            ),
          ),
          const Divider(height: 1),
          Expanded(child: Material(color: context.studioColors.background,
            child: rows.isEmpty && partial.isEmpty
              ? Center(child: SingleChildScrollView(padding: EdgeInsets.all(inset), child: Column(
                  mainAxisSize: MainAxisSize.min, children: [
                    if (!compact) ...[
                      Icon(_ended ? Icons.check_circle_outline : Icons.subtitles_outlined,
                        color: context.studioColors.muted, size: 32), const SizedBox(height: 12),
                    ],
                    Text(_emptyMessage, textAlign: TextAlign.center,
                      style: TextStyle(color: context.studioColors.muted, fontSize: 15)),
                  ],
                )))
              : NotificationListener<ScrollNotification>(
                  onNotification: (notification) {
                    if (notification.depth != 0) return false;
                    if (notification is UserScrollNotification && follow && notification.direction == ScrollDirection.forward) {
                      onFollowChanged(false);
                    } else if (notification is ScrollEndNotification && !follow && notification.metrics.extentAfter <= 8) {
                      // Scrolling back to the end resumes automatic following.
                      onFollowChanged(true);
                    }
                    return false;
                  },
                  child: Semantics(label: 'Live transcript', container: true, child: SelectionArea(child: ListView.builder(
                    key: const ValueKey('listenerTranscript'),
                    controller: scroll, padding: EdgeInsets.fromLTRB(inset, 16, inset, 20),
                    itemCount: rows.length + (partial.isNotEmpty ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index == rows.length) return _readingRow(context, partial, interim: true);
                      final segment = rows[index];
                      final text = listenerCaptionText(channel, segment, language);
                      return _readingRow(context, text, key: ValueKey('${segment.sequence}-$language'));
                    },
                  ))),
                ),
          )),
        ]),
      ));
    });
  }

  Widget _toolbar(BuildContext context, {required bool canDownload}) => Row(children: [
    Expanded(child: Semantics(label: 'Your language', child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(color: context.studioColors.recessed,
        border: Border.all(color: context.studioColors.border), borderRadius: BorderRadius.circular(10)),
      child: Row(children: [
        Icon(Icons.language_rounded, size: 19, color: context.studioColors.parchment),
        const SizedBox(width: 8),
        Expanded(child: DropdownButtonHideUnderline(child: DropdownButton<String>(
          value: language, isExpanded: true, dropdownColor: context.studioColors.elevated,
          items: languageLabels.keys.map((code) => DropdownMenuItem<String>(value: code,
            child: Text(languageName(code), maxLines: 1, overflow: TextOverflow.ellipsis))).toList(),
          onChanged: (value) { if (value != null) onLanguageChanged(value); },
        ))),
      ]),
    ))),
    const SizedBox(width: 8),
    PopupMenuButton<double>(key: const Key('listenerTextSize'), tooltip: 'Change text size',
      child: const SizedBox(width: 48, height: 48, child: Center(child: Text('Aa', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)))),
      initialValue: readingSize, onSelected: onReadingSizeChanged,
      itemBuilder: (context) => const [
        PopupMenuItem(value: 20.0, child: Text('Compact · 20')),
        PopupMenuItem(value: 24.0, child: Text('Standard · 24')),
        PopupMenuItem(value: 30.0, child: Text('Large · 30')),
        PopupMenuItem(value: 36.0, child: Text('Extra large · 36')),
        PopupMenuItem(value: 42.0, child: Text('Largest · 42')),
      ]),
    IconButton(key: const ValueKey('listenerDownload'), tooltip: 'Download transcript',
      onPressed: canDownload && !downloading ? onDownload : null,
      icon: downloading
        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
        : const Icon(Icons.download_rounded)),
  ]);

  Widget _readingRow(BuildContext context, String text, {bool interim = false, Key? key}) => Padding(
    key: key, padding: const EdgeInsets.only(bottom: 12),
    child: Text(text, style: context.sermoType.reading.copyWith(fontFamily: SermoType.interface,
      fontSize: readingSize, height: 1.6, color: interim ? context.studioColors.muted : context.studioColors.text,
      fontStyle: interim ? FontStyle.italic : FontStyle.normal)),
  );
}
