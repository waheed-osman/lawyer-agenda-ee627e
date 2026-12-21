import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/theme.dart';
import '../../core/utils.dart';
import '../../data/db.dart';
import '../../data/models.dart';
import '../../services/export.dart';
import '../../services/security.dart';
import '../lawyer/lawyer_profile.dart';
import 'doc_compressor.dart';

class _PrepPage {
  final String label;
  final int originalLength;
  final Uint8List originalBytes;
  final Uint8List compressedBytes;

  _PrepPage({
    required this.label,
    required this.originalLength,
    required this.originalBytes,
    required this.compressedBytes,
  });
}

/// أداة تجهيز وضغط المستندات (صور + PDF) أقل من 500 ك.ب مع حفظ تلقائي في مجلد باسم الموكل.
class DocPrepScreen extends StatefulWidget {
  final String initialClientName;
  const DocPrepScreen({super.key, this.initialClientName = ''});

  @override
  State<DocPrepScreen> createState() => _DocPrepScreenState();
}

class _DocPrepScreenState extends State<DocPrepScreen> {
  final _picker = ImagePicker();
  final _clientCtrl = TextEditingController();
  final _titleCtrl = TextEditingController(text: 'مستندات دعوى');
  final List<_PrepPage> _pages = [];
  List<Client> _clients = [];

  int _targetKb = 480; // افتراضي أقل من 500 ك.ب بهامش أمان
  bool _enhanceDocument = false; // تحسين النص (أبيض وأسود واضح + حجم أصغر)
  bool _includeCover = false; // مغلق افتراضيًا لتقليل حجم الـ PDF
  bool _busy = false;
  List<File> _savedClientFiles = [];
  String _lastSavedInfo = '';

  @override
  void initState() {
    super.initState();
    _clientCtrl.text = widget.initialClientName;
    _loadClients();
    _loadSavedFiles();
  }

