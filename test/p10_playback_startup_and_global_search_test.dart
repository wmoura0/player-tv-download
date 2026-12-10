import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'package:projeto_tv/models/xtream_catalog.dart';
import 'package:projeto_tv/models/xtream_series_info.dart';
import 'package:projeto_tv/screens/series_detail_screen.dart';
import 'package:projeto_tv/screens/series_player_screen.dart';
import 'package:projeto_tv/screens/vod_detail_screen.dart';
import 'package:projeto_tv/screens/vod_player_screen.dart';
import 'package:projeto_tv/screens/xtream_catalog_screen.dart';
import 'package:projeto_tv/services/favorites_service.dart';
import 'package:projeto_tv/services/hidden_categories_service.dart';
import 'package:projeto_tv/services/pin_service.dart';
import 'package:projeto_tv/services/playback_metrics.dart';
import 'package:projeto_tv/services/playback_progress_service.dart';
import 'package:projeto_tv/services/player_diagnostics.dart';
import 'package:projeto_tv/services/settings_service.dart';
import 'package:projeto_tv/services/smart_source_resolver.dart';
import 'package:projeto_tv/services/user_profile_service.dart';
import 'package:projeto_tv/services/xtream_catalog_service.dart';
import 'package:projeto_tv/utils/device_utils.dart';

class _TestVideoPlatform extends VideoPlayerPlatform {
  @override
  Future<void> init() async {}

  @override
  Future<void> dispose(int textureId) async {}

  @override
  Future<int?> create(DataSource dataSource) async => 1;

  @override
  Future<void> setLooping(int textureId, bool looping) async {}

  @override
  Future<void> play(int textureId) async {}

  @override
  Future<void> pause(int textureId) async {}

  @override
  Future<void> setVolume(int textureId, double volume) async {}

  @override
  Future<void> seekTo(int textureId, Duration position) async {}

  @override
  Future<Duration> getPosition(int textureId) async => Duration.zero;

  @override
  Stream<VideoEvent> videoEventsFor(int textureId) => const Stream.empty();
}

class _ScriptedVideoController extends VideoPlayerController {
  final Future<void> Function()? onInitialize;
  int initializeCalls = 0;
  int playCalls = 0;
  int pauseCalls = 0;
  int disposeCalls = 0;
  final List<Duration> seekedPositions = [];
  bool _disposed = false;

  _ScriptedVideoController({
    required Uri uri,
    this.onInitialize,
  }) : super.networkUrl(uri);

  bool get isDisposed => _disposed;

  @override
  Future<void> initialize() async {
    initializeCalls++;
    if (onInitialize != null) {
      await onInitialize!();
    }
    if (_disposed) return;
    value = VideoPlayerValue(
      duration: const Duration(hours: 2),
      size: const Size(1920, 1080),
      position: Duration.zero,
      isInitialized: true,
      isPlaying: false,
      isBuffering: false,
    );
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (_disposed) return;
    seekedPositions.add(position);
    value = value.copyWith(position: position);
  }

