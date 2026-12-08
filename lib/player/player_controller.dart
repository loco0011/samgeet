import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/download_service.dart';
import '../data/library_store.dart';
import '../data/saavn_api.dart';
import '../data/track.dart';
import '../engine/recommendation_service.dart';
import '../engine/taste_profile.dart';
import 'audio_fx.dart';

/// Owns the queue and the audio player.
///
/// The queue order *is* the play order (shuffle re-orders the upcoming songs),
/// and when the queue runs low, "smart radio" tops it up with songs that match
/// the mood of what's playing.
class PlayerController extends ChangeNotifier {
  /// Equalizer and loudness boost, wired into [player]'s output.
  final AudioFx fx = AudioFx();
  late final AudioPlayer player = AudioPlayer(audioPipeline: fx.pipeline);
  final SaavnApi api;
  final LibraryStore library;
  final RecommendationService reco;

  /// Songs saved on the phone play from their file, with or without a connection.
  final DownloadService? downloads;

  PlayerController({required this.api, required this.library, required this.reco, this.downloads}) {
    _subs.add(player.currentIndexStream.listen(_onIndexChanged));
    _subs.add(player.positionStream.listen(_onPosition));
    _subs.add(player.playerStateStream.listen((s) {
      notifyListeners();
      _watchStall(s);
    }));
    // just_audio reports a song that fails to load here (not as a stream error).
    _subs.add(player.errorStream.listen(_onPlayerError));
    player.setLoopMode(LoopMode.off);
    // Signing out stops the music and forgets the queue (playing needs an account).
    library.addListener(_onLibrary);
    // Android may close a paused app in the background; save where we were before that happens.
    _lifecycle = AppLifecycleListener(onPause: _saveSessionNow, onDetach: _saveSessionNow, onHide: _saveSessionNow);
  }

  /// Asked before anything starts playing; returns false to refuse (the listener isn't signed in
  /// and chose not to). Set by the app shell, which can show the sign-in page.
  Future<bool> Function()? canPlay;

  Future<bool> _allowed() async {
    if (library.hasAccount) return true;
    final ask = canPlay;
    return ask != null && await ask();
  }

  void _onLibrary() {
    if (library.hasAccount || queue.isEmpty) return;
    unawaited(clear());
  }

  /// Stops playback and empties the queue (and the saved copy of it).
  Future<void> clear() async {
    _finalizeCurrent();
    _session++;
    _curId = null;
    _restored = false;
    queue.clear();
    _origin = [];
    index = -1;
    notifyListeners();
    try {
      await player.stop();
      await player.clearAudioSources();
    } catch (_) {}
    (await SharedPreferences.getInstance()).remove(sessionPref);
  }
  final List<Track> queue = [];
  final List<StreamSubscription> _subs = [];
  final StreamController<String> _messages = StreamController<String>.broadcast();
  Stream<String> get messages => _messages.stream;

  int index = -1;
  bool shuffle = false;
  LoopMode loopMode = LoopMode.off;
  bool loadingMore = false;

  /// What started this session (a category query) — keeps refills on-theme.
  String? sessionContext;

  List<String> _origin = []; // ids in their un-shuffled order

  // Bumped whenever a new queue starts, so a radio refill still running for
  // the old queue can't append its songs to the new one.
  int _session = 0;
  int? _refillFor;
  final Set<String> _skipped = {};
  final Set<String> _retried = {};

  // Listening analytics for the current song.
  String? _curId;
  Duration _maxPos = Duration.zero;
  bool _historyLogged = false;

  // A song that hasn't started this long after it should have (not available,
  // dead link, no connection) is skipped.
  static const stallLimit = Duration(seconds: 5);
  Timer? _stallTimer;

  // After this many songs in a row fail, playback pauses instead of racing
  // through the whole queue (usually it means the connection is gone).
  static const _maxFailsInRow = 4;
  int _failsInRow = 0;
  String? _skipping; // the song being skipped, so the timer and an error can't both skip

  // The queue saved on the phone, so it is still there after Android closes the app.
  static const sessionPref = 'playerSession';
  static const _sessionMax = 80; // songs kept around the current one
  AppLifecycleListener? _lifecycle;
  Timer? _saveTimer;
  DateTime _lastPosSave = DateTime(0);

