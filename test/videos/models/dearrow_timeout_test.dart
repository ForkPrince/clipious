import 'dart:async';

import 'package:clipious/globals.dart';
import 'package:clipious/service.dart';
import 'package:clipious/settings/models/db/settings.dart';
import 'package:clipious/utils/sembast_sqflite_database.dart';
import 'package:clipious/videos/models/dearrow.dart';
import 'package:clipious/videos/models/video.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('DeArrow.processVideos timeout', () {
    setUp(() async {
      db = await SembastSqfDb.createInMemory();
      await db.saveSetting(SettingsValue(dearrowSettingName, 'true'));
    });

    tearDown(() async {
      await db.close();
      service = Service();
    });

    test('a stalled lookup returns the un-enriched videos on expiry',
        () async {
      var requested = 0;
      final stalled = MockClient((request) async {
        requested++;
        // Never answers: a stalled DeArrow lookup.
        return Completer<http.Response>().future;
      });
      addTearDown(stalled.close);
      service = Service(httpClient: stalled);

      const videos = [
        Video(videoId: 'aaa', title: 'First video'),
        Video(videoId: 'bbb', title: 'Second video'),
      ];
      final stopwatch = Stopwatch()..start();
      final result = await DeArrow.processVideos(videos,
          timeout: const Duration(milliseconds: 200));
      stopwatch.stop();

      // The lookups really stalled on the mock (not short-circuited).
      expect(requested, greaterThan(0));
      expect(result.map((v) => v.videoId), ['aaa', 'bbb']);
      expect(result.map((v) => v.title), ['First video', 'Second video']);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    });
  });
}
