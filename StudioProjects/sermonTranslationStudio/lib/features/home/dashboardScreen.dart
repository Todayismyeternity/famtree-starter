import 'package:flutter/material.dart';

import '../../config/sermoBrand.dart';
import '../../models/channelModel.dart';
import '../../models/studioRecording.dart';
import '../../services/channelApi.dart';
import '../../services/studioDonationClient.dart';
import '../../services/donationReceipt.dart';
import '../../services/donationLinkStub.dart' if (dart.library.html) '../../services/donationLinkWeb.dart' as paymentLink;
import '../../services/studioPasswordClient.dart';
import '../../services/liveTranscriptText.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../account/accountPage.dart';
import '../donations/donationsPage.dart';
import '../donations/donationPrompt.dart';
import '../donations/donationReceiptPanel.dart';
import '../account/monthlySupporterPanel.dart';
import '../speaker/recordingSetupScreen.dart';
import '../transcripts/transcriptDetailScreen.dart';
import '../shared/recordingMetadataPanel.dart';
import '../../models/recordingMetadata.dart';
import '../transcripts/transcriptsPage.dart';
import '../transcripts/studioTranscriptScreen.dart';
import 'homeUsageSummary.dart';

/// Live channel state remains transient. Saved recording history comes from
/// the two owner-scoped IntegriByte Studio Workflow Views.
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key, required this.api, required this.onSignOut, this.onPasswordSessionEnded, this.donationClient});
  final ChannelApi api;
  final VoidCallback onSignOut;
  final StudioDonationClient? donationClient;
  final ValueChanged<StudioPasswordChangeOutcome>? onPasswordSessionEnded;

  @override
  State<DashboardScreen> createState() => DashboardScreenState();
}

enum DashboardPage { home, transcripts, account, donations }

class DashboardScreenState extends State<DashboardScreen> with WidgetsBindingObserver {
  final scaffoldKey = GlobalKey<ScaffoldState>();
  // Only transient, active-session channels use the SermonLive process store.
  final List<SermonChannel> recordings = [];
  List<StudioRecording> recentSaved = [];
  List<StudioRecording> archiveSaved = [];
  DashboardPage page = DashboardPage.home;
  StudioRecording? selectedTranscript;
  bool selectedSessionCopy = false;
  bool checking = false;
  bool recentLoading = false;
  bool usageLoading = false;
  HomeUsageSummary? homeUsage;
  bool archiveLoading = false;
  final List<StudioRecording> sessionCopies = [];
  bool archiveHasMore = true;
  int archiveOffset = 0;
  String? deletingTranscriptKey;
  final Set<String> deletedTranscriptKeys = {};
  String? recentError;
  String? archiveError;
  late final StudioDonationClient donationClient = widget.donationClient ?? StudioDonationClient(
    tokenProvider: widget.api.currentUserToken,
    receiptStore: _receiptStore(), requireReceiptStorage: widget.api.hasStudioSession,
  );
  DonationReceiptStore? _receiptStore() {
    final scope = donationStorageScope(widget.api.accessToken);
    return scope == null ? null : DonationReceiptStore(scope);
  }
  int donationNavigation = 0;
  bool donationDialogOpen = false;
  Route<bool>? donationRoute;
  VoidCallback? stopDonationFocus;
  bool focusStatusLoading = false;

  Future<void> refreshDonationOnFocus() async {
    if (!mounted || focusStatusLoading) return;
    focusStatusLoading = true;
    final entry = donationNavigation;
    DonationStatus? status;
    try {
      await donationClient.refreshReceipt();
      status = await donationClient.status();
    } catch (_) { /* Unknown: suppress solicitation. */ }
    finally { focusStatusLoading = false; }
    if (!mounted || entry != donationNavigation) return;
    final route = donationRoute;
    if ((status?.shouldPrompt != true || donationClient.hasUnresolvedGift) && route != null && route.isActive) {
      route.navigator?.removeRoute(route);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) refreshDonationOnFocus();
  }

