import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SmartVoiceReaderApp());
}

class SmartVoiceReaderApp extends StatelessWidget {
  const SmartVoiceReaderApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Smart Voice Reader',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
       useMaterial3: true,
       colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF087F8C), surface: const Color(0xFFF7FAFA)),
       scaffoldBackgroundColor: const Color(0xFFF4F7F8),
       appBarTheme: const AppBarTheme(backgroundColor: Color(0xFFF4F7F8), surfaceTintColor: Colors.transparent, elevation: 0, centerTitle: false),
       cardTheme: CardThemeData(color: Colors.white, elevation: 1.5, shadowColor: const Color(0x180B6470), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
       inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: Colors.white, border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none), contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14)),
     ),
    home: const LibraryPage(),
  );
}

class ReaderDocument {
  const ReaderDocument(this.name, this.path, this.extension, this.addedAt);
  final String name, path, extension;
  final DateTime addedAt;
  Map<String, Object?> toJson() => {'name': name, 'path': path, 'extension': extension, 'addedAt': addedAt.toIso8601String()};
  factory ReaderDocument.fromJson(Map<String, dynamic> j) => ReaderDocument(j['name'] as String? ?? 'Document', j['path'] as String? ?? '', j['extension'] as String? ?? '', DateTime.tryParse(j['addedAt'] as String? ?? '') ?? DateTime.now());
}

class DocumentLibrary {
  static const key = 'smart_voice_reader.library.v1';
  Future<List<ReaderDocument>> load() async {
    final p = await SharedPreferences.getInstance();
    return (p.getStringList(key) ?? <String>[])
      .map((s) => ReaderDocument.fromJson(jsonDecode(s) as Map<String, dynamic>))
      .where((d) => File(d.path).existsSync()).toList();
  }
  Future<void> save(List<ReaderDocument> docs) async {
    final p = await SharedPreferences.getInstance();
    await p.setStringList(key, docs.map((d) => jsonEncode(d.toJson())).toList());
  }
}

class ImportedText {
  const ImportedText(this.text, {this.warning});
  final String text;
  final String? warning;
}

class DocumentImporter {
  static Future<ImportedText> extract(ReaderDocument item, {String? password}) async {
    switch (item.extension.toLowerCase()) {
      case 'txt':
        return ImportedText(utf8.decode(await File(item.path).readAsBytes(), allowMalformed: true).trim());
      case 'pdf':
        await pdfrxFlutterInitialize();
        final pdf = await PdfDocument.openFile(item.path, passwordProvider: password == null ? null : createSimplePasswordProvider(password));
        try {
          final pages = <String>[];
          for (final page in pdf.pages) {
            final raw = await page.loadText();
            final text = raw?.fullText.trim() ?? '';
            if (text.isNotEmpty) pages.add(text);
            // Yield between pages so long documents do not monopolize frames.
            await Future<void>.delayed(Duration.zero);
          }
          final text = pages.join('\n\n');
          return ImportedText(text, warning: text.isEmpty ? 'این PDF متن قابل استخراج ندارد و احتمالاً اسکن‌شده است؛ برای خواندن آن OCR لازم است.' : null);
        } finally {
          pdf.dispose();
        }
      case 'docx':
        final zip = ZipDecoder().decodeBytes(await File(item.path).readAsBytes());
        ArchiveFile? body;
        for (final f in zip.files) { if (f.name == 'word/document.xml') body = f; }
        if (body == null) throw const FormatException('متن DOCX پیدا نشد.');
        final xml = XmlDocument.parse(utf8.decode(body.readBytes()!));
        final paragraphs = <String>[];
        for (final p in xml.descendants.whereType<XmlElement>()) {
          if (p.name.local != 'p') continue;
          final line = p.descendants.whereType<XmlElement>().where((e) => e.name.local == 't').map((e) => e.innerText).join();
          if (line.trim().isNotEmpty) paragraphs.add(line.trim());
        }
        return ImportedText(paragraphs.join('\n\n'));
      case 'epub':
        final zip = ZipDecoder().decodeBytes(await File(item.path).readAsBytes());
        final files = <String, ArchiveFile>{};
        for (final f in zip.files) { if (f.isFile) files[f.name.replaceAll('\\', '/')] = f; }
        final container = files['META-INF/container.xml'];
        if (container == null) throw const FormatException('ساختار EPUB معتبر نیست.');
        final cx = XmlDocument.parse(utf8.decode(container.readBytes()!));
        String? opfPath;
        for (final e in cx.descendants.whereType<XmlElement>()) { if (e.name.local == 'rootfile') opfPath = e.getAttribute('full-path'); }
        if (opfPath == null || !files.containsKey(opfPath)) throw const FormatException('فهرست EPUB پیدا نشد.');
        final opf = XmlDocument.parse(utf8.decode(files[opfPath]!.readBytes()!));
        final manifest = <String, String>{};
        for (final e in opf.descendants.whereType<XmlElement>()) {
          if (e.name.local == 'item') {
            final id = e.getAttribute('id'), href = e.getAttribute('href');
            if (id != null && href != null) manifest[id] = href;
          }
        }
        final base = opfPath.contains('/') ? opfPath.substring(0, opfPath.lastIndexOf('/') + 1) : '';
        final chapters = <String>[];
        for (final e in opf.descendants.whereType<XmlElement>()) {
          if (e.name.local != 'itemref') continue;
          final id = e.getAttribute('idref');
          final href = id == null ? null : manifest[id];
          if (href == null) continue;
          final path = _normalise(base + href);
          final file = files[path];
          if (file == null) continue;
          final chapter = XmlDocument.parse(utf8.decode(file.readBytes()!));
          final text = chapter.descendants.whereType<XmlText>().map((n) => n.value.trim()).where((s) => s.isNotEmpty).join(' ');
          if (text.isNotEmpty) chapters.add(text);
        }
        return ImportedText(chapters.join('\n\n'));
      default:
        throw const FormatException('قالب فایل پشتیبانی نمی‌شود.');
    }
  }
  static String _normalise(String path) {
    final parts = <String>[];
    for (final p in path.split('/')) {
      if (p == '..') { if (parts.isNotEmpty) parts.removeLast(); }
      else if (p.isNotEmpty && p != '.') { parts.add(p); }
    }
    return parts.join('/');
  }
}