  /// The queue came back from the last session and hasn't been handed to the player yet. It is,
  /// the moment anything is played, so nothing loads before the listener asks for it.
  bool _restored = false;
  Duration _restoredPos = Duration.zero;

  /// Where the restored song was left, for the mini player's ring before playback starts.
  Duration? get restoredPosition => _restored ? _restoredPos : null;

  // Sleep timer
  Timer? _sleepTimer;
  DateTime? sleepEndsAt;
  bool sleepAtEndOfTrack = false;

  Track? get current => index >= 0 && index < queue.length ? queue[index] : null;
  bool get isPlaying => player.playing;
  List<Track> get upNext => index + 1 < queue.length ? queue.sublist(index + 1) : const [];
  bool get hasSleepTimer => sleepEndsAt != null || sleepAtEndOfTrack;

  void _toast(String m) => _messages.add(m);

  @override
  void notifyListeners() {
    super.notifyListeners();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 2), _saveSessionNow);
  }

  // ---------- last session ----------
  /// Saves the queue, the song and how far into it.
  void _saveSessionNow() {
    _saveTimer?.cancel();
    if (queue.isEmpty || index < 0 || index >= queue.length || !library.hasAccount) return;
    final from = math.max(0, index - 20);
    final to = math.min(queue.length, from + _sessionMax);
    final pos = _restored ? _restoredPos : player.position;
    final data = jsonEncode({
      'tracks': [for (final t in queue.sublist(from, to)) t.toJson()],
      'index': index - from,
      'pos': pos.inMilliseconds,
      'context': sessionContext,
      'shuffle': shuffle,
      'at': DateTime.now().millisecondsSinceEpoch,
    });
    SharedPreferences.getInstance().then((p) => p.setString(sessionPref, data)).catchError((_) => false);
  }

  /// Puts the last session's queue back, paused on the song that was playing, so it shows in the
  /// mini player. Nothing is loaded until the listener presses play.
  Future<void> restoreSession() async {
    if (queue.isNotEmpty || !library.hasAccount) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(sessionPref);
      if (raw == null) return;
      final j = jsonDecode(raw) as Map;
      final tracks = [
        for (final m in (j['tracks'] as List? ?? const []).whereType<Map>()) Track.fromStored(Map<String, dynamic>.from(m)),
      ].where((t) => t.id.isNotEmpty).toList();
      if (tracks.isEmpty || queue.isNotEmpty) return;
      final i = ((j['index'] as num?)?.toInt() ?? 0).clamp(0, tracks.length - 1);
      queue
        ..clear()
        ..addAll(tracks);
      _origin = tracks.map((t) => t.id).toList();
      index = i;
      _curId = tracks[i].id; // the player announcing this index later is not a new song
      sessionContext = j['context'] as String?;
      shuffle = j['shuffle'] == true;
      _restoredPos = Duration(milliseconds: (j['pos'] as num?)?.toInt() ?? 0);
      // A song that had nearly finished starts again from the top.
      final dur = tracks[i].duration;
      if (dur > Duration.zero && dur - _restoredPos < const Duration(seconds: 5)) _restoredPos = Duration.zero;
      _restored = true;
      super.notifyListeners();
    } catch (_) {}
  }

  /// Hands a restored queue to the player (once), at the saved song and position.
  Future<void> _loadRestored() async {
    if (!_restored) return;
    _restored = false;
    final s = _session;
    try {
      await player.setAudioSources([for (final t in queue) _source(t)], initialIndex: index, initialPosition: _restoredPos);
    } catch (_) {
      // A stale link: the error handler fetches a fresh one once it plays.
    }
    if (s == _session) unawaited(_maybeRefill());
  }

  // ---------- building sources ----------
  bool _saved(Track t) => downloads?.isDownloaded(t.id) ?? false;

  MediaItem _tag(Track t) {
    final art = downloads?.artFor(t.id);
    return MediaItem(
      id: t.id,
      title: t.title,
      artist: t.artistLine,
      album: t.album,
      artUri: art != null ? Uri.file(art) : (t.image.isEmpty ? null : Uri.parse(t.art(500))),
      duration: t.durationSec > 0 ? t.duration : null,
    );
  }

  AudioSource _stream(Track t) => AudioSource.uri(Uri.parse(t.streamUrl(library.quality)), tag: _tag(t));

  AudioSource _source(Track t) {
    final file = downloads?.fileFor(t.id);
    return file != null ? AudioSource.file(file, tag: _tag(t)) : _stream(t);
  }

  /// Fetches stream URLs for any songs that don't have one yet (downloaded songs don't need one).
  Future<List<Track>> _makePlayable(List<Track> tracks) async {
    final missing = tracks.where((t) => !t.isPlayable && !_saved(t)).map((t) => t.id).toList();
    if (missing.isNotEmpty) {
      try {
        final fresh = {for (final t in await api.details(missing)) t.id: t};
        tracks = [for (final t in tracks) t.isPlayable ? t : (fresh[t.id] != null ? t.copyWithUrl(fresh[t.id]!) : t)];
      } catch (_) {}
    }
    return tracks.where((t) => t.isPlayable || _saved(t)).toList();
  }

  // ---------- starting playback ----------
  /// Plays [tracks] starting at [start]. If [shuffleOn] the rest is shuffled
  /// (the chosen song still plays first).
  Future<void> playTracks(List<Track> tracks, {int start = 0, String? context, bool shuffleOn = false}) async {
    if (tracks.isEmpty) return;
    if (!await _allowed()) return;
    final chosen = tracks[start.clamp(0, tracks.length - 1)];
    var list = await _makePlayable(tracks);
    if (list.isEmpty) {
      _toast('These songs can\'t be played right now');
      return;
    }
    var startIndex = list.indexWhere((t) => t.id == chosen.id);
    if (startIndex < 0) startIndex = 0;

    _origin = list.map((t) => t.id).toList();
    shuffle = shuffleOn;
    if (shuffleOn) {
      final first = list[startIndex];
      final rest = [...list]..removeAt(startIndex);
      rest.shuffle(math.Random());
      list = [first, ...rest];
      startIndex = 0;
    }

    _finalizeCurrent(); // credit the song we're leaving before the queue is replaced
    _session++;
    _restored = false;
    _curId = null;
    sessionContext = context;
    _skipped.clear();
    queue
      ..clear()
      ..addAll(list);
    index = startIndex;
    notifyListeners();

    try {
      await player.setAudioSources([for (final t in list) _source(t)], initialIndex: startIndex, initialPosition: Duration.zero);
      unawaited(player.play());
    } catch (e) {
      _toast('Couldn\'t start playback. Check your connection.');
    }
    unawaited(_maybeRefill());
  }

  /// Plays one song, then lets smart radio carry on in the same mood.
  Future<void> playSingle(Track t, {String? context}) => playTracks([t], context: context);

  Future<void> startRadio(Track seed) async {
    if (!await _allowed()) return;
    _toast('Starting radio for "${seed.title}"');
    library.analytics?.log('radio_start', track: seed);
    final similar = await reco.similarTo(seed, take: 20);
    await playTracks([seed, ...similar]);
  }

  // ---------- transport ----------
  Future<void> togglePlay() async {
    if (player.playing) {
      await player.pause();
      _saveSessionNow();
    } else {
      if (queue.isEmpty || !await _allowed()) return;
      await _loadRestored();
      unawaited(player.play());
    }
  }

  Future<void> next() async {
    if (queue.isEmpty || !await _allowed()) return;
    await _loadRestored();
    _markSkip();
    if (player.hasNext) {
      await player.seekToNext();
    } else if (queue.isNotEmpty) {
      await _maybeRefill(force: true);
      if (player.hasNext) await player.seekToNext();
    }
    if (!player.playing) unawaited(player.play());
  }

  Future<void> previous() async {
    if (queue.isEmpty || !await _allowed()) return;
    await _loadRestored();
    if (player.position > const Duration(seconds: 4) || !player.hasPrevious) {
      await player.seek(Duration.zero);
    } else {
      await player.seekToPrevious();
    }
  }

  Future<void> seek(Duration d) async {
    if (_restored) {
      _restoredPos = d;
      super.notifyListeners();
      return;
    }
    await player.seek(d);
  }

  Future<void> jumpTo(int i) async {
    if (i < 0 || i >= queue.length) return;
    if (!await _allowed()) return;
    await _loadRestored();
    _markSkip();
    await player.seek(Duration.zero, index: i);
    if (!player.playing) unawaited(player.play());
  }

  Future<void> toggleLoop() async {
    loopMode = switch (loopMode) {
      LoopMode.off => LoopMode.all,
      LoopMode.all => LoopMode.one,
      LoopMode.one => LoopMode.off,
    };
    await player.setLoopMode(loopMode);
    notifyListeners();
  }

  // ---------- queue editing ----------
  Future<void> _replaceUpcoming(List<Track> tracks) async {
    await _loadRestored();
    for (var i = queue.length - 1; i > index; i--) {
      await player.removeAudioSourceAt(i);
    }
    queue.removeRange(index + 1, queue.length);
    queue.addAll(tracks);
    if (tracks.isNotEmpty) await player.addAudioSources([for (final t in tracks) _source(t)]);
    notifyListeners();
  }

  Future<void> toggleShuffle() async {
    shuffle = !shuffle;
    notifyListeners();
    if (queue.length - index - 1 < 2) return;
    final upcoming = [...upNext];
    if (shuffle) {
      upcoming.shuffle(math.Random());
    } else {
      upcoming.sort((a, b) {
        final ia = _origin.indexOf(a.id), ib = _origin.indexOf(b.id);
        return (ia < 0 ? 1 << 20 : ia).compareTo(ib < 0 ? 1 << 20 : ib);
      });
    }
    await _replaceUpcoming(upcoming);
  }

  Future<void> playNext(Track t) async {
    if (!await _allowed()) return;
    await _loadRestored();
    final ready = await _makePlayable([t]);
    if (ready.isEmpty) return;
    if (queue.isEmpty) return playSingle(t);
    queue.insert(index + 1, ready.first);
    await player.insertAudioSource(index + 1, _source(ready.first));
    notifyListeners();
    library.analytics?.log('queue_add', track: t, value: 'next');
    _toast('Playing next: ${t.title}');
  }

  Future<void> addToQueue(Track t) async {
    if (!await _allowed()) return;
    await _loadRestored();
    final ready = await _makePlayable([t]);
    if (ready.isEmpty) return;
    if (queue.isEmpty) return playSingle(t);
    queue.add(ready.first);
    _origin.add(t.id);
    await player.addAudioSource(_source(ready.first));
    notifyListeners();
    library.analytics?.log('queue_add', track: t, value: 'end');
    _toast('Added to queue');
  }

  Future<void> removeFromQueue(int i) async {
    if (i <= index || i >= queue.length) return;
    await _loadRestored();
    queue.removeAt(i);
    await player.removeAudioSourceAt(i);
    notifyListeners();
  }

  Future<void> moveInQueue(int from, int to) async {
    if (from <= index || to <= index || from >= queue.length || to >= queue.length) return;
    await _loadRestored();
    final t = queue.removeAt(from);
    queue.insert(to, t);
    await player.moveAudioSource(from, to);
    notifyListeners();
  }

  // ---------- smart radio ----------
  Future<void> _maybeRefill({bool force = false}) async {
    if (queue.isEmpty || _refillFor == _session || _restored) return;
    if (!library.autoplay && !force) return;
    if (loopMode != LoopMode.off && !force) return;
    final remaining = queue.length - index - 1;
    if (remaining >= 3 && !force) return;

    final session = _session;
    _refillFor = session;
    loadingMore = true;
    notifyListeners();
    try {
      final tail = queue.last;
      final prev = queue.length > 1 ? queue[queue.length - 2] : null;
      final batch = await reco.nextBatch(
        seed: tail,
        previous: prev,
        exclude: queue.map((t) => t.id).toSet(),
        skipped: _skipped,
        contextQuery: sessionContext,
        take: 12,
      );
      final ready = await _makePlayable(batch);
      if (session != _session) return; // a different queue started meanwhile
      if (ready.isNotEmpty) {
        queue.addAll(ready);
        _origin.addAll(ready.map((t) => t.id));
        await player.addAudioSources([for (final t in ready) _source(t)]);
      }
    } catch (_) {
      // Radio is a bonus; never interrupt playback because it failed.
    } finally {
      if (_refillFor == session) {
        _refillFor = null;
        loadingMore = false;
        notifyListeners();
      }
    }
  }

  // ---------- listening analytics ----------
  void _onIndexChanged(int? i) {
    // A restored queue isn't in the player yet; the player's own "nothing loaded" at start-up
    // mustn't wipe it.
    if (_restored) return;
    // After an error or a queue edit the player announces the same song again;
    // that isn't a new song, so its countdown and listening stats carry on.
    if (i != null && i == index && i < queue.length && queue[i].id == _curId) {
      notifyListeners();
      return;
    }
    _finalizeCurrent();
    index = i ?? -1;
    final t = current;
    _curId = t?.id;
    _maxPos = Duration.zero;
    _historyLogged = false;
    notifyListeners();
    _stallTimer?.cancel();
    _stallTimer = null;
    _watchStall(player.playerState);
    if (t != null) {
      library.analytics?.log('play_start', track: t, value: sessionContext, meta: {
        'quality': library.quality.kbps,
        if (downloads?.isDownloaded(t.id) ?? false) 'offline': true,
        if (library.autoplay) 'radio': true,
      });
      unawaited(_maybeRefill());
    }
  }

  /// Meant to be playing, but no sound yet: loading, buffering, or stopped by an error.
  static bool _waiting(PlayerState s) =>
      s.playing &&
      (s.processingState == ProcessingState.loading ||
          s.processingState == ProcessingState.buffering ||
          s.processingState == ProcessingState.idle);

  /// Starts a countdown while the current song is meant to be playing but
  /// hasn't started; clears it as soon as audio is actually flowing or paused.
  void _watchStall(PlayerState s) {
    final waiting = _waiting(s);
    if (!waiting) {
      _stallTimer?.cancel();
      _stallTimer = null;
      return;
    }
    final id = _curId;
    _stallTimer ??= Timer(stallLimit, () => _onStalled(id));
  }

  Future<void> _onStalled(String? id) async {
    _stallTimer = null;
    final t = current;
    if (t == null || t.id != id) return;
    // Only songs that never began; a mid-song network dip shouldn't skip anything.
    if (!_waiting(player.playerState) || _maxPos > const Duration(seconds: 1)) return;
    await _skipBroken(t);
  }

  /// Moves past a song that won't play (topping up the queue if it was the
  /// last one), or pauses once several in a row have failed.
  Future<void> _skipBroken(Track t) async {
    if (_skipping == t.id || current?.id != t.id) return;
    _skipping = t.id;
    _stallTimer?.cancel();
    _stallTimer = null;
    try {
      if (++_failsInRow >= _maxFailsInRow) {
        _failsInRow = 0;
        await player.pause();
        _toast('Songs aren\'t playing right now. Check your connection and try again.');
        return;
      }
      _toast('Couldn\'t play "${t.title}". Skipping.');
      if (!player.hasNext) await _maybeRefill(force: true);
      if (player.hasNext) {
        await player.seekToNext();
        unawaited(player.play());
      } else {
        await player.pause();
      }
    } finally {
      _skipping = null;
    }
  }

  bool _userSkipped = false;
  void _markSkip() => _userSkipped = true;

  void _finalizeCurrent() {
    final id = _curId;
    if (id == null) return;
    final t = queue.where((x) => x.id == id).firstOrNull;
    if (t == null) return;
    final total = t.durationSec > 0 ? Duration(seconds: t.durationSec) : (player.duration ?? Duration.zero);
    final frac = total.inMilliseconds == 0 ? 0.0 : _maxPos.inMilliseconds / total.inMilliseconds;
    if (frac >= 0.7) {
      library.recordTaste(t, TasteEvent.completed);
    } else if (_userSkipped && _maxPos < const Duration(seconds: 25) && frac < 0.25) {
      library.recordTaste(t, TasteEvent.skipped);
      _skipped.add(t.id);
    } else if (frac >= 0.3) {
      library.recordTaste(t, TasteEvent.partial);
    }
    // How far it got and why it ended: heard to the end, skipped, or stopped/replaced.
    library.analytics?.log('play_end',
        track: t,
        ms: _maxPos.inMilliseconds,
        value: frac >= 0.9 ? 'complete' : (_userSkipped ? 'skip' : 'stop'),
        meta: {'frac': (frac.clamp(0, 1) * 100).round() / 100});
    _userSkipped = false;
  }

  void _onPosition(Duration p) {
    if (p > _maxPos) _maxPos = p;
    if (DateTime.now().difference(_lastPosSave) > const Duration(seconds: 15)) {
      _lastPosSave = DateTime.now();
      _saveSessionNow();
    }
    if (p > const Duration(seconds: 1)) _failsInRow = 0; // this one plays
    final t = current;
    if (t == null) return;
    if (!_historyLogged && p > const Duration(seconds: 8)) {
      _historyLogged = true;
      library.addHistory(t);
    }
    if (sleepAtEndOfTrack) {
      final d = player.duration;
      if (d != null && d > Duration.zero && d - p < const Duration(milliseconds: 450)) {
        sleepAtEndOfTrack = false;
        player.pause();
        _toast('Sleep timer: playback stopped');
        notifyListeners();
      }
    }
  }

  // ---------- errors ----------
  Future<void> _onPlayerError(PlayerException e) async {
    final i = e.index ?? index;
    if (i < 0 || i >= queue.length) return;
    final t = queue[i];

    // First try: the link may have gone stale — fetch a fresh one. (A saved
    // file that fails to play is streamed instead.)
    if (_retried.add(t.id)) {
      if (_saved(t)) {
        try {
          await player.removeAudioSourceAt(i);
          await player.insertAudioSource(i, _stream(t));
          if (i == index) {
            await player.seek(Duration.zero, index: i);
            unawaited(player.play());
          }
          return;
        } catch (_) {}
      }
      try {
        // Quickly, or not at all: the song should be skipped within a few seconds either way.
        final fresh = (await api.details([t.id]).timeout(const Duration(seconds: 3))).firstOrNull;
        if (fresh != null && fresh.isPlayable) {
          final updated = t.copyWithUrl(fresh);
          queue[i] = updated;
          await player.removeAudioSourceAt(i);
          await player.insertAudioSource(i, _source(updated));
          if (i == index) {
            await player.seek(Duration.zero, index: i);
            unawaited(player.play());
          }
          return;
        }
      } catch (_) {}
    }
    if (i == index) await _skipBroken(t);
  }

  // ---------- quality ----------
  /// Re-applies the quality setting to everything after the current song.
  Future<void> refreshQuality() async {
    if (queue.isEmpty || index < 0) return;
    final upcoming = [...upNext];
    if (upcoming.isNotEmpty) await _replaceUpcoming(upcoming);
  }

  // ---------- sleep timer ----------
  void setSleepTimer(Duration d) {
    cancelSleepTimer();
    library.analytics?.log('sleep_timer', ms: d.inMilliseconds);
    sleepEndsAt = DateTime.now().add(d);
    _sleepTimer = Timer(d, () {
      player.pause();
      sleepEndsAt = null;
      _toast('Sleep timer: playback stopped');
      notifyListeners();
    });
    notifyListeners();
  }

  void setSleepAtEndOfTrack() {
    cancelSleepTimer();
    sleepAtEndOfTrack = true;
    notifyListeners();
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepEndsAt = null;
    sleepAtEndOfTrack = false;
    notifyListeners();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _saveSessionNow();
    library.removeListener(_onLibrary);
    _lifecycle?.dispose();
    _saveTimer?.cancel();
    _sleepTimer?.cancel();
    _stallTimer?.cancel();
    _messages.close();
    player.dispose();
    fx.dispose();
    super.dispose();
  }
}
