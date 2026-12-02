import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:docx_to_text/docx_to_text.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfx/pdfx.dart';

const appName = 'Steinway';

void main() => runApp(const ReaderApp());

// Общие настройки. Пока хранятся в памяти до перезапуска приложения.
class AppSettings extends ChangeNotifier {
  ThemeMode themeMode = ThemeMode.system;
  Color seedColor = const Color(0xFF7560E8);
  double textScale = 1;
  bool glassNavigation = false;

  void changeTheme(ThemeMode value) {
    themeMode = value;
    notifyListeners();
  }

  void changeColor(Color value) {
    seedColor = value;
    notifyListeners();
  }

  void changeTextScale(double value) {
    textScale = value;
    notifyListeners();
  }

  void changeGlassNavigation(bool value) {
    glassNavigation = value;
    notifyListeners();
  }

  void reset() {
    themeMode = ThemeMode.system;
    seedColor = const Color(0xFF7560E8);
    textScale = 1;
    glassNavigation = false;
    notifyListeners();
  }
}

// Сохраняем системное увеличение текста и добавляем настройку приложения.
class ReaderTextScaler extends TextScaler {
  final TextScaler systemScaler;
  final double factor;

  const ReaderTextScaler(this.systemScaler, this.factor);

  @override
  double scale(double fontSize) => systemScaler.scale(fontSize) * factor;

  @override
  double get textScaleFactor => scale(14) / 14;
}

class ReaderApp extends StatefulWidget {
  const ReaderApp({super.key});

  @override
  State<ReaderApp> createState() => _ReaderAppState();
}

class _ReaderAppState extends State<ReaderApp> {
  final settings = AppSettings();
  final library = DocumentLibrary();

  @override
  void initState() {
    super.initState();
    library.load();
  }

  @override
  void dispose() {
    settings.dispose();
    library.dispose();
    super.dispose();
  }

  ThemeData makeTheme(Brightness brightness) {
    final colors = ColorScheme.fromSeed(
      seedColor: settings.seedColor,
      brightness: brightness,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: colors,
      scaffoldBackgroundColor: colors.surfaceContainerLowest,
      appBarTheme: AppBarTheme(
        backgroundColor: colors.surfaceContainerLowest,
        foregroundColor: colors.onSurface,
        surfaceTintColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: colors.surfaceContainer,
        indicatorColor: colors.secondaryContainer,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: settings,
      builder: (context, _) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: appName,
        themeMode: settings.themeMode,
        theme: makeTheme(Brightness.light),
        darkTheme: makeTheme(Brightness.dark),
        builder: (context, child) {
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(
              textScaler: ReaderTextScaler(media.textScaler, settings.textScale),
            ),
            child: child ?? const SizedBox.shrink(),
          );
        },
        home: HomeScreen(settings: settings, library: library),
      ),
    );
  }
}

class DocumentItem {
  final String id;
  final String name;
  final String format;
  final int byteSize;
  DateTime openedAt;
  int lastPage;
  // Новый ключ карточки при отмене удаления или восстановлении после ошибки.
  int dismissVersion = 0;

  DocumentItem({
    required this.id,
    required this.name,
    required this.format,
    required this.byteSize,
    required this.openedAt,
    this.lastPage = 1,
  });

  String get details {
    final size = byteSize < 1024 * 1024
        ? '${(byteSize / 1024).toStringAsFixed(0)} КБ'
        : '${(byteSize / (1024 * 1024)).toStringAsFixed(1)} МБ';
    return format == 'PDF'
        ? '$size · Страница $lastPage'
        : size;
  }

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'format': format,
    'byteSize': byteSize,
    'openedAt': openedAt.toIso8601String(),
    'lastPage': lastPage,
  };

  factory DocumentItem.fromJson(Map<String, dynamic> json) {
    final item = DocumentItem(
      id: json['id'] as String,
      name: json['name'] as String,
      format: json['format'] as String,
      byteSize: json['byteSize'] as int,
      openedAt: DateTime.parse(json['openedAt'] as String),
      lastPage: (json['lastPage'] as int?) ?? 1,
    );
    if (!RegExp(r'^\d+$').hasMatch(item.id) ||
        !['PDF', 'DOCX', 'TXT'].contains(item.format) ||
        item.byteSize < 1 || item.lastPage < 1) {
      throw const FormatException('Некорректная запись библиотеки.');
    }
    return item;
  }
}

class DocumentRemoval {
  final DocumentItem document;
  Future<void>? restoration;
  bool restored = false;
  bool finalized = false;

  DocumentRemoval(this.document);
}

// Копии выбранных документов и список библиотеки хранятся на телефоне.
class DocumentLibrary extends ChangeNotifier {
  final List<DocumentItem> _items = [];
  Directory? _directory;
  Future<void> _saveQueue = Future<void>.value();
  bool _disposed = false;
  bool isLoading = true;
  String? errorMessage;

  List<DocumentItem> get items => List.unmodifiable(_items);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  String pathFor(DocumentItem document) =>
      '${_directory!.path}${Platform.pathSeparator}'
      '${document.id}.${document.format.toLowerCase()}';

  Future<void> load() async {
    isLoading = true;
    errorMessage = null;
    _notify();
    try {
      final appDirectory = await getApplicationDocumentsDirectory();
      _directory = await Directory(
        '${appDirectory.path}${Platform.pathSeparator}steinway_library',
      ).create(recursive: true);
      final index = File('${_directory!.path}${Platform.pathSeparator}index.json');
      final loaded = <DocumentItem>[];
      if (await index.exists()) {
        final data = jsonDecode(await index.readAsString()) as List<dynamic>;
        for (final entry in data) {
          loaded.add(DocumentItem.fromJson(entry as Map<String, dynamic>));
        }
      }
      loaded.sort((a, b) => b.openedAt.compareTo(a.openedAt));
      _items
        ..clear()
        ..addAll(loaded);
      if (await index.exists()) {
        // Если приложение закрыли до окончания Snackbar, удалённые из индекса
        // копии дочищаются при следующем запуске. При ошибке индекса сюда не попадаем.
        try {
          await cleanupRemovedCopies();
        } catch (_) {}
      }
    } catch (_) {
      errorMessage = 'Не удалось загрузить библиотеку. Попробуй ещё раз.';
    } finally {
      isLoading = false;
      _notify();
    }
  }

  // Записываем снимки списка по очереди, чтобы записи не пересекались.
  Future<void> _save() {
    final snapshot = jsonEncode(_items.map((item) => item.toJson()).toList());
    final operation = _saveQueue.catchError((Object _) {}).then((_) async {
      final path = '${_directory!.path}${Platform.pathSeparator}index.json';
      final temporary = File('$path.tmp');
      await temporary.writeAsString(snapshot, flush: true);
      await temporary.rename(path);
    });
    _saveQueue = operation;
    return operation;
  }

