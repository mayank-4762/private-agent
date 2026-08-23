import 'dart:convert';

class ActionStep {
  final String action;
  final Map<String, dynamic> params;

  ActionStep({required this.action, required this.params});

  factory ActionStep.fromJson(Map<String, dynamic> json) {
    return ActionStep(
      action: json['action'] as String? ?? '',
      params: json['params'] as Map<String, dynamic>? ?? {},
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'action': action,
      'params': params,
    };
  }
}

class SavedSkill {
  final String id;
  final String task;
  final List<String> taskKeywords;
  int successCount;
  int failCount;
  DateTime lastUsed;
  final List<ActionStep> steps;

  /// Optional metadata added for newer memory records. These fields are
  /// deliberately backward compatible with the original JSONL format.
  String? appPackage;
  double confidence;
  int totalExecutionMs;
  String? lastFailureReason;

  SavedSkill({
    required this.id,
    required this.task,
    required this.taskKeywords,
    this.successCount = 0,
    this.failCount = 0,
    required this.lastUsed,
    required this.steps,
    this.appPackage,
    this.confidence = 0.0,
    this.totalExecutionMs = 0,
    this.lastFailureReason,
  });

  bool get isReliable {
    final attempts = successCount + failCount;
    if (successCount < 1) return false;
    final failureRate = attempts == 0 ? 1.0 : failCount / attempts;
    return failureRate < 0.30 && confidence >= 0.55;
  }

  double get successRate {
    final attempts = successCount + failCount;
    return attempts == 0 ? 0.0 : successCount / attempts;
  }

  factory SavedSkill.fromJson(Map<String, dynamic> json) {
    final success = json['success_count'] as int? ?? 0;
    final failures = json['fail_count'] as int? ?? 0;
    final attempts = success + failures;
    final persistedConfidence = (json['confidence'] as num?)?.toDouble();

    return SavedSkill(
      id: json['id'] as String? ?? DateTime.now().millisecondsSinceEpoch.toString(),
      task: json['task'] as String? ?? '',
      taskKeywords: List<String>.from(json['task_keywords'] ?? []),
      successCount: success,
      failCount: failures,
      lastUsed: DateTime.tryParse(json['last_used'] as String? ?? '') ?? DateTime.now(),
      steps: (json['steps'] as List? ?? const [])
          .map((s) => ActionStep.fromJson(Map<String, dynamic>.from(s as Map)))
          .toList(),
      appPackage: json['app_package'] as String?,
      confidence: persistedConfidence ?? (attempts == 0 ? 0.0 : success / attempts),
      totalExecutionMs: json['total_execution_ms'] as int? ?? 0,
      lastFailureReason: json['last_failure_reason'] as String?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'task': task,
      'task_keywords': taskKeywords,
      'success_count': successCount,
      'fail_count': failCount,
      'last_used': lastUsed.toIso8601String(),
      'steps': steps.map((s) => s.toJson()).toList(),
      'app_package': appPackage,
      'confidence': confidence,
      'total_execution_ms': totalExecutionMs,
      'last_failure_reason': lastFailureReason,
    };
  }
}