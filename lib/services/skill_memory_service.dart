import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../models/saved_skill.dart';

/// Persistent local memory for successful device workflows.
///
/// The file format remains JSONL so existing installations can migrate
/// without losing their previously learned skills.
class SkillMemoryService {
  List<SavedSkill> _skills = [];
  bool _isLoaded = false;

  Future<File> get _localFile async {
    final directory = await getApplicationDocumentsDirectory();
    return File('${directory.path}/skills_memory.jsonl');
  }

  Future<void> _loadSkills() async {
    if (_isLoaded) return;
    try {
      final file = await _localFile;
      if (!await file.exists()) {
        _isLoaded = true;
        return;
      }
      final lines = await file.readAsLines();
      _skills = lines
          .where((line) => line.trim().isNotEmpty)
          .map((line) => SavedSkill.fromJson(
                Map<String, dynamic>.from(jsonDecode(line) as Map),
              ))
          .toList();
      _isLoaded = true;
    } catch (e) {
      print('Failed to load skills: $e');
      _skills = [];
      _isLoaded = true;
    }
  }

  Future<void> _saveAllSkills() async {
    try {
      final file = await _localFile;
      final lines = _skills.map((s) => jsonEncode(s.toJson())).join('\n');
      await file.writeAsString(lines + (lines.isNotEmpty ? '\n' : ''));
    } catch (e) {
      print('Failed to save skills: $e');
    }
  }

  List<String> _extractKeywords(String text) {
    const stopWords = {
      'to', 'and', 'the', 'a', 'an', 'in', 'of', 'for', 'on', 'with', 'at',
      'by', 'from', 'go', 'turn', 'open', 'please', 'me', 'my', 'this',
      'that', 'it', 'is', 'are', 'do', 'can', 'want', 'wanting',
    };

    final words = text
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty && !stopWords.contains(w));

    // Keep order but remove duplicates. This makes matching deterministic.
    return words.toSet().toList();
  }

  double _jaccardSimilarity(List<String> a, List<String> b) {
    if (a.isEmpty || b.isEmpty) return 0.0;
    final setA = a.toSet();
    final setB = b.toSet();
    final intersection = setA.intersection(setB).length;
    final union = setA.union(setB).length;
    return union == 0 ? 0.0 : intersection / union;
  }

  /// Adds a containment score so short requests such as "open youtube" can
  /// still match a longer learned task such as "open youtube and search cats".
  double _containmentSimilarity(List<String> query, List<String> skill) {
    if (query.isEmpty || skill.isEmpty) return 0.0;
    final q = query.toSet();
    final s = skill.toSet();
    return q.intersection(s).length / q.length;
  }

  /// Small recency bonus prevents an equally relevant old skill from winning
  /// forever while keeping lexical similarity as the primary signal.
  double _recencyBonus(DateTime lastUsed) {
    final ageDays = DateTime.now().difference(lastUsed).inDays;
    if (ageDays <= 1) return 0.08;
    if (ageDays <= 7) return 0.05;
    if (ageDays <= 30) return 0.02;
    return 0.0;
  }

  Future<SavedSkill?> findSkill(String taskGoal) async {
    await _loadSkills();
    if (_skills.isEmpty) return null;

    final queryKeywords = _extractKeywords(taskGoal);
    SavedSkill? bestMatch;
    double highestScore = 0.0;

    for (final skill in _skills) {
      final jaccard = _jaccardSimilarity(queryKeywords, skill.taskKeywords);
      final containment = _containmentSimilarity(queryKeywords, skill.taskKeywords);
      final reliability = skill.successRate;

      // Weight exact lexical overlap most heavily, then whether all important
      // query words occur in the learned workflow, then reliability/recency.
      final score = (jaccard * 0.55) +
          (containment * 0.25) +
          (reliability * 0.15) +
          _recencyBonus(skill.lastUsed);

      if (score > highestScore) {
        highestScore = score;
        bestMatch = skill;
      }
    }

    // A skill is only auto-replayed when the user's important words are well
    // represented. This avoids dangerous false-positive replays.
    if (bestMatch != null && highestScore >= 0.62) {
      bestMatch.confidence = highestScore.clamp(0.0, 1.0);
      return bestMatch;
    }
    return null;
  }

  Future<void> saveSkill(
    String taskGoal,
    List<ActionStep> steps, {
    String? appPackage,
    int executionMs = 0,
  }) async {
    await _loadSkills();
    if (steps.isEmpty) return;

    final queryKeywords = _extractKeywords(taskGoal);
    SavedSkill? existing;
    double existingScore = 0.0;

    for (final skill in _skills) {
      final score = _jaccardSimilarity(queryKeywords, skill.taskKeywords);
      if (score > existingScore) {
        existingScore = score;
        existing = skill;
      }
    }

    if (existing != null && existingScore > 0.8) {
      existing.successCount++;
      existing.lastUsed = DateTime.now();
      existing.appPackage ??= appPackage;
      existing.confidence = existing.successRate;
      existing.totalExecutionMs += executionMs;

      // Prefer the shorter successful workflow. It is generally faster and
      // contains fewer opportunities for replay failure.
      if (steps.length < existing.steps.length) {
        existing.steps
          ..clear()
          ..addAll(steps);
      }
      await _saveAllSkills();
      return;
    }

    final newSkill = SavedSkill(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      task: taskGoal,
      taskKeywords: queryKeywords,
      successCount: 1,
      failCount: 0,
      lastUsed: DateTime.now(),
      steps: List<ActionStep>.from(steps),
      appPackage: appPackage,
      confidence: 1.0,
      totalExecutionMs: executionMs,
    );
    _skills.add(newSkill);
    await _saveAllSkills();
  }

  Future<void> recordFailure(String skillId, {String? reason}) async {
    await _loadSkills();
    final index = _skills.indexWhere((s) => s.id == skillId);
    if (index != -1) {
      final skill = _skills[index];
      skill.failCount++;
      skill.lastFailureReason = reason;
      skill.confidence = skill.successRate;
      await _saveAllSkills();
    }
  }

  Future<List<SavedSkill>> getSkills() async {
    await _loadSkills();
    return List.unmodifiable(_skills);
  }

  Future<void> clearUnreliableSkills() async {
    await _loadSkills();
    _skills.removeWhere((skill) => skill.failCount >= 3 && !skill.isReliable);
    await _saveAllSkills();
  }
}