  Future<DocumentItem> importFile(XFile source) async {
    if (isLoading || errorMessage != null || _directory == null) {
      throw StateError('Библиотека ещё не готова.');
    }
    final extension = source.name.split('.').last.toUpperCase();
    if (!['PDF', 'DOCX', 'TXT'].contains(extension)) {
      throw const FormatException('Поддерживаются PDF, DOCX и TXT.');
    }
    final item = DocumentItem(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      name: source.name,
      format: extension,
      byteSize: await source.length(),
      openedAt: DateTime.now(),
    );
    if (item.byteSize == 0) {
      throw const FormatException('Выбранный файл пуст.');
    }
    final target = File(pathFor(item));
    try {
      // Копируем потоком, не загружая весь PDF в память.
      await source.openRead().cast<List<int>>().pipe(target.openWrite());
      _items.insert(0, item);
      await _save();
      _notify();
      return item;
    } catch (_) {
      _items.remove(item);
      _notify();
      try { await _save(); } catch (_) {}
      // Удаляем только незавершённую копию внутри библиотеки приложения.
      try {
        if (await target.exists()) await target.delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> markOpened(DocumentItem item) async {
    item.openedAt = DateTime.now();
    _items.sort((a, b) => b.openedAt.compareTo(a.openedAt));
    _notify();
    await _save();
  }

  Future<void> savePage(DocumentItem item, int page) async {
    item.lastPage = page;
    _notify();
    await _save();
  }

  // Удаляем запись сразу, чтобы Dismissible не остался в списке после анимации.
  // Файл пока сохраняется: его можно вернуть кнопкой «Отменить».
  Future<DocumentRemoval?> removeDocument(DocumentItem document) async {
    final index = _items.indexWhere((item) => item.id == document.id);
    if (index < 0) return null;
    final removed = _items.removeAt(index);
    _notify();
    try {
      await _save();
      return DocumentRemoval(removed);
    } catch (_) {
      removed.dismissVersion++;
      _items.add(removed);
      _items.sort((a, b) => b.openedAt.compareTo(a.openedAt));
      _notify();
      // Компенсируем снимок, если параллельно записывалось другое изменение.
      try { await _save(); } catch (_) {}
      rethrow;
    }
  }

  Future<void> restoreDocument(DocumentRemoval removal) {
    return removal.restoration ??= restoreRemovedDocument(removal);
  }

  Future<void> restoreRemovedDocument(DocumentRemoval removal) async {
    if (removal.finalized) throw StateError('Копия уже удалена.');
    final document = removal.document;
    if (_items.any((item) => item.id == document.id)) {
      removal.restored = true;
      return;
    }
    if (!await File(pathFor(document)).exists()) {
      throw const FileSystemException('Копия документа недоступна.');
    }
    document.dismissVersion++;
    _items.add(document);
    _items.sort((a, b) => b.openedAt.compareTo(a.openedAt));
    _notify();
    try {
      await _save();
      removal.restored = true;
    } catch (_) {
      _items.removeWhere((item) => item.id == document.id);
      _notify();
      try { await _save(); } catch (_) {}
      rethrow;
    }
  }

  Future<void> finishRemoval(DocumentRemoval removal) async {
    // Закрытие Snackbar после нажатия «Отменить» может опередить запись индекса.
    final restoration = removal.restoration;
    if (restoration != null) {
      try { await restoration; } catch (_) {}
    }
    if (removal.restored || removal.finalized) return;
    final file = File(pathFor(removal.document));
    if (await file.exists()) await file.delete();
    removal.finalized = true;
  }

  Future<void> cleanupRemovedCopies() async {
    final existingNames = _items.map((item) =>
      '${item.id}.${item.format.toLowerCase()}',
    ).toSet();
    final ownedFileName = RegExp(r'^\d+\.(pdf|docx|txt)$');
    await for (final entry in _directory!.list(followLinks: false)) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (ownedFileName.hasMatch(name) && !existingNames.contains(name)) {
        try { await entry.delete(); } catch (_) {}
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class HomeScreen extends StatefulWidget {
  final AppSettings settings;
  final DocumentLibrary library;

  const HomeScreen({super.key, required this.settings, required this.library});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static const incomingPdfChannel = MethodChannel('steinway/incoming_pdf');
  final List<Map<String, dynamic>> incomingPdfs = [];
  bool incomingReady = false;
  bool collectingIncoming = false;
  bool collectIncomingAgain = false;
  bool processingIncoming = false;

  int selectedTab = 0;
  String selectedFormat = 'Все';
  bool importing = false;
  bool opening = false;

  ColorScheme get colors => Theme.of(context).colorScheme;

  Future<void> deleteDocument(DocumentItem document) async {
    final library = widget.library;
    try {
      final removal = await library.removeDocument(document);
      if (removal == null) return;
      if (!mounted) {
        await library.finishRemoval(removal);
        return;
      }
      final messenger = ScaffoldMessenger.of(context);
      // При новом удалении отменить можно последнюю операцию.
      messenger.removeCurrentSnackBar();
      final notice = messenger.showSnackBar(SnackBar(
        content: Text('«${document.name}» удалён из библиотеки',
            maxLines: 2, overflow: TextOverflow.ellipsis),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
        action: SnackBarAction(
          label: 'Отменить',
          onPressed: () async {
            try {
              await library.restoreDocument(removal);
            } catch (_) {
              if (mounted) showMessage('Не удалось восстановить документ.');
            }
          },
        ),
      ));
      // После закрытия уведомления удаляется только собственная копия Steinway.
      notice.closed.then((_) async {
        try {
          await library.finishRemoval(removal);
        } catch (_) {
          if (mounted) {
            showMessage('Документ убран из списка, но очистить его копию пока не удалось.');
          }
        }
      });
    } catch (_) {
      if (mounted) showMessage('Не удалось удалить документ. Он возвращён в библиотеку.');
    }
  }

  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) return;
    widget.library.addListener(processIncomingPdfs);
    incomingPdfChannel.setMethodCallHandler((call) async {
      if (call.method == 'incomingPdfAvailable') await collectIncomingPdfs();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      incomingReady = true;
      collectIncomingPdfs();
    });
  }

  @override
  void dispose() {
    if (Platform.isAndroid) {
      widget.library.removeListener(processIncomingPdfs);
      incomingPdfChannel.setMethodCallHandler(null);
    }
    super.dispose();
  }

  // Android сохраняет события до готовности Flutter. Забираем и начальный
  // документ, и PDF, переданные уже работающему приложению.
  Future<void> collectIncomingPdfs() async {
    if (!mounted || !Platform.isAndroid) return;
    if (collectingIncoming) {
      collectIncomingAgain = true;
      return;
    }
    collectingIncoming = true;
    try {
      do {
        collectIncomingAgain = false;
        final events = await incomingPdfChannel.invokeListMethod<dynamic>(
          'takePendingPdfs',
        );
        if (!mounted) return;
        for (final event in events ?? <dynamic>[]) {
          incomingPdfs.add(Map<String, dynamic>.from(event as Map));
        }
      } while (collectIncomingAgain && mounted);
    } on MissingPluginException {
      // Выбор через кнопку продолжает работать до подключения MainActivity.kt.
    } catch (_) {
      if (mounted && incomingReady) {
        showMessage('Не удалось получить PDF из другого приложения.');
      }
    } finally {
      collectingIncoming = false;
    }
    if (!mounted || !incomingReady || incomingPdfs.isEmpty) return;
    // Новый внешний запрос открывает новый файл вместо прежнего просмотрщика.
    Navigator.of(context).popUntil((route) => route.isFirst);
    processIncomingPdfs();
  }

  Future<void> processIncomingPdfs() async {
    if (!mounted || !incomingReady || processingIncoming || importing || opening ||
        widget.library.isLoading || widget.library.errorMessage != null) return;
    processingIncoming = true;
    try {
      while (mounted && incomingPdfs.isNotEmpty) {
        final event = incomingPdfs.removeAt(0);
        final error = event['error'] as String?;
        if (error != null) {
          showMessage(error);
          continue;
        }
        final id = event['id'] as String;
        DocumentItem? document;
        setState(() {
          importing = true;
          selectedTab = 1;
        });
        try {
          document = await widget.library.importFile(XFile(
            event['path'] as String,
            name: event['name'] as String,
          ));
        } catch (_) {
          if (mounted) {
            showMessage('Не удалось добавить переданный PDF в библиотеку.');
          }
        } finally {
          // Удаляется временная копия Android; оригинал в мессенджере остаётся.
          try {
            await incomingPdfChannel.invokeMethod<void>(
              'releaseIncomingPdf', {'id': id},
            );
          } catch (_) {}
          if (mounted) setState(() => importing = false);
        }
        // Если пришло несколько запросов подряд, сохраняем все документы,
        // а показываем последний выбранный пользователем PDF.
        if (mounted && document != null && incomingPdfs.isEmpty) {
          await openDocument(document);
        }
      }
    } finally {
      processingIncoming = false;
    }
  }

  Future<void> pickDocument() async {
    if (importing || opening || widget.library.isLoading ||
        widget.library.errorMessage != null) return;
    setState(() => importing = true);
    DocumentItem? document;
    try {
      const group = XTypeGroup(
        label: 'Документы',
        extensions: ['pdf', 'docx', 'txt'],
        mimeTypes: [
          'application/pdf',
          'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
          'text/plain',
        ],
      );
      final source = await openFile(acceptedTypeGroups: [group]);
      if (source == null || !mounted) return;
      document = await widget.library.importFile(source);
    } on FormatException catch (error) {
      if (mounted) showMessage(error.message);
    } catch (_) {
      if (mounted) {
        showMessage('Не удалось добавить файл. Проверь доступ к нему и свободное место.');
      }
    } finally {
      if (mounted) {
        setState(() => importing = false);
        processIncomingPdfs();
      }
    }
    if (document != null && mounted) await openDocument(document);
  }

  Future<void> openDocument(DocumentItem document) async {
    if (opening || importing) return;
    setState(() => opening = true);
    try {
      final path = widget.library.pathFor(document);
      if (!await File(path).exists()) {
        if (mounted) showMessage('Копия файла недоступна. Добавь оригинал ещё раз.');
        return;
      }
      try {
        await widget.library.markOpened(document);
      } catch (_) {
        if (mounted) showMessage('Не удалось сохранить список недавних файлов.');
      }
      if (!mounted) return;
      // Если во время подготовки пришёл новый внешний запрос, показываем его.
      if (incomingPdfs.isNotEmpty) return;
      var lastPage = document.lastPage;
      await Navigator.of(context).push<void>(MaterialPageRoute<void>(
        builder: (_) => document.format == 'PDF'
            ? PdfReaderScreen(
                path: path,
                name: document.name,
                initialPage: document.lastPage,
                onPageChanged: (page) => lastPage = page,
              )
            : TextReaderScreen(
                path: path,
                name: document.name,
                isDocx: document.format == 'DOCX',
                settings: widget.settings,
              ),
      ));
      if (document.format == 'PDF') {
        try {
          await widget.library.savePage(document, lastPage);
        } catch (_) {
          if (mounted) showMessage('Не удалось сохранить страницу чтения.');
        }
      }
    } catch (_) {
      if (mounted) showMessage('Не удалось открыть файл. Попробуй добавить его ещё раз.');
    } finally {
      if (mounted) {
        setState(() => opening = false);
        processIncomingPdfs();
      }
    }
  }

  void showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
      ));
  }

  void openPersonalization() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PersonalizationScreen(settings: widget.settings),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final titles = [appName, 'Библиотека', 'Настройки'];
    return AnimatedBuilder(
      animation: Listenable.merge([widget.settings, widget.library]),
      builder: (context, _) => Scaffold(
        // Контент прокручивается за стеклом: размывается настоящий фон.
        extendBody: widget.settings.glassNavigation,
        appBar: AppBar(
          title: Text(
            titles[selectedTab],
            style: const TextStyle(fontWeight: FontWeight.w800),
          ),
          actions: [
            if (selectedTab == 1)
              IconButton(
                tooltip: 'Добавить документ',
                icon: const Icon(Icons.note_add_outlined),
                onPressed: importing || opening || widget.library.isLoading ||
                    widget.library.errorMessage != null ? null : pickDocument,
              ),
            IconButton(
              tooltip: 'Размер текста',
              icon: const Icon(Icons.text_fields_rounded),
              onPressed: () => showTextSettings(context, widget.settings),
            ),
            if (selectedTab != 2)
              IconButton(
                tooltip: 'Настройки',
                icon: const Icon(Icons.settings_outlined),
                onPressed: () => setState(() => selectedTab = 2),
              ),
            const SizedBox(width: 8),
          ],
        ),
        body: switch (selectedTab) {
          0 => buildHome(),
          1 => buildLibrary(),
          _ => buildSettings(),
        },
        bottomNavigationBar: ReaderNavigationBar(
          glass: widget.settings.glassNavigation,
          selectedIndex: selectedTab,
          onDestinationSelected: (index) => setState(() => selectedTab = index),
        ),
      ),
    );
  }

