import 'dart:async';
import 'dart:convert';

import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

// ---------------------------------------------------------------------------
// Data model + M3U parser
// ---------------------------------------------------------------------------

class Channel {
  final String name;
  final String logoUrl;
  final String streamUrl;
  final String group;
  final String tvgId;

  const Channel({
    required this.name,
    required this.logoUrl,
    required this.streamUrl,
    required this.group,
    this.tvgId = '',
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'logoUrl': logoUrl,
        'streamUrl': streamUrl,
        'group': group,
        'tvgId': tvgId,
      };

  factory Channel.fromJson(Map<String, dynamic> j) => Channel(
        name: j['name'] as String? ?? '',
        logoUrl: j['logoUrl'] as String? ?? '',
        streamUrl: j['streamUrl'] as String? ?? '',
        group: j['group'] as String? ?? '',
        tvgId: j['tvgId'] as String? ?? '',
      );
}

/// Finds the first comma that is NOT inside quotes (the separator between the
/// #EXTINF attributes and the channel title).
int _firstUnquotedComma(String s) {
  String? quote;
  for (var i = 0; i < s.length; i++) {
    final ch = s[i];
    if (quote != null) {
      if (ch == quote) quote = null;
    } else if (ch == '"' || ch == "'") {
      quote = ch;
    } else if (ch == ',') {
      return i;
    }
  }
  return -1;
}

/// Extracts attr="value" or attr='value' from an #EXTINF attribute string.
String _attr(String attrs, String key) {
  final re = RegExp('$key\\s*=\\s*"([^"]*)"');
  final m = re.firstMatch(attrs);
  if (m != null) return m.group(1) ?? '';
  final re2 = RegExp("$key\\s*=\\s*'([^']*)'");
  return re2.firstMatch(attrs)?.group(1) ?? '';
}

/// Parses an M3U/M3U8 playlist body into a list of [Channel]s.
List<Channel> parseM3U(String body) {
  final channels = <Channel>[];
  final lines = const LineSplitter().convert(body);

  String? name;
  String logo = '';
  String group = '';
  String tvgId = '';

  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;

    if (line.startsWith('#EXTINF')) {
      final comma = _firstUnquotedComma(line);
      final attrs = comma >= 0 ? line.substring(0, comma) : line;
      name = comma >= 0 ? line.substring(comma + 1).trim() : '';
      logo = _attr(attrs, 'tvg-logo');
      group = _attr(attrs, 'group-title');
      tvgId = _attr(attrs, 'tvg-id');
    } else if (!line.startsWith('#')) {
      // A non-comment line is the stream URL for the preceding #EXTINF.
      if (name != null && name!.isNotEmpty) {
        channels.add(Channel(
          name: name!,
          logoUrl: logo,
          streamUrl: line,
          group: group,
          tvgId: tvgId,
        ));
      }
      name = null;
      logo = '';
      group = '';
      tvgId = '';
    }
  }
  return channels;
}

// ---------------------------------------------------------------------------
// Playlist service — fetches per-category playlists from iptv-org
// ---------------------------------------------------------------------------

class PlaylistService {
  static const String _base = 'https://iptv-org.github.io/iptv/categories';

  // Cache so revisiting a category doesn't re-download the playlist.
  static final Map<String, Future<List<Channel>>> _cache = {};

  static Future<List<Channel>> fetchCategory(String slug) {
    return _cache.putIfAbsent(slug, () async {
      final uri = Uri.parse('$_base/$slug.m3u');
      final res = await http.get(uri).timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) {
        throw Exception('Server returned ${res.statusCode}');
      }
      return parseM3U(utf8.decode(res.bodyBytes));
    });
  }
}

