import 'dart:convert';
import 'dart:typed_data';

import 'package:even_g2_r1_poc/src/ble/g2_page_render_safety.dart';
import 'package:even_g2_r1_poc/src/protocol/g2_display_text.dart';
import 'package:even_g2_r1_poc/src/protocol/g2_protocol.dart';
import 'package:even_g2_r1_poc/src/websocket/g2_agent_history_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final protocol = G2Protocol();

  // Check both stages used on the glasses. The first filter affects duplicate
  // suppression and the second protects the outgoing Hub command.
  G2PageRenderFrame encode(G2AgentHistoryState history) {
    final surface = history.textSurface;
    final text = sanitizeG2DisplayText(history.render(), surface: surface);
    final frame = G2PageRenderFrame.validate(
      content: text,
      showPageIndicator: false,
      pageIndex: 0,
      pageCount: 1,
      borderWidth: 0,
      borderColor: 5,
      paddingLength: 4,
    );
    for (final (payload, field) in [
      (protocol.createTextPage(text, surface: surface), 3),
      (protocol.rebuildTextPage(text, surface: surface), 7),
      (protocol.updateText(text, surface: surface), 9),
    ]) {
      final commands = ProtoReader(payload).readFields();
      final page = ProtoReader(commands[field]! as Uint8List).readFields();
      final bytes = field == 9
          ? page[5]! as Uint8List
          : ProtoReader(page[3]! as Uint8List).readFields()[12]! as Uint8List;
      expect(ascii.decode(bytes), text);
      if (field == 9) expect(page[4], bytes.length);
    }
    return frame;
  }

  test('selector cursor survives create, swipe updates and page recovery', () {
    final history = G2AgentHistoryState()
      ..open(agents: const ['Agent One', 'Agent Two'], exchanges: const []);
    final initial = encode(history);
    expect(initial.content, startsWith(' >  '));
    history.selectNext();
    final moved = encode(history);
    expect(moved.content.split('\n')[1], startsWith(' >  '));
    expect('>'.allMatches(moved.content), hasLength(1));
    expect(
      G2PageRenderSafety.decide(
        current: initial,
        next: moved,
        pageCreated: true,
        allowPageReplacement: false,
      ),
      G2PageRenderAction.updateInPlace,
    );
    history.selectPrevious();
    expect(encode(history), initial);
  });

  test('detail controls retain forward and back arrows', () {
    final history = G2AgentHistoryState()
      ..open(agents: const ['Agent One'], exchanges: const [])
      ..selectNext()
      ..showSelectedDetail();
    expect(encode(history).content.split('\n')[1], startsWith(' >  '));
    history.selectDetailListenMode();
    expect(encode(history).content.split('\n')[1], startsWith(' <  '));
    history.exitDetailListenMode();
    history.focusAgentBackControl();
    expect(encode(history).content, startsWith('< '));
  });

  test('ordinary messages and detail body text cannot create cursors', () {
    const text = ' >  quoted\n <  quoted\n >  quoted\n< quoted';
    expect(sanitizeG2DisplayText(text), isNot(matches('[<>]')));
    final detail = sanitizeG2DisplayText(
      text,
      surface: G2TextSurface.agentDetail,
    );
    expect(detail.split('\n').skip(2).join(), isNot(matches('[<>]')));
    final selector = sanitizeG2DisplayText(
      '     Agent > preview\n     < other',
      surface: G2TextSurface.selector,
    );
    expect(selector, isNot(matches('[<>]')));
  });
}
