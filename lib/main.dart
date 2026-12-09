import 'dart:convert';

// Flutter 3.50.2 marks the stable Material library as deprecated while its
// suggested replacement is not a published dependency for this application.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

void main() => runApp(const IptvApp());

// Visual language adapted from the supplied IPTV reference: deep charcoal
// surfaces, red focus states and small gold metadata badges.
const _bg = Color(0xFF0B0C10);
const _panel = Color(0xFF17191F);
const _panelRaised = Color(0xFF20232B);
const _accent = Color(0xFFE51E3E);
const _gold = Color(0xFFD39B35);

enum SourceKind { m3u, xtream }

enum MediaKind { live, movies, series }

class PlaylistSource {
  final SourceKind kind;
  final String name, url, username, password;
  const PlaylistSource(
      {required this.kind,
      required this.name,
      required this.url,
      this.username = '',
      this.password = ''});
  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'name': name,
        'url': url,
        'username': username,
        'password': password
      };
  factory PlaylistSource.fromJson(Map<String, dynamic> j) => PlaylistSource(
      kind: SourceKind.values
          .firstWhere((e) => e.name == j['kind'], orElse: () => SourceKind.m3u),
      name: j['name'] ?? 'قائمتي',
      url: j['url'] ?? '',
      username: j['username'] ?? '',
      password: j['password'] ?? '');
}

class MediaEntry {
  final String title, url, logo, group, id, extension;
  final MediaKind kind;
  const MediaEntry(
      {required this.title,
      required this.url,
      required this.kind,
      this.logo = '',
      this.group = '',
      this.id = '',
      this.extension = ''});
}

const _bundledSource = PlaylistSource(
    kind: SourceKind.m3u,
    name: 'قائمة القنوات المرفقة',
    url: 'asset://tv_channels.m3u');

