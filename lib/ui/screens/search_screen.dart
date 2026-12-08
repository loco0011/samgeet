import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/catalog.dart';
import '../../data/library_store.dart';
import '../../data/saavn_api.dart';
import '../../data/track.dart';
import '../../player/player_controller.dart';
import '../nav.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/shelves.dart';
import '../widgets/track_widgets.dart';

class _Results {
  final List<Track> songs;
  final String songQuery; // the spelling that found the songs (for loading more)
  final List<MediaCard> albums;
  final List<MediaCard> playlists;
  final List<ArtistRef> artists;
  const _Results(this.songs, this.albums, this.playlists, this.artists, {required this.songQuery});
  bool get isEmpty => songs.isEmpty && albums.isEmpty && playlists.isEmpty && artists.isEmpty;
}

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  /// Set to run a search from elsewhere (a message from Samgeet with a "Search" button).
  static final request = ValueNotifier<String?>(null);

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  Timer? _debounce;
  String _typed = '';
  String? _submitted;
  List<String> _suggestions = const [];
  // Songs found while typing, so results show up without pressing search.
  List<Track> _live = const [];
  bool _liveLoading = false;
  int _suggestSeq = 0;
  Future<_Results>? _results;

  @override
  void initState() {
    super.initState();
    SearchScreen.request.addListener(_requested);
    WidgetsBinding.instance.addPostFrameCallback((_) => _requested());
  }

  void _requested() {
    final q = SearchScreen.request.value;
    if (q == null || !mounted) return;
    SearchScreen.request.value = null;
    _submit(q);
  }

  @override
  void dispose() {
    SearchScreen.request.removeListener(_requested);
    _debounce?.cancel();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged(String v) {
    setState(() => _typed = v);
    _debounce?.cancel();
    final seq = ++_suggestSeq;
    if (v.trim().length < 2) {
      setState(() {
        _suggestions = const [];
        _live = const [];
        _liveLoading = false;
      });
      return;
    }
    setState(() => _liveLoading = true);
    _debounce = Timer(const Duration(milliseconds: 300), () {
      final api = context.read<SaavnApi>();
      api.suggestions(v).then((s) {
        if (mounted && seq == _suggestSeq) setState(() => _suggestions = s);
      }, onError: (_) {});
      // Same size as the full search, so pressing search reuses these results from the cache.
      api.findSongs(v, n: 50, quick: true).then((r) {
        if (mounted && seq == _suggestSeq) {
          setState(() {
            _live = r.songs.where((t) => t.isPlayable).take(15).toList();
            _liveLoading = false;
          });
        }
      }, onError: (_) {
        if (mounted && seq == _suggestSeq) setState(() => _liveLoading = false);
      });
    });
  }

  void _play(Track t) {
    _focus.unfocus();
    context.read<PlayerController>().playSingle(t);
  }

  void _submit(String q) {
    final query = q.trim();
    if (query.isEmpty) return;
    _focus.unfocus();
    context.read<LibraryStore>().addSearch(query);
    final api = context.read<SaavnApi>();
    setState(() {
      _controller.text = query;
      _typed = query;
      _submitted = query;
      _suggestions = const [];
      _suggestSeq++; // drop live results still on their way
      _liveLoading = false;
      _results = () async {
        Future<List<List<Object>>> others(String q) => Future.wait<List<Object>>([
              api.searchAlbums(q, n: 12).catchError((_) => <MediaCard>[]),
              api.searchPlaylists(q, n: 12).catchError((_) => <MediaCard>[]),
              api.searchArtists(q, n: 12).catchError((_) => <ArtistRef>[]),
            ]);
        final othersF = others(query); // never fails, so it's safe to start first
        final songs = await api.findSongs(query, n: 50);
        var rest = await othersF;
        // A misspelt query finds songs through its corrected form; use that
        // for the other tabs too if the typed spelling found nothing there.
        final fixed = songs.correctedQuery;
        if (fixed != null && rest.every((l) => l.isEmpty)) rest = await others(fixed);
        return _Results(
          songs.songs.where((t) => t.isPlayable).toList(),
          rest[0].cast<MediaCard>(),
          rest[1].cast<MediaCard>(),
          rest[2].cast<ArtistRef>(),
          songQuery: fixed ?? query,
        );
      }();
    });
  }

  void _clear() {
    _controller.clear();
    setState(() {
      _typed = '';
      _submitted = null;
      _results = null;
      _suggestions = const [];
      _live = const [];
      _liveLoading = false;
      _suggestSeq++;
    });
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      bottom: false,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
          child: TextField(
            controller: _controller,
            focusNode: _focus,
            textInputAction: TextInputAction.search,
            onChanged: _onChanged,
            onSubmitted: _submit,
            decoration: InputDecoration(
              hintText: 'Songs, artists, albums, moods…',
              prefixIcon: const Icon(Icons.search_rounded, color: AppColors.muted),
              suffixIcon: _typed.isEmpty ? null : IconButton(icon: const Icon(Icons.close_rounded), onPressed: _clear),
            ),
          ),
        ),
        Expanded(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            layoutBuilder: currentOnlyLayout,
            child: _body(context),
          ),
        ),
      ]),
    );
  }

  Widget _body(BuildContext context) {
    final typed = _typed.trim();
    if (_submitted != null && _results != null && typed == _submitted) {
      return KeyedSubtree(key: ValueKey(_submitted), child: _ResultsView(future: _results!, query: _submitted!));
    }
    if (typed.length >= 2) {
      // While typing: a few suggestions, then matching songs to play straight away.
      return ListView(
        key: const ValueKey('suggest'),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.only(bottom: 30),
        children: [
          for (final s in _suggestions.take(4))
            ListTile(
              dense: true,
              leading: const Icon(Icons.north_west_rounded, size: 18, color: AppColors.muted),
              title: Text(s),
              onTap: () => _submit(s),
            ),
          if (_live.isNotEmpty) ...[
            const SectionHeader('Songs'),
            for (final t in _live) TrackTile(track: t, showLike: true, onTap: () => _play(t)),
            ListTile(
              leading: const Icon(Icons.search_rounded, color: AppColors.muted),
              title: Text('See all results for "$typed"'),
              onTap: () => _submit(typed),
            ),
          ] else if (_liveLoading)
            const TrackListSkeleton(count: 5)
          else if (_suggestions.isEmpty)
            EmptyState(icon: Icons.search_off_rounded, title: 'No songs found', message: 'Press search to look everywhere for "$typed".'),
        ],
      );
    }
    return _Landing(key: const ValueKey('landing'), onPick: _submit);
  }
}

