import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Small, private, device-local memory store for facts and task episodes.
///
/// This intentionally avoids a network dependency. Memory is persisted as
/// JSONL in the app documents directory and can later be upgraded to an
/// encrypted SQLite/vector store without changing the TaskExecutor API.
class MemoryService {
  static final MemoryService instance = MemoryService._();
  MemoryService._();

  final Map<String, String> _facts = {};
  final List<MemoryEpisode> _episodes = [];
  bool _loaded = false;

  Future<Directory> get _directory async => getApplicationDocumentsDirectory();

  Future<File> get _file async {
    final directory = await _directory;
    return File('${directory.path}/agent_memory.jsonl');
  }

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    try {
      final file = await _file;
      if (await file.exists()) {
        for (final line in await file.readAsLines()) {
          if (line.trim().isEmpty) continue;
          final json = Map<String, dynamic>.from(jsonDecode(line) as Map);
          if (json['type'] == 'fact') {
            _facts[json['key'] as String] = json['value'] as String;
          } else if (json['type'] == 'episode') {
            _episodes.add(MemoryEpisode.fromJson(json));
          }
        }
      }
    } catch (_) {
      // A corrupt memory file must never prevent the agent from running.
    }
    _loaded = true;
  }

  Future<void> _flush() async {
    final file = await _file;
    final lines = <String>[];
    for (final entry in _facts.entries) {
      lines.add(jsonEncode({
        'type': 'fact',
        'key': entry.key,
        'value': entry.value,
      }));
    }
    lines.addAll(_episodes.map((episode) => jsonEncode(episode.toJson())));
    await file.writeAsString(lines.isEmpty ? '' : '${lines.join('\n')}\n');
  }

  Future<void> rememberFact(String key, String value) async {
    await _ensureLoaded();
    final normalizedKey = key.trim().toLowerCase();
    if (normalizedKey.isEmpty || value.trim().isEmpty) return;
    _facts[normalizedKey] = value.trim();
    await _flush();
  }

  Future<String?> getFact(String key) async {
    await _ensureLoaded();
    return _facts[key.trim().toLowerCase()];
  }

  Future<Map<String, String>> getFacts() async {
    await _ensureLoaded();
    return Map.unmodifiable(_facts);
  }

  Future<void> rememberEpisode({
    required String goal,
    required bool success,
    required List<String> actions,
    int durationMs = 0,
    String? packageName,
    String? failureReason,
  }) async {
    await _ensureLoaded();
    _episodes.add(MemoryEpisode(
      goal: goal,
      success: success,
      actions: List<String>.from(actions),
      durationMs: durationMs,
      packageName: packageName,
      failureReason: failureReason,
      timestamp: DateTime.now(),
    ));

    // Keep local memory bounded. Recent successful episodes are most useful.
    if (_episodes.length > 200) {
      _episodes.removeRange(0, _episodes.length - 200);
    }
    await _flush();
  }

  /// Returns a compact context string containing only episodes sharing words
  /// with the current task. This keeps LLM prompts small and relevant.
  Future<String> relevantContext(String goal, {int limit = 5}) async {
    await _ensureLoaded();
    final words = _words(goal);
    if (words.isEmpty || _episodes.isEmpty) return '';

    final ranked = _episodes.map((episode) {
      final overlap = _words(episode.goal).intersection(words).length;
      final score = overlap + (episode.success ? 0.5 : 0.0);
      return (episode: episode, score: score);
    }).where((item) => item.score > 0).toList()
      ..sort((a, b) => b.score.compareTo(a.score));

    final selected = ranked.take(limit);
    final buffer = StringBuffer();
    for (final item in selected) {
      final e = item.episode;
      buffer.writeln('- ${e.success ? 'SUCCESS' : 'FAILED'}: ${e.goal}');
      if (e.actions.isNotEmpty) {
        buffer.writeln('  actions: ${e.actions.take(8).join(' → ')}');
      }
    }
    return buffer.toString().trim();
  }

  Set<String> _words(String text) {
    const stopWords = {
      'the', 'a', 'an', 'to', 'and', 'of', 'for', 'on', 'in', 'with', 'my',
      'me', 'please', 'open', 'go', 'do', 'can', 'want', 'this', 'that',
    };
    return text
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((word) => word.isNotEmpty && !stopWords.contains(word))
        .toSet();
  }
}

class MemoryEpisode {
  final String goal;
  final bool success;
  final List<String> actions;
  final int durationMs;
  final String? packageName;
  final String? failureReason;
  final DateTime timestamp;

  MemoryEpisode({
    required this.goal,
    required this.success,
    required this.actions,
    required this.durationMs,
    required this.packageName,
    required this.failureReason,
    required this.timestamp,
  });

  factory MemoryEpisode.fromJson(Map<String, dynamic> json) => MemoryEpisode(
        goal: json['goal'] as String? ?? '',
        success: json['success'] == true,
        actions: List<String>.from(json['actions'] ?? const []),
        durationMs: json['duration_ms'] as int? ?? 0,
        packageName: json['package_name'] as String?,
        failureReason: json['failure_reason'] as String?,
        timestamp: DateTime.tryParse(json['timestamp'] as String? ?? '') ?? DateTime.now(),
      );

  Map<String, dynamic> toJson() => {
        'type': 'episode',
        'goal': goal,
        'success': success,
        'actions': actions,
        'duration_ms': durationMs,
        'package_name': packageName,
        'failure_reason': failureReason,
        'timestamp': timestamp.toIso8601String(),
      };
}