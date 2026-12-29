import 'package:even_g2_r1_poc/src/audio/speech_model.dart';
import 'package:even_g2_r1_poc/src/ble/ble_models.dart';
import 'package:even_g2_r1_poc/src/protocol/g2_firmware.dart';
import 'package:even_g2_r1_poc/src/startup/startup_state.dart';
import 'package:even_g2_r1_poc/src/ui/home_page.dart';
import 'package:even_g2_r1_poc/src/ui/workbench_theme.dart';
import 'package:even_g2_r1_poc/src/wearable_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Tools shows both firmware versions when lenses differ', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    ReactiveBlePlatform.instance = _FakeReactiveBlePlatform();
    final controller = WearableController();
    final versions = G2Firmware(
      G2FirmwareVersion.parse('2.5.0.14')!,
      G2FirmwareVersion.parse('2.5.0.15')!,
    );
    controller.g2
      ..state = LinkState.connected
      ..firmware = versions;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildWorkBenchTheme(),
        home: HomePage(controller: controller),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('Tools'));
    await tester.pump();
    final status = find.text(versions.summary);
    final scrollable = find
        .descendant(
          of: find.byWidgetPredicate(
            (w) => w is ListView && w.padding == const EdgeInsets.all(16),
          ),
          matching: find.byType(Scrollable),
        )
        .first;
    for (var step = 0; step < 24 && status.evaluate().isEmpty; step++) {
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(
        (position.pixels + 430).clamp(0, position.maxScrollExtent),
      );
      await tester.pump();
    }
    expect(find.text('Diagnostics'), findsOneWidget);
    await tester.ensureVisible(status);
    await tester.pumpAndSettle();
    expect(status, findsOneWidget);
    expect(tester.getRect(status).right, lessThanOrEqualTo(390));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('shows agent connection first in Tools', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    ReactiveBlePlatform.instance = _FakeReactiveBlePlatform();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildWorkBenchTheme(),
        home: HomePage(controller: WearableController()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('Tools'));
    await tester.pump();

    final toolsList = tester.widget<ListView>(
      find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.padding == const EdgeInsets.all(16),
      ),
    );
    final children =
        (toolsList.childrenDelegate as SliverChildListDelegate).children;

    expect(
      children.first.key,
      const ValueKey<String>('tools-agent-connection'),
    );
    expect(
      children.indexWhere(
        (child) =>
            child.key == const ValueKey<String>('tools-agent-connection'),
      ),
      lessThan(
        children.indexWhere(
          (child) => child.key == const ValueKey<String>('tools-transcription'),
        ),
      ),
    );
    expect(find.byKey(const Key('voice-websocket-ip')), findsOneWidget);
    expect(find.byKey(const Key('voice-websocket-port')), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('a failed model switch restores the current selection', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    ReactiveBlePlatform.instance = _FakeReactiveBlePlatform();
    final controller = _RejectingController();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildWorkBenchTheme(),
        home: HomePage(controller: controller),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('Tools'));
    await tester.pump();
    final picker = find.byWidgetPredicate(
      (widget) =>
          widget is DropdownButtonFormField<String> &&
          widget.initialValue == parakeet06bModel.id,
    );
    await tester.scrollUntilVisible(
      picker,
      180,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(picker);
    await tester.pumpAndSettle();
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.text(cohereTranscribe2NanoModel.displayName).last);
    await tester.pumpAndSettle();
    expect(controller.requested, cohereTranscribe2NanoModel.id);
    expect(
      tester.state<FormFieldState<String>>(picker).value,
      parakeet06bModel.id,
    );
    expect(find.textContaining('Model unavailable'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}

final class _RejectingController extends WearableController {
  String? requested;

  @override
  StartupSnapshot get startup =>
      const StartupSnapshot(phase: StartupPhase.ready, message: 'Ready');

  @override
  List<SpeechModelDefinition> get speechModels => availableSpeechModels;

  @override
  Future<void> selectSpeechModel(String modelId) async {
    requested = modelId;
    throw StateError('Model unavailable');
  }
}

final class _FakeReactiveBlePlatform extends ReactiveBlePlatform {
  @override
  Stream<BleStatus> get bleStatusStream =>
      Stream<BleStatus>.value(BleStatus.ready);

  @override
  Future<void> initialize() async {}

  @override
  Future<void> deinitialize() async {}
}
