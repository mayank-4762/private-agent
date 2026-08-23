import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'ai_service.dart';
import 'screen_automation_service.dart';
import 'app_launcher_service.dart';
import 'notification_service.dart';
import 'task_history_logger.dart';
import 'shizuku_service.dart';
import 'skill_memory_service.dart';
import 'recovery_engine.dart';
import 'memory_service.dart';
import 'ui_state_monitor.dart';
import '../models/saved_skill.dart';

/// Executes Android automation tasks with a plan/execute/verify loop.
///
/// The previous implementation asked the LLM for exactly one action and then
/// slept for 1-3 seconds before asking again. This version lets the LLM return
/// a short batch of independent actions and uses accessibility-state changes
/// instead of fixed sleeps wherever possible.
class TaskExecutor {
  final AiService _aiService;
  final ScreenAutomationService _screenService;
  final AppLauncherService _appLauncher;
  final ShizukuService _shizukuService;
  final NotificationService _notificationService = NotificationService();
  final SkillMemoryService _skillMemory = SkillMemoryService();
  final RecoveryEngine _recoveryEngine = RecoveryEngine();
  final MemoryService _memory = MemoryService.instance;
  late final UiStateMonitor _uiState = UiStateMonitor(_screenService);

  final void Function(String message)? onProgress;
  bool _cancelled = false;
  Completer<void>? _cancelCompleter;

  TaskExecutor({
    required AiService aiService,
    required ScreenAutomationService screenService,
    required AppLauncherService appLauncher,
    required ShizukuService shizukuService,
    this.onProgress,
  })  : _aiService = aiService,
        _screenService = screenService,
        _appLauncher = appLauncher,
        _shizukuService = shizukuService;

  void cancel() {
    _cancelled = true;
    if (_cancelCompleter != null && !_cancelCompleter!.isCompleted) {
      _cancelCompleter!.complete();
    }
  }

  static const String _taskSystemPrompt = '''
You are a fast Android automation agent.
You receive a TASK, relevant MEMORY, and the current SCREEN text dump.
Return ONLY JSON. Prefer a short sequence of safe actions that can be executed
without another AI call. Stop the sequence at a point where the next screen
must be inspected.

Preferred format:
{
  "actions": [
    {"action":"open_app","params":{"app_name":"Chrome"}},
    {"action":"click_text","params":{"text":"Search"}},
    {"action":"type_text","params":{"text":"cats"}},
    {"action":"press_enter","params":{}}
  ],
  "is_complete": false,
  "reasoning": "brief status"
}

A single action is also accepted with the old format:
{"action":"click_text","params":{"text":"Search"},"is_complete":false}

Available actions:
- click_text: {"text":"exact visible text"}
- click_at: {"x":540,"y":960}
- type_text: {"text":"hello","field_hint":"optional"}
- press_enter: {}
- scroll: {"direction":"down"}
- swipe: {"startX":540,"startY":1800,"endX":540,"endY":600}
- press_back: {}
- press_home: {}
- open_app: {"app_name":"WhatsApp"}
- wait: {}
- done: {}

Rules:
- Use exact text and coordinates from the screen dump.
- A plan may contain up to 5 actions. Do not include speculative actions.
- Do not include an action that depends on a screen change unless it is an
  obvious immediate continuation such as click → type → submit.
- After typing a search/query, press_enter at most once in the same plan.
- Never scroll/swipe more than three times consecutively.
- Use done only when the task is actually complete.
- Keep reasoning to one short sentence.
''';

