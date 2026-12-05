import 'dart:async';

import 'package:easy_debounce/easy_throttle.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:clipious/downloads/models/downloaded_video.dart';
import 'package:clipious/player/models/media_event.dart';
import 'package:clipious/settings/states/settings.dart';
import 'package:logging/logging.dart';
import 'package:river_player/river_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../globals.dart';
import '../../main.dart';
import '../../settings/models/db/server.dart';
import '../../utils/pretty_bytes.dart';
import '../../videos/models/video.dart';
import '../views/components/player_controls.dart';
import '../views/tv/components/player_controls.dart';
import '../media_source.dart';
import 'interfaces/media_player.dart';

part 'video_player.freezed.dart';

final log = Logger('VideoPlayer');
const _maxPlaybackSources = 10;

String _sourceKey(String url) {
  final uri = Uri.parse(url).normalizePath();
  final defaultPort = (uri.scheme == 'http' && uri.port == 80) ||
      (uri.scheme == 'https' && uri.port == 443);
  return uri
      .replace(
        scheme: uri.scheme.toLowerCase(),
        host: uri.host.toLowerCase(),
        port: defaultPort ? 0 : uri.port,
        fragment: '',
      )
      .toString();
}

List<BetterPlayerDataSource> _buildPlaybackDataSources(
  Video video,
  Server server, {
  required bool preferDash,
  required bool useProxy,
  String? lastSubtitle,
}) {
  final sources = <BetterPlayerDataSource>[];
  final seen = <String>{};
  final subtitles = video.captions
      .map((caption) => BetterPlayerSubtitlesSource(
            type: BetterPlayerSubtitlesSourceType.network,
            urls: ['${server.url}${caption.url}'],
            name: caption.label,
            selectedByDefault: caption.label == lastSubtitle,
          ))
      .toList();

  void add(String url, BetterPlayerVideoFormat format,
      {Map<String, String>? resolutions}) {
    if (sources.length >= _maxPlaybackSources || !seen.add(_sourceKey(url))) {
      return;
    }
    final headers = mediaHeaders(server, url);
    final matchingResolutions = resolutions == null
        ? null
        : Map.fromEntries(resolutions.entries.where(
            (entry) => mapEquals(mediaHeaders(server, entry.value), headers),
          ));
    final compatibleResolutions =
        matchingResolutions?.isEmpty ?? true ? null : matchingResolutions;
    sources.add(BetterPlayerDataSource(
      BetterPlayerDataSourceType.network,
      url,
      videoFormat: format,
      liveStream: video.liveNow,
      subtitles: subtitles,
      resolutions: compatibleResolutions,
      headers: headers,
      useAsmsSubtitles: false,
    ));
  }

  String? adaptiveUrl(String? value) {
    final url = validatedMediaUrl(value, server);
    return url == null
        ? null
        : validatedMediaUrl(
            proxyMediaUrl(url, server, useProxy, adaptive: true), server);
  }

  final hls = adaptiveUrl(video.hlsUrl);
  if (hls != null) {
    add(hls, BetterPlayerVideoFormat.hls);
  }

  final dash = adaptiveUrl(video.dashUrl);
  void addDash() {
    if (dash != null) {
      add(dash, BetterPlayerVideoFormat.dash);
    }
  }

  final streams = <({String resolution, String url})>[];
  final streamUrls = <String>{};
  for (final stream in (video.formatStreams ?? []).reversed) {
    final url = parseMediaUrl(stream.url);
    if (url == null) continue;
    // Clipious keys non-DASH tracks by qualityLabel (the already-ported
    // non-DASH quality fix); Videre keys them by resolution. Keep the
    // qualityLabel key here so getVideoTracks()/selectVideoTrack keep
    // working, falling back through resolution, quality and itag.
    final label = [
      stream.qualityLabel,
      stream.resolution,
      stream.quality,
      stream.itag,
    ].whereType<String>().map((value) => value.trim()).firstWhere(
          (value) => value.isNotEmpty,
          orElse: () => 'unknown',
        );
    final safeUrl =
        validatedMediaUrl(proxyMediaUrl(url, server, useProxy), server);
    if (safeUrl == null || !streamUrls.add(_sourceKey(safeUrl))) continue;
    streams.add((resolution: label, url: safeUrl));
    if (streams.length >= _maxPlaybackSources) {
      break;
    }
  }

  void addProgressive() {
    final remaining = _maxPlaybackSources - sources.length;
    final accepted = streams
        .where((stream) => !seen.contains(_sourceKey(stream.url)))
        .take(remaining)
        .toList();
    final resolutions = <String, String>{};
    for (final stream in accepted) {
      resolutions.putIfAbsent(stream.resolution, () => stream.url);
    }
    for (final stream in accepted) {
      final sourceResolutions = resolutions[stream.resolution] == stream.url
          ? resolutions
          : {...resolutions, stream.resolution: stream.url};
      add(stream.url, BetterPlayerVideoFormat.other,
          resolutions: sourceResolutions);
    }
  }

  if (preferDash) {
    addDash();
    addProgressive();
  } else {
    addProgressive();
    addDash();
  }
  return sources;
}

