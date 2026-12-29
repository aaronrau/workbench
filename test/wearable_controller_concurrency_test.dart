import 'dart:async';
import 'dart:convert';

import 'package:even_g2_r1_poc/src/audio/audio_pipeline_coordinator.dart';
import 'package:even_g2_r1_poc/src/protocol/g2_text_layout.dart';
import 'package:even_g2_r1_poc/src/wearable_controller.dart';
import 'package:even_g2_r1_poc/src/websocket/g2_agent_history_state.dart';
import 'package:even_g2_r1_poc/src/websocket/voice_websocket_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('synthetic sending fixture owns an inert tapped detail', () {
    final state = G2AgentHistoryState();

    openSimulatedAgentSendingFixture(state);

    expect(state.mode, G2AgentHistoryMode.detail);
    expect(state.isAgentDetail, isTrue);
    expect(state.detailListenModeSelected, isFalse);
    expect(state.detailSpeechState, G2AgentDetailSpeechState.sending);
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 0,
        isAgentDetail: state.isAgentDetail,
        detailControl: state.detailControl,
        listenModeSelected: state.detailListenModeSelected,
        speechState: state.detailSpeechState,
      ),
      AgentDetailTranscriptTapAction.ignore,
    );
  });

  test(
    'primary STT dispatch does not await conversation analysis handoff',
    () async {
      var primaryDispatched = false;
      var conversationDispatched = false;
      Object? conversationError;

      dispatchFinalizedSpeechConsumers(
        dispatchPrimaryTranscription: () => primaryDispatched = true,
        dispatchConversationAnalysis: () {
          conversationDispatched = true;
          throw StateError('synthetic independent worker failure');
        },
        onConversationDispatchError: (error) => conversationError = error,
      );

      expect(primaryDispatched, isTrue);
      expect(
        conversationDispatched,
        isFalse,
        reason: 'The optional path must be scheduled independently.',
      );

      await Future<void>.delayed(Duration.zero);
      expect(conversationDispatched, isTrue);
      expect(conversationError, isA<StateError>());
    },
  );

  test(
    'coalesces duplicate display work while the first render is active',
    () async {
      final queue = CoalescedDisplayQueue();
      final started = Completer<void>();
      final release = Completer<void>();
      var renders = 0;

      Future<void> render() async {
        renders++;
        if (!started.isCompleted) {
          started.complete();
        }
        await release.future;
      }

      final first = queue.schedule(key: 'same-page', render: render);
      await started.future;
      final duplicates = List<Future<void>>.generate(
        20,
        (_) => queue.schedule(key: 'same-page', render: render),
      );
      release.complete();
      await Future.wait(<Future<void>>[first, ...duplicates]);

      expect(renders, 1);
    },
  );

  test('renders a changed display once after the active render', () async {
    final queue = CoalescedDisplayQueue();
    final started = Completer<void>();
    final release = Completer<void>();
    final rendered = <String>[];

    final first = queue.schedule(
      key: 'selector',
      render: () async {
        rendered.add('selector');
        started.complete();
        await release.future;
      },
    );
    await started.future;
    final detail = queue.schedule(
      key: 'detail-1',
      render: () async => rendered.add('detail-1'),
    );
    final duplicate = queue.schedule(
      key: 'detail-1',
      render: () async => rendered.add('duplicate'),
    );
    release.complete();
    await Future.wait(<Future<void>>[first, detail, duplicate]);

    expect(rendered, <String>['selector', 'detail-1']);
  });

  test('renders only the latest swipe page after an active render', () async {
    final queue = CoalescedDisplayQueue();
    final started = Completer<void>();
    final release = Completer<void>();
    final rendered = <String>[];

    final first = queue.schedule(
      key: 'detail-1',
      render: () async {
        rendered.add('detail-1');
        started.complete();
        await release.future;
      },
    );
    await started.future;
    final second = queue.schedule(
      key: 'detail-2',
      render: () async => rendered.add('detail-2'),
    );
    final third = queue.schedule(
      key: 'detail-3',
      render: () async => rendered.add('detail-3'),
    );
    final fourth = queue.schedule(
      key: 'detail-4',
      render: () async => rendered.add('detail-4'),
    );
    release.complete();
    await Future.wait(<Future<void>>[first, second, third, fourth]);

    expect(rendered, <String>['detail-1', 'detail-4']);
  });

  test(
    'reset drops pending display work and waits for the active render',
    () async {
      final queue = CoalescedDisplayQueue();
      final started = Completer<void>();
      final release = Completer<void>();
      var pendingRendered = false;

      final active = queue.schedule(
        key: 'sending',
        render: () async {
          started.complete();
          await release.future;
        },
      );
      await started.future;
      final pending = queue.schedule(
        key: 'newer-sending',
        render: () async => pendingRendered = true,
      );

      queue.reset();
      var becameIdle = false;
      final idle = queue.waitForIdle().then((_) => becameIdle = true);
      await Future<void>.delayed(Duration.zero);

      expect(becameIdle, isFalse);
      expect(pendingRendered, isFalse);

      release.complete();
      await Future.wait(<Future<void>>[active, pending, idle]);

      expect(becameIdle, isTrue);
      expect(pendingRendered, isFalse);
    },
  );

  test('retries a display key after a failed render', () async {
    final queue = CoalescedDisplayQueue();
    var attempts = 0;
    var failures = 0;

    await queue.schedule(
      key: 'detail',
      render: () async {
        attempts++;
        throw StateError('synthetic display failure');
      },
      onError: (_) => failures++,
    );
    await queue.schedule(key: 'detail', render: () async => attempts++);

    expect(attempts, 2);
    expect(failures, 1);
  });

  test('double tap requests an agent update outside a voice memo', () {
    expect(
      resolveWearableGestureAction(gestureType: 3, memoActive: false),
      WearableGestureAction.requestAgentSummary,
    );
  });

  test('double tap keeps voice memo finalization priority', () {
    expect(
      resolveWearableGestureAction(gestureType: 3, memoActive: true),
      WearableGestureAction.finishMemo,
    );
  });

  test('memo commands and active memo utterances stay ineligible for agent routing', () {
    expect(
      correctionOutcomeForSkipReason('memo_command'),
      TranscriptCorrectionOutcome.ineligible,
    );
    expect(
      correctionOutcomeForSkipReason('memo_active'),
      TranscriptCorrectionOutcome.ineligible,
    );
    expect(
      finalTranscriptCanRoute(
        const FinalTranscriptDelivery(
          segmentId: 'seg-memo',
          rawTranscript: 'Hey Memo, take a note',
          transcript: 'Hey Memo, take a note',
          isCorrected: false,
          correctionOutcome: TranscriptCorrectionOutcome.ineligible,
          correctionFailureReason: 'memo_command',
        ),
      ),
      isFalse,
    );
  });

  test('other gestures remain available to the normal gesture flow', () {
    for (final gestureType in <int>[0, 1, 2, 4]) {
      expect(
        resolveWearableGestureAction(
          gestureType: gestureType,
          memoActive: false,
        ),
        WearableGestureAction.ignore,
      );
    }
  });

  test('debug key presses map to typed R1 controller events', () {
    final tap = simulatedR1GestureEvent(0);
    final swipe = simulatedR1GestureEvent(2);

    expect(tap.name, 'single_tap');
    expect(tap.source, 2);
    expect(tap.isFromR1, isTrue);
    expect(swipe.name, 'swipe_down');
    expect(swipe.source, 2);
    expect(() => simulatedR1GestureEvent(4), throwsArgumentError);
  });

  test('debug selector fixtures keep two-line paging within safe limits', () {
    for (
      var fixture = 0;
      fixture < simulatedAgentSelectorFixtureCount;
      fixture++
    ) {
      final state = G2AgentHistoryState();
      openSimulatedAgentSelectorFixture(state, fixture);
      final windows = <String>{};

      for (var step = 0; step < state.entries.length * 2; step++) {
        final rendered = state.render();
        final rows = rendered.split('\n');
        windows.add(rendered);
        expect(
          rows.length,
          lessThanOrEqualTo(G2AgentHistoryState.selectorMaximumRenderedRows),
        );
        expect(utf8.encode(rendered).length, lessThanOrEqualTo(2000));
        for (final row in rows) {
          expect(
            G2TextLayout.history.textWidth(row),
            lessThanOrEqualTo(G2TextLayout.history.wrappingWidthPixels),
          );
        }
        state.selectNext();
      }
      for (var step = 0; step < state.entries.length; step++) {
        state.selectPrevious();
        expect(
          state.render().split('\n').length,
          lessThanOrEqualTo(G2AgentHistoryState.selectorMaximumRenderedRows),
        );
      }

      if (fixture > 0) {
        expect(windows.length, greaterThan(1));
      }
      if (fixture == 1) {
        final rows = windows.first.split('\n');
        expect(rows[1], contains('[Pike] A deliberately long'));
        expect(rows[2], startsWith('     '));
        expect(rows[2], endsWith('…'));
        expect(
          windows.first,
          isNot(contains(RegExp(r'\b\d+(?:sec|min|hr|day|mon)\b'))),
        );
      }
    }
    expect(
      () => openSimulatedAgentSelectorFixture(G2AgentHistoryState(), 4),
      throwsArgumentError,
    );
  });

  test('single tap commits a queued transcript before opening history', () {
    expect(
      resolveQueuedTranscriptTapAction(
        gestureType: 0,
        memoActive: false,
        queuedTranscript: 'Hey Flux, run the checks.',
      ),
      QueuedTranscriptTapAction.correctAndRoute,
    );
    expect(
      resolveQueuedTranscriptTapAction(
        gestureType: 0,
        memoActive: false,
        queuedTranscript: 'Save this locally.',
      ),
      QueuedTranscriptTapAction.save,
    );
    expect(
      resolveQueuedTranscriptTapAction(
        gestureType: 0,
        memoActive: false,
        queuedTranscript: 'Please, hey Flux, run the checks.',
      ),
      QueuedTranscriptTapAction.save,
    );
  });

  test('queued transcript tap does not override active Memo', () {
    expect(
      resolveQueuedTranscriptTapAction(
        gestureType: 0,
        memoActive: true,
        queuedTranscript: 'Hey Flux, run the checks.',
      ),
      QueuedTranscriptTapAction.none,
    );
  });

  test('detail tap activates, exits, sends, and ignores repeats by state', () {
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 0,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
        listenModeSelected: false,
        speechState: null,
      ),
      AgentDetailTranscriptTapAction.activateListenMode,
    );
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 0,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
        listenModeSelected: true,
        speechState: null,
      ),
      AgentDetailTranscriptTapAction.exitListenMode,
    );
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 0,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
        listenModeSelected: true,
        speechState: G2AgentDetailSpeechState.listening,
      ),
      AgentDetailTranscriptTapAction.finishSpeech,
    );
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 0,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
        listenModeSelected: false,
        speechState: G2AgentDetailSpeechState.sending,
      ),
      AgentDetailTranscriptTapAction.ignore,
    );
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 1,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
        listenModeSelected: false,
        speechState: G2AgentDetailSpeechState.sending,
      ),
      AgentDetailTranscriptTapAction.none,
    );
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 0,
        isAgentDetail: false,
        detailControl: G2AgentDetailControl.listen,
        listenModeSelected: false,
        speechState: null,
      ),
      AgentDetailTranscriptTapAction.none,
    );
    expect(
      resolveAgentDetailTranscriptTapAction(
        gestureType: 0,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.back,
        listenModeSelected: false,
        speechState: null,
      ),
      AgentDetailTranscriptTapAction.returnToSelector,
    );
  });

  test('detail swipes move between controls before paging', () {
    expect(
      resolveAgentDetailSwipeAction(
        gestureType: 2,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
      ),
      AgentDetailSwipeAction.nextPage,
    );
    expect(
      resolveAgentDetailSwipeAction(
        gestureType: 2,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
      ),
      AgentDetailSwipeAction.nextPage,
    );
    expect(
      resolveAgentDetailSwipeAction(
        gestureType: 1,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
      ),
      AgentDetailSwipeAction.focusBack,
    );
    expect(
      resolveAgentDetailSwipeAction(
        gestureType: 2,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.back,
      ),
      AgentDetailSwipeAction.focusListen,
    );
    expect(
      resolveAgentDetailSwipeAction(
        gestureType: 1,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.back,
      ),
      AgentDetailSwipeAction.previousPage,
    );
    expect(
      resolveAgentDetailSwipeAction(
        gestureType: 0,
        isAgentDetail: true,
        detailControl: G2AgentDetailControl.listen,
      ),
      AgentDetailSwipeAction.none,
    );
    expect(
      resolveAgentDetailSwipeAction(
        gestureType: 2,
        isAgentDetail: false,
        detailControl: G2AgentDetailControl.listen,
      ),
      AgentDetailSwipeAction.nextPage,
    );
  });

  test('a Gemma-corrected final transcript can route', () {
    expect(
      finalTranscriptCanRoute(
        const FinalTranscriptDelivery(
          segmentId: 'segment-1',
          rawTranscript: 'pull the ladies changes',
          transcript: 'Pull the latest changes.',
          isCorrected: true,
          correctionOutcome: TranscriptCorrectionOutcome.corrected,
        ),
      ),
      isTrue,
    );
  });

  test('speech that was never a correction candidate cannot route', () {
    for (final reason in <String>[
      'no_wake_word',
      'wake_no_match',
      'agent_disconnected',
      'empty_transcript',
    ]) {
      expect(
        finalTranscriptCanRoute(
          FinalTranscriptDelivery(
            segmentId: 'segment-1',
            rawTranscript: 'Hey everyone, pull the ladies changes',
            transcript: 'Hey everyone, pull the ladies changes',
            isCorrected: false,
            correctionOutcome: correctionOutcomeForSkipReason(reason),
            correctionFailureReason: reason,
          ),
        ),
        isFalse,
        reason: '$reason must default cleanly to saved without routing',
      );
    }
  });

  test('queued transcript tap saves when routing target is disconnected', () {
    expect(
      resolveQueuedTranscriptTapAction(
        gestureType: 0,
        memoActive: false,
        queuedTranscript: 'Hey Flux, run the checks.',
        canRoute: false,
      ),
      QueuedTranscriptTapAction.save,
    );
  });

  test('a correction outage still routes the durable raw transcript', () {
    for (final reason in <String>[
      'retry_exhausted',
      'service_unavailable',
      'model_missing',
      'correction_disabled',
      'prompt_too_long',
    ]) {
      expect(
        finalTranscriptCanRoute(
          FinalTranscriptDelivery(
            segmentId: 'segment-1',
            rawTranscript: 'hey pike pull the latest changes',
            transcript: 'hey pike pull the latest changes',
            isCorrected: false,
            correctionOutcome: correctionOutcomeForSkipReason(reason),
            correctionFailureReason: reason,
          ),
        ),
        isTrue,
        reason: 'a $reason outage must not swallow a spoken command',
      );
    }
  });

  test('selected-agent delivery uses the retrying outbound queue', () {
    expect(
      deliveryModeForAgentRoute(explicitlySelected: true),
      VoiceWebSocketDeliveryMode.queued,
    );
    expect(
      deliveryModeForAgentRoute(explicitlySelected: false),
      VoiceWebSocketDeliveryMode.queued,
    );
  });

  test('history swipes follow the G2 viewport direction', () {
    expect(
      resolveAgentHistorySelectionMove(1),
      AgentHistorySelectionMove.previous,
    );
    expect(resolveAgentHistorySelectionMove(2), AgentHistorySelectionMove.next);
    expect(resolveAgentHistorySelectionMove(3), AgentHistorySelectionMove.none);
  });

  test(
    'updates Sent display while acknowledged message persistence runs',
    () async {
      final persistenceStarted = Completer<void>();
      final releasePersistence = Completer<void>();
      var displayUpdated = false;

      final completed = completeAgentRouteConsumers(
        updateDisplay: () async {
          displayUpdated = true;
        },
        persistAcknowledgedMessage: () async {
          persistenceStarted.complete();
          await releasePersistence.future;
        },
      );

      await persistenceStarted.future;
      expect(displayUpdated, isTrue);

      var routeCompleted = false;
      unawaited(completed.then((_) => routeCompleted = true));
      await Future<void>.delayed(Duration.zero);
      expect(routeCompleted, isFalse);

      releasePersistence.complete();
      await completed;
      expect(routeCompleted, isTrue);
    },
  );

  test(
    'does not persist a message when the send was not acknowledged',
    () async {
      var displayUpdated = false;

      await completeAgentRouteConsumers(
        updateDisplay: () async {
          displayUpdated = true;
        },
      );

      expect(displayUpdated, isTrue);
    },
  );
}
