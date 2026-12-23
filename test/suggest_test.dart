import 'package:sentry_dart_plugin/src/config_keys.dart';
import 'package:sentry_dart_plugin/src/utils/suggest.dart';
import 'package:test/test.dart';

void main() {
  group('jaro', () {
    test('matches the reference values', () {
      expect(jaro('', ''), 1);
      expect(jaro('abc', ''), 0);
      expect(jaro('abc', 'xyz'), 0);
      // Textbook examples of Jaro similarity.
      expect(jaro('MARTHA', 'MARHTA'), closeTo(0.944, 0.001));
      expect(jaro('DIXON', 'DICKSONX'), closeTo(0.767, 0.001));
      expect(jaro('JELLYFISH', 'SMELLYFISH'), closeTo(0.896, 0.001));
    });

    test('is symmetric', () {
      expect(jaro('upload_sourcemaps', 'upload_source_maps'),
          jaro('upload_source_maps', 'upload_sourcemaps'));
    });
  });

  group('suggest', () {
    const cases = {
      'upload_sourcemaps': 'upload_source_maps',
      'upload_debug_symbol': 'upload_debug_symbols',
      'auth_tokn': 'auth_token',
      'prject': 'project',
      'finalise_release': 'finalize_release',
      'uploadSourceMaps': 'upload_source_maps',
      'upload-source-maps': 'upload_source_maps',
      'LOG_LEVEL': 'log_level',
      'web.build.path': 'web_build_path',
    };
    cases.forEach((input, expected) {
      test('$input -> $expected', () {
        expect(suggest(input, configKeys), expected);
      });
    });

    test('returns null when nothing is similar', () {
      expect(suggest('foo', configKeys), isNull);
      expect(suggest('xyz', ['org', 'url']), isNull);
      expect(suggest('', configKeys), isNull);
    });

    test('does not confuse short keys', () {
      expect(suggest('org', ['url']), isNull);
      expect(suggest('url', ['org']), isNull);
    });

    test('suggests flags', () {
      const flags = ['--help', '--version', '--sentry-define'];
      expect(suggest('--sentry-defines', flags), '--sentry-define');
      expect(suggest('--sentry_define', flags), '--sentry-define');
      expect(suggest('--verison', flags), '--version');
      expect(suggest('--hepl', flags), '--help');
    });

    test('breaks ties by candidate order', () {
      expect(suggest('abcdx', ['abcdy', 'abcdz']), 'abcdy');
      expect(suggest('abcdx', ['abcdz', 'abcdy']), 'abcdz');
    });
  });
}
