import 'package:clipious/videos/models/caption.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Caption parsing (TwintStudio/invidious)', () {
    test('parses a NekoCap caption with source and format', () {
      final caption = Caption.fromJson({
        'label': 'English (NekoCap)',
        'languageCode': 'en',
        'source': 'nekocap',
        'format': 'vtt',
        'url': '/api/v1/captions/abc?label=English+(NekoCap)',
      });

      expect(caption.label, 'English (NekoCap)');
      expect(caption.languageCode, 'en');
      expect(caption.source, 'nekocap');
      expect(caption.format, 'vtt');
      expect(caption.isNekoCap, isTrue);
      expect(caption.isAdvanced, isFalse);
      // Label already says NekoCap: no suffix is added.
      expect(caption.displayLabel, 'English (NekoCap)');
    });

    test('parses an advanced (ASS) caption', () {
      final caption = Caption.fromJson({
        'label': '日本語',
        'languageCode': 'ja',
        'source': 'youtube',
        'format': 'ass',
        'url': '/api/v1/captions/abc?label=%E6%97%A5%E6%9C%AC%E8%AA%9E',
      });

      expect(caption.isNekoCap, isFalse);
      expect(caption.isAdvanced, isTrue);
      expect(caption.displayLabel, '日本語');
    });

    test('stock Invidious payloads default to youtube/vtt', () {
      final caption = Caption.fromJson({
        'label': 'English',
        'languageCode': 'en',
        'url': '/api/v1/captions/abc?label=English',
      });

      expect(caption.source, 'youtube');
      expect(caption.format, 'vtt');
      expect(caption.isNekoCap, isFalse);
      expect(caption.isAdvanced, isFalse);
      expect(caption.displayLabel, 'English');
    });

    test('marks a NekoCap track whose label does not say so', () {
      final caption = Caption.fromJson({
        'label': 'Thai',
        'languageCode': 'th',
        'source': 'nekocap',
        'format': 'vtt',
        'url': '/api/v1/captions/abc?label=Thai',
      });

      expect(caption.displayLabel, 'Thai (NekoCap)');
    });

    test('toJson round-trips source and format', () {
      final caption = Caption.fromJson({
        'label': 'English (NekoCap)',
        'languageCode': 'en',
        'source': 'nekocap',
        'format': 'vtt',
        'url': '/api/v1/captions/abc?label=English+(NekoCap)',
      });

      final json = caption.toJson();
      expect(json['source'], 'nekocap');
      expect(json['format'], 'vtt');
      expect(Caption.fromJson(json).source, 'nekocap');
    });
  });
}
