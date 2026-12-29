import 'dart:async';

import 'package:even_g2_r1_poc/src/audio/shared_audio_export_store.dart';
import 'package:even_g2_r1_poc/src/audio/voice_memo_models.dart';
import 'package:even_g2_r1_poc/src/audio/voice_memo_store.dart';
import 'package:even_g2_r1_poc/src/ble/ble_models.dart';
import 'package:even_g2_r1_poc/src/ui/home_history_panel.dart';
import 'package:even_g2_r1_poc/src/ui/workbench_theme.dart';
import 'package:even_g2_r1_poc/src/websocket/agent_exchange_store.dart';
import 'package:even_g2_r1_poc/src/websocket/voice_websocket_client.dart';
import 'package:even_g2_r1_poc/src/websocket/voice_websocket_config.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  _eventRowTests();
  testWidgets('shows MOSS profile labels alongside existing conversation turns', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const [],
          transcriptionProgress:
              'Transcribing sample · 31s elapsed\n2 queued · 1 unable to transcribe · 3 completed\nLast issue: sample-bad · incomplete speaker timestamps · audio saved',
          conversations: [
            SharedConversationTurn(
              id: 'moss-sample-1',
              conversationId: 'moss-sample',
              speakerId: 'primary-user',
              speakerLabel: 'You',
              text: 'Synthetic MOSS phrase.',
              startMs: 0,
              endMs: 2000,
              confidence: .9,
              updatedAt: DateTime(2026),
              isPrimary: true,
              isOverlap: false,
            ),
            _turn(
              id: 'existing',
              label: 'Speaker 2',
              text: 'Synthetic conversation phrase.',
              updatedAt: DateTime(2026),
            ),
          ],
          mossConversationMode: true,
          analysisEnabled: true,
          needsEnrollment: false,
          analysisState: 'paused',
          knownSpeakerCount: 2,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey<String>('transcription-progress')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();
    expect(find.text('You'), findsOneWidget);
    expect(find.text('Speaker 2'), findsOneWidget);
    expect(find.text('Synthetic MOSS phrase.'), findsOneWidget);
    expect(find.text('Synthetic conversation phrase.'), findsOneWidget);
    expect(find.textContaining('MOSS · '), findsWidgets);
    expect(find.textContaining('Conversation · '), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  for (final hasTurns in [false, true]) {
    testWidgets(
      'MOSS conversation history hasTurns=$hasTurns bypasses legacy enrollment',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          _app(
            HomeHistoryPanel(
              events: const [],
              conversations: [
                if (hasTurns)
                  SharedConversationTurn(
                    id: 'moss-clip-turn-1',
                    conversationId: 'moss-clip',
                    speakerId: 'moss:clip:S01',
                    speakerLabel: 'Speaker 1 (clip)',
                    text: 'Synthetic overlapping phrase.',
                    startMs: 100,
                    endMs: 1200,
                    confidence: 0,
                    updatedAt: DateTime(2026),
                    isPrimary: false,
                    isOverlap: true,
                  ),
              ],
              mossConversationMode: true,
              analysisEnabled: false,
              needsEnrollment: true,
              enrollmentPending: true,
              analysisState: 'paused',
              knownSpeakerCount: 0,
              pendingConversationCount: 0,
              isLoadingConversations: false,
              isStorageBusy: false,
            ),
          ),
        );
        await tester.tap(find.text('Conversation'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Voice sample'), findsNothing);
        expect(
          find.textContaining('Enable Conversation analysis'),
          findsNothing,
        );
        if (hasTurns) {
          expect(find.text('Speaker 1 (clip) · overlap'), findsOneWidget);
          expect(find.text('Synthetic overlapping phrase.'), findsOneWidget);
          expect(
            find.textContaining('MOSS · voice profile matching'),
            findsOneWidget,
          );
        } else {
          expect(
            find.textContaining(
              'MOSS speaker turns appear here after transcription.',
            ),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
  for (final folderUnavailable in [false, true]) {
    testWidgets(
      'shows local messages when shared folder unavailable=$folderUnavailable',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          _app(
            HomeHistoryPanel(
              events: const [],
              conversations: const [],
              analysisEnabled: false,
              needsEnrollment: false,
              analysisState: 'disabled',
              knownSpeakerCount: 0,
              pendingConversationCount: 0,
              isLoadingConversations: false,
              isStorageBusy: false,
              sharedFolderName: folderUnavailable ? 'Synthetic folder' : null,
              messageError: folderUnavailable
                  ? 'Could not read the selected folder.'
                  : null,
              messages: [
                SharedWebSocketMessage(
                  id: 'local.sent.message.txt',
                  direction: SharedWebSocketMessageDirection.sent,
                  text: 'Agent One: Saved local request.',
                  updatedAt: DateTime(2026),
                ),
              ],
            ),
          ),
        );
        await tester.tap(find.text('Messages'));
        await tester.pumpAndSettle();
        expect(find.text('Agent One: Saved local request.'), findsOneWidget);
        expect(find.text('Sent'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('messages-list')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('switches between events and aligned speaker turns', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var clearCount = 0;
    var refreshCount = 0;
    final selectedTabs = <HomeHistoryTab>[];
    final now = DateTime(2026, 1, 2, 3, 4);

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: <PooledLog>[
            PooledLog(timestamp: now, source: 'BLE', message: 'Adapter ready'),
            PooledLog(
              timestamp: now.add(const Duration(minutes: 1)),
              source: 'Protocol RX',
              message: 'Raw event retained',
            ),
          ],
          conversations: <SharedConversationTurn>[
            _turn(
              id: 'turn-1',
              label: 'You',
              text: 'Start the safety check.',
              updatedAt: now,
              primary: true,
            ),
            _turn(
              id: 'turn-2',
              label: 'Speaker 2',
              text: 'The safety check is complete.',
              updatedAt: now.add(const Duration(seconds: 1)),
            ),
          ],
          analysisEnabled: true,
          needsEnrollment: false,
          analysisState: 'ready',
          knownSpeakerCount: 2,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          onClearEvents: () => clearCount++,
          onRefreshConversations: () => refreshCount++,
          onTabChanged: selectedTabs.add,
        ),
      ),
    );

    expect(find.textContaining('Adapter ready'), findsOneWidget);
    expect(find.textContaining('Raw event retained'), findsOneWidget);
    expect(find.byType(TabBar), findsOneWidget);
    expect(find.byType(SegmentedButton), findsNothing);
    expect(find.text('Messages'), findsOneWidget);
    expect(find.text('Conversation'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear events'));
    expect(clearCount, 1);

    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();

    expect(selectedTabs, <HomeHistoryTab>[HomeHistoryTab.conversations]);
    expect(find.text('You'), findsOneWidget);
    expect(find.text('Start the safety check.'), findsOneWidget);
    expect(find.text('Speaker 2'), findsOneWidget);
    expect(find.text('The safety check is complete.'), findsOneWidget);
    expect(find.textContaining('2 saved speakers'), findsOneWidget);
    final youMarkerFinder = find.byKey(
      const ValueKey<String>('conversation-speaker-color-turn-1'),
    );
    expect(tester.getSize(youMarkerFinder), const Size.square(12));
    final youMarker = tester.widget<Container>(youMarkerFinder);
    final youDecoration = youMarker.decoration as BoxDecoration;
    expect(youDecoration.color, conversationUserMarkerColor);
    expect(youDecoration.shape, BoxShape.circle);
    expect(
      conversationUserMarkerColor.computeLuminance(),
      greaterThan(
        Theme.of(
          tester.element(find.byType(HomeHistoryPanel)),
        ).colorScheme.surfaceContainerHighest.computeLuminance(),
      ),
    );
    expect(
      tester.widget<Text>(find.text('You')).style?.color,
      Theme.of(
        tester.element(find.byType(HomeHistoryPanel)),
      ).colorScheme.onSurface,
    );
    final youTurn = find.byKey(const ValueKey<String>('conversation-turn-1'));
    expect(
      find.descendant(
        of: youTurn,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is DecoratedBox &&
              widget.decoration is BoxDecoration &&
              (widget.decoration as BoxDecoration).borderRadius != null,
        ),
      ),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('reset-primary-speaker')),
      findsNothing,
    );
    final refresh = find.byTooltip('Refresh conversations');
    expect(tester.getSize(refresh).height, greaterThanOrEqualTo(48));
    await tester.tap(refresh);
    expect(refreshCount, 1);
    await tester.tap(find.text('Events'));
    await tester.pumpAndSettle();
    expect(selectedTabs, <HomeHistoryTab>[
      HomeHistoryTab.conversations,
      HomeHistoryTab.events,
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('explains how to enable optional conversation analysis', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        const HomeHistoryPanel(
          events: <PooledLog>[],
          conversations: <SharedConversationTurn>[],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );

    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Enable Conversation analysis in Tools'),
      findsOneWidget,
    );
  });

  testWidgets('keeps saved agent messages and transcripts in Messages only', (
    tester,
  ) async {
    SharedTranscript? played;
    final transcript = SharedTranscript(
      id: 'legacy',
      originalText: 'Original synthetic transcript.',
      correctedText: 'Corrected synthetic transcript.',
      audioFileName: 'legacy.wav',
      updatedAt: DateTime(2026, 1, 1),
    );
    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          messages: <SharedWebSocketMessage>[
            SharedWebSocketMessage(
              id: 'received',
              direction: SharedWebSocketMessageDirection.received,
              text: 'Synthetic agent response.',
              updatedAt: DateTime(2026, 1, 1, 0, 0, 1),
            ),
          ],
          transcriptions: <SharedTranscript>[transcript],
          supportsSharedFolder: true,
          sharedFolderName: 'Work Bench Audio',
          isLoadingMessages: false,
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          isPlayingTranscript: (_) => false,
          onToggleTranscriptAudio: (value) => played = value,
        ),
      ),
    );

    await tester.tap(find.text('Messages'));
    await tester.pumpAndSettle();

    expect(find.text('Received'), findsOneWidget);
    expect(find.text('Synthetic agent response.'), findsOneWidget);
    expect(find.text('Original synthetic transcript.'), findsOneWidget);
    expect(find.text('Corrected synthetic transcript.'), findsOneWidget);
    await tester.tap(find.byTooltip('Play audio'));
    expect(played, same(transcript));

    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();
    expect(find.text('Synthetic agent response.'), findsNothing);
    expect(find.text('Original synthetic transcript.'), findsNothing);
    expect(find.textContaining('separate Messages tab'), findsOneWidget);
  });

  for (final multipleAgents in [false, true]) {
    testWidgets(
      'the right-side send icon handles multipleAgents=$multipleAgents',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        var transcript = SharedTranscript(
          id: 'saved-speech',
          originalText: 'Please check the bild.',
          updatedAt: DateTime(2026, 1, 1),
          audioFileName: 'saved-speech.wav',
        );
        const primary = VoiceWebSocketAgentTarget(
          agentName: 'Agent One',
          endpointId: 'endpoint-one',
        );
        const secondary = VoiceWebSocketAgentTarget(
          agentName: 'Agent Two',
          endpointId: 'endpoint-two',
        );
        final correction = Completer<void>();
        final acknowledgement = Completer<void>();
        var delivery = SavedTranscriptDeliveryState.unsent;
        VoiceWebSocketAgentTarget? sentTo;

        await tester.pumpWidget(
          _app(
            StatefulBuilder(
              builder: (context, update) => HomeHistoryPanel(
                events: const [],
                conversations: const [],
                transcriptions: [transcript],
                agentTargets: [primary, if (multipleAgents) secondary],
                analysisEnabled: false,
                needsEnrollment: false,
                analysisState: 'disabled',
                knownSpeakerCount: 0,
                pendingConversationCount: 0,
                isLoadingConversations: false,
                isStorageBusy: false,
                savedTranscriptDeliveryState: (_) => delivery,
                onSendSavedTranscript: (source, agent) async {
                  expect(source.originalText, 'Please check the bild.');
                  sentTo = agent;
                  update(
                    () => delivery = SavedTranscriptDeliveryState.correcting,
                  );
                  await correction.future;
                  update(() {
                    transcript = source.withCorrection(
                      'Please check the build.',
                    );
                    delivery = SavedTranscriptDeliveryState.sending;
                  });
                  await acknowledgement.future;
                  update(() => delivery = SavedTranscriptDeliveryState.sent);
                  return null;
                },
              ),
            ),
          ),
        );
        await tester.tap(find.text('Messages'));
        await tester.pumpAndSettle();
        final send = find.byIcon(Icons.chat_bubble_outline);
        expect(send, findsOneWidget);
        expect(find.byIcon(Icons.arrow_forward), findsOneWidget);
        expect(find.byIcon(Icons.play_arrow), findsNothing);
        expect(find.text('Review for agent'), findsNothing);
        final button = find.byType(SavedTranscriptSendButton);
        expect(tester.getSize(button), const Size(48, 48));
        await tester.tap(button);
        await tester.pumpAndSettle();
        if (multipleAgents) {
          expect(sentTo, isNull);
          final choice = find.widgetWithText(
            PopupMenuItem<VoiceWebSocketAgentTarget>,
            secondary.agentName,
          );
          await tester.tap(choice);
          await tester.pumpAndSettle();
        }

        expect(sentTo, multipleAgents ? secondary : primary);
        expect(find.textContaining('Running correction…'), findsOneWidget);
        correction.complete();
        await tester.pumpAndSettle();
        expect(find.text('Please check the bild.'), findsOneWidget);
        expect(find.text('Please check the build.'), findsOneWidget);
        expect(
          find.textContaining('Awaiting agent acknowledgement'),
          findsOneWidget,
        );
        expect(find.textContaining('Sent to agent'), findsNothing);

        acknowledgement.complete();
        await tester.pumpAndSettle();
        expect(find.textContaining('Sent to agent'), findsOneWidget);
        expect(send, findsNothing);
        expect(find.byIcon(Icons.play_arrow), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final multipleAgents in [false, true]) {
    testWidgets(
      'conversation turn manual reprocess button handles multipleAgents=$multipleAgents',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final turn = _turn(
          id: 'offline-turn',
          label: 'You',
          text: 'Hey flex, run the synthetic bild check when connected.',
          updatedAt: DateTime(2026, 1, 1, 9, 30),
          primary: true,
        );
        const primary = VoiceWebSocketAgentTarget(
          agentName: 'Agent One',
          endpointId: 'endpoint-one',
        );
        const secondary = VoiceWebSocketAgentTarget(
          agentName: 'Agent Two',
          endpointId: 'endpoint-two',
        );
        final correction = Completer<void>();
        final acknowledgement = Completer<void>();
        var delivery = SavedTranscriptDeliveryState.unsent;
        String? correctedText;
        VoiceWebSocketAgentTarget? sentTo;

        await tester.pumpWidget(
          _app(
            StatefulBuilder(
              builder: (context, update) => HomeHistoryPanel(
                events: const [],
                conversations: [turn],
                agentTargets: [primary, if (multipleAgents) secondary],
                analysisEnabled: true,
                needsEnrollment: false,
                analysisState: 'ready',
                knownSpeakerCount: 1,
                pendingConversationCount: 0,
                isLoadingConversations: false,
                isStorageBusy: false,
                conversationTurnDeliveryState: (_) => delivery,
                conversationTurnCorrectedText: (_) => correctedText,
                onSendConversationTurn: (source, agent) async {
                  expect(source.id, turn.id);
                  sentTo = agent;
                  update(
                    () => delivery = SavedTranscriptDeliveryState.correcting,
                  );
                  await correction.future;
                  update(() {
                    correctedText =
                        'Flux, run the synthetic build check when connected.';
                    delivery = SavedTranscriptDeliveryState.sending;
                  });
                  await acknowledgement.future;
                  update(() => delivery = SavedTranscriptDeliveryState.sent);
                  return null;
                },
              ),
            ),
          ),
        );

        await tester.tap(find.text('Conversation'));
        await tester.pumpAndSettle();

        final button = find.byKey(
          const ValueKey<String>('conversation-send-offline-turn'),
        );
        expect(button, findsOneWidget);
        expect(tester.getSize(button), const Size(48, 48));
        await tester.tap(button);
        await tester.pumpAndSettle();
        if (multipleAgents) {
          expect(sentTo, isNull);
          await tester.tap(
            find.widgetWithText(
              PopupMenuItem<VoiceWebSocketAgentTarget>,
              secondary.agentName,
            ),
          );
          await tester.pumpAndSettle();
        }

        expect(sentTo, multipleAgents ? secondary : primary);
        expect(find.textContaining('Running correction…'), findsOneWidget);

        correction.complete();
        await tester.pumpAndSettle();
        expect(find.text('Corrected'), findsOneWidget);
        expect(
          find.text('Flux, run the synthetic build check when connected.'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Awaiting agent acknowledgement'),
          findsOneWidget,
        );

        acknowledgement.complete();
        await tester.pumpAndSettle();
        expect(find.textContaining('Sent to agent'), findsOneWidget);
        expect(button, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('conversation turn manual send shows error when disconnected', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final turn = _turn(
      id: 'disconnected-turn',
      label: 'You',
      text: 'Hey Flux, check status.',
      updatedAt: DateTime(2026, 1, 1, 9, 30),
      primary: true,
    );
    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const [],
          conversations: [turn],
          agentTargets: const [
            VoiceWebSocketAgentTarget(
              endpointId: 'endpoint-one',
              agentName: 'Flux',
            ),
          ],
          analysisEnabled: true,
          needsEnrollment: false,
          analysisState: 'ready',
          knownSpeakerCount: 1,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          conversationTurnDeliveryState: (_) =>
              SavedTranscriptDeliveryState.unsent,
          onSendConversationTurn: (_, target) async =>
              'Connect to ${target.agentName} before sending.',
        ),
      ),
    );

    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('conversation-send-disconnected-turn')),
    );
    await tester.pumpAndSettle();

    expect(find.text('Connect to Flux before sending.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('retains the original Messages folder picker', (tester) async {
    var chooseCount = 0;
    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          supportsSharedFolder: true,
          isLoadingMessages: false,
          onChooseFolder: () => chooseCount++,
        ),
      ),
    );

    await tester.tap(find.text('Messages'));
    await tester.pumpAndSettle();

    expect(find.textContaining('No saved messages yet'), findsOneWidget);
    final chooseButton = find.widgetWithText(FilledButton, 'Choose folder');
    expect(chooseButton, findsOneWidget);
    await tester.tap(chooseButton);
    expect(chooseCount, 1);
  });

  testWidgets('filters agent messages and sends directly from its chip', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    String? sentAgent;
    String? sentMessage;
    final now = DateTime(2026, 1, 2, 3, 4);

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          agentNames: const <String>['Flux', 'Pike'],
          agentMessages: <AgentMessageView>[
            AgentMessageView(
              id: 'flux-sent',
              agent: 'Flux',
              direction: AgentMessageDirection.sent,
              message: 'Inspect the synthetic build.',
              updatedAt: now,
            ),
            AgentMessageView(
              id: 'flux-received',
              agent: 'Flux',
              direction: AgentMessageDirection.received,
              message: 'Flux: Synthetic build is ready.',
              updatedAt: now.add(const Duration(minutes: 1)),
            ),
            AgentMessageView(
              id: 'pike-received',
              agent: 'Pike',
              direction: AgentMessageDirection.received,
              message: 'Pike: Unrelated synthetic update.',
              updatedAt: now.add(const Duration(minutes: 2)),
            ),
          ],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          onSendAgentMessage:
              ({
                required String endpointId,
                required String agent,
                required String message,
              }) async {
                sentAgent = agent;
                sentMessage = message;
                return true;
              },
        ),
      ),
    );

    await tester.tap(find.text('Messages'));
    await tester.pumpAndSettle();

    expect(find.byType(ChoiceChip), findsNWidgets(3));
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(const ValueKey<String>('message-agent-all')),
          )
          .selected,
      isTrue,
    );
    expect(
      find.byKey(const ValueKey<String>('direct-agent-message-field')),
      findsNothing,
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey<String>('message-agent-Flux')))
          .height,
      greaterThanOrEqualTo(48),
    );
    await tester.tap(find.byKey(const ValueKey<String>('message-agent-Flux')));
    await tester.pumpAndSettle();

    final selectedAgentField = tester.widget<TextField>(
      find.byKey(const ValueKey<String>('direct-agent-message-field')),
    );
    expect(selectedAgentField.focusNode?.hasFocus, isTrue);
    expect(find.text('2 saved messages with Flux'), findsOneWidget);
    expect(find.text('Inspect the synthetic build.'), findsOneWidget);
    expect(find.text('Synthetic build is ready.'), findsOneWidget);
    expect(find.textContaining('Unrelated synthetic update'), findsNothing);
    expect(find.text('Sent'), findsOneWidget);
    expect(find.text('Received'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('direct-agent-message-field')),
      findsOneWidget,
    );
    expect(
      tester
          .getSize(
            find.byKey(const ValueKey<String>('direct-agent-message-field')),
          )
          .width,
      greaterThan(300),
    );
    expect(find.byIcon(Icons.send), findsNothing);

    await tester.enterText(
      find.byKey(const ValueKey<String>('direct-agent-message-field')),
      'Run the next synthetic check.',
    );
    await tester.pump();
    final dismissKeyboard = find.byKey(
      const ValueKey<String>('dismiss-agent-message-keyboard'),
    );
    expect(dismissKeyboard, findsOneWidget);
    expect(tester.getSize(dismissKeyboard).height, greaterThanOrEqualTo(48));
    await tester.tap(dismissKeyboard);
    await tester.pumpAndSettle();
    expect(selectedAgentField.focusNode?.hasFocus, isFalse);
    expect(find.text('Run the next synthetic check.'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('direct-agent-message-field')),
    );
    await tester.pumpAndSettle();
    expect(selectedAgentField.focusNode?.hasFocus, isTrue);

    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();

    expect(sentAgent, 'Flux');
    expect(sentMessage, 'Run the next synthetic check.');
    expect(find.text('Sent to Flux.'), findsNothing);
    expect(
      tester
          .widget<TextField>(
            find.byKey(const ValueKey<String>('direct-agent-message-field')),
          )
          .controller
          ?.text,
      isEmpty,
    );

    await tester.tap(find.byKey(const ValueKey<String>('message-agent-Pike')));
    await tester.pumpAndSettle();
    expect(selectedAgentField.focusNode?.hasFocus, isTrue);

    await tester.tap(find.byKey(const ValueKey<String>('message-agent-all')));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(const ValueKey<String>('message-agent-all')),
          )
          .selected,
      isTrue,
    );
    expect(
      find.byKey(const ValueKey<String>('direct-agent-message-field')),
      findsNothing,
    );
    expect(selectedAgentField.focusNode?.hasFocus, isFalse);
    expect(find.textContaining('No saved messages yet'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('retains a direct message draft when sending fails', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          agentNames: const <String>['Flux'],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          onSendAgentMessage:
              ({
                required String endpointId,
                required String agent,
                required String message,
              }) async => false,
        ),
      ),
    );

    await tester.tap(find.text('Messages'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flux'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('direct-agent-message-field')),
      'Keep this synthetic draft.',
    );
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();

    expect(
      find.text('Could not send to Flux. Check the connection.'),
      findsOneWidget,
    );
    expect(find.text('Keep this synthetic draft.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'shows and deletes an offline queued message on a phone viewport',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      String? deletedEndpoint;
      String? deletedQueue;

      await tester.pumpWidget(
        _app(
          HomeHistoryPanel(
            events: const <PooledLog>[],
            conversations: const <SharedConversationTurn>[],
            agentTargets: const <VoiceWebSocketAgentTarget>[
              VoiceWebSocketAgentTarget(
                endpointId: 'offline-endpoint',
                agentName: 'Flux',
              ),
            ],
            queuedAgentMessages: <VoiceWebSocketQueuedMessage>[
              VoiceWebSocketQueuedMessage(
                id: 'synthetic-queue-id',
                endpointId: 'offline-endpoint',
                agent: 'Flux',
                message: 'Run the queued synthetic check.',
                enqueuedAt: DateTime(2026, 1, 2, 3, 4),
                state: VoiceWebSocketQueuedMessageState.waitingForConnection,
              ),
            ],
            analysisEnabled: false,
            needsEnrollment: false,
            analysisState: 'disabled',
            knownSpeakerCount: 0,
            pendingConversationCount: 0,
            isLoadingConversations: false,
            isStorageBusy: false,
            onDeleteQueuedAgentMessage:
                ({required String endpointId, required String queueId}) {
                  deletedEndpoint = endpointId;
                  deletedQueue = queueId;
                },
          ),
        ),
      );

      await tester.tap(find.text('Messages'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Flux'));
      await tester.pumpAndSettle();

      expect(find.text('Queued'), findsOneWidget);
      expect(find.text('Run the queued synthetic check.'), findsOneWidget);
      expect(
        find.text(
          'Unable to send. Queued and will retry when the connection returns.',
        ),
        findsOneWidget,
      );
      final delete = find.byKey(
        const ValueKey<String>(
          'delete-queued-agent-message-synthetic-queue-id',
        ),
      );
      expect(tester.getSize(delete), const Size(48, 48));

      await tester.tap(delete);
      await tester.pump();

      expect(deletedEndpoint, 'offline-endpoint');
      expect(deletedQueue, 'synthetic-queue-id');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('loads more All and selected-agent messages while scrolling', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime(2026, 1, 2);

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          messages: List<SharedWebSocketMessage>.generate(
            30,
            (index) => SharedWebSocketMessage(
              id: 'shared-$index',
              direction: SharedWebSocketMessageDirection.received,
              text: 'Shared synthetic message $index',
              updatedAt: now.add(Duration(minutes: index)),
            ),
          ),
          agentNames: const <String>['Flux'],
          agentMessages: List<AgentMessageView>.generate(
            30,
            (index) => AgentMessageView(
              id: 'agent-$index',
              agent: 'Flux',
              direction: AgentMessageDirection.received,
              message: 'Flux: Agent synthetic message $index',
              updatedAt: now.add(Duration(minutes: index)),
            ),
          ),
          sharedFolderName: 'Synthetic history',
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );

    await tester.tap(find.text('Messages'));
    await tester.pumpAndSettle();

    int visibleItems(String key) {
      final list = tester.widget<ListView>(find.byKey(ValueKey<String>(key)));
      final separatedChildCount = list.childrenDelegate.estimatedChildCount!;
      return (separatedChildCount + 1) ~/ 2;
    }

    expect(visibleItems('messages-list'), 20);
    await tester.fling(
      find.byKey(const ValueKey<String>('messages-list')),
      const Offset(0, -5000),
      2500,
    );
    await tester.pumpAndSettle();
    expect(visibleItems('messages-list'), 30);

    await tester.tap(find.byKey(const ValueKey<String>('message-agent-Flux')));
    await tester.pumpAndSettle();

    expect(visibleItems('agent-messages-list'), 20);
    await tester.fling(
      find.byKey(const ValueKey<String>('agent-messages-list')),
      const Offset(0, -5000),
      2500,
    );
    await tester.pumpAndSettle();
    expect(visibleItems('agent-messages-list'), 30);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows first-load indicators for Messages and Conversation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final messagesLoaded = Completer<void>();
    final conversationsLoaded = Completer<void>();
    var messageLoads = 0;
    var conversationLoads = 0;

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          messages: const <SharedWebSocketMessage>[],
          transcriptions: const <SharedTranscript>[],
          supportsSharedFolder: true,
          sharedFolderName: 'Work Bench Audio',
          isLoadingMessages: false,
          analysisEnabled: true,
          needsEnrollment: false,
          analysisState: 'ready',
          knownSpeakerCount: 1,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          onLoadMessages: () {
            messageLoads++;
            return messagesLoaded.future;
          },
          onLoadConversations: () {
            conversationLoads++;
            return conversationsLoaded.future;
          },
        ),
      ),
    );

    tester.widget<TabBar>(find.byType(TabBar)).controller!.index =
        HomeHistoryTab.messages.index;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(messageLoads, 1);
    expect(
      find.byKey(const ValueKey<String>('messages-loading')),
      findsOneWidget,
    );
    expect(find.text('Loading messages…'), findsOneWidget);
    expect(find.textContaining('No saved messages'), findsNothing);

    messagesLoaded.complete();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('messages-loading')),
      findsNothing,
    );
    expect(find.textContaining('No saved messages'), findsOneWidget);

    tester.widget<TabBar>(find.byType(TabBar)).controller!.index =
        HomeHistoryTab.conversations.index;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(conversationLoads, 1);
    expect(
      find.byKey(const ValueKey<String>('conversations-loading')),
      findsOneWidget,
    );
    expect(find.text('Loading conversations…'), findsOneWidget);
    expect(
      find.textContaining('No conversations or voice memos'),
      findsNothing,
    );

    conversationsLoaded.complete();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('conversations-loading')),
      findsNothing,
    );
    expect(
      find.textContaining('No conversations or voice memos'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps a fast first-load indicator visible through tab entry', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          messages: const <SharedWebSocketMessage>[],
          transcriptions: const <SharedTranscript>[],
          supportsSharedFolder: true,
          sharedFolderName: 'Work Bench Audio',
          isLoadingMessages: false,
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          onLoadMessages: () async {},
        ),
      ),
    );

    tester.widget<TabBar>(find.byType(TabBar)).controller!.index =
        HomeHistoryTab.messages.index;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Loading messages…'), findsOneWidget);
    expect(find.textContaining('No saved messages'), findsNothing);

    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    expect(find.text('Loading messages…'), findsNothing);
    expect(find.textContaining('No saved messages'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows progress through three enrollment samples', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        const HomeHistoryPanel(
          events: <PooledLog>[],
          conversations: <SharedConversationTurn>[],
          analysisEnabled: true,
          needsEnrollment: true,
          enrollmentPending: true,
          acceptedEnrollmentSamples: 1,
          requiredEnrollmentSamples: 3,
          analysisState: 'waiting_for_enrollment_speech',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );

    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Voice sample 2 of 3'), findsOneWidget);
    expect(find.textContaining('pause while it is checked'), findsOneWidget);
  });

  testWidgets('shows live and saved voice memos in Conversation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime(2026, 1, 2, 3, 4);
    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          voiceMemos: <VoiceMemoRecord>[
            VoiceMemoRecord(
              id: 'memo-live',
              status: VoiceMemoStatus.revising,
              note: 'Project idea\n- Preserve the important details.',
              sources: const <VoiceMemoSource>[
                VoiceMemoSource(
                  segmentId: 'segment-synthetic',
                  rawTranscript: 'Synthetic source',
                  memoText: 'Preserve the important details.',
                ),
              ],
              revision: 1,
              createdAt: now,
              updatedAt: now,
            ),
          ],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );

    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();

    expect(find.text('Voice memo'), findsOneWidget);
    expect(
      find.text('Project idea\n- Preserve the important details.'),
      findsOneWidget,
    );
    expect(find.textContaining('Updating · 1 utterance'), findsOneWidget);
    expect(find.textContaining('1 voice memo'), findsOneWidget);
    final memo = find.byKey(const ValueKey<String>('voice-memo-memo-live'));
    expect(memo, findsOneWidget);
    final memoBounds = tester.widget<ConstrainedBox>(
      find.descendant(of: memo, matching: find.byType(ConstrainedBox)).first,
    );
    expect(memoBounds.constraints.maxWidth, 360);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows continuous Hey Memo guidance and empty-note states on phone viewport', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _app(
        const HomeHistoryPanel(
          events: <PooledLog>[],
          conversations: <SharedConversationTurn>[],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );
    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Hey Memo, take a note'), findsOneWidget);
    expect(find.textContaining('Hey Memo, stop'), findsOneWidget);

    final now = DateTime(2026, 1, 2, 3, 4);
    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          sharedFolderName: 'Notes',
          voiceMemos: <VoiceMemoRecord>[
            VoiceMemoRecord(
              id: 'memo-listening',
              status: VoiceMemoStatus.listening,
              note: '',
              sources: const <VoiceMemoSource>[],
              revision: 0,
              createdAt: now,
              updatedAt: now,
            ),
            VoiceMemoRecord(
              id: 'memo-exported',
              status: VoiceMemoStatus.finalized,
              note: 'Meeting summary\n- Ship on Friday',
              sources: const <VoiceMemoSource>[
                VoiceMemoSource(
                  segmentId: 'seg-1',
                  rawTranscript: 'Ship on Friday',
                  memoText: 'Ship on Friday',
                ),
              ],
              revision: 1,
              createdAt: now.subtract(const Duration(seconds: 30)),
              updatedAt: now.subtract(const Duration(seconds: 30)),
              finalizedAt: now.subtract(const Duration(seconds: 30)),
            ),
            VoiceMemoRecord(
              id: 'memo-empty-saved',
              status: VoiceMemoStatus.finalized,
              note: '',
              sources: const <VoiceMemoSource>[],
              revision: 0,
              createdAt: now.subtract(const Duration(minutes: 1)),
              updatedAt: now.subtract(const Duration(minutes: 1)),
              finalizedAt: now.subtract(const Duration(minutes: 1)),
            ),
          ],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Listening for notes…'), findsOneWidget);
    expect(find.text('No dictated content.'), findsOneWidget);
    final expectedExportedName = VoiceMemoStore.markdownFileName(
      VoiceMemoRecord(
        id: 'memo-exported',
        status: VoiceMemoStatus.finalized,
        note: 'Meeting summary\n- Ship on Friday',
        sources: const <VoiceMemoSource>[],
        revision: 1,
        createdAt: now.subtract(const Duration(seconds: 30)),
        updatedAt: now.subtract(const Duration(seconds: 30)),
      ),
    );
    expect(
      find.textContaining('$expectedExportedName in Notes/_Memo'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows only the thirty most recent supplied events', (
    tester,
  ) async {
    final events = List<PooledLog>.generate(
      35,
      (index) => PooledLog(
        timestamp: DateTime(2026, 1, 1).add(Duration(minutes: index)),
        source: 'Test',
        message: 'Event $index',
      ),
    ).reversed.toList();

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: events,
          conversations: const <SharedConversationTurn>[],
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );

    final list = tester.widget<ListView>(
      find.byKey(const ValueKey<String>('events-list')),
    );
    final delegate = list.childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.estimatedChildCount, 30);
  });

  testWidgets('loads retained Messages items in twenty-row pages', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final transcriptions = List<SharedTranscript>.generate(
      45,
      (index) => SharedTranscript(
        id: 'sample-$index',
        originalText: 'Transcript $index',
        correctedText: 'Corrected transcript $index',
        audioFileName: 'sample-$index.wav',
        updatedAt: DateTime(2026, 1, 1).subtract(Duration(minutes: index)),
      ),
    );

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: const <SharedConversationTurn>[],
          messages: const <SharedWebSocketMessage>[],
          transcriptions: transcriptions,
          supportsSharedFolder: true,
          sharedFolderName: 'Work Bench Audio',
          isLoadingMessages: false,
          analysisEnabled: false,
          needsEnrollment: false,
          analysisState: 'disabled',
          knownSpeakerCount: 0,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
          isPlayingTranscript: (_) => false,
        ),
      ),
    );
    await tester.tap(find.text('Messages'));
    await tester.pumpAndSettle();

    expect(_visibleMessageItems(tester), 20);
    await _jumpListToEnd(tester, 'messages-list');
    expect(_visibleMessageItems(tester), 40);
    await _jumpListToEnd(tester, 'messages-list');
    expect(_visibleMessageItems(tester), 45);
    expect(tester.takeException(), isNull);
  });

  testWidgets('retains only the hundred most recent conversation turns', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final turns = List<SharedConversationTurn>.generate(
      225,
      (index) => _turn(
        id: 'turn-$index',
        label: index.isEven ? 'You' : 'Speaker 2',
        text: 'Conversation turn $index',
        updatedAt: DateTime(2026, 1, 1).add(Duration(seconds: index)),
        primary: index.isEven,
      ),
    );

    await tester.pumpWidget(
      _app(
        HomeHistoryPanel(
          events: const <PooledLog>[],
          conversations: turns,
          analysisEnabled: true,
          needsEnrollment: false,
          analysisState: 'ready',
          knownSpeakerCount: 2,
          pendingConversationCount: 0,
          isLoadingConversations: false,
          isStorageBusy: false,
        ),
      ),
    );
    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();

    expect(_visibleConversationItems(tester), 100);
    expect(find.text('Conversation turn 224'), findsWidgets);
    await _jumpListToEnd(tester, 'conversation-list');
    expect(_visibleConversationItems(tester), 100);
    expect(find.text('Conversation turn 0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'shows all endpoint agents and does not block a second endpoint send',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final slowSend = Completer<bool>();
      final sent = <String>[];
      final targets = <VoiceWebSocketAgentTarget>[
        for (final agent in const <String>['A1', 'A2', 'A3', 'A4'])
          VoiceWebSocketAgentTarget(endpointId: 'endpoint-a', agentName: agent),
        for (final agent in const <String>['B1', 'B2', 'B3', 'B4'])
          VoiceWebSocketAgentTarget(endpointId: 'endpoint-b', agentName: agent),
      ];

      await tester.pumpWidget(
        _app(
          HomeHistoryPanel(
            events: const <PooledLog>[],
            conversations: const <SharedConversationTurn>[],
            agentTargets: targets,
            analysisEnabled: false,
            needsEnrollment: false,
            analysisState: 'disabled',
            knownSpeakerCount: 0,
            pendingConversationCount: 0,
            isLoadingConversations: false,
            isStorageBusy: false,
            onSendAgentMessage:
                ({
                  required String endpointId,
                  required String agent,
                  required String message,
                }) {
                  sent.add('$endpointId:$agent:$message');
                  return endpointId == 'endpoint-a'
                      ? slowSend.future
                      : Future<bool>.value(true);
                },
          ),
        ),
      );

      await tester.tap(find.text('Messages'));
      await tester.pumpAndSettle();
      final chips = tester.widget<ListView>(
        find.byKey(const ValueKey<String>('message-agent-chips')),
      );
      final chipDelegate = chips.childrenDelegate as SliverChildBuilderDelegate;
      expect((chipDelegate.estimatedChildCount! + 1) ~/ 2, 9);

      await tester.tap(find.byKey(const ValueKey<String>('message-agent-A1')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey<String>('direct-agent-message-field')),
        'slow',
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();

      await tester.drag(
        find.byKey(const ValueKey<String>('message-agent-chips')),
        const Offset(-600, 0),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('message-agent-B1')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey<String>('direct-agent-message-field')),
        'fast',
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pumpAndSettle();

      expect(sent, contains('endpoint-a:A1:slow'));
      expect(sent, contains('endpoint-b:B1:fast'));
      expect(find.text('Sent to B1.'), findsNothing);
      expect(slowSend.isCompleted, isFalse);

      slowSend.complete(true);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}

SharedConversationTurn _turn({
  required String id,
  required String label,
  required String text,
  required DateTime updatedAt,
  bool primary = false,
}) => SharedConversationTurn(
  id: id,
  conversationId: 'conversation',
  speakerId: primary ? 'primary-user' : 'speaker-2',
  speakerLabel: label,
  text: text,
  startMs: 0,
  endMs: 1000,
  confidence: 0.9,
  updatedAt: updatedAt,
  isPrimary: primary,
  isOverlap: false,
);

void _eventRowTests() {
  testWidgets('an uncorrected route warning row is visually distinct', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _app(
        const Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            WorkBenchEventRow(
              time: '09:41',
              source: 'Pipeline',
              message: '[WorkBench][Correction] state=completed',
            ),
            WorkBenchEventRow(
              time: '09:41',
              source: 'WebSocket',
              message:
                  '[WorkBench][VoiceRoute] state=uncorrected_route '
                  'reason=retry_exhausted transcript=raw',
              severity: PooledLogSeverity.warning,
            ),
          ],
        ),
      ),
    );

    // The tint alone is never the only signal.
    expect(find.textContaining('WARN'), findsOneWidget);
    final container = tester.widget<Container>(
      find.ancestor(
        of: find.textContaining('uncorrected_route'),
        matching: find.byType(Container),
      ),
    );
    expect(container.color, workBenchColorScheme.errorContainer);
    expect(
      find.ancestor(
        of: find.textContaining('state=completed'),
        matching: find.byType(Container),
      ),
      findsNothing,
    );
  });
}