enum SpeechState { stopped, playing, paused, completed }

class SpeechController {
  final FlutterTts _tts = FlutterTts();
  List<String> _chunks = <String>[];
  int _index = 0;
  bool _paused = false, _stopped = false;
  SpeechState state = SpeechState.stopped;
  ValueChanged<SpeechState>? onState;
  ValueChanged<String>? onError;
  ValueChanged<int>? onChunk;
  static const String _embeddedEnginePackage = 'com.smartvoicereader.smart_voice_reader';
  bool _engineConfigured = false;
  String? activeEngine;
  String? _systemEngine;
  bool _embeddedEngineInstalled = false;

  bool _isAvailableResult(dynamic value) =>
      value == true || (value is num && value >= 0);

  Future<void> initialise() async {
    await _tts.awaitSpeakCompletion(true);
    if (!_engineConfigured) {
      try {
        final current = await _tts.getDefaultEngine as String?;
        final engines = await _tts.getEngines;
        _embeddedEngineInstalled = engines is List && engines.any((e) => e.toString() == _embeddedEnginePackage);
        final alternatives = engines is List ? engines.map((e) => e.toString()).where((e) => e != _embeddedEnginePackage && e != 'com.github.opscalehub.avacore').toList() : <String>[];
        // Keep a separate system engine for English and Arabic.
        _systemEngine = current != null && current != _embeddedEnginePackage
            ? current
            : (alternatives.isNotEmpty ? alternatives.first : null);
        activeEngine = current;
      } catch (_) {
        activeEngine = null;
      }
      _engineConfigured = true;
    }
    await _tts.setSpeechRate(0.45);
    await _tts.setVolume(1.0);
    await _tts.setPitch(1.0);
  }

