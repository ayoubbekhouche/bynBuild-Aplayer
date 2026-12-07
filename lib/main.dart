import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  PlayerHandler() {
    _init();
  }

  Future<void> _init() async {
    _sp = await SharedPreferences.getInstance();
    favs.value = (_sp!.getStringList('favs') ?? <String>[]).toSet();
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
    try {
      await _p.setAudioSource(AudioSource.uri(Uri.parse(it.id)));
      _fails = 0;
      unawaited(_p.play());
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
      artUri: Uri.parse('content://media/external/audio/albumart/$aid'),
      extras: {'sid': '$id', 'rid': id, 'aid': aid, 'date': (m['date'] as num?)?.toInt() ?? 0},
    );
  }).toList();
  list.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
  return list;
}

String fmt(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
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

// ───────────────────────── Home ─────────────────────────

class Home extends StatefulWidget {
  const Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  List<MediaItem> songs = [];
  String status = 'loading';
  int tab = 0;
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

  Widget _body() {
    switch (status) {
      case 'loading':
        return const Center(child: CircularProgressIndicator());
      case 'denied':
        return Msg(
          icon: Icons.lock_outline,
          text: 'نحتاج إذن الوصول إلى الموسيقى لعرض أغانيك',
          actions: [
            FilledButton(onPressed: () => _load(), child: const Text('السماح')),
            OutlinedButton(
              onPressed: () => _ch.invokeMethod('settings'),
              child: const Text('فتح الإعدادات'),
            ),
          ],
        );
      case 'error':
        return Msg(
          icon: Icons.error_outline,
          text: 'حدث خطأ أثناء قراءة الأغاني',
          actions: [FilledButton(onPressed: () => _load(), child: const Text('إعادة المحاولة'))],
        );
      case 'empty':
        return Msg(
          icon: Icons.library_music_outlined,
          text: 'لم يتم العثور على أغانٍ على جهازك',
          actions: [FilledButton(onPressed: () => _load(), child: const Text('تحديث'))],
        );
    }
    return ValueListenableBuilder<Set<String>>(
      valueListenable: handler.favs,
      builder: (context, favs, _) {
        var list = tab == 1
            ? songs.where((s) => favs.contains(s.extras!['sid'])).toList()
            : songs;
        if (q.isNotEmpty) {
          final k = q.toLowerCase();
          list = list
              .where((s) =>
                  s.title.toLowerCase().contains(k) || (s.artist ?? '').toLowerCase().contains(k))
              .toList();
        }
        list = [...list];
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
        if (list.isEmpty) {
          return Msg(
            icon: tab == 1 ? Icons.favorite_border : Icons.search_off,
            text: tab == 1 && q.isEmpty
                ? 'لا توجد أغانٍ مفضلة بعد\nاضغط على القلب بجانب أي أغنية'
                : 'لا توجد نتائج',
          );
        }
        return StreamBuilder<MediaItem?>(
          stream: handler.mediaItem,
          builder: (context, snap) {
            final cur = snap.data?.id;
            final cs = Theme.of(context).colorScheme;
            return RefreshIndicator(
              onRefresh: () => _load(silent: true),
              child: ListView.builder(
                itemCount: list.length + 1,
                itemBuilder: (context, i) {
                  if (i == 0) {
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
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
                                    onPressed: () =>
                                        handler.setShuffleMode(AudioServiceShuffleMode.none),
                                    icon: const Icon(Icons.shuffle_on_outlined),
                                    label: const Text('إيقاف العشوائي'),
                                  )
                                : FilledButton.tonalIcon(
                                    onPressed: () async {
                                      await handler.setShuffleMode(AudioServiceShuffleMode.all);
                                      await handler.playList(list, Random().nextInt(list.length));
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
                  final fav = favs.contains(s.extras!['sid']);
                  final playing = s.id == cur;
                  return ListTile(
                    leading: Art(item: s, size: 48),
                    title: Text(s.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: playing ? cs.primary : null,
                            fontWeight: playing ? FontWeight.bold : null)),
                    subtitle: Text(s.artist ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: IconButton(
                      icon: Icon(fav ? Icons.favorite : Icons.favorite_border,
                          color: fav ? Colors.pinkAccent : null),
                      onPressed: () => handler.toggleFav(s.extras!['sid'] as String),
                    ),
                    onTap: () => handler.playList(list, i - 1),
                  );
                },
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: searching
            ? TextField(
                controller: sc,
                autofocus: true,
                decoration: const InputDecoration(
                    hintText: 'ابحث عن أغنية أو فنان', border: InputBorder.none),
                onChanged: (v) => setState(() => q = v.trim()),
              )
            : const Text('Aplayer', style: TextStyle(fontWeight: FontWeight.bold)),
        actions: [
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
          ValueListenableBuilder<ThemeMode>(
            valueListenable: themeMode,
            builder: (context, m, _) => IconButton(
              icon: Icon(m == ThemeMode.dark ? Icons.light_mode : Icons.dark_mode),
              onPressed: toggleTheme,
            ),
          ),
        ],
      ),
      body: _body(),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const MiniPlayer(),
          NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (i) => setState(() => tab = i),
            destinations: const [
              NavigationDestination(
                  icon: Icon(Icons.music_note_outlined),
                  selectedIcon: Icon(Icons.music_note),
                  label: 'الأغاني'),
              NavigationDestination(
                  icon: Icon(Icons.favorite_border),
                  selectedIcon: Icon(Icons.favorite),
                  label: 'أعجبتني'),
            ],
          ),
        ],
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
      child: Padding(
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

// ───────────────────────── Artwork ─────────────────────────

class Art extends StatefulWidget {
  final MediaItem item;
  final double size;
  final double radius;
  const Art({super.key, required this.item, this.size = 48, this.radius = 12});
  static final Map<int, Uint8List?> cache = {};

  @override
  State<Art> createState() => _ArtState();
}

class _ArtState extends State<Art> {
  late Future<Uint8List?> f;

  @override
  void initState() {
    super.initState();
    f = _get();
  }

  @override
  void didUpdateWidget(Art old) {
    super.didUpdateWidget(old);
    if (old.item.id != widget.item.id) f = _get();
  }

  Future<Uint8List?> _get() async {
    final id = widget.item.extras!['rid'] as int;
    if (Art.cache.containsKey(id)) return Art.cache[id];
    Uint8List? b;
    try {
      b = await _ch.invokeMethod<Uint8List>('art', {'id': id, 'aid': widget.item.extras!['aid']});
    } catch (_) {}
    if (Art.cache.length > 300) Art.cache.clear();
    Art.cache[id] = b;
    return b;
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: SizedBox(
        width: size,
        height: size,
        child: FutureBuilder<Uint8List?>(
          future: f,
          builder: (context, s) {
            final d = s.data;
            if (d != null) {
              return Image.memory(d,
                  fit: BoxFit.cover, gaplessPlayback: true, cacheWidth: (size * 3).round());
            }
            return Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topRight,
                  end: Alignment.bottomLeft,
                  colors: [Color(0xFF4B3BD6), Color(0xFF8B5CF6)],
                ),
              ),
              child: Icon(Icons.music_note, color: Colors.white70, size: size * 0.5),
            );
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
  const PlayPause({super.key, this.size = 32, this.filled = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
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
                  backgroundColor: cs.primary,
                  foregroundColor: cs.onPrimary,
                  padding: const EdgeInsets.all(14))
              : null,
          onPressed: busy ? null : (playing ? handler.pause : handler.play),
          icon: busy
              ? SizedBox(
                  width: size * 0.8,
                  height: size * 0.8,
                  child: const CircularProgressIndicator(strokeWidth: 3))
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
      builder: (context, snap) {
        final it = snap.data;
        if (it == null) return const SizedBox.shrink();
        final cs = Theme.of(context).colorScheme;
        return Material(
          color: cs.surfaceContainerHigh,
          child: InkWell(
            onTap: () => Navigator.push(
                context, MaterialPageRoute(builder: (_) => const PlayerPage())),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              child: Row(
                children: [
                  Art(item: it, size: 46, radius: 10),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(it.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.bold)),
                        Text(it.artist ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                      ],
                    ),
                  ),
                  const PlayPause(),
                  IconButton(
                      iconSize: 28,
                      icon: const Icon(Icons.skip_next_rounded),
                      onPressed: handler.skipToNext),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class PlayerPage extends StatelessWidget {
  const PlayerPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
            icon: const Icon(Icons.keyboard_arrow_down, size: 32),
            onPressed: () => Navigator.pop(context)),
        title: const Text('قيد التشغيل'),
        centerTitle: true,
      ),
      body: StreamBuilder<MediaItem?>(
        stream: handler.mediaItem,
        builder: (context, snap) {
          final it = snap.data;
          if (it == null) {
            WidgetsBinding.instance
                .addPostFrameCallback((_) => Navigator.of(context).maybePop());
            return const SizedBox.shrink();
          }
          final cs = Theme.of(context).colorScheme;
          final size = (MediaQuery.of(context).size.width * 0.8).clamp(200.0, 340.0);
          return SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              children: [
                const SizedBox(height: 12),
                Art(item: it, size: size, radius: 28),
                const SizedBox(height: 28),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(it.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .titleLarge
                                  ?.copyWith(fontWeight: FontWeight.bold)),
                          const SizedBox(height: 4),
                          Text(it.artist ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 16)),
                        ],
                      ),
                    ),
                    ValueListenableBuilder<Set<String>>(
                      valueListenable: handler.favs,
                      builder: (context, f, _) {
                        final fav = f.contains(it.extras!['sid']);
                        return IconButton(
                          iconSize: 32,
                          color: fav ? Colors.pinkAccent : null,
                          icon: Icon(fav ? Icons.favorite : Icons.favorite_border),
                          onPressed: () => handler.toggleFav(),
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                const SeekBar(),
                const SizedBox(height: 8),
                const Controls(),
                const SizedBox(height: 24),
              ],
            ),
          );
        },
      ),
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
        final max = total.inMilliseconds > 0
            ? total.inMilliseconds.toDouble()
            : (pos.inMilliseconds + 1000).toDouble();
        final val = (_drag ?? pos.inMilliseconds.toDouble()).clamp(0.0, max);
        return Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              Slider(
                value: val,
                max: max,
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
                    Text(fmt(Duration(milliseconds: val.round()))),
                    Text(fmt(total)),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class Controls extends StatelessWidget {
  const Controls({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: handler.shuffleOn,
            builder: (context, on, _) => IconButton(
              icon: Icon(Icons.shuffle, color: on ? cs.primary : null),
              onPressed: () => handler
                  .setShuffleMode(on ? AudioServiceShuffleMode.none : AudioServiceShuffleMode.all),
            ),
          ),
          IconButton(
              iconSize: 40,
              icon: const Icon(Icons.skip_previous_rounded),
              onPressed: handler.skipToPrevious),
          const PlayPause(size: 44, filled: true),
          IconButton(
              iconSize: 40,
              icon: const Icon(Icons.skip_next_rounded),
              onPressed: handler.skipToNext),
          ValueListenableBuilder<AudioServiceRepeatMode>(
            valueListenable: handler.repeat,
            builder: (context, r, _) => IconButton(
              icon: Icon(r == AudioServiceRepeatMode.one ? Icons.repeat_one : Icons.repeat,
                  color: r != AudioServiceRepeatMode.none ? cs.primary : null),
              onPressed: () => handler.setRepeatMode(r == AudioServiceRepeatMode.none
                  ? AudioServiceRepeatMode.all
                  : r == AudioServiceRepeatMode.all
                      ? AudioServiceRepeatMode.one
                      : AudioServiceRepeatMode.none),
            ),
          ),
        ],
      ),
    );
  }
}