class VideoPlayerCubit extends MediaPlayerCubit<VideoPlayerState> {
  BetterPlayerController? videoController;
  final SettingsCubit settings;
  List<BetterPlayerDataSource> _playbackSources = const [];
  Server? _playbackServer;
  String? _playbackVideoId;
  int _playbackSourceIndex = 0;
  bool _playbackInitialized = false;
  bool _terminalErrorSent = false;
  bool _sourceFailurePending = false;
  int _playbackGeneration = 0;
  Future<void>? _controllerSetup;
  ({int generation, int sourceIndex})? _controllerSetupAttempt;
  Completer<void> _setupCancellation = Completer<void>();
  Function(BetterPlayerEvent)? _videoListener;
  Duration _playbackStartAt = Duration.zero;
  Duration? _pendingSeek;
  bool _waitingForInitialSeek = false;
  bool _requestedPlaying = true;

  VideoPlayerCubit(super.initialState, super.player, this.settings) {
    onInit();
  }

  void onInit() {
    log.fine("Ready, playing video");
    playVideo(state.offlineVideo != null, startAt: state.startAt);
  }

  @override
  Future<void> close() async {
    _playbackGeneration++;
    _playbackSources = const [];
    _cancelSetup();
    _controllerSetup = null;
    _controllerSetupAttempt = null;
    disposeControllers();
    await super.close();
  }

  @override
  void disposeControllers() {
    WakelockPlus.disable();
    log.fine("Disposing video controller");
    final newState = state.copyWith();
    videoController?.exitFullScreen();
    if (_videoListener != null) {
      videoController?.removeEventsListener(_videoListener!);
      _videoListener = null;
    }
    videoController?.dispose();
    videoController = null;
    if (!isClosed) {
      emit(newState);
    }
  }