class IptvApp extends StatelessWidget {
  const IptvApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
      title: 'Youssftv',
      debugShowCheckedModeBanner: false,
      builder: (context, child) => Shortcuts(shortcuts: const {
            SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
          }, child: child ?? const SizedBox.shrink()),
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: _bg,
        colorScheme: ColorScheme.fromSeed(
            seedColor: _accent, brightness: Brightness.dark),
        fontFamily: 'Roboto',
        inputDecorationTheme: InputDecorationTheme(
            filled: true,
            fillColor: _panelRaised,
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none),
            focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: _accent))),
      ),
      home: const HomeScreen());
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  PlaylistSource? source;
  MediaKind kind = MediaKind.live;
  List<MediaEntry> entries = [];
  List<String> categories = [];
  String selectedCategory = 'الكل', search = '';
  bool loading = false;
  bool showAdult = false;
  bool showSideNavigation = false;
  String? error;
  final searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    // Avoid initializing a native video decoder during the TV launcher frame.
    // Some Android TV firmwares close the activity before Flutter paints when
    // an unsupported background codec is opened during startup.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _restore();
    });
  }

  @override
  void dispose() {
    searchController.dispose();
    super.dispose();
  }

  Future<void> _playEntry(MediaEntry entry, {List<MediaEntry>? queue}) async {
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => PlayerScreen(entry: entry, queue: queue ?? [entry])));
  }

  Future<void> _restore() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('iptv_source');
    showAdult = p.getBool('iptv_show_adult') ?? false;
    if (raw != null) {
      try {
        source = PlaylistSource.fromJson(jsonDecode(raw));
      } catch (_) {}
    }
    source ??= _bundledSource;
    if (raw == null) {
      await p.setString('iptv_source', jsonEncode(source!.toJson()));
    }
    if (mounted) {
      setState(() {});
      await _connect();
    }
  }

  Future<void> _save(PlaylistSource s) async {
    source = s;
    final p = await SharedPreferences.getInstance();
    await p.setString('iptv_source', jsonEncode(s.toJson()));
    if (mounted) {
      setState(() {
        entries = [];
        categories = [];
        selectedCategory = 'الكل';
        error = null;
      });
    }
    await _connect();
  }

  Future<void> _connect() async {
    final s = source;
    if (s == null) {
      _editSource();
      return;
    }
    setState(() {
      loading = true;
      error = null;
      entries = [];
      categories = [];
      selectedCategory = 'الكل';
      kind = MediaKind.live;
    });
    try {
      if (s.kind == SourceKind.m3u) {
        final text = s.url.startsWith('asset://')
            ? await rootBundle.loadString('assets/tv_channels.m3u')
            : await _downloadM3u(s.url);
        final parsed = _parseM3u(text);
        if (parsed.isEmpty) {
          throw Exception('لم نعثر على قنوات في القائمة. تحقق من رابط M3U.');
        }
        entries = parsed;
        categories = _categoriesFor(MediaKind.live);
      } else {
        kind = MediaKind.live;
        await _checkXtream();
        await _loadXtreamKind(MediaKind.live);
        return;
      }
    } catch (e) {
      error = _friendlyError(e);
    }
    if (mounted) {
      setState(() {
        loading = false;
      });
    }
  }

  Future<String> _downloadM3u(String url) async {
    final r =
        await http.get(Uri.parse(url)).timeout(const Duration(seconds: 45));
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw Exception('تعذّر تحميل القائمة (HTTP ${r.statusCode})');
    }
    return utf8.decode(r.bodyBytes, allowMalformed: true);
  }

  Future<List<dynamic>> _xtream(String action) async {
    final s = source!;
    final uri = Uri.parse(s.url.endsWith('/') ? s.url : '${s.url}/')
        .resolve('player_api.php')
        .replace(queryParameters: {
      'username': s.username,
      'password': s.password,
      'action': action
    });
    final r = await http.get(uri).timeout(const Duration(seconds: 25));
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw Exception('تعذّر الاتصال بالخادم (HTTP ${r.statusCode})');
    }
    final decoded = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
    if (decoded is List) return decoded;
    if (decoded is Map &&
        decoded['user_info'] != null &&
        decoded['user_info']['auth'] == 0) {
      throw Exception('بيانات الدخول غير صحيحة.');
    }
    throw Exception('استجابة غير متوقعة من خادم Xtream.');
  }

  Future<void> _checkXtream() async {
    final s = source!;
    final uri = Uri.parse(s.url.endsWith('/') ? s.url : '${s.url}/')
        .resolve('player_api.php')
        .replace(
            queryParameters: {'username': s.username, 'password': s.password});
    final r = await http.get(uri).timeout(const Duration(seconds: 25));
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw Exception('تعذّر الاتصال بالخادم (HTTP ${r.statusCode})');
    }
    final data = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
    if (data is! Map || data['user_info'] == null) {
      throw Exception('استجابة غير متوقعة من خادم Xtream.');
    }
    if ('${data['user_info']['auth']}' == '0') {
      throw Exception('بيانات الدخول غير صحيحة.');
    }
  }

  String _streamUrl(PlaylistSource s, MediaKind k, String id, String ext) {
    final segment = k == MediaKind.live
        ? 'live'
        : k == MediaKind.movies
            ? 'movie'
            : 'series';
    return '${s.url.replaceFirst(RegExp(r'/+$'), '')}/$segment/${Uri.encodeComponent(s.username)}/${Uri.encodeComponent(s.password)}/$id.$ext';
  }

  List<MediaEntry> _parseM3u(String text) {
    final result = <MediaEntry>[];
    String title = '', logo = '', group = '', info = '';
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.startsWith('#EXTINF')) {
        final comma = _titleDelimiter(line);
        info = comma >= 0 ? line.substring(0, comma) : line;
        title = comma >= 0 ? line.substring(comma + 1).trim() : '';
        if (title.isEmpty) title = _attr(info, 'tvg-name');
        if (title.isEmpty) title = _attr(info, 'tvg-id');
        logo = _attr(info, 'tvg-logo');
        group = _attr(info, 'group-title');
      } else if (line.isNotEmpty && !line.startsWith('#') && title.isNotEmpty) {
        final lowerUrl = line.toLowerCase();
        final lowerGroup = group.toLowerCase();
        final test = '$group $title'.toLowerCase();
        final media = lowerUrl.contains('/series/')
            ? MediaKind.series
            : lowerUrl.contains('/movie/')
                ? MediaKind.movies
                : (RegExp(r'^(netflix|amazon|disney|hulu|hbo)\s*\|')
                            .hasMatch(lowerGroup) ||
                        RegExp(r'^(vod|movies?|films?)\b')
                            .hasMatch(lowerGroup) ||
                        test.contains('أفلام') ||
                        test.contains('افلام'))
                    ? MediaKind.movies
                    : (RegExp(r'^(tv\s*)?series\b').hasMatch(lowerGroup) ||
                            lowerGroup.contains('مسلسل'))
                        ? MediaKind.series
                        : MediaKind.live;
        result.add(MediaEntry(
            title: title, url: line, logo: logo, group: group, kind: media));
        title = '';
        logo = '';
        group = '';
      }
    }
    return result;
  }

  int _titleDelimiter(String line) {
    var quoted = false;
    for (var i = 0; i < line.length; i++) {
      if (line[i] == '"') {
        quoted = !quoted;
      } else if (line[i] == ',' && !quoted) {
        return i;
      }
    }
    return -1;
  }

  String _attr(String line, String key) =>
      RegExp('$key="([^"]*)"', caseSensitive: false)
          .firstMatch(line)
          ?.group(1) ??
      '';
  List<String> _categoriesFor(MediaKind k) => entries
      .where((e) =>
          e.kind == k && e.group.isNotEmpty && (showAdult || !_isAdult(e)))
      .map((e) => e.group)
      .toSet()
      .toList()
    ..sort();
  String _friendlyError(Object e) {
    final s = e.toString();
    if (s.contains('SocketException') || s.contains('Failed host lookup')) {
      return 'لا يوجد اتصال بالخادم. تحقق من الإنترنت أو عنوان القائمة.';
    }
    if (s.contains('TimeoutException')) {
      return 'انتهت مهلة الاتصال. حاول مرة أخرى.';
    }
    return s.replaceFirst('Exception: ', '');
  }

  void _showKind(MediaKind k, {String category = 'الكل'}) {
    setState(() {
      kind = k;
      selectedCategory = category;
      if (source?.kind != SourceKind.xtream) categories = _categoriesFor(k);
    });
    if (source?.kind == SourceKind.xtream) {
      setState(() {
        entries = [];
        categories = [];
        loading = true;
        error = null;
      });
      _loadXtreamKind(k);
    }
  }

  Future<void> _loadXtreamKind(MediaKind k) async {
    try {
      final action = k == MediaKind.live
          ? 'get_live_streams'
          : k == MediaKind.movies
              ? 'get_vod_streams'
              : 'get_series';
      final catsAction = k == MediaKind.live
          ? 'get_live_categories'
          : k == MediaKind.movies
              ? 'get_vod_categories'
              : 'get_series_categories';
      final data = await Future.wait([_xtream(action), _xtream(catsAction)]);
      final cats = {
        for (final c in data[1])
          '${c['category_id']}': '${c['category_name'] ?? ''}'
      };
      final s = source!;
      final list = data[0].whereType<Map>().map((x) {
        final m = Map<String, dynamic>.from(x);
        final id = '${m['stream_id'] ?? m['series_id'] ?? ''}';
        final ext =
            '${m['container_extension'] ?? (k == MediaKind.live ? 'm3u8' : 'mp4')}';
        return MediaEntry(
            title: '${m['name'] ?? 'بدون اسم'}',
            url: _streamUrl(s, k, id, ext),
            kind: k,
            id: id,
            extension: ext,
            logo: '${m['stream_icon'] ?? m['cover'] ?? ''}',
            group: cats['${m['category_id'] ?? ''}'] ?? '');
      }).toList();
      if (mounted) {
        setState(() {
          entries = list;
          categories = _categoriesFor(k);
          loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          loading = false;
          error = _friendlyError(e);
        });
      }
    }
  }

  Future<void> _editSource() async {
    final result = await showDialog<PlaylistSource>(
        context: context,
        barrierDismissible: false,
        builder: (_) => SourceDialog(initial: source));
    if (result != null) await _save(result);
  }

  Future<void> _openEntry(MediaEntry e, {List<MediaEntry>? queue}) async {
    if (e.kind == MediaKind.series && source?.kind == SourceKind.xtream) {
      await _openSeries(e);
      return;
    }
    if (e.url.isEmpty) return;
    if (!mounted) return;
    await _playEntry(e, queue: queue);
  }

  Future<void> _openSeries(MediaEntry series) async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final s = source!;
      final uri = Uri.parse(s.url.endsWith('/') ? s.url : '${s.url}/')
          .resolve('player_api.php')
          .replace(queryParameters: {
        'username': s.username,
        'password': s.password,
        'action': 'get_series_info',
        'series_id': series.id
      });
      final r = await http.get(uri).timeout(const Duration(seconds: 25));
      if (r.statusCode < 200 || r.statusCode >= 300) {
        throw Exception('تعذّر تحميل حلقات المسلسل.');
      }
      final data = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
      final episodes = <MediaEntry>[];
      if (data is Map && data['episodes'] is Map) {
        final seasonMap = Map<String, dynamic>.from(data['episodes']);
        final seasons = seasonMap.keys.toList()
          ..sort(
              (a, b) => (int.tryParse(a) ?? 0).compareTo(int.tryParse(b) ?? 0));
        for (final season in seasons) {
          for (final raw in (seasonMap[season] as List? ?? [])) {
            if (raw is Map) {
              final m = Map<String, dynamic>.from(raw);
              final id = '${m['id'] ?? ''}';
              final ext = '${m['container_extension'] ?? 'mp4'}';
              episodes.add(MediaEntry(
                  title:
                      'الموسم $season • الحلقة ${m['episode_num'] ?? ''}  ${m['title'] ?? ''}',
                  url: _streamUrl(s, MediaKind.series, id, ext),
                  kind: MediaKind.live,
                  extension: ext));
            }
          }
        }
      }
      if (!mounted) return;
      if (episodes.isEmpty) {
        throw Exception('لا توجد حلقات متاحة لهذا المسلسل.');
      }
      final picked = await showModalBottomSheet<MediaEntry>(
          context: context,
          isScrollControlled: true,
          backgroundColor: _panel,
          builder: (context) => SafeArea(
              child: SizedBox(
                  height: MediaQuery.sizeOf(context).height * .72,
                  child: Column(children: [
                    Padding(
                        padding: const EdgeInsets.all(18),
                        child: Text(series.title,
                            style: const TextStyle(
                                fontSize: 20, fontWeight: FontWeight.bold))),
                    Expanded(
                        child: ListView.builder(
                            itemCount: episodes.length,
                            itemBuilder: (_, i) => ListTile(
                                leading: const Icon(Icons.play_circle_outline,
                                    color: _accent),
                                title: Text(episodes[i].title,
                                    textDirection: TextDirection.rtl),
                                onTap: () =>
                                    Navigator.pop(context, episodes[i]))))
                  ]))));
      if (picked != null && mounted) await _playEntry(picked, queue: episodes);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_friendlyError(e))));
      }
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final filtered = entries
        .where((e) =>
            e.kind == kind &&
            (showAdult || !_isAdult(e)) &&
            (selectedCategory == 'الكل' || e.group == selectedCategory) &&
            (search.isEmpty ||
                e.title.toLowerCase().contains(search.toLowerCase())))
        .toList();
    return Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          drawer: _drawer(backgroundColor: _panel.withValues(alpha: .98)),
          body: Focus(
              autofocus: true,
              onKeyEvent: _homeRemoteKey,
              child: Stack(fit: StackFit.expand, children: [
                Positioned.fill(
                    child: DecoratedBox(
                        decoration: BoxDecoration(
                            gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                      Colors.black.withValues(alpha: .56),
                      _bg.withValues(alpha: .82)
                    ])))),
                SafeArea(
                    child: Column(children: [
                  _header(),
                  if (source != null && !loading) _heroBanner(),
                  if (source != null &&
                      !loading &&
                      error == null &&
                      entries.isNotEmpty)
                    _sectionHeader(),
                  Expanded(
                      child: loading
                          ? const Center(
                              child: CircularProgressIndicator(color: _accent))
                          : error != null
                              ? _errorPanel()
                              : entries.isEmpty
                                  ? _emptyPanel()
                                  : _grid(filtered)),
                ])),
                if (source != null && !showSideNavigation)
                  PositionedDirectional(
                      top: 170,
                      end: 0,
                      child: Material(
                          color: _accent,
                          borderRadius: const BorderRadiusDirectional.only(
                              topStart: Radius.circular(14),
                              bottomStart: Radius.circular(14)),
                          child: IconButton(
                              tooltip: 'فتح القوائم الجانبية',
                              onPressed: () =>
                                  setState(() => showSideNavigation = true),
                              icon: const Icon(Icons.chevron_left_rounded)))),
                if (showSideNavigation) _sideNavigation(),
              ])),
        ));
  }

  Widget _heroBanner() => Padding(
        padding: const EdgeInsets.fromLTRB(18, 4, 18, 12),
        child: LayoutBuilder(builder: (context, box) {
          final compact = box.maxWidth < 560;
          final title = kind == MediaKind.live
              ? 'شاهد البث المباشر بلا حدود'
              : kind == MediaKind.movies
                  ? 'ليلة سينمائية تبدأ الآن'
                  : 'حلقاتك المفضلة في مكان واحد';
          final subtitle = kind == MediaKind.live
              ? 'استكشف قنواتك ورتّب مشاهدتك بسرعة'
              : 'اختر محتوى، استرخِ، ودع المشاهدة تبدأ';
          return Container(
            height: compact ? 142 : 178,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              gradient: const LinearGradient(
                begin: AlignmentDirectional.topStart,
                end: AlignmentDirectional.bottomEnd,
                colors: [
                  Color(0xFF2D1220),
                  Color(0xFF121827),
                  Color(0xFF101217)
                ],
              ),
              border: Border.all(color: _accent.withValues(alpha: .28)),
              boxShadow: [
                BoxShadow(
                    color: _accent.withValues(alpha: .12),
                    blurRadius: 28,
                    offset: const Offset(0, 12))
              ],
            ),
            child: Stack(children: [
              PositionedDirectional(
                  end: -24,
                  top: -42,
                  child: Container(
                      width: 190,
                      height: 190,
                      decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _accent.withValues(alpha: .12)))),
              PositionedDirectional(
                  end: 42,
                  bottom: -58,
                  child: Container(
                      width: 150,
                      height: 150,
                      decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _gold.withValues(alpha: .07)))),
              Padding(
                  padding: EdgeInsets.all(compact ? 18 : 25),
                  child: Row(children: [
                    Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                          Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 9, vertical: 4),
                              decoration: BoxDecoration(
                                  color: _accent.withValues(alpha: .18),
                                  borderRadius: BorderRadius.circular(20)),
                              child: Text(
                                  kind == MediaKind.live
                                      ? 'LIVE NOW'
                                      : 'YOUSSFTV ORIGINAL',
                                  style: const TextStyle(
                                      color: _accent,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w900,
                                      letterSpacing: 1))),
                          const SizedBox(height: 10),
                          Text(title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: compact ? 19 : 25,
                                  fontWeight: FontWeight.w900,
                                  height: 1.1)),
                          const SizedBox(height: 6),
                          Text(subtitle,
                              style: const TextStyle(
                                  color: Colors.white60, fontSize: 12)),
                        ])),
                    if (!compact)
                      Padding(
                          padding: const EdgeInsetsDirectional.only(start: 20),
                          child: Image.asset('assets/salimtv_app_icon.png',
                              width: 92, height: 92)),
                  ])),
            ]),
          );
        }),
      );

  Widget _sectionHeader() => Padding(
        padding: const EdgeInsets.fromLTRB(20, 2, 20, 0),
        child: Row(children: [
          Container(
              width: 4,
              height: 25,
              decoration: BoxDecoration(
                  color: _accent, borderRadius: BorderRadius.circular(4))),
          const SizedBox(width: 10),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(
                    selectedCategory == 'الكل'
                        ? _kindLabel(kind)
                        : selectedCategory,
                    style: const TextStyle(
                        fontSize: 19, fontWeight: FontWeight.w800)),
                Text('${_countFor(kind)} عنصر متاح للمشاهدة',
                    style:
                        const TextStyle(color: Colors.white54, fontSize: 11)),
              ])),
          if (search.isNotEmpty)
            Text('نتائج البحث',
                style: TextStyle(
                    color: _accent.withValues(alpha: .9),
                    fontSize: 12,
                    fontWeight: FontWeight.bold)),
        ]),
      );

  Widget _drawer({Color? backgroundColor}) => Drawer(
      backgroundColor: backgroundColor,
      child: SafeArea(
          child: Column(children: [
        Padding(
            padding: const EdgeInsets.fromLTRB(18, 22, 18, 16),
            child: Row(children: [
              Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                      color: _accent, borderRadius: BorderRadius.circular(14)),
                  child: const Icon(Icons.play_arrow_rounded,
                      color: Colors.white, size: 30)),
              const SizedBox(width: 12),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    const Text('Youssftv',
                        style: TextStyle(
                            fontSize: 18, fontWeight: FontWeight.bold)),
                    Text(source?.name ?? 'اختر قائمة',
                        style: const TextStyle(color: Colors.white60),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ])),
            ])),
        ListTile(
            leading: _referenceIcon('ic_home_1.png'),
            title: const Text('قائمة القنوات المرفقة'),
            selected: source?.url == _bundledSource.url,
            onTap: () {
              Navigator.pop(context);
              _save(_bundledSource);
            }),
        ListTile(
            leading: _referenceIcon('ic_folder.png'),
            title: const Text('إضافة أو تغيير المصدر'),
            onTap: () {
              Navigator.pop(context);
              _editSource();
            }),
        const Divider(height: 18, indent: 16, endIndent: 16),
        SwitchListTile(
            secondary: const Icon(Icons.lock_outline),
            title: const Text('إظهار تصنيفات +18'),
            subtitle: const Text('مخفية افتراضيًا'),
            value: showAdult,
            onChanged: _setAdult),
        Expanded(
            child: ListView(children: [
          for (final k in MediaKind.values)
            if (_countFor(k) > 0)
              ExpansionTile(
                leading: _referenceIcon(k == MediaKind.live
                    ? 'ic_tv_1.png'
                    : k == MediaKind.movies
                        ? 'ic_movies_1.png'
                        : 'ic_series_1.png'),
                title: Text('${_kindLabel(k)} (${_countFor(k)})'),
                initiallyExpanded: k == kind,
                children: [
                  ListTile(
                      dense: true,
                      leading: const Icon(Icons.grid_view_rounded),
                      title: const Text('الكل'),
                      selected: kind == k && selectedCategory == 'الكل',
                      onTap: () => _selectDrawer(k, 'الكل')),
                  for (final category in _categoriesFor(k))
                    ListTile(
                        dense: true,
                        leading: _referenceIcon('ic_folder.png', size: 19),
                        title: Text(category,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        selected: kind == k && selectedCategory == category,
                        onTap: () => _selectDrawer(k, category)),
                ],
              ),
        ])),
      ])));
  Widget _referenceIcon(String file,
          {double size = 23, Color color = _accent}) =>
      Image.asset('assets/reference/$file',
          width: size,
          height: size,
          color: color,
          colorBlendMode: BlendMode.srcIn,
          errorBuilder: (_, __, ___) =>
              Icon(Icons.folder_outlined, color: color, size: size));
  int _countFor(MediaKind k) =>
      entries.where((e) => e.kind == k && (showAdult || !_isAdult(e))).length;
  bool _isAdult(MediaEntry e) =>
      RegExp(r'18\+|xxx', caseSensitive: false).hasMatch(e.group);
  Future<void> _setAdult(bool value) async {
    setState(() {
      showAdult = value;
      categories = _categoriesFor(kind);
      if (!value && selectedCategory.toLowerCase().contains('xxx')) {
        selectedCategory = 'الكل';
      }
    });
    final p = await SharedPreferences.getInstance();
    await p.setBool('iptv_show_adult', value);
  }

  String _kindLabel(MediaKind k) => k == MediaKind.live
      ? 'قنوات مباشرة'
      : k == MediaKind.movies
          ? 'أفلام'
          : 'مسلسلات';
  void _selectDrawer(MediaKind k, String category) {
    Navigator.pop(context);
    _showKind(k, category: category);
  }

  KeyEventResult _homeRemoteKey(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        !showSideNavigation &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      setState(() => showSideNavigation = true);
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent &&
        showSideNavigation &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      setState(() => showSideNavigation = false);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _sideNavigation() => PositionedDirectional(
        top: 0,
        bottom: 0,
        end: 0,
        width: 286,
        child: Material(
          color: const Color(0xFF11141C).withValues(alpha: .98),
          elevation: 22,
          child: SafeArea(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 10, 8),
                    child: Row(children: [
                      Container(
                          width: 35,
                          height: 35,
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                              color: _accent,
                              borderRadius: BorderRadius.circular(11)),
                          child: Image.asset('assets/salimtv_app_icon.png')),
                      const SizedBox(width: 9),
                      const Expanded(
                          child: Text('التنقل السريع',
                              style: TextStyle(
                                  fontSize: 17, fontWeight: FontWeight.w800))),
                      IconButton(
                          onPressed: () =>
                              setState(() => showSideNavigation = false),
                          icon: const Icon(Icons.chevron_right_rounded)),
                    ]),
                  ),
                  Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      child: TextField(
                        controller: searchController,
                        onChanged: (v) => setState(() => search = v),
                        decoration: const InputDecoration(
                            hintText: 'ابحث في المحتوى',
                            prefixIcon: Icon(Icons.search_rounded),
                            isDense: true),
                      )),
                  const SizedBox(height: 10),
                  for (final item in [
                    (MediaKind.live, 'قنوات مباشرة', Icons.live_tv_rounded),
                    (MediaKind.movies, 'أفلام', Icons.movie_creation_outlined),
                    (MediaKind.series, 'مسلسلات', Icons.video_library_outlined),
                  ])
                    _sideNavItem(item.$2, item.$3, item.$1),
                  const Padding(
                      padding:
                          EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      child: Divider(color: Colors.white12)),
                  Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text('التصنيفات',
                          style: TextStyle(
                              color: _accent.withValues(alpha: .9),
                              fontSize: 12,
                              fontWeight: FontWeight.w800))),
                  Expanded(
                      child: ListView(
                    padding: const EdgeInsets.only(top: 6, bottom: 16),
                    children: [
                      _sideCategoryItem('الكل'),
                      for (final category in categories)
                        _sideCategoryItem(category),
                    ],
                  )),
                ]),
          ),
        ),
      );

  Widget _sideNavItem(String label, IconData icon, MediaKind itemKind) {
    final selected = kind == itemKind;
    return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () {
            _showKind(itemKind);
            setState(() => showSideNavigation = false);
          },
          child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
              decoration: BoxDecoration(
                color: selected ? _accent.withValues(alpha: .18) : null,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                    color: selected
                        ? _accent.withValues(alpha: .55)
                        : Colors.transparent),
              ),
              child: Row(children: [
                Icon(icon, color: selected ? _accent : Colors.white60),
                const SizedBox(width: 11),
                Expanded(
                    child: Text(label,
                        style: TextStyle(
                            fontWeight:
                                selected ? FontWeight.w800 : FontWeight.w500,
                            color: selected ? Colors.white : Colors.white70))),
                if (selected)
                  const Icon(Icons.check_circle, color: _accent, size: 17)
              ])),
        ));
  }

  Widget _sideCategoryItem(String category) {
    final selected = selectedCategory == category;
    return ListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 18),
        leading: Icon(
            category == 'الكل'
                ? Icons.grid_view_rounded
                : Icons.folder_outlined,
            size: 19,
            color: selected ? _accent : Colors.white54),
        title: Text(category,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                color: selected ? Colors.white : Colors.white70,
                fontWeight: selected ? FontWeight.bold : FontWeight.normal)),
        selected: selected,
        onTap: () => setState(() {
              selectedCategory = category;
              showSideNavigation = false;
            }));
  }

  Widget _header() => Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 8),
      child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: .24),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white.withValues(alpha: .07))),
          child: Row(children: [
            Builder(
                builder: (context) => IconButton(
                    tooltip: 'القوائم والتصنيفات',
                    onPressed: () => Scaffold.of(context).openDrawer(),
                    icon: const Icon(Icons.menu_rounded))),
            Container(
                width: 44,
                height: 44,
                padding: const EdgeInsets.all(5),
                decoration: BoxDecoration(
                    color: _accent,
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: [
                      BoxShadow(
                          color: _accent.withValues(alpha: .35), blurRadius: 12)
                    ]),
                child: Image.asset('assets/salimtv_app_icon.png',
                    fit: BoxFit.contain)),
            const SizedBox(width: 12),
            Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  const Text('Youssftv',
                      style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w900,
                          height: 1.1,
                          letterSpacing: .6)),
                  Text(source?.name ?? 'مشاهدة التلفزيون والمحتوى',
                      style:
                          const TextStyle(color: Colors.white60, fontSize: 12),
                      overflow: TextOverflow.ellipsis),
                ])),
            Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                    color: const Color(0xFF16352C),
                    borderRadius: BorderRadius.circular(20)),
                child: const Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.circle, color: Color(0xFF4DDB9A), size: 8),
                  SizedBox(width: 5),
                  Text('متصل',
                      style: TextStyle(
                          color: Color(0xFF8FEBC2),
                          fontSize: 11,
                          fontWeight: FontWeight.bold)),
                ])),
            IconButton(
                tooltip: 'إضافة أو تعديل القائمة',
                onPressed: _editSource,
                icon: const Icon(Icons.add_link_rounded)),
            if (source != null)
              IconButton(
                  tooltip: 'تحديث',
                  onPressed: _connect,
                  icon: const Icon(Icons.refresh_rounded)),
          ])));
  Widget _errorPanel() => Center(
      child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.wifi_off_rounded, size: 46, color: Colors.white38),
            const SizedBox(height: 14),
            Text(error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 14),
            FilledButton.icon(
                onPressed: _connect,
                icon: const Icon(Icons.refresh),
                label: const Text('إعادة المحاولة')),
          ])));
  Widget _emptyPanel() => Center(
      child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(
                source == null
                    ? Icons.playlist_add_rounded
                    : Icons.live_tv_outlined,
                size: 58,
                color: _accent.withValues(alpha: .8)),
            const SizedBox(height: 16),
            Text(
                source == null
                    ? 'ابدأ بإضافة قائمة IPTV'
                    : 'لا توجد عناصر هنا بعد',
                style:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(
                source == null
                    ? 'أضف رابط M3U أو بيانات Xtream للبدء.'
                    : 'اختر تصنيفًا آخر أو حدّث القائمة.',
                style: const TextStyle(color: Colors.white60)),
            if (source == null)
              Padding(
                  padding: const EdgeInsets.only(top: 18),
                  child: FilledButton.icon(
                      onPressed: _editSource,
                      icon: const Icon(Icons.add),
                      label: const Text('إضافة قائمة'))),
          ])));
  Widget _grid(List<MediaEntry> list) => LayoutBuilder(builder: (context, box) {
        if (list.isEmpty) {
          return Center(
              child: Text(
                  search.isNotEmpty
                      ? 'لا توجد نتائج مطابقة.'
                      : 'لا توجد عناصر في هذا القسم.',
                  style: const TextStyle(color: Colors.white60, fontSize: 16)));
        }
        final width = box.maxWidth;
        final columns = width >= 1200
            ? 6
            : width >= 850
                ? 5
                : width >= 600
                    ? 4
                    : width >= 390
                        ? 3
                        : 2;
        return FocusTraversalGroup(
            policy: ReadingOrderTraversalPolicy(),
            child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisSpacing: 14,
                    crossAxisSpacing: 14,
                    childAspectRatio: kind == MediaKind.live ? 1.55 : .68),
                itemCount: list.length,
                itemBuilder: (_, i) => _MediaCard(
                    entry: list[i],
                    autofocus: i == 0 && box.maxWidth >= 700,
                    onTap: () => _openEntry(list[i], queue: list))));
      });
}