  Widget page(String name, List<Widget> children) {
    // Builder получает от Scaffold отступ под плавающей панелью.
    // Последний документ можно прокрутить полностью выше стекла.
    return Builder(
      builder: (pageContext) => SafeArea(
        top: false,
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              key: PageStorageKey(name),
              padding: EdgeInsets.fromLTRB(
                20,
                20,
                20,
                32 + (widget.settings.glassNavigation
                    ? MediaQuery.paddingOf(pageContext).bottom
                    : 0),
              ),
              children: children,
            ),
          ),
        ),
      ),
    );
  }

  Widget heading(String title) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Text(title,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                )),
      );

  Widget buildHome() => page('home', [
        Text('Твои документы.\nВсегда под рукой.',
            style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.8,
                )),
        const SizedBox(height: 12),
        Text('Открой нужное и погрузись в чтение.',
            style: TextStyle(color: colors.onSurfaceVariant, height: 1.5)),
        const SizedBox(height: 24),
        buildOpenCard(),
        const SizedBox(height: 30),
        heading('Недавние документы'),
        ...buildDocuments(recent: true),
      ]);

  Widget buildOpenCard() => Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(28),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [colors.primaryContainer, colors.secondaryContainer],
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.auto_stories_rounded,
                size: 36, color: colors.onPrimaryContainer),
            const SizedBox(height: 20),
            Text('С чего начнём?',
                style: TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                    color: colors.onPrimaryContainer)),
            const SizedBox(height: 8),
            Text('PDF, DOCX и TXT.\nЧитай файлы прямо на телефоне.',
                style: TextStyle(
                    height: 1.6, color: colors.onPrimaryContainer)),
            const SizedBox(height: 22),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: importing || opening || widget.library.isLoading ||
                    widget.library.errorMessage != null ? null : pickDocument,
                icon: importing
                    ? const SizedBox(
                        width: 20, height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.add_rounded),
                label: Text(importing ? 'Добавляем файл…' : 'Открыть документ'),
                style: FilledButton.styleFrom(
                    padding: const EdgeInsets.all(16),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16))),
              ),
            ),
          ],
        ),
      );

  Widget buildLibrary() => page('library', [
        heading('Все документы'),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: ['Все', 'PDF', 'DOCX', 'TXT']
              .map((format) => ChoiceChip(
                    label: Text(format),
                    selected: selectedFormat == format,
                    onSelected: (_) => setState(() => selectedFormat = format),
                  ))
              .toList(),
        ),
        const SizedBox(height: 20),
        ...buildDocuments(),
      ]);

  List<Widget> buildDocuments({bool recent = false}) {
    if (widget.library.isLoading) {
      return [const Padding(
        padding: EdgeInsets.all(32),
        child: Center(child: CircularProgressIndicator()),
      )];
    }
    if (widget.library.errorMessage != null) {
      return [
        Text(widget.library.errorMessage!),
        const SizedBox(height: 8),
        TextButton.icon(
          onPressed: widget.library.load,
          icon: const Icon(Icons.refresh_rounded),
          label: const Text('Попробовать снова'),
        ),
      ];
    }
    final documents = widget.library.items.where((document) =>
        recent || selectedFormat == 'Все' || document.format == selectedFormat);
    if (documents.isEmpty) {
      return [
        Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Column(children: [
            Icon(Icons.folder_open_rounded, size: 40, color: colors.primary),
            const SizedBox(height: 12),
            Text('Пока нет документов',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              recent || selectedFormat == 'Все'
                  ? 'Выбери первый файл — он появится в библиотеке.'
                  : 'Здесь появятся добавленные файлы $selectedFormat.',
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.onSurfaceVariant, height: 1.5),
            ),
            if (!recent) ...[
              const SizedBox(height: 12),
              TextButton.icon(
                onPressed: importing || opening ? null : pickDocument,
                icon: const Icon(Icons.add_rounded),
                label: const Text('Добавить документ'),
              ),
            ],
          ]),
        ),
      ];
    }
    return (recent ? documents.take(3) : documents)
        .map(buildDocumentCard).toList();
  }

  Widget buildDocumentCard(DocumentItem document) {
    return DocumentTile(
      key: ValueKey('${document.id}:${document.dismissVersion}'),
      document: document,
      onOpen: opening || importing ? null : () => openDocument(document),
      onDelete: opening || importing ? null : () => deleteDocument(document),
    );
  }

  Widget buildSettings() => page('settings', [
        heading('Настрой $appName под себя'),
        settingsTile(
          icon: Icons.palette_outlined,
          title: 'Персонализация',
          subtitle: 'Тема, цвета и навигация',
          onTap: openPersonalization,
        ),
        const SizedBox(height: 12),
        settingsTile(
          icon: Icons.text_fields_rounded,
          title: 'Размер текста',
          subtitle: 'Настрой удобный размер интерфейса',
          onTap: () => showTextSettings(context, widget.settings),
        ),
        const SizedBox(height: 24),
        const Text(appName, style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Text('Твоё пространство для документов.',
            style: TextStyle(color: colors.onSurfaceVariant)),
      ]);

  Widget settingsTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) => Material(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding: const EdgeInsets.all(16),
          leading: Icon(icon, color: colors.primary),
          title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text(subtitle),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: onTap,
        ),
      );
}