  void forwardEvent(BetterPlayerEvent event) {
    MediaEventType? type;
    MediaState mediaState = MediaState.playing;

    switch (event.betterPlayerEventType) {
      case BetterPlayerEventType.setSpeed:
        type = MediaEventType.speedChanged;
        break;
      case BetterPlayerEventType.pause:
        type = MediaEventType.pause;
        if (_controllerSetupAttempt == null) _requestedPlaying = false;
        break;
      case BetterPlayerEventType.setVolume:
        break;
      case BetterPlayerEventType.play:
        type = MediaEventType.play;
        if (_controllerSetupAttempt == null) _requestedPlaying = true;
        break;

      case BetterPlayerEventType.progress:
        EasyThrottle.throttle(
            'video-player-progress', const Duration(seconds: 1), () {
          player.setEvent(MediaEvent(
              state: MediaState.playing,
              type: MediaEventType.progress,
              value: videoController?.videoPlayerController?.value.position ??
                  Duration.zero));
        });
      case BetterPlayerEventType.seekTo:
        // we bypass the rest so we can send the current progress
        player.setEvent(MediaEvent(
            state: MediaState.playing,
            type: MediaEventType.progress,
            value: videoController?.videoPlayerController?.value.position ??
                Duration.zero));
        return;
      case BetterPlayerEventType.bufferingEnd:
        mediaState = MediaState.playing;
        break;
      case BetterPlayerEventType.bufferingStart:
        mediaState = MediaState.buffering;
        break;
      case BetterPlayerEventType.changedPlayerVisibility:
        break;
      case BetterPlayerEventType.changedPlaylistItem:
        break;
      case BetterPlayerEventType.setupDataSource:
        mediaState = MediaState.loading;
        break;
      case BetterPlayerEventType.controlsVisible:
        break;
      case BetterPlayerEventType.openFullscreen:
        break;
      case BetterPlayerEventType.initialized:
        player.setEvent(MediaEvent<double>(
            state: MediaState.ready,
            type: MediaEventType.aspectRatioChanged,
            value: getAspectRatio()));
        mediaState = MediaState.ready;
        break;
      case BetterPlayerEventType.hideFullscreen:
        break;
      case BetterPlayerEventType.finished:
        mediaState = MediaState.completed;
        break;
      case BetterPlayerEventType.exception:
        mediaState = MediaState.error;
        break;
      case BetterPlayerEventType.controlsHiddenStart:
        break;
      case BetterPlayerEventType.controlsHiddenEnd:
        break;
      case BetterPlayerEventType.changedTrack:
        break;
      case BetterPlayerEventType.changedSubtitles:
        break;
      case BetterPlayerEventType.changedResolution:
        break;
      default:
        return;
    }

    player.setEvent(MediaEvent(state: mediaState, type: type));
  }

  void onVideoListener(BetterPlayerEvent event) {
    if (isClosed) return;
    if (event.betterPlayerEventType == BetterPlayerEventType.progress ||
        event.betterPlayerEventType == BetterPlayerEventType.seekTo) {
      if (!_playbackInitialized) return;
      // Initialization can report zero before the resume seek has finished.
      if (_waitingForInitialSeek) {
        if (event.betterPlayerEventType != BetterPlayerEventType.seekTo ||
            event.parameters?['duration'] is! Duration) {
          return;
        }
        _waitingForInitialSeek = false;
      }
    }
    if (event.betterPlayerEventType == BetterPlayerEventType.exception) {
      if (_playbackInitialized) {
        _emitTerminalPlaybackError();
      } else {
        _requestSourceFailure();
      }
      return;
    } else if (event.betterPlayerEventType ==
        BetterPlayerEventType.initialized) {
      _playbackInitialized = true;
      _sourceFailurePending = false;
    }

    forwardEvent(event);

    // An older native setSpeed request can complete after a newer choice
    // or mode switch; drop it instead of overwriting the saved speed.
    // Audio playback owns its own speed, so video setSpeed events are
    // never applied while audio is playing.
    final nativeValue = videoController?.videoPlayerController?.value;
    if (event.betterPlayerEventType == BetterPlayerEventType.setSpeed &&
        (player.state.isAudio ||
            nativeValue?.speed != event.parameters?['speed'])) {
      return;
    }

    switch (event.betterPlayerEventType) {
      case BetterPlayerEventType.bufferingUpdate:
        EasyThrottle.throttle('video-buffering', const Duration(seconds: 1),
            () {
          List<DurationRange> durations = event.parameters?['buffered'] ?? [];
          final buffered = durations.fold(Duration.zero,
              (latest, range) => range.end > latest ? range.end : latest);
          emit(state.copyWith(bufferPosition: buffered));
          player.setEvent(MediaEvent(
              state: MediaState.playing,
              type: MediaEventType.bufferChanged,
              value: state.bufferPosition));
        });
        break;
      case BetterPlayerEventType.play:
        double speed = 1.0;
        if (settings.state.rememberPlayBackSpeed) {
          log.fine("Setting playback speed to $speed");
          videoController?.setSpeed(settings.state.lastSpeed);
        }
        break;
      case BetterPlayerEventType.changedSubtitles:
        settings.setLastSubtitle(
            videoController?.betterPlayerSubtitlesSource?.name ?? '');
        break;
      case BetterPlayerEventType.setSpeed:
        if (event.parameters?.containsKey("speed") ?? false) {
          settings.setLastSpeed(event.parameters?["speed"]);
        }
        break;
      default:
        break;
    }
  }

