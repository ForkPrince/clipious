import 'package:json_annotation/json_annotation.dart';

part 'caption.g.dart';

@JsonSerializable()
class Caption {
  String label;
  String? languageCode;
  String url;

  /// Where the track comes from: "youtube" (default) or "nekocap" on
  /// TwintStudio/invidious. Absent from the captions list on stock
  /// Invidious, which therefore parses as "youtube".
  @JsonKey(defaultValue: 'youtube')
  String source;

  /// Caption format: "vtt" (default) or "ass" for advanced tracks on
  /// TwintStudio/invidious. Absent from the captions list on stock
  /// Invidious, which therefore parses as "vtt".
  @JsonKey(defaultValue: 'vtt')
  String format;

  Caption(this.label, this.languageCode, this.url,
      {this.source = 'youtube', this.format = 'vtt'});

  /// True for community captions served by NekoCap on
  /// TwintStudio/invidious.
  bool get isNekoCap => source == 'nekocap';

  /// True for advanced (ASS) tracks served by TwintStudio/invidious.
  bool get isAdvanced => format == 'ass';

  /// Picker label. NekoCap tracks are marked as such when the server
  /// label does not already say so. The server does not expose a
  /// "verified" flag in the API captions list, so no verified marker
  /// is shown.
  String get displayLabel => isNekoCap && !label.contains('NekoCap')
      ? '$label (NekoCap)'
      : label;

  factory Caption.fromJson(Map<String, dynamic> json) =>
      _$CaptionFromJson(json);

  Map<String, dynamic> toJson() => _$CaptionToJson(this);
}