  @override
  void dispose() {
    _clientCtrl.dispose();
    _titleCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadClients() async {
    try {
      final list = await Db.i.clients();
      if (!mounted) return;
      setState(() => _clients = list);
    } catch (_) {}
  }

  String _safeName(String raw, String fallback) {
    final cleaned = raw.trim().replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_').replaceAll(RegExp(r'\s+'), ' ');
    return cleaned.isEmpty ? fallback : cleaned;
  }

  Future<Directory> _clientFolder(String clientName) async {
    final base = await getApplicationDocumentsDirectory();
    final safeClient = _safeName(clientName, 'موكل_عام');
    final dir = Directory(p.join(base.path, 'مجلدات_الموكلين', safeClient));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<void> _loadSavedFiles() async {
    if (kIsWeb) return;
    final name = _clientCtrl.text.trim();
    if (name.isEmpty) {
      if (mounted) setState(() => _savedClientFiles = []);
      return;
    }
    try {
      final base = await getApplicationDocumentsDirectory();
      final dir = Directory(p.join(base.path, 'مجلدات_الموكلين', _safeName(name, 'موكل_عام')));
      if (!await dir.exists()) {
        if (mounted) setState(() => _savedClientFiles = []);
        return;
      }
      final files = (await dir.list().toList())
          .whereType<File>()
          .where((f) {
            final lower = f.path.toLowerCase();
            return lower.endsWith('.pdf') || lower.endsWith('.jpg') || lower.endsWith('.jpeg');
          })
          .toList()
        ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      if (mounted) setState(() => _savedClientFiles = files);
    } catch (_) {}
  }

  int get _targetBytes => _targetKb * 1024;

  Future<void> _addAndCompress(Uint8List raw, String label) async {
    final compressed = await DocCompressor.compressToLimit(
      bytes: raw,
      maxBytes: _targetBytes,
      enhanceDocument: _enhanceDocument,
    );
    _pages.add(_PrepPage(
      label: label,
      originalLength: raw.length,
      originalBytes: raw,
      compressedBytes: compressed,
    ));
  }

  Future<void> _pickImages(ImageSource source) async {
    setState(() => _busy = true);
    try {
      if (source == ImageSource.gallery) {
        final picked = await Security.guard(() => _picker.pickMultiImage());
        if (picked.isEmpty) return;
        for (final xf in picked) {
          final raw = await xf.readAsBytes();
          await _addAndCompress(raw, 'مستند ${_pages.length + 1}');
        }
      } else {
        final xf = await Security.guard(() => _picker.pickImage(source: ImageSource.camera));
        if (xf == null) return;
        final raw = await xf.readAsBytes();
        await _addAndCompress(raw, 'مستند ${_pages.length + 1}');
      }
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) toast(context, 'تعذّر إضافة وضغط الصورة: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _recompressAll() async {
    if (_pages.isEmpty) return;
    setState(() => _busy = true);
    try {
      for (var i = 0; i < _pages.length; i++) {
        final pg = _pages[i];
        final compressed = await DocCompressor.compressToLimit(
          bytes: pg.originalBytes,
          maxBytes: _targetBytes,
          enhanceDocument: _enhanceDocument,
        );
        _pages[i] = _PrepPage(
          label: pg.label,
          originalLength: pg.originalLength,
          originalBytes: pg.originalBytes,
          compressedBytes: compressed,
        );
      }
      if (mounted) {
        setState(() {});
        toast(context, 'تم إعادة ضغط جميع الصور تحت $_targetKb ك.ب');
      }
    } catch (e) {
      if (mounted) toast(context, 'تعذّر إعادة الضغط: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// دمج أول صورتين (أو الصورتين المختارتين) كـ وجه وظهر بطاقة في صورة واحدة مضغوطة.
  Future<void> _mergeWithNext(int index) async {
    if (index + 1 >= _pages.length) return;
    setState(() => _busy = true);
    try {
      final first = _pages[index];
      final second = _pages[index + 1];
      final merged = await DocCompressor.mergeTwoVertical(
        frontBytes: first.originalBytes,
        backBytes: second.originalBytes,
        maxBytes: _targetBytes,
        enhanceDocument: _enhanceDocument,
      );
      setState(() {
        _pages[index] = _PrepPage(
          label: '${first.label} + ${second.label} (وجه وظهر)',
          originalLength: first.originalLength + second.originalLength,
          originalBytes: merged,
          compressedBytes: merged,
        );
        _pages.removeAt(index + 1);
      });
      if (mounted) toast(context, 'تم دمج الصورتين وضغطهما في صفحة واحدة (${fmtBytes(merged.length)})');
    } catch (e) {
      if (mounted) toast(context, 'تعذّر دمج الصورتين: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// حفظ كل الصور المضغوطة كملفات JPG منفصلة داخل مجلد الموكل.
  Future<void> _exportCompressedImages({bool shareAfter = false}) async {
    if (_pages.isEmpty) {
      toast(context, 'أضف صورة واحدة على الأقل أولًا');
      return;
    }
    if (_clientCtrl.text.trim().isEmpty) {
      toast(context, 'اكتب اسم الموكل أو اختره لحفظ المجلد باسمه');
      return;
    }
    setState(() => _busy = true);
    try {
      final folder = await _clientFolder(_clientCtrl.text.trim());
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final stamp = '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}';
      final saved = <XFile>[];

      for (var i = 0; i < _pages.length; i++) {
        final pg = _pages[i];
        final name = '${_safeName(pg.label, 'مستند_${i + 1}')}_$stamp.jpg';
        final file = File(p.join(folder.path, name));
        await file.writeAsBytes(pg.compressedBytes, flush: true);
        saved.add(XFile(file.path));
      }

      _lastSavedInfo = 'تم حفظ ${saved.length} صورة مضغوطة في مجلد «${_safeName(_clientCtrl.text, 'موكل_عام')}»';
      await _loadSavedFiles();
      if (!mounted) return;
      toast(context, _lastSavedInfo);
      if (shareAfter) {
        await Security.guard(() => Share.shareXFiles(saved, text: 'مستندات مضغوطة - ${_clientCtrl.text.trim()}'));
      }
    } catch (e) {
      if (mounted) toast(context, 'تعذّر حفظ الصور: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// يبني HTML مع تقسيم ميزانية حجم الـ PDF على عدد الصفحات ليظل الناتج قريبًا/أقل من الحد المطلوب.
  Future<String> _buildCompressedPdfHtml() async {
    final clientName = _clientCtrl.text.trim().isEmpty ? 'غير محدد' : _clientCtrl.text.trim();
    final docTitle = _titleCtrl.text.trim().isEmpty ? 'مستندات دعوى' : _titleCtrl.text.trim();
    final buf = StringBuffer();

    // نوزع ~72% من الميزانية المستهدفة على الصور (الباقي لغلاف PDF وترميزه).
    final perPageBudget = ((_targetBytes * 0.72) / (_pages.isEmpty ? 1 : _pages.length))
        .round()
        .clamp(45 * 1024, _targetBytes);

    buf.write('''<!doctype html>
<html dir="rtl" lang="ar">
<head>
<meta charset="utf-8">
<style>
  @page { size: A4; margin: 8mm; }
  body { font-family: sans-serif; direction: rtl; text-align: right; color: #111; margin: 0; }
  .cover { border: 2px solid #1F3A5F; border-radius: 10px; padding: 24px; page-break-after: always; }
  .cover h1 { color: #1F3A5F; font-size: 24px; margin-top: 0; border-bottom: 2px solid #B8860B; padding-bottom: 8px; }
  .meta { font-size: 15px; margin: 8px 0; }
  .small { font-size: 11px; color: #555; margin-top: 24px; }
  .page { page-break-after: always; text-align: center; }
  .page:last-child { page-break-after: auto; }
  img { max-width: 100%; max-height: 270mm; object-fit: contain; }
</style>
</head>
<body>''');

    if (_includeCover) {
      buf.write('''
<div class="cover">
  <h1>${Export.esc(docTitle)}</h1>
  <div class="meta"><strong>اسم الموكل:</strong> ${Export.esc(clientName)}</div>
  <div class="meta"><strong>عدد المستندات:</strong> ${_pages.length}</div>
  <div class="meta"><strong>التاريخ:</strong> ${Export.esc(fmtDate(DateTime.now()))}</div>
  <ol>''');
      for (final pg in _pages) {
        buf.write('<li>${Export.esc(pg.label)}</li>');
      }
      buf.write('</ol>');
      if (LawyerProfile.current.isFilled) {
        buf.write('<p class="small"><strong>${Export.esc(LawyerProfile.current.signatureLine)}</strong></p>');
      }
      buf.write('</div>');
    }

    for (var i = 0; i < _pages.length; i++) {
      final pg = _pages[i];
      // لو الصورة الحالية أكبر من ميزانية الصفحة، نضغطها أكثر مخصوص لتصغير PDF.
      final pdfImgBytes = pg.compressedBytes.length > perPageBudget
          ? await DocCompressor.compressToLimit(
              bytes: pg.originalBytes,
              maxBytes: perPageBudget,
              enhanceDocument: _enhanceDocument,
              maxSide: _pages.length >= 4 ? 1100 : 1400,
            )
          : pg.compressedBytes;
      final b64 = base64Encode(pdfImgBytes);
      buf.write('<div class="page"><img src="data:image/jpeg;base64,$b64" alt="p${i + 1}" /></div>');
    }

    buf.write('</body></html>');
    return buf.toString();
  }

  Future<String?> _saveBytesToClientFolder(Uint8List bytes) async {
    if (kIsWeb) return null;
    final folder = await _clientFolder(_clientCtrl.text.trim());
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp = '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}';
    final fileName = '${_safeName(_titleCtrl.text, 'مستندات')}_$stamp.pdf';
    final file = File(p.join(folder.path, fileName));
    await file.writeAsBytes(bytes, flush: true);
    final okMark = bytes.length <= 500 * 1024 ? '✓ أقل من 500 ك.ب' : 'تم الضغط لأصغر حجم ممكن';
    _lastSavedInfo = 'تم حفظ PDF بحجم ${fmtBytes(bytes.length)} ($okMark)\n${file.path}';
    await _loadSavedFiles();
    return file.path;
  }

  Future<void> _exportPdf({bool shareAfter = false}) async {
    if (_pages.isEmpty) {
      toast(context, 'أضف صورة مستند واحدة على الأقل أولًا');
      return;
    }
    if (_clientCtrl.text.trim().isEmpty) {
      toast(context, 'اكتب اسم الموكل أو اختره لحفظ المجلد باسمه');
      return;
    }
    setState(() => _busy = true);
    try {
      final html = await _buildCompressedPdfHtml();
      final pdfName = _safeName(_titleCtrl.text, 'مستندات');
      String? savedPath;
      int finalSize = 0;

      await Security.guard(() => Printing.layoutPdf(
            name: '${_safeName(_clientCtrl.text, 'موكل')}_$pdfName',
            onLayout: (format) async {
              final bytes = await Printing.convertHtml(format: format, html: html);
              finalSize = bytes.length;
              savedPath = await _saveBytesToClientFolder(bytes);
              return bytes;
            },
          ));

      if (!mounted) return;
      if (savedPath != null) {
        toast(context, 'تم حفظ PDF بحجم ${fmtBytes(finalSize)} في مجلد الموكل');
        if (shareAfter) {
          await Security.guard(() => Share.shareXFiles(
                [XFile(savedPath!)],
                text: '${_titleCtrl.text.trim()} - ${_clientCtrl.text.trim()} (${fmtBytes(finalSize)})',
              ));
        }
      }
    } catch (e) {
      if (mounted) toast(context, 'تعذّر تجهيز ملف PDF: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _renamePage(int index) async {
    final ctrl = TextEditingController(text: _pages[index].label);
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('تسمية المستند'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'مثال: بطاقة الرقم القومي، التوكيل...'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('حفظ')),
        ],
      ),
    );
    if (res != null && res.isNotEmpty) {
      final pg = _pages[index];
      setState(() {
        _pages[index] = _PrepPage(
          label: res,
          originalLength: pg.originalLength,
          originalBytes: pg.originalBytes,
          compressedBytes: pg.compressedBytes,
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalOrig = _pages.fold<int>(0, (s, p) => s + p.originalLength);
    final totalComp = _pages.fold<int>(0, (s, p) => s + p.compressedBytes.length);

    return Scaffold(
      appBar: AppBar(title: const Text('تجهيز وضغط المستندات')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 28),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('إعدادات الضغط والحجم', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final kb in const [250, 480, 900])
                        ChoiceChip(
                          label: Text(kb == 480 ? 'أقل من 500 ك.ب' : (kb == 250 ? '250 ك.ب' : '900 ك.ب')),
                          selected: _targetKb == kb,
                          onSelected: (_) {
                            setState(() => _targetKb = kb);
                            if (_pages.isNotEmpty) _recompressAll();
                          },
                        ),
                    ],
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('تحسين وضوح المستند (أبيض وأسود)'),
                    subtitle: const Text('نص أوضح وحجم أصغر بكثير للرفع على المواقع الحكومية'),
                    value: _enhanceDocument,
                    onChanged: (v) {
                      setState(() => _enhanceDocument = v);
                      if (_pages.isNotEmpty) _recompressAll();
                    },
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('بيانات مجلد الموكل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  const SizedBox(height: 10),
                  if (_clients.isNotEmpty)
                    DropdownButtonFormField<String>(
                      value: null,
                      decoration: const InputDecoration(
                        labelText: 'اختر موكلًا مسجلًا (اختياري)',
                        prefixIcon: Icon(Icons.person_search_outlined),
                      ),
                      items: [
                        for (final c in _clients)
                          DropdownMenuItem(value: c.name, child: Text(c.name, overflow: TextOverflow.ellipsis)),
                      ],
                      onChanged: (v) {
                        if (v != null) {
                          _clientCtrl.text = v;
                          _loadSavedFiles();
                        }
                      },
                    ),
                  if (_clients.isNotEmpty) const SizedBox(height: 10),
                  TextField(
                    controller: _clientCtrl,
                    onChanged: (_) => _loadSavedFiles(),
                    decoration: const InputDecoration(
                      labelText: 'اسم الموكل (اسم المجلد)',
                      prefixIcon: Icon(Icons.folder_outlined),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _titleCtrl,
                    decoration: const InputDecoration(
                      labelText: 'عنوان ملف PDF',
                      prefixIcon: Icon(Icons.description_outlined),
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('إضافة صفحة غلاف وفهرس'),
                    subtitle: const Text('يزيد الحجم قليلًا — اغلقه لأصغر حجم PDF'),
                    value: _includeCover,
                    onChanged: (v) => setState(() => _includeCover = v),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => _pickImages(ImageSource.camera),
                  icon: const Icon(Icons.camera_alt_outlined),
                  label: const Text('تصوير مستند'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => _pickImages(ImageSource.gallery),
                  icon: const Icon(Icons.photo_library_outlined),
                  label: const Text('اختيار صور'),
                ),
              ),
            ],
          ),
          if (_busy) ...[
            const SizedBox(height: 10),
            const LinearProgressIndicator(),
          ],
          const SizedBox(height: 10),
          if (_pages.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(22),
                child: Column(
                  children: [
                    Icon(Icons.compress, size: 46, color: Theme.of(context).colorScheme.outline),
                    const SizedBox(height: 8),
                    Text(
                      'أضف صور البطاقات أو التوكيلات وسيتم ضغطها تلقائيًا أقل من 500 ك.ب، مع إمكانية دمج وجه وظهر البطاقة في صفحة واحدة.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Theme.of(context).colorScheme.outline),
                    ),
                  ],
                ),
              ),
            )
          else ...[
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: AppColors.emerald.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.check_circle_outline, color: AppColors.emerald, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'الحجم الكلي: ${fmtBytes(totalOrig)} ← ${fmtBytes(totalComp)} (${_pages.length} صفحة)',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _pages.clear()),
                    child: const Text('مسح'),
                  ),
                ],
              ),
            ),
            for (var i = 0; i < _pages.length; i++) ...[
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.memory(
                      _pages[i].compressedBytes,
                      width: 48,
                      height: 48,
                      fit: BoxFit.cover,
                    ),
                  ),
                  title: Text(_pages[i].label, style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    '${fmtBytes(_pages[i].originalLength)} ← ${fmtBytes(_pages[i].compressedBytes.length)}'
                    '${_pages[i].compressedBytes.length <= 500 * 1024 ? ' ✓' : ''}',
                    style: TextStyle(
                      fontSize: 12,
                      color: _pages[i].compressedBytes.length <= 500 * 1024 ? AppColors.emerald : AppColors.amber,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (i + 1 < _pages.length)
                        IconButton(
                          tooltip: 'دمج مع الصورة التالية (وجه وظهر)',
                          icon: const Icon(Icons.view_agenda_outlined, size: 20),
                          onPressed: _busy ? null : () => _mergeWithNext(i),
                        ),
                      IconButton(
                        tooltip: 'تسمية',
                        icon: const Icon(Icons.edit_outlined, size: 20),
                        onPressed: () => _renamePage(i),
                      ),
                      IconButton(
                        tooltip: 'حذف',
                        icon: const Icon(Icons.delete_outline, size: 20, color: AppColors.crimson),
                        onPressed: () => setState(() => _pages.removeAt(i)),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _busy ? null : () => _exportCompressedImages(shareAfter: false),
            style: FilledButton.styleFrom(backgroundColor: AppColors.emerald, foregroundColor: Colors.white),
            icon: const Icon(Icons.image_outlined),
            label: Text('حفظ الصور مضغوطة (≤ $_targetKb ك.ب) في مجلد الموكل'),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _busy ? null : () => _exportPdf(shareAfter: false),
            icon: const Icon(Icons.picture_as_pdf_rounded),
            label: Text('تصدير PDF مضغوط (≤ $_targetKb ك.ب) في مجلد الموكل'),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _busy ? null : () => _exportPdf(shareAfter: true),
            icon: const Icon(Icons.share_outlined),
            label: const Text('تصدير وحفظ PDF + مشاركة الملف'),
          ),
          if (_lastSavedInfo.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.emerald.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(_lastSavedInfo, style: const TextStyle(fontSize: 12)),
            ),
          ],
          if (_savedClientFiles.isNotEmpty) ...[
            const SizedBox(height: 18),
            Text(
              'ملفات مجلد الموكل (${_savedClientFiles.length})',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
            ),
            const SizedBox(height: 6),
            for (final f in _savedClientFiles)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  leading: Icon(
                    f.path.toLowerCase().endsWith('.pdf') ? Icons.picture_as_pdf : Icons.image,
                    color: f.path.toLowerCase().endsWith('.pdf') ? AppColors.crimson : AppColors.emerald,
                  ),
                  title: Text(p.basename(f.path), maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(fmtBytes(f.lengthSync())),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (f.path.toLowerCase().endsWith('.pdf'))
                        IconButton(
                          tooltip: 'عرض / طباعة',
                          icon: const Icon(Icons.print_outlined),
                          onPressed: () async {
                            final bytes = await f.readAsBytes();
                            await Security.guard(() => Printing.layoutPdf(
                                  name: p.basenameWithoutExtension(f.path),
                                  onLayout: (_) async => bytes,
                                ));
                          },
                        ),
                      IconButton(
                        tooltip: 'مشاركة',
                        icon: const Icon(Icons.share_outlined),
                        onPressed: () => Security.guard(() => Share.shareXFiles([XFile(f.path)])),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
