import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import '../data/library_store.dart';
import '../data/saavn_api.dart';
import '../data/track.dart';
import 'recommender.dart';

/// Gathers candidate songs from the network and hands them to [Recommender].
class RecommendationService {
  final SaavnApi api;
  final LibraryStore library;
  final math.Random _rng = math.Random();

  RecommendationService(this.api, this.library);

  Future<List<Track>> _safe(Future<List<Track>> Function() f) async {
    try {
      return await f();
    } catch (_) {
      return const [];
    }
  }

  List<Candidate> _asCandidates(List<Track> tracks, CandidateSource source, {double start = 1.0}) {
    final n = math.max(1, tracks.length);
    return [
      for (var i = 0; i < tracks.length; i++) Candidate(tracks[i], source, start * (1 - i / n)),
    ];
  }

  /// The next batch of songs that fit the mood of [seed].
  ///
  /// [previous] keeps the mood steady (radio is seeded with two songs, so one
  /// odd track can't yank the queue somewhere else).
  /// [contextQuery] is the category the listener started from (e.g. "romantic").
  Future<List<Track>> nextBatch({
    required Track seed,
    Track? previous,
    Set<String> exclude = const {},
    Set<String> skipped = const {},
    String? contextQuery,
    int take = 12,
  }) async {
    final language = seed.language.isEmpty || seed.language == 'unknown' ? 'hindi' : seed.language;
    final seeds = [seed.id, if (previous != null && previous.id != seed.id) previous.id];

    // Sometimes slip in something from the listener's favourite artists, so the
    // queue feels personal without becoming a loop.
    ArtistRef? tasteArtist;
    final top = library.taste.topArtists(n: 4).where((a) => a.name != seed.primaryArtist).toList();
    if (top.isNotEmpty && _rng.nextDouble() < 0.55) tasteArtist = top[_rng.nextInt(top.length)];

    final results = await Future.wait([
      _safe(() => api.radio(seeds, language: language, count: 25)),
      _safe(() => seed.primaryArtist.isEmpty ? Future.value(<Track>[]) : api.searchSongs(seed.primaryArtist, n: 12)),
      _safe(() => tasteArtist == null ? Future.value(<Track>[]) : api.searchSongs(tasteArtist.name, n: 10)),
      _safe(() => contextQuery == null ? Future.value(<Track>[]) : api.searchSongs(contextQuery, n: 15)),
    ]);

    final pool = <Candidate>[
      ..._asCandidates(results[0], CandidateSource.radio),
      ..._asCandidates(results[1], CandidateSource.sameArtist, start: 0.8),
      ..._asCandidates(results[2], CandidateSource.taste, start: 0.7),
      ..._asCandidates(results[3], CandidateSource.context, start: 0.7),
    ].where((c) => c.track.isPlayable).toList();

    return Recommender.rank(
      seed: seed,
      pool: pool,
      taste: library.taste,
      exclude: {...exclude, ...library.history.take(25).map((t) => t.id)},
      skipped: skipped,
      take: take,
      rng: _rng,
    );
  }

  static const dailyMixPref = 'dailyMix';
  static const recentMixesPref = 'dailyMixRecent';
  static const dailyMixSize = 40;

  /// How many earlier days' mixes a new mix stays clear of.
  static const _mixMemoryDays = 3;