class _MediaCard extends StatefulWidget {
  final MediaEntry entry;
  final VoidCallback onTap;
  final bool autofocus;
  const _MediaCard(
      {required this.entry, required this.onTap, this.autofocus = false});
  @override
  State<_MediaCard> createState() => _MediaCardState();
}

class _MediaCardState extends State<_MediaCard> {
  bool focused = false;
  @override
  Widget build(BuildContext context) => Card(
      clipBehavior: Clip.antiAlias,
      color: _panel,
      elevation: focused ? 12 : 3,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(
              color: focused ? _accent : Colors.white.withValues(alpha: .10),
              width: focused ? 2 : 1)),
      child: InkWell(
          onTap: widget.onTap,
          autofocus: widget.autofocus,
          onFocusChange: (value) {
            if (focused != value) setState(() => focused = value);
          },
          focusColor: _accent.withValues(alpha: .18),
          child: Stack(fit: StackFit.expand, children: [
            if (widget.entry.logo.isNotEmpty)
              Image.network(widget.entry.logo,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (_, __, ___) => _fallback()),
            if (widget.entry.logo.isEmpty) _fallback(),
            DecoratedBox(
                decoration: BoxDecoration(
                    gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                  _accent.withValues(alpha: focused ? .16 : .03),
                  Colors.black.withValues(alpha: .90)
                ],
                        stops: const [
                  0.32,
                  1
                ]))),
            PositionedDirectional(
                start: 10,
                end: 10,
                bottom: 10,
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (widget.entry.group.isNotEmpty)
                        Text(widget.entry.group,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: _accent,
                                fontSize: 10,
                                fontWeight: FontWeight.w800)),
                      Text(widget.entry.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 13)),
                    ])),
            PositionedDirectional(
                top: 9,
                end: 9,
                child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                        color: widget.entry.kind == MediaKind.live
                            ? _accent
                            : _gold,
                        borderRadius: BorderRadius.circular(20)),
                    child: Text(
                        widget.entry.kind == MediaKind.live ? 'مباشر' : 'HD',
                        style: const TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w900,
                            color: Colors.white)))),
            if (widget.entry.kind == MediaKind.live)
              const PositionedDirectional(
                  top: 9,
                  start: 9,
                  child: Icon(Icons.play_circle_fill,
                      color: Colors.white, size: 23)),
          ])));
  Widget _fallback() => Container(
      color: const Color(0xFF17263B),
      child: Center(
          child: Icon(
              widget.entry.kind == MediaKind.live
                  ? Icons.live_tv_rounded
                  : widget.entry.kind == MediaKind.movies
                      ? Icons.local_movies_rounded
                      : Icons.video_library_rounded,
              size: 36,
              color: Colors.white24)));
}

