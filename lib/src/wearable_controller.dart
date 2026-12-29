import 'dart:async';
import 'dart:collection';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio/audio_pipeline_coordinator.dart';
import 'audio/moss_audio.dart';
import 'audio/moss_conversation_archive.dart';
import 'audio/android_microphone_source.dart';
import 'audio/keyword_highlights.dart';
import 'audio/phone_microphone_session.dart';
import 'audio/saved_transcript_store.dart';
import 'audio/transcript_turn_state.dart';
import 'audio/conversation_analysis_service.dart';
import 'audio/shared_audio_export_store.dart';
import 'audio/speech_model.dart';
import 'audio/speech_model_preferences.dart';
import 'audio/transcript_correction_config.dart';
import 'audio/transcript_correction_supervisor.dart';
import 'audio/vad_worker.dart';
import 'audio/voice_memo_models.dart';
import 'audio/voice_memo_service.dart';
import 'background/app_runtime_coordinator.dart';
import 'background/background_service.dart';
import 'ble/ble_models.dart';
import 'ble/event_log_filter.dart';
import 'ble/g2_connection.dart';
import 'ble/g2_discovery.dart';
import 'ble/glasses_status_queue.dart';
import 'ble/r1_connection.dart';
import 'protocol/g2_protocol.dart';
import 'util/hex.dart';
import 'startup/startup_state.dart';
import 'websocket/agent_check_in_tracker.dart';
import 'websocket/agent_exchange_store.dart';
import 'websocket/g2_agent_history_state.dart';
import 'websocket/selected_agent_transcript_session.dart';
import 'websocket/voice_websocket_client.dart';
import 'websocket/voice_websocket_config.dart';
import 'websocket/voice_websocket_connections.dart';
import 'websocket/websocket_message_store.dart';

enum WearableGestureAction { ignore, finishMemo, requestAgentSummary }

enum AgentHistorySelectionMove { none, previous, next }

enum AgentDetailSwipeAction {
  none,
  focusBack,
  focusListen,
  previousPage,
  nextPage,
}

enum QueuedTranscriptTapAction { none, save, correctAndRoute }

enum AgentDetailTranscriptTapAction {
  none,
  ignore,
  activateListenMode,
  exitListenMode,
  finishSpeech,
  returnToSelector,
}

@visibleForTesting
G2GestureEvent simulatedR1GestureEvent(int type) {
  final name = switch (type) {
    0 => 'single_tap',
    1 => 'swipe_up',
    2 => 'swipe_down',
    3 => 'double_tap',
    _ => throw ArgumentError.value(type, 'type', 'must be between 0 and 3'),
  };
  return G2GestureEvent(type: type, source: 2, name: name);
}

const int simulatedAgentSelectorFixtureCount = 4;

@visibleForTesting
void openSimulatedAgentSelectorFixture(G2AgentHistoryState state, int fixture) {
  if (fixture < 0 || fixture >= simulatedAgentSelectorFixtureCount) {
    throw ArgumentError.value(
      fixture,
      'fixture',
      'must be between 0 and ${simulatedAgentSelectorFixtureCount - 1}',
    );
  }
  const agents = <String>['Pike', 'Nova', 'Vale', 'Reed', 'Moss'];
  final text = switch (fixture) {
    0 => const <String>[
      'Ready.',
      'Short status.',
      'Waiting for review.',
      'Finished.',
      'No action needed.',
      'Short memo.',
    ],
    1 => const <String>[
      'A deliberately long received update that wraps onto the second selector row and is safely ellipsized after that boundary.',
      'Another long response fills two measured rows while the surrounding agent entries remain complete during navigation.',
      'This synthetic progress message verifies that consecutive two-line blocks page without activating native scrolling.',
      'The fourth long update exercises a later window and keeps its selection marker aligned with the first rendered row.',
      'The final agent response remains readable across the page edge and never creates a ninth physical text row.',
      'A long memo uses the same two-line limit and stays complete while the selector window advances to its final entry.',
    ],
    2 => const <String>[
      'Short first response.',
      'A mixed-length response follows the short row and wraps onto a second measured line before safe ellipsis.',
      'line one\r\nline two\rline three with repeated     spacing that is normalized before wrapping',
      'OK.',
      'Another final mixed-length response validates backward paging across alternating one-line and two-line blocks.',
      'Mixed memo.',
    ],
    _ => const <String>[
      'WWWW WWWW WWWW WWWW WWWW WWWW WWWW WWWW WWWW WWWW WWWW WWWW',
      'iiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii iiiii',
      '1234567890 / 1234567890 / 1234567890 / 1234567890 / 1234567890 / 1234567890',
      '[] () {} -- :: ;; .. !! ?? repeated punctuation remains bounded and measurable on the display',
      'AnExactBoundaryCandidateUsesLongUnbrokenTextToVerifyPixelFittingAndSafeEllipsisAcrossTwoRows',
      'Memo WWWW iiiii 1234567890 punctuation -- bounded final selector entry.',
    ],
  };
  final now = DateTime.utc(2026, 1, 1, 12);
  state.open(
    agents: agents,
    exchanges: const <AgentExchangeView>[],
    messages: <AgentMessageView>[
      for (var index = 0; index < agents.length; index++)
        AgentMessageView(
          id: 'fixture-$fixture-${index + 1}',
          agent: agents[index],
          direction: AgentMessageDirection.received,
          message: text[index],
          updatedAt: now.subtract(Duration(minutes: index)),
        ),
    ],
    memo: text.last,
  );
}

@visibleForTesting
void openSimulatedAgentSendingFixture(G2AgentHistoryState state) {
  openSimulatedAgentSelectorFixture(state, 0);
  state
    ..selectNext()
    ..showSelectedDetail();
  if (!state.selectDetailListenMode() ||
      !state.beginTargetedSpeech('debug-sending') ||
      !state.finishTargetedSpeechCapture('debug-sending')) {
    throw StateError('Could not create the synthetic sending fixture.');
  }
}

final class _SelectedAgentSpeechRoute {
  const _SelectedAgentSpeechRoute({
    required this.endpointId,
    required this.agent,
    required this.source,
  });

  final String endpointId;
  final String agent;
  final String source;
}

/// Serializes display work and keeps only the newest page requested while a
/// BLE render is active.
final class CoalescedDisplayQueue {
  Object? _renderedKey;
  _QueuedDisplayRender? _active;
  _QueuedDisplayRender? _pending;
  Completer<void>? _idleCompleter;
  int _resetRevision = 0;

  Future<void> schedule({
    required Object key,
    required Future<void> Function() render,
    void Function(Object error)? onError,
  }) {
    final completion = Completer<void>();
    final guarded = completion.future.then<void>(
      (_) {},
      onError: (Object error) {
        onError?.call(error);
      },
    );

    final active = _active;
    if (active?.key == key) {
      _supersedePending();
      active!.completions.add(completion);
      return guarded;
    }
    final pending = _pending;
    if (pending?.key == key) {
      pending!.completions.add(completion);
      return guarded;
    }
    if (active == null && pending == null && _renderedKey == key) {
      completion.complete();
      return guarded;
    }

    _supersedePending();
    _pending = _QueuedDisplayRender(
      key: key,
      render: render,
      completions: <Completer<void>>[completion],
      resetRevision: _resetRevision,
    );
    if (_active == null) {
      _idleCompleter = Completer<void>();
      unawaited(_drain());
    }
    return guarded;
  }

  void reset() {
    _renderedKey = null;
    _resetRevision++;
    _supersedePending();
  }

  Future<void> waitForIdle() => _idleCompleter?.future ?? Future<void>.value();

  void _supersedePending() {
    final pending = _pending;
    _pending = null;
    if (pending == null) {
      return;
    }
    for (final completion in pending.completions) {
      if (!completion.isCompleted) {
        completion.complete();
      }
    }
  }

  Future<void> _drain() async {
    while (_pending != null) {
      final operation = _pending!;
      _pending = null;
      _active = operation;
      try {
        await operation.render();
        if (operation.resetRevision == _resetRevision) {
          _renderedKey = operation.key;
        }
        for (final completion in operation.completions) {
          if (!completion.isCompleted) {
            completion.complete();
          }
        }
      } on Object catch (error, stackTrace) {
        if (_renderedKey == operation.key) {
          _renderedKey = null;
        }
        for (final completion in operation.completions) {
          if (!completion.isCompleted) {
            completion.completeError(error, stackTrace);
          }
        }
      } finally {
        _active = null;
      }
    }
    final idleCompleter = _idleCompleter;
    _idleCompleter = null;
    if (idleCompleter != null && !idleCompleter.isCompleted) {
      idleCompleter.complete();
    }
  }
}

final class _QueuedDisplayRender {
  const _QueuedDisplayRender({
    required this.key,
    required this.render,
    required this.completions,
    required this.resetRevision,
  });

  final Object key;
  final Future<void> Function() render;
  final List<Completer<void>> completions;
  final int resetRevision;
}

WearableGestureAction resolveWearableGestureAction({
  required int gestureType,
  required bool memoActive,
}) {
  if (gestureType != 3) {
    return WearableGestureAction.ignore;
  }
  return memoActive
      ? WearableGestureAction.finishMemo
      : WearableGestureAction.requestAgentSummary;
}

AgentHistorySelectionMove resolveAgentHistorySelectionMove(int gestureType) {
  return switch (gestureType) {
    1 => AgentHistorySelectionMove.previous,
    2 => AgentHistorySelectionMove.next,
    _ => AgentHistorySelectionMove.none,
  };
}

AgentDetailSwipeAction resolveAgentDetailSwipeAction({
  required int gestureType,
  required bool isAgentDetail,
  required G2AgentDetailControl detailControl,
}) {
  final move = resolveAgentHistorySelectionMove(gestureType);
  if (isAgentDetail) {
    if (move == AgentHistorySelectionMove.previous &&
        detailControl == G2AgentDetailControl.listen) {
      return AgentDetailSwipeAction.focusBack;
    }
    if (move == AgentHistorySelectionMove.next &&
        detailControl == G2AgentDetailControl.back) {
      return AgentDetailSwipeAction.focusListen;
    }
  }
  return switch (move) {
    AgentHistorySelectionMove.previous => AgentDetailSwipeAction.previousPage,
    AgentHistorySelectionMove.next => AgentDetailSwipeAction.nextPage,
    AgentHistorySelectionMove.none => AgentDetailSwipeAction.none,
  };
}

QueuedTranscriptTapAction resolveQueuedTranscriptTapAction({
  required int gestureType,
  required bool memoActive,
  required String? queuedTranscript,
  bool canRoute = true,
}) {
  if (gestureType != 0 || memoActive || queuedTranscript == null) {
    return QueuedTranscriptTapAction.none;
  }
  return canRoute && transcriptBeginsWithWakeWord(queuedTranscript)
      ? QueuedTranscriptTapAction.correctAndRoute
      : QueuedTranscriptTapAction.save;
}

AgentDetailTranscriptTapAction resolveAgentDetailTranscriptTapAction({
  required int gestureType,
  required bool isAgentDetail,
  required G2AgentDetailControl detailControl,
  required bool listenModeSelected,
  required G2AgentDetailSpeechState? speechState,
}) {
  if (gestureType != 0) {
    return AgentDetailTranscriptTapAction.none;
  }
  if (speechState == G2AgentDetailSpeechState.sending) {
    return AgentDetailTranscriptTapAction.ignore;
  }
  if (!isAgentDetail) {
    return AgentDetailTranscriptTapAction.none;
  }
  if (detailControl == G2AgentDetailControl.back) {
    return AgentDetailTranscriptTapAction.returnToSelector;
  }
  if (!listenModeSelected) {
    return AgentDetailTranscriptTapAction.activateListenMode;
  }
  return speechState == G2AgentDetailSpeechState.listening
      ? AgentDetailTranscriptTapAction.finishSpeech
      : AgentDetailTranscriptTapAction.exitListenMode;
}

@visibleForTesting
Future<void> completeAgentRouteConsumers({
  required Future<void> Function() updateDisplay,
  Future<void> Function()? persistAcknowledgedMessage,
}) async {
  final operations = <Future<void>>[updateDisplay()];
  if (persistAcknowledgedMessage != null) {
    operations.add(persistAcknowledgedMessage());
  }
  await Future.wait(operations);
}

/// Gemma correction is an optional consumer of the durable transcript, so a
/// correction outage must not silently swallow a spoken command. A corrected
/// transcript always routes; an uncorrected one routes only when correction was
/// eligible and is permanently unavailable for this segment. Speech that was
/// never a correction candidate still stays out of the agent bridge.
@visibleForTesting
bool finalTranscriptCanRoute(FinalTranscriptDelivery delivery) =>
    switch (delivery.correctionOutcome) {
      TranscriptCorrectionOutcome.corrected => true,
      TranscriptCorrectionOutcome.unavailable => true,
      TranscriptCorrectionOutcome.ineligible => false,
    };

@visibleForTesting
VoiceWebSocketDeliveryMode deliveryModeForAgentRoute({
  required bool explicitlySelected,
}) => VoiceWebSocketDeliveryMode.queued;

