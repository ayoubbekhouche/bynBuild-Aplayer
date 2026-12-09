import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'downloader.dart';

const MethodChannel _ch = MethodChannel('aplayer/media');
late PlayerHandler handler;
final ValueNotifier<ThemeMode> themeMode = ValueNotifier(ThemeMode.dark);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final sp = await SharedPreferences.getInstance();
  themeMode.value = sp.getBool('light') == true ? ThemeMode.light : ThemeMode.dark;
  handler = await AudioService.init(
    builder: () => PlayerHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.aplayer.audio',
      androidNotificationChannelName: 'Aplayer',
      androidNotificationOngoing: true,
      androidNotificationIcon: 'drawable/ic_notif',
    ),
  );
  final session = await AudioSession.instance;
  await session.configure(const AudioSessionConfiguration.music());
  runApp(const App());
}

Future<void> toggleTheme() async {
  final dark = themeMode.value == ThemeMode.dark;
  themeMode.value = dark ? ThemeMode.light : ThemeMode.dark;
  final sp = await SharedPreferences.getInstance();
  await sp.setBool('light', dark);
}

// ───────────────────────── Audio handler ─────────────────────────

class PlayerHandler extends BaseAudioHandler with SeekHandler {
  final AudioPlayer _p = AudioPlayer();
  final ValueNotifier<Set<String>> favs = ValueNotifier(<String>{});
  final ValueNotifier<bool> shuffleOn = ValueNotifier(false);
  final ValueNotifier<AudioServiceRepeatMode> repeat =
      ValueNotifier(AudioServiceRepeatMode.none);
  List<MediaItem> _items = [];
  List<int> _order = [];
  int _pos = 0;
  int _fails = 0;
  SharedPreferences? _sp;
  Timer? _sleep;
  final ValueNotifier<List<String>> recent = ValueNotifier(<String>[]);
  final ValueNotifier<Map<String, int>> counts = ValueNotifier(<String, int>{});
  final ValueNotifier<DateTime?> sleepAt = ValueNotifier(null);
  final ValueNotifier<double> speedV = ValueNotifier(1.0);

  List<MediaItem> get upcoming => _order.map((i) => _items[i]).toList();
  int get position => _pos;
  Future<void> jumpTo(int pos) => _load(pos);

  void setSleep(Duration? d) {
    _sleep?.cancel();
    _sleep = null;
    sleepAt.value = null;
    if (d == null) return;
    sleepAt.value = DateTime.now().add(d);
    _sleep = Timer(d, () {
      _p.pause();
      sleepAt.value = null;
      _sleep = null;
    });
  }

  @override
  Future<void> setSpeed(double speed) async {
    speedV.value = speed;
    await _p.setSpeed(speed);
    _broadcast();
  }

  PlayerHandler() {
    _init();
  }

  Future<void> _init() async {
    _sp = await SharedPreferences.getInstance();
    favs.value = (_sp!.getStringList('favs') ?? <String>[]).toSet();
    recent.value = _sp!.getStringList('recent') ?? <String>[];
    final cm = <String, int>{};
    for (final e in _sp!.getStringList('counts') ?? <String>[]) {
      final i = e.lastIndexOf('=');
      if (i > 0) cm[e.substring(0, i)] = int.tryParse(e.substring(i + 1)) ?? 0;
    }
    counts.value = cm;
    _p.playbackEventStream.listen((_) => _broadcast(), onError: (Object e, StackTrace s) {});
    _p.processingStateStream.listen((s) {
      if (s == ProcessingState.completed) _onDone();
    });
    _broadcast();
  }

  bool get _curFav {
    final sid = mediaItem.value?.extras?['sid'];
    return sid != null && favs.value.contains(sid);
  }

  AudioProcessingState _ps() {
    switch (_p.processingState) {
      case ProcessingState.idle:
        return AudioProcessingState.idle;
      case ProcessingState.loading:
        return AudioProcessingState.loading;
      case ProcessingState.buffering:
        return AudioProcessingState.buffering;
      case ProcessingState.ready:
        return AudioProcessingState.ready;
      case ProcessingState.completed:
        return AudioProcessingState.completed;
    }
  }

  void _broadcast() {
    final fav = _curFav;
    playbackState.add(PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        _p.playing ? MediaControl.pause : MediaControl.play,
        MediaControl.skipToNext,
        MediaControl.custom(
          androidIcon: fav ? 'drawable/ic_heart_filled' : 'drawable/ic_heart',
          label: fav ? 'إزالة من المفضلة' : 'أعجبتني',
          name: 'fav',
        ),
      ],
      systemActions: const {MediaAction.seek, MediaAction.seekForward, MediaAction.seekBackward},
      androidCompactActionIndices: const [0, 1, 2],
      processingState: _ps(),
      playing: _p.playing,
      updatePosition: _p.position,
      bufferedPosition: _p.bufferedPosition,
      speed: _p.speed,
      queueIndex: _pos,
      repeatMode: repeat.value,
      shuffleMode: shuffleOn.value ? AudioServiceShuffleMode.all : AudioServiceShuffleMode.none,
    ));
  }

  void _pushRecent(MediaItem it) {
    final sid = it.extras!['sid'] as String;
    final r = [sid, ...recent.value.where((e) => e != sid)];
    if (r.length > 100) r.removeRange(100, r.length);
    recent.value = r;
    _sp?.setStringList('recent', r);
  }

  void _count(MediaItem it) {
    final sid = it.extras!['sid'] as String;
    final c = {...counts.value};
    c[sid] = (c[sid] ?? 0) + 1;
    counts.value = c;
    _sp?.setStringList('counts', c.entries.map((e) => '${e.key}=${e.value}').toList());
  }

  void clearHistory() {
    recent.value = <String>[];
    counts.value = <String, int>{};
    _sp?.remove('recent');
    _sp?.remove('counts');
  }

  void toggleFav([String? sid]) {
    final id = sid ?? mediaItem.value?.extras?['sid'] as String?;
    if (id == null) return;
    final s = {...favs.value};
    if (!s.remove(id)) s.add(id);
    favs.value = s;
    _sp?.setStringList('favs', s.toList());
    _broadcast();
  }

  void _makeOrder(int first) {
    _order = List<int>.generate(_items.length, (i) => i);
    if (shuffleOn.value) {
      _order.remove(first);
      _order.shuffle();
      _order.insert(0, first);
      _pos = 0;
    } else {
      _pos = first;
    }
  }

  Future<void> playList(List<MediaItem> items, int index) async {
    if (items.isEmpty) return;
    _items = items;
    _fails = 0;
    _makeOrder(index);
    queue.add(items);
    await _load(_pos);
  }

  Future<void> _load(int pos) async {
    _pos = pos;
    final it = _items[_order[pos]];
    mediaItem.add(it);
    _broadcast();
    artPath(it).then((path) {
      if (path != null && mediaItem.value?.id == it.id) {
        mediaItem.add(it.copyWith(artUri: Uri.file(path)));
      }
    });
    try {
      await _p.setAudioSource(AudioSource.uri(Uri.parse(it.id)));
      _fails = 0;
      unawaited(_p.play());
      _pushRecent(it);
      Future.delayed(const Duration(seconds: 8), () {
        if (mediaItem.value?.id == it.id && _p.playing) _count(it);
      });
    } on PlayerInterruptedException {
      return;
    } catch (_) {
      _fails++;
      if (_fails < _items.length) {
        await skipToNext();
      } else {
        await stop();
      }
    }
  }

  void _onDone() {
    if (_items.isEmpty) return;
    if (repeat.value == AudioServiceRepeatMode.one) {
      _p.seek(Duration.zero);
      unawaited(_p.play());
    } else if (_pos + 1 < _items.length) {
      _load(_pos + 1);
    } else if (repeat.value == AudioServiceRepeatMode.all) {
      _load(0);
    } else {
      _p.pause();
      _p.seek(Duration.zero);
    }
  }

  @override
  Future<void> play() => _p.play();

  @override
  Future<void> pause() => _p.pause();

  @override
  Future<void> seek(Duration position) => _p.seek(position);

  @override
  Future<void> skipToNext() async {
    if (_items.isEmpty) return;
    await _load((_pos + 1) % _items.length);
  }

  @override
  Future<void> skipToPrevious() async {
    if (_items.isEmpty) return;
    if (_p.position > const Duration(seconds: 3)) {
      await _p.seek(Duration.zero);
      return;
    }
    await _load((_pos - 1 + _items.length) % _items.length);
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode mode) async {
    shuffleOn.value = mode != AudioServiceShuffleMode.none;
    if (_items.isNotEmpty && _order.isNotEmpty) _makeOrder(_order[_pos]);
    _broadcast();
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode mode) async {
    repeat.value = mode;
    _broadcast();
  }

  @override
  Future<dynamic> customAction(String name, [Map<String, dynamic>? extras]) async {
    if (name == 'fav') toggleFav();
    return super.customAction(name, extras);
  }

  @override
  Future<void> stop() async {
    await _p.stop();
    mediaItem.add(null);
    await super.stop();
  }
}