class SourceDialog extends StatefulWidget {
  final PlaylistSource? initial;
  const SourceDialog({super.key, this.initial});
  @override
  State<SourceDialog> createState() => _SourceDialogState();
}

class _SourceDialogState extends State<SourceDialog> {
  late SourceKind kind;
  late final TextEditingController name, url, user, pass;
  final form = GlobalKey<FormState>();
  @override
  void initState() {
    super.initState();
    final s = widget.initial;
    kind = s?.kind ?? SourceKind.m3u;
    name = TextEditingController(text: s?.name ?? 'قائمتي');
    url = TextEditingController(text: s?.url ?? '');
    user = TextEditingController(text: s?.username ?? '');
    pass = TextEditingController(text: s?.password ?? '');
  }

  @override
  void dispose() {
    name.dispose();
    url.dispose();
    user.dispose();
    pass.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
          title: const Text('إضافة مصدر IPTV'),
          content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                  child: Form(
                      key: form,
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        SegmentedButton<SourceKind>(
                            segments: const [
                              ButtonSegment(
                                  value: SourceKind.m3u,
                                  label: Text('رابط M3U'),
                                  icon: Icon(Icons.link)),
                              ButtonSegment(
                                  value: SourceKind.xtream,
                                  label: Text('Xtream'),
                                  icon: Icon(Icons.dns))
                            ],
                            selected: {
                              kind
                            },
                            onSelectionChanged: (s) =>
                                setState(() => kind = s.first)),
                        const SizedBox(height: 14),
                        TextFormField(
                            controller: name,
                            decoration: const InputDecoration(
                                labelText: 'اسم القائمة',
                                prefixIcon: Icon(Icons.label_outline)),
                            validator: (v) => v == null || v.trim().isEmpty
                                ? 'أدخل اسمًا للقائمة'
                                : null),
                        const SizedBox(height: 10),
                        TextFormField(
                            controller: url,
                            keyboardType: TextInputType.url,
                            decoration: InputDecoration(
                                labelText: kind == SourceKind.m3u
                                    ? 'رابط قائمة M3U'
                                    : 'عنوان الخادم (URL)',
                                hintText: kind == SourceKind.m3u
                                    ? 'https://example.com/list.m3u'
                                    : 'http://server:port',
                                prefixIcon: const Icon(Icons.language)),
                            validator: (v) {
                              if (v == null || v.trim().isEmpty) {
                                return 'أدخل الرابط';
                              }
                              final u = Uri.tryParse(v.trim());
                              if (u == null || !u.hasScheme || u.host.isEmpty) {
                                return 'أدخل رابطًا صحيحًا يبدأ بـ http:// أو https://';
                              }
                              return null;
                            }),
                        if (kind == SourceKind.xtream) ...[
                          const SizedBox(height: 10),
                          TextFormField(
                              controller: user,
                              decoration: const InputDecoration(
                                  labelText: 'اسم المستخدم',
                                  prefixIcon: Icon(Icons.person_outline)),
                              validator: (v) => kind == SourceKind.xtream &&
                                      (v == null || v.isEmpty)
                                  ? 'أدخل اسم المستخدم'
                                  : null),
                          const SizedBox(height: 10),
                          TextFormField(
                              controller: pass,
                              obscureText: true,
                              decoration: const InputDecoration(
                                  labelText: 'كلمة المرور',
                                  prefixIcon: Icon(Icons.lock_outline)),
                              validator: (v) => kind == SourceKind.xtream &&
                                      (v == null || v.isEmpty)
                                  ? 'أدخل كلمة المرور'
                                  : null)
                        ],
                      ])))),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('إلغاء')),
            FilledButton(
                onPressed: () {
                  if (form.currentState!.validate()) {
                    Navigator.pop(
                        context,
                        PlaylistSource(
                            kind: kind,
                            name: name.text.trim(),
                            url: url.text
                                .trim()
                                .replaceFirst(RegExp(r'/+$'), ''),
                            username: user.text.trim(),
                            password: pass.text));
                  }
                },
                child: const Text('حفظ واتصال'))
          ]));
}