Widget _app(Widget child) {
  return MaterialApp(
    theme: buildWorkBenchTheme(),
    home: Scaffold(
      body: SafeArea(
        child: Padding(padding: const EdgeInsets.all(16), child: child),
      ),
    ),
  );
}

int _visibleConversationItems(WidgetTester tester) {
  final list = tester.widget<ListView>(
    find.byKey(const ValueKey<String>('conversation-list')),
  );
  final delegate = list.childrenDelegate as SliverChildBuilderDelegate;
  final separatedChildCount = delegate.estimatedChildCount!;
  return (separatedChildCount + 1) ~/ 2;
}

int _visibleMessageItems(WidgetTester tester) {
  final list = tester.widget<ListView>(
    find.byKey(const ValueKey<String>('messages-list')),
  );
  final delegate = list.childrenDelegate as SliverChildBuilderDelegate;
  final separatedChildCount = delegate.estimatedChildCount!;
  return (separatedChildCount + 1) ~/ 2;
}

Future<void> _jumpListToEnd(WidgetTester tester, String key) async {
  final list = find.byKey(ValueKey<String>(key));
  final scrollable = find.descendant(
    of: list,
    matching: find.byType(Scrollable),
  );
  final state = tester.state<ScrollableState>(scrollable);
  state.position.jumpTo(state.position.maxScrollExtent);
  await tester.pump();
  await tester.pump();
}
