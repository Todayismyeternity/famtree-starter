import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../models/channelModel.dart';
import '../../services/channelApi.dart';
import '../../services/recordingPreferences.dart';
import '../../services/channelController.dart';
import '../../services/recordingClock.dart';
import '../../services/micBridge.dart';
import '../../services/listenerLink.dart';
import '../../services/projectionWindowStub.dart'
    if (dart.library.html) '../../services/projectionWindowWeb.dart' as projectionWindow;
import '../../widgets/appTheme.dart';
import '../../widgets/captionCard.dart';
import '../../widgets/commonWidgets.dart';
import '../../widgets/microphoneMeter.dart';
import 'originalTextChunks.dart';
import 'recordingCostDialog.dart';

class SpeakerScreen extends StatefulWidget {
  const SpeakerScreen({super.key, required this.channel, required this.api, this.onCompleted});
  final SermonChannel channel;
  final ChannelApi api;
  final VoidCallback? onCompleted;

  @override
  State<SpeakerScreen> createState() => _SpeakerScreenState();
}

enum _MobileSpeakerPanel { invite, settings }

class _SpeakerScreenState extends State<SpeakerScreen> {
  _MobileSpeakerPanel? mobilePanel;
  double? mobileTranscriptOffset;
  late final ChannelController controller;
  final source = TextEditingController();
  final transcript = TextEditingController();
  final transcriptScroll = ScrollController();
  bool followTranscript = true;
  bool busy = false;
  bool microphoneRunning = false;
  bool hasStartedRecording = false;
  final recordingClock = RecordingClock();
  String? lifecycleState;
  int seenAudioFinalized = 0;
  bool speakerFocus = true;
  bool speakerFocusAvailable = true;
  String? error;
  String? archiveNotice;
  String? archiveState;
  bool completionInProgress = false;
  Map<String, String> microphones = {};
  String selectedMicrophone = '';
  bool microphoneDefaultsLoaded = false;
  bool loadingMicrophones = false;
  String? microphoneError;

