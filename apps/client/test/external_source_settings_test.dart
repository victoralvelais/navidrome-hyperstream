import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/features/settings/external_source_settings.dart';
import 'package:hyperstream_client/services/external_sources.dart';

void main() {
  testWidgets(
    'closing verification offers a masked paste field for the same source',
    (tester) async {
      final sources = _VerificationSources();
      sources.extensions = [
        MornyeExtension({
          'id': 'qobuz-web',
          'display_name': 'Qobuz',
          'version': '1.0.0',
          'download_url': 'https://example.test/package',
          'sha256': 'test',
          'audio': true,
          'installed': true,
          'enabled': true,
        }),
      ];
      sources.audioProvider = 'qobuz-web';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MornyeSourceSettings(sources: sources),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Verify'));
      await tester.pumpAndSettle();
      expect(find.text('Verify Qobuz'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        true,
      );
      await tester.enterText(find.byType(TextField), 'grant=gr_synthetic');
      await tester.tap(find.text('Complete verification'));
      await tester.pumpAndSettle();
      expect(sources.submission, ('qobuz-web', 'grant=gr_synthetic'));
      expect(
        find.textContaining('Qobuz verification completed'),
        findsOneWidget,
      );
      expect(find.byType(TextField), findsNothing);
      await tester.pumpWidget(const SizedBox());
      sources.dispose();
    },
  );
  for (final brightness in Brightness.values) {
    testWidgets(
      'extension settings fit a narrow phone with large text in $brightness',
      (tester) async {
        tester.view.physicalSize = const Size(320, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final settings = <String, String>{};
        final sources = MornyeSources(
          read: (key) async => settings[key],
          write: (key, value) async {
            settings[key] = value;
          },
        );
        sources.extensions = [
          for (final entry in [
            ('spotify-web', 'Spotify Web', false),
            ('tidal-web', 'Tidal', true),
            ('qobuz-web', 'Qobuz', true),
            ('soundcloud', 'SoundCloud', true),
          ])
            MornyeExtension({
              'id': entry.$1,
              'display_name': entry.$2,
              'audio': entry.$3,
              'configurable': entry.$1 != 'soundcloud',
              'version': '1.0.0',
              'download_url': 'https://example.test/package',
              'sha256': 'test',
              'installed': true,
              'enabled': true,
            }),
        ];
        sources.audioProvider = 'tidal-web';
        sources.verification.value = 'qobuz-web';
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 700),
                textScaler: TextScaler.linear(1.6),
              ),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: MornyeSourceSettings(sources: sources),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.text('Check for updates'), findsOneWidget);
        expect(find.textContaining('Installed 1.0.0'), findsNWidgets(4));
        expect(find.text('Spotify Web'), findsOneWidget);
        expect(find.text('Verify'), findsNWidgets(2));
        expect(find.text('Configure'), findsNWidgets(3));
        expect(
          find.textContaining('Public uploads, remixes and sets.'),
          findsOneWidget,
        );
        await tester.ensureVisible(find.text('Audio source for Spotify'));
        await tester.pump();
        await tester.ensureVisible(find.text('Preferred streaming quality'));
        await tester.tap(find.text('Auto').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lossless').last);
        await tester.pumpAndSettle();
        expect(sources.streamingQuality, StreamingQuality.lossless);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        sources.dispose();
      },
    );
  }
}

class _VerificationSources extends MornyeSources {
  (String, String)? submission;
  @override
  Future<bool> verify(String id) async => false;
  @override
  Future<void> pasteVerification(String id, String text) async {
    submission = (id, text);
  }
}
