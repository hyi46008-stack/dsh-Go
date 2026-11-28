import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'companion/companion_initiative_owner.dart' show companionInitiativeProvider;
import 'companion/companion_always_on.dart' show companionAlwaysOnOwnerProvider;
import 'companion/companion_residency.dart' show companionResidencyProvider;
import 'companion/companion_state.dart' show companionPhoneSessionsBridgeProvider;
import 'pets/pet_overlay_bridge.dart' show petOverlayBridgeProvider;
import 'pets/pet_sheets.dart';
import 'l10n/l10n.dart';
import 'performance/performance_state.dart';
import 'performance/refresh_rate.dart';
import 'remote/remote_background.dart';
import 'companion/companion_voice.dart' show speechSpeakerProvider;
import 'speech/call/chat_call.dart';
import 'speech/call/voice_call.dart' show CallReply;
import 'speech/deepseek_speech.dart' show deepSeekSpeechGapProvider, deepSeekSpeechProvider;
import 'speech/speech_audio.dart' show speechAudioProvider;
import 'speech/speech_out.dart' show SpeechOut, SpeechOutDone, SpeechOutEvent, SpeechOutFailed, speechOutFor;
import 'speech/speech_settings.dart' show speechVoiceSettingsProvider;
import 'speech/wake/subtitle_overlay.dart';
import 'state/sessions_state.dart' show currentSessionProvider, sessionsProvider;
import 'speech/wake/wake_word.dart';
import 'state/xiaohuangyu_state.dart' show xiaohuangyuProvider;
import 'state/voice_state.dart' show voiceBridgeProvider;
import 'ui/chat/voice/voice_bridge.dart';
import 'state/app_info.dart';
import 'state/appearance_state.dart';
import 'state/locale_state.dart';
import 'state/notify_state.dart' show notifyChannelProvider;
import 'state/star_prompt.dart' show starPromptGateProvider, starPromptProvider;
import 'state/streaming_asr_state.dart';
import 'state/streaming_pcm_state.dart';
import 'state/tile_style_state.dart';
import 'ui/chat/dsh_ui/dsh_ui_model.dart' show DshUiAppAccent;
import 'ui/chat/run_info.dart' show runActivityProvider;
import 'ui/common/keyboard_motion.dart';
import 'ui/common/side_insets.dart';
import 'ui/launch/launch_overlay.dart';
import 'ui/shell/root_gate.dart';
import 'ui/theme/theme.dart';
import 'ui_config/ui_config_state.dart';
import 'usage/usage_stats.dart';
import 'voice/live_words.dart';
import 'voice/live_words_model.dart';
import 'voice/streaming_pcm.dart';

class DshApp extends ConsumerStatefulWidget {
  const DshApp({super.key, this.home});

  /// Replaces the root gate (widget tests).
  final Widget? home;

  @override
  ConsumerState<DshApp> createState() => _DshAppState();
}

class _DshAppState extends ConsumerState<DshApp> with WidgetsBindingObserver {
  /// Themes of the palette last built: rebuilt only when the palette or the
  /// language changes.
  AppAccent? _accent;
  bool? _english;
  bool? _glassBlur;
  bool? _instantPages;
  bool? _fluid;
  ThemePack? _themePack;
  Map<String, String> _loadedFonts = const {};
  late ThemeData _light;
  late ThemeData _dark;

  /// The language last shown; a change after the first frame rebuilds the
  /// whole tree (text read through `appL10n` has no dependency to notify).
  Locale? _shown;

  /// The stored palette arrives a moment after launch; that first switch
  /// lands without a cross-fade, later ones fade (切换配色).
  bool _settled = false;

  /// Reduced motion as of the last build. Switching it changes the theme's page transitions,
  /// and that lands at once rather than half a cross-fade later (减少动画).
  bool? _reducedBefore;

  /// MaterialApp builds Theme for AnimationStyle.noAnimation and AnimatedTheme for anything else,
  /// so the cross-fade coming on or off replaces everything above the builder. The navigator has a
  /// global key to survive that; what the builder holds needs one too, or the launch screen and
  /// the theme reveal start again from nothing, and a launch screen waiting for its motion to end
  /// never leaves.
  final _layers = GlobalKey(debugLabel: 'app layers');