// Одна карточка используется и на главной, и в библиотеке.
class DocumentTile extends StatefulWidget {
  final DocumentItem document;
  final VoidCallback? onOpen;
  final VoidCallback? onDelete;

  const DocumentTile({
    super.key,
    required this.document,
    required this.onOpen,
    required this.onDelete,
  });

  @override
  State<DocumentTile> createState() => _DocumentTileState();
}

class _DocumentTileState extends State<DocumentTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController removalAnimation;
  late final Animation<Offset> slide;
  late final Animation<double> collapse;
  late final Animation<double> fade;
  bool removingWithButton = false;
  VoidCallback? acceptedSwipeDeletion;

  @override
  void initState() {
    super.initState();
    removalAnimation = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 380),
    );
    slide = Tween<Offset>(begin: Offset.zero, end: const Offset(-1.1, 0))
        .animate(CurvedAnimation(parent: removalAnimation,
            curve: const Interval(0, 0.7, curve: Curves.easeInOutCubic)));
    collapse = Tween<double>(begin: 1, end: 0).animate(CurvedAnimation(
      parent: removalAnimation,
      curve: const Interval(0.5, 1, curve: Curves.easeInOutCubic),
    ));
    fade = Tween<double>(begin: 1, end: 0).animate(CurvedAnimation(
      parent: removalAnimation,
      curve: const Interval(0.15, 0.8, curve: Curves.easeOut),
    ));
  }

  @override
  void dispose() {
    removalAnimation.dispose();
    super.dispose();
  }

  Future<void> deleteWithButton() async {
    final delete = widget.onDelete;
    if (delete == null || removingWithButton) return;
    setState(() => removingWithButton = true);
    try {
      await removalAnimation.forward().orCancel;
      if (mounted) delete();
    } catch (_) {
      // Например, карточка была убрана при переключении вкладки.
      if (mounted) {
        removalAnimation.reset();
        setState(() => removingWithButton = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final document = widget.document;
    final isPdf = document.format == 'PDF';
    return SizeTransition(
      sizeFactor: collapse,
      axisAlignment: -1,
      child: FadeTransition(
        opacity: fade,
        child: SlideTransition(
          position: slide,
          child: Dismissible(
            key: ValueKey('swipe:${document.id}:${document.dismissVersion}'),
            direction: widget.onDelete == null || removingWithButton
                ? DismissDirection.none : DismissDirection.endToStart,
            movementDuration: const Duration(milliseconds: 260),
            resizeDuration: const Duration(milliseconds: 220),
            dismissThresholds: const {DismissDirection.endToStart: 0.4},
            confirmDismiss: (_) async {
              if (widget.onDelete == null || removingWithButton) return false;
              acceptedSwipeDeletion = widget.onDelete;
              return true;
            },
            onDismissed: (_) => acceptedSwipeDeletion?.call(),
            background: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Container(
                alignment: Alignment.centerRight,
                padding: const EdgeInsets.symmetric(horizontal: 24),
                decoration: BoxDecoration(
                  color: colors.errorContainer,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.delete_outline_rounded, color: colors.onErrorContainer),
                  const SizedBox(width: 8),
                  Text('Удалить', style: TextStyle(
                    color: colors.onErrorContainer, fontWeight: FontWeight.w700,
                  )),
                ]),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Material(
                color: colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(20),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  contentPadding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
                  onTap: removingWithButton ? null : widget.onOpen,
                  leading: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isPdf ? colors.primaryContainer : colors.tertiaryContainer,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Icon(
                      isPdf ? Icons.picture_as_pdf_outlined : Icons.description_outlined,
                      color: isPdf ? colors.onPrimaryContainer : colors.onTertiaryContainer,
                    ),
                  ),
                  title: Text(document.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text('${document.format} · ${document.details}',
                      style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
                    ),
                  ),
                  trailing: IconButton(
                    tooltip: 'Удалить из библиотеки',
                    icon: const Icon(Icons.delete_outline_rounded),
                    color: colors.onSurfaceVariant,
                    onPressed: widget.onDelete == null || removingWithButton
                        ? null : deleteWithButton,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// PDF отображается настоящими страницами, с масштабированием двумя пальцами.
class PdfReaderScreen extends StatefulWidget {
  final String path;
  final String name;
  final int initialPage;
  final ValueChanged<int> onPageChanged;

  const PdfReaderScreen({
    super.key,
    required this.path,
    required this.name,
    required this.initialPage,
    required this.onPageChanged,
  });

  @override
  State<PdfReaderScreen> createState() => _PdfReaderScreenState();
}

class _PdfReaderScreenState extends State<PdfReaderScreen> {
  static const minZoom = 1.0;
  static const maxZoom = 8.0;
  static const pagePadding = 10.0;

  late final PdfControllerPinch controller;
  late final Widget pdfView;
  late int currentPage;
  int? pageCount;
  double? draggedPage;
  int zoomPercent = 100;
  bool changingView = false;
  bool pageDialogOpen = false;
  bool hasError = false;

  bool get ready => pageCount != null && pageCount! > 0 &&
      !hasError && !changingView && !pageDialogOpen;

  @override
  void initState() {
    super.initState();
    currentPage = widget.initialPage;
    controller = PdfControllerPinch(
      document: PdfDocument.openFile(widget.path),
      initialPage: widget.initialPage,
    );
    controller.addListener(updateZoomIndicator);
    // Ползунок и индикатор масштаба обновляются без пересоздания просмотрщика.
    pdfView = buildPdfView();
  }

  void updateZoomIndicator() {
    final percent = (controller.zoomRatio * 100).round();
    if (mounted && percent != zoomPercent) {
      setState(() => zoomPercent = percent);
    }
  }

  void updateCurrentPage(int page) {
    if (!mounted) return;
    if (page != currentPage) setState(() => currentPage = page);
    widget.onPageChanged(page);
  }

  Widget buildPdfView() => PdfViewPinch(
    controller: controller,
    minScale: minZoom,
    maxScale: maxZoom,
    padding: pagePadding,
    backgroundDecoration: const BoxDecoration(color: Colors.white),
    onDocumentLoaded: (document) {
      if (!mounted) return;
      setState(() {
        pageCount = document.pagesCount;
        hasError = document.pagesCount < 1;
      });
    },
    onDocumentError: (_) {
      if (mounted) setState(() => hasError = true);
    },
    onPageChanged: updateCurrentPage,
    builders: PdfViewPinchBuilders<DefaultBuilderOptions>(
      options: const DefaultBuilderOptions(),
      documentLoaderBuilder: (_) => const Center(
        child: CircularProgressIndicator(),
      ),
      pageLoaderBuilder: (_) => const Center(
        child: CircularProgressIndicator(),
      ),
      errorBuilder: (_, error) => const ReaderMessage(
        title: 'Не удалось прочитать PDF',
        message: 'Файл может быть повреждён или защищён паролем. '
            'Попробуй открыть другой документ.',
      ),
    ),
  );

  @override
  void dispose() {
    controller.removeListener(updateZoomIndicator);
    controller.dispose();
    super.dispose();
  }

  Future<void> goToPage(int page, {bool instant = false}) async {
    if (!ready || page < 1 || page > pageCount!) return;
    setState(() => changingView = true);
    try {
      await controller.animateToPage(
        pageNumber: page,
        // Для дальнего перехода не прокручиваем все промежуточные страницы.
        duration: instant ? Duration.zero : const Duration(milliseconds: 180),
        curve: Curves.easeInOut,
      );
      updateCurrentPage(page);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Не удалось перейти к странице.')),
        );
      }
    } finally {
      if (mounted) setState(() => changingView = false);
    }
  }

  Future<void> showPageDialog() async {
    if (!ready || draggedPage != null) return;
    setState(() => pageDialogOpen = true);
    int? selectedPage;
    try {
      selectedPage = await showDialog<int>(
        context: context,
        builder: (_) => PdfPageDialog(
          currentPage: currentPage,
          pageCount: pageCount!,
        ),
      );
    } finally {
      if (mounted) setState(() => pageDialogOpen = false);
    }
    if (mounted && selectedPage != null) {
      await goToPage(selectedPage, instant: true);
    }
  }

  Future<void> changeZoom(double multiplier) async {
    if (!ready || draggedPage != null) return;
    setState(() => changingView = true);
    try {
      final oldScale = controller.zoomRatio;
      final nextScale = (oldScale * multiplier).clamp(minZoom, maxZoom).toDouble();
      if ((nextScale - oldScale).abs() < 0.001) return;

      final viewSize = controller.viewRect.size;
      final center = controller.toScene(viewSize.center(Offset.zero));
      final ratio = nextScale / oldScale;

      // Меняем масштаб вокруг центра видимой области, сохраняя место чтения.
      final aroundCenter = Matrix4.identity()
        ..setEntry(0, 0, ratio)
        ..setEntry(1, 1, ratio)
        ..setEntry(0, 3, center.dx * (1 - ratio))
        ..setEntry(1, 3, center.dy * (1 - ratio));
      final destination = controller.value * aroundCenter;

      // При уменьшении не даём документу уйти за края экрана.
      final minX = -viewSize.width * (nextScale - 1);
      destination.setEntry(0, 3,
        destination.entry(0, 3).clamp(minX, 0.0).toDouble(),
      );
      final lastPage = controller.getPageRect(pageCount!);
      if (lastPage != null) {
        final bottom = viewSize.height - (lastPage.bottom + pagePadding) * nextScale;
        final minY = bottom < 0 ? bottom : 0.0;
        destination.setEntry(1, 3,
          destination.entry(1, 3).clamp(minY, 0.0).toDouble(),
        );
      }
      await controller.goTo(
        destination: destination,
        duration: const Duration(milliseconds: 180),
      );
      if (mounted) updateCurrentPage(controller.page);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Не удалось изменить масштаб.')),
        );
      }
    } finally {
      if (mounted) setState(() => changingView = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final controlsReady = ready && draggedPage == null;
    final count = pageCount != null && pageCount! > 0 ? pageCount! : 1;
    final sliderPage = (draggedPage ?? currentPage.toDouble())
        .clamp(1.0, count.toDouble()).toDouble();
    return Scaffold(
      backgroundColor: colors.surfaceContainer,
      appBar: AppBar(
        title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Уменьшить масштаб',
            icon: const Icon(Icons.zoom_out_rounded),
            onPressed: controlsReady && zoomPercent > minZoom * 100
                ? () => changeZoom(1 / 1.25) : null,
          ),
          IconButton(
            tooltip: 'Увеличить масштаб',
            icon: const Icon(Icons.zoom_in_rounded),
            onPressed: controlsReady && zoomPercent < maxZoom * 100
                ? () => changeZoom(1.25) : null,
          ),
          IconButton(
            tooltip: 'Вписать страницу',
            icon: const Icon(Icons.fit_screen_rounded),
            onPressed: controlsReady ? () => goToPage(currentPage) : null,
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            ignoring: changingView || draggedPage != null,
            child: pdfView,
          ),
          if (pageCount != null && !hasError)
            Positioned(
              top: 12,
              right: 12,
              child: IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerHigh.withAlpha(235),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Text('$zoomPercent %', style: const TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w700,
                  )),
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar: Material(
        color: colors.surfaceContainerLow,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (pageCount != null && !hasError) ...[
                Row(children: [
                  Expanded(child: Text('Быстрая прокрутка', style: TextStyle(
                    fontSize: 12, color: colors.onSurfaceVariant,
                  ))),
                  const SizedBox(width: 8),
                  Text('Стр. ${sliderPage.round()}', style: TextStyle(
                    fontSize: 12, color: colors.primary,
                    fontWeight: FontWeight.w600,
                  )),
                ]),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                  ),
                  child: Slider(
                    value: sliderPage,
                    min: 1,
                    max: count.toDouble(),
                    label: 'Страница ${sliderPage.round()} из $count',
                    semanticFormatterCallback: (value) =>
                        'Страница ${value.round()} из $count',
                    onChanged: ready && count > 1
                        ? (value) => setState(() => draggedPage = value.roundToDouble())
                        : null,
                    onChangeEnd: ready && count > 1 ? (value) {
                      setState(() => draggedPage = null);
                      goToPage(value.round(), instant: true);
                    } : null,
                  ),
                ),
              ],
              Row(children: [
                IconButton(
                  tooltip: 'Предыдущая страница',
                  onPressed: controlsReady && currentPage > 1
                      ? () => goToPage(currentPage - 1) : null,
                  icon: const Icon(Icons.chevron_left_rounded),
                ),
                Expanded(child: TextButton(
                  onPressed: controlsReady ? showPageDialog : null,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(
                      hasError ? 'Документ недоступен' : pageCount == null
                          ? 'Загрузка…' : '$currentPage / $pageCount',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    if (pageCount != null && !hasError)
                      const Text('Перейти на страницу…',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 11)),
                  ]),
                )),
                IconButton(
                  tooltip: 'Следующая страница',
                  onPressed: controlsReady && currentPage < pageCount!
                      ? () => goToPage(currentPage + 1) : null,
                  icon: const Icon(Icons.chevron_right_rounded),
                ),
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}

// Поле живёт в отдельном виджете: контроллер очищается при закрытии диалога.
class PdfPageDialog extends StatefulWidget {
  final int currentPage;
  final int pageCount;

  const PdfPageDialog({
    super.key,
    required this.currentPage,
    required this.pageCount,
  });

  @override
  State<PdfPageDialog> createState() => _PdfPageDialogState();
}

class _PdfPageDialogState extends State<PdfPageDialog> {
  final formKey = GlobalKey<FormState>();
  late final TextEditingController input;

  @override
  void initState() {
    super.initState();
    input = TextEditingController(text: '${widget.currentPage}');
    input.selection = TextSelection(baseOffset: 0, extentOffset: input.text.length);
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  void submit() {
    if (formKey.currentState!.validate()) {
      Navigator.of(context).pop(int.parse(input.text.trim()));
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Перейти на страницу'),
    content: Form(
      key: formKey,
      child: TextFormField(
        controller: input,
        autofocus: true,
        keyboardType: TextInputType.number,
        textInputAction: TextInputAction.go,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: InputDecoration(
          labelText: 'Номер страницы',
          helperText: 'От 1 до ${widget.pageCount}',
          prefixIcon: const Icon(Icons.find_in_page_outlined),
          border: const OutlineInputBorder(),
        ),
        validator: (value) {
          final page = int.tryParse(value?.trim() ?? '');
          if (page == null || page < 1 || page > widget.pageCount) {
            return 'Введи число от 1 до ${widget.pageCount}';
          }
          return null;
        },
        onFieldSubmitted: (_) => submit(),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Отмена'),
      ),
      FilledButton(onPressed: submit, child: const Text('Перейти')),
    ],
  );
}

// Тяжёлая распаковка DOCX выполняется отдельно от отрисовки интерфейса.
String extractDocxText(Uint8List bytes) =>
    docxToText(bytes, handleNumbering: true);

class TextReaderScreen extends StatefulWidget {
  final String path;
  final String name;
  final bool isDocx;
  final AppSettings settings;

  const TextReaderScreen({
    super.key,
    required this.path,
    required this.name,
    required this.isDocx,
    required this.settings,
  });

  @override
  State<TextReaderScreen> createState() => _TextReaderScreenState();
}

class _TextReaderScreenState extends State<TextReaderScreen> {
  late Future<String> text;
  final scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    text = loadText();
  }

  @override
  void dispose() {
    scrollController.dispose();
    super.dispose();
  }

  Future<String> loadText() async {
    final file = File(widget.path);
    if (await file.length() > 20 * 1024 * 1024) {
      throw const FormatException(
        'Для текстового режима выбери файл размером до 20 МБ.',
      );
    }
    final bytes = await file.readAsBytes();
    if (widget.isDocx) return compute(extractDocxText, bytes);
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw const FormatException(
        'Не удалось прочитать кодировку TXT. Сохрани файл в UTF-8.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Размер текста',
            icon: const Icon(Icons.text_fields_rounded),
            onPressed: () => showTextSettings(context, widget.settings),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(children: [
          if (widget.isDocx)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              color: colors.secondaryContainer,
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.info_outline_rounded,
                    size: 20, color: colors.onSecondaryContainer),
                const SizedBox(width: 10),
                Expanded(child: Text(
                  'Текстовый режим DOCX: оформление Word и изображения '
                  'не отображаются.',
                  style: TextStyle(color: colors.onSecondaryContainer, fontSize: 12),
                )),
              ]),
            ),
          Expanded(
            child: FutureBuilder<String>(
              future: text,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  final error = snapshot.error;
                  return ReaderMessage(
                    title: 'Не удалось прочитать документ',
                    message: error is FormatException ? error.message
                        : 'Файл недоступен, повреждён или имеет неподдерживаемый формат.',
                    onRetry: () => setState(() => text = loadText()),
                  );
                }
                final content = snapshot.data ?? '';
                if (content.trim().isEmpty) {
                  return const ReaderMessage(
                    title: 'Текст не найден',
                    message: 'Документ пуст или содержит только изображения.',
                  );
                }
                return Scrollbar(
                  controller: scrollController,
                  child: SingleChildScrollView(
                    controller: scrollController,
                    padding: const EdgeInsets.all(24),
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 720),
                        child: SelectionArea(child: Text(content,
                          style: const TextStyle(fontSize: 17, height: 1.75),
                        )),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ]),
      ),
    );
  }
}

class ReaderMessage extends StatelessWidget {
  final String title;
  final String message;
  final VoidCallback? onRetry;

  const ReaderMessage({
    super.key,
    required this.title,
    required this.message,
    this.onRetry,
  });

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(28),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.description_outlined,
            size: 48, color: Theme.of(context).colorScheme.primary),
        const SizedBox(height: 16),
        Text(title, textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 12),
        Text(message, textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant, height: 1.5,
            )),
        if (onRetry != null) ...[
          const SizedBox(height: 16),
          OutlinedButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Попробовать снова'),
          ),
        ],
      ]),
    ),
  );
}