  void requestDonationPrompt(DonationPromptReason reason) {
    final entry = ++donationNavigation;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || entry != donationNavigation || donationDialogOpen || donationClient.hasUnresolvedGift || ModalRoute.of(context)?.isCurrent != true) return;
      DonationStatus status;
      try { status = await donationClient.status(); }
      catch (_) { return; } // Unknown supporter status must never trigger a live solicitation.
      if (!mounted || entry != donationNavigation || donationDialogOpen || !status.shouldPrompt || donationClient.hasUnresolvedGift || ModalRoute.of(context)?.isCurrent != true) return;
      donationDialogOpen = true;
      bool? accepted;
      try { accepted = await showDonationPrompt(context, reason: reason, onRoute: (route) => donationRoute = route); }
      finally { donationDialogOpen = false; donationRoute = null; }
      if (mounted && entry == donationNavigation && accepted == true) selectPage(DashboardPage.donations);
    });
  }

  @override
  void dispose() {
    stopDonationFocus?.call();
    WidgetsBinding.instance.removeObserver(this);
    if (widget.donationClient == null) donationClient.dispose();
    super.dispose();
  }

  SermonChannel? get latestRecording => recordings.isEmpty ? null : recordings.first;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    stopDonationFocus = paymentLink.watchDonationFocus(refreshDonationOnFocus);
    loadRecentSaved();
    loadHomeUsage();
    if (donationClient.hasUnresolvedGift) refreshDonationOnFocus();
    else requestDonationPrompt(DonationPromptReason.home);
  }

  void selectPage(DashboardPage next) {
    final changed = next != page || selectedTranscript != null;
    if (changed) donationNavigation++;
    setState(() {
      page = next;
      selectedTranscript = null;
      selectedSessionCopy = false;
    });
    if (next == DashboardPage.transcripts && !archiveLoading) {
      loadArchive(reset: true);
    }
    if (changed && next == DashboardPage.account) refreshDonationOnFocus();
    if (changed && next == DashboardPage.home) {
      loadHomeUsage();
      requestDonationPrompt(DonationPromptReason.home);
    }
    if (changed && next == DashboardPage.transcripts) requestDonationPrompt(DonationPromptReason.transcripts);
  }

  Future<void> loadRecentSaved() async {
    if (recentLoading || deletingTranscriptKey != null) return;
    setState(() { recentLoading = true; recentError = null; });
    try {
      final page = await widget.api.queryStudioView('sermon_home_recent_channels', limit: 2);
      if (mounted) setState(() => recentSaved = page.items.where((row) => !deletedTranscriptKeys.contains(row.channelKey)).take(2).toList());
    } catch (exception) {
      if (mounted) setState(() => recentError = exception.toString());
    } finally {
      if (mounted) setState(() => recentLoading = false);
    }
  }

  Future<void> loadHomeUsage() async {
    if (!mounted || usageLoading) return;
    setState(() => usageLoading = true);
    try {
      final response = await widget.api.accountUsage();
      if (mounted) setState(() => homeUsage = HomeUsageSummary.fromResponse(response));
    } catch (_) {
      if (mounted) setState(() => homeUsage = null);
    } finally {
      if (mounted) setState(() => usageLoading = false);
    }
  }

  Future<void> loadArchive({bool reset = false}) async {
    if (archiveLoading || deletingTranscriptKey != null || !reset && !archiveHasMore) return;
    final offset = reset ? 0 : archiveOffset;
    setState(() { archiveLoading = true; archiveError = null; });
    try {
      final result = await widget.api.queryStudioView('sermon_channel_history',
          limit: 18, offset: offset);
      if (!mounted) return;
      setState(() {
        final visible = result.items.where((row) => !deletedTranscriptKeys.contains(row.channelKey)).toList();
        archiveSaved = reset ? visible : [...archiveSaved, ...visible];
        archiveOffset = offset + result.items.length;
        archiveHasMore = result.hasMore;
      });
    } catch (exception) {
      if (mounted) setState(() { archiveError = exception.toString(); });
    } finally {
      if (mounted) setState(() => archiveLoading = false);
    }
  }

  Future<void> deleteSavedTranscript(StudioRecording recording) async {
    final key = recording.channelKey;
    if (key == null || deletingTranscriptKey != null || archiveLoading || recentLoading || checking) return;
    // Reserve before opening the dialog to avoid repeated confirmation requests.
    setState(() => deletingTranscriptKey = key);
    bool removed = false;
    try {
      final confirmed = await showDialog<bool>(context: context, builder: (dialogContext) => AlertDialog(
        title: const Text('Delete saved transcript?'),
        content: Text('Permanently delete the transcript and its captions for "${recording.title ?? 'Recording'}"? Credit and usage history will be preserved.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          FilledButton.icon(onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.delete_outline), label: const Text('Delete')),
        ],
      ));
      if (!mounted || confirmed != true) return;
      await widget.api.deleteTranscript(key);
      if (!mounted) return;
      setState(() {
        deletedTranscriptKeys.add(key);
        archiveSaved.removeWhere((row) => row.channelKey == key);
        recentSaved.removeWhere((row) => row.channelKey == key);
        sessionCopies.removeWhere((row) => row.channelKey == key);
        recordings.removeWhere((row) => row.id == key);
        if (selectedTranscript?.channelKey == key) {
          selectedTranscript = null;
          selectedSessionCopy = false;
        }
        archiveHasMore = true;
        archiveOffset = 0;
      });
      removed = true;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Transcript deleted.')));
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(
        error is ChannelApiException && error.statusCode == 409 ? error.message : 'Deletion not confirmed. Retry the same recording.')));
    } finally {
      if (mounted) setState(() => deletingTranscriptKey = null);
      if (mounted && removed) await Future.wait([loadRecentSaved(), loadArchive(reset: true)]);
    }
  }

  Future<void> startNewRecording() async {
    donationNavigation++;
    bool completed = false;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => RecordingSetupScreen(
        api: widget.api,
        onCompleted: () => completed = true,
        onCreated: (channel) {
          if (mounted) setState(() => recordings.insert(0, channel));
        },
      ),
    ));
    if (!mounted) return;
    // Setup closes after SpeakerScreen returns. Always refresh the archive on Home.
    setState(() {
      page = DashboardPage.home;
      selectedTranscript = null;
      selectedSessionCopy = false;
    });
    // A completed recording and its return to Home share one prompt.
    requestDonationPrompt(completed ? DonationPromptReason.recordingEnded : DonationPromptReason.home);
    await refreshLiveSession();
    if (!mounted) return;
    final finished = latestRecording;
    if (finished != null && finished.status == 'ended') {
      final text = composeLiveTranscript(finished, null);
      if (text.trim().isNotEmpty) {
        Map<String, dynamic> metadata = {};
        try {
          final archive = await widget.api.archiveStatus(finished.id);
          final value = archive['recording_metadata'];
          if (value is Map) metadata = {for (final field in recordingMetadataFields)
            if (value.containsKey(field)) field: value[field]};
        } catch (_) { /* Session copy remains usable if timing is unavailable. */ }
        if (!mounted) return;
        setState(() {
          sessionCopies.removeWhere((copy) => copy.channelKey == finished.id);
          sessionCopies.insert(0, StudioRecording({
            'channel_key': finished.id, 'sermon_title': finished.title,
            'scripture_reference': finished.passage, 'source_language': finished.sourceLanguage,
            'source_text': text, 'speaker_display_name': finished.speaker,
            ...metadata,
          }, sessionTimingOnly: metadata.keys.any((key) => key.startsWith('recording_'))));
        });
      }
    }
    await Future.wait([loadRecentSaved(), loadArchive(reset: true), loadHomeUsage()]);
  }

  Future<void> refreshLiveSession() async {
    if (recordings.isEmpty || checking || deletingTranscriptKey != null) return;
    setState(() => checking = true);
    final latest = recordings.first;
    try {
      final updated = await widget.api.getChannel(latest.id);
      if (mounted) setState(() => recordings[0] = updated);
    } catch (_) {
      // A restarted SermonLive runtime can lose its transient channel snapshot.
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  void openTranscript(SermonChannel channel) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => TranscriptDetailScreen(api: widget.api, recording: channel),
    ));
  }

  StudioRecording _withSessionTiming(StudioRecording recording) {
    for (final copy in sessionCopies) {
      if (copy.channelKey == recording.channelKey) return recording.withSessionTiming(copy);
    }
    return recording;
  }

  Future<StudioRecording?> _loadTranscriptDetail(String key) async {
    final detail = await widget.api.queryTranscriptDetail(key);
    return detail == null ? null : _withSessionTiming(detail);
  }

  void openSavedTranscript(StudioRecording recording, {bool sessionCopy = false}) {
    if (recording.channelKey != null && (deletingTranscriptKey == recording.channelKey || deletedTranscriptKeys.contains(recording.channelKey))) return;
    final changed = page != DashboardPage.transcripts || !identical(selectedTranscript, recording);
    setState(() {
      page = DashboardPage.transcripts;
      selectedTranscript = sessionCopy ? recording : _withSessionTiming(recording);
      selectedSessionCopy = sessionCopy;
    });
    if (changed) requestDonationPrompt(DonationPromptReason.transcripts);
  }

  void closeSavedTranscript() {
    donationNavigation++;
    setState(() {
      selectedTranscript = null;
      selectedSessionCopy = false;
    });
    if (archiveSaved.isEmpty && !archiveLoading) loadArchive(reset: true);
    requestDonationPrompt(DonationPromptReason.transcripts);
  }

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 760;
    return Scaffold(
      key: scaffoldKey,
      body: SafeArea(child: Column(children: [
        DashboardTopNavigation(
          page: page, onSelect: selectPage,
          isLive: latestRecording?.status.toLowerCase() == 'live',
          onSignOut: () { donationNavigation++; widget.onSignOut(); },
        ),
        Expanded(child: _mainContent(narrow: narrow)),
      ])),
    );
  }

  Widget _mainContent({required bool narrow}) => SingleChildScrollView(
    key: ValueKey(selectedTranscript ?? page),
    padding: EdgeInsets.fromLTRB(narrow ? 16 : 32, narrow ? 18 : 32,
      narrow ? 16 : 32, 40),
    child: Center(child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: page == DashboardPage.home ? 1440 : 1060),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        DonationReceiptPanel(client: donationClient),
        if (DashboardTopNavigation.isCompact(context, MediaQuery.sizeOf(context).width) &&
            (page == DashboardPage.home || page == DashboardPage.transcripts))
          Padding(padding: const EdgeInsets.only(bottom: 12), child: Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(key: const Key('dashboardDonate'),
              onPressed: () => selectPage(DashboardPage.donations),
              icon: const Icon(Icons.favorite_border_rounded), label: const Text('Donate')),
          )),
        if (page == DashboardPage.home) _home(),
        if (page == DashboardPage.transcripts && selectedTranscript != null)
          StudioTranscriptScreen(
            key: ObjectKey(selectedTranscript), recording: selectedTranscript!,
            sessionCopy: selectedSessionCopy,
            loadDetail: _loadTranscriptDetail,
            onBack: closeSavedTranscript,
          ),
        if (page == DashboardPage.transcripts && selectedTranscript == null) TranscriptsPage(
          recordings: archiveSaved.map(_withSessionTiming).toList(), loading: archiveLoading, error: archiveError,
          deletingKey: deletingTranscriptKey, deleteEnabled: !archiveLoading && !recentLoading && !checking && deletingTranscriptKey == null,
          onDeleteRecording: deleteSavedTranscript,
          activeKeys: recordings.where((row) => row.status != 'ended').map((row) => row.id).toSet(),
          sessionCopies: sessionCopies.where((copy) => !archiveSaved.any((row) =>
            row.channelKey == copy.channelKey)).toList(),
          onOpenRecording: openSavedTranscript,
          onOpenSessionCopy: (copy) => openSavedTranscript(copy, sessionCopy: true),
          hasMore: archiveHasMore, onLoadMore: () => loadArchive(),
          onRetry: () => loadArchive(reset: true)),
        if (page == DashboardPage.account) ...[
          AccountPage(api: widget.api, onPasswordSessionEnded: widget.onPasswordSessionEnded),
          const SizedBox(height: 15),
          MonthlySupporterPanel(client: donationClient, onDonate: () => selectPage(DashboardPage.donations)),
        ],
        if (page == DashboardPage.donations) DonationsPage(client: donationClient),
      ]),
    )),
  );

  Widget _home() {
    final speakerName = widget.api.speakerName?.trim() ?? '';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _welcomePanel(speakerName),
      const SizedBox(height: 24),
      _broadcastPanel(),
      const SizedBox(height: 28),
      HomeUsagePanel(summary: homeUsage, loading: usageLoading,
        onRefresh: loadHomeUsage, onAccount: () => selectPage(DashboardPage.account)),
      const SizedBox(height: 28),
      Wrap(alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Text('Recent recordings', style: context.sermoType.title.copyWith(fontSize: 24)),
        Wrap(children: [
          TextButton(onPressed: recentLoading ? null : loadRecentSaved, child: const Text('Refresh')),
          TextButton(onPressed: () => selectPage(DashboardPage.transcripts), child: const Text('View all transcripts')),
        ]),
      ]),
      const SizedBox(height: 8),
      Text('Your two most recent saved recordings.', style: TextStyle(color: context.studioColors.muted, fontSize: 16)),
      const SizedBox(height: 12),
      if (sessionCopies.any((copy) => !recentSaved.any((saved) => saved.channelKey == copy.channelKey))) ...[
        OutlinedButton.icon(onPressed: () => selectPage(DashboardPage.transcripts),
          icon: const Icon(Icons.menu_book_outlined), label: const Text('View latest session transcript')),
        const SizedBox(height: 12),
      ],
      if (recentLoading) const LinearProgressIndicator(),
      if (recentError != null) const InfoBanner('Saved recordings are unavailable. Refresh to try again.', warning: true),
      if (!recentLoading && recentError == null)
        if (recentSaved.isEmpty) _recentRecording(null)
        else LayoutBuilder(builder: (context, bounds) {
          final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
          final cards = recentSaved.take(2).map(_withSessionTiming).map(_recentRecording).toList();
          if (bounds.maxWidth < 780 * scale || cards.length == 1) {
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              for (var i = 0; i < cards.length; i++) ...[if (i > 0) const SizedBox(height: 12), cards[i]],
            ]);
          }
          return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(child: cards[0]), const SizedBox(width: 16), Expanded(child: cards[1]),
          ]);
        }),
    ]);
  }

  Widget _welcomePanel(String speakerName) => Column(
    crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('Your workspace', style: TextStyle(color: context.studioColors.gold,
        fontSize: 16, fontWeight: FontWeight.w700)),
      const SizedBox(height: 8),
      Text(speakerName.isEmpty ? 'Welcome to ${SermoBrand.name}' : 'Welcome back, $speakerName',
        style: context.sermoType.heading.copyWith(fontSize: 32)),
      const SizedBox(height: 8),
      Text(SermoBrand.tagline, style: TextStyle(color: context.studioColors.muted, fontSize: 18, height: 1.5)),
    ],
  );

  Widget _broadcastPanel() => StudioPanel(highlighted: true, padding: const EdgeInsets.all(28),
    child: LayoutBuilder(builder: (context, bounds) {
      final introduction = Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _MetricIcon(Icons.mic_rounded), const SizedBox(width: 16),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Start a new broadcast', style: context.sermoType.heading.copyWith(fontSize: 30)),
          const SizedBox(height: 8),
          Text('Record your message and let listeners follow live in their own language.',
            style: TextStyle(color: context.studioColors.parchment, fontSize: 18, height: 1.5)),
          const SizedBox(height: 8),
          Text('Choose your language and microphone during setup.',
            style: TextStyle(color: context.studioColors.muted, fontSize: 16, height: 1.5)),
        ])),
      ]);
      final action = FilledButton.icon(key: const Key('dashboardNewRecording'), onPressed: startNewRecording,
        icon: const Icon(Icons.mic_rounded, size: 24),
        label: const Text('Start new recording', textAlign: TextAlign.center),
        style: FilledButton.styleFrom(minimumSize: const Size(48, 60),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
          textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)));
      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
      if (bounds.maxWidth < 850 * scale) return Column(crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [introduction, const SizedBox(height: 24), action]);
      return Row(children: [Expanded(child: introduction), const SizedBox(width: 28),
        action]);
    }),
  );

  Widget _recentRecording(StudioRecording? saved) => StudioPanel(
    padding: const EdgeInsets.all(20), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _MetricIcon(Icons.description_outlined),
      const SizedBox(width: 16),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(saved?.title ?? (saved == null ? 'No saved recordings yet' : 'Recording'),
          style: context.sermoType.title.copyWith(fontSize: 21)),
        if (saved != null && saved.sourceLanguage != null) ...[
          const SizedBox(height: 6),
          Wrap(spacing: 12, runSpacing: 4, children: [
            if (saved.sourceLanguage != null)
              Text(languageName(saved.sourceLanguage!), style: TextStyle(color: context.studioColors.muted, fontSize: 16)),
          ]),
        ],
        if (saved?.passage != null) ...[
          const SizedBox(height: 6),
          Text(saved!.passage!, style: TextStyle(color: context.studioColors.gold, fontSize: 16)),
        ],
        if (saved != null) RecordingMetadataPanel(recording: saved, compact: true),
        if (saved?.preview != null) ...[
          const SizedBox(height: 8),
          Text(saved!.preview!, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: TextStyle(color: context.studioColors.parchment, height: 1.5, fontSize: 16)),
        ],
        if (saved?.status != null) ...[
          const SizedBox(height: 8),
          Text(saved!.status!, style: TextStyle(color: context.studioColors.muted, fontSize: 16)),
        ],
        if (saved != null) ...[
          const SizedBox(height: 12),
          OutlinedButton.icon(onPressed: () => openSavedTranscript(saved),
            icon: const Icon(Icons.menu_book_outlined), label: const Text('Open transcript')),
        ],
      ])),
    ]),
  );

}