  @override
  void initState() {
    super.initState();
    // Start loading the stored tile style now, so 全部功能 opens in it rather
    // than flashing the default first.
    ref.read(tileStyleProvider);
    // Anonymous usage statistics live as long as the app, in either 界面
    // (release builds: today is noted, and earlier days go out).
    ref.read(usageStatsProvider);
    // 公测版: the star prompt counts time in front from launch, in either 界面.
    if (ref.read(starPromptGateProvider)) ref.read(starPromptProvider);
    // 伙伴小屋: her invitation ledger is read now, so it is known before the room opens.
    ref.read(companionInitiativeProvider);
    // 刷新率: some systems cap third-party apps at 60 Hz and then show their per-app
    // switch as an in-app setting; the app answers frames to run at the fastest rate
    // while it is actually drawing (see RefreshRateService).
    RefreshRateService.instance.start();
    WidgetsBinding.instance.addObserver(this);
    // 小黄鱼语音唤醒：App 在后台时听唤醒词，喊中就拉回前台开始通话。
    // 失败（没有原生通道）时静默跳过。
    unawaited(WakeWordService.start());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // 前台：听写和通话要麦克风，唤醒先让开；后台：用本地语音模型听唤醒词。
    if (state == AppLifecycleState.resumed) {
      _wakeWatchdog?.cancel();
      _wakeWatchdog = null;
      if (_bgTalkActive) unawaited(_stopBackgroundTalk());
      unawaited(_stopWakeListening());
      if (_wakePending) {
        _wakePending = false;
        // 等这一帧把界面立起来，再把唤醒交给最前面的对话（它会开语音通话）。
        WidgetsBinding.instance.addPostFrameCallback((_) => WakeWordService.fireHandlers(WakeWordService.defaultKeyword));
      }
    } else if (state == AppLifecycleState.paused) {
      unawaited(_beginWakeListening());
    }
  }

  /// 退到后台：开一轮本地识别，听到「小黄鱼」就把 App 拉回来。
  Future<void> _beginWakeListening() async {
    if (_wakeWords != null) return;
    try {
      // 本地识别要的是录音机的 PCM 流：不先开录音，识别永远收不到声音。
      final bridge = ref.read(voiceBridgeProvider);
      await bridge.startRecorder(maxSeconds: 600);
      _wakeBridge = bridge;
      _wakeEvents = bridge.events.listen(_onWakeVoiceEvent);
      final chosen = await liveWordsModel(ref);
      debugPrint('wake: model=${chosen == null ? 'none' : (chosen.model.isSystem ? 'system' : 'local')}');
      if (chosen == null) return;
      final live = LiveWords(
        ref.read(streamingPcmCaptureProvider),
        ref.read(streamingAsrProvider),
        chosen.model,
        StreamingPcmSource.dictation,
        _onWakeWords,
        trial: chosen.trial,
        onFailure: (Object error) {
          debugPrint('wake: listening failed $error, re-arm');
          unawaited(_rearmWakeListening());
        },
      );
      await live.start();
      _wakeWords = live;
      _wakeAudioAt = DateTime.now();
      _startWakeHealth();
      unawaited(WakeWordService.resume());
      debugPrint('wake: listening');
    } catch (error) {
      // 模型没就绪、麦克风被别的应用占着：这一轮就不听，回到前台再算。
      debugPrint('wake: start failed $error');
      unawaited(_stopWakeListening());
    }
  }

  Future<void> _stopWakeListening() async {
    _wakeHealth?.cancel();
    _wakeHealth = null;
    final live = _wakeWords;
    _wakeWords = null;
    unawaited(_wakeEvents?.cancel());
    _wakeEvents = null;
    final bridge = _wakeBridge;
    _wakeBridge = null;
    if (bridge != null) unawaited(bridge.cancel().catchError((Object _) {}));
    unawaited(WakeWordService.pause());
    if (live == null) return;
    try {
      await live.stop();
    } catch (_) {}
  }

  /// 引擎的录音一轮最多 600 秒；到点后重开一轮，后台继续听。
  void _onWakeVoiceEvent(VoiceEvent event) {
    if (_wakeWords == null) return;
    // 有电平就说明录音还活着，看门狗据此判断「是真在听还是已经哑了」。
    if (event is VoiceLevel) _wakeAudioAt = DateTime.now();
    if (event is VoiceLimit || event is VoiceEnd) {
      _wakeAudioAt = DateTime.now();
      final bridge = _wakeBridge;
      if (bridge == null) return;
      unawaited(_renewWakeRecorder(bridge));
    }
  }

