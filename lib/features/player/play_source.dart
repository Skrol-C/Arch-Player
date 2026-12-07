import 'dart:async';

import 'package:flutter/foundation.dart';

/// Where the sound is playing from — the playback context, not where a
/// file was downloaded. An album, a playlist, an artist's hub, the
/// catalog, a search result: whatever the queue was built out of.
///
/// The label is what the player shows, and the position beside it comes
/// from the queue that context owns ([playPlaceProvider]), so the two
/// can never disagree: "Currents · 7 of 12" is the same list the queue
/// sheet lists.
enum PlaySourceKind {
  album,
  playlist,
  artist,
  catalog,
  search,
  library,
  recent,
  home,
  queue,
}

class PlaySource {
  final PlaySourceKind kind;

  /// What the user called it: the album title, the playlist name, the
  /// artist. Empty means nothing worth naming (catalog, search).
  final String label;

  /// Identity for the tap target: album/playlist id, artist name.
  final String id;

  const PlaySource(this.kind, this.label, {this.id = ''});

  static const catalog = PlaySource(PlaySourceKind.catalog, 'Catalog');
  static const search = PlaySource(PlaySourceKind.search, 'Search');
  static const library = PlaySource(PlaySourceKind.library, 'Library');
  static const home = PlaySource(PlaySourceKind.home, 'Home');
  static const recent = PlaySource(PlaySourceKind.recent, 'Recently added');

  factory PlaySource.album(String title, {String id = ''}) =>
      PlaySource(PlaySourceKind.album, title, id: id);
  factory PlaySource.playlist(String name, {String id = ''}) =>
      PlaySource(PlaySourceKind.playlist, name, id: id);
  factory PlaySource.artist(String name, {String id = ''}) =>
      PlaySource(PlaySourceKind.artist, name, id: id);

  /// The noun for the queue sheet: "Playing from album".
  String get kindWord => switch (kind) {
        PlaySourceKind.album => 'album',
        PlaySourceKind.playlist => 'playlist',
        PlaySourceKind.artist => 'artist',
        PlaySourceKind.catalog => 'catalog',
        PlaySourceKind.search => 'search',
        PlaySourceKind.library => 'library',
        PlaySourceKind.recent => 'recently added',
        PlaySourceKind.home => 'home',
        PlaySourceKind.queue => 'queue',
      };

  @override
  bool operator ==(Object other) =>
      other is PlaySource &&
      other.kind == kind &&
      other.label == label &&
      other.id == id;

  @override
  int get hashCode => Object.hash(kind, label, id);
}

/// One source for the whole app, set by whoever starts playback. A
/// singleton rather than a provider because the audio handler is
/// constructed before any ProviderScope exists and is the thing that
/// actually owns the queue.
abstract final class PlaySources {
  static final ValueNotifier<PlaySource?> current =
      ValueNotifier<PlaySource?>(null);

  static final StreamController<PlaySource?> _changes =
      StreamController<PlaySource?>.broadcast();

  /// Replays the current value, then follows changes: a player built
  /// after playback started still learns the source.
  static Stream<PlaySource?> get changes async* {
    yield current.value;
    yield* _changes.stream;
  }

  /// Set when playback starts. Passing null clears it: previews and an
  /// emptied queue have no context to name.
  static void set(PlaySource? source) {
    if (current.value == source) return;
    current.value = source;
    _changes.add(source);
  }
}
