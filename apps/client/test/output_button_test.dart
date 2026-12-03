import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/features/player/output_button.dart';
import 'package:hyperstream_client/app_theme.dart';
import 'package:hyperstream_client/widgets/glass_surface.dart';
import 'package:hyperstream_client/widgets/glass_overlays.dart';

void main() {
  testWidgets(
    'AirPlay unmounts under sheets and local overlays and returns after transitions',
    (tester) async {
      var created = 0;
      var disposed = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (call) async {
          if (call.method == 'create') created++;
          if (call.method == 'dispose') disposed++;
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      final obscured = ValueNotifier(false);
      addTearDown(obscured.dispose);
      late BuildContext playerContext;
      late BuildContext queueContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  builder: (context) {
                    playerContext = context;
                    return SizedBox(
                      height: 550,
                      child: Center(
                        child: ValueListenableBuilder<bool>(
                          valueListenable: obscured,
                          builder: (_, covered, _) =>
                              OutputButton(obscured: covered),
                        ),
                      ),
                    );
                  },
                ),
                child: const Text('Open player'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open player'));
      await tester.pumpAndSettle();
      final native = find.byType(UiKitView, skipOffstage: false);
      final placeholder = find.byKey(
        const ValueKey('covered-airplay-placeholder'),
      );
      expect(native, findsOneWidget);
      final slot = tester.getRect(native);
      expect(created, 1);

      unawaited(
        showGlassSheet<void>(
          context: playerContext,
          builder: (context) {
            queueContext = context;
            return const SizedBox(
              height: 400,
              child: Center(child: Text('Up next')),
            );
          },
        ),
      );
      await tester.pump();
      expect(native, findsNothing);
      await tester.pumpAndSettle();
      expect(
        disposed,
        1,
        reason: 'The native view must actually leave UIKit, not only become transparent.',
      );
      expect(
        tester.getRect(placeholder),
        slot,
        reason: 'Covered controls must not move the volume button.',
      );

      // Nested queue options must not cause the underlying AirPlay view to return.
      unawaited(
        showDialog<void>(
          context: queueContext,
          builder: (_) => const AlertDialog(content: Text('Queue options')),
        ),
      );
      await tester.pumpAndSettle();
      expect(native, findsNothing);
      Navigator.of(queueContext).pop();
      await tester.pumpAndSettle();
      expect(native, findsNothing);
      Navigator.of(queueContext).pop();
      await tester.pump(const Duration(milliseconds: 30));
      expect(
        native,
        findsNothing,
        reason: 'Wait for the translucent sheet to finish leaving.',
      );
      await tester.pumpAndSettle();
      expect(native, findsOneWidget);
      expect(created, 2);

      // The volume popover uses an OverlayEntry rather than another route.
      obscured.value = true;
      await tester.pumpAndSettle();
      expect(native, findsNothing);
      expect(disposed, 2);
      obscured.value = false;
      await tester.pumpAndSettle();
      expect(native, findsOneWidget);
      expect(created, 3);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'native output picker keeps its view when the player palette changes',
    (tester) async {
      final initialCreate = Completer<void>();
      final messenger = tester.binding.defaultBinaryMessenger;
      final created = <int, Object?>{};
      final disposed = <int>[];
      final updates = <int, List<MethodCall>>{};
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          final arguments = call.arguments as Map;
          final id = arguments['id'] as int;
          final bytes = arguments['params'] as Uint8List;
          created[id] = const StandardMessageCodec().decodeMessage(
            ByteData.sublistView(bytes),
          );
          final channel = MethodChannel('${arguments['viewType']}/$id');
          final calls = updates[id] = [];
          messenger.setMockMethodCallHandler(channel, (update) async {
            calls.add(update);
            return null;
          });
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
          if (created.length == 1) await initialCreate.future;
        }
        if (call.method == 'dispose') disposed.add(call.arguments as int);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      var taps = 0;
      final initialTheme = hyperstreamTheme(Brightness.dark);
      final themes = [
        initialTheme,
        initialTheme.copyWith(
          colorScheme: initialTheme.colorScheme.copyWith(
            onSurface: Colors.pink.shade100,
            primary: Colors.pink.shade400,
          ),
        ),
        initialTheme.copyWith(
          colorScheme: initialTheme.colorScheme.copyWith(
            onSurface: Colors.teal.shade100,
            primary: Colors.teal.shade400,
          ),
        ),
        hyperstreamTheme(Brightness.light),
      ];
      Map<String, Object> appearance(ThemeData theme) => {
        'dark': theme.brightness == Brightness.dark,
        'tint': theme.colorScheme.onSurface.toARGB32(),
        'activeTint': theme.colorScheme.primary.toARGB32(),
      };
      Future<void> showPicker(ThemeData theme, {bool obscured = false}) =>
          tester.pumpWidget(
            MaterialApp(
              theme: theme,
              themeAnimationDuration: Duration.zero,
              home: Scaffold(
                body: Center(
                  child: GlassSurface(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        OutputButton(obscured: obscured),
                        IconButton(
                          tooltip: 'Music volume',
                          onPressed: () => taps++,
                          icon: const Icon(Icons.volume_up),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
      await showPicker(themes[0]);
      final id = created.keys.single;
      expect(created[id], appearance(themes[0]));

      // Artwork can update several times while UIKit is creating the view.
      await showPicker(themes[1]);
      await showPicker(themes[2]);
      expect(created.keys, [id]);
      expect(disposed, isEmpty);
      expect(updates[id], isEmpty);
      initialCreate.complete();
      await tester.pumpAndSettle();
      expect(updates[id]!.single.method, 'update');
      expect(updates[id]!.single.arguments, appearance(themes[2]));

      await showPicker(themes[1]);
      await showPicker(themes[2]);
      await showPicker(themes[3]);
      expect(created.keys, [id]);
      expect(disposed, isEmpty);
      expect(updates[id]!.skip(1).map((call) => call.arguments), [
        appearance(themes[1]),
        appearance(themes[2]),
        appearance(themes[3]),
      ]);

      final native = find.byType(UiKitView);
      final volume = find.byTooltip('Music volume');
      expect(native, findsOneWidget);
      for (final control in [native, volume]) {
        expect(
          find.ancestor(of: control, matching: find.byType(BackdropFilter)),
          findsNothing,
        );
      }
      await tester.tap(volume);
      expect(taps, 1);

      await showPicker(themes[3], obscured: true);
      await tester.pumpAndSettle();
      expect(native, findsNothing);
      expect(disposed, [id]);
      await showPicker(themes[1], obscured: true);
      expect(created.keys, [id]);
      expect(updates[id], hasLength(4));
      await showPicker(themes[2]);
      await tester.pumpAndSettle();
      expect(native, findsOneWidget);
      expect(created, hasLength(2));
      final restoredId = created.keys.last;
      expect(created[restoredId], appearance(themes[2]));
      expect(updates[restoredId]!.single.arguments, appearance(themes[2]));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(disposed, orderedEquals(created.keys));
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'output selection waits for native success and reports disconnected devices',
    (tester) async {
      const channel = MethodChannel('dev.hyperstream/audio_outputs');
      var selected = '';
      var fail = false;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'getOutputs') {
          return [
            {'id': '', 'name': 'System default', 'selected': selected.isEmpty},
            {
              'id': 'headphones',
              'name': 'Headphones',
              'selected': selected == 'headphones',
            },
          ];
        }
        if (fail) {
          throw PlatformException(
            code: 'unavailable',
            message: 'private native details',
          );
        }
        selected = call.arguments as String;
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: AudioOutputsSheet())),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Headphones'));
      await tester.pumpAndSettle();
      expect(selected, 'headphones');
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'Headphones'))
            .selected,
        isTrue,
      );
      fail = true;
      await tester.tap(find.text('System default'));
      await tester.pumpAndSettle();
      expect(selected, 'headphones');
      expect(find.textContaining('may have disconnected'), findsOneWidget);
      expect(find.textContaining('private native details'), findsNothing);
    },
  );
}
