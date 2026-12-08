import 'package:flutter/material.dart';

import '../../models/channelModel.dart';
import '../../models/recordingMetadata.dart';
import '../../services/channelApi.dart';
import '../../services/recordingPreferences.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';
import 'speakerScreen.dart';

/// Keeps channel creation separate from the existing live speaker implementation.
class RecordingSetupScreen extends StatefulWidget {
  const RecordingSetupScreen({super.key, required this.api, required this.onCreated, this.onCompleted});

  final ChannelApi api;
  final ValueChanged<SermonChannel> onCreated;
  final VoidCallback? onCompleted;

  @override
  State<RecordingSetupScreen> createState() => _RecordingSetupScreenState();
}

class _RecordingSetupScreenState extends State<RecordingSetupScreen> {
  final title = TextEditingController();
  final passage = TextEditingController();
  final series = TextEditingController();
  final description = TextEditingController();
  final church = TextEditingController();
  final location = TextEditingController();
  String category = 'sermon';
  late final speaker = TextEditingController(text: widget.api.speakerName ?? '');
  late String language = RecordingPreferences.load(widget.api.studioEmail).language;
  String? error;
  bool busy = false;

  @override
  void dispose() {
    title.dispose();
    passage.dispose();
    speaker.dispose();
    series.dispose(); description.dispose(); church.dispose(); location.dispose();
    super.dispose();
  }

  Future<void> openRecording() async {
    if (busy) return;
    if (title.text.trim().isEmpty) {
      setState(() => error = 'Enter a recording title.');
      return;
    }
    if (title.text.trim().length > 250 || passage.text.trim().length > 500 || speaker.text.trim().length > 120) {
      setState(() => error = 'Shorten the title, reference or speaker name before continuing.');
      return;
    }
    setState(() { busy = true; error = null; });
    try {
      final created = await widget.api.createChannel(
        title: title.text.trim(),
        passage: passage.text.trim(),
        speaker: speaker.text.trim(),
        sourceLanguage: language,
        metadata: {'sermon_series': series.text, 'sermon_category': category,
          'description': description.text, 'church_name': church.text, 'location_name': location.text},
      );
      if (!mounted) return;
      widget.onCreated(created.channel);
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => SpeakerScreen(channel: created.channel, api: widget.api, onCompleted: widget.onCompleted),
      ));
      if (mounted) Navigator.of(context).pop();
    } catch (exception) {
      if (mounted) setState(() => error = exception.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final localizations = MaterialLocalizations.of(context);
    final date = localizations.formatFullDate(now);
    final time = localizations.formatTimeOfDay(TimeOfDay.fromDateTime(now),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context));
    return Scaffold(
    appBar: AppBar(title: const Text('New recording'), actions: const [AppearanceMenu()]),
    body: SafeArea(child: Center(child: SingleChildScrollView(
      padding: const EdgeInsets.all(22),
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 790),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SanctuaryHero(
            eyebrow: 'Recording setup', title: 'Prepare your recording',
            subtitle: 'Add details to help identify this message in your recording history.',
            icon: Icons.mic_none_rounded),
          const SizedBox(height: 23),
          StudioPanel(highlighted: true, child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text('Message details', style: context.sermoType.title),
              const SizedBox(height: 6),
              Text('A title is required. Other message details are optional.', style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 17),
              TextField(
                key: const Key('recordingTitle'), controller: title, enabled: !busy,
                textInputAction: TextInputAction.next,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.auto_stories_outlined),
                  labelText: 'Sermon title', hintText: 'Abiding in Christ'),
              ),
              const SizedBox(height: 15),
              TextField(key: const Key('recordingReference'), controller: passage, enabled: !busy,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.menu_book_outlined),
                  labelText: 'Scripture reference (optional)',
                  hintText: 'John 15:1–14'),
              ),
              const SizedBox(height: 15),
              TextField(key: const Key('recordingSpeaker'), controller: speaker, enabled: !busy,
                textCapitalization: TextCapitalization.words,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.person_outline_rounded),
                  labelText: 'Speaker name (optional)',
                  hintText: 'Name of the person speaking'),
              ),
              const SizedBox(height: 15),
              TextField(key: const Key('recordingSeries'), controller: series, enabled: !busy, maxLength: 250,
                decoration: const InputDecoration(labelText: 'Sermon series (optional)', counterText: '', prefixIcon: Icon(Icons.collections_bookmark_outlined))),
              const SizedBox(height: 15),
              DropdownButtonFormField<String>(key: const Key('recordingCategory'), initialValue: category,
                decoration: const InputDecoration(labelText: 'Category (optional)', prefixIcon: Icon(Icons.category_outlined)),
                items: [const DropdownMenuItem(value: '', child: Text('Not specified')), for (final entry in recordingCategories.entries) DropdownMenuItem(value: entry.key, child: Text(entry.value))],
                onChanged: busy ? null : (value) { if (value != null) setState(() => category = value); }),
              const SizedBox(height: 15),
              TextField(key: const Key('recordingDescription'), controller: description, enabled: !busy, maxLength: 4000,
                minLines: 3, maxLines: 6, decoration: const InputDecoration(labelText: 'Description (optional)', alignLabelWithHint: true)),
              const SizedBox(height: 24),
              Text('Recording information', style: context.sermoType.title),
              const SizedBox(height: 12),
              TextField(key: const Key('recordingChurch'), controller: church, enabled: !busy, maxLength: 250,
                decoration: const InputDecoration(labelText: 'Church or organization (optional)', counterText: '', prefixIcon: Icon(Icons.church_outlined))),
              const SizedBox(height: 15),
              TextField(key: const Key('recordingLocation'), controller: location, enabled: !busy, maxLength: 250,
                decoration: const InputDecoration(labelText: 'Location (optional)', hintText: 'City, state, country', counterText: '', prefixIcon: Icon(Icons.location_on_outlined))),
              const SizedBox(height: 15),
              Container(key: const Key('recordingDateTime'),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(color: context.studioColors.recessed,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: context.studioColors.border)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Icon(Icons.calendar_today_outlined, color: context.studioColors.gold),
                    const SizedBox(width: 12),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('Current local date and time', style: Theme.of(context).textTheme.bodyMedium),
                      const SizedBox(height: 4),
                      Text('$date · $time', style: Theme.of(context).textTheme.titleMedium),
                    ])),
                  ]),
                  const SizedBox(height: 8),
                  Text('The channel creation time is saved automatically. Active microphone time is measured during the broadcast.',
                    style: Theme.of(context).textTheme.bodyMedium),
                ])),
              const SizedBox(height: 15),
              DropdownButtonFormField<String>(
                initialValue: language,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.translate_rounded),
                  labelText: 'Language being spoken'),
                items: languageLabels.keys.map((code) => DropdownMenuItem<String>(
                  value: code, child: Text(languageName(code)),
                )).toList(),
                onChanged: busy ? null : (value) => setState(() => language = value ?? 'en'),
              ),
              const SizedBox(height: 18),
              const InfoBanner('Next, choose your microphone and invite listeners. You control when speaking begins.'),
              if (error != null) ...[
                const SizedBox(height: 13),
                InfoBanner(error!, warning: true),
              ],
              const SizedBox(height: 20),
              FilledButton.icon(
                key: const Key('openRecording'),
                onPressed: busy ? null : openRecording,
                icon: const Icon(Icons.mic_rounded),
                label: Text(busy ? 'Opening broadcast…' : 'Continue to live broadcast'),
              ),
            ],
          )),
        ])),
    ))),
    );
  }
}