// Одна и та же навигация в обычном и стеклянном оформлении.
class ReaderNavigationBar extends StatelessWidget {
  final bool glass;
  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;

  const ReaderNavigationBar({
    super.key,
    required this.glass,
    required this.selectedIndex,
    required this.onDestinationSelected,
  });

  static const destinations = [
    NavigationDestination(
      icon: Icon(Icons.home_outlined),
      selectedIcon: Icon(Icons.home_rounded),
      label: 'Главная',
    ),
    NavigationDestination(
      icon: Icon(Icons.folder_outlined),
      selectedIcon: Icon(Icons.folder_rounded),
      label: 'Библиотека',
    ),
    NavigationDestination(
      icon: Icon(Icons.settings_outlined),
      selectedIcon: Icon(Icons.settings_rounded),
      label: 'Настройки',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    if (!glass) {
      return NavigationBar(
        selectedIndex: selectedIndex,
        onDestinationSelected: onDestinationSelected,
        destinations: destinations,
      );
    }

    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(32);

    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: radius,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withAlpha(isDark ? 60 : 22),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            // Ограничиваем размывание границами самой панели.
            child: ClipRRect(
              borderRadius: radius,
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: radius,
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        colors.surface.withAlpha(isDark ? 165 : 190),
                        colors.surface.withAlpha(isDark ? 110 : 125),
                      ],
                    ),
                    border: Border.all(
                      color: Colors.white.withAlpha(isDark ? 55 : 200),
                    ),
                  ),
                  // Внешний SafeArea уже учитывает системную область снизу.
                  child: MediaQuery.removePadding(
                    context: context,
                    removeBottom: true,
                    child: NavigationBar(
                      height: 74,
                      backgroundColor: Colors.transparent,
                      surfaceTintColor: Colors.transparent,
                      shadowColor: Colors.transparent,
                      elevation: 0,
                      indicatorColor: colors.secondaryContainer.withAlpha(185),
                      selectedIndex: selectedIndex,
                      onDestinationSelected: onDestinationSelected,
                      destinations: destinations,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class PersonalizationScreen extends StatelessWidget {
  final AppSettings settings;

  const PersonalizationScreen({super.key, required this.settings});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: settings,
      builder: (context, _) {
        final colors = Theme.of(context).colorScheme;
        final effectiveTheme = settings.themeMode == ThemeMode.system
            ? (MediaQuery.platformBrightnessOf(context) == Brightness.dark
                ? ThemeMode.dark
                : ThemeMode.light)
            : settings.themeMode;
        final red = (settings.seedColor.r * 255).round();
        final green = (settings.seedColor.g * 255).round();
        final blue = (settings.seedColor.b * 255).round();
        final hex = (settings.seedColor.toARGB32() & 0xFFFFFF)
            .toRadixString(16).padLeft(6, '0').toUpperCase();
        const presets = {
          'Лаванда': Color(0xFF7560E8),
          'Океан': Color(0xFF2878D0),
          'Мята': Color(0xFF14806A),
          'Роза': Color(0xFFCB4C7B),
          'Янтарь': Color(0xFFAD6500),
          'Графит': Color(0xFF606575),
        };

        return Scaffold(
          appBar: AppBar(title: const Text('Персонализация')),
          body: SafeArea(
            top: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                  children: [
                    PersonalizationCard(
                      number: 1,
                      icon: Icons.brightness_6_outlined,
                      title: 'Оформление',
                      description: 'Выбери комфортную тему приложения.',
                      child: Column(
                        children: [
                          PersonalizationChoices(
                            children: [
                              PersonalizationChoice(
                                icon: Icons.light_mode_outlined,
                                label: 'Светлое',
                                selected: effectiveTheme == ThemeMode.light,
                                onTap: () => settings.changeTheme(ThemeMode.light),
                              ),
                              PersonalizationChoice(
                                icon: Icons.dark_mode_outlined,
                                label: 'Тёмное',
                                selected: effectiveTheme == ThemeMode.dark,
                                onTap: () => settings.changeTheme(ThemeMode.dark),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          SwitchListTile.adaptive(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Как на телефоне'),
                            subtitle: const Text('Переключать тему автоматически'),
                            value: settings.themeMode == ThemeMode.system,
                            onChanged: (value) => settings.changeTheme(
                              value ? ThemeMode.system : effectiveTheme,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PersonalizationCard(
                      number: 2,
                      icon: Icons.blur_on_rounded,
                      title: 'Навигация',
                      description: 'Эффект стекла на нижней панели навигации.',
                      child: PersonalizationChoices(
                        children: [
                          PersonalizationChoice(
                            icon: Icons.blur_off_rounded,
                            label: 'Выключить',
                            selected: !settings.glassNavigation,
                            onTap: () => settings.changeGlassNavigation(false),
                          ),
                          PersonalizationChoice(
                            icon: Icons.blur_on_rounded,
                            label: 'Включить',
                            selected: settings.glassNavigation,
                            onTap: () => settings.changeGlassNavigation(true),
                          ),
                        ],
                      ),
                    ),
                    PersonalizationCard(
                      number: 3,
                      icon: Icons.palette_outlined,
                      title: 'Акцентный цвет',
                      description: 'Готовые оттенки для кнопок и других элементов.',
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (final entry in presets.entries)
                            ChoiceChip(
                              avatar: CircleAvatar(backgroundColor: entry.value),
                              label: Text(entry.key),
                              showCheckmark: false,
                              selected: settings.seedColor == entry.value,
                              onSelected: (_) => settings.changeColor(entry.value),
                            ),
                        ],
                      ),
                    ),
                    PersonalizationCard(
                      number: 4,
                      icon: Icons.tune_rounded,
                      title: 'Свой цвет',
                      description: 'Создай свой оттенок с помощью ползунков.',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 48,
                                height: 48,
                                decoration: BoxDecoration(
                                  color: settings.seedColor,
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(color: colors.outlineVariant),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Текущий оттенок', style: TextStyle(
                                      color: colors.onSurfaceVariant,
                                      fontSize: 12,
                                    )),
                                    const SizedBox(height: 4),
                                    SelectableText('#$hex', style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                    )),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 24),
                          colorSlider(context, 'Красный', red, (value) =>
                              settings.changeColor(Color.fromARGB(255, value, green, blue))),
                          const SizedBox(height: 8),
                          colorSlider(context, 'Зелёный', green, (value) =>
                              settings.changeColor(Color.fromARGB(255, red, value, blue))),
                          const SizedBox(height: 8),
                          colorSlider(context, 'Синий', blue, (value) =>
                              settings.changeColor(Color.fromARGB(255, red, green, value))),
                          const SizedBox(height: 16),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: colors.primaryContainer,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Text('Так выглядит выбранная палитра.',
                              style: TextStyle(color: colors.onPrimaryContainer),
                            ),
                          ),
                        ],
                      ),
                    ),
                    PersonalizationCard(
                      number: 5,
                      icon: Icons.restart_alt_rounded,
                      title: 'Сброс настроек',
                      description: 'Вернуть исходную тему, цвет, навигацию и размер текста.',
                      child: SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: settings.reset,
                          icon: const Icon(Icons.restart_alt_rounded),
                          label: const Text('Вернуть исходные настройки'),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.all(16),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget colorSlider(BuildContext context, String label, int value,
      ValueChanged<int> onChanged) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(label)),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: colors.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text('$value', style: const TextStyle(fontSize: 12)),
            ),
          ],
        ),
        Slider(
          value: value.toDouble(), min: 0, max: 255, divisions: 255,
          label: '$value',
          semanticFormatterCallback: (value) => '$label ${value.round()}',
          onChanged: (value) => onChanged(value.round()),
        ),
      ],
    );
  }
}

// Единый вид для всех разделов персонализации.
class PersonalizationCard extends StatelessWidget {
  final int number;
  final IconData icon;
  final String title;
  final String description;
  final Widget child;

