import 'dart:async';
import 'dart:io';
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
  Timer? _sleep;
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
    artPath(it).then((path) {
      if (path != null && mediaItem.value?.id == it.id) {
        mediaItem.add(it.copyWith(artUri: Uri.file(path)));
      }
    });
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
                    onTap: () {
                      handler.playList(list, i - 1);
                      Navigator.push(
                          context, MaterialPageRoute(builder: (_) => const PlayerPage()));
                    },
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
  const PlayPause({super.key, this.size = 32, this.filled = false});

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
                  padding: const EdgeInsets.all(20))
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

// ───────────────────────── Full player ─────────────────────────

class PlayerPage extends StatelessWidget {
  const PlayerPage({super.key});

  Future<void> _sleepDialog(BuildContext context) {
    return showDialog<void>(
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

  Future<void> _speedDialog(BuildContext context) {
    return showDialog<void>(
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

  void _queue(BuildContext context) {
    final items = handler.upcoming;
    final cur = handler.position;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1B1596),
      isScrollControlled: true,
      builder: (c) => SizedBox(
        height: MediaQuery.of(c).size.height * 0.6,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text('قائمة التشغيل (${items.length})',
                  style: const TextStyle(
                      color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
            ),
            Expanded(
              child: ListView.builder(
                controller: ScrollController(initialScrollOffset: max(0.0, (cur - 2) * 64.0)),
                itemExtent: 64,
                itemCount: items.length,
                itemBuilder: (c, i) {
                  final s = items[i];
                  final on = i == cur;
                  return ListTile(
                    leading: Art(item: s, size: 44, radius: 8),
                    title: Text(s.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: on ? Colors.white : Colors.white70,
                            fontWeight: on ? FontWeight.bold : FontWeight.normal)),
                    subtitle: Text(s.artist ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white54)),
                    trailing: on ? const Icon(Icons.graphic_eq, color: Colors.white) : null,
                    onTap: () {
                      handler.jumpTo(i);
                      Navigator.pop(c);
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Theme(
        data: base.copyWith(
          iconButtonTheme: IconButtonThemeData(
              style: IconButton.styleFrom(foregroundColor: Colors.white)),
          sliderTheme: const SliderThemeData(
            activeTrackColor: Colors.white,
            inactiveTrackColor: Colors.white24,
            thumbColor: Colors.white,
            trackHeight: 4,
            thumbShape: RoundSliderThumbShape(enabledThumbRadius: 9),
            overlayShape: RoundSliderOverlayShape(overlayRadius: 16),
          ),
        ),
        child: Scaffold(
          backgroundColor: const Color(0xFF14108A),
          body: StreamBuilder<MediaItem?>(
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
              final size = min(mq.size.width - 56, mq.size.height * 0.42);
              return Container(
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color(0xFF3B25CC),
                      Color(0xFF14108A),
                      Color(0xFF1D17A8),
                      Color(0xFF5B3CF5),
                    ],
                    stops: [0, 0.35, 0.7, 1],
                  ),
                ),
                child: SafeArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                          minHeight: mq.size.height - mq.padding.top - mq.padding.bottom),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              IconButton(
                                  iconSize: 36,
                                  icon: const Icon(Icons.keyboard_arrow_down),
                                  onPressed: () => Navigator.pop(context)),
                              Row(
                                children: [
                                  ValueListenableBuilder<Set<String>>(
                                    valueListenable: handler.favs,
                                    builder: (context, f, _) {
                                      final fav = f.contains(it.extras!['sid']);
                                      return IconButton(
                                        iconSize: 28,
                                        style: IconButton.styleFrom(
                                            foregroundColor:
                                                fav ? Colors.pinkAccent : Colors.white),
                                        icon: Icon(fav ? Icons.favorite : Icons.favorite_border),
                                        onPressed: () => handler.toggleFav(),
                                      );
                                    },
                                  ),
                                  PopupMenuButton<String>(
                                    iconColor: Colors.white,
                                    onSelected: (v) {
                                      if (v == 'sleep') _sleepDialog(context);
                                      if (v == 'speed') _speedDialog(context);
                                    },
                                    itemBuilder: (_) => const [
                                      PopupMenuItem(value: 'sleep', child: Text('مؤقت النوم')),
                                      PopupMenuItem(value: 'speed', child: Text('سرعة التشغيل')),
                                    ],
                                  ),
                                ],
                              ),
                            ],
                          ),
                          Container(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(32),
                              boxShadow: const [
                                BoxShadow(color: Colors.black38, blurRadius: 30, offset: Offset(0, 12))
                              ],
                            ),
                            child: Art(item: it, size: size, radius: 32),
                          ),
                          Column(
                            children: [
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
                            ],
                          ),
                          const SeekBar(),
                          const Controls(),
                          Row(
                            children: [
                              IconButton(
                                  iconSize: 28,
                                  icon: const Icon(Icons.queue_music),
                                  onPressed: () => _queue(context)),
                              const Spacer(),
                              SizedBox(width: mq.size.width * 0.5, child: const VolumeBar()),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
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
