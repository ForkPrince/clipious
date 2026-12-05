import 'package:clipious/downloads/models/downloaded_video.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an audio-only title starting with a dot produces a visible file',
      () {
    const song = DownloadedVideo(
        videoId: 'abc',
        title: '... Song',
        lengthSeconds: 5,
        quality: 'audio',
        audioOnly: true);
    expect(song.fileName, 'Song_abc.webm');
    expect(song.title, '... Song');
    expect(song.copyWith(title: '. .').fileName, 'abc_abc.webm');
    expect(
        song.copyWith(audioOnly: false).fileName, '... Song_abc.webm');
  });
}