  void _listenForPlaybackEvents(int generation) {
    if (_videoListener != null) {
      videoController?.removeEventsListener(_videoListener!);
    }
    final sourceIndex = _playbackSourceIndex;
    _videoListener = (event) {
      if (_isCurrentAttempt(generation, sourceIndex)) {
        onVideoListener(event);
      }
    };
    videoController?.addEventsListener(_videoListener!);
  }

  String? _selectedResolution(BetterPlayerDataSource source) =>
      source.resolutions?.entries
          .where((entry) => entry.value == source.url)
          .firstOrNull
          ?.key;

  void _emitTerminalPlaybackError() {
    if (isClosed || _terminalErrorSent) return;
    _terminalErrorSent = true;
    videoController?.pause();
    WakelockPlus.disable();
    player.setEvent(const MediaEvent(state: MediaState.error));
    final generation = _playbackGeneration;
    void pauseAfterSetup() {
      if (!isClosed &&
          generation == _playbackGeneration &&
          _terminalErrorSent) {
        videoController?.pause();
      }
    }

    _controllerSetup?.then<void>(
      (_) => pauseAfterSetup(),
      onError: (_) => pauseAfterSetup(),
    );
  }

  void _requestSourceFailure() {
    if (_sourceFailurePending) return;
    _sourceFailurePending = true;
    final generation = _playbackGeneration;
    final sourceIndex = _playbackSourceIndex;
    if (_controllerSetupAttempt ==
        (generation: generation, sourceIndex: sourceIndex)) {
      return;
    }
    Future<void>(() => _handleSourceFailure(generation, sourceIndex));
  }

  bool _isCurrentAttempt(int generation, int sourceIndex) =>
      !isClosed &&
      generation == _playbackGeneration &&
      sourceIndex == _playbackSourceIndex;

  void _cancelSetup() {
    if (!_setupCancellation.isCompleted) {
      _setupCancellation.complete();
    }
  }

  Future<void> _handleSourceFailure(int generation, int sourceIndex) async {
    if (!_isCurrentAttempt(generation, sourceIndex) ||
        _playbackInitialized ||
        !_sourceFailurePending) {
      return;
    }
    _sourceFailurePending = false;
    final server = _playbackServer;
    if (server != null) {
      service.dashManifestResolver
          .invalidate(_playbackSources[sourceIndex].url, server);
    }
    if (_playbackSourceIndex + 1 >= _playbackSources.length) {
      _emitTerminalPlaybackError();
      return;
    }
    _playbackSourceIndex++;
    await _setupPlaybackSource();
  }

  Future<void> _setupPlaybackSource({bool seekAfterSetup = true}) async {
    if (isClosed) return;
    final generation = _playbackGeneration;
    final sourceIndex = _playbackSourceIndex;
    var source = _playbackSources[sourceIndex];
    final cancelled = _setupCancellation.future;
    final previousSetup = _controllerSetup;
    if (previousSetup != null) {
      try {
        await Future.any([previousSetup, cancelled]);
      } catch (_) {}
      if (!_isCurrentAttempt(generation, sourceIndex)) return;
    }

    final server = _playbackServer;
    final videoId = _playbackVideoId;
    if (source.videoFormat == BetterPlayerVideoFormat.dash &&
        server != null &&
        videoId != null) {
      final resolved = await Future.any([
        service.dashManifestResolver.resolve(source.url, videoId, server),
        cancelled.then<String?>((_) => null),
      ]);
      if (!_isCurrentAttempt(generation, sourceIndex)) return;
      if (resolved == null) {
        _sourceFailurePending = true;
        await _handleSourceFailure(generation, sourceIndex);
        return;
      }
      source = source.copyWith(url: resolved);
      _playbackSources[sourceIndex] = source;
    }

    _listenForPlaybackEvents(generation);
    final selectedTrack = _selectedResolution(source);
    if (selectedTrack != null) {
      emit(state.copyWith(selectedNonDashTrack: selectedTrack));
    }
    log.info(
        'Playing ${source.videoFormat} source from ${Uri.parse(source.url).host}');
    Object? setupError;
    var setup = Future<void>.value();
    try {
      setup = videoController?.setupDataSource(source) ?? Future<void>.value();
      _controllerSetup = setup;
      _controllerSetupAttempt =
          (generation: generation, sourceIndex: sourceIndex);
      await Future.any([setup, cancelled]);
    } catch (error) {
      setupError = error;
    } finally {
      if (identical(_controllerSetup, setup)) {
        _controllerSetup = null;
        _controllerSetupAttempt = null;
      }
    }

    if (!_isCurrentAttempt(generation, sourceIndex)) return;
    // An unseekable source cannot acknowledge a saved resume position, so
    // do not wait on it forever. Only clear on a known zero duration: a
    // still-unknown (null) duration must keep waiting for the initial seek.
    final nativeDuration =
        videoController?.videoPlayerController?.value.duration;
    if (nativeDuration != null && nativeDuration <= Duration.zero) {
      _waitingForInitialSeek = false;
    }
    if (setupError != null || _sourceFailurePending) {
      _sourceFailurePending = true;
      await _handleSourceFailure(generation, sourceIndex);
    } else {
      final pendingSeek = _pendingSeek;
      if (seekAfterSetup || pendingSeek != null) {
        await seek(pendingSeek ?? _playbackStartAt);
      }
    }
  }

