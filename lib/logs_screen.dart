import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

// ---------------------------------------------------------------------------
// Data model
// ---------------------------------------------------------------------------

class _Session {
  final Directory dir;
  final int startMs;
  final int frameCount;
  final int sizeBytes;

  _Session({
    required this.dir,
    required this.startMs,
    required this.frameCount,
    required this.sizeBytes,
  });

  DateTime get startTime => DateTime.fromMillisecondsSinceEpoch(startMs);
}

// Top-level function required by compute() — runs in a separate isolate.
// level: 0 = store (no deflate).  JPEG frames are already compressed so
// deflating wastes CPU and memory with no size benefit; for large sessions
// it can silently fail due to isolate OOM without propagating an exception.
void _buildZip(Map<String, String> args) {
  final encoder = ZipFileEncoder();
  encoder.create(args['zipPath']!);
  encoder.addDirectory(Directory(args['dirPath']!), includeDirName: false, level: 0);
  encoder.close();
}

// ---------------------------------------------------------------------------
// Screen
// ---------------------------------------------------------------------------

class LogsScreen extends StatefulWidget {
  const LogsScreen({super.key});

  @override
  State<LogsScreen> createState() => _LogsScreenState();
}

class _LogsScreenState extends State<LogsScreen> {
  bool _loading = true;
  List<_Session> _all = [];
  List<_Session> _filtered = [];
  final _searchCtrl = TextEditingController();
  String? _exportingPath; // session currently being exported → shows spinner

  // -------------------------------------------------------------------------
  // Lifecycle
  // -------------------------------------------------------------------------

  @override
  void initState() {
    super.initState();
    _loadSessions();
    _searchCtrl.addListener(() => _applyFilter(_searchCtrl.text));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // Data loading
  // -------------------------------------------------------------------------

  Future<void> _loadSessions() async {
    final docs = await getApplicationDocumentsDirectory();
    final recordingsDir = Directory('${docs.path}/recordings');

    if (!recordingsDir.existsSync()) {
      if (mounted) setState(() => _loading = false);
      return;
    }

    final sessions = <_Session>[];
    await for (final entity in recordingsDir.list()) {
      if (entity is! Directory) continue;
      final name = entity.path.split(Platform.pathSeparator).last;
      final ms = int.tryParse(name);
      if (ms == null) continue;

      int frameCount = 0;
      int sizeBytes = 0;
      await for (final f in entity.list()) {
        if (f is! File) continue;
        sizeBytes += await f.length();
        if (f.path.endsWith('.jpg')) frameCount++;
      }

      sessions.add(_Session(
        dir: entity,
        startMs: ms,
        frameCount: frameCount,
        sizeBytes: sizeBytes,
      ));
    }

    sessions.sort((a, b) => b.startMs.compareTo(a.startMs));

    if (mounted) {
      setState(() {
        _all = sessions;
        _filtered = sessions;
        _loading = false;
      });
    }
  }

  // -------------------------------------------------------------------------
  // Search
  // -------------------------------------------------------------------------

  void _applyFilter(String query) {
    final q = query.toLowerCase().trim();
    setState(() {
      _filtered = q.isEmpty
          ? _all
          : _all
              .where((s) => _fmtDate(s.startTime).toLowerCase().contains(q))
              .toList();
    });
  }

  // -------------------------------------------------------------------------
  // Delete
  // -------------------------------------------------------------------------

  Future<void> _delete(_Session session) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete recording?'),
        content: Text(
          '${_fmtDate(session.startTime)}\n'
          '${session.frameCount} frames · ${_fmtSize(session.sizeBytes)}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    await session.dir.delete(recursive: true);
    setState(() {
      _all.remove(session);
      _filtered.remove(session);
    });
  }

  // -------------------------------------------------------------------------
  // Export
  // -------------------------------------------------------------------------

  Future<void> _export(_Session session) async {
    setState(() => _exportingPath = session.dir.path);
    String? zipPath;
    try {
      final tempDir = await getTemporaryDirectory();
      zipPath = '${tempDir.path}/visnav_${session.startMs}.zip';

      // Zip on a background isolate so the UI stays responsive.
      await compute(_buildZip, {
        'dirPath': session.dir.path,
        'zipPath': zipPath,
      });

      // Verify the file was actually written — a silent isolate failure (e.g.
      // OOM on very large sessions) can leave the file missing without throwing.
      final zipFile = File(zipPath);
      if (!zipFile.existsSync() || zipFile.lengthSync() == 0) {
        throw Exception(
          'ZIP was not created — check available storage '
          '(~${_fmtSize(session.sizeBytes)} needed)',
        );
      }

      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(zipPath, mimeType: 'application/zip')],
          subject: 'VisNav ${_fmtDate(session.startTime)}',
        ),
      );
    } catch (e) {
      // Clean up partial ZIP if it was created before the failure.
      if (zipPath != null) {
        final f = File(zipPath);
        if (f.existsSync()) f.deleteSync();
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Export failed: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 8),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _exportingPath = null);
    }
  }

  // -------------------------------------------------------------------------
  // Formatting helpers
  // -------------------------------------------------------------------------

  static const _weekdays = ['', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  static const _months = [
    '', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  String _fmtDate(DateTime dt) =>
      '${_weekdays[dt.weekday]}, ${dt.day} ${_months[dt.month]} ${dt.year}'
      '  ${_p(dt.hour)}:${_p(dt.minute)}';

  String _p(int n) => n.toString().padLeft(2, '0');

  String _fmtDuration(int frameCount) {
    final totalSecs = (frameCount * 0.5).round();
    final m = totalSecs ~/ 60;
    final s = totalSecs % 60;
    return m > 0 ? '${m}m ${s}s' : '${s}s';
  }

  String _fmtSize(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).round()} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  // -------------------------------------------------------------------------
  // Build
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Recordings'),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: TextField(
              controller: _searchCtrl,
              decoration: InputDecoration(
                hintText: 'Search by date…',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _searchCtrl.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: _searchCtrl.clear,
                      )
                    : null,
                filled: true,
                border: const OutlineInputBorder(
                  borderSide: BorderSide.none,
                  borderRadius: BorderRadius.all(Radius.circular(28)),
                ),
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_all.isEmpty) {
      return const Center(child: Text('No recordings yet.'));
    }
    if (_filtered.isEmpty) {
      return const Center(child: Text('No recordings match.'));
    }
    return ListView.separated(
      itemCount: _filtered.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, i) => _buildTile(_filtered[i]),
    );
  }

  Widget _buildTile(_Session session) {
    final isExporting = _exportingPath == session.dir.path;
    return ListTile(
      title: Text(_fmtDate(session.startTime)),
      subtitle: Text(
        '${session.frameCount} frames · '
        '${_fmtDuration(session.frameCount)} · '
        '${_fmtSize(session.sizeBytes)}',
      ),
      trailing: isExporting
          ? const Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(height: 4),
                Text('Zipping…', style: TextStyle(fontSize: 10)),
              ],
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.share),
                  tooltip: 'Export as ZIP',
                  onPressed: () => _export(session),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  tooltip: 'Delete',
                  onPressed: () => _delete(session),
                ),
              ],
            ),
    );
  }
}