  Future<bool> _switchEngine(String target) async {
    if (activeEngine == target) return true;
    try {
      await _tts.setEngine(target);
      // setEngine rebinds Android's service asynchronously. getDefaultEngine
      // can report the system preference rather than the bound service, so
      // verify the actual voice registry instead.
      for (var attempt = 0; attempt < 30; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final voices = await _tts.getVoices;
        final list = voices is List ? voices : <dynamic>[];
        final ready = target == _embeddedEnginePackage
            ? list.any((v) => v is Map && (v['name']?.toString() == 'fa-IR-parisa-local' || v['name']?.toString() == 'fa-IR-mana-local'))
            : list.isNotEmpty && !list.any((v) => v is Map && (v['name']?.toString() == 'fa-IR-parisa-local' || v['name']?.toString() == 'fa-IR-mana-local'));
        if (ready) {
          activeEngine = target;
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<bool> _prepareLocale(String locale) async {
    if (locale == 'fa-IR') {
      if (!_embeddedEngineInstalled) {
        onError?.call('موتور فارسی داخلی در دسترس نیست. برنامه را یک‌بار ببند و دوباره باز کن.');
        return false;
      }
      if (!await _switchEngine(_embeddedEnginePackage)) {
        onError?.call('اتصال به موتور گفتار داخلی برقرار نشد.');
        return false;
      }
      try {
        // Set locale first, then explicitly select the bundled neural voice.
        final localeResult = await _tts.setLanguage('fa-IR');
        if (!_isAvailableResult(localeResult) && !await languageAvailable('fa-IR')) {
          onError?.call('موتور داخلی زبان fa-IR را نپذیرفت: $localeResult');
          return false;
        }
        final voices = await _tts.getVoices;
        final prefs = await SharedPreferences.getInstance();
        final selectedVoice = prefs.getString('reader.persianVoice') ?? 'fa-IR-parisa-local';
        final hasVoice = voices is List && voices.any((v) =>
          v is Map && v['name']?.toString() == selectedVoice);
        if (!hasVoice) {
          onError?.call('صدای فارسی داخلی در فهرست صداها پیدا نشد.');
          return false;
        }
        final voiceResult = await _tts.setVoice(<String, String>{
          'name': selectedVoice,
          'locale': 'fa-IR',
        });
        // Do not call setLanguage after setVoice; Android may reset the voice.
        if (voiceResult is num && voiceResult < 0) {
          onError?.call('موتور داخلی صدای فارسی را رد کرد: $voiceResult');
          return false;
        }
        return true;
      } catch (e) {
        onError?.call('راه‌اندازی صدای فارسی داخلی ناموفق بود: $e');
        return false;
      }
    } else if (_systemEngine != null && activeEngine != _systemEngine) {
      if (!await _switchEngine(_systemEngine!)) {
        onError?.call('بازگشت به موتور اصلی گوشی برای این زبان ناموفق بود.');
        return false;
      }
    }
    try {
      final result = await _tts.setLanguage(locale);
      if (_isAvailableResult(result)) return true;
      return await languageAvailable(locale);
    } catch (_) {
      return await languageAvailable(locale);
    }
  }
  Future<void> setRate(double rate) => _tts.setSpeechRate(rate);
  Future<bool> languageAvailable(String locale) async {
    try {
      final v = await _tts.isLanguageAvailable(locale);
      return _isAvailableResult(v);
    } catch (_) { return false; }
  }
  Future<void> play(String text, String locale) async {
    await stop();
    await initialise();
    final ready = await _prepareLocale(locale);
    if (!ready) {
      onError?.call(locale == 'fa-IR'
          ? 'موتور فارسی داخلی آماده نشد. از تنظیمات، عیب‌یابی گفتار را اجرا کن.'
          : 'صدای $locale در موتور اصلی گوشی پیدا نشد. بسته زبان را در تنظیمات Text-to-Speech اندروید نصب کن.');
      return;
    }
    _chunks = splitForSpeech(text);
    _index = 0; _paused = false; _stopped = false;
    await _continue();
  }
  Future<void> _continue() async {
    while (_index < _chunks.length && !_paused && !_stopped) {
      onChunk?.call(_index);
      _setState(SpeechState.playing);
      dynamic result;
      try { result = await _tts.speak(_chunks[_index]); } catch (e) {
        result = 0;
        onError?.call('خطای پخش گفتار: $e');
      }
      var retries = 0;
      while (result != 1 && !_paused && !_stopped && retries < 2) {
        retries++;
        await Future<void>.delayed(Duration(milliseconds: 900 * retries));
        try { result = await _tts.speak(_chunks[_index]); } catch (_) { result = 0; }
      }
      if (result != 1 && !_paused && !_stopped) {
        onError?.call('موتور گفتار این بخش را نخواند. دوباره پخش را امتحان کن.');
        _stopped = true;
        break;
      }
      if (!_paused && !_stopped) _index++;
    }
    if (!_paused && !_stopped) _setState(SpeechState.completed);
  }
  Future<void> pause() async {
    if (state != SpeechState.playing) return;
    _paused = true; await _tts.stop(); _setState(SpeechState.paused);
  }
  Future<void> resume() async { if (_paused && !_stopped) { _paused = false; await _continue(); } }
  Future<void> stop() async {
    _stopped = true; _paused = false; await _tts.stop(); _index = 0; _setState(SpeechState.stopped);
  }
  void _setState(SpeechState s) { state = s; onState?.call(s); }
  Future<void> dispose() => stop();
}

List<String> splitForSpeech(String text, {int maxCharacters = 1100}) {
  final clean = text.replaceAll('\r\n', '\n').trim();
  if (clean.isEmpty) return <String>[];
  final sentences = clean.split(RegExp(r'(?<=[.!?؟۔؛])\s+|\n+')).map((s) => s.trim()).where((s) => s.isNotEmpty);
  final result = <String>[];
  var buffer = StringBuffer();
  for (final sentence in sentences) {
    if (buffer.length > 0 && buffer.length + sentence.length + 1 > maxCharacters) { result.add(buffer.toString().trim()); buffer = StringBuffer(); }
    if (sentence.length > maxCharacters) {
      for (var start = 0; start < sentence.length; start += maxCharacters) {
        final end = math.min(start + maxCharacters, sentence.length);
        final part = sentence.substring(start, end).trim();
        if (part.isNotEmpty) result.add(part);
      }
    } else {
      if (buffer.length > 0) buffer.write(' ');
      buffer.write(sentence);
    }
  }
  if (buffer.length > 0) result.add(buffer.toString().trim());
  return result;
}

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});
  @override
  State<LibraryPage> createState() => _LibraryPageState();
}
class _LibraryPageState extends State<LibraryPage> {
  final _library = DocumentLibrary();
  List<ReaderDocument> _docs = <ReaderDocument>[];
  bool _loading = true, _importing = false;
  String _query = '';
  @override
  void initState() { super.initState(); _restore(); }
  Future<void> _restore() async {
    final docs = await _library.load();
    if (!mounted) return;
    setState(() { _docs = docs; _loading = false; });
    // Android may recreate the activity while the system file picker is open.
    // Recover the selected file instead of losing the import operation.
    await _recoverLostImport();
  }
  void _message(String s) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s), duration: const Duration(seconds: 5)));
  }
  Future<int> _copyPickedFiles(List<PlatformFile> files) async {
    final dir = await getApplicationDocumentsDirectory();
    final added = <ReaderDocument>[];
    final problems = <String>[];
    for (final f in files) {
      try {
        final ext = (f.extension ?? '').toLowerCase();
        if (!<String>{'pdf','epub','txt','docx'}.contains(ext)) {
          problems.add(f.name + ': قالب پشتیبانی نمی‌شود');
          continue;
        }
        final sourcePath = f.path;
        if (sourcePath == null) {
          problems.add(f.name + ': مسیر فایل در دسترس نیست');
          continue;
        }
        final source = File(sourcePath);
        if (!await source.exists()) {
          problems.add(f.name + ': فایل موقت پیدا نشد');
          continue;
        }
        final length = await source.length();
        if (length <= 0) {
          problems.add(f.name + ': فایل خالی است');
          continue;
        }
        if (length > 500 * 1024 * 1024) {
          problems.add(f.name + ': حجم فایل بیشتر از ۵۰۰ مگابایت است');
          continue;
        }
        final safeName = f.name.replaceAll(RegExp(r'[^\\w.\\- ]'), '_');
        final destination = File('${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$safeName');
        // Stream the copy so large books are not loaded into RAM.
        await source.openRead().pipe(destination.openWrite());
        if (!await destination.exists() || await destination.length() != length) {
          try { await destination.delete(); } catch (_) {}
          problems.add(f.name + ': کپی فایل کامل نشد');
          continue;
        }
        added.add(ReaderDocument(f.name, destination.path, ext, DateTime.now()));
      } catch (e) {
        problems.add(f.name + ': $e');
      }
    }
    if (added.isNotEmpty && mounted) {
      final next = <ReaderDocument>[...added, ..._docs];
      await _library.save(next);
      if (!mounted) return added.length;
      setState(() => _docs = next);
    }
    if (problems.isNotEmpty) _message('برخی فایل‌ها وارد نشدند: ' + problems.take(2).join('؛ '));
    return added.length;
  }
  Future<void> _recoverLostImport() async {
    try {
      final lost = await FilePicker.platform.retrieveLostData();
      if (lost.isEmpty || lost.files == null || lost.files!.isEmpty || !mounted) return;
      setState(() => _importing = true);
      final count = await _copyPickedFiles(lost.files!);
      if (count > 0) _message('$count فایل بازیابی و اضافه شد.');
    } catch (_) {
      // A missing lost-data result is harmless; normal import remains available.
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }
  Future<void> _import() async {
    if (_importing) return;
    setState(() => _importing = true);
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['pdf','epub','txt','docx'],
        allowMultiple: true,
        withData: false,
        lockParentWindow: true,
      );
      if (picked == null || !mounted) return;
      final count = await _copyPickedFiles(picked.files);
      if (count > 0) _message('$count فایل با موفقیت اضافه شد.');
      else if (picked.files.isNotEmpty) _message('هیچ فایلی وارد نشد؛ قالب یا دسترسی فایل را بررسی کن.');
    } catch (e) {
      _message('واردکردن فایل با خطا روبه‌رو شد: $e');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }
  Future<void> _delete(ReaderDocument d) async {
    setState(() => _docs.remove(d)); await _library.save(_docs);
    try { await File(d.path).delete(); } catch (_) {}
  }
  Future<void> _open(ReaderDocument d) async {
    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => ReaderPage(document: d)));
  }
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      appBar: AppBar(
        title: const Row(children: <Widget>[Icon(Icons.graphic_eq, color: Color(0xFF087F8C)), SizedBox(width: 9), Text('Smart Voice Reader', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 19))]),
        actions: <Widget>[IconButton(tooltip: 'تنظیمات', icon: const Icon(Icons.settings), onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const ReaderSettingsPage())))],
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: <Widget>[
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(gradient: const LinearGradient(colors: <Color>[Color(0xFF0B6470),Color(0xFF123F55)]), borderRadius: BorderRadius.circular(22)),
          child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: <Widget>[
            Icon(Icons.menu_book, color: Colors.white, size: 34), SizedBox(height: 12),
            Text('کتاب‌هایت را بشنو', style: TextStyle(color: Colors.white, fontSize: 23, fontWeight: FontWeight.bold)),
            SizedBox(height: 7), Text('فایل را وارد کن، زبان گفتار را انتخاب کن و مطالعه صوتی را آغاز کن.', style: TextStyle(color: Colors.white70, height: 1.6)),
            SizedBox(height: 10), Text('فارسی  •  العربية  •  English', textDirection: TextDirection.ltr, style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
          ]),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(onPressed: _importing ? null : _import, icon: _importing ? const SizedBox(width: 18,height: 18,child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.upload_file), label: Text(_importing ? 'در حال وارد کردن...' : 'افزودن کتاب یا فایل'), style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54))),
        const SizedBox(height: 18),
        TextField(
          textDirection: TextDirection.rtl,
          onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
          decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'جست‌وجو در کتابخانه'),
        ),
        const SizedBox(height: 22),
        Row(children: <Widget>[const Expanded(child: Text('کتابخانه من', style: TextStyle(fontSize: 20,fontWeight: FontWeight.w800))), Text(_docs.length.toString() + ' فایل', style: const TextStyle(color: Colors.black54))]),
        const SizedBox(height: 10),
        if (_loading) const Center(child: Padding(padding: EdgeInsets.all(28), child: CircularProgressIndicator()))
        else if (_docs.isEmpty) const Card(child: Padding(padding: EdgeInsets.all(24), child: Column(children: <Widget>[Icon(Icons.library_books_outlined,size:42,color:Colors.black38),SizedBox(height:10),Text('هنوز فایلی اضافه نکرده‌ای'),SizedBox(height:6),Text('PDF، EPUB، TXT یا DOCX را از دکمه بالا انتخاب کن.',textAlign:TextAlign.center)])))
        else if (_docs.where((d) => d.name.toLowerCase().contains(_query)).isEmpty) const Card(child: Padding(padding: EdgeInsets.all(20), child: Text('فایلی با این نام پیدا نشد.', textAlign: TextAlign.center)))
        else ..._docs.where((d) => d.name.toLowerCase().contains(_query)).map((d) => Card(child: ListTile(
          onTap: () => _open(d),
          leading: CircleAvatar(backgroundColor: const Color(0xFFE4F1F2), child: Icon(d.extension == 'pdf' ? Icons.picture_as_pdf : d.extension == 'epub' ? Icons.menu_book : Icons.description, color: const Color(0xFF087F8C))),
          title: Text(d.name,maxLines:2,overflow:TextOverflow.ellipsis), subtitle: Text(d.extension.toUpperCase()),
          trailing: PopupMenuButton<String>(onSelected: (v) { if (v == 'delete') _delete(d); }, itemBuilder: (_) => const <PopupMenuEntry<String>>[PopupMenuItem(value:'delete',child:Text('حذف فایل'))]),
        ))),
        const SizedBox(height: 12),
        Container(
           padding: const EdgeInsets.all(14),
           decoration: BoxDecoration(color: const Color(0xFFE6F2F3), borderRadius: BorderRadius.circular(18)),
           child: const Row(children: <Widget>[
             Icon(Icons.offline_bolt, color: Color(0xFF087F8C)),
             SizedBox(width: 10),
             Expanded(child: Text('موتور فارسی هوشمند داخل برنامه قرار دارد و برای خواندن فارسی به اینترنت یا موتور گوشی نیاز ندارد.', style: TextStyle(color: Color(0xFF28565B), fontSize: 12, height: 1.6))),
           ]),
         ),
      ]),
    ),
  );
}