class _Landing extends StatelessWidget {
  final void Function(String) onPick;
  const _Landing({super.key, required this.onPick});

  @override
  Widget build(BuildContext context) {
    final lib = context.watch<LibraryStore>();
    return ListView(padding: const EdgeInsets.only(bottom: 30), children: [
      if (lib.recentSearches.isNotEmpty) ...[
        SectionHeader('Recent searches', trailing: TextButton(onPressed: lib.clearSearches, child: const Text('Clear'))),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Wrap(spacing: 8, runSpacing: 8, children: [
            for (final s in lib.recentSearches) ActionChip(avatar: const Icon(Icons.history_rounded, size: 16), label: Text(s), onPressed: () => onPick(s)),
          ]),
        ),
      ],
      const SectionHeader('Browse all', subtitle: 'Tap a mood, language or era'),
      CategoryGrid(
        items: [Catalog.bengali, Catalog.hindi, Catalog.romantic, Catalog.chill, Catalog.era90, Catalog.era80, Catalog.rabindra, Catalog.ghazal, Catalog.punjabi, Catalog.party, Catalog.workout, Catalog.lofi, Catalog.english, Catalog.kpop, Catalog.kdrama, Catalog.ragas, Catalog.spanish, Catalog.cokeStudio],
        onTap: (c) => openCategory(context, c),
      ),
    ]);
  }
}