  String _extractJson(String text) {
    final codeBlock = RegExp(r'```(?:json)?\s*(\{[\s\S]*?\})\s*```')
        .firstMatch(text);
    if (codeBlock != null) return codeBlock.group(1)!;
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start >= 0 && end > start) return text.substring(start, end + 1);
    return text.trim();
  }

  List<ActionStep> _parseActions(Map<String, dynamic> json) {
    final raw = json['actions'];
    if (raw is List) {
      return raw
          .whereType<Map>()
          .map((item) => ActionStep.fromJson(Map<String, dynamic>.from(item)))
          .take(5)
          .toList();
    }

    final action = json['action'] as String?;
    if (action == null || action.isEmpty) return [];
    return [
      ActionStep(
        action: action,
        params: Map<String, dynamic>.from(json['params'] as Map? ?? {}),
      ),
    ];
  }

  Future<String> executeTask(String userGoal) async {
    _cancelled = false;
    final startedAt = DateTime.now();
    final results = <String>[];
    final executedSteps = <ActionStep>[];
    final actionNames = <String>[];
    var totalTokens = 0;

    if (!await _screenService.isServiceRunning()) {
      return 'Accessibility service is not enabled. Go to Settings → Accessibility → PrivateAgent Screen Control and enable it.';
    }

    _report('Starting task: $userGoal');

    // Fast path: replay a proven workflow without an LLM call.
    final savedSkill = await _skillMemory.findSkill(userGoal);
    if (savedSkill != null && savedSkill.isReliable) {
      _report('Using learned workflow (${savedSkill.steps.length} actions)...');
      final ok = await _replaySkill(savedSkill, results, actionNames);
      if (ok) {
        final duration = DateTime.now().difference(startedAt).inMilliseconds;
        await _memory.rememberEpisode(
          goal: userGoal,
          success: true,
          actions: actionNames,
          durationMs: duration,
          packageName: await _screenService.getCurrentPackage(),
        );
        await _skillMemory.saveSkill(userGoal, savedSkill.steps,
            executionMs: duration);
        await _finish('Task completed from memory.', 'Task Completed');
        return 'Done.';
      }
      await _skillMemory.recordFailure(savedSkill.id, reason: 'Replay failed');
      _report('Learned workflow failed; replanning with AI.');
    }

    // Keep the agent out of its own chat UI before screen inspection.
    if (await _screenService.getCurrentPackage() == 'com.orailnoor.privateagent') {
      await _screenService.pressHome();
      await Future.delayed(const Duration(milliseconds: 250));
    }

    String previousAction = '';
    int repeatedPlans = 0;
    int consecutiveFailures = 0;
    String? lastFailure;

    for (var step = 0; step < _aiService.maxSteps && !_cancelled; step++) {
      final screen = _aiService.useScreenCompression
          ? await _screenService.getCompressedScreenDescription(userGoal)
          : await _screenService.getScreenDescription();
      final memoryContext = await _memory.relevantContext(userGoal);

      final prompt = '''TASK: $userGoal

RELEVANT MEMORY:
${memoryContext.isEmpty ? '(none)' : memoryContext}

CURRENT SCREEN:
$screen

Previous action: ${previousAction.isEmpty ? '(none)' : previousAction}
Failures: $consecutiveFailures${lastFailure == null ? '' : '\nLast failure: $lastFailure'}
Return the next short action plan.''';

      developer.log('=== AGENT PLAN PROMPT ===\n$prompt', name: 'PrivateAgent');

      AiResponse response;
      try {
        _cancelCompleter = Completer<void>();
        final result = await Future.any([
          _aiService.sendTaskMessage(_taskSystemPrompt, prompt),
          _cancelCompleter!.future.then((_) => null),
        ]);
        if (result == null || _cancelled) return 'Task cancelled.';
        response = result as AiResponse;
        totalTokens += response.totalTokens;
      } catch (e) {
        await _memory.rememberEpisode(
          goal: userGoal,
          success: false,
          actions: actionNames,
          durationMs: DateTime.now().difference(startedAt).inMilliseconds,
          failureReason: 'AI error: $e',
        );
        return 'I could not complete the task because the AI service failed.';
      }

      Map<String, dynamic> json;
      try {
        json = Map<String, dynamic>.from(
          jsonDecode(_extractJson(response.content)) as Map,
        );
      } catch (e) {
        // One fast format retry; no two-second artificial delay.
        try {
          final retry = await _aiService.sendTaskMessage(
            _taskSystemPrompt,
            '$prompt\nReturn valid JSON only.',
          );
          totalTokens += retry.totalTokens;
          json = Map<String, dynamic>.from(
            jsonDecode(_extractJson(retry.content)) as Map,
          );
        } catch (_) {
          return 'I could not understand the AI response.';
        }
      }

      final plan = _parseActions(json);
      final complete = json['is_complete'] == true;
      final reasoning = json['reasoning'] as String? ?? '';
      if (plan.isEmpty) {
        if (complete) return 'Done.';
        consecutiveFailures++;
        lastFailure = 'AI returned no executable action';
        continue;
      }

      final planSignature = plan.map((s) => s.action).join('|');
      repeatedPlans = planSignature == previousAction ? repeatedPlans + 1 : 0;
      if (repeatedPlans >= 2) {
        lastFailure = 'Repeated the same plan';
        consecutiveFailures++;
        if (consecutiveFailures >= 4) return 'I could not complete the task.';
        continue;
      }

      bool planOk = true;
      for (final actionStep in plan) {
        if (_cancelled) return 'Task cancelled.';
        if (actionStep.action == 'done') {
          await _memory.rememberEpisode(
            goal: userGoal,
            success: true,
            actions: actionNames,
            durationMs: DateTime.now().difference(startedAt).inMilliseconds,
            packageName: await _screenService.getCurrentPackage(),
          );
          await _skillMemory.saveSkill(userGoal, executedSteps,
              executionMs: DateTime.now().difference(startedAt).inMilliseconds);
          await _finish(
            reasoning.trim().isEmpty ? 'Task complete.' : reasoning.trim(),
            'Task Completed',
          );
          return reasoning.trim().isEmpty ? 'Done.' : reasoning.trim();
        }

        final before = await _uiState.fingerprint();
        final result = await _executeAction(actionStep);
        actionNames.add(actionStep.action);
        results.add(result.message);

        if (!result.success) {
          planOk = false;
          consecutiveFailures++;
          lastFailure = result.message;
          final recovery = await _recoveryEngine.diagnose(actionStep.action, screen);
          _report('Recovering: ${recovery.description}');
          await _applyRecovery(recovery.action, recovery.params);
          break;
        }

        consecutiveFailures = 0;
        lastFailure = null;
        executedSteps.add(actionStep);
        previousAction = planSignature;

        // Event-driven wait. Most actions return immediately when Android has
        // updated the accessibility tree; the timeout is only a safety net.
        if (actionStep.action != 'wait') {
          await _uiState.waitForChange(
            before,
            timeout: actionStep.action == 'open_app'
                ? const Duration(milliseconds: 1800)
                : const Duration(milliseconds: 900),
          );
        }
      }

      if (!planOk) {
        if (consecutiveFailures >= 4) {
          await _memory.rememberEpisode(
            goal: userGoal,
            success: false,
            actions: actionNames,
            durationMs: DateTime.now().difference(startedAt).inMilliseconds,
            failureReason: lastFailure,
          );
          return 'I could not complete the task. Please try again.';
        }
        continue;
      }

      if (complete) {
        await _memory.rememberEpisode(
          goal: userGoal,
          success: true,
          actions: actionNames,
          durationMs: DateTime.now().difference(startedAt).inMilliseconds,
          packageName: await _screenService.getCurrentPackage(),
        );
        await _skillMemory.saveSkill(
          userGoal,
          executedSteps,
          appPackage: await _screenService.getCurrentPackage(),
          executionMs: DateTime.now().difference(startedAt).inMilliseconds,
        );
        await _finish('Task complete.', 'Task Completed');
        return reasoning.trim().isEmpty ? 'Done.' : reasoning.trim();
      }

      if ((step + 1) % 4 == 0) {
        await _screenService.showToast('Working...');
      }
    }

    await _memory.rememberEpisode(
      goal: userGoal,
      success: false,
      actions: actionNames,
      durationMs: DateTime.now().difference(startedAt).inMilliseconds,
      failureReason: 'Maximum planning steps reached',
    );
    return _cancelled ? 'Task cancelled.' : 'I could not complete the task within the allowed steps.';
  }

  Future<_ActionResult> _executeAction(ActionStep step) async {
    final params = step.params;
    try {
      switch (step.action) {
        case 'click_text':
          final text = params['text'] as String? ?? '';
          final ok = await _screenService.clickByText(text);
          return _ActionResult(ok, ok ? 'Clicked "$text"' : 'Could not find "$text"');
        case 'click_at':
          final x = (params['x'] as num?)?.toDouble() ?? 0;
          final y = (params['y'] as num?)?.toDouble() ?? 0;
          final ok = await _screenService.clickAt(x, y);
          return _ActionResult(ok, ok ? 'Clicked at ($x,$y)' : 'Click failed');
        case 'type_text':
          final text = params['text'] as String? ?? '';
          final hint = params['field_hint'] as String?;
          final ok = await _screenService.typeText(text, fieldHint: hint);
          return _ActionResult(ok, ok ? 'Typed text' : 'Could not type text');
        case 'press_enter':
          final ok = await _submitKeyboardAction();
          return _ActionResult(ok, ok ? 'Submitted field' : 'Could not submit field');
        case 'scroll':
          final direction = params['direction'] as String? ?? 'down';
          final ok = await _performScroll(direction);
          return _ActionResult(ok, ok ? 'Scrolled $direction' : 'Scroll failed');
        case 'swipe':
          final ok = await _performSwipe(
            (params['startX'] as num?)?.toDouble() ?? 540,
            (params['startY'] as num?)?.toDouble() ?? 1800,
            (params['endX'] as num?)?.toDouble() ?? 540,
            (params['endY'] as num?)?.toDouble() ?? 600,
          );
          return _ActionResult(ok, ok ? 'Swiped' : 'Swipe failed');
        case 'press_back':
          final ok = await _screenService.pressBack();
          return _ActionResult(ok, 'Pressed back');
        case 'press_home':
          final ok = await _screenService.pressHome();
          return _ActionResult(ok, 'Pressed home');
        case 'open_app':
          final app = params['app_name'] as String? ?? '';
          final result = await _appLauncher.openApp(app);
          return _ActionResult(result.startsWith('Opened'), result);
        case 'wait':
          await Future.delayed(const Duration(milliseconds: 300));
          return const _ActionResult(true, 'Waited');
        default:
          return _ActionResult(false, 'Unknown action: ${step.action}');
      }
    } catch (e) {
      return _ActionResult(false, 'Action ${step.action} failed: $e');
    }
  }

  Future<void> _applyRecovery(String action, Map<String, dynamic> params) async {
    switch (action) {
      case 'wait':
        await Future.delayed(const Duration(milliseconds: 500));
        break;
      case 'press_back':
        await _screenService.pressBack();
        break;
      case 'press_home':
        await _screenService.pressHome();
        break;
      case 'scroll':
        await _performScroll(params['direction'] as String? ?? 'down');
        break;
    }
  }

  Future<bool> _submitKeyboardAction() async {
    if (await _screenService.pressEnter()) return true;
    if (!await _shizukuService.checkAvailability()) return false;
    final result = await _shizukuService.runCommand('input keyevent 66');
    final normalized = result.toLowerCase();
    return !normalized.contains('not running') &&
        !normalized.contains('permission denied') &&
        !normalized.startsWith('error');
  }

  Future<bool> _performScroll(String direction) async {
    if (await _screenService.scroll(direction)) return true;
    final down = direction.toLowerCase() == 'down';
    return _performSwipe(540, down ? 1800 : 600, 540, down ? 600 : 1800);
  }

  Future<bool> _performSwipe(double startX, double startY, double endX, double endY) async {
    if (await _screenService.swipe(startX, startY, endX, endY)) return true;
    if (!await _shizukuService.checkAvailability()) return false;
    final result = await _shizukuService.runCommand(
      'input swipe ${startX.toInt()} ${startY.toInt()} ${endX.toInt()} ${endY.toInt()} 350',
    );
    final normalized = result.toLowerCase();
    return !normalized.contains('not running') &&
        !normalized.contains('permission denied') &&
        !normalized.startsWith('error');
  }

  Future<bool> _replaySkill(
    SavedSkill skill,
    List<String> results,
    List<String> actionNames,
  ) async {
    for (var i = 0; i < skill.steps.length; i++) {
      if (_cancelled) return false;
      final step = skill.steps[i];
      _report('Memory: ${i + 1}/${skill.steps.length} ${step.action}');
      final before = await _uiState.fingerprint();
      final result = await _executeAction(step);
      results.add('Memory ${i + 1}: ${result.message}');
      actionNames.add(step.action);
      if (!result.success) return false;
      if (step.action != 'wait') {
        await _uiState.waitForChange(
          before,
          timeout: step.action == 'open_app'
              ? const Duration(milliseconds: 1800)
              : const Duration(milliseconds: 900),
        );
      }
    }
    return true;
  }

  Future<void> _finish(String message, String title) async {
    _report(message);
    await _notificationService.showTaskCompleteNotification(title, message);
    await _screenService.showToast(message);
  }

  void _report(String message) => onProgress?.call(message);
}

class _ActionResult {
  final bool success;
  final String message;
  const _ActionResult(this.success, this.message);
}