  @override
  toggleDash() async {
    log.fine('toggle dash');
    final newState = state.copyWith();
    await player.saveProgress(position().inSeconds);
    await settings.toggleDash(!isUsingDash());
    emit(newState);
    playVideo(false);
  }

  @override
  switchVideo(Video video, {Duration? startAt}) {
    emit(state.copyWith(startAt: startAt, video: video));
    playVideo(false, startAt: startAt);
  }

  @override
  togglePlaying() {
    if (videoController != null) {
      final playing = videoController?.isPlaying() ?? false;
      _requestedPlaying = !playing;
      playing ? videoController?.pause() : videoController?.play();
      emit(state.copyWith());
    }
  }

  @override
  toggleControls(bool visible) {
    videoController?.setControlsEnabled(visible);
  }

  @override
  playVideo(bool offline, {Duration? startAt}) async {
    if (player.state.isAudio) {
      return;
    }
    _cancelSetup();
    _setupCancellation = Completer<void>();
    final generation = ++_playbackGeneration;
    if (_controllerSetup != null) {
      _controllerSetup = null;
      _controllerSetupAttempt = null;
      disposeControllers();
    }
    _playbackSourceIndex = 0;
    _playbackInitialized = false;
    _terminalErrorSent = false;
    _sourceFailurePending = false;
    _pendingSeek = null;
    _requestedPlaying = true;
    var newState = state.copyWith(startAt: startAt);
    _playbackServer = null;
    _playbackVideoId = null;
    if (newState.video != null || newState.offlineVideo != null) {
      final idedVideo = offline ? newState.offlineVideo! : newState.video!;
      newState = newState.copyWith(bufferPosition: Duration.zero);

      if (startAt == null && !offline) {
        startAt = db
            .getVideoPlaybackProgress(idedVideo.videoId)
            .resumePosition(durationSeconds: newState.video!.lengthSeconds);
        if (startAt == Duration.zero) startAt = null;
      }

      if (offline) {
        final videoPath = await newState.offlineVideo!.effectivePath;
        if (isClosed || generation != _playbackGeneration) return;

        _playbackSources = [
          BetterPlayerDataSource(
            BetterPlayerDataSourceType.file,
            videoPath,
            videoFormat: BetterPlayerVideoFormat.other,
            liveStream: false,
          )
        ];
      } else {
        final server = await db.getCurrentlySelectedServer();
        if (isClosed || generation != _playbackGeneration) return;
        _playbackServer = server;
        _playbackVideoId = newState.video!.videoId;
        final sources = _buildPlaybackDataSources(
          newState.video!,
          server,
          preferDash: isUsingDash(),
          useProxy: service.useProxy(),
          lastSubtitle: settings.state.rememberSubtitles
              ? settings.state.lastSubtitles
              : null,
        );
        if (sources.isEmpty) {
          _playbackSources = const [];
          _emitTerminalPlaybackError();
          return;
        }
        _playbackSources = sources;
        final selectedTrack = _selectedResolution(sources.first);
        if (selectedTrack != null) {
          newState = newState.copyWith(selectedNonDashTrack: selectedTrack);
        }
      }
      _playbackStartAt = startAt ?? Duration.zero;
      _waitingForInitialSeek = _playbackStartAt > Duration.zero;

      WakelockPlus.enable();

      final fillVideo = settings.state.fillFullscreen;

      final reusedController = videoController != null;
      if (!reusedController) {
        videoController = BetterPlayerController(BetterPlayerConfiguration(
            overlay: isTv
                ? TvPlayerControls(
                    focusNode: state.controlsFocusNode,
                    onEnterRecommendations: state.onEnterRecommendations)
                : PlayerControls(mediaPlayerCubit: this),
            deviceOrientationsOnFullScreen: [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
              DeviceOrientation.portraitDown,
              DeviceOrientation.portraitUp
            ],
            deviceOrientationsAfterFullScreen: [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
              DeviceOrientation.portraitDown,
              DeviceOrientation.portraitUp
            ],
            handleLifecycle: false,
            startAt: startAt,
            autoPlay: true,
            allowedScreenSleep: false,
            fit: fillVideo ? BoxFit.cover : BoxFit.contain,
            subtitlesConfiguration: BetterPlayerSubtitlesConfiguration(
                backgroundColor: settings.state.subtitlesBackground
                    ? Colors.black.withValues(alpha: 0.8)
                    : Colors.transparent,
                fontSize: settings.state.subtitleSize,
                outlineEnabled: true,
                outlineColor: Colors.black,
                outlineSize: 1),
            controlsConfiguration: const BetterPlayerControlsConfiguration(
                showControls: false
                // customControlsBuilder: (controller, onPlayerVisibilityChanged) => PlayerControls(mediaPlayerCubit: this),
                // customControlsBuilder: (controller, onPlayerVisibilityChanged) => const PlayerControls(),
                // enablePlayPause: false,
                // overflowModalColor: colors.surface,
                // overflowModalTextColor: overFlowTextColor,
                // overflowMenuIconsColor: overFlowTextColor,
                // overflowMenuCustomItems: [BetterPlayerOverflowMenuItem(useDash ? Icons.check_box_outlined : Icons.check_box_outline_blank, locals.useDash, toggleDash)])
                )));
        videoController!.setBetterPlayerGlobalKey(newState.key);
      }
      if (isClosed || generation != _playbackGeneration) return;
      emit(newState);
      await _setupPlaybackSource(seekAfterSetup: reusedController);
    }

    if (!isClosed && generation == _playbackGeneration && !_terminalErrorSent) {
      super.playVideo(offline);
    }
  }