/// Responsive workspace header. Navigation changes only the existing page state.
class DashboardTopNavigation extends StatelessWidget {
  const DashboardTopNavigation({super.key, required this.page, required this.onSelect,
    required this.onSignOut, required this.isLive});
  final DashboardPage page;
  final ValueChanged<DashboardPage> onSelect;
  final VoidCallback onSignOut;
  final bool isLive;

  static bool isCompact(BuildContext context, double width) =>
    width < 1160 * (MediaQuery.textScalerOf(context).scale(16) / 16).clamp(1.0, 3.0);

  static const labels = <DashboardPage, String>{
    DashboardPage.home: 'Home', DashboardPage.transcripts: 'Transcripts',
    DashboardPage.account: 'Account', DashboardPage.donations: 'Donations',
  };
  static const icons = <DashboardPage, IconData>{
    DashboardPage.home: Icons.home_outlined, DashboardPage.transcripts: Icons.description_outlined,
    DashboardPage.account: Icons.person_outline, DashboardPage.donations: Icons.favorite_border,
  };
  static Key navKey(DashboardPage destination) =>
    Key('dashboardNav${destination.name[0].toUpperCase()}${destination.name.substring(1)}');

  Widget _navButton(BuildContext context, DashboardPage destination) {
    final selected = page == destination;
    return Semantics(selected: selected, child: TextButton(
      key: navKey(destination), onPressed: () => onSelect(destination),
      style: TextButton.styleFrom(
        foregroundColor: selected ? context.studioColors.gold : context.studioColors.text,
        backgroundColor: selected ? context.studioColors.gold.withValues(alpha: .10) : Colors.transparent,
        minimumSize: const Size(48, 52), padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: TextStyle(fontSize: 17, fontWeight: selected ? FontWeight.w700 : FontWeight.w500),
      ),
      child: Text(labels[destination]!, key: destination == DashboardPage.donations ? const Key('dashboardDonate') : null),
    ));
  }