// ───────────────────────── Data ─────────────────────────

final Map<int, String?> _artCache = {};

Future<String?> artPath(MediaItem it) async {
  final id = it.extras!['rid'] as int;
  if (_artCache.containsKey(id)) return _artCache[id];
  try {
    final p = await _ch.invokeMethod<String>('art', {'id': id});
    if (_artCache.length > 500) _artCache.clear();
    _artCache[id] = p;
    return p;
  } catch (_) {
    return null;
  }
}

Future<List<MediaItem>> loadSongs() async {
  final raw = await _ch.invokeMethod<List<dynamic>>('songs') ?? <dynamic>[];
  final list = raw.map((e) {
    final m = Map<String, dynamic>.from(e as Map);
    final id = (m['id'] as num).toInt();
    final aid = (m['albumId'] as num?)?.toInt() ?? 0;
    final artist = (m['artist'] as String?)?.trim();
    return MediaItem(
      id: 'content://media/external/audio/media/$id',
      title: ((m['title'] as String?) ?? '').trim().isEmpty ? 'بدون عنوان' : (m['title'] as String).trim(),
      artist: (artist == null || artist.isEmpty || artist == '<unknown>') ? 'فنان غير معروف' : artist,
      album: m['album'] as String?,
      duration: Duration(milliseconds: (m['duration'] as num?)?.toInt() ?? 0),
      extras: {'sid': '$id', 'rid': id, 'aid': aid, 'date': (m['date'] as num?)?.toInt() ?? 0},
    );
  }).toList();
  list.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
  return list;
}

String fmt(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

// ───────────────────────── App ─────────────────────────

ThemeData _theme(Brightness b) {
  var cs = ColorScheme.fromSeed(seedColor: const Color(0xFF5B4BDB), brightness: b);
  Color? bg;
  if (b == Brightness.dark) {
    bg = const Color(0xFF0E0B24);
    cs = cs.copyWith(
      surface: bg,
      surfaceContainer: const Color(0xFF181334),
      surfaceContainerHigh: const Color(0xFF211A45),
    );
  }
  return ThemeData(
    useMaterial3: true,
    colorScheme: cs,
    scaffoldBackgroundColor: bg,
    appBarTheme: AppBarTheme(backgroundColor: bg, surfaceTintColor: Colors.transparent),
  );
}

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: themeMode,
      builder: (context, mode, _) => MaterialApp(
        title: 'Aplayer',
        debugShowCheckedModeBanner: false,
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        theme: _theme(Brightness.light),
        darkTheme: _theme(Brightness.dark),
        themeMode: mode,
        home: const Home(),
      ),
    );
  }
}

// ───────────────────────── Look & feel ─────────────────────────

bool isDark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;

BoxDecoration glass(bool dark, {double r = 24, bool hi = false}) {
  return BoxDecoration(
    borderRadius: BorderRadius.circular(r),
    color: hi
        ? (dark ? const Color(0x664F46FF) : const Color(0x335B4BDB))
        : (dark ? const Color(0x1AFFFFFF) : const Color(0xB3FFFFFF)),
    border: Border.all(color: dark ? const Color(0x33FFFFFF) : const Color(0x225B4BDB)),
  );
}