class ReaderSettingsPage extends StatefulWidget {
  const ReaderSettingsPage({super.key});
  @override
  State<ReaderSettingsPage> createState() => _ReaderSettingsPageState();
}

class _ReaderSettingsPageState extends State<ReaderSettingsPage> {
  String _locale = 'fa-IR';
  double _rate = 0.45;
  double _fontSize = 18;
  String _persianVoice = 'fa-IR-parisa-local';
  bool _busy = false;
  String _diagnostic = '';
  @override
  void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _locale = p.getString('reader.defaultLocale') ?? 'fa-IR';
      _rate = p.getDouble('reader.rate') ?? 0.45;
      _fontSize = p.getDouble('reader.fontSize') ?? 18;
      _persianVoice = p.getString('reader.persianVoice') ?? 'fa-IR-parisa-local';
    });
  }
  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('reader.defaultLocale', _locale);
    await p.setDouble('reader.rate', _rate);
    await p.setDouble('reader.fontSize', _fontSize);
    await p.setString('reader.persianVoice', _persianVoice);
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تنظیمات ذخیره شد.')));
  }
  Future<void> _testPersianVoice() async {
    setState(() { _busy = true; _diagnostic = 'در حال آماده‌سازی موتور فارسی داخلی...'; });
    final tts = FlutterTts();
    try {
      await tts.awaitSpeakCompletion(true);
      await tts.setEngine('com.smartvoicereader.smart_voice_reader');
      List<dynamic> voices = <dynamic>[];
      for (var i = 0; i < 25; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final found = await tts.getVoices;
        voices = found is List ? found : <dynamic>[];
        if (voices.any((v) => v is Map && v['name']?.toString() == _persianVoice)) break;
      }
      final hasVoice = voices.any((v) => v is Map && v['name']?.toString() == _persianVoice);
      if (!hasVoice) throw Exception('صدای انتخاب‌شده در فهرست موتور دیده نشد.');
      final lang = await tts.setLanguage('fa-IR');
      await tts.setVoice(<String, String>{'name': _persianVoice, 'locale': 'fa-IR'});
      if (lang is num && lang < 0) throw Exception('موتور داخلی زبان fa-IR را نپذیرفت: $lang');
      await tts.setSpeechRate(0.45);
      final result = await tts.speak('سلام. این یک آزمایش برای بررسی موتور فارسی داخلی است.');
      if (result != 1) throw Exception('موتور نتیجه پخش موفق برنگرداند: $result');
      if (mounted) setState(() => _diagnostic = 'آزمایش ارسال شد. اگر صدا را شنیدی، موتور فارسی داخلی درست کار می‌کند.');
    } catch (e) {
      if (mounted) setState(() => _diagnostic = 'آزمایش صدای فارسی ناموفق بود: $e');
    } finally { if (mounted) setState(() => _busy = false); }
  }

  Future<void> _diagnose() async {
    setState(() { _busy = true; _diagnostic = 'در حال بررسی موتور فارسی جاسازی‌شده...'; });
    final tts = FlutterTts();
    try {
      await tts.awaitSpeakCompletion(true);
      final engines = await tts.getEngines;
      final hasAva = engines is List && engines.any((e) => e.toString() == 'com.smartvoicereader.smart_voice_reader');
      final systemDefault = await tts.getDefaultEngine;
      if (!hasAva) throw Exception('موتور فارسی داخلی در فهرست سرویس‌های Android دیده نشد.');
      await tts.setEngine('com.smartvoicereader.smart_voice_reader');
      List<dynamic> voices = <dynamic>[];
      dynamic faStatus;
      String stage = 'در انتظار اتصال سرویس گفتار داخلی';
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          final found = await tts.getVoices;
          voices = found is List ? found : <dynamic>[];
          if (voices.any((v) => v is Map && (v['name']?.toString() == 'fa-IR-parisa-local' || v['name']?.toString() == 'fa-IR-mana-local'))) {
            stage = 'صدای فارسی داخلی در فهرست پیدا شد';
            break;
          }
        } catch (e) { stage = 'خطا هنگام دریافت فهرست صداها: $e'; }
      }
      final avaVoice = voices.where((v) => v is Map && v['locale']?.toString().startsWith('fa') == true).map((v) => v.toString()).join('\n');
      final hasVoice = voices.any((v) => v is Map && v['name']?.toString() == 'fa-IR-parisa-local');
      if (hasVoice) {
        try {
          await tts.setVoice(<String, String>{'name': _persianVoice, 'locale': 'fa-IR'});
          faStatus = await tts.isLanguageAvailable('fa-IR');
        } catch (e) { faStatus = 'خطا: $e'; }
      } else {
        try { faStatus = await tts.isLanguageAvailable('fa-IR'); } catch (e) { faStatus = 'خطا: $e'; }
      }
      if (!mounted) return;
      setState(() => _diagnostic = 'موتور پیش‌فرض اندروید: $systemDefault\nموتور فارسی داخلی نصب است: بله\nنتیجه اتصال: $stage\nصدای موتور داخلی: ${avaVoice.isEmpty ? 'در فهرست دریافت‌شده نیست' : avaVoice}\nصدای fa-IR-parisa-local: ${hasVoice ? 'شناسایی شد' : 'شناسایی نشد'}\nوضعیت fa-IR در موتور داخلی: $faStatus\nتعداد صداهای دریافت‌شده از موتور داخلی: ${voices.length}\n\nموتور گفتار فارسی همراه همین برنامه نصب می‌شود و به بسته صوتی گوشی وابسته نیست.');
    } catch (e) {
      if (mounted) setState(() => _diagnostic = 'عیب‌یابی موتور داخلی ناموفق بود: $e');
    } finally { if (mounted) setState(() => _busy = false); }
  }
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      appBar: AppBar(title: const Text('تنظیمات مطالعه و صدا')),
      body: ListView(padding: const EdgeInsets.all(18), children: <Widget>[
        const Text('تنظیمات پیش‌فرض', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
        const SizedBox(height: 14),
        DropdownButtonFormField<String>(
          value: _locale,
          decoration: const InputDecoration(labelText: 'زبان پیش‌فرض گفتار', border: OutlineInputBorder()),
          items: const <DropdownMenuItem<String>>[
            DropdownMenuItem(value: 'fa-IR', child: Text('فارسی')),
            DropdownMenuItem(value: 'ar-SA', child: Text('العربية')),
            DropdownMenuItem(value: 'en-US', child: Text('English')),
          ],
          onChanged: (v) { if (v != null) setState(() => _locale = v); },
        ),
        const SizedBox(height: 14),
        DropdownButtonFormField<String>(
          value: _persianVoice,
          decoration: const InputDecoration(labelText: 'صدای فارسی داخلی', border: OutlineInputBorder()),
          items: const <DropdownMenuItem<String>>[
            DropdownMenuItem(value: 'fa-IR-parisa-local', child: Text('پریسا ـ صدای گرم')),
            DropdownMenuItem(value: 'fa-IR-mana-local', child: Text('مانا ـ صدای طبیعی')),
          ],
          onChanged: (v) { if (v != null) setState(() => _persianVoice = v); },
        ),
        const SizedBox(height: 18),
        Text('سرعت گفتار: ${(_rate * 2.5).toStringAsFixed(1)}x'),
        Slider(value: _rate, min: 0.2, max: 0.8, divisions: 6, onChanged: (v) => setState(() => _rate = v)),
        const SizedBox(height: 8),
        Text('اندازه متن: ${_fontSize.round()}'),
        Slider(value: _fontSize, min: 14, max: 30, divisions: 8, onChanged: (v) => setState(() => _fontSize = v)),
        const SizedBox(height: 18),
        FilledButton.icon(onPressed: _save, icon: const Icon(Icons.save), label: const Text('ذخیره تنظیمات')),
        const Divider(height: 36),
        const Text('عیب‌یابی گفتار', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        OutlinedButton.icon(onPressed: _busy ? null : _diagnose, icon: const Icon(Icons.health_and_safety), label: Text(_busy ? 'در حال بررسی...' : 'بررسی موتورهای گفتار')),
        const SizedBox(height: 8),
        FilledButton.tonalIcon(onPressed: _busy ? null : _testPersianVoice, icon: const Icon(Icons.record_voice_over), label: const Text('آزمایش مستقیم صدای فارسی')),
        if (_diagnostic.isNotEmpty) Card(child: Padding(padding: const EdgeInsets.all(12), child: SelectableText(_diagnostic, textDirection: TextDirection.ltr))),
        const SizedBox(height: 12),
        const Text('موتور فارسی tiny-ava داخل همین برنامه بسته‌بندی می‌شود؛ اولین بار ممکن است آماده‌سازی مدل چند ثانیه طول بکشد. پس از آماده‌سازی، گفتار بدون اینترنت اجرا می‌شود.', style: TextStyle(height: 1.6, color: Colors.black54)),
      ]),
    ),
  );
}

