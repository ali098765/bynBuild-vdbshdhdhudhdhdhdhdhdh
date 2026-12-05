import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const AladProApp());

const navy = Color(0xFF101827);
const panel = Color(0xFF1B2638);
const teal = Color(0xFF36D6C3);
const _audioMethods = MethodChannel('alad.pro/system_audio');
const _audioEvents = EventChannel('alad.pro/system_audio_events');
const _offlineMethods = MethodChannel('alad.pro/offline_translation');
const _offlineModelUrl = 'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-zipformer-en-20M-2023-02-17.tar.bz2';

class AladProApp extends StatelessWidget {
  const AladProApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'ALAD PRO',
    theme: ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: navy,
      colorScheme: ColorScheme.fromSeed(seedColor: teal, brightness: Brightness.dark),
    ),
    home: const HomePage(),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _keyController = TextEditingController();
  final TextEditingController _inputController = TextEditingController();
  String _mode = 'العربية الفصحى';
  String _model = 'Gemini Online';
  String _translationEngine = 'Gemini Online';
  bool _offlineReady = false;
  bool _offlinePreparing = false;
  String _offlineProgress = '';
  sherpa.OnlineRecognizer? _offlineRecognizer;
  sherpa.OnlineStream? _offlineStream;
  String _lastOfflineHypothesis = '';
  bool _offlineChunkBusy = false;
  String _noise = 'إيقاف';
  double _sensitivity = 0.65;
  String _captureSource = 'صوت النظام';
  double _overlayFontSize = 17;
  double _overlayOpacity = 0.92;
  double _overlayWidth = 330;
  bool _showOverlayStats = true;
  int _translatedChars = 0;
  int _lastLatencyMs = 0;
  int _latencyTotalMs = 0;
  bool _listening = false, _busy = false, _showKey = false;
  String _recognized = '', _translated = '', _status = 'جاهز';
  String _lastError = '';
  StreamSubscription<dynamic>? _audioSubscription;
  bool _requestInProgress = false;
  Timer? _sessionTimer;
  int _elapsedSeconds = 0;
  int _translatedChunks = 0;
  bool _overlayVisible = false;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _keyController.text = p.getString('gemini_key') ?? '';
      _translationEngine = p.getString('translation_engine') ?? 'Gemini Online';
      _mode = p.getString('arabic_mode') ?? 'العربية الفصحى';
      _model = p.getString('model') ?? 'Gemini (ترجمة سحابية)';
      _noise = p.getString('noise') ?? 'إيقاف';
      _sensitivity = p.getDouble('sensitivity') ?? 0.65;
      _captureSource = p.getString('capture_source') ?? 'صوت النظام';
      _overlayFontSize = p.getDouble('overlay_font_size') ?? 17;
      _overlayOpacity = p.getDouble('overlay_opacity') ?? 0.92;
      _overlayWidth = p.getDouble('overlay_width') ?? 330;
      _showOverlayStats = p.getBool('show_overlay_stats') ?? true;
    });
  }

  Future<void> _saveSettings() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('gemini_key', _keyController.text.trim());
    await p.setString('translation_engine', _translationEngine);
    await p.setString('arabic_mode', _mode);
    await p.setString('model', _model);
    await p.setString('noise', _noise);
    await p.setDouble('sensitivity', _sensitivity);
    await p.setString('capture_source', _captureSource);
    await p.setDouble('overlay_font_size', _overlayFontSize);
    await p.setDouble('overlay_opacity', _overlayOpacity);
    await p.setDouble('overlay_width', _overlayWidth);
    await p.setBool('show_overlay_stats', _showOverlayStats);
  }

  Future<Directory> _offlineModelDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/offline_english_zipformer');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<void> _prepareOfflineModels() async {
    if (_offlinePreparing) return;
    setState(() { _offlinePreparing = true; _offlineProgress = 'تهيئة الترجمة المحلية…'; _lastError = ''; });
    try {
      final dir = await _offlineModelDirectory();
      final encoder = File('${dir.path}/encoder-epoch-99-avg-1.int8.onnx');
      final decoder = File('${dir.path}/decoder-epoch-99-avg-1.onnx');
      final joiner = File('${dir.path}/joiner-epoch-99-avg-1.int8.onnx');
      final tokens = File('${dir.path}/tokens.txt');
      if (![encoder, decoder, joiner, tokens].every((f) => f.existsSync() && f.lengthSync() > 0)) {
        setState(() => _offlineProgress = 'تنزيل نموذج التعرف على الإنجليزية…');
        final response = await http.get(Uri.parse(_offlineModelUrl)).timeout(const Duration(minutes: 5));
        if (response.statusCode != 200) throw Exception('تعذر تنزيل نموذج الصوت (${response.statusCode}).');
        setState(() => _offlineProgress = 'فك ضغط نموذج الصوت…');
        final tarBytes = BZip2Decoder().decodeBytes(response.bodyBytes);
        final archive = TarDecoder().decodeBytes(tarBytes);
        for (final entry in archive.files) {
          if (!entry.isFile) continue;
          final name = entry.name.split('/').last;
          if (name == encoder.uri.pathSegments.last || name == decoder.uri.pathSegments.last || name == joiner.uri.pathSegments.last || name == tokens.uri.pathSegments.last) {
            final out = File('${dir.path}/$name');
            await out.writeAsBytes(entry.content as List<int>, flush: true);
          }
        }
      }
      if (![encoder, decoder, joiner, tokens].every((f) => f.existsSync() && f.lengthSync() > 0)) {
        throw Exception('ملفات نموذج Zipformer غير مكتملة بعد فك الضغط.');
      }
      setState(() => _offlineProgress = 'تحميل حزمة الترجمة الإنجليزية-العربية…');
      await _offlineMethods.invokeMethod<bool>('prepareOfflineTranslation');
      await sherpa.initBindingsAsync();
      _offlineRecognizer?.free();
      _offlineStream?.free();
      final model = sherpa.OnlineModelConfig(
        transducer: sherpa.OnlineTransducerModelConfig(
          encoder: encoder.path, decoder: decoder.path, joiner: joiner.path,
        ),
        tokens: tokens.path,
        modelType: 'zipformer2',
        numThreads: 2,
        debug: false,
      );
      _offlineRecognizer = sherpa.OnlineRecognizer(
        sherpa.OnlineRecognizerConfig(
          model: model,
          enableEndpoint: true,
          rule1MinTrailingSilence: 0.8,
          rule2MinTrailingSilence: 0.5,
        ),
      );
      _offlineStream = _offlineRecognizer!.createStream();
      _offlineReady = true;
      setState(() => _offlineProgress = 'جاهز للعمل بدون إنترنت');
      _message('اكتمل تجهيز الترجمة المحلية. تقدر تستخدمها بدون إنترنت.');
    } catch (e) {
      _offlineReady = false;
      setState(() { _offlineProgress = 'فشل تجهيز الوضع المحلي'; _lastError = '$e'; });
    } finally {
      if (mounted) setState(() => _offlinePreparing = false);
    }
  }

  Future<String> _translateOfflineText(String text) async {
    final result = await _offlineMethods.invokeMethod<String>('translateOfflineText', {'text': text});
    return (result ?? '').trim();
  }

  Future<void> _processOfflineAudioChunk(Uint8List pcm) async {
    final recognizer = _offlineRecognizer;
    final stream = _offlineStream;
    if (!_offlineReady || recognizer == null || stream == null || pcm.length < 2 || _offlineChunkBusy) return;
    _offlineChunkBusy = true;
    try {
      final data = ByteData.sublistView(pcm);
      final samples = Float32List(pcm.length ~/ 2);
      for (var i = 0; i < samples.length; i++) {
        samples[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
      }
      stream.acceptWaveform(samples: samples, sampleRate: 16000);
      while (recognizer.isReady(stream)) { recognizer.decode(stream); }
      final text = recognizer.getResult(stream).text.trim();
      if (recognizer.isEndpoint(stream)) {
        recognizer.reset(stream);
        if (text.isEmpty || text == _lastOfflineHypothesis) return;
        _lastOfflineHypothesis = text;
        if (!mounted) return;
        setState(() { _recognized = text; _busy = true; });
        final started = DateTime.now();
        try {
          final translated = await _translateOfflineText(text);
          if (translated.isNotEmpty && mounted) {
            setState(() {
              _translated = _translated.isEmpty ? translated : '$_translated\n$translated';
              _translatedChunks++;
              _translatedChars += translated.length;
              _lastLatencyMs = DateTime.now().difference(started).inMilliseconds;
              _latencyTotalMs += _lastLatencyMs;
            });
            _updateOverlay();
          }
        } catch (e) {
          if (mounted) setState(() => _lastError = 'الترجمة المحلية: $e');
        } finally {
          if (mounted) setState(() => _busy = false);
        }
      } else if (text.isNotEmpty && mounted) {
        setState(() => _recognized = text);
      }
    } catch (e) {
      if (mounted) setState(() => _lastError = 'التعرف المحلي على الكلام: $e');
    } finally {
      _offlineChunkBusy = false;
    }
  }

  Future<void> _startSystemAudio() async {
    if (_translationEngine == 'Offline Local') {
      if (!_offlineReady) { _message('جهّز النماذج المحلية من الإعدادات أولاً مع اتصال إنترنت لمرة واحدة.'); return; }
      if (_mode == 'اللهجة العراقية') { _message('الوضع المحلي يدعم العربية الفصحى؛ اللهجة العراقية متاحة عبر Gemini Online.'); return; }
    } else if (_keyController.text.trim().isEmpty) {
      _message('أضف مفتاح Gemini API من الإعدادات أولاً.');
      return;
    }
    try {
      _lastOfflineHypothesis = '';
      if (_offlineReady && _offlineRecognizer != null && _offlineStream != null) { _offlineRecognizer!.reset(_offlineStream!); }
      setState(() { _lastError = ''; _recognized = ''; _translated = ''; _status = 'بانتظار موافقة أندرويد'; });
      final started = await _audioMethods.invokeMethod<bool>('startCapture', {'source': _captureSource == 'الميكروفون' ? 'microphone' : 'system'}) ?? false;
      if (!started) {
        setState(() => _status = 'تعذر بدء التقاط صوت النظام');
        return;
      }
      await _audioSubscription?.cancel();
      _audioSubscription = _audioEvents.receiveBroadcastStream().listen(
        (event) {
          if (event is Uint8List) {
            _processAudioChunk(event);
          } else if (event is List<int>) {
            _processAudioChunk(Uint8List.fromList(event));
          }
        },
        onError: (e) {
          if (mounted) setState(() { _lastError = 'خطأ بالتقاط صوت النظام: $e'; _listening = false; _status = 'توقف الالتقاط'; });
        },
      );
      if (mounted) {
        setState(() { _listening = true; _status = _captureSource == 'الميكروفون' ? 'يلتقط صوت الميكروفون' : 'يلتقط صوت النظام'; _elapsedSeconds = 0; _translatedChunks = 0; _translatedChars = 0; _lastLatencyMs = 0; _latencyTotalMs = 0; });
        _sessionTimer?.cancel();
        _sessionTimer = Timer.periodic(const Duration(seconds: 1), (_) {
          if (mounted && _listening) {
            setState(() => _elapsedSeconds++);
            _updateOverlay();
          }
        });
        _tryShowOverlayIfAllowed();
      }
    } on PlatformException catch (e) {
      if (mounted) setState(() { _lastError = e.message ?? e.code; _status = 'تعذر الالتقاط'; });
    } catch (e) {
      if (mounted) setState(() { _lastError = '$e'; _status = 'تعذر الالتقاط'; });
    }
  }

  Future<void> _stopSystemAudio() async {
    try {
      await _audioMethods.invokeMethod<void>('stopCapture');
    } catch (_) {}
    await _audioSubscription?.cancel();
    _audioSubscription = null;
    _sessionTimer?.cancel();
    if (mounted) setState(() { _listening = false; _status = 'متوقف'; });
    try { await _audioMethods.invokeMethod<void>('updateOverlay', {'text': _translated.isEmpty ? 'تم إيقاف الالتقاط' : _translated, 'stats': _sessionStats, 'fontSize': _overlayFontSize, 'opacity': _overlayOpacity, 'width': _overlayWidth, 'showStats': _showOverlayStats}); } catch (_) {}
  }

  Uint8List _wav(Uint8List pcm) {
    const sampleRate = 16000, channels = 1, bits = 16;
    final byteRate = sampleRate * channels * bits ~/ 8;
    final header = ByteData(44);
    void putText(int offset, String value) {
      for (var i = 0; i < value.length; i++) {
        header.setUint8(offset + i, value.codeUnitAt(i));
      }
    }
    putText(0, 'RIFF');
    header.setUint32(4, pcm.length + 36, Endian.little);
    putText(8, 'WAVE');
    putText(12, 'fmt ');
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, channels, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, byteRate, Endian.little);
    header.setUint16(32, channels * bits ~/ 8, Endian.little);
    header.setUint16(34, bits, Endian.little);
    putText(36, 'data');
    header.setUint32(40, pcm.length, Endian.little);
    return Uint8List.fromList([...header.buffer.asUint8List(), ...pcm]);
  }

  Future<void> _processAudioChunk(Uint8List pcm) async {
    if (pcm.isEmpty || !mounted) return;
    if (_translationEngine == 'Offline Local') { await _processOfflineAudioChunk(pcm); return; }
    if (_requestInProgress) return;
    _requestInProgress = true;
    final requestStarted = DateTime.now();
    setState(() => _busy = true);
    try {
      final key = _keyController.text.trim();
      final audio = base64Encode(_wav(pcm));
      final style = _mode == 'اللهجة العراقية'
          ? 'Translate into natural everyday Iraqi Arabic dialect.'
          : 'Translate into accurate Modern Standard Arabic (الفصحى).';
      final uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:generateContent?key=${Uri.encodeQueryComponent(key)}');
      final response = await http.post(uri,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'contents': [{
            'parts': [
              {'text': 'Listen to this audio segment. Transcribe the audible English speech and translate it into Arabic. $style Return only the Arabic translation. If no intelligible speech is present, return an empty response.'},
              {'inline_data': {'mime_type': 'audio/wav', 'data': audio}}
            ]
          }],
          'generationConfig': {'temperature': 0.2}
        })).timeout(const Duration(seconds: 35));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        String detail = 'لم يتمكن Gemini من معالجة الطلب.';
        try {
          final errorJson = jsonDecode(response.body) as Map<String, dynamic>;
          detail = errorJson['error']?['message']?.toString() ?? detail;
        } catch (_) {}
        throw Exception('Gemini ${response.statusCode}: $detail');
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final candidates = data['candidates'] as List?;
      final parts = candidates?.first['content']?['parts'] as List?;
      final result = parts?.map((e) => e['text'] ?? '').join().trim() ?? '';
      if (result.isNotEmpty && mounted) {
        setState(() {
          _recognized = '${_captureSource == 'الميكروفون' ? 'الميكروفون' : 'صوت النظام'} — مقطع صوتي جديد';
          _translated = _translated.isEmpty ? result : '$_translated\n$result';
          _translatedChunks++;
          _translatedChars += result.length;
          _lastLatencyMs = DateTime.now().difference(requestStarted).inMilliseconds;
          _latencyTotalMs += _lastLatencyMs;
        });
        _updateOverlay();
      }
    } on TimeoutException {
      if (mounted) setState(() => _lastError = 'تأخر اتصال الترجمة. سيستمر التقاط الصوت.');
    } catch (e) {
      if (mounted) setState(() => _lastError = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      _requestInProgress = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  String _formatDuration(int seconds) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final sec = seconds % 60;
    return h > 0 ? '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}' : '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  int get _wordCount => _translated.trim().isEmpty ? 0 : _translated.trim().split(RegExp(r'\s+')).length;
  String get _sessionStats => 'المدة ${_formatDuration(_elapsedSeconds)} • $_translatedChunks مقطع • $_wordCount كلمة';

  Future<void> _tryShowOverlayIfAllowed() async {
    try {
      final allowed = await _audioMethods.invokeMethod<bool>('hasOverlayPermission') ?? false;
      if (allowed) {
        await _audioMethods.invokeMethod<void>('showOverlay', {'text': _translated.isEmpty ? 'بانتظار الترجمة…' : _translated, 'stats': _sessionStats, 'fontSize': _overlayFontSize, 'opacity': _overlayOpacity, 'width': _overlayWidth, 'showStats': _showOverlayStats});
        if (mounted) setState(() => _overlayVisible = true);
      }
    } catch (_) {}
  }

  Future<void> _toggleOverlay() async {
    try {
      final allowed = await _audioMethods.invokeMethod<bool>('hasOverlayPermission') ?? false;
      if (!allowed) {
        await _audioMethods.invokeMethod<void>('requestOverlayPermission');
        _message('فعّل السماح بالظهور فوق التطبيقات، ثم ارجع واضغط الزر مرة ثانية.');
        return;
      }
      if (_overlayVisible) {
        await _audioMethods.invokeMethod<void>('hideOverlay');
        if (mounted) setState(() => _overlayVisible = false);
      } else {
        await _audioMethods.invokeMethod<void>('showOverlay', {'text': _translated.isEmpty ? 'بانتظار الترجمة…' : _translated, 'stats': _sessionStats, 'fontSize': _overlayFontSize, 'opacity': _overlayOpacity, 'width': _overlayWidth, 'showStats': _showOverlayStats});
        if (mounted) setState(() => _overlayVisible = true);
      }
    } on PlatformException catch (e) { _message(e.message ?? 'تعذر تشغيل النافذة العائمة'); }
  }

  Future<void> _updateOverlay() async {
    if (!_overlayVisible) return;
    try { await _audioMethods.invokeMethod<void>('updateOverlay', {'text': _translated, 'stats': _sessionStats, 'fontSize': _overlayFontSize, 'opacity': _overlayOpacity, 'width': _overlayWidth, 'showStats': _showOverlayStats}); } catch (_) {}
  }

  Future<void> _translateManual(String text) async {
    if (_translationEngine == 'Offline Local') {
      if (!_offlineReady) { _message('جهّز النماذج المحلية من الإعدادات أولاً.'); return; }
      setState(() => _busy = true);
      try {
        final result = await _translateOfflineText(text);
        if (mounted) setState(() { _translated = result; _translatedChars = result.length; });
      } catch (e) { if (mounted) setState(() => _lastError = '$e'); }
      finally { if (mounted) setState(() => _busy = false); }
      return;
    }
    if (_keyController.text.trim().isEmpty) {
      _message('أضف مفتاح Gemini API من الإعدادات أولاً.');
      return;
    }
    setState(() => _busy = true);
    try {
      final style = _mode == 'اللهجة العراقية' ? 'Iraqi Arabic dialect' : 'Modern Standard Arabic';
      final uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:generateContent?key=${Uri.encodeQueryComponent(_keyController.text.trim())}');
      final response = await http.post(uri, headers: {'Content-Type': 'application/json'}, body: jsonEncode({
        'contents': [{'parts': [{'text': 'Translate this English text into $style. Return only the translation:\n$text'}]}],
        'generationConfig': {'temperature': 0.2}
      })).timeout(const Duration(seconds: 25));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        String detail = 'تعذر إكمال الترجمة.';
        try {
          final errorJson = jsonDecode(response.body) as Map<String, dynamic>;
          detail = errorJson['error']?['message']?.toString() ?? detail;
        } catch (_) {}
        throw Exception('Gemini ${response.statusCode}: $detail');
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final parts = (data['candidates'] as List).first['content']['parts'] as List;
      final result = parts.map((e) => e['text'] ?? '').join().trim();
      if (mounted) setState(() { _translated = result; _translatedChars = result.length; });
    } catch (e) {
      if (mounted) setState(() => _lastError = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _message(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s), behavior: SnackBarBehavior.floating));

  @override
  void dispose() {
    _audioSubscription?.cancel();
    _sessionTimer?.cancel();
    _offlineStream?.free();
    _offlineRecognizer?.free();
    _audioMethods.invokeMethod<void>('hideOverlay');
    _audioMethods.invokeMethod<void>('stopCapture');
    _keyController.dispose();
    _inputController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      appBar: AppBar(
        backgroundColor: navy,
        title: const Row(children: [
          Icon(Icons.graphic_eq_rounded, color: teal, size: 27),
          SizedBox(width: 9),
          Text('ALAD PRO', style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1)),
        ]),
        actions: [IconButton(onPressed: _openSettings, icon: const Icon(Icons.tune_rounded), tooltip: 'الإعدادات')],
      ),
      body: SafeArea(child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 24),
        children: [
          _header(),
          const SizedBox(height: 18),
          _languagePanel(),
          const SizedBox(height: 14),
          _listenPanel(),
          const SizedBox(height: 14),
          _statsPanel(),
          const SizedBox(height: 14),
          _translationPanel(),
          const SizedBox(height: 14),
          _manualPanel(),
          if (_lastError.isNotEmpty) ...[
            const SizedBox(height: 12),
            _errorPanel(_lastError),
          ],
          const SizedBox(height: 14),
          Center(child: Text(_translationEngine == 'Offline Local' ? 'وضع محلي: يعمل بعد تنزيل النماذج مرة واحدة • العربية الفصحى' : 'مصدر الالتقاط: $_captureSource • Gemini يحتاج إنترنت ومفتاح API', style: TextStyle(color: Colors.white38, fontSize: 11), textAlign: TextAlign.center)),
        ],
      )),
    ),
  );

  Widget _header() => Container(
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      gradient: const LinearGradient(colors: [Color(0xFF183A4A), Color(0xFF202B43)], begin: Alignment.topRight, end: Alignment.bottomLeft),
      borderRadius: BorderRadius.circular(22),
      border: Border.all(color: teal.withOpacity(.22)),
    ),
    child: Row(children: [
      Container(width: 48, height: 48, decoration: BoxDecoration(color: teal.withOpacity(.13), borderRadius: BorderRadius.circular(15)), child: const Icon(Icons.graphic_eq_rounded, color: teal, size: 27)),
      const SizedBox(width: 13),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('ترجمة صوت النظام مباشرة', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(_status, style: const TextStyle(color: teal, fontSize: 12)),
      ])),
      Container(width: 9, height: 9, decoration: BoxDecoration(color: _listening ? Colors.greenAccent : Colors.white24, shape: BoxShape.circle)),
    ]),
  );

  Widget _languagePanel() => _panel(
    title: 'اللغات والترجمة',
    icon: Icons.language_rounded,
    child: Column(children: [
      Row(children: [
        Expanded(child: _languageTile('من', 'صوت التطبيقات', Icons.speaker_rounded)),
        const Padding(padding: EdgeInsets.symmetric(horizontal: 9), child: Icon(Icons.arrow_back_rounded, color: teal)),
        Expanded(child: _languageTile('إلى', _mode, Icons.translate_rounded)),
      ]),
      const SizedBox(height: 13),
      Row(children: [
        const Text('صيغة العربية', style: TextStyle(color: Colors.white70)),
        const Spacer(),
        _choiceChip('الفصحى', _mode == 'العربية الفصحى', () => setState(() => _mode = 'العربية الفصحى')),
        const SizedBox(width: 7),
        _choiceChip('العراقية', _mode == 'اللهجة العراقية', () => setState(() => _mode = 'اللهجة العراقية')),
      ]),
    ]),
  );

  Widget _languageTile(String label, String value, IconData icon) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(color: navy.withOpacity(.65), borderRadius: BorderRadius.circular(14)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(color: Colors.white38, fontSize: 11)),
      const SizedBox(height: 6),
      Row(children: [Icon(icon, size: 16, color: teal), const SizedBox(width: 6), Expanded(child: Text(value, style: const TextStyle(fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis))]),
    ]),
  );

  Widget _listenPanel() => _panel(
    title: 'التقاط صوت الجهاز',
    icon: Icons.speaker_group_rounded,
    child: Column(children: [
      Text(_listening ? 'يتم التقاط صوت التطبيقات المسموح بها' : 'شغّل الفيديو أو الصوت ثم ابدأ الالتقاط', style: const TextStyle(color: Colors.white70), textAlign: TextAlign.center),
      const SizedBox(height: 16),
      GestureDetector(
        onTap: _listening ? _stopSystemAudio : _startSystemAudio,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          width: 82, height: 82,
          decoration: BoxDecoration(shape: BoxShape.circle, color: _listening ? Colors.redAccent.withOpacity(.18) : teal.withOpacity(.15), border: Border.all(color: _listening ? Colors.redAccent : teal, width: 2), boxShadow: [BoxShadow(color: (_listening ? Colors.redAccent : teal).withOpacity(.12), blurRadius: 22, spreadRadius: 4)]),
          child: Icon(_listening ? Icons.stop_rounded : Icons.speaker_rounded, color: _listening ? Colors.redAccent : teal, size: 36),
        ),
      ),
      const SizedBox(height: 10),
      Text(_listening ? 'إيقاف التقاط صوت النظام' : 'بدء التقاط صوت النظام', style: const TextStyle(fontWeight: FontWeight.bold)),
      const SizedBox(height: 13),
      SizedBox(width: double.infinity, child: OutlinedButton.icon(onPressed: _toggleOverlay, icon: Icon(_overlayVisible ? Icons.picture_in_picture_alt : Icons.open_in_new_rounded), label: Text(_overlayVisible ? 'إخفاء النافذة العائمة' : 'إظهار الترجمة فوق التطبيقات'))),
      const SizedBox(height: 9),
      const Text('التقاط صوت التطبيقات لا يستخدم مسار الميكروفون. بعض التطبيقات تمنع التقاط صوتها. النافذة العائمة تحتاج إذن الظهور فوق التطبيقات.', style: TextStyle(color: Colors.white38, fontSize: 10), textAlign: TextAlign.center),
    ]),
  );

  Widget _statsPanel() => _panel(
    title: 'عدادات الجلسة',
    icon: Icons.analytics_rounded,
    child: Wrap(spacing: 9, runSpacing: 9, children: [
      _statTile('مدة الالتقاط', _formatDuration(_elapsedSeconds), Icons.timer_rounded),
      _statTile('المقاطع', '$_translatedChunks', Icons.subtitles_rounded),
      _statTile('الكلمات', '$_wordCount', Icons.text_fields_rounded),
      _statTile('الأحرف', '$_translatedChars', Icons.notes_rounded),
      _statTile('آخر ترجمة', '${(_lastLatencyMs / 1000).toStringAsFixed(1)} ث', Icons.speed_rounded),
      _statTile('متوسط السرعة', _translatedChunks == 0 ? '—' : '${(_latencyTotalMs / _translatedChunks / 1000).toStringAsFixed(1)} ث', Icons.query_stats_rounded),
      SizedBox(width: MediaQuery.of(context).size.width - 86, child: TextButton.icon(
        onPressed: () {
          setState(() {
            _elapsedSeconds = 0;
            _translatedChunks = 0;
            _translatedChars = 0;
            _lastLatencyMs = 0;
            _latencyTotalMs = 0;
          });
          _updateOverlay();
          _message('تم تصفير العدادات');
        },
        icon: const Icon(Icons.restart_alt_rounded),
        label: const Text('تصفير العدادات'),
      )),
    ]),
  );

  Widget _statTile(String label, String value, IconData icon) => Container(
    width: (MediaQuery.of(context).size.width - 86) / 3,
    padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 7),
    decoration: BoxDecoration(color: navy, borderRadius: BorderRadius.circular(13)),
    child: Column(children: [
      Icon(icon, color: teal, size: 19),
      const SizedBox(height: 7),
      Text(value, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
      const SizedBox(height: 4),
      Text(label, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white54, fontSize: 10)),
    ]),
  );

  Widget _translationPanel() => _panel(
    title: 'الترجمة',
    icon: Icons.subtitles_rounded,
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const Text('المصدر', style: TextStyle(color: Colors.white54, fontSize: 12)),
      const SizedBox(height: 6),
      Text(_recognized.isEmpty ? 'بانتظار صوت التطبيقات...' : _recognized, style: const TextStyle(fontSize: 14, height: 1.5)),
      const Divider(height: 24, color: Colors.white12),
      Row(children: [const Text('الترجمة العربية', style: TextStyle(color: teal, fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), if (_busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))]),
      const SizedBox(height: 7),
      SelectableText(_translated.isEmpty ? 'ستظهر الترجمة هنا...' : _translated, style: const TextStyle(fontSize: 17, height: 1.7)),
      if (_translated.isNotEmpty) Align(alignment: Alignment.centerLeft, child: IconButton(onPressed: () async { await Clipboard.setData(ClipboardData(text: _translated)); _message('تم نسخ الترجمة'); }, icon: const Icon(Icons.copy_rounded, size: 19))),
    ]),
  );

  Widget _manualPanel() => _panel(
    title: 'ترجمة نص يدوي',
    icon: Icons.edit_note_rounded,
    child: Column(children: [
      TextField(controller: _inputController, minLines: 2, maxLines: 4, textDirection: TextDirection.ltr, decoration: InputDecoration(hintText: 'اكتب نصاً باللغة الإنجليزية...', filled: true, fillColor: navy, border: OutlineInputBorder(borderRadius: BorderRadius.circular(13), borderSide: BorderSide.none))),
      const SizedBox(height: 10),
      SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: _busy ? null : () { if (_inputController.text.trim().isNotEmpty) _translateManual(_inputController.text.trim()); }, icon: const Icon(Icons.translate), label: const Text('ترجمة النص'))),
    ]),
  );

  Widget _errorPanel(String error) => Container(padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.red.withOpacity(.10), borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.redAccent.withOpacity(.3))), child: Row(children: [const Icon(Icons.info_outline, color: Colors.redAccent), const SizedBox(width: 9), Expanded(child: Text(error, style: const TextStyle(color: Colors.white70, fontSize: 12)))]));

  Widget _panel({required String title, required IconData icon, required Widget child}) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(19), border: Border.all(color: Colors.white.withOpacity(.045))),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [Icon(icon, color: teal, size: 19), const SizedBox(width: 8), Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15))]),
      const SizedBox(height: 15), child,
    ]),
  );

  Widget _choiceChip(String text, bool selected, VoidCallback tap) => InkWell(
    onTap: () { tap(); _saveSettings(); },
    borderRadius: BorderRadius.circular(30),
    child: Container(padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8), decoration: BoxDecoration(color: selected ? teal.withOpacity(.16) : navy, borderRadius: BorderRadius.circular(30), border: Border.all(color: selected ? teal : Colors.white12)), child: Text(text, style: TextStyle(color: selected ? teal : Colors.white70, fontSize: 12, fontWeight: FontWeight.w600))),
  );

  void _openSettings() {
    showModalBottomSheet(context: context, isScrollControlled: true, backgroundColor: panel, builder: (ctx) => Directionality(
      textDirection: TextDirection.rtl,
      child: StatefulBuilder(builder: (ctx, refresh) => Padding(
        padding: EdgeInsets.fromLTRB(20, 18, 20, MediaQuery.of(ctx).viewInsets.bottom + 24),
        child: SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          const Text('الإعدادات المتقدمة', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
          const SizedBox(height: 18),
          const Text('محرك الترجمة'),
          const SizedBox(height: 7),
          DropdownButtonFormField<String>(value: _translationEngine, items: const [
            DropdownMenuItem(value: 'Gemini Online', child: Text('Gemini Online — يحتاج إنترنت')),
            DropdownMenuItem(value: 'Offline Local', child: Text('Offline Local — يعمل بدون إنترنت بعد التجهيز')),
          ], onChanged: (v) { if (v != null) { setState(() => _translationEngine = v); refresh(() {}); } }),
          const SizedBox(height: 10),
          Container(padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: navy, borderRadius: BorderRadius.circular(12)), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(_offlineReady ? 'النماذج المحلية جاهزة ✓' : (_offlineProgress.isEmpty ? 'النماذج المحلية غير مجهزة' : _offlineProgress), style: TextStyle(color: _offlineReady ? teal : Colors.white70, fontSize: 12)),
            const SizedBox(height: 8),
            FilledButton.tonalIcon(onPressed: _offlinePreparing ? null : () async { await _prepareOfflineModels(); refresh(() {}); }, icon: _offlinePreparing ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.download_rounded), label: Text(_offlinePreparing ? 'جارٍ تجهيز النماذج…' : 'تنزيل وتجهيز نماذج العمل بدون إنترنت')),
            const SizedBox(height: 5),
            const Text('يحتاج إنترنت مرة واحدة لتنزيل نموذج Zipformer وحزمة ترجمة Google. بعد اكتمالهما، يعمل التعرف والترجمة محلياً. وضع Offline يترجم إلى الفصحى؛ العراقية تحتاج Gemini.', style: TextStyle(color: Colors.white54, fontSize: 10, height: 1.5)),
          ])),
          const SizedBox(height: 12),
          const Text('مصدر الصوت'),
          const SizedBox(height: 7),
          DropdownButtonFormField<String>(
            value: _captureSource,
            items: const [
              DropdownMenuItem(value: 'صوت النظام', child: Text('صوت النظام من التطبيقات')),
              DropdownMenuItem(value: 'الميكروفون', child: Text('الميكروفون')),
            ],
            onChanged: (v) {
              if (v == null) return;
              if (_listening) {
                _message('أوقف الجلسة أولاً؛ مصدر الصوت الجديد يطبق عند بدء الجلسة التالية.');
                return;
              }
              setState(() => _captureSource = v);
              refresh(() {});
            },
          ),
          const SizedBox(height: 18),
          const Text('تخصيص النافذة العائمة', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 10),
          Row(children: [const Expanded(child: Text('حجم الخط')), Text('${_overlayFontSize.round()}')]),
          Slider(value: _overlayFontSize, min: 12, max: 30, divisions: 18, onChanged: (v) { setState(() => _overlayFontSize = v); refresh(() {}); }),
          Row(children: [const Expanded(child: Text('شفافية الخلفية')), Text('${(_overlayOpacity * 100).round()}%')]),
          Slider(value: _overlayOpacity, min: 0.25, max: 1, divisions: 15, onChanged: (v) { setState(() => _overlayOpacity = v); refresh(() {}); }),
          Row(children: [const Expanded(child: Text('عرض النافذة')), Text('${_overlayWidth.round()} px')]),
          Slider(value: _overlayWidth, min: 240, max: 380, divisions: 14, onChanged: (v) { setState(() => _overlayWidth = v); refresh(() {}); }),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('إظهار عدادات النافذة'),
            value: _showOverlayStats,
            onChanged: (v) { setState(() => _showOverlayStats = v); refresh(() {}); },
          ),
          const SizedBox(height: 10),
          const Text('مفتاح Gemini API'),
          const SizedBox(height: 7),
          TextField(controller: _keyController, obscureText: !_showKey, decoration: InputDecoration(hintText: 'ألصق مفتاح API هنا', suffixIcon: IconButton(onPressed: () { setState(() => _showKey = !_showKey); refresh(() {}); }, icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility)))),
          const SizedBox(height: 10),
          const Text('صوت النظام يحتاج موافقة نافذة أندرويد وقد تمنع بعض التطبيقات التقاط صوتها. وضع الميكروفون يسجل الصوت المحيط ويحتاج إذن الميكروفون.', style: TextStyle(color: Colors.orangeAccent, fontSize: 11, height: 1.5)),
          const SizedBox(height: 18),
          FilledButton(onPressed: () async { await _saveSettings(); await _updateOverlay(); if (ctx.mounted) Navigator.pop(ctx); _message('تم حفظ الإعدادات'); }, child: const Text('حفظ الإعدادات')),
        ])),
      )),
    ));
  }
}
