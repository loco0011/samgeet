import 'package:flutter_test/flutter_test.dart';
import 'package:samgeet/data/saavn_api.dart';
import 'package:samgeet/data/track.dart';

Track _t(String id, String title, List<String> singers) =>
    Track(id: id, title: title, artists: [for (final s in singers) ArtistRef(id: s, name: s)]);

void main() {
  test('re-uploads of one song share a key, whatever the singer order or film note', () {
    final a = _t('1', 'Tum Hi Ho', ['Mithoon', 'Arijit Singh']);
    final b = _t('2', 'Tum Hi Ho (From "Aashiqui 2")', ['Arijit Singh', 'Mithoon']);
    expect(SaavnApi.songKey(a), SaavnApi.songKey(b));
  });

  test('other versions and other singers stay apart', () {
    final a = _t('1', 'Tera Hone Laga Hoon', ['Atif Aslam']);
    expect(SaavnApi.songKey(a), isNot(SaavnApi.songKey(_t('2', 'Tera Hone Laga Hoon (Lofi)', ['Atif Aslam']))));
    expect(SaavnApi.songKey(a), isNot(SaavnApi.songKey(_t('3', 'Tera Hone Laga Hoon', ['Someone Else']))));
  });
}