class ReaderPage extends StatefulWidget {
  const ReaderPage({super.key, required this.document});
  final ReaderDocument document;
  @override
  State<ReaderPage> createState() => _ReaderPageState();
}
class _ReaderPageState extends State<ReaderPage> {
  final _speech = SpeechController();
  ImportedText? _document;
  String? _error;
  String _locale = 'fa-IR';
  double _rate = 0.45;
  double _fontSize = 18;
  SpeechState _state = SpeechState.stopped;
  int _activeChunk = 0;
  List<String> _chunks = <String>[];
  bool _loading = true;
  bool _extractingText = false;
  bool _showPdfVisual = true;
  String? _pdfPassword;
  @override
  void initState() {
    super.initState();
    _speech.onState = (s) { if (mounted) setState(() => _state = s); };
    _speech.onError = (s) { if (mounted) setState(() => _error = s); };
    _speech.onChunk = (i) { if (mounted) setState(() => _activeChunk = i); };
    _speech._tts.setErrorHandler((message) { if (mounted) setState(() { _error = 'خطای موتور گفتار: $message'; _state = SpeechState.stopped; }); });
    _load();
  }
  Future<void> _load({String? password}) async {
    setState(() { _loading = true; _error = null; });
    _pdfPassword = password;
    try {
      final prefs = await SharedPreferences.getInstance();
      _locale = prefs.getString('reader.defaultLocale') ?? _locale;
      _rate = prefs.getDouble('reader.rate') ?? _rate;
      _fontSize = prefs.getDouble('reader.fontSize') ?? _fontSize;
      if (widget.document.extension == 'pdf') {
        // Never extract every PDF page while opening the reader. Show the
        // native PDF view first; text extraction is deferred until the user
        // asks to read aloud or switches to the text pane.
        if (!mounted) return;
        setState(() { _document = const ImportedText(''); _chunks = <String>[]; _loading = false; });
      } else {
        final result = await DocumentImporter.extract(widget.document, password: password);
        if (!mounted) return;
        setState(() { _document = result; _chunks = splitForSpeech(result.text); _loading = false; });
      }
    } catch (e) {
      if (!mounted) return;
      if (widget.document.extension == 'pdf' && password == null) {
        final pass = await _askPassword();
        if (pass != null && pass.isNotEmpty) { await _load(password: pass); return; }
      }
      setState(() { _error = 'باز کردن یا استخراج متن فایل ناموفق بود: $e'; _loading = false; });
    }
  }
  Future<String?> _askPassword() async {
    final controller = TextEditingController();
    final value = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('رمز PDF'),
      content: TextField(controller: controller,obscureText:true,decoration:const InputDecoration(hintText:'رمز فایل را وارد کن')),
      actions: <Widget>[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('لغو')),FilledButton(onPressed:()=>Navigator.pop(ctx,controller.text),child:const Text('باز کردن'))],
    ));
    controller.dispose(); return value;
  }
  Future<void> _ensurePdfText() async {
    if (widget.document.extension != 'pdf' || (_document?.text.isNotEmpty ?? false) || _extractingText) return;
    setState(() { _extractingText = true; _error = null; });
    try {
      var result = await DocumentImporter.extract(widget.document, password: _pdfPassword);
      if (!mounted) return;
      setState(() { _document = result; _chunks = splitForSpeech(result.text); });
      if (result.warning != null) setState(() => _error = result.warning);
    } catch (e) {
      if (!mounted) return;
      if (_pdfPassword == null) {
        final pass = await _askPassword();
        if (pass != null && pass.isNotEmpty) {
          _pdfPassword = pass;
          try {
            final result = await DocumentImporter.extract(widget.document, password: pass);
            if (mounted) setState(() { _document = result; _chunks = splitForSpeech(result.text); });
          } catch (retryError) {
            if (mounted) setState(() => _error = 'بازکردن PDF ناموفق بود: $retryError');
          }
        } else {
          setState(() => _error = 'برای این PDF رمز لازم است یا فایل قابل‌خواندن نیست.');
        }
      } else {
        setState(() => _error = 'استخراج متن PDF ناموفق بود: $e');
      }
    } finally {
      if (mounted) setState(() => _extractingText = false);
    }
  }

  Future<void> _play() async {
    if (widget.document.extension == 'pdf') await _ensurePdfText();
    final text = _document?.text ?? '';
    if (text.trim().isEmpty) {
      if (mounted && _error == null) setState(() => _error = 'متنی برای خواندن پیدا نشد. اگر PDF اسکن‌شده است، به OCR نیاز دارد.');
      return;
    }
    await _speech.setRate(_rate);
    await _speech.play(text,_locale);
  }
  Future<void> _changeLocale(String? value) async { if (value == null) return; await _speech.stop(); setState(() => _locale = value); }
  @override
  void dispose() { _speech.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      appBar: AppBar(title: Text(widget.document.name,maxLines:1,overflow:TextOverflow.ellipsis)),
      body: _loading ? const Center(child:CircularProgressIndicator()) : Column(children: <Widget>[
        if (_error != null) Container(width:double.infinity,margin:const EdgeInsets.all(12),padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:const Color(0xFFFFF0E8),borderRadius:BorderRadius.circular(12)),child:Text(_error!,style:const TextStyle(color:Color(0xFF8B3518)))),
        if (_document?.warning != null) Container(width:double.infinity,margin:const EdgeInsets.fromLTRB(12,0,12,8),padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:const Color(0xFFFFF6DC),borderRadius:BorderRadius.circular(12)),child:Text(_document!.warning!,style:const TextStyle(height:1.5))),
        Padding(padding:const EdgeInsets.all(12),child:Row(children:<Widget>[const Text('زبان صدا'),const SizedBox(width:10),Expanded(child:DropdownButtonFormField<String>(
          value:_locale,decoration:const InputDecoration(isDense:true,border:OutlineInputBorder()),
          items:const <DropdownMenuItem<String>>[DropdownMenuItem(value:'fa-IR',child:Text('فارسی')),DropdownMenuItem(value:'ar-SA',child:Text('العربية')),DropdownMenuItem(value:'en-US',child:Text('English'))],
          onChanged:_changeLocale,
        ))])),
        if (widget.document.extension == 'pdf') Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(children: <Widget>[
            Expanded(child: SegmentedButton<bool>(
              segments: const <ButtonSegment<bool>>[
                ButtonSegment(value: true, label: Text('نمایش PDF'), icon: Icon(Icons.picture_as_pdf)),
                ButtonSegment(value: false, label: Text('متن گفتار'), icon: Icon(Icons.text_fields)),
              ],
              selected: <bool>{_showPdfVisual},
              onSelectionChanged: (v) { setState(() => _showPdfVisual = v.first); if (!v.first) _ensurePdfText(); },
            )),
            IconButton(
              tooltip: 'رمز فایل PDF',
              onPressed: () async {
                final pass = await _askPassword();
                if (pass != null && pass.isNotEmpty && mounted) {
                  setState(() { _pdfPassword = pass; _error = null; });
                  if (!_showPdfVisual) await _ensurePdfText();
                }
              },
              icon: const Icon(Icons.lock_open),
            ),
          ]),
        ),
        if (_extractingText) const LinearProgressIndicator(),
        Expanded(child: widget.document.extension == 'pdf' && _showPdfVisual
          ? PdfViewer.file(
              widget.document.path,
              key: ValueKey<String?>(_pdfPassword),
              passwordProvider: _pdfPassword == null ? null : createSimplePasswordProvider(_pdfPassword!),
              params: const PdfViewerParams(
                behaviorControlParams: PdfViewerBehaviorControlParams(loadPageDimensionsOnDemand: true),
                maxImageBytesCachedOnMemory: 32 * 1024 * 1024,
                horizontalCacheExtent: 0.5,
                verticalCacheExtent: 0.5,
              ),
            )
          : SingleChildScrollView(padding:const EdgeInsets.fromLTRB(18,8,18,24),child: _chunks.isEmpty
            ? Text('متن قابل استخراج در این فایل پیدا نشد.', textDirection:_locale == 'en-US' ? TextDirection.ltr : TextDirection.rtl, style:TextStyle(fontSize:_fontSize,height:1.9))
            : Text.rich(
                TextSpan(children: List<InlineSpan>.generate(_chunks.length, (i) => TextSpan(
                  text: _chunks[i] + (i == _chunks.length - 1 ? '' : ' '),
                  style: TextStyle(backgroundColor: (i == _activeChunk && (_state == SpeechState.playing || _state == SpeechState.paused)) ? const Color(0xFFFFE08A) : Colors.transparent),
                ))),
                textDirection:_locale == 'en-US' ? TextDirection.ltr : TextDirection.rtl,
                style:TextStyle(fontSize:_fontSize,height:1.9,color:Color(0xFF202B30)),
              ))),
        Container(padding:const EdgeInsets.fromLTRB(16,8,16,16),decoration:const BoxDecoration(color:Colors.white,border:Border(top:BorderSide(color:Color(0xFFE3E9EA)))),child:Column(children:<Widget>[
          Row(children:<Widget>[const Icon(Icons.speed,size:19),const SizedBox(width:8),const Text('سرعت'),Expanded(child:Slider(value:_rate,min:0.2,max:0.8,divisions:6,label:(_rate*2.5).toStringAsFixed(1)+'x',onChanged:(v)=>setState(()=>_rate=v),onChangeEnd:_speech.setRate))]),
          if (_chunks.isNotEmpty) Text('بخش '+math.min(_activeChunk+1,_chunks.length).toString()+' از '+_chunks.length.toString(),style:const TextStyle(color:Colors.black54,fontSize:12)),
          const SizedBox(height:8),
          Row(mainAxisAlignment:MainAxisAlignment.center,children:<Widget>[
            IconButton.filledTonal(onPressed:_speech.stop,tooltip:'توقف',icon:const Icon(Icons.stop)),
            const SizedBox(width:14),
            if (_state == SpeechState.playing) IconButton.filled(onPressed:_speech.pause,tooltip:'مکث',icon:const Icon(Icons.pause),iconSize:32)
            else if (_state == SpeechState.paused) IconButton.filled(onPressed:_speech.resume,tooltip:'ادامه',icon:const Icon(Icons.play_arrow),iconSize:32)
            else IconButton.filled(onPressed:_play,tooltip:'پخش',icon:const Icon(Icons.play_arrow),iconSize:32),
          ]),
        ])),
      ]),
    ),
  );
}