  static String dayKey(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// Days since 1970, so each day gets its own (repeatable) choices.
  static int _dayNumber(DateTime d) => DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

  /// "Your Daily Mix": a new one every day, kept on the phone so the home page shows it instantly
  /// and it stays the same all day. It avoids the songs of the last few days' mixes, so the
  /// same songs don't come back day after day. [force] builds a fresh one now.
  Future<List<Track>> dailyMix({bool force = false}) async {
    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now();
    final today = dayKey(now);
    if (!force) {
      try {
        final saved = jsonDecode(prefs.getString(dailyMixPref) ?? '{}') as Map;
        if (saved['day'] == today) {
          final tracks = [for (final m in (saved['tracks'] as List).whereType<Map>()) Track.fromStored(Map<String, dynamic>.from(m))];
          if (tracks.isNotEmpty) return tracks;
        }
      } catch (_) {}
    }
    // Songs from the previous days' mixes (and today's, when asking for a new one).
    var recent = <String, List<String>>{};
    try {
      final raw = jsonDecode(prefs.getString(recentMixesPref) ?? '{}') as Map;
      recent = {for (final e in raw.entries) '${e.key}': [for (final id in e.value as List) '$id']};
    } catch (_) {}
    final keep = {for (var i = 0; i <= _mixMemoryDays; i++) dayKey(now.subtract(Duration(days: i)))};
    recent.removeWhere((day, _) => !keep.contains(day));
    final avoid = {for (final e in recent.entries) if (force || e.key != today) ...e.value};

    final day = _dayNumber(now);
    final mix = await madeForYou(take: dailyMixSize, rng: force ? _rng : math.Random(day), avoid: avoid, variant: force ? _rng.nextInt(1000) : day);
    if (mix.isNotEmpty) {
      recent[today] = {...?recent[today], ...mix.map((t) => t.id)}.toList();
      await prefs.setString(recentMixesPref, jsonEncode(recent));
      await prefs.setString(dailyMixPref, jsonEncode({'day': today, 'tracks': [for (final t in mix) t.toJson()]}));
    }
    return mix;
  }

  /// Songs just released in the listener's languages: the newest singles, and a few songs
  /// from the newest albums.
  Future<List<Track>> freshReleases({int albums = 3}) async {
    final cards = await api.newReleases(library.languages, n: 30);
    final songIds = [for (final c in cards) if (c.kind == CardKind.song) c.id].take(15).toList();
    final albumIds = [for (final c in cards) if (c.kind == CardKind.album) c.id].take(albums).toList();
    final results = await Future.wait([
      _safe(() => api.details(songIds)),
      for (final id in albumIds) _safe(() => api.album(id).then((a) => a.tracks.take(3).toList())),
    ]);
    return [for (final r in results) ...r];
  }

  /// "Made for you": a mix built from what the listener loves right now: songs that sound like
  /// their likes and recent plays, their top and followed singers, the singers they picked at
  /// sign-in, and what just came out, plus a few of their own favourites to come back to. All
  /// sources are fetched at once. [variant] picks different seeds and result pages each day;
  /// songs in [avoid] (earlier mixes) are left out while there are enough others.
  Future<List<Track>> madeForYou({int take = dailyMixSize, math.Random? rng, Set<String> avoid = const {}, int variant = 0}) async {
    final random = rng ?? _rng;
    // Seeds come from a wide pool, so each day starts from different songs.
    final likes = [...library.favorites.take(40)]..shuffle(random);
    final recent = library.history.take(40).toList()..shuffle(random);
    final seeds = <String, Track>{for (final t in [...likes.take(4), ...recent.take(4)]) t.id: t}.values.toList();
    if (seeds.isEmpty) return _fromPreferences(take, avoid: avoid, variant: variant);
    final seed = seeds.first;
    String lang(Track t) => t.language.isEmpty || t.language == 'unknown' ? 'hindi' : t.language;

    // Two radios from different seed songs, so the mix isn't one long variation on a single song.
    final groupA = seeds.take(3).toList();
    final groupB = seeds.skip(3).take(3).toList();
    final allSingers = <String>{
      ...library.taste.topArtists(n: 6).map((a) => a.name),
      ...library.followedArtists.take(6).map((a) => a.name),
      ...(library.profile?.artists ?? const <String>[]),
    }.where((n) => n.isNotEmpty).toList()
      ..shuffle(random);
    final singers = allSingers.take(5).toList();
    // A different page of each singer's songs each day (pages 1 to 3).
    final page = 1 + variant % 3;

    final results = await Future.wait([
      _safe(() => api.radio(groupA.map((t) => t.id).toList(), language: lang(groupA.first), count: 30)),
      _safe(() => groupB.isEmpty ? Future.value(<Track>[]) : api.radio(groupB.map((t) => t.id).toList(), language: lang(groupB.first), count: 30)),
      _safe(() => freshReleases()),
      for (final name in singers) _safe(() => api.searchSongs(name, n: 20, page: page)),
    ]);
    final favourites = library.favorites.toList()..shuffle(random);
    final pool = <Candidate>[
      ..._asCandidates(results[0], CandidateSource.radio),
      ..._asCandidates(results[1], CandidateSource.radio, start: 0.95),
      ..._asCandidates(results[2]..shuffle(random), CandidateSource.context, start: 0.85),
      for (final r in results.skip(3)) ..._asCandidates(r, CandidateSource.taste, start: 0.8),
      // A handful of songs they already love, mixed in among the new ones.
      ..._asCandidates(favourites.take(5).toList(), CandidateSource.taste, start: 0.6),
    ].where((c) => c.track.isPlayable).toList();

    return _rankAvoiding(seed: seed, pool: pool, take: take, rng: random, avoid: avoid, exclude: {...library.history.take(15).map((t) => t.id)});
  }

  /// Ranks [pool] leaving out [avoid] (yesterday's songs), topping up from them only when there
  /// aren't enough other songs.
  List<Track> _rankAvoiding({
    required Track seed,
    required List<Candidate> pool,
    required int take,
    required math.Random rng,
    Set<String> avoid = const {},
    Set<String> exclude = const {},
  }) {
    final picks = Recommender.rank(seed: seed, pool: pool, taste: library.taste, exclude: {...exclude, ...avoid}, take: take, rng: rng, jitter: 0.35);
    if (picks.length >= take * 0.75 || avoid.isEmpty) return picks;
    final more = Recommender.rank(
      seed: seed,
      pool: pool,
      taste: library.taste,
      exclude: {...exclude, ...picks.map((t) => t.id)},
      take: take - picks.length,
      rng: rng,
      jitter: 0.35,
    );
    return [...picks, ...more];
  }

  /// Before there is any listening history, build the mix from the singers the
  /// listener chose when they signed in (and what just came out).
  Future<List<Track>> _fromPreferences(int take, {Set<String> avoid = const {}, int variant = 0}) async {
    final prefs = library.profile?.artists ?? const <String>[];
    final picks = ([...prefs]..shuffle(_rng)).take(5).toList();
    final page = 1 + variant % 3;
    final results = await Future.wait([
      _safe(() => freshReleases(albums: 5)),
      ...picks.map((a) => _safe(() => api.searchSongs(a, n: 20, page: page))),
    ]);
    final pool = <Candidate>[
      for (final r in results) ..._asCandidates(r, CandidateSource.taste, start: 0.9),
    ].where((c) => c.track.isPlayable).toList();
    if (pool.isEmpty) return const [];
    return _rankAvoiding(seed: pool.first.track, pool: pool, take: take, rng: _rng, avoid: avoid);
  }

  /// "New from your singers": this year's songs (last year's too, early on) by the singers the
  /// listener follows and plays most, newest first.
  Future<List<Track>> newFromYourArtists({int take = 20}) async {
    final singers = <String>{
      ...library.followedArtists.take(4).map((a) => a.name),
      ...library.taste.topArtists(n: 4).map((a) => a.name),
      ...(library.profile?.artists ?? const <String>[]).take(2),
    }.where((n) => n.isNotEmpty).take(6).toList();
    if (singers.isEmpty) return const [];
    final year = DateTime.now().year;
    final results = await Future.wait([for (final s in singers) _safe(() => api.searchSongs('$s $year', n: 20))]);
    final seen = <String>{};
    final out = <Track>[];
    // Round-robin, so one singer doesn't fill the row.
    for (var i = 0; i < 20 && out.length < take; i++) {
      for (final r in results) {
        if (i >= r.length) continue;
        final t = r[i];
        final mine = t.artists.any((a) => singers.any((s) => a.name.toLowerCase() == s.toLowerCase()));
        if (t.isPlayable && mine && t.year >= year - 1 && seen.add(SaavnApi.songKey(t))) out.add(t);
      }
    }
    out.sort((a, b) => b.year.compareTo(a.year));
    return out.take(take).toList();
  }

  /// A mix seeded by one song (used for "Start radio" and "Because you played…").
  Future<List<Track>> similarTo(Track seed, {int take = 25}) =>
      nextBatch(seed: seed, take: take, exclude: {seed.id});
}
