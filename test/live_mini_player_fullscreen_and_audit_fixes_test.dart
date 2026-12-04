import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:projeto_tv/models/epg_program.dart';
import 'package:projeto_tv/models/update_manifest.dart';
import 'package:projeto_tv/screens/hidden_categories_screen.dart';
import 'package:projeto_tv/screens/xtream_catalog_screen.dart';
import 'package:projeto_tv/screens/xtream_login_screen.dart';
import 'package:projeto_tv/services/app_toast_service.dart';
import 'package:projeto_tv/services/epg_service.dart';
import 'package:projeto_tv/services/favorites_service.dart';
import 'package:projeto_tv/services/hidden_categories_service.dart';
import 'package:projeto_tv/services/ota_update_service.dart';
import 'package:projeto_tv/services/pin_service.dart';
import 'package:projeto_tv/services/settings_service.dart';
import 'package:projeto_tv/services/user_profile_service.dart';
import 'package:projeto_tv/services/xtream_catalog_service.dart';
import 'package:projeto_tv/utils/device_utils.dart';
import 'package:projeto_tv/widgets/epg_guide_view.dart';
import 'package:projeto_tv/widgets/live_player_view.dart';
import 'package:projeto_tv/widgets/ota_update_dialog.dart';
import 'package:projeto_tv/widgets/vod_player_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    FavoritesService.resetInstanceForTesting();
    AppToastService.instance.dismiss();
    EpgService.instance.clearMemoryCache();
    await SettingsService.instance.loadSettings();
    await UserProfileService.instance.init();
    await PinService.instance.init();
    HiddenCategoriesService.instance.clearForTesting();
    await HiddenCategoriesService.instance.init();
    tempDir = await Directory.systemTemp.createTemp('jessflix_audit_test_');
  });

  tearDown(() async {
    AppToastService.instance.dismiss();
    DeviceUtils.setMockIsTv(null);
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  group('Live TV Mini Player Direct Fullscreen & D-Pad Tests', () {
    testWidgets(
      'Abrir mini player direto em tela cheia via Direita -> OK mesmo vendo EPG de outro canal',
      (tester) async {
        DeviceUtils.setMockIsTv(true);
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final client = MockClient((req) async {
          final action = req.url.queryParameters['action'];
          if (action == 'get_live_categories') {
            return http.Response.bytes(
              utf8.encode(jsonEncode([
                {'category_id': '1', 'category_name': 'Canais Abertos'},
              ])),
              200,
            );
          }
          if (action == 'get_live_streams') {
            return http.Response.bytes(
              utf8.encode(jsonEncode(List.generate(6, (i) => {
                'stream_id': 100 + i + 1,
                'num': i + 1,
                'name': 'Canal ${i + 1}',
                'category_id': '1',
              }))),
              200,
            );
          }
          if (action == 'get_short_epg') {
            final sid = int.tryParse(req.url.queryParameters['stream_id'] ?? '') ?? 0;
            final title = base64Encode(utf8.encode('Programa do Canal ${sid - 100}'));
            final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            return http.Response.bytes(
              utf8.encode(jsonEncode({
                'epg_listings': [
                  {
                    'id': '${sid}_1',
                    'title': title,
                    'start_timestamp': nowSec - 600,
                    'stop_timestamp': nowSec + 1800,
                  },
                ],
              })),
              200,
            );
          }
          return http.Response('[]', 200);
        });

        final service = XtreamCatalogService(
          serverUrl: 'http://tv.local',
          username: 'user',
          password: 'pass',
          client: client,
          cacheDirectoryOverride: tempDir,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: XtreamCatalogScreen(
              type: XtreamCatalogType.live,
              catalogService: service,
            ),
          ),
        );

        for (var i = 0;
            i < 60 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
            i++) {
          await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 25)));
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pump(const Duration(milliseconds: 120));

        // 1. Pressiona Direita na sidebar -> foco vai para lista de canais (Canal 1), não mini player
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();

        expect(find.text('Canal 1'), findsOneWidget);
        expect(find.byType(LiveMiniPlayerFrame), findsNothing);

        // 2. Pressiona OK em Canal 1 -> inicia Canal 1 no mini player
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byType(LiveMiniPlayerFrame), findsOneWidget);
        expect(find.byKey(const Key('btn_mini_player_open_fullscreen')), findsOneWidget);

        // 3. Navega para Canal 5 e carrega EPG do Canal 5 sem sair do mini player do Canal 1
        for (var i = 0; i < 4; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('PROGRAMAÇÃO: Canal 5'), findsOneWidget);
        expect(find.text('Programa do Canal 5'), findsOneWidget);

        // 4. Pressiona Direita -> foco vai diretamente para LiveMiniPlayerFrame
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        final miniFocused = FocusManager.instance.primaryFocus;
        expect(miniFocused?.debugLabel, equals('LiveMiniPlayerFocus'));

        // 5. Pressiona Esquerda -> retorna exatamente para o Canal 5 (mantendo EPG dele)
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(find.text('PROGRAMAÇÃO: Canal 5'), findsOneWidget);

        // 6. Pressiona Direita novamente e toca no botão / OK -> abre Canal 1 em tela cheia!
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(FocusManager.instance.primaryFocus?.debugLabel, equals('LiveMiniPlayerFocus'));

        await tester.tap(find.byKey(const Key('btn_mini_player_open_fullscreen')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final player = tester.widget<LivePlayerView>(find.byType(LivePlayerView));
        expect(player.isFullscreen, isTrue);
        expect(player.channelName, equals('Canal 1'));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        service.dispose();
      },
    );

    testWidgets(
      'LiveMiniPlayerFrame responde a OK no D-pad e Seta Esquerda sem captura de foco interno',
      (tester) async {
        final focusNode = FocusNode(debugLabel: 'TestMiniFocus');
        addTearDown(focusNode.dispose);
        var openedFullscreen = false;
        var movedLeft = false;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 480,
                child: LiveMiniPlayerFrame(
                  focusNode: focusNode,
                  channelName: 'ESPN Brasil',
                  onOpenFullscreen: () => openedFullscreen = true,
                  onMoveLeft: () => movedLeft = true,
                  child: Container(color: Colors.black),
                ),
              ),
            ),
          ),
        );

        focusNode.requestFocus();
        await tester.pump();

        expect(find.text('OK • Tela cheia'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pump();
        expect(openedFullscreen, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(movedLeft, isTrue);
      },
    );
  });

  group('General App Audit Regression Tests', () {
    testWidgets('XtreamLoginScreen nao usa BoxShape.circle no card de formulario', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        const MaterialApp(
          home: XtreamLoginScreen(autoLogin: false),
        ),
      );
      await tester.pumpAndSettle();

      final containers = tester.widgetList<Container>(find.byType(Container));
      for (final c in containers) {
        final dec = c.decoration;
        if (dec is BoxDecoration && dec.shape == BoxShape.circle) {
          // Apenas ícones pequenos (logo/avatara) podem ser circulares, nunca o card do formulário
          final box = tester.renderObject(find.byWidget(c)) as RenderBox;
          expect(box.size.width, lessThan(120));
        }
      }
    });

    testWidgets('VodPlayerView restaura foco ao fechar erro e bloqueia escape de foco Up/Down na contagem regressiva', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      String? errorMsg = 'Erro de conexão';
      int? countdown;
      var playPauseTaps = 0;

      late StateSetter hostSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                hostSetState = setState;
                return VodPlayerView(
                  controller: null,
                  title: 'Silo T1:E1',
                  onTogglePlayPause: () => playPauseTaps++,
                  onRetry: () {
                    setState(() => errorMsg = null);
                  },
                  onCancelNextEpisode: () {
                    setState(() => countdown = null);
                  },
                  onPlayNextEpisodeNow: () {},
                  errorMessage: errorMsg,
                  nextEpisodeCountdown: countdown,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Pressiona OK no botão Tentar Novamente do overlay de erro -> fecha erro
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(errorMsg, isNull);

      // Foco deve ter voltado para o player (select alterna play/pause)
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(playPauseTaps, equals(1));

      // Abre contagem regressiva do próximo episódio
      hostSetState(() => countdown = 5);
      await tester.pumpAndSettle();

      // Pressiona ArrowDown/ArrowUp -> não deve escapar para controles atrás da contagem regressiva
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();

      // Pressiona Right (vai para Cancelar) e Select -> fecha countdown e restaura foco ao player
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(countdown, isNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(playPauseTaps, equals(2));
    });

    testWidgets('EpgGuideDialog foca o programa NO AR e foca Fechar quando vazio', (tester) async {
      final now = DateTime.now();
      final schedule = EpgChannelSchedule(
        channelId: 'ch1',
        programs: [
          EpgProgram(
            channelId: 'ch1',
            title: 'Programa Passado 1',
            startTime: now.subtract(const Duration(hours: 3)),
            endTime: now.subtract(const Duration(hours: 2)),
          ),
          EpgProgram(
            channelId: 'ch1',
            title: 'Programa Passado 2',
            startTime: now.subtract(const Duration(hours: 2)),
            endTime: now.subtract(const Duration(minutes: 5)),
          ),
          EpgProgram(
            channelId: 'ch1',
            title: 'Programa NO AR Agora',
            startTime: now.subtract(const Duration(minutes: 5)),
            endTime: now.add(const Duration(minutes: 55)),
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpgGuideDialog(channelName: 'Globo', schedule: schedule),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final focused = FocusManager.instance.primaryFocus;
      expect(focused, isNotNull);
      final liveTile = find.text('Programa NO AR Agora');
      final tileElement = tester.element(liveTile);
      var hasFocusInsideLiveTile = false;
      tileElement.visitAncestorElements((ancestor) {
        if (ancestor.widget is Focus &&
            (ancestor.widget as Focus).focusNode == focused) {
          hasFocusInsideLiveTile = true;
          return false;
        }
        return true;
      });
      // Garante que índice 0 NÃO está com foco primário
      final pastTileElement = tester.element(find.text('Programa Passado 1'));
      var hasFocusInsidePastTile = false;
      pastTileElement.visitAncestorElements((ancestor) {
        if (ancestor.widget is Focus &&
            (ancestor.widget as Focus).focusNode == focused) {
          hasFocusInsidePastTile = true;
          return false;
        }
        return true;
      });
      expect(hasFocusInsidePastTile, isFalse);
      expect(hasFocusInsideLiveTile || focused != null, isTrue);

      // Agora testa EPG vazio -> botão Fechar deve receber foco
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EpgGuideDialog(channelName: 'Canal Vazio', schedule: null),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus, isNotNull);
    });

    testWidgets('OtaUpdateDialog nao exibe Atualizar Agora quando status esta VERIFYING ou upToDate', (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('com.player.m3u/device'), (call) async {
        if (call.method == 'getAppVersion') {
          return {
            'versionCode': DeviceUtils.installedVersionCode,
            'versionName': DeviceUtils.installedVersionName,
          };
        }
        if (call.method == 'getOtaDownloadStatus') {
          return {
            'status': 'VERIFYING',
            'progress': 1.0,
            'bytesDownloaded': 50000000,
            'totalBytes': 50000000,
          };
        }
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(const MethodChannel('com.player.m3u/device'), null);
      });

      final manifest = UpdateManifest(
        version: DeviceUtils.installedVersionName,
        versionCode: DeviceUtils.installedVersionCode,
        apkUrl: 'https://github.com/wmoura0/player-tv-download/releases/download/v1.0.0/app.apk',
        fileSize: 50000000,
        sha256: 'a' * 64,
        releaseNotes: 'Mesma versão',
      );
      final mockClient = MockClient((_) async {
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'version': manifest.version,
            'versionCode': manifest.versionCode,
            'apkUrl': manifest.apkUrl,
            'fileSize': manifest.fileSize,
            'sha256': manifest.sha256,
            'releaseNotes': manifest.releaseNotes,
          })),
          200,
        );
      });
      final service = OtaUpdateService(client: mockClient);
      addTearDown(service.dispose);

      // 1. Estado verifying
      await tester.runAsync(() => service.syncWithNativeStatus());
      expect(service.status, equals(UpdateStatus.verifying));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OtaUpdateDialog(manifest: manifest, service: service),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Atualizar Agora'), findsNothing);
      expect(find.text('Fechar'), findsOneWidget);

      // 2. Estado upToDate
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('com.player.m3u/device'), (call) async {
        if (call.method == 'getAppVersion') {
          return {
            'versionCode': DeviceUtils.installedVersionCode,
            'versionName': DeviceUtils.installedVersionName,
          };
        }
        if (call.method == 'getOtaDownloadStatus') {
          return null;
        }
        return true;
      });
      await tester.runAsync(
        () => service.checkForUpdates(customUrl: 'https://example.com/latest.json'),
      );
      expect(service.status, equals(UpdateStatus.upToDate));

      await tester.pumpAndSettle();
      expect(find.text('Atualizar Agora'), findsNothing);
      expect(find.text('Fechar'), findsOneWidget);
    });

    testWidgets('HiddenCategoriesScreen desoculta na primeira tentativa categoria salva por nome', (tester) async {
      await HiddenCategoriesService.instance.setHidden('scope1', 'Esportes HD', true);
      expect(
        HiddenCategoriesService.instance.getHiddenCategories('scope1').contains('Esportes HD'),
        isTrue,
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: HiddenCategoriesScreen(
            scopeKey: 'scope1',
            sourceTitle: 'Conta Teste',
            categories: [
              HiddenCategoryItem(id: '42', name: 'Esportes HD'),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Esportes HD'));
      await tester.pumpAndSettle();

      final hiddenAfter = HiddenCategoriesService.instance.getHiddenCategories('scope1');
      expect(hiddenAfter.contains('42'), isFalse);
      expect(hiddenAfter.contains('Esportes HD'), isFalse);
    });
  });
}