  @override
  void switchToOfflineVideo(DownloadedVideo v) {
    // videoController?.exitFullScreen();
    // disposeControllers();
    emit(state.copyWith(offlineVideo: v));
    playVideo(true);
  }

  @override
  bool isPlaying() {
    return videoController?.isPlaying() ?? false;
  }

  @override
  void pause() {
    _requestedPlaying = false;
    videoController?.pause();
  }

  @override
  void play() {
    _requestedPlaying = true;
    videoController?.play();
  }

  @override
  Future<void> seek(Duration position) async {
    final controller = videoController;
    final generation = _playbackGeneration;
    final nativeDuration =
        controller?.videoPlayerController?.value.duration;
    if (nativeDuration == null) {
      // TV remote input can arrive before native source initialization. Apply
      // only the latest position once that source is ready.
      _pendingSeek = position;
      return;
    }
    if (nativeDuration <= Duration.zero) {
      // An unseekable source has no duration to seek into; drop the seek
      // instead of seeking into it.
      _pendingSeek = null;
      return;
    }
    _pendingSeek = null;
    await controller?.seekTo(position);
    if (isClosed ||
        generation != _playbackGeneration ||
        !identical(videoController, controller) ||
        _terminalErrorSent) {
      return;
    }
    // Native seek completion may restore the pre-seek playing value. A user
    // pause/play made while the seek was pending must take precedence.
    if (controller?.isPlaying() != _requestedPlaying) {
      if (_requestedPlaying) {
        await controller?.play();
      } else {
        await controller?.pause();
      }
    }
  }

