import 'package:clipious/settings/models/db/server.dart';
import 'package:clipious/utils/invidious_image.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const server = Server(url: 'https://instance.example');

  test('Google avatar hosts use the instance image proxy', () {
    for (final url in [
      'https://yt3.googleusercontent.com/a%2Fb=s176-c-k-c0x00ffffff-no-rj',
      'https://yt3.ggpht.com/a%2Fb=s176-c-k-c0x00ffffff-no-rj',
      '//yt3.ggpht.com/a%2Fb=s176-c-k-c0x00ffffff-no-rj',
      'http://YT3.GOOGLEUSERCONTENT.COM/a%2Fb=s176-c-k-c0x00ffffff-no-rj',
    ]) {
      expect(invidiousImageUrl(url, server),
          'https://instance.example/ggpht/a%2Fb=s176-c-k-c0x00ffffff-no-rj',
          reason: url);
    }
  });

  test('thumbnail paths match Invidious routes and preserve query encoding',
      () {
    const paths = {
      '/vi/video-id/maxresdefault.jpg?x=a%2Fb&x=c':
          '/vi/video-id/maxresdefault.jpg?x=a%2Fb&x=c',
      '/vi_webp/video-id/hqdefault.webp': '/vi/video-id/hqdefault.jpg',
      '/s_p/id/image.jpg': '/s_p/id/image.jpg',
      '/pl_c/id/image.jpg': '/pl_c/id/image.jpg',
      '/tvfilm_banner/id/image.jpg': '/tvfilm_banner/id/image.jpg',
    };
    for (final host in ['i.ytimg.com', 'i1.ytimg.com', 'i9.ytimg.com']) {
      for (final entry in paths.entries) {
        expect(invidiousImageUrl('https://$host${entry.key}', server),
            '${server.url}${entry.value}');
      }
    }
  });

  test('comment GIF paths use the instance /ytimg proxy', () {
    const gifPath =
        '/c_exp/UgxCWLozQOezZao-19d4AaABAg/IMafAXACgPDdI_webp_animated_original_aspect_ratio.webp?sqp=CIGmtNcGGOCoAQ==&rs=AOn4CLD6Fr7uz48Vrso5SgKGuaCHZ0-4Zw';
    for (final host in ['i.ytimg.com', 'i1.ytimg.com', 'i9.ytimg.com']) {
      expect(invidiousImageUrl('https://$host$gifPath', server),
          'https://instance.example/ytimg$gifPath');
    }
  });

  test(
      'relative and proxied images remain on the instance without double proxy',
      () {
    for (final url in [
      '/ggpht/avatar=s88',
      'ggpht/avatar=s88',
      'https://instance.example/ggpht/avatar=s88',
      '//instance.example/ggpht/avatar=s88',
    ]) {
      final resolved = invidiousImageUrl(url, server);
      expect(resolved, 'https://instance.example/ggpht/avatar=s88');
      expect(invidiousImageUrl(resolved!, server), resolved);
    }
  });

  test('server path prefixes and ports survive trailing slashes', () {
    for (final base in [
      'http://localhost:8080/invidious',
      'http://localhost:8080/invidious/',
    ]) {
      for (final image in [
        '/ggpht/avatar=s88?x=a%2Fb',
        'https://yt3.ggpht.com/avatar=s88?x=a%2Fb',
      ]) {
        expect(invidiousImageUrl(image, Server(url: base)),
            'http://localhost:8080/invidious/ggpht/avatar=s88?x=a%2Fb');
      }
    }
  });

  test('alternate Invidious image routes stay on the selected origin', () {
    const selected = Server(url: 'http://selected.example:8080/invidious');
    for (final path in [
      '/vi/M7lc1UVf-VE/mqdefault.jpg',
      '/ggpht/avatar=s88',
      '/sb/i1/video/L2/M0.jpg',
      '/s_p/id/image.jpg',
      '/pl_c/id/image.jpg',
      '/tvfilm_banner/id/image.jpg',
    ]) {
      for (final origin in [
        'https://other-instance.example',
        '//cdn.example'
      ]) {
        expect(invidiousImageUrl('$origin$path?sig=a%2Fb', selected),
            '${selected.url}$path?sig=a%2Fb');
      }
    }
    expect(
        invidiousImageUrl(
            'https://other-instance.example/vi_webp/video/default.webp',
            selected),
        '${selected.url}/vi/video/default.jpg');
    // A recognised route rebases even from a lookalike host.
    expect(
        invidiousImageUrl(
            'https://i.ytimg.com.evil.example/vi/id/default.jpg', server),
        'https://instance.example/vi/id/default.jpg');
  });

  test('DeArrow retains its explicit independent thumbnail endpoint', () {
    const url = 'https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=id';
    expect(invidiousImageUrl(url, server), url);
  });

  test('unsupported third-origin metadata artwork is omitted', () {
    for (final url in [
      'https://yt3.ggpht.com.evil.example/avatar',
      'https://lh3.googleusercontent.com.evil.example/avatar',
      'https://evil.example/yt3.googleusercontent.com/avatar',
      'https://other-instance.example/prefix/ggpht/avatar',
      'https://other-instance.example/login',
      'https://i.ytimg.com.evil.example/c_exp/id/file.webp',
      'https://i.ytimg.com/other/path.jpg',
      'file:///offline/thumbnail.jpg',
      'http://[invalid',
    ]) {
      expect(invidiousImageUrl(url, server), isNull, reason: url);
    }
    expect(invidiousImageUrl('//cdn.example/image.jpg', server), isNull);
    expect(invidiousImageUrl('', server), '');
  });

  test('invalid or official-YouTube server URLs resolve no image', () {
    for (final base in [
      'https://user@instance.example',
      'https://instance.example?x=1',
      'https://instance.example#frag',
      'ftp://instance.example',
      'https://www.youtube.com',
      'https://i.ytimg.com',
      'http://[invalid',
      '',
    ]) {
      expect(
          invidiousImageUrl('https://yt3.ggpht.com/avatar', Server(url: base)),
          isNull,
          reason: base);
    }
  });

  test('headers are scoped to the resolved origin', () {
    const authenticated = Server(
      url: 'https://instance.example',
      customHeaders: {'Authorization': 'Basic test'},
    );
    final proxied = invidiousImageUrl(
        'https://yt3.googleusercontent.com/avatar', authenticated);
    expect(authenticated.headersForUrl(proxied!), authenticated.customHeaders);
    final external = invidiousImageUrl(
        'https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=id',
        authenticated);
    expect(authenticated.headersForUrl(external!), isNull);
  });
}