  @override
  Future<void> play() async {
    if (_disposed) return;
    playCalls++;
    final nextPos = value.position > Duration.zero
        ? value.position + const Duration(seconds: 1)
        : const Duration(seconds: 2);
    value = value.copyWith(
      isPlaying: true,
      isBuffering: false,
      position: nextPos,
    );
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    pauseCalls++;
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    if (_disposed) return;
    _disposed = true;
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  VideoPlayerPlatform.instance = _TestVideoPlatform();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SmartSourceResolver.instance.clearCache();
    FavoritesService.instance.clearMemoryCache();
    await SettingsService.instance.loadSettings();
    await PinService.instance.init();
    await UserProfileService.instance.init();
    await HiddenCategoriesService.instance.init();
    DeviceUtils.setMockIsTv(true);
  });

  tearDown(() async {
    SmartSourceResolver.instance.clearCache();
    DeviceUtils.setMockIsTv(null);
  });

  group('P10 Parte 1 — Diagnóstico, Métricas e SmartSourceResolver', () {
    test('PlayerDiagnostics diferencia SocketTimeoutException e sinaliza falha transitória', () {
      final sockErr = PlayerDiagnostics.analyzeError(
        'androidx.media3.datasource.HttpDataSource\$HttpDataSourceException: java.net.SocketTimeoutException: Read timed out',
      );
      expect(sockErr.causeClass, equals('SocketTimeoutException'));
      expect(sockErr.isSocketTimeout, isTrue);
      expect(sockErr.isTimeoutError, isTrue);
      expect(sockErr.isTransientStartupError, isTrue);
      expect(sockErr.shortUiMessage, contains('Timeout'));

      final err404 = PlayerDiagnostics.analyzeError('ExoPlayer response code: 404');
      expect(err404.isTransientStartupError, isFalse);

      final metrics = PlaybackMetrics(
        mediaType: PlaybackMediaType.movie,
        title: 'Filme Teste',
      );
      metrics.markRequestStart();
      metrics.markConnectionAttempt(1);
      metrics.markConnectionAttempt(
        2,
        reason: 'Erro em http://srv.com/movie/u1/secretPass/99.mp4',
      );
      metrics.markPlayerInitialized();
      metrics.markFirstFrame();

      expect(metrics.connectionAttempts, equals(2));
      expect(metrics.lastFailureReason, isNot(contains('secretPass')));
      expect(metrics.hasFirstFrame, isTrue);
    });

    test('SmartSourceResolver rejeita HTTP 200 text/html, expõe getCachedVodSource e não baixa catálogo all em timeout puro', () async {
      var allVodRequests = 0;
      final catalogClient = MockClient((req) async {
        final action = req.url.queryParameters['action'];
        if (action == 'get_vod_info') {
          return http.Response(
            jsonEncode({
              'movie_data': {
                'stream_id': 777,
                'name': 'Filme HTML',
                'container_extension': 'mp4',
              },
            }),
            200,
          );
        }
        if (action == 'get_vod_streams' && !req.url.queryParameters.containsKey('category_id')) {
          allVodRequests++;
          return http.Response('[]', 200);
        }
        return http.Response('[]', 200);
      });

      final service = XtreamCatalogService(
        serverUrl: 'http://mock.tv:8080',
        username: 'u',
        password: 'p',
        client: catalogClient,
      );

      final movie = XtreamVodStream(
        streamId: 777,
        name: 'Filme HTML',
        categoryId: '10',
        containerExtension: 'mp4',
      );

      // 1) Resposta 200 text/html no .mp4 deve ser rejeitada; .mkv video/x-matroska é aceito e cacheado
      final probeClient = MockClient.streaming((req, _) async {
        final path = req.url.path.toLowerCase();
        if (path.endsWith('.mp4')) {
          return http.StreamedResponse(
            Stream.value(utf8.encode('<html>Cloudflare Error</html>')),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }
        if (path.endsWith('.mkv')) {
          return http.StreamedResponse(
            Stream.value([0x1a, 0x45, 0xdf, 0xa3]),
            206,
            contentLength: 4,
            headers: {'content-type': 'video/x-matroska'},
          );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final okResult = await SmartSourceResolver.instance.resolveBestVodSource(
        catalogService: service,
        movie: movie,
        probeClient: probeClient,
        perProbeTimeout: const Duration(seconds: 2),
      );
      expect(okResult.isSuccess, isTrue);
      expect(okResult.workingUrl, endsWith('.mkv'));
      expect(
        SmartSourceResolver.instance.getCachedVodSource(777, catalogService: service),
        equals(okResult.workingUrl),
      );

      // 2) Se todas as sondagens falharem apenas por timeout/rede, NÃO baixa catálogo 'all'
      SmartSourceResolver.instance.clearCache();
      final timeoutClient = MockClient.streaming((req, _) async {
        throw TimeoutException('socket timeout');
      });
      final timeoutResult = await SmartSourceResolver.instance.resolveBestVodSource(
        catalogService: service,
        movie: movie,
        probeClient: timeoutClient,
        perProbeTimeout: const Duration(milliseconds: 50),
      );
      expect(timeoutResult.isSuccess, isFalse);
      expect(allVodRequests, equals(0));
      service.dispose();
    });
  });

  group('P10 Parte 1 — Retry Automático, Retomada e Ciclo de Vida nos Players', () {
    testWidgets('VodPlayerScreen: 1ª tentativa falha com SocketTimeoutException -> retry automático reproduz preservando initialPosition', (tester) async {
      final createdControllers = <_ScriptedVideoController>[];
      const resumeAt = Duration(minutes: 12, seconds: 30);

      final movie = XtreamVodStream(
        streamId: 501,
        name: 'Filme Cold Start',
        categoryId: '10',
        containerExtension: 'mp4',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: VodPlayerScreen(
            movie: movie,
            streamUrls: const ['http://mock.tv:8080/movie/u/p/501.mp4'],
            accountKey: 'acc_test',
            initialPosition: resumeAt,
            retryBackoffOverride: const Duration(milliseconds: 10),
            controllerFactory: (uri, headers) {
              final attempt = createdControllers.length + 1;
              final ctrl = _ScriptedVideoController(
                uri: uri,
                onInitialize: () async {
                  if (attempt == 1) {
                    throw Exception('java.net.SocketTimeoutException: Read timed out');
                  }
                },
              );
              createdControllers.add(ctrl);
              return ctrl;
            },
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      // Retry silencioso executou 2 tentativas na mesma URL e reproduziu sem ação do usuário
      expect(createdControllers.length, equals(2));
      expect(createdControllers[0].isDisposed, isTrue);
      expect(createdControllers[0].disposeCalls, equals(1));
      expect(createdControllers[1].isDisposed, isFalse);
      expect(createdControllers[1].playCalls, equals(1));
      expect(createdControllers[1].seekedPositions, contains(resumeAt));
      expect(find.text('Falha na reprodução'), findsNothing);

      // Desmonta tela e confirma limpeza sem vazamento
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(createdControllers[1].isDisposed, isTrue);
    });

    testWidgets('SeriesPlayerScreen: 1ª tentativa falha com TimeoutException -> retry automático reproduz episódio preservando initialPosition', (tester) async {
      final createdControllers = <_ScriptedVideoController>[];
      const resumeAt = Duration(minutes: 8, seconds: 15);

      final service = XtreamCatalogService(
        serverUrl: 'http://mock.tv:8080',
        username: 'u',
        password: 'p',
        client: MockClient((_) async => http.Response('{}', 200)),
      );

      const ep1 = XtreamSeriesEpisode(
        id: 9001,
        episodeNum: 1,
        seasonNumber: 1,
        title: 'Piloto',
        containerExtension: 'mp4',
      );
      final series = XtreamSeriesItem(
        seriesId: 90,
        name: 'Série Teste',
        categoryId: '20',
      );
      final info = XtreamSeriesInfo(
        name: 'Série Teste',
        seasons: const [XtreamSeriesSeason(seasonNumber: 1, name: 'T1', episodeCount: 1)],
        episodesBySeason: const {1: [ep1]},
      );

      await tester.pumpWidget(
        MaterialApp(
          home: SeriesPlayerScreen(
            series: series,
            seriesInfo: info,
            initialEpisode: ep1,
            catalogService: service,
            accountKey: 'acc_test',
            initialPosition: resumeAt,
            seriesInfoIsFresh: true,
            retryBackoffOverride: const Duration(milliseconds: 10),
            controllerFactory: (uri, headers) {
              final attempt = createdControllers.length + 1;
              final ctrl = _ScriptedVideoController(
                uri: uri,
                onInitialize: () async {
                  if (attempt == 1) {
                    throw TimeoutException('Connection timed out');
                  }
                },
              );
              createdControllers.add(ctrl);
              return ctrl;
            },
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      expect(createdControllers.length, equals(2));
      expect(createdControllers[0].isDisposed, isTrue);
      expect(createdControllers[1].isDisposed, isFalse);
      expect(createdControllers[1].playCalls, equals(1));
      expect(createdControllers[1].seekedPositions, contains(resumeAt));
      expect(find.text('Falha na reprodução'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(createdControllers[1].isDisposed, isTrue);
      service.dispose();
    });

    testWidgets('Falha persistente exibe erro com botão Tentar novamente focado e OK recupera reprodução', (tester) async {
      final createdControllers = <_ScriptedVideoController>[];
      var shouldFail = true;

      final movie = XtreamVodStream(
        streamId: 502,
        name: 'Filme Erro Persistente',
        categoryId: '10',
        containerExtension: 'mp4',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: VodPlayerScreen(
            movie: movie,
            streamUrls: const ['http://mock.tv:8080/movie/u/p/502.mp4'],
            accountKey: 'acc_test',
            retryBackoffOverride: const Duration(milliseconds: 10),
            controllerFactory: (uri, headers) {
              final ctrl = _ScriptedVideoController(
                uri: uri,
                onInitialize: () async {
                  if (shouldFail) {
                    throw Exception('java.net.SocketTimeoutException: connect timed out');
                  }
                },
              );
              createdControllers.add(ctrl);
              return ctrl;
            },
          ),
        ),
      );

      // Esgota tentativa inicial + 2 retries automáticos
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      expect(createdControllers.length, equals(3));
      expect(find.text('Falha na reprodução'), findsOneWidget);
      expect(find.text('Tentar novamente'), findsOneWidget);

      // Todos os controllers com erro foram descartados
      for (final c in createdControllers) {
        expect(c.isDisposed, isTrue);
      }

      // Agora servidor volta; pressionar OK (Select/Enter) no botão focado dispara retry e reproduz
      shouldFail = false;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      expect(createdControllers.length, equals(4));
      expect(createdControllers.last.playCalls, equals(1));
      expect(find.text('Falha na reprodução'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(createdControllers.last.isDisposed, isTrue);
    });

    testWidgets('Dispose durante initialize/retry não causa setState após dispose nem vaza controller', (tester) async {
      final initCompleter = Completer<void>();
      final createdControllers = <_ScriptedVideoController>[];

      final movie = XtreamVodStream(
        streamId: 503,
        name: 'Filme Dispose Mid Init',
        categoryId: '10',
        containerExtension: 'mp4',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: VodPlayerScreen(
            movie: movie,
            streamUrls: const ['http://mock.tv:8080/movie/u/p/503.mp4'],
            accountKey: 'acc_test',
            retryBackoffOverride: const Duration(milliseconds: 10),
            controllerFactory: (uri, headers) {
              final ctrl = _ScriptedVideoController(
                uri: uri,
                onInitialize: () => initCompleter.future,
              );
              createdControllers.add(ctrl);
              return ctrl;
            },
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 20));
      expect(createdControllers.length, equals(1));

      // Sai da tela enquanto initialize() ainda está pendente
      await tester.pumpWidget(const SizedBox.shrink());
      initCompleter.complete();
      await tester.pump(const Duration(milliseconds: 50));

      expect(tester.takeException(), isNull);
      expect(createdControllers.first.isDisposed, isTrue);
      expect(createdControllers.first.playCalls, equals(0));
    });

    testWidgets('VodDetailScreen e SeriesDetailScreen carregam progresso local imediatamente sem travar no sync em nuvem', (tester) async {
      const accountKey = 'http://mock.tv:8080::u';
      final progressService = PlaybackProgressService();
      await progressService.saveProgress(
        accountKey: accountKey,
        streamId: 88,
        position: const Duration(minutes: 15),
        duration: const Duration(hours: 1, minutes: 30),
      );

      final infoCompleter = Completer<http.Response>();
      final client = MockClient((req) async {
        final action = req.url.queryParameters['action'];
        if (action == 'get_vod_info') {
          return infoCompleter.future;
        }
        if (action == 'get_series_info') {
          return http.Response(
            jsonEncode({
              'info': {'name': 'Série Rápida'},
              'episodes': {
                '1': [
                  {
                    'id': '901',
                    'episode_num': 1,
                    'title': 'Episódio 1',
                    'container_extension': 'mp4',
                  },
                ],
              },
            }),
            200,
          );
        }
        return http.Response('{}', 200);
      });

      final service = XtreamCatalogService(
        serverUrl: 'http://mock.tv:8080',
        username: 'u',
        password: 'p',
        client: client,
      );

      // 1) VodDetailScreen mostra progresso local ("Continuar") mesmo antes de get_vod_info responder
      await tester.pumpWidget(
        MaterialApp(
          home: VodDetailScreen(
            movie: XtreamVodStream(
              streamId: 88,
              name: 'Filme Local Rápido',
              categoryId: '10',
              containerExtension: 'mp4',
            ),
            catalogService: service,
            accountKey: accountKey,
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('Continuar'), findsOneWidget);

      infoCompleter.complete(http.Response('{}', 200));
      await tester.pump(const Duration(milliseconds: 50));

      // 2) SeriesDetailScreen exibe episódios imediatamente sem bloquear 3s no sync em nuvem
      await tester.pumpWidget(
        MaterialApp(
          home: SeriesDetailScreen(
            series: XtreamSeriesItem(
              seriesId: 70,
              name: 'Série Rápida',
              categoryId: '20',
            ),
            catalogService: service,
            accountKey: accountKey,
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Episódio 1'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      service.dispose();
    });
  });

  group('P10 Parte 2 — Pesquisa Global nas Abas Filmes e Séries', () {
    test('XtreamCatalogService.fetchVodStreams(all) deduplica requisições concorrentes e respeita clearCache', () async {
      var httpCount = 0;
      final responseCompleter = Completer<http.Response>();
      final client = MockClient((req) async {
        httpCount++;
        return responseCompleter.future;
      });

      final service = XtreamCatalogService(
        serverUrl: 'http://mock.tv:8080',
        username: 'u',
        password: 'p',
        client: client,
      );

      final f1 = service.fetchVodStreams(categoryId: 'all');
      final f2 = service.fetchVodStreams(categoryId: 'all');
      await Future<void>.delayed(Duration.zero);
      expect(httpCount, equals(1));

      responseCompleter.complete(
        http.Response(
          jsonEncode([
            {'stream_id': 1, 'name': 'Filme A', 'category_id': '10'},
            {'stream_id': 2, 'name': 'Filme B', 'category_id': '20'},
          ]),
          200,
        ),
      );

      final results = await Future.wait([f1, f2]);
      expect(results[0].length, equals(2));
      expect(results[1].length, equals(2));
      expect(httpCount, equals(1));

      // clearCache incrementa geração e limpa o cache em memória
      service.clearCache();
      expect(service.cachedAllVodStreams, isNull);
      service.dispose();
    });

    testWidgets('Aba Filmes: busca global encontra filme de outra categoria, bloqueia adulto/oculto, preserva categoria e funciona via D-pad', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var allVodFetchCount = 0;
      final client = MockClient((req) async {
        final action = req.url.queryParameters['action'];
        final catId = req.url.queryParameters['category_id'];
        if (action == 'get_vod_categories') {
          return http.Response(
            jsonEncode([
              {'category_id': '10', 'category_name': 'Ação'},
              {'category_id': '20', 'category_name': 'Comédia'},
              {'category_id': '30', 'category_name': 'Oculta VIP'},
              {'category_id': '99', 'category_name': 'Adulto +18'},
            ]),
            200,
          );
        }
        if (action == 'get_vod_streams' && catId == '10') {
          return http.Response(
            jsonEncode([
              {'stream_id': 101, 'name': 'Missão Impossível', 'category_id': '10', 'container_extension': 'mp4'},
            ]),
            200,
          );
        }
        if (action == 'get_vod_streams' && catId == '20') {
          return http.Response(
            jsonEncode([
              {'stream_id': 201, 'name': 'A Grande Comédia', 'category_id': '20', 'container_extension': 'mp4'},
            ]),
            200,
          );
        }
        if (action == 'get_vod_streams' && catId == null) {
          allVodFetchCount++;
          return http.Response(
            jsonEncode([
              {'stream_id': 101, 'name': 'Missão Impossível', 'category_id': '10', 'container_extension': 'mp4'},
              {'stream_id': 201, 'name': 'A Grande Comédia', 'category_id': '20', 'container_extension': 'mp4'},
              {'stream_id': 202, 'name': 'Homem-Aranha: Sem Volta', 'category_id': '20', 'container_extension': 'mp4'},
              {'stream_id': 301, 'name': 'Comédia Secreta Oculta', 'category_id': '30', 'container_extension': 'mp4'},
              {'stream_id': 991, 'name': 'Comédia Proibida Adulta', 'category_id': '99', 'container_extension': 'mp4'},
            ]),
            200,
          );
        }
        if (action == 'get_vod_info') {
          return http.Response(jsonEncode({'movie_data': {'stream_id': 202, 'name': 'Homem-Aranha: Sem Volta', 'container_extension': 'mp4'}}), 200);
        }
        return http.Response('[]', 200);
      });

      final service = XtreamCatalogService(
        serverUrl: 'http://mock.tv:8080',
        username: 'u',
        password: 'p',
        client: client,
      );

      final accountKey = PlaybackProgressService.buildAccountKey(
        service.serverUrl,
        service.username,
      );
      await HiddenCategoriesService.instance.setHidden(accountKey, '30', true);

      await tester.pumpWidget(
        MaterialApp(
          home: XtreamCatalogScreen(
            type: XtreamCatalogType.movies,
            catalogService: service,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Abertura seleciona 'Ação' (categoria segura) e NÃO baixa catálogo 'all'
      expect(allVodFetchCount, equals(0));
      expect(find.text('Missão Impossível'), findsOneWidget);
      expect(find.text('Homem-Aranha: Sem Volta'), findsNothing);
      expect(find.text('Buscar em todos os filmes...'), findsOneWidget);

      // Busca filme de outra categoria ignorando hífen/pontuação e acento ("homem aranha")
      await tester.enterText(find.byType(TextField), 'homem aranha');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();

      expect(allVodFetchCount, equals(1));
      expect(find.text('Homem-Aranha: Sem Volta'), findsOneWidget);
      expect(find.byKey(const Key('catalog_global_search_header')), findsOneWidget);
      expect(find.text('Resultados da busca em todos os filmes (1)'), findsOneWidget);

      // Busca por "comedia" encontra item da categoria 20 mas NÃO vaza adulto (99) nem oculto (30)
      await tester.enterText(find.byType(TextField), 'comedia');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();

      expect(find.text('A Grande Comédia'), findsOneWidget);
      expect(find.text('Comédia Secreta Oculta'), findsNothing);
      expect(find.text('Comédia Proibida Adulta'), findsNothing);

      // Busca sem resultado exibe mensagem clara (sem instrução enganosa de selecionar "Todas")
      await tester.enterText(find.byType(TextField), 'xyz_nao_existe');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('Nenhum resultado para "xyz_nao_existe"'), findsOneWidget);
      expect(find.textContaining('selecione a categoria "Todas"'), findsNothing);

      // Limpar busca via Voltar (system Back / PopScope) restaura a categoria original ("Ação") e devolve foco à sidebar
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Missão Impossível'), findsOneWidget);
      expect(find.text('A Grande Comédia'), findsNothing);

      // Fluxo D-pad puro: seleciona categoria Comédia (foco + OK), entra na grade com Direita, abre detalhe com OK e volta
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('A Grande Comédia'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.byType(VodDetailScreen), findsOneWidget);

      // Volta do detalhe via botão Voltar do controle preservando a categoria Comédia
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(XtreamCatalogScreen), findsOneWidget);
      expect(find.text('A Grande Comédia'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      service.dispose();
    });

    testWidgets('Aba Séries: busca global encontra série de outra categoria, bloqueia adulto sem PIN e não mistura tipos', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final client = MockClient((req) async {
        final action = req.url.queryParameters['action'];
        final catId = req.url.queryParameters['category_id'];
        if (action == 'get_series_categories') {
          return http.Response(
            jsonEncode([
              {'category_id': '10', 'category_name': 'Lançamentos'},
              {'category_id': '20', 'category_name': 'Drama'},
              {'category_id': '99', 'category_name': 'XXX Adulto'},
            ]),
            200,
          );
        }
        if (action == 'get_series' && catId == '10') {
          return http.Response(
            jsonEncode([
              {'series_id': 11, 'name': 'Nova Série 2026', 'category_id': '10'},
            ]),
            200,
          );
        }
        if (action == 'get_series' && catId == null) {
          return http.Response(
            jsonEncode([
              {'series_id': 11, 'name': 'Nova Série 2026', 'category_id': '10'},
              {'series_id': 22, 'name': 'Diários de um Vampiro', 'category_id': '20'},
              {'series_id': 99, 'name': 'Vampiro Adulto Proibido', 'category_id': '99'},
            ]),
            200,
          );
        }
        return http.Response('[]', 200);
      });

      final service = XtreamCatalogService(
        serverUrl: 'http://mock.tv:8080',
        username: 'u',
        password: 'p',
        client: client,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: XtreamCatalogScreen(
            type: XtreamCatalogType.series,
            catalogService: service,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Nova Série 2026'), findsOneWidget);
      expect(find.text('Buscar em todas as séries...'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'vampiro');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();

      expect(find.text('Diários de um Vampiro'), findsOneWidget);
      expect(find.text('Vampiro Adulto Proibido'), findsNothing);
      expect(find.text('Resultados da busca em todas as séries (1)'), findsOneWidget);

      // Limpar busca restaura categoria Lançamentos
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      expect(find.text('Nova Série 2026'), findsOneWidget);
      expect(find.text('Diários de um Vampiro'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      service.dispose();
    });
  });
}