  @override
  Duration? bufferedPosition() {
    return state.bufferPosition;
  }

  @override
  Duration position() {
    return videoController?.videoPlayerController?.value.position ??
        Duration.zero;
  }

  @override
  double? speed() {
    return videoController?.videoPlayerController?.value.speed ?? 1;
  }

  String _videoTrackToString(BetterPlayerAsmsTrack? track) {
    return '${track?.height}p - ${prettyBytes((track?.bitrate ?? 0).toDouble(), bits: true)}/s';
  }

  String _audioTrackToString(BetterPlayerAsmsAudioTrack? track) {
    return '${track?.label} ${track?.language != null ? '- ${track?.language}' : ''}';
  }

  String _subtitleToString(BetterPlayerSubtitlesSource? source) {
    return '${source?.name}';
  }

  @override
  List<String> getVideoTracks() {
    if (state.video != null) {
      if (videoController?.betterPlayerAsmsTracks.isNotEmpty ?? false) {
        return videoController?.betterPlayerAsmsTracks
                .map(_videoTrackToString)
                .toList() ??
            [];
      }
      for (final source in _playbackSources) {
        if (source.resolutions != null) {
          return source.resolutions!.keys.toList().reversed.toList();
        }
      }
    }
    // for offline video we don't offer video track selection
    return [];
  }

  @override
  int selectedVideoTrack() {
    if (state.video != null) {
      if (videoController?.betterPlayerAsmsTracks.isNotEmpty ?? false) {
        var tracks = getVideoTracks();
        var track = _videoTrackToString(videoController?.betterPlayerAsmsTrack);
        log.fine("Current track: $track");
        return tracks.indexOf(track);
      } else {
        var tracks = getVideoTracks();

        return tracks.indexOf(state.selectedNonDashTrack);
      }
    }
    // for offline video we don't offer video track selection
    return -1;
  }

  @override
  List<String> getAudioTracks() {
    if (state.video != null) {
      if (videoController?.betterPlayerAsmsAudioTracks?.isNotEmpty ?? false) {
        return videoController?.betterPlayerAsmsAudioTracks
                ?.map(_audioTrackToString)
                .toList() ??
            [];
      }
    }
    // for offline video we don't offer video track selection
    return [];
  }

  @override
  int selectedAudioTrack() {
    if (state.video != null) {
      if (settings.state.useDash) {
        var tracks = getAudioTracks();
        var track =
            _audioTrackToString(videoController?.betterPlayerAsmsAudioTrack);
        log.fine("Current audio track: $track");
        return tracks.indexOf(track);
      }
    }
    // for offline video we don't offer video track selection
    return -1;
  }

  @override
  List<String> getSubtitles() {
    if (state.video == null) return [];
    final sources = videoController?.betterPlayerSubtitlesSourceList ?? [];
    final captions = state.video!.captions;
    // Subtitle sources are built from video.captions in the same order,
    // so the picker can show the caption display labels (which mark
    // NekoCap tracks). Fall back to the player source names if the two
    // ever disagree in length.
    if (sources.length != captions.length) {
      return sources.map(_subtitleToString).toList();
    }
    return captions.map((caption) => caption.displayLabel).toList();
  }

  @override
  int selectedSubtitle() {
    final tracks = videoController?.betterPlayerSubtitlesSourceList;
    final current = videoController?.betterPlayerSubtitlesSource;
    if (tracks == null || current == null) return -1;
    // Match by object first: display labels may carry a NekoCap suffix
    // the player source name does not have.
    final byObject = tracks.indexOf(current);
    if (byObject >= 0) return byObject;
    // Fall back to matching the player source name against the raw
    // caption labels (display labels may carry a NekoCap suffix).
    final captions = state.video?.captions ?? [];
    for (var i = 0; i < captions.length; i++) {
      if (captions[i].label == current.name) return i;
    }
    return -1;
  }

