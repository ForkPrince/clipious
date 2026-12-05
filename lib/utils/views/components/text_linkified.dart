import 'package:auto_route/auto_route.dart';
import 'package:clipious/videos/models/video.dart';
import 'package:flutter/material.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:clipious/player/states/player.dart';
import 'package:clipious/router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../globals.dart';
import '../../models/timestamp_linkifier.dart';

class TextLinkified extends StatefulWidget {
  final String text;
  final Video? video;
  final PlayerCubit player;

  const TextLinkified(
      {super.key, required this.text, this.video, required this.player});

  @override
  State<TextLinkified> createState() => _TextLinkifiedState();

  void openLink(BuildContext context, LinkableElement link) {
    if (link is UrlElement) {
      var uri = Uri.parse(link.url);
      if (youtubeHosts.contains(uri.host)) {
        if (uri.pathSegments.length == 1 &&
            uri.pathSegments.contains("watch") &&
            uri.queryParameters.containsKey('v')) {
          String videoId = uri.queryParameters['v']!;
          AutoRouter.of(context).push(VideoRoute(videoId: videoId));
        }
        if (uri.host == 'youtu.be' && uri.pathSegments.length == 1) {
          String videoId = uri.pathSegments[0];

          AutoRouter.of(context).push(VideoRoute(videoId: videoId));
        }
      } else {
        launchUrl(Uri.parse(link.url), mode: LaunchMode.externalApplication);
      }
    } else if (link is TimestampElement) {
      var split = link.url.split(':');
      if (split.length >= 2 && split.length <= 3) {
        bool hours = split.length == 3;
        Duration position = Duration(
            hours: hours ? int.parse(split[0]) : 0,
            minutes: int.parse(split[hours ? 1 : 0]),
            seconds: int.parse(split[hours ? 2 : 1]));
        var videoPlaying = (player.state.isPlaying) &&
            player.state.currentlyPlaying?.videoId == video?.videoId;
        if (videoPlaying) {
          player.seek(position);
        } else if (video != null) {
          player.playVideo([video!], startAt: position);
        }
      }
    }
  }
}

class _TextLinkifiedState extends State<TextLinkified> {
  SelectableLinkify? _text;

  @override
  void didUpdateWidget(TextLinkified oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text != oldWidget.text) _text = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _text = null;
  }

  @override
  Widget build(BuildContext context) {
    var colorScheme = Theme.of(context).colorScheme;
    // Linkify creates new gesture recognizers on every build. Rebuilding the
    // same paragraph would replace SelectableText's controller and erase an
    // active selection when the surrounding player updates.
    return _text ??= SelectableLinkify(
      text: widget.text,
      contextMenuBuilder: (context, editableTextState) =>
          AdaptiveTextSelectionToolbar.editableText(
              editableTextState: editableTextState),
      linkStyle: TextStyle(
          color: colorScheme.primary, decoration: TextDecoration.none),
      onOpen: (link) => widget.openLink(context, link),
      options: const LinkifyOptions(humanize: true, removeWww: true),
      linkifiers: const [UrlLinkifier(), TimestampLinkifier()],
    );
  }
}
