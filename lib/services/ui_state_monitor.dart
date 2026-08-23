import 'dart:convert';
import 'dart:math' as math;

import 'screen_automation_service.dart';

/// Detects meaningful Android UI changes so automation does not need to sleep
/// for a fixed number of milliseconds after every action.
class UiStateMonitor {
  final ScreenAutomationService _screenService;

  UiStateMonitor(this._screenService);

  Future<String> fingerprint() async {
    final nodes = await _screenService.dumpScreen();
    if (nodes.isEmpty) return 'empty';

    final normalized = nodes.map((node) {
      final bounds = node['bounds'];
      return {
        'text': node['text'] ?? '',
        'desc': node['contentDescription'] ?? '',
        'class': node['className'] ?? '',
        'click': node['isClickable'] == true,
        'edit': node['isEditable'] == true,
        'scroll': node['isScrollable'] == true,
        'bounds': bounds == null ? null : {
          'l': bounds['left'],
          't': bounds['top'],
          'r': bounds['right'],
          'b': bounds['bottom'],
        },
      };
    }).toList();

    return _fnv1a(jsonEncode(normalized));
  }

  /// Waits until the accessibility tree changes or timeout is reached.
  /// Returns true when a new UI state is observed.
  Future<bool> waitForChange(
    String previousFingerprint, {
    Duration timeout = const Duration(seconds: 4),
    Duration pollInterval = const Duration(milliseconds: 100),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final current = await fingerprint();
      if (current != previousFingerprint) return true;
      await Future.delayed(pollInterval);
    }
    return false;
  }

  /// Wait briefly for a screen to settle. This is intentionally adaptive:
  /// it returns as soon as two consecutive fingerprints match.
  Future<void> waitForSettled({
    Duration timeout = const Duration(seconds: 2),
    Duration pollInterval = const Duration(milliseconds: 100),
  }) async {
    final deadline = DateTime.now().add(timeout);
    String? previous;
    var stableSamples = 0;

    while (DateTime.now().isBefore(deadline)) {
      final current = await fingerprint();
      if (current == previous) {
        stableSamples++;
        if (stableSamples >= 2) return;
      } else {
        stableSamples = 0;
        previous = current;
      }
      await Future.delayed(pollInterval);
    }
  }

  String _fnv1a(String value) {
    var hash = 0xcbf29ce484222325;
    const prime = 0x100000001b3;
    for (final codeUnit in value.codeUnits) {
      hash ^= codeUnit;
      hash = (hash * prime) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }
}