/// Loads every category once and merges the results (de-duplicated) for search.
Future<List<Channel>> loadAllChannels() async {
  final lists = await Future.wait(
    kCategories.map((c) => PlaylistService.fetchCategory(c.slug)),
  );
  final seen = <String>{};
  final all = <Channel>[];
  for (final list in lists) {
    for (final ch in list) {
      if (seen.add('${ch.name} ${ch.streamUrl}')) all.add(ch);
    }
  }
  return all;
}

// ---------------------------------------------------------------------------
// Favorites store — persisted on-device via shared_preferences
// ---------------------------------------------------------------------------

class FavoritesStore extends ChangeNotifier {
  FavoritesStore._();
  static final FavoritesStore instance = FavoritesStore._();

  static const String _key = 'iptv_favorites';

  final List<Channel> _favs = [];
  bool _loaded = false;

  bool get loaded => _loaded;
  List<Channel> get favorites => List.unmodifiable(_favs);

  bool contains(Channel c) =>
      _favs.any((f) => f.streamUrl == c.streamUrl && f.name == c.name);

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw != null) {
      try {
        final list = jsonDecode(raw) as List;
        _favs.addAll(
          list.map((e) =>
              Channel.fromJson(Map<String, dynamic>.from(e as Map))),
        );
      } catch (_) {
        // Corrupt data — start fresh.
      }
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode(_favs.map((c) => c.toJson()).toList()),
    );
  }

  Future<void> toggle(Channel c) async {
    final i = _favs.indexWhere(
      (f) => f.streamUrl == c.streamUrl && f.name == c.name,
    );
    if (i >= 0) {
      _favs.removeAt(i);
    } else {
      _favs.add(c);
    }
    notifyListeners();
    await _persist();
  }

  Future<void> clear() async {
    _favs.clear();
    notifyListeners();
    await _persist();
  }
}

// ---------------------------------------------------------------------------
// Categories shown on the home screen
// ---------------------------------------------------------------------------

class _Category {
  final String title;
  final String slug;
  final IconData icon;
  final Color color;
  const _Category(this.title, this.slug, this.icon, this.color);
}

const List<_Category> kCategories = [
  _Category('Kids', 'kids', Icons.child_care, Color(0xFFFFC107)),
  _Category('Movies', 'movies', Icons.movie, Color(0xFFE50914)),
  _Category('Sports', 'sports', Icons.sports_soccer, Color(0xFF43A047)),
  _Category('News', 'news', Icons.newspaper, Color(0xFF1E88E5)),
  _Category('Music', 'music', Icons.music_note, Color(0xFF8E24AA)),
  _Category('Entertainment', 'entertainment', Icons.live_tv, Color(0xFFFB8C00)),
];

// ---------------------------------------------------------------------------
// TV-friendly focusable wrapper: D-pad highlight + OK button to select
// ---------------------------------------------------------------------------

class TvFocusable extends StatefulWidget {
  const TvFocusable({
    super.key,
    required this.child,
    required this.onTap,
    this.autofocus = false,
    this.borderRadius = 16,
  });

  final Widget child;
  final VoidCallback onTap;
  final bool autofocus;
  final double borderRadius;

  @override
  State<TvFocusable> createState() => _TvFocusableState();
}

class _TvFocusableState extends State<TvFocusable> {
  bool _focused = false;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent) {
      final k = event.logicalKey;
      // Firestick/Android TV OK button, Enter, or gamepad A button.
      if (k == LogicalKeyboardKey.select ||
          k == LogicalKeyboardKey.enter ||
          k == LogicalKeyboardKey.numpadEnter ||
          k == LogicalKeyboardKey.gameButtonA) {
        widget.onTap();
        return KeyEventResult.handled;
      }
    }
    // Arrow keys are ignored here so the grid can move focus.
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: widget.autofocus,
      onFocusChange: (f) => setState(() => _focused = f),
      onKeyEvent: _onKey,
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _focused ? 1.06 : 1.0,
          duration: const Duration(milliseconds: 120),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(widget.borderRadius),
              border: Border.all(
                color: _focused ? Colors.white : Colors.transparent,
                width: 3,
              ),
              boxShadow: _focused
                  ? [
                      BoxShadow(
                        color: Colors.white.withOpacity(0.35),
                        blurRadius: 18,
                        spreadRadius: 1,
                      ),
                    ]
                  : null,
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Shared channel card — logo, name, favorite heart, long-press to favorite
// ---------------------------------------------------------------------------