class PlayerScreen extends StatefulWidget {
  final MediaEntry entry;
  final List<MediaEntry> queue;
  const PlayerScreen({super.key, required this.entry, required this.queue});
  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  VideoPlayerController? controller;
  String? error;
  late MediaEntry currentEntry;
  late int currentIndex;
  int playlistCursor = 0;
  bool showPlaylist = false;
  @override
  void initState() {
    super.initState();
    currentEntry = widget.entry;
    currentIndex = widget.queue.indexWhere((e) => e.url == widget.entry.url);
    if (currentIndex < 0) currentIndex = 0;
    playlistCursor = currentIndex;
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
      DeviceOrientation.portraitUp
    ]);
    _start();
  }

  Future<void> _start() async {
    try {
      final c = VideoPlayerController.networkUrl(Uri.parse(currentEntry.url));
      controller = c;
      await c.initialize().timeout(const Duration(seconds: 30));
      await c.play();
      c.addListener(_listen);
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) {
        setState(() => error = e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  void _listen() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    controller?.removeListener(_listen);
    controller?.dispose();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  void _togglePlaylist() {
    if (widget.queue.length < 2) return;
    setState(() {
      showPlaylist = !showPlaylist;
      playlistCursor = currentIndex;
    });
  }

  Future<void> _selectPlaylistItem(int index) async {
    if (index < 0 || index >= widget.queue.length) return;
    final next = widget.queue[index];
    if (next.url == currentEntry.url) {
      setState(() => showPlaylist = false);
      return;
    }
    controller?.removeListener(_listen);
    await controller?.dispose();
    if (!mounted) return;
    setState(() {
      currentEntry = next;
      currentIndex = index;
      playlistCursor = index;
      error = null;
      controller = null;
      showPlaylist = false;
    });
    await _start();
  }

  KeyEventResult _remoteKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (showPlaylist &&
        (key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.gameButtonA ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            key == LogicalKeyboardKey.space)) {
      _selectPlaylistItem(playlistCursor);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space) {
      final c = controller;
      if (c != null && c.value.isInitialized) {
        c.value.isPlaying ? c.pause() : c.play();
        return KeyEventResult.handled;
      }
    }
    if (showPlaylist && key == LogicalKeyboardKey.arrowUp) {
      setState(() => playlistCursor =
          (playlistCursor - 1 + widget.queue.length) % widget.queue.length);
      return KeyEventResult.handled;
    }
    if (showPlaylist && key == LogicalKeyboardKey.arrowDown) {
      setState(
          () => playlistCursor = (playlistCursor + 1) % widget.queue.length);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      if (widget.queue.length > 1) {
        _togglePlaylist();
        return KeyEventResult.handled;
      }
      final c = controller;
      if (c != null &&
          c.value.isInitialized &&
          c.value.duration > Duration.zero) {
        final delta = key == LogicalKeyboardKey.arrowRight
            ? const Duration(seconds: 10)
            : const Duration(seconds: -10);
        final target = c.value.position + delta;
        c.seekTo(target < Duration.zero
            ? Duration.zero
            : target > c.value.duration
                ? c.value.duration
                : target);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _seekBy(int seconds) {
    final c = controller;
    if (c == null || !c.value.isInitialized) return;
    final target = c.value.position + Duration(seconds: seconds);
    c.seekTo(target < Duration.zero
        ? Duration.zero
        : target > c.value.duration
            ? c.value.duration
            : target);
  }

  @override
  Widget build(BuildContext context) => Focus(
      autofocus: true,
      onKeyEvent: _remoteKey,
      child: Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
              backgroundColor: Colors.black,
              body: SafeArea(
                  child: Stack(children: [
                Center(
                    child: error != null
                        ? Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.error_outline,
                                      color: Colors.white70, size: 48),
                                  const SizedBox(height: 12),
                                  Text('تعذّر تشغيل البث\n$error',
                                      textAlign: TextAlign.center),
                                  const SizedBox(height: 12),
                                  FilledButton(
                                      onPressed: () => Navigator.pop(context),
                                      child: const Text('رجوع')),
                                ]))
                        : controller?.value.isInitialized == true
                            ? AspectRatio(
                                aspectRatio: controller!.value.aspectRatio,
                                child: VideoPlayer(controller!))
                            : const CircularProgressIndicator(color: _accent)),
                PositionedDirectional(
                    top: 4,
                    start: 4,
                    child: IconButton(
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.arrow_back))),
                PositionedDirectional(
                    top: 4,
                    end: 8,
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (widget.queue.length > 1)
                        IconButton(
                            onPressed: _togglePlaylist,
                            tooltip: 'قائمة القنوات',
                            icon: Icon(
                                showPlaylist
                                    ? Icons.close
                                    : Icons.playlist_play,
                                color: Colors.white)),
                      Text(currentEntry.title,
                          style: const TextStyle(shadows: [
                            Shadow(blurRadius: 6, color: Colors.black)
                          ], fontWeight: FontWeight.w600)),
                    ])),
                if (error == null && controller?.value.isInitialized == true)
                  PositionedDirectional(
                      bottom: 0,
                      start: 0,
                      end: 0,
                      child: Container(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                          color: Colors.black.withValues(alpha: .78),
                          child: Column(children: [
                            VideoProgressIndicator(controller!,
                                allowScrubbing: true,
                                colors: const VideoProgressColors(
                                    playedColor: _accent,
                                    bufferedColor: Colors.white38,
                                    backgroundColor: Colors.white24)),
                            const SizedBox(height: 5),
                            Row(children: [
                              IconButton(
                                  onPressed: () => _seekBy(-10),
                                  tooltip: 'رجوع 10 ثوانٍ',
                                  icon: Image.asset(
                                      'assets/reference/vp_ic_rewind_10.png',
                                      width: 25,
                                      height: 25,
                                      color: Colors.white,
                                      colorBlendMode: BlendMode.srcIn)),
                              IconButton(
                                  onPressed: () => controller!.value.isPlaying
                                      ? controller!.pause()
                                      : controller!.play(),
                                  icon: Icon(
                                      controller!.value.isPlaying
                                          ? Icons.pause_circle_filled
                                          : Icons.play_circle_fill,
                                      size: 34)),
                              IconButton(
                                  onPressed: () => _seekBy(10),
                                  tooltip: 'تقديم 10 ثوانٍ',
                                  icon: Image.asset(
                                      'assets/reference/vp_ic_forward_10.png',
                                      width: 25,
                                      height: 25,
                                      color: Colors.white,
                                      colorBlendMode: BlendMode.srcIn)),
                              const Spacer(),
                              Text(
                                  '${_duration(controller!.value.position)} / ${_duration(controller!.value.duration)}',
                                  style: const TextStyle(
                                      color: Colors.white70, fontSize: 12)),
                            ]),
                          ]))),
                if (showPlaylist)
                  PositionedDirectional(
                      top: 0,
                      bottom: 0,
                      end: 0,
                      width: 320,
                      child: Material(
                          color: _panel.withValues(alpha: .97),
                          elevation: 16,
                          child: SafeArea(
                              child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                Padding(
                                    padding:
                                        const EdgeInsets.fromLTRB(16, 8, 8, 8),
                                    child: Row(children: [
                                      const Expanded(
                                        child: Text('قائمة القنوات',
                                            style: TextStyle(
                                                fontSize: 18,
                                                fontWeight: FontWeight.bold)),
                                      ),
                                      IconButton(
                                          onPressed: _togglePlaylist,
                                          icon: const Icon(Icons.close))
                                    ])),
                                const Divider(height: 1),
                                Expanded(
                                    child: ListView.builder(
                                        itemCount: widget.queue.length,
                                        itemBuilder: (_, i) {
                                          final item = widget.queue[i];
                                          final selected = i == currentIndex;
                                          final cursor = i == playlistCursor;
                                          return InkWell(
                                              onTap: () =>
                                                  _selectPlaylistItem(i),
                                              child: Container(
                                                  color: cursor
                                                      ? _accent.withValues(
                                                          alpha: .24)
                                                      : selected
                                                          ? Colors.white
                                                              .withValues(
                                                                  alpha: .08)
                                                          : null,
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                      horizontal: 12,
                                                      vertical: 10),
                                                  child: Row(children: [
                                                    Icon(
                                                        selected
                                                            ? Icons.play_arrow
                                                            : Icons
                                                                .live_tv_outlined,
                                                        color: selected
                                                            ? _accent
                                                            : Colors.white54,
                                                        size: 21),
                                                    const SizedBox(width: 9),
                                                    Expanded(
                                                        child: Text(item.title,
                                                            maxLines: 2,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style: TextStyle(
                                                                color: selected
                                                                    ? _accent
                                                                    : Colors
                                                                        .white,
                                                                fontWeight: selected
                                                                    ? FontWeight
                                                                        .bold
                                                                    : FontWeight
                                                                        .normal)))
                                                  ])));
                                        }))
                              ])))),
              ])))));
  String _duration(Duration d) =>
      '${d.inMinutes.remainder(60).toString().padLeft(2, '0')}:${d.inSeconds.remainder(60).toString().padLeft(2, '0')}';
}