base class WearableController extends ChangeNotifier
    with WidgetsBindingObserver {
  static const int _maximumSelectedAgentSpeechRoutes = 32;
  static const Duration defaultAgentCheckInTimeout = Duration(seconds: 30);
  static const Duration defaultAgentCheckInNoticeDuration = Duration(
    seconds: 2,
  );

  WearableController({
    FlutterReactiveBle? ble,
    SpeechModelPreferences speechModelPreferences =
        const SpeechModelPreferences(),
    SharedAudioExportStore? sharedAudioExportStore,
    WebSocketMessageStore? webSocketMessageStore,
    AgentExchangeStore? agentExchangeStore,
    VoiceWebSocketConfigStore? voiceWebSocketConfigStore,
    Duration agentCheckInTimeout = defaultAgentCheckInTimeout,
    Duration agentCheckInNoticeDuration = defaultAgentCheckInNoticeDuration,
  }) : _ble = ble ?? FlutterReactiveBle(),
       _agentCheckInTimeout = agentCheckInTimeout,
       _agentCheckInNoticeDuration = agentCheckInNoticeDuration,
       _speechModelPreferences = speechModelPreferences,
       _sharedAudioExportStore =
           sharedAudioExportStore ?? SharedAudioExportStore(),
       _webSocketMessageStore =
           webSocketMessageStore ?? WebSocketMessageStore(),
       _agentExchangeStore = agentExchangeStore ?? AgentExchangeStore() {
    _sharedAudioExportStore.addListener(_sharedStorageChanged);
    _runtime = AppRuntimeCoordinator(log: addLog);
    _voiceWebSocket = VoiceWebSocketConnections(
      configStore: voiceWebSocketConfigStore,
      onInboundEvent: _handleInboundWebSocketEvent,
    );
    _voiceWebSocket.addListener(_voiceWebSocketChanged);
    _conversationAnalysis = ConversationAnalysisService(
      log: addLog,
      onChanged: _safeNotify,
      sharedAudioExportStore: _sharedAudioExportStore,
    );
    _mossConversations = MossConversationArchive(
      sharedStore: _sharedAudioExportStore,
      speakerProfilesProvider: () => _conversationAnalysis.speakerProfiles,
      speakerMatchThresholdProvider: () =>
          _conversationAnalysis.speakerMatchThreshold,
      onChanged: _safeNotify,
      onStatus: (message, {bool isError = false}) =>
          addLog('Conversation', message, isError: isError),
    );
    _voiceMemo = VoiceMemoService(
      log: addLog,
      onChanged: _memoChanged,
      onNoteSaved: _scheduleVoiceMemoExport,
    );
    _audioPipeline = AudioPipelineCoordinator(
      log: addLog,
      onChanged: _safeNotify,
      onCaptureUnsafe: _handleUnsafeCapture,
      onQueuedTranscript: _handleQueuedTranscript,
      onFinalTranscript: _handleFinalTranscript,
      onFinalizedSpeechSegment: _handleFinalizedSpeechSegment,
      onMossDiarizationReady: _mossConversations.accept,
      onVadSpeechEvent: _handleVadSpeechEvent,
      correctionTermsProvider: () => <String>[
        if (!usesMoss) VoiceMemoService.wakePhrase,
        ..._voiceWebSocket.config.agentNames,
      ],
      hasConnectedAgentProvider: () => _voiceWebSocket.hasReadyEndpoint,
      targetConnectedProvider: _isCorrectionTargetConnected,
      isContinuousMemoActiveProvider: () => !usesMoss && _voiceMemo.isActive,
      onEmptyTranscript: _voiceMemo.discardSegment,
      explicitCorrectionEligibilityProvider: (segmentId) =>
          _selectedAgentSpeechRoutes.containsKey(segmentId),
      transcriptCollectionEligibilityProvider: (segmentId) =>
          _selectedAgentCollectionSegments.containsKey(segmentId),
      onCollectedTranscript: _handleCollectedTranscript,
      onRawTranscript: _handleRawTranscriptForKeywords,
      sharedAudioExportStore: _sharedAudioExportStore,
    );
    _microphone = PhoneMicrophoneSession(
      canStart: () => canStartMicrophone,
      requestPermission: _requestMicrophonePermission,
      prepareCapture: _audioPipeline.startMicrophoneCapture,
      startRecorder: () => _microphoneSource.start(
        onPcm: _audioPipeline.acceptMicrophonePcm,
        onFailure: () => unawaited(_stopFailedMicrophone()),
      ),
      stopRecorder: _microphoneSource.stop,
      finishCapture: _audioPipeline.stopMicrophoneCapture,
    );
    _microphone.addListener(_safeNotify);
    g2 = G2Connection(
      ble: _ble,
      log: addLog,
      onChanged: _connectionChanged,
      onAudioChanged: _audioChanged,
      onLc3Audio: _audioPipeline.acceptLc3,
      onUnexpectedDisconnect: _unexpectedG2Disconnect,
      onGesture: _handleG2Gesture,
    );
    _glassesStatusQueue = GlassesStatusQueue(
      isConnected: () => g2.isConnected,
      // Transcript and inbound-message text own the full-height page. Using
      // sendText here would keep it inside the two-row visualizer container.
      showPage: g2.showFullPageText,
      exitPage: g2.exitFullPageText,
      log: (message, {bool isError = false}) =>
          addLog('Glasses status', message, isError: isError),
    );
    r1 = R1Connection(ble: _ble, log: addLog, onChanged: _connectionChanged);
  }

  bool simulateR1GestureForDebug(int type) {
    final event = simulatedR1GestureEvent(type);
    final consumed = _handleG2Gesture(event);
    addLog(
      'R1 gesture simulation',
      '[WorkBench][DebugGesture] state=handled type=$type name=${event.name} '
          'consumed=$consumed history=${_agentHistory.mode.name}',
    );
    return consumed;
  }

  bool showAgentSelectorFixtureForDebug(int fixture) {
    if (_disposed ||
        !g2.isConnected ||
        _voiceMemo.isActive ||
        _agentHistoryOpening ||
        _agentHistoryClosing) {
      addLog(
        'R1 gesture simulation',
        '[WorkBench][DebugSelector] state=rejected fixture=$fixture',
        isError: true,
      );
      return false;
    }
    _agentHistoryWaitTimer?.cancel();
    _agentHistoryWaitTimer = null;
    _cancelAgentCheckIns();
    _agentHistoryGeneration++;
    openSimulatedAgentSelectorFixture(_agentHistory, fixture);
    _historyDisplayQueue.reset();
    _glassesStatusQueue.setPaused(true, owner: 'history');
    _syncSelectedAgentVadMode();
    final rows = _agentHistory.render().split('\n').length;
    _queueAgentHistoryDisplay();
    addLog(
      'R1 gesture simulation',
      '[WorkBench][DebugSelector] state=opened fixture=$fixture rows=$rows',
    );
    return true;
  }

  bool showAgentSendingFixtureForDebug() {
    if (_disposed ||
        !g2.isConnected ||
        _voiceMemo.isActive ||
        _agentHistoryOpening ||
        _agentHistoryClosing) {
      addLog(
        'R1 gesture simulation',
        '[WorkBench][DebugSending] state=rejected',
        isError: true,
      );
      return false;
    }
    _agentHistoryWaitTimer?.cancel();
    _agentHistoryWaitTimer = null;
    _cancelAgentCheckIns();
    _agentHistoryGeneration++;
    openSimulatedAgentSendingFixture(_agentHistory);
    _historyDisplayQueue.reset();
    _glassesStatusQueue.setPaused(true, owner: 'history');
    _syncSelectedAgentVadMode();
    _queueAgentHistoryDisplay();
    addLog('R1 gesture simulation', '[WorkBench][DebugSending] state=opened');
    return true;
  }

  final FlutterReactiveBle _ble;
  final SpeechModelPreferences _speechModelPreferences;
  final KeywordHighlightPreferences _keywordHighlightPreferences =
      const KeywordHighlightPreferences();
  final KeywordHighlights _keywordHighlights = KeywordHighlights();
  Timer? _keywordHighlightTimer;
  final SharedAudioExportStore _sharedAudioExportStore;
  final WebSocketMessageStore _webSocketMessageStore;
  final AgentExchangeStore _agentExchangeStore;
  late final AppRuntimeCoordinator _runtime;
  late final VoiceWebSocketConnections _voiceWebSocket;
  late final ConversationAnalysisService _conversationAnalysis;
  late final MossConversationArchive _mossConversations;
  late final VoiceMemoService _voiceMemo;
  late final AudioPipelineCoordinator _audioPipeline;
  final AndroidMicrophoneSource _microphoneSource = AndroidMicrophoneSource();
  late final PhoneMicrophoneSession _microphone;
  bool _deviceOperation = false;
  bool get supportsMicrophone => Platform.isAndroid;
  bool get microphoneOwnsInput => _microphone.ownsInput;
  bool get microphoneActive => _microphone.recording;
  int get audioActivityLevel =>
      microphoneActive ? _audioPipeline.microphoneLevel : g2.audioActivityLevel;
  bool get microphoneReceivingAudio =>
      microphoneActive &&
      _audioPipeline.lastMicrophonePcmAt != null &&
      DateTime.now().difference(_audioPipeline.lastMicrophonePcmAt!).inSeconds <
          3;
  MicrophonePhase get microphonePhase => _microphone.phase;
  bool get canStartMicrophone =>
      supportsMicrophone &&
      !_disposed &&
      !_deviceOperation &&
      !scanning &&
      g2.state == LinkState.disconnected &&
      !_microphone.ownsInput &&
      _audioPipeline.canCapturePcm;
  String? get microphoneStatus => switch (_microphone.phase) {
    MicrophonePhase.off => null,
    MicrophonePhase.starting => 'Starting phone microphone…',
    MicrophonePhase.recording => 'Phone microphone active',
    MicrophonePhase.stopping => 'Stopping phone microphone…',
    MicrophonePhase.error => _microphone.error,
  };

  Future<void> _requestMicrophonePermission() async {
    if (!supportsMicrophone || _lifecycleState != AppLifecycleState.resumed) {
      throw StateError('Open Work Bench on Android to start the microphone.');
    }
    final status = await Permission.microphone.request();
    if (!status.isGranted) {
      throw StateError(
        status.isPermanentlyDenied
            ? 'Allow microphone access in Android app settings.'
            : 'Allow microphone access to use phone audio.',
      );
    }
    // Let Android restore window focus after dismissing the permission dialog.
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }

  Future<void> toggleMicrophone() =>
      microphoneOwnsInput ? _microphone.stop() : _microphone.start();

  Future<void> _stopFailedMicrophone() async {
    addLog(
      'Microphone',
      '[WorkBench][Microphone] state=failed capture=stopping',
      isError: true,
    );
    try {
      await _microphone.stop(failed: true);
    } on Object {
      // The session exposes a safe, actionable status; no audio enters logs.
    }
  }

  late final G2Connection g2;
  late final GlassesStatusQueue _glassesStatusQueue;
  late final R1Connection r1;
  StreamSubscription<BleStatus>? _statusSubscription;
  StreamSubscription<DiscoveredDevice>? _scanSubscription;
  Timer? _scanTimer;
  Timer? _notifyTimer;
  Timer? _audioNotifyTimer;
  Timer? _backgroundNotifyTimer;
  Future<void> _memoDisplayTail = Future<void>.value();
  Future<void> _memoExportTail = Future<void>.value();
  Future<void> _webSocketExportTail = Future<void>.value();
  final CoalescedDisplayQueue _historyDisplayQueue = CoalescedDisplayQueue();
  final G2AgentHistoryState _agentHistory = G2AgentHistoryState();
  final LinkedHashMap<String, _SelectedAgentSpeechRoute>
  _selectedAgentSpeechRoutes =
      LinkedHashMap<String, _SelectedAgentSpeechRoute>();
  final Map<String, SelectedAgentTranscriptSession>
  _selectedAgentCollectionSegments = <String, SelectedAgentTranscriptSession>{};
  final Map<String, Future<void>> _selectedAgentPreviewPumps =
      <String, Future<void>>{};
  final Map<String, TranscriptCorrectionPreviewResult>
  _selectedAgentPreviewResults = <String, TranscriptCorrectionPreviewResult>{};
  final Map<String, Future<void>> _selectedAgentSubmissions =
      <String, Future<void>>{};
  final _savedTranscriptStore = SavedTranscriptStore();
  final Set<String> _transcriptDeliveries = <String>{};
  final Set<String> _manualTranscriptCorrections = <String>{};
  SelectedAgentTranscriptSession? _selectedAgentListenSession;
  int _selectedAgentListenSessionRevision = 0;
  Timer? _selectedAgentTranscriptionBlinkTimer;
  bool _selectedAgentTranscriptionIndicatorVisible = true;
  Timer? _agentHistoryWaitTimer;
  final AgentCheckInTracker _agentCheckIns = AgentCheckInTracker();
  final Map<String, Timer> _agentCheckInTimers = <String, Timer>{};
  final Duration _agentCheckInTimeout;
  final Duration _agentCheckInNoticeDuration;
  bool _agentExchangeStoreReady = false;
  bool _agentHistoryOpening = false;
  bool _agentHistoryClosing = false;
  bool _isLoadingAgentMessages = false;
  int _agentHistoryGeneration = 0;
  int _agentMessageRefreshGeneration = 0;
  bool _disposed = false;
  bool _g2UnexpectedlyDisconnected = false;
  bool _g2WasConnected = false;
  bool _r1WasConnected = false;
  bool _linkingController = false;
  bool _sharedMessageViewActive = false;
  bool? _runtimeSessionActive;
  String? _lastControllerLinkKey;
  String? _announcedFinalizedMemoId;
  String? _agentMessageError;
  List<AgentMessageView> _agentMessages = const <AgentMessageView>[];
  VoiceWebSocketSharedSettings _restoredVoiceWebSocketSettings =
      VoiceWebSocketSharedSettings.empty;
  SpeechModelDefinition _selectedSpeechModel = defaultSpeechModel();
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;

  static const Duration _audioUiFrameInterval = Duration(milliseconds: 33);
  static const Duration _webSocketExportTimeout = Duration(seconds: 10);
  static const int _maximumLogEntries = 30;
  static const int _memoryPressureLogEntries = _maximumLogEntries;
  static const int _maximumLogMessageCharacters = 2048;

  BleStatus bleStatus = BleStatus.unknown;
  bool get bluetoothOff => bleStatus == BleStatus.poweredOff;
  bool scanning = false;
  String? rememberedG2Serial;
  String? rememberedR1Id;
  final _g2Discovery = G2Discovery();
  static const _savedG2Pair = 'g2_bonded_endpoints_v1';
  final Map<String, DiscoveredDevice> _r1ById = <String, DiscoveredDevice>{};
  final Set<String> _loggedR1Advertisements = <String>{};
  final List<PooledLog> logs = <PooledLog>[];

  StartupSnapshot get startup => _audioPipeline.startup;
  bool get canConnect => _audioPipeline.canConnect && !microphoneOwnsInput;
  String? get audioFolder => _audioPipeline.audioFolder;
  SharedAudioFolder? get sharedAudioFolder => _sharedAudioExportStore.folder;
  bool get supportsSharedAudioFolder => _sharedAudioExportStore.isSupported;
  bool get isExportingSharedAudio => _audioPipeline.isExportingSharedAudio;
  String? get sharedAudioExportError => _audioPipeline.sharedExportError;
  int get sharedExportedFiles => _audioPipeline.sharedExportedFiles;
  List<SharedTranscript> get sharedTranscripts =>
      _savedTranscriptStore.history(_sharedAudioExportStore.transcripts);
  List<SharedWebSocketMessage> get sharedWebSocketMessages =>
      mergeMessageHistory(
        _sharedAudioExportStore.messages,
        _webSocketMessageStore.recentMessages,
      );
  List<AgentMessageView> get agentMessages => _agentMessages;
  bool get isLoadingAgentMessages => _isLoadingAgentMessages;
  String? get agentMessageError => _agentMessageError;
  bool get isLoadingSharedMessages =>
      _sharedAudioExportStore.isLoadingTranscripts ||
      _sharedAudioExportStore.isLoadingMessages;
  String? get sharedMessageError =>
      _sharedAudioExportStore.messageLoadError ??
      _sharedAudioExportStore.transcriptLoadError;
  String? get lastTranscript => _audioPipeline.lastTranscript;
  TranscriptPreviewStatus get transcriptPreviewStatus =>
      _audioPipeline.transcriptPreviewStatus;
  int get completedTranscripts => _audioPipeline.completedTranscripts;
  String? get transcriptionProvider => _audioPipeline.activeProvider;
  String? get vadProvider => _audioPipeline.activeVadProvider;
  String? get correctionProvider => _audioPipeline.activeCorrectionProvider;
  String get correctionState => _audioPipeline.correctionState;
  int get pendingCorrections => _audioPipeline.pendingCorrections;
  int get completedCorrections => _audioPipeline.completedCorrections;
  TranscriptCorrectionConfig get correctionConfig =>
      _audioPipeline.correctionConfig;
  String? get correctionConfigValidationError =>
      _audioPipeline.correctionConfigValidationError;
  bool get hasWearableSession => _hasWearableSession;
  List<SpeechModelDefinition> get speechModels => availableSpeechModels
      .where((model) => model.supportsAbi(Abi.current()))
      .toList(growable: false);
  String get selectedSpeechModelId => _selectedSpeechModel.id;
  String get selectedSpeechModelName => _selectedSpeechModel.displayName;
  bool get usesGemmaAudio =>
      _selectedSpeechModel.architecture == SpeechModelArchitecture.gemmaAudio;
  GemmaAudioLanguage get gemmaAudioLanguage =>
      _audioPipeline.gemmaAudioLanguage;
  bool get isSwitchingSpeechModel => _audioPipeline.isSwitchingModel;
  AudioSystem get audioSystem => _audioPipeline.audioSystem;
  bool get usesMoss => _audioPipeline.usesMoss;
  int get pendingMossWindows => _audioPipeline.pendingMossWindows;
  String get mossPerformance => _audioPipeline.mossPerformance;
  String get transcriptionProgress => _audioPipeline.transcriptionProgress;
  Future<void> retryHeldMossAudio() => _audioPipeline.retryHeldMossAudio();
  MossExecutionProvider get mossExecutionProvider =>
      _audioPipeline.mossExecutionProvider;
  MossQuantization get mossQuantization => _audioPipeline.mossQuantization;
  bool get canSwitchAudioSystem =>
      !g2.isConnected &&
      !microphoneOwnsInput &&
      !scanning &&
      !_deviceOperation &&
      !_voiceMemo.isActive &&
      !startup.isBusy;
  VoiceWebSocketConfig get voiceWebSocketConfig => _voiceWebSocket.config;
  VoiceWebSocketSharedSettings get restoredVoiceWebSocketSettings =>
      _restoredVoiceWebSocketSettings;
  List<VoiceWebSocketEndpointState> get voiceWebSocketEndpointStates =>
      _voiceWebSocket.endpointStates;
  List<VoiceWebSocketAgentTarget> get voiceWebSocketAgentTargets =>
      _voiceWebSocket.agentTargets;
  List<VoiceWebSocketQueuedMessage> get voiceWebSocketQueuedMessages =>
      _voiceWebSocket.queuedMessages;
  VoiceWebSocketStatus get voiceWebSocketStatus {
    final states = _voiceWebSocket.endpointStates;
    if (states.isEmpty) return VoiceWebSocketStatus.unconfigured;
    if (states.any((state) => state.status == VoiceWebSocketStatus.ready)) {
      return VoiceWebSocketStatus.ready;
    }
    if (states.any(
      (state) => state.status == VoiceWebSocketStatus.connecting,
    )) {
      return VoiceWebSocketStatus.connecting;
    }
    if (states.any((state) => state.status == VoiceWebSocketStatus.error)) {
      return VoiceWebSocketStatus.error;
    }
    return VoiceWebSocketStatus.disconnected;
  }

  String get voiceWebSocketStatusText {
    final states = _voiceWebSocket.endpointStates;
    if (states.isEmpty) return 'Not configured';
    final ready = states
        .where((state) => state.status == VoiceWebSocketStatus.ready)
        .length;
    return '$ready of ${states.length} connected';
  }

  String? get voiceWebSocketValidationError => _voiceWebSocket.validationError;
  List<SharedConversationTurn> get conversations =>
      _sharedAudioExportStore.conversations;
  bool get isLoadingConversations =>
      _sharedAudioExportStore.isLoadingConversations;
  String? get conversationLoadError =>
      _sharedAudioExportStore.conversationLoadError;
  bool get conversationAnalysisEnabled => _conversationAnalysis.enabled;
  bool get conversationAnalysisStarting => _conversationAnalysis.isStarting;
  bool get conversationAnalysisResetting => _conversationAnalysis.isResetting;
  bool get conversationAnalysisReady => _conversationAnalysis.isReady;
  bool get conversationNeedsEnrollment =>
      !usesMoss && _conversationAnalysis.needsEnrollment;
  bool get conversationEnrollmentPending =>
      !usesMoss && _conversationAnalysis.isEnrollmentPending;
  int get acceptedConversationEnrollmentSamples =>
      _conversationAnalysis.acceptedEnrollmentSamples;
  int get requiredConversationEnrollmentSamples =>
      _conversationAnalysis.requiredEnrollmentSamples;
  double get conversationSpeakerMatchThreshold =>
      _conversationAnalysis.speakerMatchThreshold;
  String get conversationAnalysisState => _conversationAnalysis.state;
  String? get conversationAnalysisError =>
      usesMoss ? _mossConversations.error : _conversationAnalysis.error;
  int get knownSpeakerCount => _conversationAnalysis.knownSpeakerCount;
  int get pendingConversationCount => usesMoss
      ? _mossConversations.pendingCount
      : _conversationAnalysis.pendingCount;
  int get completedConversations =>
      _conversationAnalysis.completedConversations;
  List<VoiceMemoRecord> get voiceMemos => _voiceMemo.records;
  bool get voiceMemoActive => _voiceMemo.isActive;

  List<G2PairCandidate> get g2Candidates =>
      _g2Discovery.candidates(rememberedG2Serial);

  Future<G2PairCandidate?> pairAfterScan() async {
    final fresh = g2Candidates.where((pair) => pair.isComplete).firstOrNull;
    if (!Platform.isAndroid || fresh != null || bluetoothOff) return fresh;
    try {
      final preferences = await SharedPreferences.getInstance();
      return await _g2Discovery.recoverBondedPair(
        saved: preferences.getStringList(_savedG2Pair),
        remembered: rememberedG2Serial,
        bonded: G2Connection.isBonded,
      );
    } on Object {
      return null;
    }
  }

  List<DiscoveredDevice> get r1Candidates {
    final values = _r1ById.values.toList(growable: false);
    values.sort((left, right) => right.rssi.compareTo(left.rssi));
    return values;
  }

  List<PooledLog> get eventLogs => logs.toList(growable: false);
  List<String> get keywordHighlightPhrases => _keywordHighlights.phrases;
  List<KeywordHighlight> get activeKeywordHighlights =>
      _keywordHighlights.active;

  Future<void> saveKeywordHighlightPhrases(List<String> phrases) async {
    final validated = KeywordHighlights.validatePhrases(phrases);
    await _keywordHighlightPreferences.save(validated);
    _keywordHighlights.setPhrases(validated, DateTime.now());
    _scheduleKeywordHighlightExpiry();
    _safeNotify();
  }

  void _handleRawTranscriptForKeywords(String segmentId, String transcript) {
    if (_disposed ||
        !_keywordHighlights.accept(
          segmentId: segmentId,
          rawText: transcript,
          now: DateTime.now(),
        )) {
      return;
    }
    _scheduleKeywordHighlightExpiry();
    _safeNotify();
  }

  void _scheduleKeywordHighlightExpiry() {
    _keywordHighlightTimer?.cancel();
    _keywordHighlightTimer = null;
    final next = _keywordHighlights.nextExpiry;
    if (next == null || _disposed) {
      return;
    }
    final remaining = next.difference(DateTime.now());
    _keywordHighlightTimer = Timer(
      remaining.isNegative ? Duration.zero : remaining,
      () {
        _keywordHighlightTimer = null;
        if (_keywordHighlights.prune(DateTime.now())) {
          _safeNotify();
        }
        _scheduleKeywordHighlightExpiry();
      },
    );
  }

  Future<void> initialize() async {
    WidgetsBinding.instance.addObserver(this);
    await _runtime.initialize();
    try {
      await _sharedAudioExportStore.initialize();
    } catch (error) {
      addLog(
        'Storage',
        '[WorkBench][SharedStorage] state=unavailable '
            'action=choose_folder_again error=$error',
        isError: true,
      );
    }
    try {
      await _webSocketMessageStore.initialize();
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=archive_unavailable '
            'action=check_app_storage',
        isError: true,
      );
    }
    try {
      await _agentExchangeStore.initialize();
      _agentExchangeStoreReady = true;
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][AgentHistory] state=unavailable '
            'action=check_app_storage',
        isError: true,
      );
    }
    try {
      await _voiceWebSocket.initialize();
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=unavailable '
            'action=check_app_storage',
        isError: true,
      );
    }
    if (_sharedAudioExportStore.hasSharedFolder) {
      await _syncSharedAgentServerSettings();
    }
    if (_agentExchangeStoreReady &&
        _voiceWebSocket.config.agentNames.isNotEmpty) {
      try {
        await _agentExchangeStore.importExistingSentMessages(
          paths: await _webSocketMessageStore.savedPaths(),
          agents: _voiceWebSocket.config.agentNames,
          legacy: false,
        );
      } on Object {
        addLog(
          'WebSocket',
          '[WorkBench][AgentHistory] state=history_import_failed '
              'fallback=new_messages_only',
          isError: true,
        );
      }
    }
    try {
      await _voiceMemo.initialize();
    } on Object {
      addLog(
        'Memo',
        '[WorkBench][Memo] state=storage_unavailable '
            'capture=unaffected transcription=unaffected',
        isError: true,
      );
    }
    if (_sharedAudioExportStore.hasSharedFolder) {
      unawaited(
        _syncVoiceMemos().whenComplete(
          () => unawaited(_syncWebSocketMessages()),
        ),
      );
    }
    _selectedSpeechModel = await _speechModelPreferences.load();
    final audioPreferences = await SharedPreferences.getInstance();
    _audioPipeline.setGemmaAudioLanguage(
      GemmaAudioLanguage.fromId(
        audioPreferences.getString('gemma_audio_language'),
      ),
    );
    _audioPipeline.mossExecutionProvider =
        audioPreferences.getString('moss_execution_provider') == 'cpu'
        ? MossExecutionProvider.cpu
        : MossExecutionProvider.opencl;
    _audioPipeline.mossQuantization = mossQuantizationForId(
      audioPreferences.getString('moss_quantization'),
    );
    final selectedSystem = audioPreferences.getString('audio_system') == 'moss'
        ? AudioSystem.moss
        : AudioSystem.modular;
    _conversationAnalysis.setPipelineSuspended(
      selectedSystem == AudioSystem.moss,
    );
    try {
      _keywordHighlights.setPhrases(
        await _keywordHighlightPreferences.load(),
        DateTime.now(),
      );
    } on Object {
      // An optional display setting cannot prevent audio startup.
    }
    try {
      _selectedSpeechModel = await _audioPipeline.startupModel(
        _selectedSpeechModel,
      );
      await _audioPipeline.initialize(
        transcriptionModel: _selectedSpeechModel,
        system: selectedSystem,
      );
    } catch (_) {
      // The pipeline publishes an actionable startup failure. Bluetooth stays
      // gated because connecting without durable capture would violate the
      // audio-safety contract.
    }
    unawaited(
      _conversationAnalysis.initialize().then((_) {
        _mossConversations.resumeSpeakerMatching();
      }),
    );
    _recoverMossConversations();
    final preferences = await SharedPreferences.getInstance();
    rememberedG2Serial = preferences.getString('remembered_g2_serial');
    rememberedR1Id = preferences.getString('remembered_r1_id');
    await preferences.remove('r1_direct_input_mode');
    _statusSubscription = _ble.statusStream.listen((status) {
      bleStatus = status;
      g2.handleAdapterStatus(status);
      addLog('BLE', 'Adapter: ${status.name}');
      _safeNotify();
    });
    if (_audioPipeline.canConnect) {
      addLog(
        'App',
        'Ready. R1 input uses the supported Tri-Sync path through G2.',
      );
    } else {
      addLog(
        'App',
        'Choose an installed transcription model in Tools, then retry.',
        isError: true,
      );
    }
  }

  Future<void> startScan({
    Duration duration = const Duration(seconds: 12),
  }) async {
    if (!canConnect) {
      throw StateError('Wait for the local audio system to become ready.');
    }
    if (scanning) {
      return;
    }
    if (_deviceOperation) {
      throw StateError('A device operation is already active.');
    }
    _deviceOperation = true;
    _safeNotify();
    try {
      await _requestPermissions();
      await stopScan();
      _g2Discovery.clear();
      _r1ById.clear();
      _loggedR1Advertisements.clear();
      scanning = true;
      _safeNotify();
      addLog('BLE', 'Low-latency scan started for ${duration.inSeconds}s');

      _scanSubscription = _ble
          .scanForDevices(
            withServices: const <Uuid>[],
            scanMode: ScanMode.lowLatency,
            requireLocationServicesEnabled: false,
          )
          .listen(
            _onDiscovered,
            onError: (Object error) {
              scanning = false;
              addLog('BLE scan', '$error', isError: true);
              _safeNotify();
            },
          );
      _scanTimer = Timer(duration, () {
        unawaited(stopScan());
      });
    } finally {
      _deviceOperation = false;
      _safeNotify();
    }
  }

  void _onDiscovered(DiscoveredDevice device) {
    if (isR1(device)) {
      _r1ById[device.id] = device;
      if (_loggedR1Advertisements.add(device.id)) {
        final serviceData = device.serviceData.entries
            .map(
              (entry) =>
                  '${entry.key}='
                  '${hexOf(entry.value, maxBytes: entry.value.length)}',
            )
            .join(', ');
        addLog(
          'R1 advertisement',
          '${device.name} (${device.id}) • RSSI ${device.rssi} dBm • '
              'connectable=${device.connectable.name} • '
              'services=${device.serviceUuids.isEmpty ? 'none' : device.serviceUuids.join(', ')} • '
              'manufacturer='
              '${device.manufacturerData.isEmpty ? 'none' : hexOf(device.manufacturerData, maxBytes: device.manufacturerData.length)} • '
              'serviceData=${serviceData.isEmpty ? 'none' : serviceData}',
        );
      }
    } else if (!_g2Discovery.observe(device)) {
      return;
    }
    _notifyTimer ??= Timer(const Duration(milliseconds: 120), () {
      _notifyTimer = null;
      _safeNotify();
    });
  }

  Future<void> stopScan() async {
    _scanTimer?.cancel();
    _scanTimer = null;
    await _scanSubscription?.cancel();
    _scanSubscription = null;
    if (scanning) {
      scanning = false;
      addLog(
        'BLE',
        'Scan stopped: ${g2Candidates.length} G2 pair candidate(s), '
            '${r1Candidates.length} R1 ring(s)',
      );
      _safeNotify();
    }
  }

  Future<void> connectG2(G2PairCandidate pair) async {
    if (!canConnect) {
      throw StateError('Local audio safety checks are not ready.');
    }
    if (_deviceOperation) {
      throw StateError('A device operation is already active.');
    }
    _deviceOperation = true;
    _safeNotify();
    _audioPipeline.setMossInputActive(true);
    try {
      await stopScan();
      await _runtime.setWearableSessionActive(true);
      await g2.connect(pair);
      if (!g2.isConnected) return;
      rememberedG2Serial = pair.serialNumber;
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('remembered_g2_serial', pair.serialNumber);
      if (Platform.isAndroid && !pair.fromBondCache) {
        final snapshot = pair.bondedSnapshot;
        if (snapshot != null) {
          await preferences.setStringList(_savedG2Pair, snapshot);
        } else {
          await preferences.remove(_savedG2Pair);
        }
      }
      await _linkRingAndGlasses();
    } finally {
      _audioPipeline.setMossInputActive(g2.isConnected);
      _deviceOperation = false;
      await _syncBackgroundService();
    }
  }

  Future<void> connectR1(DiscoveredDevice device) async {
    if (microphoneOwnsInput) {
      throw StateError('Stop the microphone before connecting devices.');
    }
    await stopScan();
    await _runtime.setWearableSessionActive(true);
    try {
      await r1.connect(device, glassesMac: g2.rightMac);
      rememberedR1Id = device.id;
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('remembered_r1_id', device.id);
      await _linkRingAndGlasses();
    } finally {
      await _syncBackgroundService();
    }
  }

  Future<void> disconnectG2() async {
    _endAgentHistoryForDisconnect(clearDisplay: false);
    await g2.disconnect();
    _lastControllerLinkKey = null;
    if (!microphoneOwnsInput) {
      _audioPipeline.handleWearableDisconnect(expected: true);
      _voiceMemo.handleWearableDisconnect();
    }
    await _syncBackgroundService();
  }

  Future<void> disconnectR1() async {
    _endAgentHistoryForDisconnect(clearDisplay: g2.isConnected);
    await r1.disconnect();
    _lastControllerLinkKey = null;
    await _syncBackgroundService();
  }

  Future<void> disconnectAll() async {
    _endAgentHistoryForDisconnect(clearDisplay: false);
    await stopScan();
    await Future.wait(<Future<void>>[g2.disconnect(), r1.disconnect()]);
    _g2UnexpectedlyDisconnected = false;
    // A Tri-Sync handoff belongs to the current BLE session. Retaining this
    // deduplication key across a reset makes the next connection skip the
    // handoff and leaves Android directly attached to R1.
    _lastControllerLinkKey = null;
    if (!microphoneOwnsInput) {
      _audioPipeline.handleWearableDisconnect(expected: true);
      _voiceMemo.handleWearableDisconnect();
    }
    await _syncBackgroundService();
  }

  Future<void> restartTranscriptionForTest() =>
      _audioPipeline.restartTranscriptionForTest();

  Future<void> restartVadForTest() => _audioPipeline.restartVadForTest();

  Future<void> retryAudioPipeline() async {
    if (microphoneOwnsInput) await _microphone.stop();
    await _audioPipeline.retryInitialize(
      transcriptionModel: _selectedSpeechModel,
    );
  }

  Future<void> selectGemmaAudioLanguage(GemmaAudioLanguage language) async {
    if (_disposed) {
      return;
    }
    _audioPipeline.setGemmaAudioLanguage(language);
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString('gemma_audio_language', language.id);
    _safeNotify();
  }

  Future<void> selectSpeechModel(String modelId) async {
    final model = speechModelForId(modelId);
    if (model == null) {
      throw ArgumentError.value(modelId, 'modelId', 'Unknown speech model');
    }
    if (!model.supportsAbi(Abi.current())) {
      throw UnsupportedError('This speech model requires Android arm64.');
    }
    if (model.id == _selectedSpeechModel.id && startup.isReady) {
      return;
    }
    await _audioPipeline.selectTranscriptionModel(model);
    await _speechModelPreferences.save(model);
    _selectedSpeechModel = model;
    addLog(
      'Pipeline',
      '[WorkBench][Transcription] state=preference_saved model=${model.id}',
    );
    _safeNotify();
  }

  Future<void> selectAudioSystem(AudioSystem system) async {
    if (!canSwitchAudioSystem) {
      throw StateError(
        'Disconnect devices and stop the microphone before changing audio systems.',
      );
    }
    _deviceOperation = true;
    _safeNotify();
    _conversationAnalysis.setPipelineSuspended(true);
    try {
      await _audioPipeline.selectAudioSystem(system);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('audio_system', system.name);
    } finally {
      _conversationAnalysis.setPipelineSuspended(usesMoss);
      _deviceOperation = false;
      _safeNotify();
    }
  }

  Future<void> selectMossExecutionProvider(
    MossExecutionProvider provider,
  ) async {
    if (!canSwitchAudioSystem) {
      throw StateError('Disconnect devices and stop the microphone first.');
    }
    _deviceOperation = true;
    _safeNotify();
    try {
      await _audioPipeline.selectMossExecutionProvider(provider);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('moss_execution_provider', provider.name);
    } finally {
      _deviceOperation = false;
      _safeNotify();
    }
  }

  Future<void> selectMossQuantization(MossQuantization quantization) async {
    if (!canSwitchAudioSystem) {
      throw StateError('Disconnect devices and stop the microphone first.');
    }
    _deviceOperation = true;
    _safeNotify();
    try {
      await _audioPipeline.selectMossQuantization(quantization);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('moss_quantization', quantization.id);
    } finally {
      _deviceOperation = false;
      _safeNotify();
    }
  }

  Future<void> saveCorrectionInstructions(String instructions) async {
    await _audioPipeline.saveCorrectionInstructions(instructions);
    addLog(
      'Pipeline',
      '[WorkBench][CorrectionConfig] state=saved applies=next_transcript',
    );
    _safeNotify();
  }

  Future<void> resetCorrectionInstructions() async {
    await _audioPipeline.resetCorrectionInstructions();
    addLog(
      'Pipeline',
      '[WorkBench][CorrectionConfig] state=reset applies=next_transcript',
    );
    _safeNotify();
  }

  Future<void> setCorrectionEnabled(bool enabled) async {
    await _audioPipeline.setCorrectionEnabled(enabled);
    addLog(
      'Pipeline',
      '[WorkBench][CorrectionConfig] state=${enabled ? 'enabled' : 'disabled'} '
          'applies=next_transcript',
    );
    _safeNotify();
  }

  Future<void> setConversationAnalysisEnabled(bool enabled) async {
    await _conversationAnalysis.setEnabled(enabled);
    _safeNotify();
  }

  Future<void> resetConversationSpeakerIdentification() async {
    await _conversationAnalysis.resetSpeakerIdentification();
    _safeNotify();
  }

  Future<void> setConversationSpeakerMatchThreshold(double value) async {
    await _conversationAnalysis.setSpeakerMatchThreshold(value);
    _recoverMossConversations();
    _safeNotify();
  }

  void _recoverMossConversations() {
    // Recovery never gates capture, inference, routing, or cached history reads.
    unawaited(
      _mossConversations.recover().catchError((Object _) {
        addLog(
          'Conversation',
          '[WorkBench][Conversation] state=recovery_deferred source=moss',
          isError: true,
        );
      }),
    );
  }

  Future<void> refreshConversations() async {
    _recoverMossConversations();
    await _sharedAudioExportStore.refreshConversations();
    try {
      await _savedTranscriptStore.refreshConversationCorrections(
        _sharedAudioExportStore.conversations,
      );
      _safeNotify();
    } on Object {
      // Keep the available conversation turns if reading manual corrections fails.
    }
  }

  Future<void> restartConversationWorkerForTest() =>
      _conversationAnalysis.restartWorkerForTest();

  Future<void> saveVoiceWebSocketConfig(VoiceWebSocketConfig config) async {
    await _closeAgentHistory(clearDisplay: true);
    // A pending check-in must never cross a configuration change.
    _cancelAgentCheckIns();
    await _voiceWebSocket.saveConfig(config);
    _restoredVoiceWebSocketSettings = VoiceWebSocketSharedSettings.empty;
    if (_sharedAudioExportStore.hasSharedFolder) {
      try {
        await _sharedAudioExportStore.writeAgentServerSettings(
          VoiceWebSocketSharedSettings.fromConfig(config).encode(),
        );
        addLog(
          'WebSocket',
          '[WorkBench][VoiceWebSocket] state=shared_settings_saved '
              'connections=${config.endpoints.length} secret=false',
        );
      } on Object {
        addLog(
          'WebSocket',
          '[WorkBench][VoiceWebSocket] state=shared_settings_save_failed '
              'private_config=retained secret=false',
          isError: true,
        );
      }
    }
    if (_agentExchangeStoreReady) {
      try {
        await _agentExchangeStore.importExistingSentMessages(
          paths: await _webSocketMessageStore.savedPaths(),
          agents: config.agentNames,
          legacy: false,
        );
      } on Object {
        addLog(
          'WebSocket',
          '[WorkBench][AgentHistory] state=history_reindex_failed '
              'fallback=retained_index',
          isError: true,
        );
      }
    }
    await _refreshAgentMessages();
    addLog(
      'WebSocket',
      '[WorkBench][VoiceWebSocket] state=saved '
          'connections=${config.endpoints.length} '
          'agents=${config.agentNames.length}',
    );
    _safeNotify();
  }

  Future<void> connectVoiceWebSocket([String? endpointId]) async {
    if (endpointId != null) {
      await _voiceWebSocket.connectEndpoint(endpointId);
      return;
    }
    for (final state in _voiceWebSocket.endpointStates) {
      unawaited(
        _voiceWebSocket
            .connectEndpoint(state.endpoint.id)
            .catchError((Object _) {}),
      );
    }
  }

  Future<void> disconnectVoiceWebSocket([String? endpointId]) async {
    if (endpointId != null) {
      await _voiceWebSocket.disconnectEndpoint(endpointId);
      return;
    }
    await Future.wait(
      _voiceWebSocket.endpointStates.map(
        (state) => _voiceWebSocket.disconnectEndpoint(state.endpoint.id),
      ),
    );
  }

  Future<void> chooseSharedAudioFolder() async {
    final selected = await _sharedAudioExportStore.chooseFolder();
    if (selected == null) {
      return;
    }
    addLog(
      'Storage',
      '[WorkBench][SharedStorage] state=selected access=persisted',
    );
    _safeNotify();
    await _syncSharedAgentServerSettings();
    _recoverMossConversations();
    await _conversationAnalysis.syncSharedRecovery();
    await _audioPipeline.syncSharedCorrectionInstructions();
    await _audioPipeline.syncSharedAudioExport();
    await _syncWebSocketMessages();
    await _syncVoiceMemos();
  }

  Future<void> clearSharedAudioFolder() async {
    await _sharedAudioExportStore.clearFolder();
    _restoredVoiceWebSocketSettings = VoiceWebSocketSharedSettings.empty;
    addLog(
      'Storage',
      '[WorkBench][SharedStorage] state=cleared fallback=app_private',
    );
    _safeNotify();
  }

  Future<void> _syncSharedAgentServerSettings() async {
    if (!_sharedAudioExportStore.hasSharedFolder) {
      return;
    }
    final privateConfig = _voiceWebSocket.config;
    try {
      if (privateConfig.endpoints.isNotEmpty) {
        await _sharedAudioExportStore.writeAgentServerSettings(
          VoiceWebSocketSharedSettings.fromConfig(privateConfig).encode(),
        );
        _restoredVoiceWebSocketSettings = VoiceWebSocketSharedSettings.empty;
        addLog(
          'WebSocket',
          '[WorkBench][VoiceWebSocket] state=shared_settings_saved '
              'connections=${privateConfig.endpoints.length} secret=false',
        );
        return;
      }
      final raw = await _sharedAudioExportStore.readAgentServerSettings();
      if (raw == null || raw.trim().isEmpty) {
        final agentNames = await _sharedAudioExportStore.suggestAgentNames();
        if (agentNames.isEmpty) {
          _restoredVoiceWebSocketSettings = VoiceWebSocketSharedSettings.empty;
          return;
        }
        final inferred = VoiceWebSocketSharedSettings(
          endpoints: <VoiceWebSocketSharedEndpointSettings>[
            VoiceWebSocketSharedEndpointSettings(
              id: 'endpoint-1',
              host: '127.0.0.1',
              port: 8787,
              authHeader: VoiceWebSocketAuthHeader.authorizationBearer,
              agentNames: agentNames,
            ),
          ],
        );
        await _sharedAudioExportStore.writeAgentServerSettings(
          inferred.encode(),
        );
        _restoredVoiceWebSocketSettings = inferred;
        addLog(
          'WebSocket',
          '[WorkBench][VoiceWebSocket] state=shared_settings_inferred '
              'connections=1 agents=${agentNames.length} secret=false '
              'action=verify_server_and_enter_secret',
        );
        _safeNotify();
        return;
      }
      final restored = VoiceWebSocketSharedSettings.decode(raw);
      _restoredVoiceWebSocketSettings = restored;
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=shared_settings_restored '
            'connections=${restored.endpoints.length} secret=false '
            'action=enter_secret',
      );
      _safeNotify();
    } on Object {
      _restoredVoiceWebSocketSettings = VoiceWebSocketSharedSettings.empty;
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=shared_settings_restore_failed '
            'private_config=unchanged secret=false',
        isError: true,
      );
    }
  }

  Future<void> refreshSharedMessages({bool reconcileShared = false}) async {
    Object? failure;
    try {
      await _webSocketMessageStore.refreshRecent();
      _safeNotify();
    } on Object {
      // Retain live records even if refreshing the local archive fails.
    }
    try {
      await _sharedAudioExportStore.refreshMessages(
        reconcileShared: reconcileShared,
      );
    } on Object catch (error) {
      failure = error;
    }
    try {
      await _sharedAudioExportStore.refreshTranscriptions(
        reconcileShared: reconcileShared,
      );
    } on Object catch (error) {
      failure ??= error;
    }
    try {
      await _savedTranscriptStore.refresh(_sharedAudioExportStore.transcripts);
      _safeNotify();
    } on Object {
      // Keep the available shared or previously loaded transcript rows.
    }
    await _refreshAgentMessages();
    addLog(
      'Storage',
      '[WorkBench][SharedStorage] state=list_ready '
          'messages=${sharedWebSocketMessages.length} '
          'transcriptions=${sharedTranscripts.length} '
          'agent_messages=${agentMessages.length}',
    );
    if (failure != null) {
      throw StateError('Could not refresh the shared message history.');
    }
  }

  void setSharedMessageViewActive(bool active) {
    _sharedMessageViewActive = active;
    _audioPipeline.setSharedTranscriptRefreshEnabled(active);
  }

  Future<void> toggleTranscriptAudio(SharedTranscript transcript) async {
    final wasPlaying = isPlayingTranscript(transcript);
    await _sharedAudioExportStore.toggleAudio(transcript);
    addLog(
      'Storage',
      '[WorkBench][SharedStorage] '
          'state=${wasPlaying ? 'playback_stopped' : 'playback_started'} '
          'source=shared_folder',
    );
  }

  bool isPlayingTranscript(SharedTranscript transcript) =>
      transcript.audioFileName != null &&
      transcript.audioFileName == _sharedAudioExportStore.playingAudioFileName;

  bool _isCorrectionTargetConnected(String target) {
    if (target.trim().toLowerCase() ==
        VoiceMemoService.wakePhrase.toLowerCase()) {
      return true;
    }
    return _voiceWebSocket.isAgentConnected(target);
  }

  bool _canRouteQueuedWakeTranscript(String transcript) {
    final wakeWindow = extractLeadingWakeWindow(transcript);
    if (wakeWindow == null) {
      return false;
    }
    final directTerm = exactDirectWakeTerm(wakeWindow, <String>[
      if (!usesMoss) VoiceMemoService.wakePhrase,
      ..._voiceWebSocket.config.agentNames,
    ]);
    if (directTerm != null) {
      return _isCorrectionTargetConnected(directTerm);
    }
    return _voiceWebSocket.hasReadyEndpoint ||
        (!usesMoss && MemoInvocation.hasWakeEvidence(wakeWindow));
  }

  SavedTranscriptDeliveryState savedTranscriptDeliveryState(
    SharedTranscript transcript,
  ) => _transcriptDeliveryState(transcriptDeliveryKey(transcript.id));

  SavedTranscriptDeliveryState conversationTurnDeliveryState(
    SharedConversationTurn turn,
  ) => _transcriptDeliveryState(
    transcriptDeliveryKey(_conversationTurnDeliveryId(turn)),
  );

  String? conversationTurnCorrectedText(SharedConversationTurn turn) =>
      _savedTranscriptStore.correctionForConversationTurn(turn);

  static String _conversationTurnDeliveryId(SharedConversationTurn turn) =>
      'conversation:${turn.id}';

  SavedTranscriptDeliveryState _transcriptDeliveryState(String key) {
    if (_webSocketMessageStore.hasAcknowledgedTranscript(key) ||
        _sharedAudioExportStore.messages.any(
          (message) => sentTranscriptKey(message.id) == key,
        )) {
      return SavedTranscriptDeliveryState.sent;
    }
    if (_transcriptDeliveries.contains(key)) {
      return SavedTranscriptDeliveryState.sending;
    }
    return _manualTranscriptCorrections.contains(key)
        ? SavedTranscriptDeliveryState.correcting
        : SavedTranscriptDeliveryState.unsent;
  }

  SharedTranscript? _currentSavedTranscript(SharedTranscript transcript) =>
      sharedTranscripts
          .where(
            (current) =>
                current.id == transcript.id &&
                current.originalText == transcript.originalText,
          )
          .firstOrNull;

  SharedConversationTurn? _currentConversationTurn(
    SharedConversationTurn turn,
  ) => conversations
      .where((current) => current.id == turn.id && current.text == turn.text)
      .firstOrNull;

  Future<String?> sendSavedTranscript(
    SharedTranscript transcript,
    VoiceWebSocketAgentTarget target,
  ) async {
    final key = transcriptDeliveryKey(transcript.id);
    final current = _currentSavedTranscript(transcript);
    if (_disposed || current == null) {
      return 'This transcript is no longer available.';
    }
    if (_transcriptDeliveryState(key) != SavedTranscriptDeliveryState.unsent) {
      return null;
    }
    final endpoint = _voiceWebSocket.config.endpointById(target.endpointId);
    if (endpoint == null ||
        _voiceWebSocket.config.targetForAgent(target.agentName) != target) {
      return 'This agent is no longer available.';
    }
    if (!_voiceWebSocket.isEndpointReady(target.endpointId)) {
      return 'Connect to ${target.agentName} before sending.';
    }
    if (!current.hasCorrection) {
      _manualTranscriptCorrections.add(key);
      _safeNotify();
      try {
        final error = await _correctSavedTranscript(current, key);
        if (error != null) return error;
      } finally {
        _manualTranscriptCorrections.remove(key);
        _safeNotify();
      }
    }
    if (_transcriptDeliveryState(key) != SavedTranscriptDeliveryState.unsent) {
      return null;
    }
    final corrected = _currentSavedTranscript(transcript)?.correctedText;
    if (_disposed || corrected == null) {
      return 'This transcript is no longer available.';
    }
    if (_voiceWebSocket.config.endpointById(target.endpointId) != endpoint) {
      return 'The agent connection changed. Tap send again.';
    }
    if (!_voiceWebSocket.isEndpointReady(target.endpointId)) {
      return 'Connect to ${target.agentName} before sending.';
    }
    final route = _voiceWebSocket.routeTranscriptToSelectedAgent(
      endpointId: target.endpointId,
      selectedAgent: target.agentName,
      transcript: corrected,
    );
    if (route == null) return 'This agent is no longer available.';
    if (!_reserveTranscriptDelivery(key)) return null;
    try {
      final result = await _voiceWebSocket.sendAgentMessageWithResult(
        endpointId: route.endpointId!,
        agent: route.agent,
        message: route.message,
      );
      if (!result.sent) {
        return 'Could not send to ${target.agentName}. Try again.';
      }
      _webSocketMessageStore.markTranscriptAcknowledged(key);
      _safeNotify();
      await _persistAcknowledgedAgentMessage(
        result,
        transcriptId: transcript.id,
      );
      return null;
    } finally {
      _releaseTranscriptDelivery(key);
    }
  }

  Future<String?> sendConversationTurn(
    SharedConversationTurn turn,
    VoiceWebSocketAgentTarget target,
  ) async {
    final deliveryId = _conversationTurnDeliveryId(turn);
    final key = transcriptDeliveryKey(deliveryId);
    final current = _currentConversationTurn(turn);
    if (_disposed || current == null) {
      return 'This conversation turn is no longer available.';
    }
    if (_transcriptDeliveryState(key) != SavedTranscriptDeliveryState.unsent) {
      return null;
    }
    final endpoint = _voiceWebSocket.config.endpointById(target.endpointId);
    if (endpoint == null ||
        _voiceWebSocket.config.targetForAgent(target.agentName) != target) {
      return 'This agent is no longer available.';
    }
    if (!_voiceWebSocket.isEndpointReady(target.endpointId)) {
      return 'Connect to ${target.agentName} before sending.';
    }
    if (_savedTranscriptStore.correctionForConversationTurn(current) == null) {
      _manualTranscriptCorrections.add(key);
      _safeNotify();
      try {
        final error = await _correctConversationTurn(current, key);
        if (error != null) return error;
      } finally {
        _manualTranscriptCorrections.remove(key);
        _safeNotify();
      }
    }
    if (_transcriptDeliveryState(key) != SavedTranscriptDeliveryState.unsent) {
      return null;
    }
    final updated = _currentConversationTurn(turn);
    final corrected = updated == null
        ? null
        : _savedTranscriptStore.correctionForConversationTurn(updated);
    if (_disposed || corrected == null) {
      return 'This conversation turn is no longer available.';
    }
    if (_voiceWebSocket.config.endpointById(target.endpointId) != endpoint) {
      return 'The agent connection changed. Tap send again.';
    }
    if (!_voiceWebSocket.isEndpointReady(target.endpointId)) {
      return 'Connect to ${target.agentName} before sending.';
    }
    final route = _voiceWebSocket.routeTranscriptToSelectedAgent(
      endpointId: target.endpointId,
      selectedAgent: target.agentName,
      transcript: corrected,
    );
    if (route == null) return 'This agent is no longer available.';
    if (!_reserveTranscriptDelivery(key)) return null;
    try {
      final result = await _voiceWebSocket.sendAgentMessageWithResult(
        endpointId: route.endpointId!,
        agent: route.agent,
        message: route.message,
      );
      if (!result.sent) {
        return 'Could not send to ${target.agentName}. Try again.';
      }
      _webSocketMessageStore.markTranscriptAcknowledged(key);
      _safeNotify();
      await _persistAcknowledgedAgentMessage(result, transcriptId: deliveryId);
      return null;
    } finally {
      _releaseTranscriptDelivery(key);
    }
  }

  Future<String?> _correctSavedTranscript(
    SharedTranscript transcript,
    String key,
  ) async {
    try {
      final result = await _audioPipeline.correctCollectedTranscriptPreview(
        segmentId: 'history-${DateTime.now().microsecondsSinceEpoch}-$key',
        transcript: transcript.originalText,
        explicitlyRequested: true,
      );
      if (_disposed || _currentSavedTranscript(transcript) == null) {
        return 'This transcript changed while correction was running.';
      }
      if (_transcriptDeliveryState(key) !=
          SavedTranscriptDeliveryState.correcting) {
        return null;
      }
      if (!result.isCorrected) {
        return _manualCorrectionFailureMessage(result.failureReason);
      }
      await _savedTranscriptStore.saveCorrection(transcript, result.transcript);
      return null;
    } on Object {
      return 'Could not correct and save this transcript.';
    }
  }

  Future<String?> _correctConversationTurn(
    SharedConversationTurn turn,
    String key,
  ) async {
    try {
      final result = await _audioPipeline.correctCollectedTranscriptPreview(
        segmentId: 'conv-history-${DateTime.now().microsecondsSinceEpoch}-$key',
        transcript: turn.text,
        explicitlyRequested: true,
      );
      if (_disposed || _currentConversationTurn(turn) == null) {
        return 'This conversation turn changed while correction was running.';
      }
      if (_transcriptDeliveryState(key) !=
          SavedTranscriptDeliveryState.correcting) {
        return null;
      }
      if (!result.isCorrected) {
        return _manualCorrectionFailureMessage(result.failureReason);
      }
      await _savedTranscriptStore.saveConversationTurnCorrection(
        turn,
        result.transcript,
      );
      return null;
    } on Object {
      return 'Could not correct and save this conversation turn.';
    }
  }

  static String _manualCorrectionFailureMessage(String? reason) =>
      switch (reason) {
        'model_missing' => 'Install the Gemma model to run correction.',
        'input_too_long' ||
        'prompt_too_long' => 'This transcript is too long to correct.',
        _ => 'Gemma correction is unavailable. Try again later.',
      };

  bool _reserveTranscriptDelivery(String key) {
    final state = _transcriptDeliveryState(key);
    if (state == SavedTranscriptDeliveryState.sent ||
        state == SavedTranscriptDeliveryState.sending) {
      return false;
    }
    _transcriptDeliveries.add(key);
    _safeNotify();
    return true;
  }

  void _releaseTranscriptDelivery(String key) {
    _transcriptDeliveries.remove(key);
    _safeNotify();
  }

  Future<bool> sendDirectAgentMessage({
    required String endpointId,
    required String agent,
    required String message,
  }) async {
    final route = _voiceWebSocket.routeTranscriptToSelectedAgent(
      endpointId: endpointId,
      selectedAgent: agent,
      transcript: message,
    );
    if (route == null) {
      return false;
    }
    final admission = _voiceWebSocket.enqueueAgentMessage(
      endpointId: route.endpointId!,
      agent: route.agent,
      message: route.message,
    );
    final completion = admission.completion;
    if (!admission.accepted || completion == null) {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=direct_queue_failed '
            'characters=${route.message.length}',
        isError: true,
      );
      return false;
    }
    unawaited(_completeDirectAgentMessage(completion));
    addLog(
      'WebSocket',
      '[WorkBench][VoiceWebSocket] state=direct_queued '
          'characters=${route.message.length}',
    );
    return true;
  }

  Future<void> _completeDirectAgentMessage(
    Future<VoiceWebSocketSendResult> completion,
  ) async {
    try {
      final result = await completion;
      if (!result.sent) {
        addLog(
          'WebSocket',
          '[WorkBench][VoiceWebSocket] state=direct_queue_terminal sent=false',
        );
        return;
      }
      await _persistAcknowledgedAgentMessage(result);
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=direct_sent '
            'characters=${result.message.length}',
      );
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=direct_archive_failed',
        isError: true,
      );
    }
  }

  void deleteQueuedAgentMessage({
    required String endpointId,
    required String queueId,
  }) {
    final removed = _voiceWebSocket.cancelQueuedMessage(
      endpointId: endpointId,
      queueId: queueId,
    );
    addLog(
      'WebSocket',
      '[WorkBench][VoiceWebSocket] state=direct_queue_deleted '
          'removed=$removed',
    );
  }

  Future<void> linkRingAndGlasses() async {
    _lastControllerLinkKey = null;
    await _linkRingAndGlasses();
  }

  Future<void> _linkRingAndGlasses() async {
    if (_linkingController || !g2.isConnected || !r1.isConnected) {
      return;
    }
    // The production Even app gives the R1 the right lens address. The ring
    // forms its controller link with that lens and G2 then forwards gestures
    // through EvenHub.
    final glassesMac = g2.rightMac;
    final ringMac = r1.deviceId;
    if (glassesMac == null) {
      addLog(
        'Tri-Sync',
        'The scanned G2 advertisement did not contain a right-lens MAC.',
        isError: true,
      );
      return;
    }
    if (ringMac == null ||
        !RegExp(r'^(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$').hasMatch(ringMac)) {
      addLog(
        'Tri-Sync',
        'R1 hardware MAC unavailable from BLE id "$ringMac"; '
            'automatic linking currently requires Android.',
        isError: true,
      );
      return;
    }
    final key = '$glassesMac/$ringMac';
    if (_lastControllerLinkKey == key) {
      return;
    }
    _linkingController = true;
    try {
      addLog('Tri-Sync', 'Linking R1 $ringMac to G2 right lens $glassesMac');
      await r1.startGlassesHandoff(glassesMac);
      await Future<void>.delayed(const Duration(seconds: 1));
      await g2.connectRing(ringMac, ringName: r1.deviceName ?? '');
      _lastControllerLinkKey = key;
      addLog(
        'Tri-Sync',
        'R1 handoff was attempted and the G2 ring-connect command was sent. '
            'Waiting for a source=2 R1 event as the definitive link signal.',
      );
      // In Tri-Sync the phone connection is only a setup/diagnostic link.
      // Keeping it open can prevent the ring from completing or maintaining
      // its controller role with the right lens.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await r1.disconnect();
      addLog(
        'Tri-Sync',
        'Released the temporary phone → R1 GATT link. The R1 now belongs to '
            'the G2 controller path; its events are observed through G2.',
      );
    } catch (error) {
      addLog('Tri-Sync', 'Pairing failed: $error', isError: true);
      rethrow;
    } finally {
      _linkingController = false;
      _safeNotify();
    }
  }

  Future<void> _syncBackgroundService() async {
    final active = _hasWearableSession;
    _runtimeSessionActive = active;
    await _runtime.setWearableSessionActive(active);
    _safeNotify();
  }

  bool get _hasWearableSession =>
      g2.state != LinkState.disconnected || r1.state != LinkState.disconnected;

  Future<void> _requestPermissions() async {
    if (Platform.isAndroid) {
      final statuses = await <Permission>[
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.notification,
      ].request();
      final denied = statuses.entries
          .where(
            (entry) =>
                entry.key != Permission.notification && !entry.value.isGranted,
          )
          .map((entry) => entry.key.toString())
          .toList(growable: false);
      if (denied.isNotEmpty) {
        addLog(
          'Permissions',
          'Bluetooth permission not granted: ${denied.join(', ')}',
          isError: true,
        );
      }
      // Android 11 and older use location permission for BLE scans. Never ask
      // for it on Android 12+, where Nearby Devices is the correct permission.
      final sdkInt = await BackgroundConnectionService.androidSdkInt();
      if (sdkInt != null && sdkInt <= 30) {
        await Permission.locationWhenInUse.request();
      }
    } else if (Platform.isIOS) {
      await Permission.bluetooth.request();
    }
  }

  void addLog(
    String source,
    String message, {
    bool isError = false,
    bool isWarning = false,
  }) {
    final level = isError
        ? '[ERROR]'
        : isWarning
        ? '[WARN]'
        : '';
    debugPrint('[Even G2/R1][$source]$level $message');
    if (!isConnectionOrTranscriptionEvent(source, message)) return;
    logs.insert(
      0,
      PooledLog(
        timestamp: DateTime.now(),
        source: source,
        message: message.length <= _maximumLogMessageCharacters
            ? message
            : '${message.substring(0, _maximumLogMessageCharacters)}…',
        isError: isError,
        isWarning: isWarning,
      ),
    );
    if (logs.length > _maximumLogEntries) {
      logs.removeRange(_maximumLogEntries, logs.length);
    }
    _safeNotify();
  }

  void clearLogs() {
    logs.clear();
    _safeNotify();
  }

  void _connectionChanged() {
    final g2Connected = g2.isConnected;
    final r1Connected = r1.isConnected;
    if ((_g2WasConnected && !g2Connected) ||
        (_r1WasConnected && !r1Connected)) {
      _endAgentHistoryForDisconnect(clearDisplay: g2Connected);
    }
    _g2WasConnected = g2Connected;
    _r1WasConnected = r1Connected;
    if (!g2Connected) {
      _historyDisplayQueue.reset();
    }
    if (_g2UnexpectedlyDisconnected && g2Connected) {
      _g2UnexpectedlyDisconnected = false;
      _audioPipeline.handleWearableReconnect();
    }
    _safeNotify();
    _glassesStatusQueue.connectionChanged();
    _queueMemoDisplaySync();
    final active = _hasWearableSession;
    if (_runtimeSessionActive != active) {
      _runtimeSessionActive = active;
      unawaited(_runtime.setWearableSessionActive(active));
    }
  }

  void _sharedStorageChanged() {
    _safeNotify();
  }

  void _voiceWebSocketChanged() {
    final selectedAgent = _agentHistory.selected?.label;
    final selectedStatus = selectedAgent == null
        ? null
        : _voiceWebSocket.statusForAgent(selectedAgent);
    if (_agentHistory.mode == G2AgentHistoryMode.waiting &&
        (selectedStatus == VoiceWebSocketStatus.disconnected ||
            selectedStatus == VoiceWebSocketStatus.error)) {
      final title = _agentHistory.selected?.label ?? 'Agent';
      _agentHistoryWaitTimer?.cancel();
      _agentHistoryWaitTimer = null;
      _agentHistory.showError(title, 'Connection lost');
      _queueAgentHistoryDisplay();
    }
    _safeNotify();
  }

  void _memoChanged() {
    if (_voiceMemo.isActive) {
      _agentHistoryGeneration++;
      _agentHistoryWaitTimer?.cancel();
      _agentHistoryWaitTimer = null;
      _agentHistory.close();
      _syncSelectedAgentVadMode();
      _historyDisplayQueue.reset();
      _glassesStatusQueue.setPaused(true, owner: 'memo');
    }
    _safeNotify();
    _queueMemoDisplaySync();
  }

  void _queueMemoDisplaySync() {
    final operation = _memoDisplayTail.then((_) => _syncMemoDisplay());
    _memoDisplayTail = operation.then<void>(
      (_) {},
      onError: (Object error) {
        addLog(
          'Memo',
          '[WorkBench][MemoDisplay] state=failed '
              'error=${_oneLine(error)}',
          isError: true,
        );
      },
    );
  }

  Future<void> _syncMemoDisplay() async {
    if (_disposed) {
      return;
    }
    final active = _voiceMemo.activeMemo;
    if (active != null) {
      _glassesStatusQueue.setPaused(true, owner: 'memo');
      if (g2.isConnected) {
        await g2.showMemo(
          note: _voiceMemo.displayText,
          status: active.status.label,
        );
      }
      return;
    }
    if (g2.isConnected && g2.isMemoDisplayActive) {
      await g2.exitMemo();
    }
    if (_agentHistory.isOpen) {
      _glassesStatusQueue.setPaused(true, owner: 'history');
      await _showAgentHistory(allowPageReplacement: false);
      return;
    }
    _glassesStatusQueue.setPaused(false);
    final finalizedId = _voiceMemo.lastFinalizedId;
    if (finalizedId != null && finalizedId != _announcedFinalizedMemoId) {
      _announcedFinalizedMemoId = finalizedId;
      await _glassesStatusQueue.queueTransient(
        prefix: 'Memo',
        message: 'Saved',
      );
    }
  }

  Future<void> _moveActiveMemoPage(AgentHistorySelectionMove move) async {
    try {
      switch (move) {
        case AgentHistorySelectionMove.previous:
          await g2.selectPreviousMemoPage();
        case AgentHistorySelectionMove.next:
          await g2.selectNextMemoPage();
        case AgentHistorySelectionMove.none:
          break;
      }
    } on Object {
      addLog(
        'Memo',
        '[WorkBench][MemoDisplay] state=page_failed',
        isError: true,
      );
    }
  }

  void _handleVadSpeechEvent(VadSpeechEvent event) {
    switch (event.type) {
      case VadSpeechEventType.started:
        final session = _selectedAgentListenSession;
        if (session != null && session.registerSegment(event.segmentId)) {
          _selectedAgentCollectionSegments[event.segmentId] = session;
          addLog(
            'WebSocket',
            '[WorkBench][VoiceRoute] state=speech_targeted '
                'source=${session.source} mode=manual_collection',
          );
          if (_agentHistory.activeDetailSpeechSegmentId == session.id) {
            _syncSelectedAgentTranscriptionStatus(session);
          }
        }
        _voiceMemo.speechStarted(event.segmentId);
      case VadSpeechEventType.ended:
        _voiceMemo.speechEnded(event.segmentId);
        final session = _selectedAgentCollectionSegments[event.segmentId];
        if (session != null) {
          addLog(
            'WebSocket',
            '[WorkBench][VoiceRoute] state=vad_endpoint '
                'source=${session.source} action=continue_collecting',
          );
        }
    }
  }

  void _handleFinalizedSpeechSegment(String segmentId, String wavPath) {
    _conversationAnalysis.acceptFinalizedSegment(segmentId, wavPath);
  }

  bool _handleG2Gesture(G2GestureEvent event) {
    if (_agentHistoryOpening || _agentHistoryClosing) {
      return true;
    }
    if (_agentHistory.isOpen) {
      if (event.type == 0) {
        final detailTapAction = resolveAgentDetailTranscriptTapAction(
          gestureType: event.type,
          isAgentDetail: _agentHistory.isAgentDetail,
          detailControl: _agentHistory.detailControl,
          listenModeSelected: _agentHistory.detailListenModeSelected,
          speechState: _agentHistory.detailSpeechState,
        );
        switch (detailTapAction) {
          case AgentDetailTranscriptTapAction.activateListenMode:
            _activateAgentDetailListenMode();
            return true;
          case AgentDetailTranscriptTapAction.exitListenMode:
            _exitAgentDetailListenMode(source: 'detail_tap');
            return true;
          case AgentDetailTranscriptTapAction.finishSpeech:
            _finishActiveAgentDetailSpeech();
            return true;
          case AgentDetailTranscriptTapAction.returnToSelector:
            _returnToAgentHistorySelector();
            return true;
          case AgentDetailTranscriptTapAction.ignore:
            return true;
          case AgentDetailTranscriptTapAction.none:
            unawaited(_activateAgentHistorySelection());
        }
      } else if (_agentHistory.mode == G2AgentHistoryMode.selector) {
        switch (resolveAgentHistorySelectionMove(event.type)) {
          case AgentHistorySelectionMove.previous:
            _agentHistory.selectPrevious();
            _queueAgentHistoryDisplay(allowPageReplacement: false);
          case AgentHistorySelectionMove.next:
            _agentHistory.selectNext();
            _queueAgentHistoryDisplay(allowPageReplacement: false);
          case AgentHistorySelectionMove.none:
            break;
        }
      } else if (_agentHistory.mode == G2AgentHistoryMode.detail) {
        final swipeAction = resolveAgentDetailSwipeAction(
          gestureType: event.type,
          isAgentDetail: _agentHistory.isAgentDetail,
          detailControl: _agentHistory.detailControl,
        );
        final changed = switch (swipeAction) {
          AgentDetailSwipeAction.focusBack => _focusAgentBackControlFromSwipe(),
          AgentDetailSwipeAction.focusListen =>
            _agentHistory.focusAgentListenControl(),
          AgentDetailSwipeAction.previousPage =>
            _agentHistory.selectPreviousDetailPage(),
          AgentDetailSwipeAction.nextPage =>
            _agentHistory.selectNextDetailPage(),
          AgentDetailSwipeAction.none => false,
        };
        if (changed) {
          if (swipeAction == AgentDetailSwipeAction.previousPage ||
              swipeAction == AgentDetailSwipeAction.nextPage) {
            addLog(
              'WebSocket',
              '[WorkBench][AgentHistory] state=detail_page_changed '
                  'direction=${swipeAction.name} '
                  'page=${_agentHistory.detailPageIndex + 1}/'
                  '${_agentHistory.detailPageCount}',
            );
          }
          _queueAgentHistoryDisplay(allowPageReplacement: false);
        }
      }
      return true;
    }
    if (_voiceMemo.isActive) {
      final memoMove = resolveAgentHistorySelectionMove(event.type);
      if (memoMove != AgentHistorySelectionMove.none) {
        unawaited(_moveActiveMemoPage(memoMove));
        return true;
      }
    }
    if (event.type == 0) {
      if (_voiceMemo.isActive) {
        return true;
      }
      final queuedTranscript = _glassesStatusQueue.queuedTranscript;
      final queuedAction = resolveQueuedTranscriptTapAction(
        gestureType: event.type,
        memoActive: _voiceMemo.isActive,
        queuedTranscript: queuedTranscript?.transcript,
        canRoute:
            queuedTranscript != null &&
            _canRouteQueuedWakeTranscript(queuedTranscript.transcript),
      );
      switch (queuedAction) {
        case QueuedTranscriptTapAction.none:
          break;
        case QueuedTranscriptTapAction.save:
        case QueuedTranscriptTapAction.correctAndRoute:
          unawaited(
            _commitQueuedTranscriptFromTap(queuedTranscript!, queuedAction),
          );
          return true;
      }
      unawaited(_openAgentHistory());
      return true;
    }
    switch (resolveWearableGestureAction(
      gestureType: event.type,
      memoActive: _voiceMemo.isActive,
    )) {
      case WearableGestureAction.ignore:
        return false;
      case WearableGestureAction.finishMemo:
        _audioPipeline.flushCurrentSpeech();
        _voiceMemo.requestFinalize(reason: 'double_tap');
        return true;
      case WearableGestureAction.requestAgentSummary:
        unawaited(_requestLastAgentSummary());
        return true;
    }
  }

  void _finishActiveAgentDetailSpeech() {
    final session = _selectedAgentListenSession;
    if (session == null ||
        _agentHistory.activeDetailSpeechSegmentId != session.id) {
      return;
    }
    unawaited(_finishAgentDetailSpeech(session, source: 'detail_tap'));
  }

  Future<void> _finishAgentDetailSpeech(
    SelectedAgentTranscriptSession session, {
    required String source,
  }) async {
    if (!_agentHistory.finishTargetedSpeechCapture(session.id) ||
        !session.requestFinish()) {
      return;
    }
    _stopSelectedAgentTranscriptionBlink();
    _syncSelectedAgentVadMode();
    _queueAgentHistoryDisplay();
    addLog(
      'WebSocket',
      '[WorkBench][VoiceRoute] state=detail_speech_finished '
          'source=$source action=flush_wait_correct_send',
    );
    try {
      await _audioPipeline.flushCurrentSpeechAndWait();
    } on Object catch (error) {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=flush_wait_failed '
            'source=$source error=${_oneLine(error)}',
        isError: true,
      );
    }
    await _submitSelectedAgentSessionIfReady(session);
  }

  void _activateAgentDetailListenMode() {
    if (!_agentHistory.selectDetailListenMode()) {
      return;
    }
    final agent = _agentHistory.selectedSpeechAgent;
    final target = agent == null
        ? null
        : _voiceWebSocket.config.targetForAgent(agent);
    if (agent == null || target == null) {
      _agentHistory.exitDetailListenMode();
      return;
    }
    final revision = ++_selectedAgentListenSessionRevision;
    final session = SelectedAgentTranscriptSession(
      id:
          'agent-listen-'
          '${DateTime.now().toUtc().microsecondsSinceEpoch}-$revision',
      agent: agent,
      source: 'agent_detail',
      endpointId: target.endpointId,
    );
    if (!_agentHistory.beginTargetedSpeech(session.id)) {
      _agentHistory.exitDetailListenMode();
      return;
    }
    _selectedAgentListenSession = session;
    _syncSelectedAgentVadMode();
    _syncSelectedAgentTranscriptionStatus(session);
    _queueAgentHistoryDisplay();
    addLog(
      'WebSocket',
      '[WorkBench][AgentHistory] state=listen_mode_selected '
          'source=detail_tap boundary=manual',
    );
  }

  void _projectSelectedAgentSession(SelectedAgentTranscriptSession session) {
    if (_agentHistory.updateTargetedSpeechPreview(
      segmentId: session.id,
      transcript: session.displayTranscript,
      previewState: session.previewState,
    )) {
      _queueAgentHistoryDisplay();
    }
  }

  Future<void> _ensureSelectedAgentPreviewCorrection(
    SelectedAgentTranscriptSession session,
  ) async {
    final existing = _selectedAgentPreviewPumps[session.id];
    if (existing != null) {
      await existing;
      return;
    }
    final pump = _runSelectedAgentPreviewCorrection(session);
    _selectedAgentPreviewPumps[session.id] = pump;
    try {
      await pump;
    } finally {
      if (identical(_selectedAgentPreviewPumps[session.id], pump)) {
        _selectedAgentPreviewPumps.remove(session.id);
      }
    }
  }

  Future<void> _runSelectedAgentPreviewCorrection(
    SelectedAgentTranscriptSession session,
  ) async {
    if (!_voiceWebSocket.isAgentConnected(session.agent)) {
      return;
    }
    while (session.previewEnabled &&
        !session.isCanceled &&
        (session.isListening || session.isFinishing)) {
      final snapshot = session.correctionSnapshot();
      if (snapshot == null || !session.markPreviewQueued(snapshot.revision)) {
        return;
      }
      _projectSelectedAgentSession(session);
      await Future<void>.delayed(Duration.zero);
      if (!session.markPreviewCorrecting(snapshot.revision)) {
        continue;
      }
      _projectSelectedAgentSession(session);
      TranscriptCorrectionPreviewResult result;
      try {
        result = await _audioPipeline.correctCollectedTranscriptPreview(
          segmentId: '${session.id}-preview-${snapshot.revision}',
          transcript: snapshot.transcript,
        );
      } on Object catch (error) {
        session.failPreview(snapshot.revision);
        _projectSelectedAgentSession(session);
        addLog(
          'WebSocket',
          '[WorkBench][VoiceRoute] state=preview_failed '
              'source=${session.source} error=${_oneLine(error)}',
          isError: true,
        );
        return;
      }
      if (!result.isCorrected) {
        session.failPreview(snapshot.revision);
        _projectSelectedAgentSession(session);
        addLog(
          'WebSocket',
          '[WorkBench][VoiceRoute] state=preview_failed '
              'source=${session.source} reason=${result.failureReason ?? 'unavailable'}',
          isError: true,
        );
        return;
      }
      if (session.acceptPreview(
        revision: snapshot.revision,
        correctedTranscript: result.transcript,
      )) {
        _selectedAgentPreviewResults[session.id] = result;
        _projectSelectedAgentSession(session);
        addLog(
          'WebSocket',
          '[WorkBench][VoiceRoute] state=preview_updated '
              'source=${session.source} revision=${snapshot.revision} '
              'current=${session.isPreviewCurrent}',
        );
      }
    }
  }

  void _syncSelectedAgentTranscriptionStatus(
    SelectedAgentTranscriptSession session,
  ) {
    final pending = session.isListening && session.hasPendingSegments;
    if (!pending) {
      _stopSelectedAgentTranscriptionBlink();
    }
    final changed = _agentHistory.updateTargetedSpeechTranscription(
      segmentId: session.id,
      pending: pending,
      indicatorVisible: pending
          ? _selectedAgentTranscriptionIndicatorVisible
          : false,
    );
    if (changed) {
      _queueAgentHistoryDisplay();
    }
    if (!pending || _selectedAgentTranscriptionBlinkTimer != null) {
      return;
    }
    _selectedAgentTranscriptionIndicatorVisible = true;
    _selectedAgentTranscriptionBlinkTimer = Timer.periodic(
      const Duration(milliseconds: 650),
      (_) {
        final active = _selectedAgentListenSession;
        if (_disposed ||
            !identical(active, session) ||
            !session.isListening ||
            !session.hasPendingSegments) {
          _stopSelectedAgentTranscriptionBlink();
          return;
        }
        _selectedAgentTranscriptionIndicatorVisible =
            !_selectedAgentTranscriptionIndicatorVisible;
        if (_agentHistory.updateTargetedSpeechTranscription(
          segmentId: session.id,
          pending: true,
          indicatorVisible: _selectedAgentTranscriptionIndicatorVisible,
        )) {
          _queueAgentHistoryDisplay();
        }
      },
    );
  }

  void _stopSelectedAgentTranscriptionBlink() {
    _selectedAgentTranscriptionBlinkTimer?.cancel();
    _selectedAgentTranscriptionBlinkTimer = null;
    _selectedAgentTranscriptionIndicatorVisible = true;
  }

  bool _focusAgentBackControlFromSwipe() {
    var changed = false;
    if (_agentHistory.detailListenModeSelected) {
      changed = _exitAgentDetailListenMode(
        source: 'detail_swipe_up',
        queueDisplay: false,
      );
    }
    final focused = _agentHistory.focusAgentBackControl();
    if (focused) {
      addLog(
        'WebSocket',
        '[WorkBench][AgentHistory] state=detail_control_focused '
            'control=back',
      );
    }
    return changed || focused;
  }

  void _returnToAgentHistorySelector() {
    if (!_agentHistory.returnToSelector()) {
      return;
    }
    _cancelSelectedAgentListenSession(source: 'detail_return');
    _syncSelectedAgentVadMode();
    _queueAgentHistoryDisplay();
    addLog(
      'WebSocket',
      '[WorkBench][AgentHistory] state=detail_closed destination=selector',
    );
  }

  bool _exitAgentDetailListenMode({
    required String source,
    bool queueDisplay = true,
  }) {
    if (!_agentHistory.exitDetailListenMode()) {
      return false;
    }
    _cancelSelectedAgentListenSession(source: source);
    _syncSelectedAgentVadMode();
    if (queueDisplay) {
      _queueAgentHistoryDisplay();
    }
    addLog(
      'WebSocket',
      '[WorkBench][AgentHistory] state=listen_mode_exited source=$source',
    );
    return true;
  }

  void _cancelSelectedAgentListenSession({required String source}) {
    final session = _selectedAgentListenSession;
    if (session == null || !session.cancel()) {
      return;
    }
    _selectedAgentPreviewResults.remove(session.id);
    _stopSelectedAgentTranscriptionBlink();
    unawaited(_flushCanceledSelectedAgentSession(session, source: source));
  }

  Future<void> _flushCanceledSelectedAgentSession(
    SelectedAgentTranscriptSession session, {
    required String source,
  }) async {
    try {
      await _audioPipeline.flushCurrentSpeechAndWait();
    } on Object catch (error) {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=cancel_flush_failed '
            'source=$source error=${_oneLine(error)}',
        isError: true,
      );
    }
    if (identical(_selectedAgentListenSession, session)) {
      _selectedAgentListenSession = null;
    }
    addLog(
      'WebSocket',
      '[WorkBench][AgentHistory] state=listen_mode_canceled source=$source',
    );
  }

  Future<void> _handleCollectedTranscript(
    String segmentId,
    String transcript,
  ) async {
    final session = _selectedAgentCollectionSegments.remove(segmentId);
    if (session == null || !session.completeSegment(segmentId, transcript)) {
      return;
    }
    _projectSelectedAgentSession(session);
    _syncSelectedAgentTranscriptionStatus(session);
    addLog(
      'WebSocket',
      '[WorkBench][VoiceRoute] state=transcript_accumulated '
          'source=${session.source} pending=${session.hasPendingSegments}',
    );
    if (session.previewEnabled) {
      unawaited(_ensureSelectedAgentPreviewCorrection(session));
    }
    if (session.isFinishing) {
      await _submitSelectedAgentSessionIfReady(session);
    } else if (session.isCanceled &&
        !session.hasPendingSegments &&
        identical(_selectedAgentListenSession, session)) {
      _selectedAgentListenSession = null;
    }
  }

  Future<void> _submitSelectedAgentSessionIfReady(
    SelectedAgentTranscriptSession session,
  ) {
    final existing = _selectedAgentSubmissions[session.id];
    if (existing != null) {
      return existing;
    }
    if (!session.finishedWithoutTranscript && !session.canSubmit) {
      return Future<void>.value();
    }
    final submission = _performSelectedAgentSessionSubmission(session);
    _selectedAgentSubmissions[session.id] = submission;
    return submission.whenComplete(() {
      if (identical(_selectedAgentSubmissions[session.id], submission)) {
        _selectedAgentSubmissions.remove(session.id);
      }
    });
  }

  Future<void> _performSelectedAgentSessionSubmission(
    SelectedAgentTranscriptSession session,
  ) async {
    if (session.markFinishedWithoutTranscript()) {
      _selectedAgentPreviewResults.remove(session.id);
      if (identical(_selectedAgentListenSession, session)) {
        _selectedAgentListenSession = null;
      }
      if (_agentHistory.completeTargetedSpeech(
        segmentId: session.id,
        transcript: '',
        sent: false,
      )) {
        _queueAgentHistoryDisplay();
      }
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=manual_collection_empty '
            'source=${session.source} action=saved',
      );
      return;
    }
    final agentConnected = _voiceWebSocket.isAgentConnected(session.agent);
    if (agentConnected && session.previewEnabled) {
      await _ensureSelectedAgentPreviewCorrection(session);
    }
    if (!session.markSubmitted()) {
      return;
    }
    _selectedAgentSpeechRoutes[session.id] = _SelectedAgentSpeechRoute(
      endpointId: session.endpointId ?? '',
      agent: session.agent,
      source: session.source,
    );
    while (_selectedAgentSpeechRoutes.length >
        _maximumSelectedAgentSpeechRoutes) {
      _selectedAgentSpeechRoutes.remove(_selectedAgentSpeechRoutes.keys.first);
    }
    if (identical(_selectedAgentListenSession, session)) {
      _selectedAgentListenSession = null;
    }
    try {
      final correctionMode = session.sendCorrectionMode;
      final previewResult = _selectedAgentPreviewResults[session.id];
      final accepted = !agentConnected
          ? await _audioPipeline.submitCollectedTranscriptProjection(
              segmentId: session.id,
              rawTranscript: session.transcript,
              transcript: session.transcript,
              isCorrected: false,
              routeToAgent: false,
              skipReason: 'agent_disconnected',
            )
          : switch (correctionMode) {
              SelectedAgentSendCorrectionMode.reusePreview =>
                await _audioPipeline.submitCollectedTranscriptProjection(
                  segmentId: session.id,
                  rawTranscript: session.transcript,
                  transcript: session.previewTranscript!,
                  isCorrected: true,
                  previewResult: previewResult,
                ),
              SelectedAgentSendCorrectionMode.preserveRaw =>
                await _audioPipeline.submitCollectedTranscriptProjection(
                  segmentId: session.id,
                  rawTranscript: session.transcript,
                  transcript: session.transcript,
                  isCorrected: false,
                ),
              SelectedAgentSendCorrectionMode.correctAtSend =>
                await _audioPipeline.correctCollectedTranscript(
                  segmentId: session.id,
                  transcript: session.transcript,
                ),
            };
      if (!accepted) {
        throw StateError('Collected transcript was not accepted.');
      }
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=manual_collection_submitted '
            'source=${session.source} correction='
            '${correctionMode.name}',
      );
    } on Object catch (error) {
      _selectedAgentSpeechRoutes.remove(session.id);
      await _completeTranscriptProjection(
        segmentId: session.id,
        transcript: session.transcript,
        sent: false,
      );
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=manual_collection_failed '
            'source=${session.source} error=${_oneLine(error)}',
        isError: true,
      );
    } finally {
      _selectedAgentPreviewResults.remove(session.id);
    }
  }

  Future<void> _commitQueuedTranscriptFromTap(
    QueuedGlassesTranscript queued,
    QueuedTranscriptTapAction action,
  ) async {
    if (action == QueuedTranscriptTapAction.correctAndRoute) {
      final markedSending = await _glassesStatusQueue.markTranscriptSending(
        segmentId: queued.segmentId,
      );
      if (!markedSending) {
        addLog(
          'WebSocket',
          '[WorkBench][VoiceRoute] state=queued_tap '
              'action=superseded',
        );
        return;
      }
      final prioritized = await _audioPipeline.prioritizeQueuedCorrection(
        queued.segmentId,
      );
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=queued_tap '
            'action=${prioritized ? 'correction_prioritized' : 'correction_in_flight'}',
      );
      return;
    }
    if (action != QueuedTranscriptTapAction.save) {
      return;
    }
    await _glassesStatusQueue.completeTranscript(
      segmentId: queued.segmentId,
      transcript: queued.transcript,
      outcome: GlassesTranscriptOutcome.saved,
    );
    addLog(
      'WebSocket',
      '[WorkBench][VoiceRoute] state=queued_tap action=saved '
          'reason=no_leading_hey',
    );
  }

  Future<void> _openAgentHistory() async {
    if (_disposed ||
        _voiceMemo.isActive ||
        _agentHistory.isOpen ||
        _agentHistoryOpening ||
        _agentHistoryClosing) {
      return;
    }
    _agentHistoryOpening = true;
    final generation = ++_agentHistoryGeneration;
    try {
      _glassesStatusQueue.setPaused(true, owner: 'history');
      List<AgentExchangeView> exchanges = const <AgentExchangeView>[];
      List<AgentMessageView> messages = const <AgentMessageView>[];
      if (_agentExchangeStoreReady) {
        try {
          final loaded = await Future.wait<Object>(<Future<Object>>[
            _agentExchangeStore.latestForAgents(
              _voiceWebSocket.config.agentNames,
              maximumAgents: G2AgentHistoryState.maximumAgents,
            ),
            _agentExchangeStore.retainedMessagesForAgents(
              _voiceWebSocket.config.agentNames,
              maximumMessagesPerAgent: 1,
            ),
          ]);
          exchanges = loaded[0] as List<AgentExchangeView>;
          messages = loaded[1] as List<AgentMessageView>;
        } on Object {
          addLog(
            'WebSocket',
            '[WorkBench][AgentHistory] state=load_failed',
            isError: true,
          );
        }
      }
      if (_disposed ||
          _voiceMemo.isActive ||
          generation != _agentHistoryGeneration) {
        _agentHistory.close();
        _syncSelectedAgentVadMode();
        return;
      }
      final memo = _voiceMemo.records
          .where((record) => !record.isActive && record.note.trim().isNotEmpty)
          .firstOrNull;
      _agentHistory.open(
        agents: _voiceWebSocket.config.agentNames,
        exchanges: exchanges,
        messages: messages,
        memo: memo?.note,
      );
      // A check-in started before the menu was dismissed stays visible when
      // the wearer reopens it.
      _publishAgentCheckIns(render: false);
      _syncSelectedAgentVadMode();
      await _showAgentHistory(allowPageReplacement: false);
      addLog(
        'WebSocket',
        '[WorkBench][AgentHistory] state=opened '
            'agents=${_agentHistory.entries.length - 2}',
      );
    } finally {
      _agentHistoryOpening = false;
    }
  }

  Future<void> _activateAgentHistorySelection() async {
    if (_agentHistory.mode != G2AgentHistoryMode.selector) {
      await _closeAgentHistory(clearDisplay: true);
      return;
    }
    final selected = _agentHistory.selected;
    if (selected == null || selected.kind == G2AgentHistoryEntryKind.dismiss) {
      await _closeAgentHistory(clearDisplay: true);
      return;
    }
    if (selected.kind == G2AgentHistoryEntryKind.memo) {
      _agentHistory.showSelectedDetail();
      _syncSelectedAgentVadMode();
      await _showAgentHistory(allowPageReplacement: false);
      return;
    }
    List<AgentMessageView>? messages;
    if (_agentExchangeStoreReady) {
      try {
        messages = await _agentExchangeStore.retainedMessagesForAgents(
          <String>[selected.label],
          maximumMessagesPerAgent:
              G2AgentHistoryState.maximumLoadedMessagesPerAgent,
        );
      } on Object {
        addLog(
          'WebSocket',
          '[WorkBench][AgentHistory] state=message_load_failed '
              'fallback=latest',
          isError: true,
        );
      }
    }
    if (_agentHistory.mode != G2AgentHistoryMode.selector ||
        _agentHistory.selected?.label != selected.label) {
      return;
    }
    // Claim the check-in before the page is drawn so the annotation arrives
    // with the history instead of costing a second BLE write.
    final checkingIn = _beginAgentCheckIn(selected.label);
    if (messages == null) {
      _agentHistory.showAgentConversations(
        selected.exchange == null
            ? const <AgentExchangeView>[]
            : <AgentExchangeView>[selected.exchange!],
      );
    } else {
      _agentHistory.showAgentMessages(messages);
    }
    _syncSelectedAgentVadMode();
    await _showAgentHistory(allowPageReplacement: false);
    addLog(
      'WebSocket',
      '[WorkBench][AgentHistory] state=messages_opened '
          'messages=${messages?.length ?? (selected.exchange == null ? 0 : 1)}',
    );
    if (checkingIn) {
      unawaited(_sendAgentCheckIn(selected.label, selected.exchange?.id));
    }
  }

  void _queueAgentHistoryDisplay({bool allowPageReplacement = true}) {
    unawaited(_showAgentHistory(allowPageReplacement: allowPageReplacement));
  }

  /// Claims a check-in for [agent] so the first render of its page already
  /// carries the annotation. Returns false when one is already outstanding.
  bool _beginAgentCheckIn(String agent) {
    if (_disposed || !_agentCheckIns.begin(agent)) {
      return false;
    }
    _publishAgentCheckIns(render: false);
    return true;
  }

  /// Asks the selected agent for a fresh summary without blocking the page.
  ///
  /// Selection must stay responsive, so this never awaits the connect,
  /// acknowledgement, or response. The glasses annotate the agent name while
  /// the request is outstanding and retire that annotation on a correlated
  /// response, a bounded timeout, or an unavailable endpoint.
  Future<void> _sendAgentCheckIn(String agent, String? exchangeId) async {
    if (_disposed || !_agentCheckIns.isChecking(agent)) {
      return;
    }
    final target = _voiceWebSocket.config.targetForAgent(agent);
    if (target == null) {
      _failAgentCheckIn(agent, VoiceWebSocketSummaryRequestOutcome.noSentAgent);
      return;
    }
    VoiceWebSocketSummaryRequestResult result;
    try {
      result = await _voiceWebSocket.requestAgentSummary(target);
    } on Object {
      _failAgentCheckIn(agent, VoiceWebSocketSummaryRequestOutcome.unavailable);
      return;
    }
    if (_disposed) {
      return;
    }
    final requestId = result.requestId;
    if (result.outcome != VoiceWebSocketSummaryRequestOutcome.sent ||
        requestId == null) {
      _failAgentCheckIn(agent, result.outcome);
      return;
    }
    _agentCheckIns.bindRequest(agent, requestId);
    if (exchangeId != null && _agentExchangeStoreReady) {
      try {
        await _agentExchangeStore.associateSummary(
          exchangeId: exchangeId,
          requestId: requestId,
        );
      } on Object {
        addLog(
          'WebSocket',
          '[WorkBench][AgentHistory] state=check_in_correlation_failed '
              'fallback=agent_name',
          isError: true,
        );
      }
    }
    if (!_agentCheckIns.isChecking(agent)) {
      // The response or a teardown already retired this check-in.
      return;
    }
    _armAgentCheckInTimer(agent, _agentCheckInTimeout, () {
      if (!_agentCheckIns.fail(agent, AgentCheckInPhase.noUpdate)) {
        return;
      }
      _publishAgentCheckIns();
      _armAgentCheckInNoticeTimer(agent);
      addLog('WebSocket', '[WorkBench][AgentHistory] state=check_in_timeout');
    });
    addLog('WebSocket', '[WorkBench][AgentHistory] state=check_in_requested');
  }

  void _failAgentCheckIn(
    String agent,
    VoiceWebSocketSummaryRequestOutcome outcome,
  ) {
    if (!_agentCheckIns.fail(agent, AgentCheckInPhase.unavailable)) {
      return;
    }
    _publishAgentCheckIns();
    _armAgentCheckInNoticeTimer(agent);
    addLog(
      'WebSocket',
      '[WorkBench][AgentHistory] state=check_in_failed '
          'reason=${outcome.name}',
      isError: outcome == VoiceWebSocketSummaryRequestOutcome.unavailable,
    );
  }

  void _armAgentCheckInNoticeTimer(String agent) {
    _armAgentCheckInTimer(agent, _agentCheckInNoticeDuration, () {
      if (_agentCheckIns.clearNotice(agent)) {
        _publishAgentCheckIns();
      }
    });
  }

  void _armAgentCheckInTimer(
    String agent,
    Duration duration,
    void Function() onElapsed,
  ) {
    final key = agent.trim().toLowerCase();
    _agentCheckInTimers.remove(key)?.cancel();
    _agentCheckInTimers[key] = Timer(duration, () {
      _agentCheckInTimers.remove(key);
      if (_disposed) {
        return;
      }
      onElapsed();
    });
  }

  void _cancelAgentCheckInTimer(String? agent) {
    final key = agent?.trim().toLowerCase();
    if (key == null || key.isEmpty) {
      return;
    }
    _agentCheckInTimers.remove(key)?.cancel();
  }

  void _cancelAgentCheckIns() {
    for (final timer in _agentCheckInTimers.values) {
      timer.cancel();
    }
    _agentCheckInTimers.clear();
    _agentCheckIns.clearAll();
    _agentHistory.checkInAnnotations = const <String, String>{};
  }

  /// Republishes the annotation map and redraws any open menu page.
  void _publishAgentCheckIns({bool render = true}) {
    _agentHistory.checkInAnnotations = _agentCheckIns.annotations;
    if (render && _agentHistory.isOpen) {
      _queueAgentHistoryDisplay(allowPageReplacement: false);
    }
  }

  void _syncSelectedAgentVadMode() {
    _audioPipeline.setSelectedAgentDetailVadMode(
      _agentHistory.isAgentDetailSpeechTarget,
    );
  }

  Future<void> sendTestDetailThumb() async {
    if (_agentHistory.isOpen) {
      await _closeAgentHistory(clearDisplay: false);
    }
    await _historyDisplayQueue.waitForIdle();
    await g2.sendTestDetailThumb();
  }

  Future<void> _showAgentHistory({bool allowPageReplacement = true}) async {
    if (_disposed || !_agentHistory.isOpen || !g2.isConnected) {
      return;
    }
    final generation = _agentHistoryGeneration;
    final isDetail = _agentHistory.mode == G2AgentHistoryMode.detail;
    final isSelector = _agentHistory.mode == G2AgentHistoryMode.selector;
    final content = _agentHistory.render();
    final surface = _agentHistory.textSurface;
    final pageIndex = isDetail ? _agentHistory.detailPageIndex : 0;
    final pageCount = isDetail ? _agentHistory.detailPageCount : 1;
    final key =
        '$generation\u0000${_agentHistory.mode.name}\u0000'
        '$pageIndex\u0000$pageCount\u0000$content';
    await _historyDisplayQueue.schedule(
      key: key,
      render: () async {
        if (_disposed ||
            generation != _agentHistoryGeneration ||
            !_agentHistory.isOpen ||
            !g2.isConnected) {
          return;
        }
        await g2.showFullPageText(
          content,
          showPageIndicator: isDetail,
          pageIndex: pageIndex,
          pageCount: pageCount,
          borderWidth: G2Protocol.expandedTextBorderWidth,
          borderColor: G2Protocol.expandedTextBorderColor,
          paddingLength: G2Protocol.expandedTextPaddingLength,
          allowPageReplacement: allowPageReplacement,
          // History owns the full-page image container. Changing this owner
          // revokes any waveform fragments queued for the visualizer surface.
          displayOwner: 'history',
          surface: surface,
          maximumTextRows: isSelector
              ? G2AgentHistoryState.selectorMaximumRenderedRows
              : null,
        );
      },
      onError: (_) {
        addLog(
          'WebSocket',
          '[WorkBench][AgentHistory] state=display_failed',
          isError: true,
        );
      },
    );
  }

  Future<void> _closeAgentHistory({required bool clearDisplay}) async {
    if (_agentHistoryClosing ||
        (!_agentHistory.isOpen && !_agentHistoryOpening)) {
      return;
    }
    _agentHistoryClosing = true;
    _agentHistoryGeneration++;
    try {
      _agentHistoryWaitTimer?.cancel();
      _agentHistoryWaitTimer = null;
      _cancelSelectedAgentListenSession(source: 'history_close');
      _agentHistory.close();
      _syncSelectedAgentVadMode();
      _historyDisplayQueue.reset();
      // A rapid second ring tap used to clear the G2 page while the first
      // tap's Sending render was still active. Keep the logical page close
      // behind that bounded render so their multi-write firmware sequences
      // can never overlap.
      await _historyDisplayQueue.waitForIdle();
      if (clearDisplay && g2.isConnected && !g2.isMemoDisplayActive) {
        try {
          await g2.exitFullPageText();
        } on Object {
          addLog(
            'WebSocket',
            '[WorkBench][AgentHistory] state=clear_display_failed',
            isError: true,
          );
        }
      }
      if (!_voiceMemo.isActive) {
        _glassesStatusQueue.setPaused(false);
      }
      addLog('WebSocket', '[WorkBench][AgentHistory] state=closed');
    } finally {
      _agentHistoryClosing = false;
    }
  }

  void _endAgentHistoryForDisconnect({required bool clearDisplay}) {
    _cancelSelectedAgentListenSession(source: 'device_disconnect');
    if (_agentHistory.isOpen || _agentHistoryOpening) {
      unawaited(_closeAgentHistory(clearDisplay: clearDisplay));
    } else {
      _syncSelectedAgentVadMode();
    }
  }

  Future<void> _requestLastAgentSummary() async {
    if (_voiceWebSocket.lastSentAgent == null) {
      await _glassesStatusQueue.queueTransient(
        prefix: 'Update',
        message: 'Send a command first',
      );
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=summary_skipped '
            'reason=no_sent_agent',
      );
      return;
    }
    await _glassesStatusQueue.queueTransient(
      prefix: 'Update',
      message: 'Requesting',
    );
    final outcome = await _voiceWebSocket.requestLastSentAgentSummary();
    if (outcome == VoiceWebSocketSummaryRequestOutcome.sent) {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=summary_requested',
      );
      return;
    }
    await _glassesStatusQueue.queueTransient(
      prefix: 'Update',
      message: outcome == VoiceWebSocketSummaryRequestOutcome.noSentAgent
          ? 'Send a command first'
          : 'Unavailable',
    );
    addLog(
      'WebSocket',
      '[WorkBench][VoiceWebSocket] state=summary_failed '
          'reason=${outcome.name}',
      isError: outcome == VoiceWebSocketSummaryRequestOutcome.unavailable,
    );
  }

  Future<void> _handleFinalTranscript(FinalTranscriptDelivery delivery) =>
      _handleFinalTranscriptDelivery(delivery);

  Future<void> _handleFinalTranscriptDelivery(
    FinalTranscriptDelivery delivery,
  ) async {
    final segmentId = delivery.segmentId;
    final transcript = delivery.transcript;
    final selectedRoute = _selectedAgentSpeechRoutes.remove(segmentId);
    _syncSelectedAgentVadMode();
    if (!usesMoss &&
        selectedRoute == null &&
        await _voiceMemo.acceptFinalTranscript(
          segmentId,
          transcript,
          rawTranscript: delivery.rawTranscript,
        )) {
      addLog(
        'Memo',
        '[WorkBench][Memo] state=transcript_consumed stage=final '
            'websocket=skipped',
      );
      return;
    }
    if (!finalTranscriptCanRoute(delivery)) {
      await _completeTranscriptProjection(
        segmentId: segmentId,
        transcript: transcript,
        sent: false,
        translated: delivery.isTranslation,
      );
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=saved routed=false '
            'reason=${delivery.correctionFailureReason ?? 'correction_not_completed'}',
      );
      return;
    }
    final correctedRoute = selectedRoute == null
        ? _voiceWebSocket.routeForTranscript(transcript)
        : null;
    final route = selectedRoute == null
        ? _voiceWebSocket.routeForTranscript(
            transcript,
            evidenceTranscript: delivery.rawTranscript,
          )
        : _voiceWebSocket.routeTranscriptToSelectedAgent(
            endpointId: selectedRoute.endpointId,
            selectedAgent: selectedRoute.agent,
            transcript: transcript,
          );
    if (route == null) {
      await _completeTranscriptProjection(
        segmentId: segmentId,
        transcript: transcript,
        sent: false,
      );
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=saved routed=false '
            'reason=${selectedRoute != null
                ? 'selected_agent_unavailable'
                : correctedRoute == null
                ? 'no_match'
                : 'missing_leading_hey_evidence'}',
      );
      return;
    }
    final endpointId = route.endpointId;
    if (endpointId == null || !_voiceWebSocket.isEndpointReady(endpointId)) {
      await _completeTranscriptProjection(
        segmentId: segmentId,
        transcript: transcript,
        sent: false,
      );
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=saved routed=false '
            'reason=agent_disconnected',
      );
      return;
    }
    if (!delivery.isCorrected) {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=uncorrected_route '
            'reason=${delivery.correctionFailureReason ?? 'correction_unavailable'} '
            'transcript=raw',
        isWarning: true,
      );
    }
    final deliveryKey = transcriptDeliveryKey(segmentId);
    if (!_reserveTranscriptDelivery(deliveryKey)) {
      await _completeTranscriptProjection(
        segmentId: segmentId,
        transcript: transcript,
        sent:
            _transcriptDeliveryState(deliveryKey) ==
            SavedTranscriptDeliveryState.sent,
      );
      return;
    }
    try {
      if (selectedRoute == null) {
        await _glassesStatusQueue.markTranscriptSending(segmentId: segmentId);
      }
      _audioPipeline.updateTranscriptDelivery(
        segmentId,
        transcript,
        TranscriptPreviewStatus.sending,
      );
      final sendResult = await _voiceWebSocket.sendAgentMessageWithResult(
        endpointId: route.endpointId!,
        agent: route.agent,
        message: route.message,
        deliveryMode: deliveryModeForAgentRoute(
          explicitlySelected: selectedRoute != null,
        ),
      );
      final sent = sendResult.sent;
      if (sent) {
        _webSocketMessageStore.markTranscriptAcknowledged(deliveryKey);
        _safeNotify();
      }
      await completeAgentRouteConsumers(
        updateDisplay: () => _completeTranscriptProjection(
          segmentId: segmentId,
          transcript: transcript,
          sent: sent,
        ),
        persistAcknowledgedMessage: sent
            ? () => _persistAcknowledgedAgentMessage(
                sendResult,
                transcriptId: segmentId,
              )
            : null,
      );
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] '
            'state=${sent ? 'sent' : 'saved'} routed=true '
            'source=${selectedRoute?.source ?? 'spoken_invocation'}',
      );
    } finally {
      _releaseTranscriptDelivery(deliveryKey);
    }
  }

  Future<void> _completeTranscriptProjection({
    required String segmentId,
    required String transcript,
    required bool sent,
    bool translated = false,
  }) async {
    _audioPipeline.updateTranscriptDelivery(
      segmentId,
      transcript,
      sent
          ? TranscriptPreviewStatus.sent
          : (translated
                ? TranscriptPreviewStatus.translated
                : TranscriptPreviewStatus.saved),
    );
    if (_agentHistory.completeTargetedSpeech(
      segmentId: segmentId,
      transcript: transcript,
      sent: sent,
    )) {
      _queueAgentHistoryDisplay();
      return;
    }
    await _glassesStatusQueue.completeTranscript(
      segmentId: segmentId,
      transcript: transcript,
      outcome: sent
          ? GlassesTranscriptOutcome.sent
          : GlassesTranscriptOutcome.saved,
    );
  }

  Future<void> _handleQueuedTranscript(
    String segmentId,
    String transcript,
  ) async {
    final selectedRoute = _selectedAgentSpeechRoutes[segmentId];
    if (!usesMoss &&
        selectedRoute == null &&
        _voiceMemo.acceptRawTranscript(segmentId, transcript)) {
      addLog(
        'Memo',
        '[WorkBench][Memo] state=transcript_consumed stage=raw '
            'websocket=skipped',
      );
      return;
    }
    if (selectedRoute != null) {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceRoute] state=queued '
            'source=${selectedRoute.source} correction=required',
      );
      if (_agentHistory.showTargetedSpeechTranscript(
        segmentId: segmentId,
        transcript: transcript,
      )) {
        _queueAgentHistoryDisplay();
        return;
      }
    }
    await _glassesStatusQueue.queueTranscript(
      segmentId: segmentId,
      transcript: transcript,
    );
  }

  Future<void> _handleInboundWebSocketEvent(
    VoiceWebSocketInboundEvent event,
  ) async {
    final message = event.message;
    Object? persistenceError;
    SavedWebSocketMessage? savedMessage;
    try {
      final saved = await _webSocketMessageStore.save(
        direction: WebSocketMessageDirection.received,
        message: message,
      );
      _safeNotify();
      savedMessage = saved;
      _scheduleWebSocketMessageExport(
        saved,
        successState: 'received_saved',
        failureState: 'received_export_failed',
      );
    } on Object catch (error) {
      persistenceError = error;
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=received_save_failed '
            'action=check_app_storage',
        isError: true,
      );
    }
    // A server that omits the agent name on a summary response still belongs
    // to the agent whose check-in requested it. Without this the response is
    // saved but never indexed into that agent's history.
    final checkInAgent = _agentCheckIns.agentForRequest(event.requestId);
    if (savedMessage != null && _agentExchangeStoreReady) {
      try {
        var indexedAgent = event.agent ?? checkInAgent;
        final exchangeId = await _agentExchangeStore.attachResponse(
          responsePath: savedMessage.path,
          kind: event.kind.name,
          requestId: event.requestId,
          agent: indexedAgent,
          allowLegacyAgentMatch: false,
        );
        final exchange = exchangeId == null
            ? null
            : await _agentExchangeStore.viewById(exchangeId);
        indexedAgent ??= exchange?.agent;
        if (exchangeId != null &&
            _agentHistory.waitingExchangeId == exchangeId) {
          final response = exchange?.response;
          if (response != null &&
              _agentHistory.acceptResponse(
                exchangeId,
                response,
                receivedAt: exchange?.responseAt,
              )) {
            _agentHistoryWaitTimer?.cancel();
            _agentHistoryWaitTimer = null;
            _queueAgentHistoryDisplay(allowPageReplacement: false);
          }
        }
        // Retire the annotation before the refresh so one render carries both
        // the new message row and the cleared agent name.
        if (_agentCheckIns.completeForRequest(event.requestId)) {
          _cancelAgentCheckInTimer(checkInAgent);
          _agentHistory.checkInAnnotations = _agentCheckIns.annotations;
        }
        final refreshed = await _refreshOpenAgentHistoryFor(indexedAgent);
        if (!refreshed && indexedAgent != null) {
          // Keep that agent's menu row current so the summary is readable
          // without reopening it. Only redraw when the menu itself is the
          // visible page; another agent's open detail must not be disturbed.
          _agentHistory.updateSelectorPreview(indexedAgent, message);
          if (_agentHistory.mode == G2AgentHistoryMode.selector) {
            _queueAgentHistoryDisplay(allowPageReplacement: false);
          }
        }
      } on Object {
        addLog(
          'WebSocket',
          '[WorkBench][AgentHistory] state=response_index_failed '
              'fallback=message_file',
          isError: true,
        );
      }
    }
    if (_sharedMessageViewActive) {
      unawaited(_refreshAgentMessages());
    }
    await _glassesStatusQueue.queueTransient(
      prefix: 'Received',
      message: message,
    );
    addLog(
      'WebSocket',
      '[WorkBench][VoiceWebSocket] state=received '
          'characters=${message.length}',
    );
    if (persistenceError != null) {
      throw StateError('Inbound message persistence failed.');
    }
  }

  Future<SavedWebSocketMessage?> _archiveWebSocketMessage({
    required WebSocketMessageDirection direction,
    required String message,
    required String failureState,
    String? transcriptId,
  }) async {
    try {
      final saved = await _webSocketMessageStore.save(
        direction: direction,
        message: message,
        transcriptId: transcriptId,
      );
      _safeNotify();
      _scheduleWebSocketMessageExport(
        saved,
        successState: 'message_exported',
        failureState: 'message_export_failed',
      );
      return saved;
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=$failureState '
            'action=check_app_storage',
        isError: true,
      );
      return null;
    }
  }

  void _scheduleWebSocketMessageExport(
    SavedWebSocketMessage saved, {
    required String successState,
    required String failureState,
  }) {
    _webSocketExportTail = _webSocketExportTail.then(
      (_) => _exportWebSocketMessage(
        saved,
        successState: successState,
        failureState: failureState,
      ),
    );
  }

  Future<void> _exportWebSocketMessage(
    SavedWebSocketMessage saved, {
    required String successState,
    required String failureState,
  }) async {
    try {
      final exported = await _sharedAudioExportStore
          .exportFiles(<String>[saved.path])
          .timeout(_webSocketExportTimeout);
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=$successState '
            'shared=${exported > 0}',
      );
      if (exported > 0 && _sharedMessageViewActive) {
        unawaited(_refreshSharedWebSocketMessages());
      }
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=$failureState '
            'fallback=app_private',
        isError: true,
      );
    }
  }

  Future<void> _persistAcknowledgedAgentMessage(
    VoiceWebSocketSendResult result, {
    String? transcriptId,
  }) async {
    final saved = await _archiveWebSocketMessage(
      direction: WebSocketMessageDirection.sent,
      message: '${result.agent}: ${result.message}',
      failureState: 'sent_save_failed',
      transcriptId: transcriptId,
    );
    if (saved == null || !_agentExchangeStoreReady) {
      return;
    }
    try {
      await _agentExchangeStore.recordSent(
        agent: result.agent,
        messagePath: saved.path,
        legacy: result.legacy,
        requestId: result.requestId,
      );
      await _refreshOpenAgentHistoryFor(result.agent);
      await _refreshAgentMessages();
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][AgentHistory] state=sent_index_failed '
            'fallback=message_file',
        isError: true,
      );
    }
  }

  Future<void> _refreshAgentMessages() async {
    final generation = ++_agentMessageRefreshGeneration;
    if (!_agentExchangeStoreReady) {
      _agentMessages = const <AgentMessageView>[];
      _agentMessageError = 'Agent message history is unavailable.';
      _isLoadingAgentMessages = false;
      _safeNotify();
      return;
    }
    final agents = _voiceWebSocket.config.agentNames;
    if (agents.isEmpty) {
      _agentMessages = const <AgentMessageView>[];
      _agentMessageError = null;
      _isLoadingAgentMessages = false;
      _safeNotify();
      return;
    }
    _isLoadingAgentMessages = true;
    _agentMessageError = null;
    _safeNotify();
    try {
      final messages = await _agentExchangeStore.retainedMessagesForAgents(
        agents,
      );
      if (generation == _agentMessageRefreshGeneration) {
        _agentMessages = messages;
      }
    } on Object {
      if (generation == _agentMessageRefreshGeneration) {
        _agentMessageError = 'Could not load agent messages. Retry.';
      }
    } finally {
      if (generation == _agentMessageRefreshGeneration) {
        _isLoadingAgentMessages = false;
        _safeNotify();
      }
    }
  }

  Future<bool> _refreshOpenAgentHistoryFor(String? agent) async {
    final openAgent = _agentHistory.openDetailAgent;
    final normalizedAgent = agent?.trim().toLowerCase();
    if (_disposed ||
        !_agentExchangeStoreReady ||
        openAgent == null ||
        normalizedAgent == null ||
        normalizedAgent.isEmpty ||
        openAgent.trim().toLowerCase() != normalizedAgent) {
      return false;
    }
    try {
      final messages = await _agentExchangeStore.retainedMessagesForAgents(
        <String>[openAgent],
        maximumMessagesPerAgent:
            G2AgentHistoryState.maximumLoadedMessagesPerAgent,
      );
      if (!_agentHistory.refreshOpenAgentMessages(
        agent: openAgent,
        messages: messages,
      )) {
        return false;
      }
      _syncSelectedAgentVadMode();
      _queueAgentHistoryDisplay(allowPageReplacement: false);
      addLog(
        'WebSocket',
        '[WorkBench][AgentHistory] state=messages_refreshed '
            'source=socket messages=${messages.length}',
      );
      return true;
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][AgentHistory] state=message_refresh_failed '
            'fallback=durable_history',
        isError: true,
      );
      return false;
    }
  }

  void _scheduleVoiceMemoExport(String markdownPath) {
    if (_disposed || !_sharedAudioExportStore.hasSharedFolder) {
      return;
    }
    _memoExportTail = _memoExportTail.then(
      (_) => _exportVoiceMemoMarkdown(markdownPath),
    );
  }

  Future<void> _exportVoiceMemoMarkdown(String markdownPath) async {
    if (_disposed || !_sharedAudioExportStore.hasSharedFolder) {
      return;
    }
    try {
      final exported = await _sharedAudioExportStore
          .exportFiles(<String>[markdownPath])
          .timeout(_webSocketExportTimeout);
      addLog(
        'Memo',
        '[WorkBench][Memo] state=markdown_exported shared=${exported > 0}',
      );
    } on Object {
      addLog(
        'Memo',
        '[WorkBench][Memo] state=markdown_export_failed fallback=app_private',
        isError: true,
      );
    }
  }

  Future<void> _syncVoiceMemos() async {
    if (_disposed || !_sharedAudioExportStore.hasSharedFolder) {
      return;
    }
    try {
      await _sharedAudioExportStore.ensureMemoFolder();
      final paths = await _voiceMemo.savedMarkdownPaths();
      if (paths.isEmpty) {
        return;
      }
      final exported = await _sharedAudioExportStore.exportFiles(paths);
      addLog(
        'Memo',
        '[WorkBench][Memo] state=markdown_sync files=$exported',
      );
    } on Object {
      addLog(
        'Memo',
        '[WorkBench][Memo] state=markdown_sync_failed '
            'action=choose_folder_again',
        isError: true,
      );
    }
  }

  Future<void> _syncWebSocketMessages() async {
    if (!_sharedAudioExportStore.hasSharedFolder) {
      return;
    }
    try {
      final paths = await _webSocketMessageStore.savedPaths();
      if (paths.isEmpty) {
        return;
      }
      final exported = await _sharedAudioExportStore.exportFiles(paths);
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=message_sync '
            'files=$exported',
      );
    } on Object {
      addLog(
        'WebSocket',
        '[WorkBench][VoiceWebSocket] state=message_sync_failed '
            'action=choose_folder_again',
        isError: true,
      );
    }
  }

  Future<void> _refreshSharedWebSocketMessages() async {
    try {
      await _sharedAudioExportStore.refreshMessages();
    } on Object {
      // The Messages view exposes the retained load error and a manual retry.
    }
  }

  void _unexpectedG2Disconnect(String side) {
    if (_g2UnexpectedlyDisconnected || _disposed) {
      return;
    }
    _g2UnexpectedlyDisconnected = true;
    _endAgentHistoryForDisconnect(clearDisplay: false);
    _lastControllerLinkKey = null;
    addLog(
      'Pipeline',
      '[WorkBench][Bluetooth] state=disconnected expected=false side=$side',
      isError: true,
    );
    _audioPipeline.handleWearableDisconnect(expected: false);
    _voiceMemo.handleWearableDisconnect();
  }

  void _handleUnsafeCapture() {
    if (_disposed) {
      return;
    }
    if (microphoneOwnsInput) {
      unawaited(_stopFailedMicrophone());
      return;
    }
    addLog(
      'Pipeline',
      '[WorkBench][Capture] state=dropped action=disconnect',
      isError: true,
    );
    unawaited(disconnectAll());
  }

  void _audioChanged() {
    if (_disposed) {
      return;
    }
    if (_lifecycleState != AppLifecycleState.resumed) {
      _safeNotify();
      return;
    }
    if (_audioNotifyTimer != null) {
      return;
    }
    // G2 delivers about 100 LC3 frames per second. Keep processing every
    // frame, but repaint the Flutter UI at a smooth 30 FPS so BLE callbacks
    // and latency-sensitive gesture writes are not competing with 100 full
    // home-page rebuilds every second.
    _audioNotifyTimer = Timer(_audioUiFrameInterval, () {
      _audioNotifyTimer = null;
      _safeNotify();
    });
  }

  void _safeNotify() {
    if (_disposed) {
      return;
    }
    if (_lifecycleState == AppLifecycleState.resumed) {
      notifyListeners();
      return;
    }
    // BLE and audio stay fully active in the background. Only coalesce
    // non-visible Flutter UI notifications so they cannot build avoidable
    // rendering/state pressure while another app is in front.
    _backgroundNotifyTimer ??= Timer(const Duration(seconds: 1), () {
      _backgroundNotifyTimer = null;
      if (!_disposed) {
        notifyListeners();
      }
    });
  }

  static String _oneLine(Object value) =>
      '$value'.replaceAll(RegExp(r'\s+'), ' ').trim();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    addLog('Lifecycle', state.name);
    if (state != AppLifecycleState.resumed) {
      _audioNotifyTimer?.cancel();
      _audioNotifyTimer = null;
    }
    if (state == AppLifecycleState.resumed) {
      if (_keywordHighlights.prune(DateTime.now())) {
        _scheduleKeywordHighlightExpiry();
      }
      _backgroundNotifyTimer?.cancel();
      _backgroundNotifyTimer = null;
      unawaited(_conversationAnalysis.resumeAfterMemoryPressure());
      _mossConversations.resumeAfterMemoryPressure();
      _safeNotify();
    }
    unawaited(
      _runtime.handleLifecycleState(
        state,
        wearableSessionActive: _hasWearableSession,
      ),
    );
  }

  @override
  void didHaveMemoryPressure() {
    _backgroundNotifyTimer?.cancel();
    _backgroundNotifyTimer = null;
    if (logs.length > _memoryPressureLogEntries) {
      logs.removeRange(_memoryPressureLogEntries, logs.length);
    }
    if (!scanning) {
      _g2Discovery.clear();
      _r1ById.clear();
      _loggedR1Advertisements.clear();
    }
    addLog(
      'Runtime',
      'Released nonessential diagnostic history after memory pressure',
    );
    unawaited(_audioPipeline.handleMemoryPressure());
    unawaited(_conversationAnalysis.handleMemoryPressure());
    _mossConversations.handleMemoryPressure();
    unawaited(_voiceMemo.handleMemoryPressure());
    unawaited(_closeAgentHistory(clearDisplay: true));
  }

  Future<void> _disposeAudioInputs() async {
    try {
      await _microphone.stop();
    } on Object {
      // Native lifecycle cleanup also releases recording if shutdown fails.
    } finally {
      _microphone.dispose();
      await _audioPipeline.dispose();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _keywordHighlightTimer?.cancel();
    _stopSelectedAgentTranscriptionBlink();
    _selectedAgentPreviewResults.clear();
    _agentHistoryWaitTimer?.cancel();
    _agentHistoryWaitTimer = null;
    _cancelAgentCheckIns();
    _agentHistory.close();
    WidgetsBinding.instance.removeObserver(this);
    _sharedAudioExportStore.removeListener(_sharedStorageChanged);
    _voiceWebSocket.removeListener(_voiceWebSocketChanged);
    _glassesStatusQueue.dispose();
    _sharedAudioExportStore.dispose();
    _scanTimer?.cancel();
    _notifyTimer?.cancel();
    _audioNotifyTimer?.cancel();
    _backgroundNotifyTimer?.cancel();
    unawaited(_scanSubscription?.cancel());
    unawaited(_statusSubscription?.cancel());
    unawaited(g2.dispose());
    unawaited(r1.dispose());
    unawaited(_conversationAnalysis.dispose());
    unawaited(_mossConversations.dispose());
    unawaited(_voiceMemo.dispose());
    _microphone.removeListener(_safeNotify);
    unawaited(_disposeAudioInputs());
    unawaited(_voiceWebSocket.close());
    unawaited(_runtime.dispose());
    super.dispose();
  }
}