/// A layered, blurred glass surface with a raised 3D edge and specular highlight.
class LiquidGlassSurface extends StatelessWidget {
  final Widget child;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry padding;
  final bool emphasized;
  const LiquidGlassSurface({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(24)),
    this.padding = EdgeInsets.zero,
    this.emphasized = false,
  });

  @override
  Widget build(BuildContext context) {
    final dark = isDark(context);
    return Container(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(dark ? 0.28 : 0.13),
            blurRadius: 18,
            offset: const Offset(0, 7),
          ),
          BoxShadow(
            color: Colors.white.withOpacity(dark ? 0.18 : 0.72),
            blurRadius: 9,
            spreadRadius: -4,
            offset: const Offset(0, -3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: dark
                    ? (emphasized
                        ? const [Color(0x887B8DFF), Color(0x554A54A0), Color(0x33212A54)]
                        : const [Color(0x66FFFFFF), Color(0x222D3A68), Color(0x443B4770)])
                    : (emphasized
                        ? const [Color(0xDDFFFFFF), Color(0x99DCE8FF), Color(0x66AABDE8)]
                        : const [Color(0xCCFFFFFF), Color(0x77FFFFFF), Color(0x55C8D8F2)]),
                stops: const [0, 0.48, 1],
              ),
              border: Border.all(
                width: 1.25,
                color: dark ? const Color(0x99FFFFFF) : const Color(0xCCFFFFFF),
              ),
            ),
            child: Stack(
              children: [
                Positioned(
                  left: 8,
                  right: 8,
                  top: 0,
                  child: IgnorePointer(
                    child: Container(
                      height: 1.2,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(colors: [
                          Colors.white.withOpacity(0),
                          Colors.white.withOpacity(dark ? 0.85 : 1),
                          Colors.white.withOpacity(0),
                        ]),
                      ),
                    ),
                  ),
                ),
                child,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Persistent draggable scrollbar thumb for fast navigation through long lists.
class FastScrollList extends StatelessWidget {
  final ScrollController controller;
  final Widget child;
  const FastScrollList({super.key, required this.controller, required this.child});

  @override
  Widget build(BuildContext context) {
    final dark = isDark(context);
    return ScrollbarTheme(
      data: ScrollbarThemeData(
        thumbColor: WidgetStatePropertyAll(
          dark ? const Color(0xDDE6E9FF) : const Color(0xCC5146B8),
        ),
        trackColor: WidgetStatePropertyAll(
          dark ? const Color(0x338FFFFFFF) : const Color(0x225146B8),
        ),
        trackBorderColor: WidgetStatePropertyAll(
          dark ? const Color(0x338FFFFFFF) : const Color(0x225146B8),
        ),
        thickness: const WidgetStatePropertyAll(4.5),
        radius: const Radius.circular(12),
      ),
      child: Scrollbar(
        controller: controller,
        thumbVisibility: true,
        trackVisibility: true,
        interactive: true,
        thickness: 4.5,
        radius: const Radius.circular(12),
        scrollbarOrientation: ScrollbarOrientation.right,
        child: child,
      ),
    );
  }
}

class Backdrop extends StatelessWidget {
  final Widget child;
  final bool forceDark;
  const Backdrop({super.key, required this.child, this.forceDark = false});

  @override
  Widget build(BuildContext context) {
    final dark = forceDark || isDark(context);
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: dark
              ? const [Color(0xFF3B25CC), Color(0xFF14108A), Color(0xFF1D17A8), Color(0xFF5B3CF5)]
              : const [Color(0xFFF3F0FF), Color(0xFFE6E0FF)],
          stops: dark ? const [0, 0.35, 0.7, 1] : null,
        ),
      ),
      child: child,
    );
  }
}

void openPlayer(BuildContext context) {
  Navigator.push(
    context,
    PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 320),
      reverseTransitionDuration: const Duration(milliseconds: 260),
      pageBuilder: (_, __, ___) => const PlayerPage(),
      transitionsBuilder: (_, a, __, child) => SlideTransition(
        position: Tween<Offset>(begin: const Offset(0, 1), end: Offset.zero).animate(
            CurvedAnimation(parent: a, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic)),
        child: child,
      ),
    ),
  );
}

String dateText(int secs) {
  final d = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
  return '${d.year}/${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')}';
}

// ───────────────────────── Home ─────────────────────────