  void _menuAction(String action) {
    if (action == 'signOut') { onSignOut(); return; }
    onSelect(DashboardPage.values.byName(action));
  }

  Widget _menu(BuildContext context, {required bool compact}) => PopupMenuButton<String>(
    key: Key(compact ? 'dashboardOpenMenu' : 'dashboardAccountMenu'),
    tooltip: compact ? 'Open navigation' : 'Account menu',
    icon: Icon(compact ? Icons.menu_rounded : Icons.account_circle_outlined, size: 28),
    onSelected: _menuAction,
    itemBuilder: (context) => [
      if (compact) ...[
        for (final destination in DashboardPage.values) PopupMenuItem<String>(
          key: navKey(destination), value: destination.name, height: 52,
          child: Row(children: [Icon(icons[destination], size: 23), const SizedBox(width: 12),
            Flexible(child: Text(labels[destination]!, style: TextStyle(fontSize: 17,
              fontWeight: page == destination ? FontWeight.w700 : FontWeight.w500))),
            if (page == destination) ...[const SizedBox(width: 8), const Icon(Icons.check, size: 20)],
          ])),
      ] else const PopupMenuItem(value: 'account', height: 52, child: Text('Account')),
      const PopupMenuDivider(),
      const PopupMenuItem(value: 'signOut', height: 52, child: Row(children: [
        Icon(Icons.logout_rounded), SizedBox(width: 12), Text('Sign out'),
      ])),
    ],
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, bounds) {
    final compact = isCompact(context, bounds.maxWidth);
    return Material(color: context.studioColors.surface, child: Container(
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: context.studioColors.border))),
      child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1440),
        child: Padding(padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 32, vertical: 10),
          child: Row(children: [
            if (compact) Expanded(child: ShellHeader(showAppearance: false, onHome: () => onSelect(DashboardPage.home)))
            else ...[
              SizedBox(width: 280, child: ShellHeader(showAppearance: false, onHome: () => onSelect(DashboardPage.home))),
              const Spacer(),
              for (final destination in DashboardPage.values) ...[
                _navButton(context, destination), const SizedBox(width: 4),
              ],
              const Spacer(),
              Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.circle, size: 9, color: isLive ? context.studioColors.mint : context.studioColors.muted),
                const SizedBox(width: 7), Text(isLive ? 'Live' : 'Idle', style: TextStyle(
                  color: isLive ? context.studioColors.mint : context.studioColors.muted, fontSize: 16)),
              ]),
              const SizedBox(width: 12),
            ],
            if (compact && isLive) Tooltip(message: 'Live session', child: Semantics(label: 'Live session',
              child: Icon(Icons.circle, size: 12, color: context.studioColors.mint))),
            const AppearanceMenu(),
            _menu(context, compact: compact),
          ]),
        ),
      )),
    ));
  });
}

class _MetricIcon extends StatelessWidget {
  const _MetricIcon(this.icon, {this.color = StudioColors.gold});
  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 44, height: 44,
    decoration: BoxDecoration(color: context.studioColors.elevated,
      borderRadius: BorderRadius.circular(8)),
    child: Icon(icon, size: 23, color: context.studioColors.resolve(color)),
  );
}