  @override
  selectAudioTrack(int index) {
    var betterPlayerAsmsTrack =
        videoController?.betterPlayerAsmsAudioTracks?[index];
    log.fine("Selected audio track, ${betterPlayerAsmsTrack?.label}");
    if (betterPlayerAsmsTrack != null) {
      videoController?.setAudioTrack(betterPlayerAsmsTrack);
    }
  }

  @override
  selectSubtitle(int index) {
    final tracks = videoController?.betterPlayerSubtitlesSourceList;
    if (tracks == null || index < 0 || index >= tracks.length) return;
    var sub = tracks[index];
    videoController?.setupSubtitleSource(sub, sourceInitialize: true);
  }

  @override
  selectVideoTrack(int index) {
    var tracks = getVideoTracks();
    if (index < 0 || index >= tracks.length) return;

    if (videoController?.betterPlayerAsmsTracks.isNotEmpty ?? false) {
      var betterPlayerAsmsTrack =
          videoController?.betterPlayerAsmsTracks[index];
      if (betterPlayerAsmsTrack != null) {
        videoController?.setTrack(betterPlayerAsmsTrack);
      }
    } else {
      var track = tracks[index];
      var url = videoController?.betterPlayerDataSource?.resolutions?[track];
      if (url != null) {
        videoController?.setResolution(url);
        emit(state.copyWith(selectedNonDashTrack: track));
      } else {
        final sourceIndex = _playbackSources
            .indexWhere((source) => _selectedResolution(source) == track);
        if (sourceIndex >= 0) {
          final wasPlaying = isPlaying();
          final generation = _playbackGeneration;
          _playbackStartAt = position();
          _playbackSourceIndex = sourceIndex;
          _playbackInitialized = false;
          _terminalErrorSent = false;
          _sourceFailurePending = false;
          WakelockPlus.enable();
          _setupPlaybackSource().then((_) {
            if (!wasPlaying && !isClosed && generation == _playbackGeneration) {
              videoController?.pause();
            }
          });
        }
      }
    }
  }

  @override
  bool isMuted() {
    return videoController?.videoPlayerController?.value.volume == 0;
  }

  @override
  void toggleVolume(bool soundOn) {
    videoController?.setVolume(soundOn ? 1 : 0);
  }

  @override
  void setSpeed(double d) {
    videoController?.setSpeed(d);
  }

  @override
  double getSpeed() {
    return videoController?.videoPlayerController?.value.speed ?? 1;
  }

  @override
  bool hasDashToggle() {
    return state.video != null;
  }

  @override
  bool isUsingDash() {
    final format = videoController?.betterPlayerDataSource?.videoFormat;
    if (format == BetterPlayerVideoFormat.dash) return true;
    // A failed DASH source can leave progressive playback active even while
    // DASH remains the preference. Reflect that fallback so the toggle retries
    // adaptive playback instead of silently disabling it for later videos.
    if (format == BetterPlayerVideoFormat.other) return false;
    return settings.state.useDash;
  }

  @override
  Duration duration() {
    return videoController?.videoPlayerController?.value.duration ??
        const Duration(milliseconds: 1);
  }

  @override
  double getAspectRatio() {
    final size = videoController?.videoPlayerController?.value.size;
    if (size == null || size.isEmpty) return 16 / 9;
    final ratio = size.aspectRatio;
    return ratio.isFinite && ratio > 0 ? ratio : 16 / 9;
  }

  @override
  void onEnterFullScreen() {
    videoController?.setOverriddenAspectRatio(getAspectRatio());
  }

  @override
  void onExitFullScreen() {
    videoController?.setOverriddenAspectRatio(16 / 9);
  }
}

@freezed
sealed class VideoPlayerState extends MediaPlayerState with _$VideoPlayerState {
  const factory VideoPlayerState(
      {required ColorScheme colors,
      required Color overFlowTextColor,
      required GlobalKey key,
      Duration? startAt,
      @Default("") String selectedNonDashTrack,
      @Default(Duration.zero) Duration? bufferPosition,
      Video? video,
      DownloadedVideo? offlineVideo,
      bool? playNow,
      bool? disableControls,
      FocusNode? controlsFocusNode,
      VoidCallback? onEnterRecommendations}) = _VideoPlayerState;

  const VideoPlayerState._();
}