class ChannelCard extends StatelessWidget {
  const ChannelCard({super.key, required this.channel});

  final Channel channel;

  void _toggleFavorite(BuildContext context) {
    FavoritesStore.instance.toggle(channel);
    final added = FavoritesStore.instance.contains(channel);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(added ? 'Added to Favorites' : 'Removed from Favorites'),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: FavoritesStore.instance,
      builder: (context, _) {
        final isFav = FavoritesStore.instance.contains(channel);
        return TvFocusable(
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => PlayerScreen(channel: channel)),
          ),
          child: GestureDetector(
            onLongPress: () => _toggleFavorite(context),
            child: Stack(
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF141414),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  padding: const EdgeInsets.all(10),
                  child: Column(
                    children: [
                      Expanded(
                        child: channel.logoUrl.isEmpty
                            ? _logoFallback()
                            : Image.network(
                                channel.logoUrl,
                                fit: BoxFit.contain,
                                errorBuilder: (_, __, ___) => _logoFallback(),
                                loadingBuilder: (_, child, progress) =>
                                    progress == null
                                        ? child
                                        : const Center(
                                            child: SizedBox(
                                              width: 24,
                                              height: 24,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Colors.white38,
                                              ),
                                            ),
                                          ),
                              ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        channel.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  top: 4,
                  right: 4,
                  child: Icon(
                    isFav ? Icons.favorite : Icons.favorite_border,
                    color: isFav ? Colors.redAccent : Colors.white24,
                    size: 20,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _logoFallback() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.live_tv, color: Colors.white24, size: 40),
          const SizedBox(height: 6),
          Text(
            channel.name.length > 18
                ? '${channel.name.substring(0, 18)}…'
                : channel.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white38, fontSize: 11),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Home screen — category tiles + Favorites + Search
// ---------------------------------------------------------------------------

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  static const _favoritesIndex = kCategories.length;
  static const _searchIndex = kCategories.length + 1;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(32, 28, 32, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'IPTV',
                    style: TextStyle(
                      color: Color(0xFFE50914),
                      fontSize: 40,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 2,
                    ),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'What would you like to watch?',
                    style: TextStyle(color: Colors.white70, fontSize: 18),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'Arrows to move • OK to select • Search finds any channel',
                    style: TextStyle(color: Colors.white38, fontSize: 14),
                  ),
                ],
              ),
            ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final crossAxis =
                      (constraints.maxWidth / 300).floor().clamp(2, 6);
                  return GridView.builder(
                    padding: const EdgeInsets.all(32),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: crossAxis,
                      childAspectRatio: 1.6,
                      crossAxisSpacing: 20,
                      mainAxisSpacing: 20,
                    ),
                    itemCount: kCategories.length + 2,
                    itemBuilder: (context, i) {
                      if (i == _favoritesIndex) {
                        return _HomeTile(
                          autofocus: false,
                          icon: Icons.favorite,
                          title: 'Favorites',
                          color: const Color(0xFFE91E63),
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => const FavoritesScreen()),
                          ),
                        );
                      }
                      if (i == _searchIndex) {
                        return _HomeTile(
                          autofocus: false,
                          icon: Icons.search,
                          title: 'Search',
                          color: const Color(0xFF26C6DA),
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => const SearchScreen()),
                          ),
                        );
                      }
                      final cat = kCategories[i];
                      return _HomeTile(
                        autofocus: i == 0,
                        icon: cat.icon,
                        title: cat.title,
                        color: cat.color,
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => ChannelGridScreen(category: cat),
                          ),
                        ),
                      );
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
}

