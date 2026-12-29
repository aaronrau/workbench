/// Conservative firmware text boundary; phone records retain the original text.
const g2DisplayMaximumBytes = 2000;

/// Only the history renderer owns a cursor. An ordinary message must never
/// acquire a navigation marker, even if it starts with a quoted line.
enum G2TextSurface { plain, selector, agentDetail }

String sanitizeG2DisplayText(
  String value, {
  G2TextSurface surface = G2TextSurface.plain,
}) {
  final result = StringBuffer();
  var row = 0;
  var lineStart = 0;
  for (final rune in value.runes) {
    final String piece;
    if (rune == 10 ||
        rune == 32 ||
        (rune >= 48 && rune <= 57) ||
        (rune >= 65 && rune <= 90) ||
        (rune >= 97 && rune <= 122) ||
        _isNavigationGlyph(surface, rune, row, result.length - lineStart)) {
      piece = String.fromCharCode(rune);
    } else if (rune == 9 || rune == 13) {
      piece = ' ';
    } else if (rune < 32 ||
        rune == 127 ||
        (rune >= 0x200b && rune <= 0x200f) ||
        (rune >= 0x202a && rune <= 0x202e) ||
        (rune >= 0x2066 && rune <= 0x2069)) {
      continue;
    } else {
      // Keep word boundaries without sending punctuation or replacement glyphs.
      piece = ' ';
    }
    // Output is ASCII: byte count equals length and no UTF-8 character splits.
    if (result.length + piece.length > g2DisplayMaximumBytes) break;
    result.write(piece);
    if (rune == 10) {
      row++;
      lineStart = result.length;
    }
  }
  final safe = result.toString();
  // A zero-length update is a firmware no-op. Clear stale text when filtering
  // removes every visible character, while retaining intentional line layout.
  return safe.trim().isEmpty ? '\n' : safe;
}

// Positions are in the filtered ASCII frame. Keep both filters (before frame
// comparison and during packet encoding) idempotent so a swipe changes the
// bytes even when all labels stay in exactly the same positions.
bool _isNavigationGlyph(G2TextSurface surface, int rune, int row, int column) {
  const forward = 0x3e;
  const back = 0x3c;
  return switch (surface) {
    G2TextSurface.plain => false,
    G2TextSurface.selector => column == 1 && rune == forward,
    G2TextSurface.agentDetail =>
      (row == 0 && column == 0 && rune == back) ||
          (row == 1 && column == 1 && (rune == forward || rune == back)),
  };
}