  /// 满 600 秒后接着录；连续失败就整轮重来，别让后台悄悄哑掉。
  Future<void> _renewWakeRecorder(VoiceBridge bridge) async {
    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        await bridge.startRecorder(maxSeconds: 600);
        _wakeAudioAt = DateTime.now();
        return;
      } catch (error) {
        debugPrint('wake: renew recorder failed ($attempt) $error');
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
    }
    debugPrint('wake: renew recorder gave up, re-arm listening');
    unawaited(_rearmWakeListening());
  }

  /// 后台听写会莫名其妙地「静默死亡」：对象还在、通知还说在听，但收不到任何声音。
  /// 这里每 15 秒核对一次——录不到电平就先续录，续不上就整轮重建。
  void _startWakeHealth() {
    _wakeHealth?.cancel();
    _wakeHealth = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_wakeRearming) return;
      if (_bgTalkActive) {
        final silent = DateTime.now().difference(_bgAudioAt).inSeconds;
        if (silent > 20) {
          debugPrint('wake: background talk silent ${silent}s, restart');
          unawaited(_restartBackgroundTalk());
        }
        return;
      }
      final live = _wakeWords;
      if (live == null) {
        if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed && !_wakePending) {
          debugPrint('wake: listener missing in background, re-arm');
          unawaited(_rearmWakeListening());
        }
        return;
      }
      final silent = DateTime.now().difference(_wakeAudioAt).inSeconds;
      if (silent > 25) {
        debugPrint('wake: no audio for ${silent}s, re-arm listening');
        unawaited(_rearmWakeListening());
      }
    });
  }

  /// 整轮重建监听：先彻底收掉旧的录音/识别，再从头开一轮。
  Future<void> _rearmWakeListening() async {
    if (_wakeRearming) return;
    _wakeRearming = true;
    try {
      await _stopWakeListening();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        await _beginWakeListening();
      }
    } finally {
      _wakeRearming = false;
    }
  }

  void _onWakeWords(String words) {
    if (words.isNotEmpty) debugPrint('wake: heard "$words"');
    if (!WakeWordService.matches(words)) return;
    if (_wakePending) return;
    _wakePending = true;
    unawaited(_stopWakeListening());
    // 默认「后台免提」：喊中之后不出画面，就在后台继续听，把话打到字幕条上。
    if (ref.read(xiaohuangyuProvider).backgroundTalk) {
      unawaited(_startBackgroundTalk());
      return;
    }
    unawaited(WakeWordService.bringToFront());
    _armWakeResumeWatchdog(attempt: 1);
  }

  // ── 后台免提：唤醒后不出界面，继续在后台听 ──────────────────────────────

  bool _bgTalkActive = false;
  Timer? _bgTalkIdle;
  LiveWords? _bgTalkLive;
  VoiceBridge? _bgTalkBridge;
  StreamSubscription<VoiceEvent>? _bgTalkEvents;

  /// 说这些词就结束后台免提。
  static const List<String> _bgTalkStopPhrases = ['退下', '结束', '别听了', '再见小黄鱼', '不聊了'];

  Future<void> _startBackgroundTalk() async {
    if (_bgTalkActive) return;
    _bgTalkActive = true;
    final subs = ref.read(xiaohuangyuProvider).subtitles;
    debugPrint('wake: background talk start (subtitles=$subs)');
    if (subs) unawaited(WakeSubtitles.show());
    try {
      final bridge = ref.read(voiceBridgeProvider);
      await bridge.startRecorder(maxSeconds: 300);
      _bgTalkBridge = bridge;
      _bgTalkEvents = bridge.events.listen((event) {
        if (event is VoiceLevel) _bgAudioAt = DateTime.now();
        if (event is VoiceLimit || event is VoiceEnd) {
          _bgAudioAt = DateTime.now();
          unawaited(bridge.startRecorder(maxSeconds: 300).catchError((Object _) {}));
        }
      });
      final chosen = await liveWordsModel(ref);
      if (chosen == null) {
        debugPrint('wake: background talk has no model');
        await _stopBackgroundTalk();
        return;
      }
      final live = LiveWords(
        ref.read(streamingPcmCaptureProvider),
        ref.read(streamingAsrProvider),
        chosen.model,
        StreamingPcmSource.dictation,
        (heard) => _onBackgroundTalkWords(heard, subs),
        trial: chosen.trial,
        onFailure: (Object error) {
          debugPrint('wake: background talk failed $error');
          unawaited(_stopBackgroundTalk());
        },
      );
      await live.start();
      _bgTalkLive = live;
      _bgAudioAt = DateTime.now();
      _startWakeHealth();
      _bgTalkTouch();
      _openBackgroundConversation();
      debugPrint('wake: background talk listening');
    } catch (error) {
      debugPrint('wake: background talk start failed $error');
      await _stopBackgroundTalk();
    }
  }

  void _onBackgroundTalkWords(String words, bool subs) {
    if (words.isEmpty) return;
    _bgTalkTouch();
    debugPrint('bg talk: heard "$words"');
    for (final phrase in _bgTalkStopPhrases) {
      if (words.contains(phrase)) {
        unawaited(_stopBackgroundVoice());
        unawaited(_stopBackgroundTalk());
        return;
      }
    }
    // 她的声音被麦克风收进去（回声）：正在念、或刚念完的尾音，都不是你说的话。
    if (_bgSpeaking || DateTime.now().isBefore(_bgMuteUntil)) return;
    if (_echoOf(words, _bgLastReply)) {
      debugPrint('bg talk: echo dropped "$words"');
      return;
    }
    if (subs) unawaited(WakeSubtitles.user(words));
    _bgUtterance = words;
    _bgUtteranceEnd?.cancel();
    _bgUtteranceEnd = Timer(const Duration(milliseconds: 900), _sendBackgroundUtterance);
  }

  // ── 后台免提的「回话」：听到整句就发进当前对话，回复写到字幕上并念出来 ──

  ChatCallConversation? _bgConversation;
  StreamSubscription<CallReply>? _bgReplies;
  SpeechOut? _bgVoice;
  StreamSubscription<SpeechOutEvent>? _bgVoiceEvents;
  String _bgUtterance = '';
  Timer? _bgUtteranceEnd;
  bool _bgSpeaking = false;
  String _bgSpoken = '';
  // 回话结束后留一小段静默窗：麦克风里最后那点尾音别再被当成你说的话。
  DateTime _bgMuteUntil = DateTime.fromMillisecondsSinceEpoch(0);
  String _bgLastReply = '';

  void _openBackgroundConversation() {
    unawaited(_closeBackgroundConversation());
    final container = ProviderScope.containerOf(context, listen: false);
    final conversation = ChatCallConversation(container, () async {
      final current = container.read(currentSessionProvider);
      if (current != null) return current;
      return await container.read(sessionsProvider.notifier).create();
    });
    _bgConversation = conversation;
    _bgReplies = conversation.replies.listen(_onBackgroundReply);
    unawaited(_ensureBackgroundVoice());
  }

  Future<void> _closeBackgroundConversation() async {
    _bgUtteranceEnd?.cancel();
    _bgUtteranceEnd = null;
    _bgUtterance = '';
    final replies = _bgReplies;
    _bgReplies = null;
    unawaited(replies?.cancel());
    _bgConversation?.dispose();
    _bgConversation = null;
    await _stopBackgroundVoice();
  }

  Future<void> _stopBackgroundVoice() async {
    final voice = _bgVoice;
    _bgVoice = null;
    _bgSpeaking = false;
    _bgSpoken = '';
    unawaited(_bgVoiceEvents?.cancel());
    _bgVoiceEvents = null;
    voice?.stop();
  }

  Future<void> _sendBackgroundUtterance() async {
    final text = _bgUtterance.trim();
    _bgUtterance = '';
    if (text.isEmpty || !_bgTalkActive || _bgSpeaking) return;
    final conversation = _bgConversation;
    if (conversation == null) return;
    debugPrint('bg talk: send "$text"');
    final subs = ref.read(xiaohuangyuProvider).subtitles;
    if (subs) {
      unawaited(WakeSubtitles.user(text));
      unawaited(WakeSubtitles.thinking());
    }
    final sent = await conversation.send(text);
    if (!sent) debugPrint('bg talk: send failed');
  }

  void _onBackgroundReply(CallReply reply) {
    final text = reply.text.trim();
    if (text.isEmpty) return;
    _bgLastReply = text;
    if (ref.read(xiaohuangyuProvider).subtitles) unawaited(WakeSubtitles.assistant(text));
    unawaited(_speakBackgroundReply(text, done: reply.done));
  }

  /// 建好（并复用）免提用的语音输出，顺手先把语音引擎点着，第一句话少等一会儿。
  Future<SpeechOut?> _ensureBackgroundVoice() async {
    final existing = _bgVoice;
    if (existing != null) return existing;
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      final settings = await container.read(speechVoiceSettingsProvider.notifier).ready();
      final voice = speechOutFor(
        settings,
        deepseek: container.read(deepSeekSpeechProvider),
        audio: container.read(speechAudioProvider),
        speaker: container.read(speechSpeakerProvider),
        // 后台没有通话音频模式：走通话通路会被系统当成语音通话、声音出不来。
        // 回声改用「念的时候不采、念完静音一秒多 + 相似度丢掉」来挡。
        call: false,
      );
      final again = _bgVoice;
      if (again != null) {
        voice.stop();
        return again;
      }
      _bgVoice = voice;
      _bgSpoken = '';
      _bgVoiceEvents = voice.events.listen((event) {
        if (event is SpeechOutDone || event is SpeechOutFailed) {
          if (event is SpeechOutFailed) debugPrint('bg talk: speech failed ${event.error}');
          _bgSpeaking = false;
          _bgSpoken = '';
          _bgMuteUntil = DateTime.now().add(const Duration(milliseconds: 1200));
        }
      });
      return voice;
    } catch (error) {
      debugPrint('bg talk: voice failed $error');
      return null;
    }
  }

  Future<void> _speakBackgroundReply(String text, {required bool done}) async {
    final voice = await _ensureBackgroundVoice();
    if (voice == null) return;
    // 每回一句都先把她标成「正在说」，否则第二句起麦克风会把她自己的声音吃进去。
    _bgSpeaking = true;
    debugPrint('bg talk: speaking');
    if (text.length > _bgSpoken.length && text.startsWith(_bgSpoken)) {
      voice.add(text.substring(_bgSpoken.length));
      _bgSpoken = text;
    } else if (!text.startsWith(_bgSpoken)) {
      // 回复被重写过（草稿→成品）：只说新的一句。
      voice.add('\n$text');
      _bgSpoken = text;
    }
    if (done) voice.finish();
  }

  /// 几句里有一半以上的两字片段重合，就当是她的回声。
  bool _echoOf(String heard, String spoken) {
    if (spoken.isEmpty) return false;
    String flat(String s) => s.replaceAll(RegExp(r'[\s\p{P}\p{S}]', unicode: true), '');
    final a = flat(heard), b = flat(spoken);
    if (a.length < 4 || b.length < 4) return false;
    final sa = <String>{for (var i = 0; i + 2 <= a.length; i++) a.substring(i, i + 2)};
    final sb = <String>{for (var i = 0; i + 2 <= b.length; i++) b.substring(i, i + 2)};
    if (sa.isEmpty || sb.isEmpty) return false;
    final hit = sa.intersection(sb).length;
    return hit / sa.length >= 0.5;
  }

  /// 免提中途哑掉：收掉旧的，再开一轮。
  Future<void> _restartBackgroundTalk() async {
    _bgTalkIdle?.cancel();
    _bgTalkIdle = null;
    unawaited(_bgTalkEvents?.cancel());
    _bgTalkEvents = null;
    final bridge = _bgTalkBridge;
    _bgTalkBridge = null;
    if (bridge != null) unawaited(bridge.cancel().catchError((Object _) {}));
    final live = _bgTalkLive;
    _bgTalkLive = null;
    if (live != null) {
      try {
        await live.stop();
      } catch (_) {}
    }
    _bgTalkActive = false;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      await _startBackgroundTalk();
    }
  }

  /// 一段时间没人说话就自动收工，别一直占着麦克风。
  void _bgTalkTouch() {
    _bgTalkIdle?.cancel();
    _bgTalkIdle = Timer(const Duration(seconds: 45), () => unawaited(_stopBackgroundTalk()));
  }

  Future<void> _stopBackgroundTalk() async {
    if (!_bgTalkActive) return;
    _bgTalkActive = false;
    _bgUtteranceEnd?.cancel();
    _bgUtteranceEnd = null;
    _bgUtterance = '';
    unawaited(_closeBackgroundConversation());
    _bgTalkIdle?.cancel();
    _bgTalkIdle = null;
    unawaited(_bgTalkEvents?.cancel());
    _bgTalkEvents = null;
    final bridge = _bgTalkBridge;
    _bgTalkBridge = null;
    if (bridge != null) unawaited(bridge.cancel().catchError((Object _) {}));
    final live = _bgTalkLive;
    _bgTalkLive = null;
    if (live != null) {
      try {
        await live.stop();
      } catch (_) {}
    }
    unawaited(WakeSubtitles.hide());
    _wakePending = false;
    debugPrint('wake: background talk end');
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      unawaited(_beginWakeListening());
    }
  }

  /// 喊中之后等「回到前台」；系统把拉起拦掉时（国产 ROM 的后台弹出限制），
  /// 不能就这么一直哑着——重试一次，还不行就把麦克风重新打开继续听。
  void _armWakeResumeWatchdog({required int attempt}) {
    _wakeWatchdog?.cancel();
    _wakeWatchdog = Timer(const Duration(seconds: 5), () {
      if (!_wakePending) return;
      if (attempt < 2) {
        debugPrint('wake: not resumed, retry bringToFront ($attempt)');
        unawaited(WakeWordService.bringToFront());
        _armWakeResumeWatchdog(attempt: attempt + 1);
        return;
      }
      debugPrint('wake: resume never happened, resume listening');
      _wakePending = false;
      unawaited(_beginWakeListening());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 后台听唤醒词时那一轮本地识别；喊中或回到前台就收掉。
  LiveWords? _wakeWords;
  DateTime _wakeAudioAt = DateTime.now();
  DateTime _bgAudioAt = DateTime.now();
  Timer? _wakeHealth;
  bool _wakeRearming = false;
  bool _wakePending = false;
  Timer? _wakeWatchdog;
  VoiceBridge? _wakeBridge;
  StreamSubscription<VoiceEvent>? _wakeEvents;

  /// 跟随系统: the system language changed while the app was open.
  @override
  void didChangeLocales(List<Locale>? locales) {
    if (ref.read(appLanguageProvider) != AppLanguage.system) return;
    setState(() {});
    // Android re-registers the notification channels under the new language.
    unawaited(ref.read(notifyChannelProvider).status());
  }

  /// Decoded pet sheets nobody pins go, as Flutter's own image cache does.
  @override
  void didHaveMemoryPressure() => PetSheets.instance.trim();

  /// The system's remove-animations setting changed while the app was open: page
  /// transitions are chosen in [build], so they would keep the old answer.
  @override
  void didChangeAccessibilityFeatures() => setState(() {});

  void _themesFor(
    AppAccent accent,
    bool english,
    bool glassBlur,
    bool instantPages,
    bool fluid,
    ThemePack? themePack,
    Map<String, String> loadedFonts,
  ) {
    if (accent == _accent &&
        english == _english &&
        glassBlur == _glassBlur &&
        instantPages == _instantPages &&
        fluid == _fluid &&
        themePack == _themePack &&
        mapEquals(loadedFonts, _loadedFonts)) {
      return;
    }
    _accent = accent;
    _english = english;
    _glassBlur = glassBlur;
    _instantPages = instantPages;
    _fluid = fluid;
    _themePack = themePack;
    _loadedFonts = loadedFonts;
    // Plugin views that ask for `accent: "app"` follow the palette.
    DshUiAppAccent.set(accent.seed.toARGB32());
    // English UI still shows Chinese content: keep its glyphs Chinese.
    final glyphs = english ? AppLocale.zhCN : null;
    _light = buildLightTheme(
      accent: accent,
      glyphLocale: glyphs,
      glassBlur: glassBlur,
      instantPages: instantPages,
      fluid: fluid,
      themePack: themePack,
      loadedFonts: loadedFonts,
    );
    _dark = buildDarkTheme(
      accent: accent,
      glyphLocale: glyphs,
      glassBlur: glassBlur,
      instantPages: instantPages,
      fluid: fluid,
      themePack: themePack,
      loadedFonts: loadedFonts,
    );
  }

  Locale _resolveLocale() {
    final locale = AppLocale.resolve(
      ref.watch(appLanguageProvider).locale,
      WidgetsBinding.instance.platformDispatcher.locales,
    );
    if (locale != _shown) {
      final first = _shown == null;
      _shown = locale;
      AppLocale.use(locale);
      if (!first) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          // Providers refresh before this build switches appL10n: redo the
          // activity titles in the new language.
          ref.invalidate(runActivityProvider);
          _rebuildAll();
        });
      }
    }
    return locale;
  }

  void _rebuildAll() {
    void mark(Element e) {
      e.markNeedsBuild();
      e.visitChildren(mark);
    }

    if (mounted) (context as Element).visitChildren(mark);
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(companionAlwaysOnOwnerProvider);
    if (widget.home == null) ref.watch(remoteBackgroundProvider);
    // Only Android's native phone control knows her sessions.
    if (Platform.isAndroid) ref.watch(companionPhoneSessionsBridgeProvider);
    if (ref.watch(companionResidencyProvider).enabled) ref.watch(petOverlayBridgeProvider);
    // 刷新率设置改动时告诉原生;setMode 对同一个值不做任何事。
    unawaited(RefreshRateService.instance.setMode(ref.watch(performancePrefsProvider.select((p) => p.refreshRate))));
    final themeMode = ref.watch(uiThemeModeProvider.select((s) => s.value));
    final appearance = ref.watch(appearanceProvider);
    final waiting =
        !appearance.loaded ||
        (appearance.source == AccentSource.wallpaper && ref.watch(wallpaperAccentProvider).isLoading);
    final locale = _resolveLocale();
    final performance = ref.watch(
      performanceDefaultsProvider.select(
        (p) => (blur: p.blur, reduceMotion: p.reduceMotion, fluidMotion: p.fluidMotion),
      ),
    );
    final reduced =
        performance.reduceMotion || WidgetsBinding.instance.platformDispatcher.accessibilityFeatures.disableAnimations;
    final fluid = performance.fluidMotion && !reduced;
    FrameClock.instance.enabled = fluid;
    _themesFor(
      ref.watch(accentProvider),
      locale.languageCode == 'en',
      performance.blur,
      reduced,
      fluid,
      ref.watch(activeThemePackProvider),
      ref.watch(activeThemeFontsProvider),
    );
    if (!waiting && !_settled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _settled = true);
    }
    final reducedChanged = _reducedBefore != null && _reducedBefore != reduced;
    _reducedBefore = reduced;
    return MaterialApp(
      title: AppInfo.name,
      debugShowCheckedModeBanner: false,
      theme: _light,
      darkTheme: _dark,
      themeMode: themeMode,
      // Palette and light / dark changes cross-fade the whole app (AppMotion).
      // A reveal from the finger brings the new colours in itself.
      // Never AnimationStyle.noAnimation: MaterialApp then swaps AnimatedTheme for Theme, and
      // everything under builder (the launch screen mid-motion too) is built anew.
      themeAnimationStyle: _settled && !reduced && !reducedChanged && !ThemeRevealHost.active
          ? AnimationStyle(duration: AppMotion.standard, curve: AppMotion.std)
          : AnimationStyle(duration: Duration.zero),
      // zh_CN, not bare zh: otherwise CJK falls back to Japanese glyph shapes
      // on non-Chinese system locales. English keeps Chinese glyphs through
      // the theme's text locale (_themesFor).
      locale: locale,
      supportedLocales: AppLocale.supported,
      localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
      // A phone on its side: the cutout's inset on both sides (side_insets). Over everything,
      // the launch screen of a cold start (启动画面).
      builder: (context, child) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          key: _layers,
          data: media.copyWith(disableAnimations: media.disableAnimations || performance.reduceMotion),
          child: AppMotionScope(
            fluid: fluid,
            child: ThemeRevealHost(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  LaunchUnder(
                    child: Platform.operatingSystem == 'ohos'
                        ? EasedKeyboardInset(child: MirroredSideInsets(child: child!))
                        : MirroredSideInsets(child: child!),
                  ),
                  const LaunchLayer(),
                ],
              ),
            ),
          ),
        );
      },
      home: widget.home ?? const RootGate(),
    );
  }
}