class _ResultsView extends StatelessWidget {
  final Future<_Results> future;
  final String query;
  const _ResultsView({required this.future, required this.query});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<_Results>(
      future: future,
      builder: (context, snap) {
        if (snap.hasError) {
          return EmptyState(icon: Icons.wifi_off_rounded, title: 'Search failed', message: '${snap.error}');
        }
        if (!snap.hasData) return const SingleChildScrollView(child: TrackListSkeleton(count: 9));
        final r = snap.data!;
        if (r.isEmpty) return EmptyState(icon: Icons.search_off_rounded, title: 'No results for "$query"', message: 'Try a different spelling or another keyword.');

        return DefaultTabController(
          length: 4,
          child: Column(children: [
            TabBar(
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              dividerColor: Colors.transparent,
              indicatorSize: TabBarIndicatorSize.label,
              indicator: const UnderlineTabIndicator(borderSide: BorderSide(width: 3, color: AppColors.pink), borderRadius: BorderRadius.all(Radius.circular(3))),
              labelStyle: const TextStyle(fontWeight: FontWeight.w800),
              unselectedLabelColor: AppColors.muted,
              tabs: [
                Tab(text: 'Songs (${r.songs.length})'),
                Tab(text: 'Artists (${r.artists.length})'),
                Tab(text: 'Albums (${r.albums.length})'),
                Tab(text: 'Playlists (${r.playlists.length})'),
              ],
            ),
            Expanded(
              child: TabBarView(children: [
                r.songs.isEmpty
                    ? const EmptyState(icon: Icons.music_off_rounded, title: 'No songs found')
                    : _SongResults(first: r.songs, query: r.songQuery),
                _grid(context, r.artists.map((a) => MediaCard(kind: CardKind.artist, id: a.id, title: a.name, image: a.image)).toList(), circle: true),
                _grid(context, r.albums),
                _grid(context, r.playlists),
              ]),
            ),
          ]),
        );
      },
    );
  }

  Widget _grid(BuildContext context, List<MediaCard> cards, {bool circle = false}) {
    if (cards.isEmpty) return const EmptyState(icon: Icons.search_off_rounded, title: 'Nothing here');
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 30),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 190, crossAxisSpacing: 16, mainAxisSpacing: 16, childAspectRatio: 0.70),
      itemCount: cards.length,
      itemBuilder: (_, i) => LayoutBuilder(
        builder: (_, box) => MediaCardTile(
          image: cards[i].art(500),
          title: cards[i].title,
          subtitle: cards[i].subtitle,
          size: box.maxWidth,
          circle: circle,
          onTap: () => openCard(context, cards[i]),
        ),
      ),
    );
  }
}


/// The songs tab: the best matches first, then more pages of the catalogue's results as you scroll.
class _SongResults extends StatefulWidget {
  final List<Track> first;
  final String query;
  const _SongResults({required this.first, required this.query});

  @override
  State<_SongResults> createState() => _SongResultsState();
}

class _SongResultsState extends State<_SongResults> {
  static const _maxPages = 6;
  late final List<Track> _songs = [...widget.first];
  late final Set<String> _ids = {for (final t in widget.first) SaavnApi.songKey(t)};
  int _page = 1;
  bool _loading = false;
  bool _done = false;

  Future<void> _more() async {
    if (_loading || _done) return;
    setState(() => _loading = true);
    final api = context.read<SaavnApi>();
    var added = 0;
    try {
      // Page 1 is already in; keep fetching until something new turns up.
      while (added == 0 && _page < _maxPages) {
        _page++;
        final next = await api.searchSongs(widget.query, n: 30, page: _page);
        if (next.isEmpty) break;
        for (final t in next) {
          if (t.isPlayable && _ids.add(SaavnApi.songKey(t))) {
            _songs.add(t);
            added++;
          }
        }
      }
      if (added == 0) _done = true;
    } catch (_) {
      if (mounted) toast(context, "Couldn't load more songs. Check your connection.");
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (_page >= _maxPages) _done = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      // Load the next page a little before the end, so scrolling doesn't stop.
      onNotification: (n) {
        if (n.metrics.extentAfter < 400) _more();
        return false;
      },
      child: ListView.builder(
        padding: const EdgeInsets.only(bottom: 30),
        itemCount: _songs.length + 1,
        itemBuilder: (_, i) {
          if (i == _songs.length) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: _loading
                    ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5))
                    : _done
                        ? Text('${_songs.length} songs', style: const TextStyle(color: AppColors.muted))
                        : TextButton.icon(onPressed: _more, icon: const Icon(Icons.expand_more_rounded), label: const Text('Show more songs')),
              ),
            );
          }
          final t = _songs[i];
          return TrackTile(track: t, showLike: true, onTap: () => context.read<PlayerController>().playSingle(t));
        },
      ),
    );
  }
}
