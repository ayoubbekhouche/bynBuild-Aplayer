import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const MethodChannel _downloadChannel = MethodChannel('aplayer/downloader');

class AplayerDownloaderSheet extends StatefulWidget {
  const AplayerDownloaderSheet({super.key});

  @override
  State<AplayerDownloaderSheet> createState() => _AplayerDownloaderSheetState();
}

class _AplayerDownloaderSheetState extends State<AplayerDownloaderSheet> {
  final _url = TextEditingController();
  final Map<int, Map<String, dynamic>> _tasks = {};
  Timer? _poll;
  bool _starting = false;
  String? _message;

  static const _extensions = {
    'mp3','m4a','aac','wav','ogg','opus','flac','wma',
    'mp4','m4v','webm','mkv','mov','3gp'
  };

  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _url.dispose();
    super.dispose();
  }

  String? _validate(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !uri.hasScheme || !['http', 'https'].contains(uri.scheme) || uri.host.isEmpty) {
      return 'أدخل رابطاً صحيحاً يبدأ بـ https:// أو http://';
    }
    final ext = uri.path.split('.').last.toLowerCase();
    if (!_extensions.contains(ext)) {
      final host = uri.host.toLowerCase();
      if (host.contains('youtube.com') || host == 'youtu.be' ||
          host.contains('tiktok.com') || host.contains('instagram.com') ||
          host.contains('facebook.com')) {
        return 'هذا رابط صفحة منصة، وليس رابط ملف وسائط مباشر. يلزم موفّر رسمي ومصرّح به لهذه المنصة.';
      }
      return 'الرابط لا ينتهي بامتداد صوت أو فيديو معروف. استخدم رابط الملف المباشر.';
    }
    return null;
  }

  Future<void> _start() async {
    final value = _url.text.trim();
    final error = _validate(value);
    if (error != null) {
      setState(() => _message = error);
      return;
    }
    setState(() { _starting = true; _message = null; });
    try {
      final id = await _downloadChannel.invokeMethod<int>('enqueue', {'url': value});
      if (id == null) throw Exception('لم يُرجع النظام رقم مهمة التنزيل');
      _url.clear();
      await _refresh();
      if (mounted) setState(() => _message = 'بدأ التنزيل. ستجد الملف في مجلد Music/Aplayer.');
    } on PlatformException catch (e) {
      if (mounted) setState(() => _message = e.message ?? 'تعذر بدء التنزيل');
    } catch (e) {
      if (mounted) setState(() => _message = 'تعذر بدء التنزيل: $e');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _refresh() async {
    try {
      final rows = await _downloadChannel.invokeMethod<List<dynamic>>('list') ?? [];
      if (!mounted) return;
      setState(() {
        for (final row in rows) {
          final m = Map<String, dynamic>.from(row as Map);
          _tasks[(m['id'] as num).toInt()] = m;
        }
      });
    } catch (_) {}
  }

  Future<void> _cancel(int id) async {
    try {
      await _downloadChannel.invokeMethod('cancel', {'id': id});
      await _refresh();
    } catch (_) {}
  }

  String _size(dynamic n) {
    final v = (n as num?)?.toInt() ?? -1;
    if (v < 0) return '—';
    if (v < 1024) return '$v B';
    if (v < 1024 * 1024) return '${(v / 1024).toStringAsFixed(1)} KB';
    return '${(v / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _status(Map<String, dynamic> m) {
    switch (m['status']) {
      case 'running': return 'جارٍ التنزيل';
      case 'pending': return 'في الانتظار';
      case 'paused': return 'متوقف مؤقتاً من النظام';
      case 'success': return 'اكتمل';
      case 'failed': return 'فشل التنزيل';
      default: return 'غير معروف';
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(child: Container(width: 38, height: 4,
              decoration: BoxDecoration(color: cs.outlineVariant, borderRadius: BorderRadius.circular(8)))),
            const SizedBox(height: 18),
            Row(children: [
              Container(width: 46, height: 46,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(colors: [Color(0xFF4B5BFF), Color(0xFF7A4DF5)]),
                  borderRadius: BorderRadius.circular(15)),
                child: const Icon(Icons.downloading_rounded, color: Colors.white, size: 26)),
              const SizedBox(width: 12),
              const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Aplayer Downloader', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                SizedBox(height: 2),
                Text('تنزيل الملفات الصوتية والمرئية المباشرة', style: TextStyle(fontSize: 12)),
              ])),
            ]),
            const SizedBox(height: 18),
            TextField(
              controller: _url,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                hintText: 'ألصق رابط ملف MP3 أو MP4',
                prefixIcon: const Icon(Icons.link_rounded),
                suffixIcon: IconButton(icon: const Icon(Icons.content_paste_rounded),
                  tooltip: 'لصق', onPressed: () async {
                    final d = await Clipboard.getData(Clipboard.kTextPlain);
                    if (d?.text != null) _url.text = d!.text!.trim();
                  }),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
              ),
              onChanged: (_) { if (_message != null) setState(() => _message = null); },
            ),
            const SizedBox(height: 10),
            FilledButton.icon(
              onPressed: _starting ? null : _start,
              icon: _starting
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.download_rounded),
              label: Text(_starting ? 'جارٍ بدء التنزيل...' : 'تنزيل الملف'),
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF5548E8),
                minimumSize: const Size.fromHeight(48),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))),
            ),
            if (_message != null) ...[
              const SizedBox(height: 10),
              Text(_message!, style: TextStyle(fontSize: 12, color: cs.secondary)),
            ],
            const SizedBox(height: 16),
            Row(children: [
              const Text('مهام التنزيل', style: TextStyle(fontWeight: FontWeight.w700)),
              const Spacer(),
              IconButton(onPressed: _refresh, icon: const Icon(Icons.refresh_rounded), visualDensity: VisualDensity.compact),
            ]),
            if (_tasks.isEmpty)
              Padding(padding: const EdgeInsets.symmetric(vertical: 14),
                child: Text('لا توجد تنزيلات بعد', textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)))
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: ListView(
                  shrinkWrap: true,
                  children: _tasks.entries.toList().reversed.map((entry) {
                    final id = entry.key;
                    final m = entry.value;
                    final total = (m['total'] as num?)?.toInt() ?? -1;
                    final done = (m['downloaded'] as num?)?.toInt() ?? 0;
                    final progress = total > 0 ? (done / total).clamp(0.0, 1.0).toDouble() : null;
                    final active = m['status'] == 'running' || m['status'] == 'pending';
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          const Icon(Icons.insert_drive_file_outlined, size: 18),
                          const SizedBox(width: 8),
                          Expanded(child: Text((m['title'] as String?) ?? 'ملف وسائط',
                            maxLines: 1, overflow: TextOverflow.ellipsis)),
                          Text(_status(m), style: TextStyle(fontSize: 11, color: cs.secondary)),
                          if (active) IconButton(
                            visualDensity: VisualDensity.compact,
                            onPressed: () => _cancel(id),
                            icon: const Icon(Icons.close_rounded, size: 18)),
                        ]),
                        LinearProgressIndicator(value: progress, minHeight: 4,
                          borderRadius: BorderRadius.circular(8)),
                        const SizedBox(height: 4),
                        Text('${_size(done)} / ${_size(total)}',
                          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                      ]),
                    );
                  }).toList(),
                ),
              ),
            const SizedBox(height: 6),
            Text('يدعم روابط الملفات المباشرة فقط حالياً. روابط صفحات المنصات تحتاج موفّراً متوافقاً ومصرّحاً به.',
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }
}