class Home extends StatefulWidget {
  const Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  List<MediaItem> songs = [];
  String status = 'loading';
  int tab = 0; // 0 الأغاني، 1 أعجبتني، 2 الفنانين
  int nav = 0; // 0 الرئيسية، 1 الحديثة، 2 الأكثر تشغيلًا
  double? _navDragLeft;
  bool searching = false;
  String q = '';
  int sortMode = 2; // 0 تاريخ تنازلي، 1 تاريخ تصاعدي، 2 اسم تصاعدي، 3 اسم تنازلي
  final sc = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
    SharedPreferences.getInstance().then((sp) {
      if (mounted) setState(() => sortMode = sp.getInt('sort') ?? 2);
    });
  }

  Future<void> _setSort(int m) async {
    setState(() => sortMode = m);
    final sp = await SharedPreferences.getInstance();
    await sp.setInt('sort', m);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    sc.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed && status == 'denied') _load(ask: false);
  }

  Future<void> _load({bool silent = false, bool ask = true}) async {
    if (!silent && mounted) setState(() => status = 'loading');
    try {
      var ok = await _ch.invokeMethod<bool>('check') ?? false;
      if (!ok && ask) ok = await _ch.invokeMethod<bool>('request') ?? false;
      if (!mounted) return;
      if (!ok) {
        setState(() => status = 'denied');
        return;
      }
      final l = await loadSongs();
      if (!mounted) return;
      setState(() {
        songs = l;
        status = l.isEmpty ? 'empty' : 'ok';
      });
    } catch (_) {
      if (mounted) setState(() => status = 'error');
    }
  }

  List<MediaItem> _search(List<MediaItem> l) {
    if (q.isEmpty) return l;
    final k = q.toLowerCase();
    return l
        .where((s) =>
            s.title.toLowerCase().contains(k) || (s.artist ?? '').toLowerCase().contains(k))
        .toList();
  }

  List<MediaItem> _sorted(List<MediaItem> l) {
    final list = [...l];
    int byName(MediaItem a, MediaItem b) => a.title.toLowerCase().compareTo(b.title.toLowerCase());
    int byDate(MediaItem a, MediaItem b) =>
        (a.extras!['date'] as int).compareTo(b.extras!['date'] as int);
    switch (sortMode) {
      case 0:
        list.sort((a, b) => byDate(b, a));
        break;
      case 1:
        list.sort(byDate);
        break;
      case 3:
        list.sort((a, b) => byName(b, a));
        break;
      default:
        list.sort(byName);
    }
    return list;
  }

  Widget _wrap(List<MediaItem> l, String empty, {Map<String, int>? counts, bool refresh = false}) {
    if (l.isEmpty) {
      return Msg(icon: Icons.music_off_outlined, text: q.isNotEmpty ? 'لا توجد نتائج' : empty);
    }
    return SongListView(
        list: l, counts: counts, onRefresh: refresh ? () => _load(silent: true) : null);
  }

  Widget _content() {
    if (status == 'loading') return const Center(child: CircularProgressIndicator());
    if (status == 'denied') {
      return Msg(
        icon: Icons.lock_outline,
        text: 'نحتاج إذن الوصول إلى الموسيقى لعرض أغانيك',
        actions: [
          FilledButton(onPressed: () => _load(), child: const Text('السماح')),
          OutlinedButton(
              onPressed: () => _ch.invokeMethod('settings'), child: const Text('فتح الإعدادات')),
        ],
      );
    }
    if (status == 'error') {
      return Msg(
        icon: Icons.error_outline,
        text: 'حدث خطأ أثناء قراءة الأغاني',
        actions: [FilledButton(onPressed: () => _load(), child: const Text('إعادة المحاولة'))],
      );
    }
    if (status == 'empty') {
      return Msg(
        icon: Icons.library_music_outlined,
        text: 'لم يتم العثور على أغانٍ على جهازك',
        actions: [FilledButton(onPressed: () => _load(), child: const Text('تحديث'))],
      );
    }
    if (nav == 1) {
      return ValueListenableBuilder<List<String>>(
        valueListenable: handler.recent,
        builder: (context, r, _) {
          final map = {for (final s in songs) s.extras!['sid'] as String: s};
          final list = _search([
            for (final id in r)
              if (map.containsKey(id)) map[id]!
          ]);
          return _wrap(list, 'لم تشغّل أي أغنية بعد');
        },
      );
    }
    if (nav == 2) {
      return ValueListenableBuilder<Map<String, int>>(
        valueListenable: handler.counts,
        builder: (context, c, _) {
          final l = songs.where((s) => (c[s.extras!['sid']] ?? 0) > 0).toList();
          l.sort((a, b) => (c[b.extras!['sid']] ?? 0).compareTo(c[a.extras!['sid']] ?? 0));
          return _wrap(_search(l), 'ستظهر هنا الأغاني الأكثر استماعًا', counts: c);
        },
      );
    }
    if (tab == 2) return ArtistsView(songs: _search(songs));
    return ValueListenableBuilder<Set<String>>(
      valueListenable: handler.favs,
      builder: (context, favs, _) {
        var list = tab == 1 ? songs.where((s) => favs.contains(s.extras!['sid'])).toList() : songs;
        list = _sorted(_search(list));
        return _wrap(
            list, 'لا توجد أغانٍ مفضلة بعد\nاضغط على ⋮ بجانب أي أغنية لإضافتها',
            refresh: tab == 0);
      },
    );
  }

  void _settings() {
    showModalBottomSheet<void>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ValueListenableBuilder<ThemeMode>(
              valueListenable: themeMode,
              builder: (c, m, _) => SwitchListTile(
                secondary: const Icon(Icons.dark_mode_outlined),
                title: const Text('الوضع المظلم'),
                value: m == ThemeMode.dark,
                onChanged: (_) => toggleTheme(),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.downloading_rounded, color: Color(0xFF6554F0)),
              title: const Text('Aplayer Downloader'),
              subtitle: const Text('تنزيل الملفات الصوتية والمرئية المباشرة'),
              onTap: () {
                Navigator.pop(c);
                showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Theme.of(context).colorScheme.surface,
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
                  ),
                  builder: (_) => const AplayerDownloaderSheet(),
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('إعادة قراءة الأغاني'),
              onTap: () {
                Navigator.pop(c);
                _load(silent: true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('مسح سجل الاستماع'),
              onTap: () {
                handler.clearHistory();
                Navigator.pop(c);
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    final title = nav == 0 ? 'الموسيقى' : (nav == 1 ? 'الحديثة' : 'الأكثر تشغيلًا');
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: Row(
        children: [
          IconButton(icon: const Icon(Icons.settings_outlined), onPressed: _settings),
          Expanded(
            child: searching
                ? TextField(
                    controller: sc,
                    autofocus: true,
                    decoration: const InputDecoration(
                        hintText: 'ابحث عن أغنية أو فنان', border: InputBorder.none),
                    onChanged: (v) => setState(() => q = v.trim()),
                  )
                : Text(title, style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold)),
          ),
          if (!searching && nav == 0 && tab != 2)
            PopupMenuButton<int>(
              icon: const Icon(Icons.sort),
              tooltip: 'فرز',
              initialValue: sortMode,
              onSelected: _setSort,
              itemBuilder: (_) => const [
                PopupMenuItem(value: 0, child: Text('التاريخ: الأحدث أولاً')),
                PopupMenuItem(value: 1, child: Text('التاريخ: الأقدم أولاً')),
                PopupMenuItem(value: 2, child: Text('الاسم: تصاعدي (أ ← ي)')),
                PopupMenuItem(value: 3, child: Text('الاسم: تنازلي (ي ← أ)')),
              ],
            ),
          IconButton(
            icon: Icon(searching ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              searching = !searching;
              q = '';
              sc.clear();
            }),
          ),
        ],
      ),
    );
  }

  Widget _tabs() {
    const labels = ['الأغاني', 'أعجبتني', 'الفنانين'];
    const icons = [Icons.music_note, Icons.favorite_border, Icons.person_outline];
    final cs = Theme.of(context).colorScheme;
    return LiquidGlassSurface(
      borderRadius: BorderRadius.circular(28),
      padding: const EdgeInsets.all(4),
      child: Container(
        margin: const EdgeInsets.fromLTRB(14, 4, 14, 8),
        child: Row(
        children: [
          for (var i = 0; i < 3; i++)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => tab = i),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(24),
                    gradient: tab == i
                        ? const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [Color(0xFF8C9BFF), Color(0xFF5B4BF0), Color(0xFF3930A8)],
                          )
                        : null,
                    border: tab == i
                        ? Border.all(color: Colors.white.withOpacity(0.72), width: 1.1)
                        : null,
                    boxShadow: tab == i
                        ? [
                            BoxShadow(
                              color: const Color(0xFF4E43D6).withOpacity(0.30),
                              blurRadius: 12,
                              offset: const Offset(0, 4),
                            ),
                            const BoxShadow(
                              color: Color(0x66FFFFFF),
                              blurRadius: 5,
                              offset: Offset(0, -2),
                            ),
                          ]
                        : const [],
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(icons[i],
                          size: 18, color: tab == i ? Colors.white : cs.onSurfaceVariant),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(labels[i],
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: tab == i ? Colors.white : cs.onSurfaceVariant)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
        ),
      ),
    );
  }
  Widget _nav() {
    const labels = ['الرئيسية', 'الحديثة', 'الأكثر تشغيلًا'];
    const icons = [
      Icons.home_rounded,
      Icons.history_rounded,
      Icons.bar_chart_rounded,
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final segment = width / 3;
          final selectedLeft = (2 - nav) * segment;
          final pillLeft = (_navDragLeft ?? selectedLeft)
              .clamp(0.0, width - segment)
              .toDouble();
          final dark = isDark(context);

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: (_) {
              setState(() => _navDragLeft = selectedLeft);
            },
            onHorizontalDragUpdate: (details) {
              setState(() {
                _navDragLeft = ((_navDragLeft ?? selectedLeft) +
                        details.delta.dx)
                    .clamp(0.0, width - segment)
                    .toDouble();
              });
            },
            onHorizontalDragEnd: (_) {
              final physicalSlot = (pillLeft / segment).round().clamp(0, 2);
              setState(() {
                nav = 2 - physicalSlot;
                _navDragLeft = null;
              });
            },
            onHorizontalDragCancel: () {
              setState(() => _navDragLeft = null);
            },
            child: ClipRRect(
              borderRadius: BorderRadius.circular(30),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  height: 76,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: dark
                          ? const [Color(0x887F91C8), Color(0x55414F83), Color(0x44303B69)]
                          : const [Color(0xE6FFFFFF), Color(0x99EAF2FF), Color(0x66B7C9E8)],
                    ),
                    borderRadius: BorderRadius.circular(30),
                    border: Border.all(
                      color: dark
                          ? const Color(0x66FFFFFF)
                          : const Color(0x99FFFFFF),
                      width: 1.5,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withOpacity(dark ? 0.18 : 0.08),
                        blurRadius: 18,
                        offset: const Offset(0, 5),
                      ),
                      BoxShadow(
                        color: Colors.white.withOpacity(dark ? 0.10 : 0.55),
                        blurRadius: 8,
                        spreadRadius: -3,
                        offset: const Offset(0, -2),
                      ),
                    ],
                  ),
                  child: Stack(
                    children: [
                      AnimatedPositioned(
                        duration: _navDragLeft == null
                            ? const Duration(milliseconds: 280)
                            : Duration.zero,
                        curve: Curves.easeOutCubic,
                        left: pillLeft + 4,
                        top: 4,
                        bottom: 4,
                        width: segment - 8,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(26),
                          child: BackdropFilter(
                            filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(26),
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: dark
                                      ? const [
                                          Color(0xAAFFFFFF),
                                          Color(0x665B6FA8),
                                          Color(0x44313D70),
                                        ]
                                      : const [
                                          Color(0xF2FFFFFF),
                                          Color(0xBBDDE9FF),
                                          Color(0x889DB5DF),
                                        ],
                                ),
                                border: Border.all(
                                  color: Colors.white.withOpacity(0.62),
                                  width: 1.1,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.white.withOpacity(0.42),
                                    blurRadius: 16,
                                    spreadRadius: -2,
                                    offset: const Offset(0, -2),
                                  ),
                                  BoxShadow(
                                    color: Colors.black.withOpacity(0.12),
                                    blurRadius: 14,
                                    offset: const Offset(0, 5),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      Row(
                        children: List.generate(3, (i) {
                          final selected = nav == i;
                          return Expanded(
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(26),
                                onTap: () => setState(() {
                                  nav = i;
                                  _navDragLeft = null;
                                }),
                                child: SizedBox(
                                  height: 76,
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      AnimatedScale(
                                        scale: selected ? 1.08 : 1.0,
                                        duration:
                                            const Duration(milliseconds: 220),
                                        curve: Curves.easeOutBack,
                                        child: Icon(
                                          icons[i],
                                          size: 25,
                                          color: selected
                                              ? (dark
                                                  ? Colors.white
                                                  : const Color(0xFF30266F))
                                              : (dark
                                                  ? Colors.white70
                                                  : Colors.black54),
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      AnimatedDefaultTextStyle(
                                        duration:
                                            const Duration(milliseconds: 180),
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: selected
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: selected
                                              ? (dark
                                                  ? Colors.white
                                                  : const Color(0xFF30266F))
                                              : (dark
                                                  ? Colors.white70
                                                  : Colors.black54),
                                        ),
                                        child: Text(
                                          labels[i],
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        }),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Backdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        resizeToAvoidBottomInset: false,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              _header(),
              if (nav == 0 && status == 'ok') _tabs(),
              Expanded(child: _content()),
            ],
          ),
        ),
        bottomNavigationBar: Column(
          mainAxisSize: MainAxisSize.min,
          children: [const MiniPlayer(), _nav()],
        ),
      ),
    );
  }
}

class Msg extends StatelessWidget {
  final IconData icon;
  final String text;
  final List<Widget> actions;
  const Msg({super.key, required this.icon, required this.text, this.actions = const []});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(24),
              child: Image.asset('assets/icon.png', width: 96, height: 96, cacheWidth: 200),
            ),
            const SizedBox(height: 20),
            Icon(icon, size: 36, color: cs.primary),
            const SizedBox(height: 12),
            Text(text, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
            const SizedBox(height: 16),
            Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: actions),
          ],
        ),
      ),
    );
  }
}