class _HomeTile extends StatelessWidget {
  const _HomeTile({
    required this.icon,
    required this.title,
    required this.color,
    required this.onTap,
    this.autofocus = false,
  });

  final IconData icon;
  final String title;
  final Color color;
  final VoidCallback onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      autofocus: autofocus,
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF141414),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: color, size: 56),
            const SizedBox(height: 12),
            Text(
              title,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Channel grid for one category
// ---------------------------------------------------------------------------

class ChannelGridScreen extends StatelessWidget {
  const ChannelGridScreen({super.key, required this.category});

  final _Category category;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(category.title),
      ),
      body: FutureBuilder<List<Channel>>(
        future: PlaylistService.fetchCategory(category.slug),
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: Colors.white),
                  SizedBox(height: 16),
                  Text(
                    'Loading channels…',
                    style: TextStyle(color: Colors.white70),
                  ),
                ],
              ),
            );
          }
          if (snapshot.hasError) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.cloud_off, color: Colors.white54, size: 56),
                  const SizedBox(height: 12),
                  const Text(
                    'Could not load channels.\nCheck your internet connection.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white70),
                  ),
                  const SizedBox(height: 20),
                  TvFocusable(
                    onTap: () => Navigator.pushReplacement(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ChannelGridScreen(category: category),
                      ),
                    ),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 28, vertical: 14),
                      decoration: BoxDecoration(
                        color: const Color(0xFFE50914),
                        borderRadius: BorderRadius.circular(30),
                      ),
                      child: const Text(
                        'Try again',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }

          final channels = snapshot.data ?? const <Channel>[];
          if (channels.isEmpty) {
            return const Center(
              child: Text('No channels found.',
                  style: TextStyle(color: Colors.white70)),
            );
          }

          return LayoutBuilder(
            builder: (context, constraints) {
              final crossAxis =
                  (constraints.maxWidth / 190).floor().clamp(3, 10);
              return GridView.builder(
                padding: const EdgeInsets.all(24),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: crossAxis,
                  childAspectRatio: 0.72,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 16,
                ),
                itemCount: channels.length,
                itemBuilder: (context, i) => ChannelCard(channel: channels[i]),
              );
            },
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Favorites screen
// ---------------------------------------------------------------------------

