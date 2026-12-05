import 'dart:async';

import 'package:clipious/globals.dart';
import 'package:clipious/videos/models/db/dearrow_cache.dart';
import 'package:clipious/videos/models/video.dart';
import 'package:json_annotation/json_annotation.dart';

import '../../settings/models/db/settings.dart';

part 'dearrow.g.dart';

class _EnrichmentDeadline {
  final _expired = Completer<void>();

  bool get expired => _expired.isCompleted;

  void expire() => _expired.complete();

  Future<T?> wait<T>(Future<T> work) =>
      Future.any<T?>([work, _expired.future.then<T?>((_) => null)]);
}

@JsonSerializable()
class DeArrow {
  static const _smallWords = {
    'a',
    'an',
    'and',
    'as',
    'at',
    'but',
    'by',
    'for',
    'if',
    'in',
    'nor',
    'of',
    'on',
    'or',
    'per',
    'the',
    'to',
    'via'
  };

  static final _emoji = RegExp(
      '[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}\u{200D}\u{231A}-\u{231B}\u{23E9}-\u{23FA}\u{25AA}-\u{25FE}\u{2934}-\u{2935}\u{2B05}-\u{2B55}\u{3030}\u{303D}\u{3297}\u{3299}]',
      unicode: true);
  static final _firstLetter = RegExp(r'^[^a-z]*[a-z]');
  static final _ampersandLetter = RegExp(r'&([a-z])');

  static String formatTitle(String? text) {
    if (text == null || text.isEmpty) return text ?? '';
    var words = text
        .replaceAll(_emoji, '')
        .replaceAll('>', '')
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    var out = <String>[];
    for (var i = 0; i < words.length; i++) {
      var word = words[i];
      if (i > 0 &&
          !words[i - 1].endsWith(':') &&
          i < words.length - 1 &&
          _smallWords.contains(word.toLowerCase())) {
        out.add(word.toLowerCase());
      } else {
        var lower = word
            .toLowerCase()
            .replaceFirstMapped(_firstLetter, (m) => m[0]!.toUpperCase());
        out.add(lower.replaceAllMapped(
            _ampersandLetter, (m) => '&${m[1]!.toUpperCase()}'));
      }
    }
    return out.join(' ');
  }

  final List<DeArrowTitle> titles;
  final List<DeArrowThumbnail> thumbnails;
  final double? randomTime;
  final double? videoDuration;

  @JsonKey(includeFromJson: false, includeToJson: false)
  late final String videoId;

  static const _thumbnailBaseUrl =
      'https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=';

  String get thumbBaseUrl => '$_thumbnailBaseUrl$videoId';

  String? get thumbnailUrl {
    var thumb = thumbnails.isNotEmpty ? thumbnails.first : null;
    var valid = thumb != null && (thumb.votes >= 0 || thumb.locked);
    if (valid && thumb.original) return null;
    if (valid || videoDuration != null) {
      var time = thumb?.timestamp;
      if (time == null && videoDuration != null) {
        time = videoDuration! * (randomTime ?? 0);
      }
      if (time != null) return '$thumbBaseUrl&time=$time';
    }
    return thumbBaseUrl;
  }

  String resolveTitle(String? originalTitle, {bool normalize = false}) {
    for (var title in titles) {
      if ((title.votes >= 0 || title.locked) &&
          (title.title?.isNotEmpty ?? false)) {
        return normalize ? formatTitle(title.title) : title.title!;
      }
    }
    if (normalize) return formatTitle(originalTitle);
    return originalTitle ?? '';
  }

  DeArrow({
    required this.titles,
    required this.thumbnails,
    this.randomTime,
    this.videoDuration,
  });

  factory DeArrow.fromJson(Map<String, dynamic> json) =>
      _$DeArrowFromJson(json);

  Map<String, dynamic> toJson() => _$DeArrowToJson(this);

  static Future<List<Video>> processVideos(List<Video>? videos,
      {Duration? timeout}) async {
    var process = db.getSettings(dearrowSettingName)?.value == "true";
    if (videos != null && process && videos.isNotEmpty) {
      bool doThumbnails =
          db.getSettings(dearrowThumbnailsSettingName)?.value == "true";
      bool normalizeTitles =
          db.getSettings(dearrowNormalizeTitlesSettingName)?.value == "true";
      final deadline = timeout == null ? null : _EnrichmentDeadline();
      final pending =
          _processInChunks(videos, doThumbnails, normalizeTitles, deadline);
      if (deadline == null) return pending;
      return pending.timeout(timeout!, onTimeout: () {
        // Do not start lookups or cache writes for a retired batch.
        // Transport requests already in progress may still return later.
        deadline.expire();
        return videos;
      });
    } else {
      return videos ?? [];
    }
  }