// ───────────────────────── Song list ─────────────────────────

class SongListView extends StatefulWidget {
  final List<MediaItem> list;
  final Map<String, int>? counts;
  final Future<void> Function()? onRefresh;
  const SongListView({super.key, required this.list, this.counts, this.onRefresh});

  @override
  State<SongListView> createState() => _SongListViewState();
}

class _SongListViewState extends State<SongListView> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final list = widget.list;
    final counts = widget.counts;
    final onRefresh = widget.onRefresh;
    final cs = Theme.of(context).colorScheme;
    return StreamBuilder<MediaItem?>(
      stream: handler.mediaItem,
      initialData: handler.mediaItem.value,
      builder: (context, snap) {
        final cur = snap.data?.id;
        final lv = ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.only(left: 10, right: 8, bottom: 12),
          itemCount: list.length + 1,
          itemBuilder: (context, i) {
            if (i == 0) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(18, 0, 14, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text('${list.length} أغنية',
                          style: TextStyle(color: cs.onSurfaceVariant)),
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: handler.shuffleOn,
                      builder: (context, on, _) => on
                          ? FilledButton.icon(
                              onPressed: () => handler.setShuffleMode(AudioServiceShuffleMode.none),
                              icon: const Icon(Icons.shuffle_on_outlined),
                              label: const Text('إيقاف العشوائي'),
                            )
                          : FilledButton.tonalIcon(
                              onPressed: () async {
                                await handler.setShuffleMode(AudioServiceShuffleMode.all);
                                handler.playList(list, Random().nextInt(list.length));
                                if (context.mounted) openPlayer(context);
                              },
                              icon: const Icon(Icons.shuffle),
                              label: const Text('تشغيل عشوائي'),
                            ),
                    ),
                  ],
                ),
              );
            }
            final s = list[i - 1];
            final n = counts?[s.extras!['sid']];
            return SongTile(
              item: s,
              playing: s.id == cur,
              extra: n == null ? '' : ' • $n مرة',
              onTap: () {
                handler.playList(list, i - 1);
                openPlayer(context);
              },
            );
          },
        );
        final fast = FastScrollList(controller: _scrollController, child: lv);
        return onRefresh == null
            ? fast
            : RefreshIndicator(onRefresh: onRefresh!, child: fast);
      },
    );
  }
}

