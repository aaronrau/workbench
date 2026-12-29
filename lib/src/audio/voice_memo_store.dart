import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'voice_memo_models.dart';

final class VoiceMemoStore {
  VoiceMemoStore({
    Future<Directory> Function() supportDirectory =
        getApplicationSupportDirectory,
  }) : _supportDirectory = supportDirectory;

  final Future<Directory> Function() _supportDirectory;
  Directory? _root;

  Future<void> initialize() async {
    final support = await _supportDirectory();
    _root = Directory('${support.path}/workbench/memos');
    await _root!.create(recursive: true);
  }

  /// Formats a voice memo note as clean Markdown suitable for external note
  /// and editor apps. Returns an empty string when the memo has no content yet.
  static String formatMarkdown(VoiceMemoRecord record) {
    final trimmed = record.note.replaceAll('\r\n', '\n').trim();
    if (trimmed.isEmpty) {
      return '';
    }
    final lines = trimmed.split('\n');
    final firstLine = lines.first.trim();
    if (RegExp(r'^#{1,6}\s+\S').hasMatch(firstLine)) {
      return '$trimmed\n';
    }
    if (lines.length > 1 &&
        firstLine.isNotEmpty &&
        firstLine.length <= 80 &&
        !firstLine.startsWith('-') &&
        !firstLine.startsWith('*') &&
        !firstLine.startsWith('>') &&
        !RegExp(r'^\d+\.\s').hasMatch(firstLine)) {
      final body = lines.skip(1).join('\n').trimLeft();
      return '# $firstLine\n\n$body\n';
    }
    return '# Voice Note\n\n$trimmed\n';
  }

  String markdownPathFor(String id) => '${_requireRoot().path}/$id.md';

  Future<List<VoiceMemoRecord>> loadRecords() async {
    final records = <VoiceMemoRecord>[];
    await for (final entity in _requireRoot().list()) {
      if (entity is! File || !entity.path.endsWith('.memo.json')) {
        continue;
      }
      try {
        final decoded = jsonDecode(await entity.readAsString());
        if (decoded is Map<String, Object?>) {
          records.add(VoiceMemoRecord.fromJson(decoded));
        }
      } on Object {
        continue;
      }
    }
    records.sort((left, right) => right.updatedAt.compareTo(left.updatedAt));
    return records;
  }

  /// Persists structured metadata plus the Markdown note derivative atomically.
  /// Returns the Markdown path when non-empty Markdown content was written.
  Future<String?> save(VoiceMemoRecord record) async {
    final root = _requireRoot();
    final metadata = File('${root.path}/${record.id}.memo.json');
    await _atomicWrite(metadata, '${record.encode()}\n');
    final markdown = formatMarkdown(record);
    if (markdown.isEmpty) {
      return null;
    }
    final note = File(markdownPathFor(record.id));
    await _atomicWrite(note, markdown);
    return note.path;
  }

  /// Lists every non-empty saved Markdown note, generating `.md` derivatives
  /// for older records migrated from `.memo.txt`.
  Future<List<String>> savedMarkdownPaths({
    Iterable<VoiceMemoRecord> records = const <VoiceMemoRecord>[],
  }) async {
    final root = _requireRoot();
    for (final record in records) {
      final markdown = formatMarkdown(record);
      if (markdown.isEmpty) {
        continue;
      }
      final file = File(markdownPathFor(record.id));
      if (!await file.exists()) {
        await _atomicWrite(file, markdown);
      }
    }
    final paths = <String>[];
    await for (final entity in root.list()) {
      if (entity is! File) {
        continue;
      }
      final lower = entity.path.toLowerCase();
      if (lower.endsWith('.md') && !lower.endsWith('.part.md')) {
        paths.add(entity.path);
      }
    }
    paths.sort();
    return paths;
  }

  Directory _requireRoot() {
    final root = _root;
    if (root == null) {
      throw StateError('Voice memo storage is not initialized.');
    }
    return root;
  }

  Future<void> _atomicWrite(File target, String value) async {
    final partial = File('${target.path}.part');
    if (await partial.exists()) {
      await partial.delete();
    }
    await partial.writeAsString(value, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await partial.rename(target.path);
  }
}