class FavoritesScreen extends StatelessWidget {
  const FavoritesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Favorites'),
      ),
      body: AnimatedBuilder(
        animation: FavoritesStore.instance,
        builder: (context, _) {
          final favs = FavoritesStore.instance.favorites;

          if (favs.isEmpty) {
            return const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.favorite_border,
                      color: Colors.white24, size: 64),
                  SizedBox(height: 16),
                  Text(
                    'No favorites yet.\nLong-press any channel to add it here.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 16),
                  ),
                ],
              ),
            );
          }

          return Column(
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                  child: TvFocusable(
                    onTap: () => FavoritesStore.instance.clear(),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF2A2A2A),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Text(
                        'Clear all',
                        style: TextStyle(color: Colors.white70, fontSize: 14),
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final crossAxis =
                        (constraints.maxWidth / 190).floor().clamp(3, 10);
                    return GridView.builder(
                      padding: const EdgeInsets.all(24),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: crossAxis,
                        childAspectRatio: 0.72,
                        crossAxisSpacing: 16,
                        mainAxisSpacing: 16,
                      ),
                      itemCount: favs.length,
                      itemBuilder: (context, i) =>
                          ChannelCard(channel: favs[i]),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Search screen — searches name, group, and language/country tags across ALL
// categories at once.
// ---------------------------------------------------------------------------

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final TextEditingController _controller = TextEditingController();
  String _query = '';
  late final Future<List<Channel>> _allFuture = loadAllChannels();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool _matches(Channel c, String q) {
    return c.name.toLowerCase().contains(q) ||
        c.group.toLowerCase().contains(q) ||
        c.tvgId.toLowerCase().contains(q);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Search'),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
            child: TextField(
              controller: _controller,
              autofocus: true,
              onChanged: (v) => setState(() => _query = v),
              style: const TextStyle(color: Colors.white, fontSize: 20),
              decoration: InputDecoration(
                hintText: 'Search channels, groups, languages…',
                hintStyle: const TextStyle(color: Colors.white38),
                filled: true,
                fillColor: const Color(0xFF1C1C1C),
                prefixIcon: const Icon(Icons.search, color: Colors.white54),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: 16),
              ),
            ),
          ),
          Expanded(
            child: FutureBuilder<List<Channel>>(
              future: _allFuture,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(color: Colors.white),
                        SizedBox(height: 16),
                        Text(
                          'Loading all channels…',
                          style: TextStyle(color: Colors.white70),
                        ),
                      ],
                    ),
                  );
                }
                if (snapshot.hasError) {
                  return Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.cloud_off,
                            color: Colors.white54, size: 56),
                        const SizedBox(height: 12),
                        const Text(
                          'Could not load the channel list.\nCheck your internet connection.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white70),
                        ),
                        const SizedBox(height: 20),
                        TvFocusable(
                          onTap: () => setState(() {
                            _allFuture = loadAllChannels();
                          }),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 28, vertical: 14),
                            decoration: BoxDecoration(
                              color: const Color(0xFFE50914),
                              borderRadius: BorderRadius.circular(30),
                            ),
                            child: const Text(
                              'Try again',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 18,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }

                final all = snapshot.data ?? const <Channel>[];
                final q = _query.trim().toLowerCase();

                if (q.isEmpty) {
                  return const Center(
                    child: Text(
                      'Start typing to search across all categories.\nTry a channel name, group, or language.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white38, fontSize: 16),
                    ),
                  );
                }

                final results = all.where((c) => _matches(c, q)).toList()
                  ..sort((a, b) => a.name.compareTo(b.name));

                if (results.isEmpty) {
                  return Center(
                    child: Text(
                      'No channels match "$_query"',
                      style: const TextStyle(color: Colors.white54),
                    ),
                  );
                }

                return Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '${results.length} result${results.length == 1 ? '' : 's'}',
                          style: const TextStyle(
                              color: Colors.white54, fontSize: 14),
                        ),
                      ),
                    ),
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final crossAxis =
                              (constraints.maxWidth / 190).floor().clamp(3, 10);
                          return GridView.builder(
                            padding: const EdgeInsets.all(24),
                            gridDelegate:
                                SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: crossAxis,
                              childAspectRatio: 0.72,
                              crossAxisSpacing: 16,
                              mainAxisSpacing: 16,
                            ),
                            itemCount: results.length,
                            itemBuilder: (context, i) =>
                                ChannelCard(channel: results[i]),
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Full-screen player (Chewie + video_player, remote-friendly controls)
// ---------------------------------------------------------------------------

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key, required this.channel});

  final Channel channel;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  late final VideoPlayerController _video;
  ChewieController? _chewie;

  bool _ready = false;
  bool _error = false;
  String _errorMessage = '';

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    _video = VideoPlayerController.networkUrl(
      Uri.parse(widget.channel.streamUrl),
    );
    _video.addListener(_onVideoUpdate);

    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      await _video.initialize().timeout(const Duration(seconds: 25));
      if (!mounted) return;
      _chewie = ChewieController(
        videoPlayerController: _video,
        autoPlay: true,
        allowFullScreen: true,
        allowMuting: true,
        showControls: true,
        placeholder: const Center(
          child: CircularProgressIndicator(color: Colors.white),
        ),
        materialProgressColors: ChewieProgressColors(
          playedColor: const Color(0xFFE50914),
          handleColor: const Color(0xFFE50914),
          bufferedColor: Colors.white24,
          backgroundColor: Colors.white12,
        ),
      );
      setState(() => _ready = true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = true;
        _errorMessage = 'This channel could not be played.\nIt may be offline.';
      });
    }
  }

  void _onVideoUpdate() {
    // Stream died mid-playback — show a friendly error instead of a black screen.
    if (_video.value.hasError && mounted && !_error) {
      setState(() {
        _error = true;
        _errorMessage = 'The stream stopped unexpectedly.\nTry another channel.';
      });
    }
  }

  void _togglePlay() {
    if (!_video.value.isInitialized) return;
    _video.value.isPlaying ? _video.pause() : _video.play();
  }

  Future<void> _seek(Duration offset) async {
    if (!_video.value.isInitialized) return;
    var pos = _video.value.position + offset;
    if (pos.isNegative) pos = Duration.zero;
    // Live streams report a zero duration — only clamp when we know it.
    final duration = _video.value.duration;
    if (duration > Duration.zero && pos > duration) pos = duration;
    await _video.seekTo(pos);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final k = event.logicalKey;

    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.gameButtonA) {
      _togglePlay();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft) {
      unawaited(_seek(const Duration(seconds: -10)));
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight) {
      unawaited(_seek(const Duration(seconds: 10)));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _toggleFavorite() async {
    final wasFav = FavoritesStore.instance.contains(widget.channel);
    await FavoritesStore.instance.toggle(widget.channel);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
            wasFav ? 'Removed from Favorites' : 'Added to Favorites'),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  @override
  void dispose() {
    _video.removeListener(_onVideoUpdate);
    _chewie?.dispose();
    _video.dispose();
    SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          autofocus: true,
          onKeyEvent: _onKey,
          child: Stack(
            children: [
              // Video / loading / error
              if (_error)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline,
                            color: Colors.white54, size: 64),
                        const SizedBox(height: 16),
                        Text(
                          _errorMessage,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 18),
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          'Press Back on the remote to go back.',
                          style: TextStyle(color: Colors.white38, fontSize: 14),
                        ),
                      ],
                    ),
                  ),
                )
              else if (_ready && _chewie != null)
                SizedBox.expand(child: Chewie(controller: _chewie!))
              else
                Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(color: Colors.white),
                      const SizedBox(height: 16),
                      Text(
                        widget.channel.name,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 16),
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                ),

              // Top bar: channel name + remote hints + favorite + back button
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withOpacity(0.8),
                        Colors.transparent,
                      ],
                    ),
                  ),
                  padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.channel.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 18,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              'OK = play/pause   ◄ ► = back / forward 10s   Back = exit',
                              style: TextStyle(
                                  color: Colors.white54, fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                      AnimatedBuilder(
                        animation: FavoritesStore.instance,
                        builder: (context, _) {
                          final isFav =
                              FavoritesStore.instance.contains(widget.channel);
                          return TvFocusable(
                            onTap: _toggleFavorite,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 10),
                              decoration: BoxDecoration(
                                color: Colors.black87,
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Icon(
                                isFav
                                    ? Icons.favorite
                                    : Icons.favorite_border,
                                color: isFav
                                    ? Colors.redAccent
                                    : Colors.white,
                                size: 22,
                              ),
                            ),
                          );
                        },
                      ),
                      const SizedBox(width: 12),
                      TvFocusable(
                        onTap: () => Navigator.of(context).pop(),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 20, vertical: 10),
                          decoration: BoxDecoration(
                            color: Colors.black87,
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.arrow_back,
                                  color: Colors.white, size: 20),
                              SizedBox(width: 6),
                              Text('Back',
                                  style: TextStyle(color: Colors.white)),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// App entry point
// ---------------------------------------------------------------------------

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FavoritesStore.instance.load();
  runApp(const IptvApp());
}

class IptvApp extends StatelessWidget {
  const IptvApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'IPTV',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFE50914),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const HomeScreen(),
    );
  }
}