class SongTile extends StatelessWidget {
  final MediaItem item;
  final bool playing;
  final String extra;
  final VoidCallback onTap;
  const SongTile(
      {super.key,
      required this.item,
      required this.playing,
      required this.extra,
      required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = isDark(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(20),
        child: Ink(
          decoration: BoxDecoration(
            color: playing
                ? (dark ? const Color(0x443F46A5) : const Color(0xFFE8E9FF))
                : (dark ? const Color(0x1EFFFFFF) : const Color(0xBFFFFFFF)),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: playing
                  ? const Color(0x665F62FF)
                  : (dark ? const Color(0x18FFFFFF) : const Color(0x225146B8)),
            ),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  Art(item: item, size: 56, radius: 14),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: playing ? FontWeight.bold : FontWeight.w600)),
                        const SizedBox(height: 3),
                        Text('${item.artist ?? ''} • ${fmt(item.duration ?? Duration.zero)}$extra',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                      ],
                    ),
                  ),
                  if (playing) const EqBars(),
                  SongMenu(item: item),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SongMenu extends StatelessWidget {
  final MediaItem item;
  final Color? color;
  const SongMenu({super.key, required this.item, this.color});

  void _info(BuildContext context) {
    final e = item.extras!;
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('معلومات الأغنية'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('العنوان: ${item.title}'),
            Text('الفنان: ${item.artist ?? ''}'),
            Text('الألبوم: ${item.album ?? '-'}'),
            Text('المدة: ${fmt(item.duration ?? Duration.zero)}'),
            Text('أُضيفت في: ${dateText(e['date'] as int)}'),
          ],
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('إغلاق'))],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sid = item.extras!['sid'] as String;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<Set<String>>(
          valueListenable: handler.favs,
          builder: (context, f, _) => f.contains(sid)
              ? const Icon(Icons.favorite, size: 18, color: Colors.pinkAccent)
              : const SizedBox.shrink(),
        ),
        PopupMenuButton<String>(
          icon: Icon(Icons.more_vert, color: color),
          onSelected: (v) {
            if (v == 'fav') handler.toggleFav(sid);
            if (v == 'info') _info(context);
          },
          itemBuilder: (_) => [
            PopupMenuItem(
                value: 'fav',
                child: Text(handler.favs.value.contains(sid)
                    ? 'إزالة من المفضلة'
                    : 'إضافة إلى المفضلة')),
            const PopupMenuItem(value: 'info', child: Text('معلومات الأغنية')),
          ],
        ),
      ],
    );
  }
}

class EqBars extends StatefulWidget {
  const EqBars({super.key});

  @override
  State<EqBars> createState() => _EqBarsState();
}