  @override
  void initState() {
    super.initState();
    final preferences = RecordingPreferences.load(widget.api.studioEmail);
    speakerFocus = preferences.reduceNoise;
    // The JS bridge may be stale during hot restart. Do not throw in initState.
    speakerFocusAvailable = MicBridge.setSpeakerFocus(speakerFocus);
    source.addListener(_onSourceChanged);
    controller = ChannelController(widget.api, widget.channel.id, isSpeaker: true);
    controller.addListener(_refresh);
    controller.start();
    _syncTranscript();
    // Request access in this tab when the speaker console opens.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !microphoneRunning) _loadMicrophones(requestAccess: true);
    });
  }

  void _syncTranscript() {
    final next = controller.liveTranscriptText;
    if (transcript.text == next) return;
    final previousCursor = transcript.selection.extentOffset;
    final cursor = followTranscript
        ? next.length
        : (previousCursor < 0 ? 0 : (previousCursor > next.length ? next.length : previousCursor));
    transcript.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: cursor),
    );
    if (followTranscript) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && transcriptScroll.hasClients) {
          transcriptScroll.jumpTo(transcriptScroll.position.maxScrollExtent);
        }
      });
    }
  }

  void _refresh() {
    if (!mounted) return;
    _syncTranscript();
    final finalizedRevision = controller.audioFinalizedRevision;
    if (finalizedRevision != seenAudioFinalized) {
      seenAudioFinalized = finalizedRevision;
      if (microphoneRunning && !busy) {
        recordingClock.pause();
        microphoneRunning = false;
      }
    }
    setState(() {});
  }

  void _onSourceChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (microphoneRunning) MicBridge.stop();
    controller.removeListener(_refresh);
    controller.dispose();
    source.removeListener(_onSourceChanged);
    source.dispose();
    transcript.dispose();
    transcriptScroll.dispose();
    super.dispose();
  }

  String get shareUrl => listenerShareUri(
    publicListenerBaseUri(Uri.base), widget.channel.id,
  ).toString();

  Uri get _projectionUri => projectionShareUri(publicListenerBaseUri(Uri.base), widget.channel.id);

  Future<void> _openProjection() async {
    // Open synchronously from the click so the browser permits a new tab.
    if (projectionWindow.openProjection(_projectionUri)) return;
    await _copyProjection();
  }

  Future<void> _copyProjection() async {
    try {
      await Clipboard.setData(ClipboardData(text: _projectionUri.toString()));
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Projection link copied. Open it in a separate browser tab.')));
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Unable to open the projection window.')));
    }
  }

  Future<void> _run(Future<void> Function() call) async {
    if (!mounted || busy) return;
    setState(() { busy = true; error = null; });
    try { await call(); }
    catch (exception) { if (mounted) setState(() => error = exception.toString()); }
    finally { if (mounted) setState(() => busy = false); }
  }

  Future<void> _loadMicrophones({bool requestAccess = false}) async {
    if (!mounted || loadingMicrophones || microphoneRunning) return;
    setState(() { loadingMicrophones = true; microphoneError = null; });
    try {
      final devices = await MicBridge.inputs(requestAccess: requestAccess);
      final saved = microphoneDefaultsLoaded ? selectedMicrophone : RecordingPreferences.load(widget.api.studioEmail).microphone;
      if (mounted) setState(() {
        microphones = devices;
        selectedMicrophone = devices.containsKey(saved) ? saved : '';
        microphoneDefaultsLoaded = true;
      });
    } catch (exception) {
      final message = exception is StateError ? exception.message : exception.toString();
      if (mounted) setState(() => microphoneError = message.toString());
    } finally {
      if (mounted) setState(() => loadingMicrophones = false);
    }
  }

  void _showArchive(Map<String, dynamic> result) {
    if (!mounted) return;
    final state = result['state'];
    final lifecycle = result['recording_lifecycle'];
    if (lifecycle is Map && lifecycleState != 'committed') lifecycleState = lifecycle['state']?.toString();
    final message = switch (state) {
      'disabled' => 'Saving is unavailable. This recording has not been stored.',
      'recording' => 'End the recording to save the transcript.',
      'saved' => 'Transcript saved.',
      'empty' => 'Recording ended. No speech was recorded.',
      'failed' => 'The transcript could not be saved. Retry before leaving.',
      _ => 'Saving your transcript…',
    };
    final omitted = result['omitted_languages'];
    setState(() {
      archiveState = state?.toString();
      archiveNotice = omitted is List && omitted.isNotEmpty
          ? '$message Incomplete translations were not saved.' : message;
    });
  }

  Future<Map<String, dynamic>> _waitForArchive(Map<String, dynamic> result) async {
    _showArchive(result);
    // Poll only the local delivery status, never Studio, and only after ending.
    for (var i = 0; i < 15 && mounted && result['state'] == 'saving'; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) return result;
      result = await widget.api.archiveStatus(widget.channel.id);
      _showArchive(result);
    }
    return result;
  }

  Future<void> _returnHomeAfterArchive(Map<String, dynamic> result) async {
    if (!mounted || completionInProgress || ModalRoute.of(context)?.isCurrent != true) return;
    final state = result['state'];
    if (state != 'saved' && state != 'empty') return;
    final omitted = result['omitted_languages'];
    final message = state == 'empty'
        ? 'Recording ended. No speech was recorded.'
        : omitted is List && omitted.isNotEmpty
            ? 'Transcript saved. Incomplete translations were not archived.'
            : 'Transcript saved.';
    completionInProgress = true;
    try {
      await showDialog<void>(context: context, barrierDismissible: false,
        builder: (_) => RecordingCostDialog(archiveMessage: recordingClock.finalized && lifecycleState != 'committed'
          ? '$message Recording date and duration have not been confirmed saved.' : message,
          load: () => widget.api.recordingUsage(widget.channel.id),
          // Existing immutable room event uses generation 1 and a unique channel key.
          loadReceipt: () => widget.api.recordingSettlement(widget.channel.id, 1)));
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      widget.onCompleted?.call();
      Navigator.of(context).pop(); // RecordingSetupScreen also pops back to Home.
    } finally {
      completionInProgress = false;
    }
  }

  Future<void> _checkArchive({bool retry = false}) => _run(() async {
    final result = await widget.api.archiveStatus(widget.channel.id, retry: retry);
    if (retry && result['state'] == 'failed') {
      // A scheduled retry can still report the preceding failure until it runs.
      _showArchive(result);
      await Future<void>.delayed(const Duration(seconds: 3));
      if (!mounted) return;
      await _returnHomeAfterArchive(await _waitForArchive(await widget.api.archiveStatus(widget.channel.id)));
    } else {
      await _returnHomeAfterArchive(await _waitForArchive(result));
    }
  });

  Future<void> _homeFromRecording() async {
    if (busy) return;
    if (controller.channelUnavailable) {
      await _run(() async {
        if (microphoneRunning) await MicBridge.stop();
        if (!mounted) return;
        microphoneRunning = false;
        Navigator.of(context).pop();
      });
      return;
    }
    if (archiveState == 'saved' || archiveState == 'empty') {
      await _checkArchive();
      return;
    }
    if ((controller.channel ?? widget.channel).status == 'ended') {
      await _checkArchive(retry: archiveState == 'failed');
      return;
    }
    final confirmed = await showDialog<bool>(context: context, builder: (dialogContext) => AlertDialog(
      title: const Text('End recording and return home?'),
      content: const Text('Your recording will end and the transcript will be saved before returning home.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: const Text('Stay here')),
        FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: const Text('End & save')),
      ],
    ));
    if (confirmed == true && mounted && !busy) await _endTranscription();
  }

  Future<void> _endTranscription() => _run(() async {
    // Freeze before microphone and translation drain. Retrying End reuses the same values.
    final timing = recordingClock.finish();
    if (microphoneRunning) {
      await MicBridge.stop();
      if (!mounted) return;
      setState(() => microphoneRunning = false);
      controller.reportMicStage('mic_stopped');
    }
    // The server refuses to finalize while its last audio stream is draining.
    final completion = await widget.api.completeRecording(widget.channel.id, recordingLifecycle: timing);
    final lifecycle = completion['recording_lifecycle'];
    if (lifecycle is Map) lifecycleState = lifecycle['state']?.toString();
    await controller.refresh();
    await _returnHomeAfterArchive(await _waitForArchive(await widget.api.archiveStatus(widget.channel.id)));
  });

  Future<void> _toggleMic() async {
    if (recordingClock.finalized) return;
    await _run(() async {
      controller.reportMicStage(microphoneRunning ? 'mic_button_stop' : 'mic_button_start');
      try {
        if (microphoneRunning) {
          recordingClock.pause();
          await MicBridge.stop();
          controller.reportMicStage('mic_stopped');
          if (mounted) setState(() => microphoneRunning = false);
        } else {
          final token = await widget.api.currentSpeakerToken();
          if (token == null || token.isEmpty) {
            throw StateError('No speaker token available for microphone WebSocket');
          }
          final message = await MicBridge.start(widget.api.socketUri(widget.channel.id).toString(), token, deviceId: selectedMicrophone);
          if (!mounted) return;
          if (!message.startsWith('started')) throw StateError(message);
          recordingClock.start();
          controller.reportMicStage('mic_started');
          setState(() {
            microphoneRunning = true;
            hasStartedRecording = true;
          });
        }
      } catch (exception) {
        controller.reportMicStage('mic_failed');
        rethrow;
      }
    });
  }

  /// Publishes prepared source text in ordered, transport-sized segments.
  /// Successfully submitted text is removed from the editor so a network
  /// failure leaves only the unsubmitted remainder and never double-sends it.
  Future<void> _publishOriginalText() => _run(() async {
    while (source.text.trim().isNotEmpty) {
      final chunk = takeOriginalTextChunk(source.text);
      if (chunk.text.isEmpty) break;
      await widget.api.publishSegment(widget.channel.id, chunk.text);
      if (!mounted) return;
      source.value = TextEditingValue(
        text: chunk.remainder,
        selection: TextSelection.collapsed(offset: chunk.remainder.length),
      );
    }
  });

  Future<void> _revise(TranscriptSegment segment, String language) async {
    final existing = segment.captions[language];
    if (existing == null) return;
    final corrected = TextEditingController(text: existing.text);
    final reason = TextEditingController(text: 'Contextual correction');
    final ok = await showDialog<bool>(context: context, builder: (dialogContext) => AlertDialog(
      backgroundColor: dialogContext.studioColors.surface,
      title: const Text('Correct caption'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        TextField(controller: corrected, maxLines: 3),
        const SizedBox(height: 10), TextField(controller: reason, decoration: const InputDecoration(labelText: 'Reason')),
      ]),
      actions: [TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Publish correction'))],
    ));
    if (mounted && ok == true && corrected.text.trim().isNotEmpty) {
      await _run(() => widget.api.reviseSegment(widget.channel.id, segment.sequence,
          language, corrected.text.trim(), reason.text.trim()));
    }
    corrected.dispose(); reason.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final channel = controller.channel ?? widget.channel;
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final desktop = viewportWidth >= 1180;
    final status = controller.channelUnavailable ? 'Unavailable'
        : channel.status == 'ended' ? 'Ended'
        : !controller.connected ? 'Connecting'
        : microphoneRunning ? 'Live'
        : !hasStartedRecording && channel.segments.isEmpty ? 'Ready' : 'Paused';

    final viewportHeight = MediaQuery.sizeOf(context).height;
    if (viewportWidth < 800 || (viewportWidth < 1000 && viewportHeight < 500)) {
      return _mobileScreen(channel, status);
    }

    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(horizontal: viewportWidth < 600 ? 16 : 24, vertical: 20),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1440),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ShellHeader(onHome: _homeFromRecording, trailing: StatusPill(status)),
                  const SizedBox(height: 24),
                  Text(channel.title, style: context.sermoType.heading),
                  const SizedBox(height: 6),
                  Wrap(spacing: 16, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    if (channel.speaker.trim().isNotEmpty || channel.passage.trim().isNotEmpty)
                      Text([channel.speaker, channel.passage].where((value) => value.trim().isNotEmpty).join(' · '),
                        style: TextStyle(color: context.studioColors.muted)),
                    if (!controller.channelUnavailable)
                      Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.people_outline_rounded, size: 17, color: context.studioColors.mint),
                        const SizedBox(width: 6),
                        Text('${channel.listeners} ${channel.listeners == 1 ? 'listener' : 'listeners'}',
                          style: TextStyle(color: context.studioColors.muted)),
                      ]),
                  ]),
                  if (busy) ...[
                    const SizedBox(height: 12),
                    const LinearProgressIndicator(minHeight: 2),
                  ],
                  if (error != null) ...[
                    const SizedBox(height: 12),
                    InfoBanner(error!, warning: true),
                  ],
                  if (controller.channelUnavailable) ...[
                    const SizedBox(height: 16),
                    const InfoBanner('This recording is no longer available. Start a new recording to continue.', warning: true),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      onPressed: busy ? null : () async {
                        if (microphoneRunning) await MicBridge.stop();
                        if (context.mounted) Navigator.of(context).pop();
                      },
                      icon: const Icon(Icons.add_circle_outline_rounded),
                      label: const Text('Create new recording'),
                    ),
                  ] else ...[
                    if (controller.error != null) ...[
                      const SizedBox(height: 12),
                      InfoBanner(controller.connected ? controller.error! : 'Connection interrupted. Reconnecting…', warning: true),
                    ],
                    const SizedBox(height: 20),
                    if (desktop)
                      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Expanded(flex: 25, child: KeyedSubtree(key: const Key('speakerControlsColumn'), child: _broadcastPanel(channel))),
                        const SizedBox(width: 16),
                        Expanded(flex: 52, child: KeyedSubtree(key: const Key('speakerTranscriptColumn'), child: _liveWorkspace(desktop: true))),
                        const SizedBox(width: 16),
                        Expanded(flex: 23, child: KeyedSubtree(key: const Key('speakerQrColumn'), child: _sharePanel())),
                      ])
                    else
                      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Expanded(flex: 4, child: Column(children: [
                          _broadcastPanel(channel),
                          const SizedBox(height: 16),
                          _sharePanel(),
                        ])),
                        const SizedBox(width: 16),
                        Expanded(flex: 6, child: _liveWorkspace(desktop: false)),
                      ]),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _selectMobilePanel(_MobileSpeakerPanel? panel) {
    FocusScope.of(context).unfocus();
    if (mobilePanel == null && panel != null && transcriptScroll.hasClients) {
      mobileTranscriptOffset = transcriptScroll.offset;
    }
    setState(() => mobilePanel = panel);
    if (panel == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && transcriptScroll.hasClients) {
          final position = transcriptScroll.position;
          transcriptScroll.jumpTo(followTranscript ? position.maxScrollExtent
              : (mobileTranscriptOffset ?? 0).clamp(position.minScrollExtent, position.maxScrollExtent).toDouble());
        }
      });
    }
  }

  void _setFollow(bool value) {
    setState(() => followTranscript = value);
    if (value) {
      _syncTranscript();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && transcriptScroll.hasClients) {
          transcriptScroll.jumpTo(transcriptScroll.position.maxScrollExtent);
        }
      });
    }
  }

  bool _canToggleMic(SermonChannel channel) => !busy && !loadingMicrophones &&
      channel.status == 'live' && (controller.connected || microphoneRunning);

  String _recordingLabel(SermonChannel channel) => microphoneRunning ? 'Pause recording'
      : hasStartedRecording || channel.segments.isNotEmpty ? 'Resume recording' : 'Start recording';

  Widget _mobileScreen(SermonChannel channel, String status) => Scaffold(
    body: SafeArea(child: LayoutBuilder(builder: (context, bounds) {
      final compact = bounds.maxHeight < 460;
      final veryShort = bounds.maxHeight < 300;
      final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
      final unavailable = controller.channelUnavailable;
      final ended = channel.status == 'ended';
      // With an open keyboard, give the prepared-text editor all available space.
      final editing = keyboardOpen && mobilePanel == _MobileSpeakerPanel.settings;
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (!editing && !compact) ...[
            ShellHeader(onHome: _homeFromRecording, trailing: StatusPill(status)),
            const SizedBox(height: 10),
          ],
          if (!editing) ...[
            Row(children: [
              Expanded(child: Text(channel.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: context.sermoType.heading.copyWith(fontSize: 22))),
              if (veryShort && !unavailable && !ended) ...[
                IconButton(tooltip: 'Invite listeners', icon: const Icon(Icons.qr_code_rounded),
                  onPressed: () => _selectMobilePanel(mobilePanel == _MobileSpeakerPanel.invite ? null : _MobileSpeakerPanel.invite)),
                IconButton(tooltip: 'Recording settings', icon: const Icon(Icons.tune_rounded),
                  onPressed: () => _selectMobilePanel(mobilePanel == _MobileSpeakerPanel.settings ? null : _MobileSpeakerPanel.settings)),
              ] else if (compact) StatusPill(status)
              else if (!unavailable) ...[
                Icon(Icons.people_outline_rounded, size: 16, color: context.studioColors.mint),
                const SizedBox(width: 5),
                Text('${channel.listeners} ${channel.listeners == 1 ? 'listener' : 'listeners'}',
                  style: TextStyle(color: context.studioColors.muted, fontSize: 13)),
              ],
            ]),
            if (!compact && channel.speaker.trim().isNotEmpty)
              Text(channel.speaker, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: context.studioColors.muted, fontSize: 13)),
          ],
          if (busy) const LinearProgressIndicator(minHeight: 2),
          if (!unavailable && !ended && !editing && !veryShort) ...[
            const SizedBox(height: 4),
            Row(children: [
              Expanded(child: TextButton.icon(
                onPressed: () => _selectMobilePanel(mobilePanel == _MobileSpeakerPanel.invite ? null : _MobileSpeakerPanel.invite),
                icon: const Icon(Icons.qr_code_rounded, size: 19), label: const Text('Invite'),
              )),
              Expanded(child: TextButton.icon(
                onPressed: () => _selectMobilePanel(mobilePanel == _MobileSpeakerPanel.settings ? null : _MobileSpeakerPanel.settings),
                icon: const Icon(Icons.tune_rounded, size: 19), label: const Text('Settings'),
              )),
            ]),
          ],
          if (!editing) const SizedBox(height: 4),
          Expanded(child: unavailable
            ? SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const InfoBanner('This recording is no longer available. Start a new recording to continue.', warning: true),
                const SizedBox(height: 12),
                FilledButton(onPressed: busy ? null : () async {
                  if (microphoneRunning) await MicBridge.stop();
                  if (context.mounted) Navigator.of(context).pop();
                }, child: const Text('Create new recording')),
              ]))
            : ended
              ? SingleChildScrollView(child: Column(children: [
                  if (error != null) InfoBanner(error!, warning: true),
                  _broadcastPanel(channel),
                  const SizedBox(height: 12),
                  _liveWorkspace(desktop: false),
                ]))
              : mobilePanel == null ? _mobileTranscript() : _mobileDetails(channel)),
          if (!unavailable && !ended && !editing) _mobileRecordingBar(channel, compact: compact),
        ]),
      );
    })),
  );

  Widget _mobileTranscript() => LayoutBuilder(builder: (context, bounds) => StudioPanel(
    padding: const EdgeInsets.all(10), highlighted: true,
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text('Live transcript', style: context.sermoType.title.copyWith(fontSize: 19))),
        Text('Follow', style: TextStyle(color: context.studioColors.muted, fontSize: 13)),
        Switch.adaptive(value: followTranscript, onChanged: _setFollow),
      ]),
      if (bounds.maxHeight >= 110) _mobileAlerts(maxHeight: bounds.maxHeight < 200 ? 36 : 76),
      const SizedBox(height: 4),
      Expanded(child: _transcriptField(mobile: true)),
    ]),
  ));

  Widget _mobileAlerts({double maxHeight = 76, bool includeMicrophone = true}) {
    final messages = <String>[
      if (error != null) error!,
      if (controller.error != null) controller.connected ? controller.error! : 'Connection interrupted. Reconnecting…',
      if (includeMicrophone && microphoneError != null) microphoneError!,
    ];
    if (messages.isEmpty) return const SizedBox.shrink();
    return ConstrainedBox(constraints: BoxConstraints(maxHeight: maxHeight),
      child: SingleChildScrollView(child: InfoBanner(messages.join('\n'), warning: true)));
  }

  Widget _mobileDetails(SermonChannel channel) => Column(children: [
    Row(children: [
      Expanded(child: Text(mobilePanel == _MobileSpeakerPanel.invite ? 'Invite listeners' : 'Recording settings',
        style: context.sermoType.title.copyWith(fontSize: 20))),
      TextButton.icon(onPressed: () => _selectMobilePanel(null),
        icon: const Icon(Icons.close_rounded, size: 18), label: const Text('Close')),
    ]),
    Expanded(child: SingleChildScrollView(
      key: ValueKey(mobilePanel),
      child: mobilePanel == _MobileSpeakerPanel.invite ? Column(children: [
        _mobileAlerts(),
        _sharePanel(showHeading: false),
      ]) : StudioPanel(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _mobileAlerts(includeMicrophone: false),
          ..._microphoneFields(),
          const Divider(height: 24),
          ..._recordingOptionFields(channel),
          finalCaptionHistory(),
        ]),
      ),
    )),
  ]);

  Widget _mobileRecordingBar(SermonChannel channel, {required bool compact}) => Padding(
    padding: const EdgeInsets.only(top: 8, bottom: 8),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (microphoneRunning && !compact) ...[
        const SizedBox(height: 2),
        MicrophoneMeter(running: true, compact: true, showDiagnostics: false, slim: true),
        const SizedBox(height: 6),
      ],
      Row(children: [
        Expanded(flex: 6, child: FilledButton.icon(
          key: const Key('mobileRecordToggle'),
          style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
            minimumSize: const Size(0, 48), textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
          onPressed: !recordingClock.finalized && _canToggleMic(channel) ? _toggleMic : null,
          icon: Icon(microphoneRunning ? Icons.pause_rounded : Icons.mic_rounded, size: 19),
          label: FittedBox(fit: BoxFit.scaleDown, child: Text(_recordingLabel(channel))),
        )),
        const SizedBox(width: 8),
        Expanded(flex: 5, child: OutlinedButton.icon(
          key: const Key('endTranscription'),
          style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
            minimumSize: const Size(0, 48), textStyle: const TextStyle(fontSize: 13)),
          onPressed: busy ? null : _endTranscription,
          icon: const Icon(Icons.stop_circle_outlined, size: 18),
          label: const FittedBox(fit: BoxFit.scaleDown, child: Text('End & save')),
        )),
      ]),
    ]),
  );

  Widget _transcriptField({bool mobile = false}) => TextField(
            key: const Key('speakerContinuousTranscript'),
            controller: transcript,
            scrollController: transcriptScroll,
            textAlignVertical: TextAlignVertical.top,
            readOnly: true,
            showCursor: false,
            expands: true,
            minLines: null,
            maxLines: null,
            keyboardType: TextInputType.multiline,
            style: mobile ? context.sermoType.reading.copyWith(fontSize: 22, height: 1.6) : context.sermoType.reading,
            decoration: InputDecoration(
              hintText: 'Your live transcript will appear here as you speak…',
              alignLabelWithHint: true,
              border: const OutlineInputBorder(),
              contentPadding: EdgeInsets.all(mobile ? 12 : 18),
            ),
          );

  List<Widget> _microphoneFields() => [
        DropdownButtonFormField<String>(
          key: ValueKey('microphoneInput-$selectedMicrophone'),
          initialValue: selectedMicrophone,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Microphone', prefixIcon: Icon(Icons.mic_none_rounded)),
          items: [
            const DropdownMenuItem(value: '', child: Text('System default', overflow: TextOverflow.ellipsis)),
            for (final entry in microphones.entries)
              if (entry.key.isNotEmpty) DropdownMenuItem(value: entry.key, child: Text(entry.value, overflow: TextOverflow.ellipsis)),
          ],
          onChanged: microphoneRunning || busy || loadingMicrophones ? null : (value) {
            final choice = value ?? '';
            MicBridge.selectInput(choice);
            setState(() => selectedMicrophone = choice);
          },
        ),
        if (microphoneError != null) ...[
          const SizedBox(height: 8),
          InfoBanner(microphoneError!, warning: true),
        ],
        if (loadingMicrophones || microphones.isEmpty || microphoneError != null)
          TextButton.icon(
            onPressed: microphoneRunning || busy || loadingMicrophones ? null : () => _loadMicrophones(requestAccess: true),
            icon: const Icon(Icons.mic_none_rounded, size: 17),
            label: Text(loadingMicrophones ? 'Checking microphone…' : 'Allow microphone access'),
          ),
  ];

  List<Widget> _recordingOptionFields(SermonChannel channel) => [
      Align(alignment: Alignment.centerLeft, child: TextButton.icon(
        onPressed: microphoneRunning || busy || loadingMicrophones ? null : () => _loadMicrophones(requestAccess: true),
        icon: const Icon(Icons.refresh_rounded, size: 17),
        label: const Text('Refresh microphones'),
      )),
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        dense: true,
        title: const Text('Reduce room noise'),
        subtitle: const Text('Reduces noise and echo; other voices may still be captured.'),
        value: speakerFocus,
        onChanged: microphoneRunning || busy || !speakerFocusAvailable ? null : (enabled) {
          final applied = MicBridge.setSpeakerFocus(enabled);
          setState(() {
            speakerFocusAvailable = applied;
            if (applied) speakerFocus = enabled;
          });
        },
      ),
      if (!speakerFocusAvailable)
        const InfoBanner('Noise reduction is unavailable. Reload the page to try again.', warning: true),
      const Divider(height: 24),
      const Align(alignment: Alignment.centerLeft, child: Text('Prepared text', style: TextStyle(fontWeight: FontWeight.w600))),
      const SizedBox(height: 8),
      TextField(
        key: const Key('speakerOriginalText'),
        controller: source,
        enabled: !busy && channel.status == 'live',
        keyboardType: TextInputType.multiline,
        minLines: 3,
        maxLines: 8,
        decoration: const InputDecoration(hintText: 'Enter or paste text to publish…', alignLabelWithHint: true),
      ),
      const SizedBox(height: 8),
      SizedBox(width: double.infinity, child: OutlinedButton.icon(
        onPressed: busy || channel.status != 'live' || source.text.trim().isEmpty ? null : _publishOriginalText,
        icon: const Icon(Icons.publish_rounded),
        label: const Text('Publish text'),
      )),
  ];

  /// A single text surface. OpenAI partials update the end of the transcript;
  /// finalized segments are appended once by ChannelController.
  Widget _liveWorkspace({required bool desktop}) => StudioPanel(
    padding: const EdgeInsets.all(18),
    highlighted: true,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          const Expanded(child: SectionHeading('Live transcript')),
          Text('Follow', style: TextStyle(color: context.studioColors.muted, fontSize: 13)),
          Switch.adaptive(value: followTranscript, onChanged: (value) {
            setState(() => followTranscript = value);
            if (value) {
              _syncTranscript();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && transcriptScroll.hasClients) {
                  transcriptScroll.jumpTo(transcriptScroll.position.maxScrollExtent);
                }
              });
            }
          }),
        ]),
        const SizedBox(height: 12),
        SizedBox(
          height: desktop ? 540 : 390,
          child: _transcriptField(),
        ),
        finalCaptionHistory(),
      ],
    ),
  );

  Widget finalCaptionHistory() {
    final channel = controller.channel ?? widget.channel;
    if (channel.segments.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: const Text('Caption corrections'),
        initiallyExpanded: false,
        children: [
          for (final segment in channel.segments.reversed.take(30))
            CaptionCard(
              segment: segment,
              language: channel.sourceLanguage,
              onEdit: () => _revise(segment, channel.sourceLanguage),
            ),
        ],
      ),
    );
  }

  Widget _broadcastPanel(SermonChannel channel) => StudioPanel(
    padding: const EdgeInsets.all(18),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SectionHeading('Recording'),
      const SizedBox(height: 16),
      if (channel.status != 'ended') ...[
        ..._microphoneFields(),
        const SizedBox(height: 12),
        MicrophoneMeter(running: microphoneRunning, compact: true, showDiagnostics: false),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: recordingClock.finalized || busy || loadingMicrophones || channel.status != 'live' || (!controller.connected && !microphoneRunning) ? null : _toggleMic,
          icon: Icon(microphoneRunning ? Icons.pause_rounded : Icons.mic_rounded),
          label: Text(microphoneRunning ? 'Pause recording'
              : hasStartedRecording || channel.segments.isNotEmpty ? 'Resume recording' : 'Start recording'),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          key: const Key('endTranscription'),
          onPressed: busy ? null : _endTranscription,
          icon: const Icon(Icons.stop_circle_outlined),
          label: const Text('End & save'),
        ),
        const SizedBox(height: 12),
        const Divider(height: 1),
        _recordingOptions(channel),
      ] else ...[
        InfoBanner(archiveNotice ?? 'Recording ended. Check the save status before leaving.',
          warning: archiveState == 'failed' || archiveState == 'disabled'),
        if (archiveState != 'saved' && archiveState != 'empty') ...[
          const SizedBox(height: 12),
          if (archiveState == 'failed')
            FilledButton.icon(onPressed: busy ? null : () => _checkArchive(retry: true),
              icon: const Icon(Icons.refresh_rounded), label: const Text('Retry save'))
          else
            OutlinedButton(onPressed: busy ? null : () => _checkArchive(), child: const Text('Check save status')),
        ],
        if (archiveState == 'saved' || archiveState == 'empty') ...[
          const SizedBox(height: 12),
          OutlinedButton(onPressed: busy ? null : () => Navigator.of(context).pop(), child: const Text('Done')),
        ],
      ],
    ]),
  );

  Widget _recordingOptions(SermonChannel channel) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    childrenPadding: const EdgeInsets.only(bottom: 8),
    title: const Text('Recording options'),
    initiallyExpanded: false,
    children: _recordingOptionFields(channel),
  );

  Widget _sharePanel({bool showHeading = true}) => StudioPanel(
    padding: const EdgeInsets.all(18),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (showHeading) ...[
        const SectionHeading('Invite listeners'),
        const SizedBox(height: 8),
      ],
      Text('Scan to join in your preferred language.', style: TextStyle(color: context.studioColors.muted)),
      const SizedBox(height: 16),
      Center(child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
        child: QrImageView(data: shareUrl, version: QrVersions.auto, size: 168),
      )),
      const SizedBox(height: 16),
      OutlinedButton.icon(
        onPressed: () async {
          try {
            await Clipboard.setData(ClipboardData(text: shareUrl));
            if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Listener link copied')));
          } catch (_) {
            if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not copy link. Please try again.')));
          }
        },
        icon: const Icon(Icons.copy_rounded),
        label: const Text('Copy listener link'),
      ),
      const SizedBox(height: 10),
      OutlinedButton.icon(onPressed: _openProjection,
        icon: const Icon(Icons.connected_tv_rounded),
        label: const Text('Open projection mode')),
      TextButton(onPressed: _copyProjection, child: const Text('Copy projection link')),
      const SizedBox(height: 10),
      Text('No account required.', textAlign: TextAlign.center, style: TextStyle(color: context.studioColors.muted, fontSize: 13)),
    ]),
  );
}