  const PersonalizationCard({
    super.key,
    required this.number,
    required this.icon,
    required this.title,
    required this.description,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: colors.outlineVariant.withAlpha(100)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(icon, color: colors.onPrimaryContainer, size: 24),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text('$number. $title',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(description, style: TextStyle(
            color: colors.onSurfaceVariant, height: 1.5,
          )),
          const SizedBox(height: 20),
          child,
        ],
      ),
    );
  }
}

// На узком экране и при крупном тексте кнопки переходят в один столбец.
class PersonalizationChoices extends StatelessWidget {
  final List<Widget> children;
  const PersonalizationChoices({super.key, required this.children});

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final twoColumns = constraints.maxWidth >= 280 &&
          MediaQuery.textScalerOf(context).scale(14) <= 20;
      final width = twoColumns
          ? (constraints.maxWidth - 12) / 2
          : constraints.maxWidth;
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final child in children) SizedBox(width: width, child: child),
        ],
      );
    },
  );
}

class PersonalizationChoice extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const PersonalizationChoice({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = selected ? colors.onPrimaryContainer : colors.onSurface;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
      side: BorderSide(
        color: selected ? colors.primary : colors.outlineVariant,
        width: selected ? 1.5 : 1,
      ),
    );
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected ? colors.primaryContainer : colors.surfaceContainerLow,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: shape,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 18),
            child: Row(
              children: [
                Icon(icon, color: foreground, size: 22),
                const SizedBox(width: 8),
                Expanded(child: Text(label, style: TextStyle(
                  color: foreground, fontWeight: FontWeight.w600,
                ))),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  final String title;
  const SectionTitle(this.title, {super.key});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Text(title, style: Theme.of(context).textTheme.titleLarge?.copyWith(
      fontWeight: FontWeight.w700,
    )),
  );
}

void showTextSettings(BuildContext context, AppSettings settings) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (context) => AnimatedBuilder(
      animation: settings,
      builder: (context, _) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionTitle('Размер текста'),
              const Text('Настрой текст интерфейса так, как тебе удобно.'),
              const SizedBox(height: 20),
              Text('${(settings.textScale * 100).round()} %',
                  style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700)),
              Slider(
                value: settings.textScale,
                min: 0.9, max: 1.3, divisions: 8,
                label: '${(settings.textScale * 100).round()} %',
                onChanged: settings.changeTextScale,
              ),
              const Text('Made by Beks - use for yourself',
                  style: TextStyle(height: 1.6)),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () => settings.changeTextScale(1),
                child: const Text('Вернуть обычный размер'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