class _EqBarsState extends State<EqBars> with SingleTickerProviderStateMixin {
  late final AnimationController c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 900));

  @override
  void dispose() {
    c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).brightness == Brightness.dark
        ? Colors.white
        : Theme.of(context).colorScheme.primary;
    return StreamBuilder<bool>(
      stream: handler.playbackState.map((s) => s.playing).distinct(),
      initialData: handler.playbackState.value.playing,
      builder: (context, snap) {
        final on = snap.data ?? false;
        if (on && !c.isAnimating) {
          c.repeat();
        } else if (!on && c.isAnimating) {
          c.stop();
        }
        return AnimatedBuilder(
          animation: c,
          builder: (_, __) => SizedBox(
            width: 28,
            height: 24,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (var i = 0; i < 4; i++)
                  Container(
                    width: 3.5,
                    margin: const EdgeInsets.symmetric(horizontal: 1.5),
                    height: 6 + 16 * (0.5 + 0.5 * sin(c.value * 2 * pi + i * 1.7)),
                    decoration:
                        BoxDecoration(color: color, borderRadius: BorderRadius.circular(2)),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

// ───────────────────────── Artists ─────────────────────────

class ArtistsView extends StatefulWidget {
  final List<MediaItem> songs;
  const ArtistsView({super.key, required this.songs});

  @override
  State<ArtistsView> createState() => _ArtistsViewState();
}

class _ArtistsViewState extends State<ArtistsView> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final songs = widget.songs;
    final g = <String, List<MediaItem>>{};
    for (final s in songs) {
      g.putIfAbsent(s.artist ?? 'فنان غير معروف', () => []).add(s);
    }
    final names = g.keys.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    if (names.isEmpty) return const Msg(icon: Icons.person_off_outlined, text: 'لا توجد نتائج');
    final cs = Theme.of(context).colorScheme;
    final listView = ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.only(left: 10, right: 8, bottom: 12),
      itemCount: names.length,
      itemBuilder: (context, i) {
        final name = names[i];
        final list = g[name]!;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
          child: Material(
            color: isDark(context) ? const Color(0x1EFFFFFF) : const Color(0xBFFFFFFF),
            borderRadius: BorderRadius.circular(20),
            child: InkWell(
                borderRadius: BorderRadius.circular(24),
              onTap: () => Navigator.push(context,
                  MaterialPageRoute<void>(builder: (_) => ArtistPage(name: name, list: list))),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    const CircleAvatar(
                        radius: 26,
                        backgroundColor: Color(0x335B4BF0),
                        child: Icon(Icons.person)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                          Text('${list.length} أغنية',
                              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_left),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    return FastScrollList(controller: _scrollController, child: listView);
  }
}

class ArtistPage extends StatelessWidget {
  final String name;
  final List<MediaItem> list;
  const ArtistPage({super.key, required this.name, required this.list});

  @override
  Widget build(BuildContext context) {
    final sorted = [...list]..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return Backdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(backgroundColor: Colors.transparent, title: Text(name)),
        body: SongListView(list: sorted),
        bottomNavigationBar: const MiniPlayer(),
      ),
    );
  }
}

// ───────────────────────── Artwork ─────────────────────────

class Art extends StatefulWidget {
  final MediaItem item;
  final double size;
  final double radius;
  const Art({super.key, required this.item, this.size = 48, this.radius = 12});

  @override
  State<Art> createState() => _ArtState();
}

class _ArtState extends State<Art> {
  late Future<String?> f;

  @override
  void initState() {
    super.initState();
    f = artPath(widget.item);
  }

  @override
  void didUpdateWidget(Art old) {
    super.didUpdateWidget(old);
    if (old.item.id != widget.item.id) f = artPath(widget.item);
  }

  Widget _ph() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [Color(0xFF4B5BFF), Color(0xFF7A4DF5)],
        ),
      ),
      child: Icon(Icons.music_note_rounded, color: Colors.white70, size: widget.size * 0.55),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: SizedBox(
        width: size,
        height: size,
        child: FutureBuilder<String?>(
          future: f,
          builder: (context, s) {
            final path = s.data;
            if (path != null) {
              return Image.file(File(path),
                  key: ValueKey(path),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  cacheWidth: (size * 3).round(),
                  errorBuilder: (_, __, ___) => _ph());
            }
            return _ph();
          },
        ),
      ),
    );
  }
}

// ───────────────────────── Player widgets ─────────────────────────

class PlayPause extends StatelessWidget {
  final double size;
  final bool filled;
  final double pad;
  const PlayPause({super.key, this.size = 32, this.filled = false, this.pad = 20});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<PlaybackState>(
      stream: handler.playbackState,
      builder: (context, s) {
        final st = s.data;
        final playing = st?.playing ?? false;
        final busy = st?.processingState == AudioProcessingState.loading;
        return IconButton(
          iconSize: size,
          style: filled
              ? IconButton.styleFrom(
                  backgroundColor: const Color(0xFF4A3FE0),
                  foregroundColor: Colors.white,
                  side: const BorderSide(color: Colors.white24),
                  padding: EdgeInsets.all(pad))
              : null,
          onPressed: busy ? null : (playing ? handler.pause : handler.play),
          icon: busy
              ? SizedBox(
                  width: size * 0.8,
                  height: size * 0.8,
                  child: const CircularProgressIndicator(strokeWidth: 3, color: Colors.white))
              : Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
        );
      },
    );
  }
}

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<MediaItem?>(
      stream: handler.mediaItem,
      initialData: handler.mediaItem.value,
      builder: (context, snap) {
        final it = snap.data;
        if (it == null) return const SizedBox.shrink();
        final cs = Theme.of(context).colorScheme;
        return Directionality(
          textDirection: TextDirection.ltr,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: Ink(
              decoration: glass(isDark(context), r: 28, hi: true),
              child: InkWell(
                borderRadius: BorderRadius.circular(28),
                onTap: () => openPlayer(context),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    children: [
                      Art(item: it, size: 54, radius: 16),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(it.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                            Text(it.artist ?? '',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                          ],
                        ),
                      ),
                      IconButton(
                          iconSize: 28,
                          icon: const Icon(Icons.skip_previous_rounded),
                          onPressed: handler.skipToPrevious),
                      const PlayPause(size: 26, filled: true, pad: 10),
                      IconButton(
                          iconSize: 28,
                          icon: const Icon(Icons.skip_next_rounded),
                          onPressed: handler.skipToNext),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// ───────────────────────── Full player ─────────────────────────

ThemeData playerTheme(ThemeData base) => base.copyWith(
      iconButtonTheme:
          IconButtonThemeData(style: IconButton.styleFrom(foregroundColor: Colors.white)),
      sliderTheme: const SliderThemeData(
        activeTrackColor: Colors.white,
        inactiveTrackColor: Colors.white24,
        thumbColor: Colors.white,
        trackHeight: 4,
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: 9),
        overlayShape: RoundSliderOverlayShape(overlayRadius: 16),
      ),
    );

class PlayerPage extends StatelessWidget {
  const PlayerPage({super.key});

  void _sleepDialog(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('مؤقت النوم'),
        children: [
          for (final m in [15, 30, 45, 60, 90])
            SimpleDialogOption(
              onPressed: () {
                handler.setSleep(Duration(minutes: m));
                Navigator.pop(c);
              },
              child: Text('بعد $m دقيقة'),
            ),
          if (handler.sleepAt.value != null)
            SimpleDialogOption(
              onPressed: () {
                handler.setSleep(null);
                Navigator.pop(c);
              },
              child: const Text('إلغاء المؤقت'),
            ),
        ],
      ),
    );
  }

  void _speedDialog(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('سرعة التشغيل'),
        children: [
          for (final v in [0.75, 1.0, 1.25, 1.5, 2.0])
            SimpleDialogOption(
              onPressed: () {
                handler.setSpeed(v);
                Navigator.pop(c);
              },
              child: Row(children: [
                Expanded(child: Text(v == 1.0 ? 'عادية' : '${v}x')),
                if (handler.speedV.value == v) const Icon(Icons.check),
              ]),
            ),
        ],
      ),
    );
  }

  void _volumeSheet(BuildContext context) {
    final theme = playerTheme(Theme.of(context));
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1B1596),
      builder: (c) => Theme(
        data: theme,
        child: const Padding(
          padding: EdgeInsets.fromLTRB(24, 24, 24, 40),
          child: Directionality(textDirection: TextDirection.ltr, child: VolumeBar()),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = playerTheme(Theme.of(context));
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Theme(
        data: theme,
        child: Backdrop(
          forceDark: true,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: SafeArea(
              child: StreamBuilder<MediaItem?>(
                stream: handler.mediaItem,
                initialData: handler.mediaItem.value,
                builder: (context, snap) {
                  final it = snap.data;
                  if (it == null) {
                    WidgetsBinding.instance
                        .addPostFrameCallback((_) => Navigator.of(context).maybePop());
                    return const SizedBox.shrink();
                  }
                  final mq = MediaQuery.of(context);
                  final size = min(mq.size.width * 0.68, mq.size.height * 0.34);
                  final up = handler.upcoming;
                  final cur = min(handler.position, max(0, up.length - 1));
                  final remaining = up.length - cur;
                  const divider = SizedBox(
                      height: 28, child: VerticalDivider(width: 1, color: Colors.white24));
                  return CustomScrollView(
                    slivers: [
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  IconButton(
                                      iconSize: 36,
                                      icon: const Icon(Icons.keyboard_arrow_down),
                                      onPressed: () => Navigator.pop(context)),
                                  const Expanded(
                                    child: Text('قيد التشغيل',
                                        textAlign: TextAlign.center,
                                        style: TextStyle(color: Colors.white70, fontSize: 16)),
                                  ),
                                  const SizedBox(width: 48),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Container(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(32),
                                  boxShadow: const [
                                    BoxShadow(
                                        color: Colors.black38, blurRadius: 30, offset: Offset(0, 12))
                                  ],
                                ),
                                child: Art(item: it, size: size, radius: 32),
                              ),
                              const SizedBox(height: 20),
                              Text(it.title,
                                  maxLines: 2,
                                  textAlign: TextAlign.center,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 26, fontWeight: FontWeight.bold)),
                              const SizedBox(height: 6),
                              Text(it.artist ?? '',
                                  maxLines: 1,
                                  textAlign: TextAlign.center,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white70, fontSize: 17)),
                              const SizedBox(height: 10),
                              const SeekBar(),
                              const SizedBox(height: 4),
                              const Controls(),
                              const SizedBox(height: 18),
                              Container(
                                padding: const EdgeInsets.symmetric(vertical: 6),
                                decoration: glass(true, r: 24),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: ValueListenableBuilder<Set<String>>(
                                        valueListenable: handler.favs,
                                        builder: (context, f, _) {
                                          final fav = f.contains(it.extras!['sid']);
                                          return IconButton(
                                            style: IconButton.styleFrom(
                                                foregroundColor:
                                                    fav ? Colors.pinkAccent : Colors.white),
                                            icon: Icon(
                                                fav ? Icons.favorite : Icons.favorite_border),
                                            onPressed: () => handler.toggleFav(),
                                          );
                                        },
                                      ),
                                    ),
                                    divider,
                                    Expanded(
                                      child: ValueListenableBuilder<DateTime?>(
                                        valueListenable: handler.sleepAt,
                                        builder: (context, t, _) => IconButton(
                                          style: IconButton.styleFrom(
                                              foregroundColor:
                                                  t != null ? Colors.amberAccent : Colors.white),
                                          icon: const Icon(Icons.bedtime_outlined),
                                          onPressed: () => _sleepDialog(context),
                                        ),
                                      ),
                                    ),
                                    divider,
                                    Expanded(
                                      child: ValueListenableBuilder<double>(
                                        valueListenable: handler.speedV,
                                        builder: (context, v, _) => IconButton(
                                          style: IconButton.styleFrom(
                                              foregroundColor:
                                                  v != 1.0 ? Colors.amberAccent : Colors.white),
                                          icon: const Icon(Icons.speed),
                                          onPressed: () => _speedDialog(context),
                                        ),
                                      ),
                                    ),
                                    divider,
                                    Expanded(
                                      child: IconButton(
                                        icon: const Icon(Icons.volume_up_outlined),
                                        onPressed: () => _volumeSheet(context),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 14),
                            ],
                          ),
                        ),
                      ),
                      SliverToBoxAdapter(
                        child: Directionality(
                          textDirection: TextDirection.rtl,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(26, 8, 26, 8),
                            child: Row(
                              children: [
                                const Icon(Icons.queue_music, color: Colors.white),
                                const SizedBox(width: 8),
                                const Text('التالي',
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 20,
                                        fontWeight: FontWeight.bold)),
                                const Spacer(),
                                Text('${cur + 1} / ${up.length}',
                                    style: const TextStyle(color: Colors.white60)),
                              ],
                            ),
                          ),
                        ),
                      ),
                      SliverList(
                        delegate: SliverChildBuilderDelegate(
                          (context, k) {
                            final idx = cur + k;
                            final s = up[idx];
                            final on = k == 0;
                            return Directionality(
                              textDirection: TextDirection.rtl,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                                child: Ink(
                                  decoration: glass(true, r: 20, hi: on),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(20),
                                    onTap: () => handler.jumpTo(idx),
                                    child: Padding(
                                      padding: const EdgeInsets.all(8),
                                      child: Row(
                                        children: [
                                          Art(item: s, size: 46, radius: 12),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Text(s.title,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                        color: Colors.white,
                                                        fontWeight:
                                                            on ? FontWeight.bold : FontWeight.w500)),
                                                Text(s.artist ?? '',
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: const TextStyle(
                                                        color: Colors.white60, fontSize: 13)),
                                              ],
                                            ),
                                          ),
                                          if (on) const EqBars(),
                                          SongMenu(item: s, color: Colors.white),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                          childCount: remaining,
                        ),
                      ),
                      const SliverToBoxAdapter(child: SizedBox(height: 24)),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class VolumeBar extends StatefulWidget {
  const VolumeBar({super.key});

  @override
  State<VolumeBar> createState() => _VolumeBarState();
}

class _VolumeBarState extends State<VolumeBar> {
  double v = 0.5;
  bool drag = false;
  Timer? t;

  @override
  void initState() {
    super.initState();
    _read();
    t = Timer.periodic(const Duration(seconds: 1), (_) => _read());
  }

  @override
  void dispose() {
    t?.cancel();
    super.dispose();
  }

  Future<void> _read() async {
    if (drag) return;
    try {
      final x = await _ch.invokeMethod<double>('getVolume');
      if (mounted && x != null && !drag) setState(() => v = x);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(v == 0 ? Icons.volume_off : (v < 0.5 ? Icons.volume_down : Icons.volume_up),
            color: Colors.white70),
        Expanded(
          child: Slider(
            value: v.clamp(0.0, 1.0),
            onChanged: (x) {
              setState(() {
                v = x;
                drag = true;
              });
              _ch.invokeMethod('setVolume', {'v': x});
            },
            onChangeEnd: (_) => setState(() => drag = false),
          ),
        ),
      ],
    );
  }
}

class SeekBar extends StatefulWidget {
  const SeekBar({super.key});

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? _drag;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration>(
      stream: AudioService.position,
      builder: (context, s) {
        final pos = s.data ?? Duration.zero;
        final total = handler.mediaItem.value?.duration ?? Duration.zero;
        final mx = total.inMilliseconds > 0
            ? total.inMilliseconds.toDouble()
            : (pos.inMilliseconds + 1000).toDouble();
        final val = (_drag ?? pos.inMilliseconds.toDouble()).clamp(0.0, mx);
        const ts = TextStyle(color: Colors.white70, fontSize: 14);
        return Column(
          children: [
            Slider(
              value: val,
              max: mx,
              onChanged: (v) => setState(() => _drag = v),
              onChangeEnd: (v) {
                handler.seek(Duration(milliseconds: v.round()));
                setState(() => _drag = null);
              },
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(fmt(Duration(milliseconds: val.round())), style: ts),
                  Text(fmt(total), style: ts),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class Controls extends StatelessWidget {
  const Controls({super.key});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        ValueListenableBuilder<bool>(
          valueListenable: handler.shuffleOn,
          builder: (context, on, _) => IconButton(
            iconSize: 26,
            style: IconButton.styleFrom(
                foregroundColor: on ? Colors.white : Colors.white54,
                backgroundColor: on ? Colors.white24 : null),
            icon: const Icon(Icons.shuffle),
            onPressed: () => handler
                .setShuffleMode(on ? AudioServiceShuffleMode.none : AudioServiceShuffleMode.all),
          ),
        ),
        IconButton(
            iconSize: 42,
            icon: const Icon(Icons.skip_previous_rounded),
            onPressed: handler.skipToPrevious),
        const PlayPause(size: 52, filled: true),
        IconButton(
            iconSize: 42,
            icon: const Icon(Icons.skip_next_rounded),
            onPressed: handler.skipToNext),
        ValueListenableBuilder<AudioServiceRepeatMode>(
          valueListenable: handler.repeat,
          builder: (context, r, _) {
            final on = r != AudioServiceRepeatMode.none;
            return IconButton(
              iconSize: 26,
              style: IconButton.styleFrom(
                  foregroundColor: on ? Colors.white : Colors.white54,
                  backgroundColor: on ? Colors.white24 : null),
              icon: Icon(r == AudioServiceRepeatMode.one ? Icons.repeat_one : Icons.repeat),
              onPressed: () => handler.setRepeatMode(r == AudioServiceRepeatMode.none
                  ? AudioServiceRepeatMode.all
                  : r == AudioServiceRepeatMode.all
                      ? AudioServiceRepeatMode.one
                      : AudioServiceRepeatMode.none),
            );
          },
        ),
      ],
    );
  }
}
