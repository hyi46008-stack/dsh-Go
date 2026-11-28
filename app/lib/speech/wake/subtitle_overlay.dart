import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 「小黄鱼」后台免提时的字幕悬浮条（原生悬浮窗，见 voice/SubtitleOverlay.kt）。
///
/// 没有悬浮窗权限时原生侧会静默失败，这里也不抛错：听不到字不该把唤醒流程搞挂。
class WakeSubtitles {
  WakeSubtitles._();

  static const MethodChannel _channel = MethodChannel('dsh/subtitle');
  static String _last = '';

  static Future<bool> get allowed async {
    try {
      return await _channel.invokeMethod<bool>('allowed') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 开一条新的字幕（两条气泡都清空）。
  static Future<void> show() async {
    _last = '';
    try {
      await _channel.invokeMethod<void>('show');
    } catch (error) {
      debugPrint('subtitle: show failed $error');
    }
  }

  /// 右边那条：你说的话（流式）。
  static Future<void> user(String text) async {
    final key = 'u:$text';
    if (key == _last) return;
    _last = key;
    try {
      await _channel.invokeMethod<void>('user', {'text': text});
    } catch (_) {}
  }

  /// 左边那条：她的话（流式）。
  static Future<void> assistant(String text) async {
    final key = 'a:$text';
    if (key == _last) return;
    _last = key;
    try {
      await _channel.invokeMethod<void>('assistant', {'text': text});
    } catch (_) {}
  }

  /// 还在想：她的气泡先打三个点。
  static Future<void> thinking() async {
    try {
      await _channel.invokeMethod<void>('thinking');
    } catch (_) {}
  }

  static Future<void> hide() async {
    _last = '';
    try {
      await _channel.invokeMethod<void>('hide');
    } catch (error) {
      debugPrint('subtitle: hide failed $error');
    }
  }
}