  static Future<List<Video>> _processInChunks(
      List<Video> videos,
      bool doThumbnails,
      bool normalizeTitles,
      _EnrichmentDeadline? deadline) async {
    List<Video> out = [];
    const chunkSize = 8;
    for (var i = 0; i < videos.length; i += chunkSize) {
      // A stalled chunk must not start lookups for the next one.
      if (deadline?.expired == true) return videos;
      var chunk = videos.sublist(
          i, i + chunkSize > videos.length ? videos.length : i + chunkSize);
      var processed = await Future.wait(chunk.map(
          (e) => _deArrowVideo(e, doThumbnails, normalizeTitles, deadline)));
      out.addAll(processed);
    }
    return out;
  }

  static Future<Video> processVideo(Video video) async {
    var process = db.getSettings(dearrowSettingName)?.value == "true";
    if (!process) return video;
    bool doThumbnails =
        db.getSettings(dearrowThumbnailsSettingName)?.value == "true";
    bool normalizeTitles =
        db.getSettings(dearrowNormalizeTitlesSettingName)?.value == "true";
    return _deArrowVideo(video, doThumbnails, normalizeTitles, null);
  }

  static Future<Video> _deArrowVideo(Video video, bool doThumbnails,
      bool normalizeTitles, _EnrichmentDeadline? deadline) async {
    try {
      var cache = db.getDeArrowCache(video.videoId);
      if (cache != null && cache.isStale) cache = null;
      if (cache != null && cache.normalized != normalizeTitles) cache = null;

      var vid = video.copyWith(
          title: normalizeTitles ? formatTitle(video.title) : video.title,
          deArrowed: true);

      if (cache != null) {
        if (cache.title != null) {
          vid = vid.copyWith(title: cache.title!);
        }

        if (!doThumbnails) return vid;

        if (cache.url != null) {
          vid = vid.copyWith(deArrowThumbnailUrl: cache.url);
          return vid;
        }
      }

      final lookup = service.getDeArrow(video.videoId);
      var deArrow =
          deadline == null ? await lookup : await deadline.wait(lookup);
      if (deadline?.expired == true) return vid;
      if (deArrow != null) {
        vid = vid.copyWith(
            title:
                deArrow.resolveTitle(video.title, normalize: normalizeTitles));
        if (doThumbnails) {
          var thumbnail = deArrow.thumbnailUrl;
          if (thumbnail != null) {
            vid = vid.copyWith(deArrowThumbnailUrl: thumbnail);
          }
        }

        DeArrowCache newCache = DeArrowCache(video.videoId);
        newCache.title = vid.deArrowed ? vid.title : null;
        newCache.url = vid.deArrowThumbnailUrl;
        newCache.cachedAt = DateTime.now().millisecondsSinceEpoch;
        newCache.normalized = normalizeTitles;
        await db.upsertDeArrowCache(newCache);
      } else {
        if (doThumbnails) {
          vid = vid.copyWith(
              deArrowThumbnailUrl: '$_thumbnailBaseUrl${video.videoId}');
        }
        if (cache == null) {
          DeArrowCache newCache = DeArrowCache(video.videoId);
          newCache.cachedAt = DateTime.now().millisecondsSinceEpoch;
          newCache.normalized = normalizeTitles;
          await db.upsertDeArrowCache(newCache);
        }
      }

      return vid;
    } catch (err) {
      return video;
    }
  }
}

@JsonSerializable()
class DeArrowTitle {
  final String? title;
  final bool original;
  final int votes;
  final bool locked;
  @JsonKey(name: 'UUID')
  final String? uuid;

  DeArrowTitle(
      {this.title,
      this.original = false,
      this.votes = 0,
      this.locked = false,
      this.uuid});

  factory DeArrowTitle.fromJson(Map<String, dynamic> json) =>
      _$DeArrowTitleFromJson(json);

  Map<String, dynamic> toJson() => _$DeArrowTitleToJson(this);
}

@JsonSerializable()
class DeArrowThumbnail {
  final double? timestamp;
  final bool original;
  final int votes;
  final bool locked;
  @JsonKey(name: 'UUID')
  final String? uuid;

  DeArrowThumbnail(
      {this.timestamp,
      this.original = false,
      this.votes = 0,
      this.locked = false,
      this.uuid});

  factory DeArrowThumbnail.fromJson(Map<String, dynamic> json) =>
      _$DeArrowThumbnailFromJson(json);

  Map<String, dynamic> toJson() => _$DeArrowThumbnailToJson(this);
}
