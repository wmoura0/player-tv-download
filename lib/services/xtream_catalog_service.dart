import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import '../models/xtream_catalog.dart';
import '../models/xtream_series_info.dart';
import '../models/xtream_vod_info.dart';
import 'player_diagnostics.dart';
import 'series_identity_verifier.dart';
import 'url_sanitizer.dart';
import 'xtream_auth_service.dart';

class XtreamCatalogException implements Exception {
  final String message;
  final int? statusCode;

  const XtreamCatalogException(this.message, {this.statusCode});

  @override
  String toString() => message;
}

/// Resultado diagnóstico detalhado de uma consulta `get_series_info`.
class SeriesInfoFetchResult {
  final XtreamSeriesInfo? info;
  final SeriesInfoErrorCategory category;
  final DiagnosticClassification classification;
  final SeriesIdentityConsistency identityConsistency;
  final int? httpStatus;
  final int elapsedMs;
  final bool fromCache;
  final String? userMessage;
  final String? technicalSummary;

  const SeriesInfoFetchResult({
    this.info,
    required this.category,
    required this.classification,
    this.identityConsistency = SeriesIdentityConsistency.notApplicable,
    this.httpStatus,
    this.elapsedMs = 0,
    this.fromCache = false,
    this.userMessage,
    this.technicalSummary,
  });

  bool get isSuccess =>
      info != null &&
      !info!.isOrphanedOrStub &&
      category == SeriesInfoErrorCategory.none &&
      identityConsistency != SeriesIdentityConsistency.mismatch;

  bool get hasUsableEpisodes =>
      info != null && info!.seasons.isNotEmpty && info!.totalEpisodeCount > 0;
}

/// Serviço responsável por consultar os catálogos reais da API Xtream Codes
/// (Categorias e listagens de TV ao vivo, Filmes e Séries) com cache em memória
/// e decodificação em segundo plano (Isolate.run).
class XtreamCatalogService extends ChangeNotifier {
  static const int _maxSeriesInfoMemoryEntries = 25;
  static const int _maxVodInfoMemoryEntries = 50;

  final String serverUrl;
  final String username;
  final String password;
  final http.Client _client;
  final bool _ownsClient;

  int _cacheGeneration = 0;
  final Map<String, Future<List<XtreamVodStream>>> _inFlightVodFetches = {};
  final Map<String, Future<List<XtreamSeriesItem>>> _inFlightSeriesFetches = {};
  final Map<String, Future<SeriesInfoFetchResult>> _inFlightSeriesInfoFetches = {};

  // Cache em memória durante a sessão
  List<XtreamCategory>? _liveCategoriesCache;
  List<XtreamCategory>? _vodCategoriesCache;
  List<XtreamCategory>? _seriesCategoriesCache;

  final Map<String, List<XtreamLiveStream>> _liveStreamsCache = {};
  final Map<String, List<XtreamVodStream>> _vodStreamsCache = {};
  final Map<String, List<XtreamSeriesItem>> _seriesCache = {};
  final Map<int, XtreamVodInfo> _vodInfoCache = {};
  final Map<int, XtreamSeriesInfo> _seriesInfoCache = {};

  bool _isPreloading = false;
  bool get isPreloading => _isPreloading;

  // Getters para validação e testes do estado do cache
  bool get hasLiveCategoriesCache => _liveCategoriesCache != null;
  bool get hasVodCategoriesCache => _vodCategoriesCache != null;
  bool get hasSeriesCategoriesCache => _seriesCategoriesCache != null;
  bool get hasVodInfoCache => _vodInfoCache.isNotEmpty;
  bool get hasSeriesInfoCache => _seriesInfoCache.isNotEmpty;
  int get liveStreamsCacheCount => _liveStreamsCache.length;
  int get vodStreamsCacheCount => _vodStreamsCache.length;
  int get seriesStreamsCacheCount => _seriesCache.length;
  int get vodInfoCacheCount => _vodInfoCache.length;
  int get seriesInfoCacheCount => _seriesInfoCache.length;
  String get accountCacheKey => _accountCachePrefix;

  int? get totalLiveCount => _liveStreamsCache['all']?.length;
  int? get totalVodCount => _vodStreamsCache['all']?.length;
  int? get totalSeriesCount => _seriesCache['all']?.length;

  List<XtreamLiveStream>? get cachedAllLiveStreams => _liveStreamsCache['all'];
  List<XtreamVodStream>? get cachedAllVodStreams => _vodStreamsCache['all'];
  List<XtreamSeriesItem>? get cachedAllSeries => _seriesCache['all'];

  int? getCategoryLiveCount(String catId) {
    if (catId == 'all') return totalLiveCount;
    return _liveStreamsCache['all']?.where((s) => s.categoryId == catId).length;
  }

  int? getCategoryVodCount(String catId) {
    if (catId == 'all') return totalVodCount;
    return _vodStreamsCache['all']?.where((s) => s.categoryId == catId).length;
  }

  int? getCategorySeriesCount(String catId) {
    if (catId == 'all') return totalSeriesCount;
    return _seriesCache['all']?.where((s) => s.categoryId == catId).length;
  }

  final Directory? cacheDirectoryOverride;

  XtreamCatalogService({
    required this.serverUrl,
    required this.username,
    required this.password,
    http.Client? client,
    this.cacheDirectoryOverride,
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null;

  @override
  void dispose() {
    _cacheGeneration++;
    _inFlightVodFetches.clear();
    _inFlightSeriesFetches.clear();
    _inFlightSeriesInfoFetches.clear();
    if (_ownsClient) {
      _client.close();
    }
    super.dispose();
  }

  /// Prefixo seguro de cache derivado do servidor e usuário (sem expor senhas em plain text)
  String get _accountCachePrefix {
    final cleanServer = XtreamAuthService.normalizeServerUrl(serverUrl).toLowerCase();
    final cleanUser = username.trim().toLowerCase();
    final combined = '$cleanServer::$cleanUser';
    final hash = combined.codeUnits.fold<int>(0, (prev, elem) => ((prev << 5) - prev + elem) & 0x7FFFFFFF);
    return 'catalog_${hash.toRadixString(16)}';
  }

  Future<Directory?> _getCacheDirectory() async {
    if (cacheDirectoryOverride != null) return cacheDirectoryOverride;
    if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
    try {
      return await getApplicationDocumentsDirectory();
    } catch (_) {
      return null;
    }
  }

  Future<File?> _getCacheFile(String suffix) async {
    final dir = await _getCacheDirectory();
    if (dir == null) return null;
    return File('${dir.path}/${_accountCachePrefix}_$suffix.json');
  }

  Future<void> _writeDiskCache(String suffix, List<dynamic> jsonList) async {
    try {
      final file = await _getCacheFile(suffix);
      if (file == null) return;
      final jsonStr = jsonList.length > 50
          ? await Isolate.run(() => jsonEncode(jsonList))
          : jsonEncode(jsonList);
      await file.writeAsString(jsonStr);
      await _updateMetadataLastUpdated();
    } catch (e) {
      debugPrint('[CACHE] Falha ao gravar cache em disco ($suffix): $e');
    }
  }

  Future<List<dynamic>?> _readDiskCache(String suffix, {Duration? maxAge}) async {
    try {
      final file = await _getCacheFile(suffix);
      if (file == null || !await file.exists()) return null;
      if (maxAge != null) {
        final lastMod = await file.lastModified();
        if (DateTime.now().difference(lastMod) > maxAge) {
          debugPrint('[CACHE] Cache em disco expirado ($suffix): mais de ${maxAge.inHours}h.');
          return null;
        }
      }
      final content = await file.readAsString();
      if (content.isEmpty) return null;
      final decoded = content.length > 20 * 1024
          ? await Isolate.run(() => jsonDecode(content))
          : jsonDecode(content);
      if (decoded is List) return decoded;
      return null;
    } catch (e) {
      debugPrint('[CACHE] Falha ao ler cache em disco ($suffix): $e');
      return null;
    }
  }

  Future<void> _writeDiskCacheMap(String suffix, Map<String, dynamic> data) async {
    try {
      final file = await _getCacheFile(suffix);
      if (file == null) return;
      final jsonStr = jsonEncode(data);
      await file.writeAsString(jsonStr);
    } catch (e) {
      debugPrint('[CACHE] Falha ao gravar cache map em disco ($suffix): $e');
    }
  }

  Future<Map<String, dynamic>?> _readDiskCacheMap(String suffix, {Duration? maxAge}) async {
    try {
      final file = await _getCacheFile(suffix);
      if (file == null || !await file.exists()) return null;
      if (maxAge != null) {
        final lastMod = await file.lastModified();
        if (DateTime.now().difference(lastMod) > maxAge) {
          return null;
        }
      }
      final content = await file.readAsString();
      if (content.isEmpty) return null;
      final decoded = content.length > 20 * 1024
          ? await Isolate.run(() => jsonDecode(content))
          : jsonDecode(content);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (e) {
      debugPrint('[CACHE] Falha ao ler cache map em disco ($suffix): $e');
      return null;
    }
  }

  void _enforceMemoryLimit<T>(Map<String, List<T>> cache, {int maxEntries = 20}) {
    if (cache.length > maxEntries) {
      final keyToRemove = cache.keys.firstWhere((k) => k != 'all', orElse: () => cache.keys.first);
      cache.remove(keyToRemove);
      debugPrint('[CACHE] [MEM] Removida chave "$keyToRemove" da memória para manter limite de $maxEntries.');
    }
  }

  void _putBoundedIntMap<V>(
    Map<int, V> cache,
    int key,
    V value, {
    required int maxEntries,
  }) {
    // Reinsere no fim para manter ordem aproximada de uso recente (LRU).
    cache.remove(key);
    cache[key] = value;
    while (cache.length > maxEntries) {
      cache.remove(cache.keys.first);
    }
  }

  Future<void> _pruneDiskCache(String categoryPrefix, {int maxFiles = 30}) async {
    try {
      final dir = await _getCacheDirectory();
      if (dir == null || !await dir.exists()) return;
      final fullPrefix = '${_accountCachePrefix}_$categoryPrefix';
      final files = <File>[];
      await for (final entity in dir.list()) {
        if (entity is File) {
          final filename = entity.uri.pathSegments.last;
          if (filename.startsWith(fullPrefix) && filename.endsWith('.json')) {
            files.add(entity);
          }
        }
      }
      if (files.length > maxFiles) {
        files.sort((a, b) {
          try {
            final aStat = a.lastModifiedSync();
            final bStat = b.lastModifiedSync();
            return aStat.compareTo(bStat);
          } catch (_) {
            return 0;
          }
        });
        final toDeleteCount = files.length - maxFiles;
        for (int i = 0; i < toDeleteCount; i++) {
          try {
            await files[i].delete();
          } catch (_) {}
        }
        debugPrint('[CACHE] [DISK] Removidos $toDeleteCount arquivos antigos de cache com prefixo "$categoryPrefix".');
      }
    } catch (_) {}
  }

  /// Retorna canais ao vivo em cache de memória (síncrono)
  List<XtreamLiveStream>? getCachedLiveStreamsSync(String categoryId) {
    if (_liveStreamsCache.containsKey(categoryId)) {
      return _liveStreamsCache[categoryId];
    }
    if (_liveStreamsCache.containsKey('all') && categoryId != 'all') {
      final all = _liveStreamsCache['all']!;
      final filtered = all.where((s) => s.categoryId == categoryId).toList();
      _liveStreamsCache[categoryId] = filtered;
      _enforceMemoryLimit(_liveStreamsCache);
      return filtered;
    }
    return null;
  }

  /// Retorna filmes em cache de memória (síncrono)
  List<XtreamVodStream>? getCachedVodStreamsSync(String categoryId) {
    return _vodStreamsCache[categoryId];
  }

  /// Retorna a união deduplicada (por [streamId]) de todos os filmes atualmente em cache de memória.
  /// Não realiza nenhuma chamada de rede.
  List<XtreamVodStream> getAllCachedVodUnionSync() {
    if (_vodStreamsCache.containsKey('all')) {
      return List<XtreamVodStream>.unmodifiable(_vodStreamsCache['all']!);
    }
    final byId = <int, XtreamVodStream>{};
    for (final list in _vodStreamsCache.values) {
      for (final item in list) {
        if (item.streamId > 0) {
          byId.putIfAbsent(item.streamId, () => item);
        }
      }
    }
    return byId.values.toList(growable: false);
  }

  /// Retorna séries em cache de memória (síncrono)
  List<XtreamSeriesItem>? getCachedSeriesSync(String categoryId) {
    return _seriesCache[categoryId];
  }

  /// Retorna a união deduplicada (por [seriesId]) de todas as séries atualmente em cache de memória.
  /// Não realiza nenhuma chamada de rede.
  List<XtreamSeriesItem> getAllCachedSeriesUnionSync() {
    if (_seriesCache.containsKey('all')) {
      return List<XtreamSeriesItem>.unmodifiable(_seriesCache['all']!);
    }
    final byId = <int, XtreamSeriesItem>{};
    for (final list in _seriesCache.values) {
      for (final item in list) {
        if (item.seriesId > 0) {
          byId.putIfAbsent(item.seriesId, () => item);
        }
      }
    }
    return byId.values.toList(growable: false);
  }

  /// Localiza um item de série pelo [seriesId] em qualquer categoria já carregada em memória.
  XtreamSeriesItem? findCachedSeriesByIdSync(int seriesId) {
    if (seriesId <= 0) return null;
    for (final list in _seriesCache.values) {
      for (final item in list) {
        if (item.seriesId == seriesId) return item;
      }
    }
    return null;
  }

  /// Busca itens em cache local (memória primeiro, depois disco) sem ir à rede
  Future<List<dynamic>?> getLocalItems({
    required String type,
    required String categoryId,
  }) async {
    final gen = _cacheGeneration;
    final cacheKey = (categoryId.isEmpty) ? 'all' : categoryId;
    if (type == 'movies') {
      if (_vodStreamsCache.containsKey(cacheKey)) return _vodStreamsCache[cacheKey];
      final disk = cacheKey == 'all'
          ? await _readDiskCache('vod_streams_all')
          : await _readDiskCache('vod_cat_$cacheKey');
      if (disk != null && disk.isNotEmpty) {
        final movies = disk
            .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
            .toList();
        if (gen == _cacheGeneration) {
          _vodStreamsCache[cacheKey] = movies;
          _enforceMemoryLimit(_vodStreamsCache);
        }
        return movies;
      }
    } else if (type == 'series') {
      if (_seriesCache.containsKey(cacheKey)) return _seriesCache[cacheKey];
      final disk = cacheKey == 'all'
          ? await _readDiskCache('series_all')
          : await _readDiskCache('series_cat_$cacheKey');
      if (disk != null && disk.isNotEmpty) {
        final series = disk
            .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
            .toList();
        if (gen == _cacheGeneration) {
          _seriesCache[cacheKey] = series;
          _enforceMemoryLimit(_seriesCache);
        }
        return series;
      }
    } else if (type == 'live') {
      if (_liveStreamsCache.containsKey(cacheKey)) return _liveStreamsCache[cacheKey];
      final disk = cacheKey == 'all'
          ? await _readDiskCache('live_streams_all')
          : null;
      if (disk != null && disk.isNotEmpty) {
        final streams = disk
            .map((item) => XtreamLiveStream.fromJson(item as Map<String, dynamic>))
            .toList();
        if (gen == _cacheGeneration) {
          _liveStreamsCache[cacheKey] = streams;
          _enforceMemoryLimit(_liveStreamsCache);
        }
        return streams;
      }
    }
    return null;
  }

  Future<void> _updateMetadataLastUpdated() async {
    try {
      final file = await _getCacheFile('meta');
      if (file == null) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      await file.writeAsString(jsonEncode({'last_updated': now}));
    } catch (_) {}
  }

  /// Retorna a data/hora da última sincronização bem-sucedida do catálogo com o servidor
  Future<DateTime?> getLastUpdated() async {
    try {
      final file = await _getCacheFile('meta');
      if (file == null || !await file.exists()) return null;
      final content = await file.readAsString();
      final decoded = jsonDecode(content);
      if (decoded is Map && decoded.containsKey('last_updated')) {
        final ms = decoded['last_updated'] as int?;
        if (ms != null) return DateTime.fromMillisecondsSinceEpoch(ms);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Formata a data/hora da última atualização para exibição amigável
  static String formatLastUpdated(DateTime? dateTime) {
    if (dateTime == null) return 'Nunca atualizado';
    final day = dateTime.day.toString().padLeft(2, '0');
    final month = dateTime.month.toString().padLeft(2, '0');
    final year = dateTime.year.toString();
    final hour = dateTime.hour.toString().padLeft(2, '0');
    final minute = dateTime.minute.toString().padLeft(2, '0');
    return '$day/$month/$year às $hour:$minute';
  }

  /// Invalida o cache em memória e disco dos detalhes de uma série específica.
  Future<void> invalidateSeriesInfoCache(int seriesId) async {
    _seriesInfoCache.remove(seriesId);
    _inFlightSeriesInfoFetches.removeWhere((key, _) => key.startsWith('$seriesId|'));
    try {
      final file = await _getCacheFile('series_info_$seriesId');
      if (file != null && await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// Limpa o cache da sessão em memória.
  void clearCache() {
    _cacheGeneration++;
    _inFlightVodFetches.clear();
    _inFlightSeriesFetches.clear();
    _inFlightSeriesInfoFetches.clear();
    _liveCategoriesCache = null;
    _vodCategoriesCache = null;
    _seriesCategoriesCache = null;
    _liveStreamsCache.clear();
    _vodStreamsCache.clear();
    _seriesCache.clear();
    _vodInfoCache.clear();
    _seriesInfoCache.clear();
    debugPrint('[PERF] Cache do XtreamCatalogService completamente limpo.');
    notifyListeners();
  }

  /// Limpa também os arquivos de cache persistidos em disco para esta conta.
  Future<void> clearDiskCache() async {
    clearCache();
    final suffixes = [
      'live_cats',
      'live_streams_all',
      'vod_cats',
      'vod_streams_all',
      'series_cats',
      'series_all',
      'recent_movies',
      'recent_series',
      'meta',
    ];
    for (final s in suffixes) {
      try {
        final file = await _getCacheFile(s);
        if (file != null && await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
    try {
      final dir = await _getCacheDirectory();
      if (dir != null && await dir.exists()) {
        final prefix = '${_accountCachePrefix}_';
        await for (final entity in dir.list()) {
          if (entity is File) {
            final name = entity.uri.pathSegments.last;
            if (name.startsWith(prefix) && name.endsWith('.json')) {
              try {
                await entity.delete();
              } catch (_) {}
            }
          }
        }
      }
    } catch (_) {}
  }

  /// Executa atualização completa e inteligente de todos os catálogos (TV, Filmes, Séries).
  /// Se a conexão falhar, mantém o cache existente intacto sem deixar telas vazias.
  Future<void> refreshAllCatalogs() async {
    debugPrint('[CACHE] Iniciando atualização completa inteligente do catálogo...');
    await fetchLiveCategories(forceRefresh: true);
    await fetchLiveStreams(categoryId: 'all', forceRefresh: true);
    await fetchVodCategories(forceRefresh: true);
    await fetchVodStreams(categoryId: 'all', forceRefresh: true);
    await fetchSeriesCategories(forceRefresh: true);
    await fetchSeries(categoryId: 'all', forceRefresh: true);
    await _updateMetadataLastUpdated();
    debugPrint('[CACHE] Atualização completa concluída com sucesso.');
    notifyListeners();
  }

  /// Verifica se já existem dados em cache (memória) para um determinado tipo de catálogo
  bool hasLoadedCacheFor(String typeKey) {
    if (typeKey == 'live') return _liveStreamsCache.containsKey('all') && _liveStreamsCache['all']!.isNotEmpty;
    if (typeKey == 'movies') return _vodStreamsCache.containsKey('all') && _vodStreamsCache['all']!.isNotEmpty;
    if (typeKey == 'series') return _seriesCache.containsKey('all') && _seriesCache['all']!.isNotEmpty;
    return false;
  }

  /// Pré-carrega catálogos em segundo plano de forma inteligente:
  /// 1. Se já houver categorias em disco, carrega-as de forma instantânea para a memória sem rede.
  /// 2. Se não houver categorias locais, busca de forma leve e rápida as categorias no servidor.
  /// 3. NÃO baixa streams completos de Filmes e Séries na inicialização para evitar OOM crash
  ///    e travamento da CPU na Fire TV.
  Future<void> preloadCatalogsInBackground() async {
    if (_isPreloading) return;
    _isPreloading = true;
    try {
      // 1. Tenta carregar categorias do disco primeiro (sem rede)
      if (_liveCategoriesCache == null) {
        final diskCats = await _readDiskCache('live_cats');
        if (diskCats != null && diskCats.isNotEmpty) {
          _liveCategoriesCache = diskCats
              .map((i) => XtreamCategory.fromJson(i as Map<String, dynamic>))
              .toList();
        }
      }
      if (_vodCategoriesCache == null) {
        final diskVodCats = await _readDiskCache('vod_cats');
        if (diskVodCats != null && diskVodCats.isNotEmpty) {
          _vodCategoriesCache = diskVodCats
              .map((i) => XtreamCategory.fromJson(i as Map<String, dynamic>))
              .toList();
        }
      }
      if (_seriesCategoriesCache == null) {
        final diskSeriesCats = await _readDiskCache('series_cats');
        if (diskSeriesCats != null && diskSeriesCats.isNotEmpty) {
          _seriesCategoriesCache = diskSeriesCats
              .map((i) => XtreamCategory.fromJson(i as Map<String, dynamic>))
              .toList();
        }
      }

      notifyListeners();

      // 2. Busca na API apenas as categorias caso ainda não estejam em memória
      if (_liveCategoriesCache == null) {
        await fetchLiveCategories();
      }
      if (_vodCategoriesCache == null) {
        await fetchVodCategories();
      }
      if (_seriesCategoriesCache == null) {
        await fetchSeriesCategories();
      }

      await _updateMetadataLastUpdated();
      notifyListeners();
    } catch (e) {
      debugPrint('[CATALOG] Pré-carregamento em segundo plano finalizado/interrompido: $e');
    } finally {
      _isPreloading = false;
    }
  }

  /// Retorna até [limit] filmes recentes já presentes no cache com data confiável.
  /// Não realiza nenhuma requisição de rede adicional.
  List<XtreamVodStream> getRecentCachedMovies({int limit = 5}) {
    final all = _vodStreamsCache.values.expand((list) => list).toList();
    final withDate = all.where((m) => m.addedDate != null).toList();
    if (withDate.isEmpty) return [];
    withDate.sort((a, b) => b.addedDate!.compareTo(a.addedDate!));
    final unique = <int, XtreamVodStream>{};
    for (final m in withDate) {
      unique.putIfAbsent(m.streamId, () => m);
    }
    return unique.values.take(limit).toList();
  }

  /// Retorna até [limit] filmes recentes presentes no cache em memória ou disco com data confiável.
  /// Não realiza requisições de rede. Se a memória estiver vazia, carrega do disco de forma transparente.
  Future<List<XtreamVodStream>> getRecentMovies({int limit = 5}) async {
    final cached = getRecentCachedMovies(limit: limit);
    if (cached.isNotEmpty) return cached;

    // 1. Tenta ler o cache dedicado de recentes (arquivo pequeno e instantâneo)
    final diskRecent = await _readDiskCache('recent_movies');
    if (diskRecent != null && diskRecent.isNotEmpty) {
      return diskRecent
          .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
          .take(limit)
          .toList();
    }

    // 2. Fallback: lê catálogo completo apenas se já existente em disco
    final diskAll = await _readDiskCache('vod_streams_all');
    if (diskAll != null && diskAll.isNotEmpty) {
      final allMovies = diskAll.length > 500
          ? await Isolate.run(() => diskAll
              .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
              .toList())
          : diskAll
              .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
              .toList();
      _vodStreamsCache['all'] = allMovies;
      final recent = getRecentCachedMovies(limit: 20);
      if (recent.isNotEmpty) {
        _writeDiskCache('recent_movies', recent.map((m) => m.toJson()).toList());
      }
      return recent.take(limit).toList();
    }
    return [];
  }

  /// Retorna até [limit] séries recentes já presentes no cache com data confiável.
  /// Não realiza nenhuma requisição de rede adicional.
  List<XtreamSeriesItem> getRecentCachedSeries({int limit = 5}) {
    final all = _seriesCache.values.expand((list) => list).toList();
    final withDate = all.where((s) => s.addedDate != null).toList();
    if (withDate.isEmpty) return [];
    withDate.sort((a, b) => b.addedDate!.compareTo(a.addedDate!));
    final unique = <int, XtreamSeriesItem>{};
    for (final s in withDate) {
      unique.putIfAbsent(s.seriesId, () => s);
    }
    return unique.values.take(limit).toList();
  }

  /// Retorna até [limit] séries recentes presentes no cache em memória ou disco com data confiável.
  /// Não realiza requisições de rede. Se a memória estiver vazia, carrega do disco de forma transparente.
  Future<List<XtreamSeriesItem>> getRecentSeries({int limit = 5}) async {
    final cached = getRecentCachedSeries(limit: limit);
    if (cached.isNotEmpty) return cached;

    // 1. Tenta ler o cache dedicado de séries recentes (arquivo pequeno e instantâneo)
    final diskRecent = await _readDiskCache('recent_series');
    if (diskRecent != null && diskRecent.isNotEmpty) {
      return diskRecent
          .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
          .take(limit)
          .toList();
    }

    // 2. Fallback: lê catálogo completo apenas se já existente em disco
    final diskAll = await _readDiskCache('series_all');
    if (diskAll != null && diskAll.isNotEmpty) {
      final allSeries = diskAll.length > 500
          ? await Isolate.run(() => diskAll
              .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
              .toList())
          : diskAll
              .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
              .toList();
      _seriesCache['all'] = allSeries;
      final recent = getRecentCachedSeries(limit: 20);
      if (recent.isNotEmpty) {
        _writeDiskCache('recent_series', recent.map((s) => s.toJson()).toList());
      }
      return recent.take(limit).toList();
    }
    return [];
  }

  // =========================================================================
  // TV AO VIVO
  // =========================================================================

  /// Consulta as categorias de TV ao vivo (`action=get_live_categories`).
  Future<List<XtreamCategory>> fetchLiveCategories({bool forceRefresh = false}) async {
    if (!forceRefresh && _liveCategoriesCache != null) {
      debugPrint('[PERF] [CACHE HIT MEMORY] get_live_categories (${_liveCategoriesCache!.length} categorias)');
      return _liveCategoriesCache!;
    }

    if (!forceRefresh) {
      final diskData = await _readDiskCache('live_cats');
      if (diskData != null && diskData.isNotEmpty) {
        final categories = diskData
            .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
            .toList();
        _liveCategoriesCache = categories;
        debugPrint('[PERF] [CACHE HIT DISK] get_live_categories (${categories.length} categorias)');
        return categories;
      }
    }

    final data = await _fetchApiList('get_live_categories');
    final categories = data
        .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
        .toList();

    _liveCategoriesCache = categories;
    await _writeDiskCache('live_cats', categories.map((c) => c.toJson()).toList());
    return categories;
  }

  /// Consulta os canais de TV ao vivo (`action=get_live_streams`).
  /// Se [categoryId] for informado, filtra por categoria no servidor ou localmente.
  Future<List<XtreamLiveStream>> fetchLiveStreams({
    String? categoryId,
    bool forceRefresh = false,
  }) async {
    final cacheKey = categoryId ?? 'all';
    if (!forceRefresh && _liveStreamsCache.containsKey(cacheKey)) {
      final cached = _liveStreamsCache[cacheKey]!;
      debugPrint('[PERF] [CACHE HIT MEMORY] get_live_streams (cat: $cacheKey) -> ${cached.length} canais');
      return cached;
    }

    // Se buscamos todos ou se uma categoria específica pode ser satisfeita pelo cache de todos
    if (!forceRefresh) {
      if (_liveStreamsCache.containsKey('all')) {
        final all = _liveStreamsCache['all']!;
        if (categoryId != null && categoryId != 'all') {
          final filtered = all.where((s) => s.categoryId == categoryId).toList();
          _liveStreamsCache[cacheKey] = filtered;
          return filtered;
        }
      } else {
        final diskAll = await _readDiskCache('live_streams_all');
        if (diskAll != null && diskAll.isNotEmpty) {
          final allStreams = diskAll
              .map((item) => XtreamLiveStream.fromJson(item as Map<String, dynamic>))
              .toList();
          _liveStreamsCache['all'] = allStreams;
          debugPrint('[PERF] [CACHE HIT DISK] get_live_streams -> ${allStreams.length} canais');
          if (categoryId != null && categoryId != 'all') {
            final filtered = allStreams.where((s) => s.categoryId == categoryId).toList();
            _liveStreamsCache[cacheKey] = filtered;
            return filtered;
          }
          return allStreams;
        }
      }
    }

    final extraParams = <String, String>{};
    if (categoryId != null && categoryId != 'all' && categoryId.isNotEmpty) {
      extraParams['category_id'] = categoryId;
    }

    final data = await _fetchApiList('get_live_streams', extraParams: extraParams);
    
    // Mapeamento em Isolate para grandes volumes de canais
    final swMap = Stopwatch()..start();
    List<XtreamLiveStream> streams;
    if (data.length > 500) {
      streams = await Isolate.run(() => data
          .map((item) => XtreamLiveStream.fromJson(item as Map<String, dynamic>))
          .toList());
    } else {
      streams = data
          .map((item) => XtreamLiveStream.fromJson(item as Map<String, dynamic>))
          .toList();
    }
    swMap.stop();
    debugPrint('[PERF] MAP get_live_streams: ${streams.length} canais mapeados em ${swMap.elapsedMilliseconds}ms');

    if (cacheKey == 'all') {
      await _writeDiskCache('live_streams_all', streams.map((s) => s.toJson()).toList());
    }

    if (categoryId != null && categoryId != 'all') {
      streams = streams.map((s) {
        final hasValidCat = s.categoryId.isNotEmpty && s.categoryId != '0';
        return hasValidCat
            ? s
            : XtreamLiveStream(
                streamId: s.streamId,
                num: s.num,
                name: s.name,
                streamIcon: s.streamIcon,
                epgChannelId: s.epgChannelId,
                categoryId: categoryId,
                streamType: s.streamType,
                directSource: s.directSource,
              );
      }).toList();
      final filtered = streams.where((s) => s.categoryId == categoryId).toList();
      _liveStreamsCache[cacheKey] = filtered;
      _enforceMemoryLimit(_liveStreamsCache);
      return filtered;
    }

    _liveStreamsCache[cacheKey] = streams;
    return streams;
  }

  // =========================================================================
  // FILMES (VOD)
  // =========================================================================

  /// Consulta as categorias de Filmes (`action=get_vod_categories`).
  Future<List<XtreamCategory>> fetchVodCategories({bool forceRefresh = false}) async {
    if (!forceRefresh && _vodCategoriesCache != null) {
      debugPrint('[CATALOG][MOVIES] [CACHE HIT MEMORY] get_vod_categories (${_vodCategoriesCache!.length} categorias)');
      return _vodCategoriesCache!;
    }

    if (!forceRefresh) {
      final diskData = await _readDiskCache('vod_cats');
      if (diskData != null && diskData.isNotEmpty) {
        final categories = diskData
            .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
            .toList();
        _vodCategoriesCache = categories;
        debugPrint('[CATALOG][MOVIES] [CACHE HIT DISK] get_vod_categories (${categories.length} categorias)');
        return categories;
      }
    }

    debugPrint('[CATALOG][MOVIES] [REQ] action=get_vod_categories');
    final swNet = Stopwatch()..start();
    try {
      final data = await _fetchApiList('get_vod_categories');
      final categories = data
          .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
          .toList();

      swNet.stop();
      _vodCategoriesCache = categories;
      await _writeDiskCache('vod_cats', categories.map((c) => c.toJson()).toList());
      debugPrint('[CATALOG][MOVIES] [RESP] action=get_vod_categories: ${categories.length} categorias em ${swNet.elapsedMilliseconds}ms');
      return categories;
    } catch (e) {
      if (!forceRefresh) {
        if (_vodCategoriesCache != null && _vodCategoriesCache!.isNotEmpty) {
          debugPrint('[CATALOG][MOVIES] Falha de rede para get_vod_categories, mantendo cache em memória: $e');
          return _vodCategoriesCache!;
        }
        final diskData = await _readDiskCache('vod_cats');
        if (diskData != null && diskData.isNotEmpty) {
          final categories = diskData
              .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
              .toList();
          _vodCategoriesCache = categories;
          debugPrint('[CATALOG][MOVIES] Falha de rede para get_vod_categories, recuperado do disco: $e');
          return categories;
        }
      }
      rethrow;
    }
  }

  /// Consulta os filmes (`action=get_vod_streams`).
  /// Deduplica chamadas simultâneas (in-flight) e protege contra gravações de gerações obsoletas.
  Future<List<XtreamVodStream>> fetchVodStreams({
    String? categoryId,
    bool forceRefresh = false,
  }) async {
    final cacheKey = (categoryId == null || categoryId.isEmpty) ? 'all' : categoryId;

    // 1. Verificação em memória (caminho rápido)
    if (!forceRefresh && _vodStreamsCache.containsKey(cacheKey)) {
      final cached = _vodStreamsCache[cacheKey]!;
      debugPrint('[CATALOG][MOVIES] [CACHE HIT MEMORY] cat: $cacheKey -> ${cached.length} filmes');
      return cached;
    }

    // Deduplicação de requisições simultâneas (especialmente importante para category_id=all na busca global)
    final inFlightKey = '$cacheKey|$forceRefresh';
    final existing = _inFlightVodFetches[inFlightKey];
    if (existing != null) {
      debugPrint('[CATALOG][MOVIES] [DEDUP IN-FLIGHT] Reaproveitando requisição ativa para cat: $cacheKey');
      return existing;
    }

    final expectedGen = _cacheGeneration;
    final future = _fetchVodStreamsImpl(
      cacheKey: cacheKey,
      forceRefresh: forceRefresh,
      expectedGen: expectedGen,
    );
    _inFlightVodFetches[inFlightKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightVodFetches[inFlightKey], future)) {
        _inFlightVodFetches.remove(inFlightKey);
      }
    }
  }

  Future<List<XtreamVodStream>> _fetchVodStreamsImpl({
    required String cacheKey,
    required bool forceRefresh,
    required int expectedGen,
  }) async {
    // 2. Verificação em disco (específica por categoria ou geral)
    if (!forceRefresh) {
      if (cacheKey != 'all') {
        final diskCat = await _readDiskCache('vod_cat_$cacheKey');
        if (diskCat != null && diskCat.isNotEmpty) {
          final movies = diskCat
              .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
              .toList();
          if (expectedGen == _cacheGeneration) {
            _vodStreamsCache[cacheKey] = movies;
            _enforceMemoryLimit(_vodStreamsCache);
          }
          debugPrint('[CATALOG][MOVIES] [CACHE HIT DISK] cat: $cacheKey -> ${movies.length} filmes');
          return movies;
        }
      } else {
        final diskAll = await _readDiskCache('vod_streams_all');
        if (diskAll != null && diskAll.isNotEmpty) {
          final allMovies = diskAll.length > 500
              ? await Isolate.run(() => diskAll
                  .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
                  .toList())
              : diskAll
                  .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
                  .toList();
          if (expectedGen == _cacheGeneration) {
            _vodStreamsCache['all'] = allMovies;
          }
          debugPrint('[CATALOG][MOVIES] [CACHE HIT DISK] get_vod_streams all -> ${allMovies.length} filmes');
          return allMovies;
        }
      }
    }

    // 3. Consulta à API Xtream Codes
    final extraParams = <String, String>{};
    if (cacheKey != 'all') {
      extraParams['category_id'] = cacheKey;
    }

    debugPrint('[CATALOG][MOVIES] [REQ] action=get_vod_streams | category_id=$cacheKey');
    final swNet = Stopwatch()..start();

    List<dynamic> data;
    try {
      data = await _fetchApiList(
        'get_vod_streams',
        extraParams: extraParams,
        timeout: cacheKey == 'all' ? const Duration(seconds: 35) : const Duration(seconds: 20),
      );
    } catch (e) {
      // Se houver falha de rede/timeout mas tínhamos cache em memória ou disco,
      // preserva o cache existente sem quebrar a tela (Stale-While-Revalidate fallback)
      if (expectedGen == _cacheGeneration &&
          _vodStreamsCache.containsKey(cacheKey) &&
          _vodStreamsCache[cacheKey]!.isNotEmpty) {
        debugPrint('[CATALOG][MOVIES] Falha na rede para cat $cacheKey. Mantendo dados em cache: $e');
        return _vodStreamsCache[cacheKey]!;
      }
      final diskFallback = cacheKey != 'all'
          ? await _readDiskCache('vod_cat_$cacheKey')
          : await _readDiskCache('vod_streams_all');
      if (diskFallback != null && diskFallback.isNotEmpty) {
        final movies = diskFallback
            .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
            .toList();
        if (expectedGen == _cacheGeneration) {
          _vodStreamsCache[cacheKey] = movies;
          _enforceMemoryLimit(_vodStreamsCache);
        }
        debugPrint('[CATALOG][MOVIES] Falha na rede para cat $cacheKey. Recuperado do disco: $e');
        return movies;
      }
      rethrow;
    }

    final swMap = Stopwatch()..start();
    List<XtreamVodStream> streams;
    if (data.length > 500) {
      streams = await Isolate.run(() => data
          .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
          .toList());
    } else {
      streams = data
          .map((item) => XtreamVodStream.fromJson(item as Map<String, dynamic>))
          .toList();
    }
    swMap.stop();

    // 4. Normalização de categoria: se a requisição foi feita com category_id=X,
    // os itens que vieram sem category_id (ou '0') pertencem à categoria solicitada
    if (cacheKey != 'all') {
      streams = streams.map((s) {
        final hasValidCat = s.categoryId.isNotEmpty && s.categoryId != '0';
        return hasValidCat ? s : s.copyWith(categoryId: cacheKey);
      }).toList();

      final filtered = streams.where((s) => s.categoryId == cacheKey).toList();
      swNet.stop();
      debugPrint(
        '[CATALOG][MOVIES] [RESP] action=get_vod_streams (cat: $cacheKey) -> '
        '${filtered.length} filmes retornados em ${swNet.elapsedMilliseconds}ms (parse: ${swMap.elapsedMilliseconds}ms)',
      );

      if (expectedGen == _cacheGeneration) {
        _vodStreamsCache[cacheKey] = filtered;
        _enforceMemoryLimit(_vodStreamsCache);
        await _writeDiskCache('vod_cat_$cacheKey', filtered.map((s) => s.toJson()).toList());
        _pruneDiskCache('vod_cat_');
      }
      return filtered;
    }

    swNet.stop();
    debugPrint(
      '[CATALOG][MOVIES] [RESP] action=get_vod_streams (cat: $cacheKey) -> '
      '${streams.length} filmes retornados em ${swNet.elapsedMilliseconds}ms (parse: ${swMap.elapsedMilliseconds}ms)',
    );

    // 5. Atualização de Cache em Memória e Disco (para 'all')
    if (expectedGen == _cacheGeneration) {
      _vodStreamsCache[cacheKey] = streams;
      _enforceMemoryLimit(_vodStreamsCache);

      await _writeDiskCache('vod_streams_all', streams.map((s) => s.toJson()).toList());
      final recent = getRecentCachedMovies(limit: 20);
      if (recent.isNotEmpty) {
        await _writeDiskCache('recent_movies', recent.map((m) => m.toJson()).toList());
      }
    }

    return streams;
  }

  /// Consulta os detalhes adicionais de um filme (`action=get_vod_info&vod_id=...`).
  /// Retorna nulo se o servidor não fornecer ou se a requisição falhar.
  Future<XtreamVodInfo?> fetchVodInfo(int vodId, {bool forceRefresh = false}) async {
    if (!forceRefresh && _vodInfoCache.containsKey(vodId)) {
      debugPrint('[PERF] [CACHE HIT] get_vod_info (vod_id: $vodId)');
      return _vodInfoCache[vodId];
    }

    try {
      final data = await _fetchApiMap(
        'get_vod_info',
        extraParams: {'vod_id': vodId.toString()},
      );

      if (data.isEmpty) return null;

      final info = XtreamVodInfo.fromJson(data, fallbackStreamId: vodId);
      _putBoundedIntMap(
        _vodInfoCache,
        vodId,
        info,
        maxEntries: _maxVodInfoMemoryEntries,
      );
      return info;
    } catch (e) {
      debugPrint('[VOD INFO] Detalhes adicionais não disponíveis para vod_id=$vodId');
      return null;
    }
  }

  // =========================================================================
  // SÉRIES
  // =========================================================================

  /// Consulta as categorias de Séries (`action=get_series_categories`).
  Future<List<XtreamCategory>> fetchSeriesCategories({bool forceRefresh = false}) async {
    if (!forceRefresh && _seriesCategoriesCache != null) {
      debugPrint('[CATALOG][SERIES] [CACHE HIT MEMORY] get_series_categories (${_seriesCategoriesCache!.length} categorias)');
      return _seriesCategoriesCache!;
    }

    if (!forceRefresh) {
      final diskData = await _readDiskCache('series_cats');
      if (diskData != null && diskData.isNotEmpty) {
        final categories = diskData
            .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
            .toList();
        _seriesCategoriesCache = categories;
        debugPrint('[CATALOG][SERIES] [CACHE HIT DISK] get_series_categories (${categories.length} categorias)');
        return categories;
      }
    }

    debugPrint('[CATALOG][SERIES] [REQ] action=get_series_categories');
    final swNet = Stopwatch()..start();
    try {
      final data = await _fetchApiList('get_series_categories');
      final categories = data
          .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
          .toList();

      swNet.stop();
      _seriesCategoriesCache = categories;
      await _writeDiskCache('series_cats', categories.map((c) => c.toJson()).toList());
      debugPrint('[CATALOG][SERIES] [RESP] action=get_series_categories: ${categories.length} categorias em ${swNet.elapsedMilliseconds}ms');
      return categories;
    } catch (e) {
      if (!forceRefresh) {
        if (_seriesCategoriesCache != null && _seriesCategoriesCache!.isNotEmpty) {
          debugPrint('[CATALOG][SERIES] Falha de rede para get_series_categories, mantendo cache em memória: $e');
          return _seriesCategoriesCache!;
        }
        final diskData = await _readDiskCache('series_cats');
        if (diskData != null && diskData.isNotEmpty) {
          final categories = diskData
              .map((item) => XtreamCategory.fromJson(item as Map<String, dynamic>))
              .toList();
          _seriesCategoriesCache = categories;
          debugPrint('[CATALOG][SERIES] Falha de rede para get_series_categories, recuperado do disco: $e');
          return categories;
        }
      }
      rethrow;
    }
  }

  /// Consulta as séries (`action=get_series`).
  Future<List<XtreamSeriesItem>> fetchSeries({
    String? categoryId,
    bool forceRefresh = false,
  }) async {
    final cacheKey = (categoryId == null || categoryId.isEmpty) ? 'all' : categoryId;

    // 1. Verificação imediata em memória antes de reutilizar/iniciar Future em voo.
    if (!forceRefresh && _seriesCache.containsKey(cacheKey)) {
      final cached = _seriesCache[cacheKey]!;
      debugPrint('[CATALOG][SERIES] [CACHE HIT MEMORY] cat: $cacheKey -> ${cached.length} séries');
      return cached;
    }

    final inFlightKey = '$cacheKey|$forceRefresh';
    final existing = _inFlightSeriesFetches[inFlightKey];
    if (existing != null) {
      return existing;
    }

    final gen = _cacheGeneration;
    late final Future<List<XtreamSeriesItem>> future;
    future = _fetchSeriesImpl(
      cacheKey,
      forceRefresh: forceRefresh,
      expectedGen: gen,
    ).whenComplete(() {
      if (identical(_inFlightSeriesFetches[inFlightKey], future)) {
        _inFlightSeriesFetches.remove(inFlightKey);
      }
    });
    _inFlightSeriesFetches[inFlightKey] = future;
    return future;
  }

  Future<List<XtreamSeriesItem>> _fetchSeriesImpl(
    String cacheKey, {
    required bool forceRefresh,
    required int expectedGen,
  }) async {
    // 2. Verificação em disco (específica por categoria ou geral)
    if (!forceRefresh) {
      if (cacheKey != 'all') {
        final diskCat = await _readDiskCache('series_cat_$cacheKey');
        if (diskCat != null && diskCat.isNotEmpty) {
          final series = diskCat
              .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
              .toList();
          if (expectedGen == _cacheGeneration) {
            _seriesCache[cacheKey] = series;
            _enforceMemoryLimit(_seriesCache);
          }
          debugPrint('[CATALOG][SERIES] [CACHE HIT DISK] cat: $cacheKey -> ${series.length} séries');
          return series;
        }
      } else {
        final diskAll = await _readDiskCache('series_all');
        if (diskAll != null && diskAll.isNotEmpty) {
          final allSeries = diskAll.length > 500
              ? await Isolate.run(() => diskAll
                  .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
                  .toList())
              : diskAll
                  .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
                  .toList();
          if (expectedGen == _cacheGeneration) {
            _seriesCache['all'] = allSeries;
          }
          debugPrint('[CATALOG][SERIES] [CACHE HIT DISK] get_series all -> ${allSeries.length} séries');
          return allSeries;
        }
      }
    }

    // 3. Consulta à API Xtream Codes
    final extraParams = <String, String>{};
    if (cacheKey != 'all') {
      extraParams['category_id'] = cacheKey;
    }

    debugPrint('[CATALOG][SERIES] [REQ] action=get_series | category_id=$cacheKey');
    final swNet = Stopwatch()..start();

    List<dynamic> data;
    try {
      data = await _fetchApiList(
        'get_series',
        extraParams: extraParams,
        timeout: cacheKey == 'all' ? const Duration(seconds: 35) : const Duration(seconds: 20),
      );
    } catch (e) {
      // Se houver falha de rede/timeout mas tínhamos cache em memória ou disco
      // (da mesma geração), preserva o cache existente sem quebrar a tela.
      if (expectedGen == _cacheGeneration &&
          _seriesCache.containsKey(cacheKey) &&
          _seriesCache[cacheKey]!.isNotEmpty) {
        debugPrint('[CATALOG][SERIES] Falha na rede para cat $cacheKey. Mantendo dados em cache: $e');
        return _seriesCache[cacheKey]!;
      }
      if (expectedGen == _cacheGeneration) {
        final diskFallback = cacheKey != 'all'
            ? await _readDiskCache('series_cat_$cacheKey')
            : await _readDiskCache('series_all');
        if (diskFallback != null && diskFallback.isNotEmpty) {
          final series = diskFallback
              .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
              .toList();
          if (expectedGen == _cacheGeneration) {
            _seriesCache[cacheKey] = series;
            _enforceMemoryLimit(_seriesCache);
          }
          debugPrint('[CATALOG][SERIES] Falha na rede para cat $cacheKey. Recuperado do disco: $e');
          return series;
        }
      }
      rethrow;
    }

    final swMap = Stopwatch()..start();
    List<XtreamSeriesItem> series;
    if (data.length > 500) {
      series = await Isolate.run(() => data
          .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
          .toList());
    } else {
      series = data
          .map((item) => XtreamSeriesItem.fromJson(item as Map<String, dynamic>))
          .toList();
    }
    swMap.stop();

    // 4. Normalização de categoria: se a requisição foi feita com category_id=X,
    // os itens que vieram sem category_id (ou '0') pertencem à categoria solicitada
    if (cacheKey != 'all') {
      series = series.map((s) {
        final hasValidCat = s.categoryId.isNotEmpty && s.categoryId != '0';
        return hasValidCat ? s : s.copyWith(categoryId: cacheKey);
      }).toList();

      final filtered = series.where((s) => s.categoryId == cacheKey).toList();
      swNet.stop();
      debugPrint(
        '[CATALOG][SERIES] [RESP] action=get_series (cat: $cacheKey) -> '
        '${filtered.length} séries retornadas em ${swNet.elapsedMilliseconds}ms (parse: ${swMap.elapsedMilliseconds}ms)',
      );

      if (expectedGen == _cacheGeneration) {
        _seriesCache[cacheKey] = filtered;
        _enforceMemoryLimit(_seriesCache);
        await _writeDiskCache('series_cat_$cacheKey', filtered.map((s) => s.toJson()).toList());
        _pruneDiskCache('series_cat_');
      }
      return filtered;
    }

    swNet.stop();
    debugPrint(
      '[CATALOG][SERIES] [RESP] action=get_series (cat: $cacheKey) -> '
      '${series.length} séries retornadas em ${swNet.elapsedMilliseconds}ms (parse: ${swMap.elapsedMilliseconds}ms)',
    );

    // 5. Atualização de Cache em Memória e Disco (para 'all')
    if (expectedGen == _cacheGeneration) {
      _seriesCache[cacheKey] = series;
      _enforceMemoryLimit(_seriesCache);

      await _writeDiskCache('series_all', series.map((s) => s.toJson()).toList());
      final recent = getRecentCachedSeries(limit: 20);
      if (recent.isNotEmpty) {
        await _writeDiskCache('recent_series', recent.map((m) => m.toJson()).toList());
      }
    }

    return series;
  }

  /// Retorna imediatamente metadados da série disponíveis em memória ou disco (sem consultar rede).
  /// Quando [expectedSeriesName] é informado e o cache pertence a outra série, o cache é invalidado.
  Future<XtreamSeriesInfo?> getCachedSeriesInfo(
    int seriesId, {
    String? expectedSeriesName,
    String? expectedCoverUrl,
  }) async {
    final gen = _cacheGeneration;
    XtreamSeriesInfo? candidate;
    var fromDisk = false;

    if (_seriesInfoCache.containsKey(seriesId)) {
      debugPrint('[PERF] [CACHE HIT] get_series_info (series_id: $seriesId)');
      candidate = _seriesInfoCache[seriesId];
    } else {
      final diskData = await _readDiskCacheMap(
        'series_info_$seriesId',
        maxAge: const Duration(hours: 24),
      );
      if (diskData != null && diskData.isNotEmpty) {
        final diskInfo = XtreamSeriesInfo.fromJson(diskData);
        if (!diskInfo.isOrphanedOrStub) {
          candidate = diskInfo;
          fromDisk = true;
        }
      }
    }

    if (candidate == null) return null;

    if (expectedSeriesName != null && expectedSeriesName.trim().isNotEmpty) {
      final consistency = SeriesIdentityVerifier.verifySeriesInfoIdentity(
        requestedTitle: expectedSeriesName,
        serverReturnedName: candidate.serverReturnedName,
        expectedCoverUrl: expectedCoverUrl,
        serverReturnedCoverUrl: candidate.cover,
      );
      if (consistency == SeriesIdentityConsistency.mismatch) {
        PlayerDiagnostics.logSeriesDiagnostic(
          SeriesDiagnosticRecord(
            timestamp: DateTime.now(),
            requestType: 'get_series_info_cache',
            anonymizedId: UrlSanitizer.anonymizeId(seriesId.toString()),
            cacheSource: fromDisk ? 'disk' : 'memory',
            elapsedMs: 0,
            seasonCount: candidate.seasons.length,
            episodeCount: candidate.totalEpisodeCount,
            rawEpisodesShape: candidate.rawEpisodesShape,
            rawEpisodeEntriesCount: candidate.rawEpisodeEntriesCount,
            errorCategory: SeriesInfoErrorCategory.staleOrIncoherentCache,
            identityConsistency: consistency,
            classification: DiagnosticClassification.confirmedAppBug,
            sanitizedNote: 'Cache local incompatível com identidade solicitada; invalidando.',
          ),
        );
        await invalidateSeriesInfoCache(seriesId);
        return null;
      }
    }

    if (fromDisk && gen == _cacheGeneration) {
      _putBoundedIntMap(
        _seriesInfoCache,
        seriesId,
        candidate,
        maxEntries: _maxSeriesInfoMemoryEntries,
      );
      debugPrint('[PERF] [CACHE HIT DISK] get_series_info (series_id: $seriesId)');
    }
    return candidate;
  }

  /// Consulta os detalhes de uma série (`action=get_series_info&series_id=...`) com
  /// verificação estrita de identidade e diagnóstico granular P4/P8 sem vazar credenciais.
  Future<SeriesInfoFetchResult> fetchSeriesInfoDetailed(
    int seriesId, {
    bool forceRefresh = false,
    String? expectedSeriesName,
    String? expectedCoverUrl,
  }) async {
    if (!forceRefresh) {
      final cached = await getCachedSeriesInfo(
        seriesId,
        expectedSeriesName: expectedSeriesName,
        expectedCoverUrl: expectedCoverUrl,
      );
      if (cached != null) {
        final consistency = (expectedSeriesName != null && expectedSeriesName.trim().isNotEmpty)
            ? SeriesIdentityVerifier.verifySeriesInfoIdentity(
                requestedTitle: expectedSeriesName,
                serverReturnedName: cached.serverReturnedName,
                expectedCoverUrl: expectedCoverUrl,
                serverReturnedCoverUrl: cached.cover,
              )
            : SeriesIdentityConsistency.notApplicable;
        return SeriesInfoFetchResult(
          info: cached,
          category: SeriesInfoErrorCategory.none,
          classification: DiagnosticClassification.indeterminate,
          identityConsistency: consistency,
          fromCache: true,
        );
      }
    }

    final inFlightKey =
        '$seriesId|$forceRefresh|${expectedSeriesName?.trim() ?? ''}|${expectedCoverUrl?.trim() ?? ''}';
    final existing = _inFlightSeriesInfoFetches[inFlightKey];
    if (existing != null) {
      return existing;
    }

    final gen = _cacheGeneration;
    late final Future<SeriesInfoFetchResult> future;
    future = _fetchSeriesInfoNetworkDetailed(
      seriesId,
      expectedSeriesName: expectedSeriesName,
      expectedCoverUrl: expectedCoverUrl,
      expectedGen: gen,
    ).whenComplete(() {
      if (identical(_inFlightSeriesInfoFetches[inFlightKey], future)) {
        _inFlightSeriesInfoFetches.remove(inFlightKey);
      }
    });
    _inFlightSeriesInfoFetches[inFlightKey] = future;
    return future;
  }

  Future<SeriesInfoFetchResult> _fetchSeriesInfoNetworkDetailed(
    int seriesId, {
    String? expectedSeriesName,
    String? expectedCoverUrl,
    required int expectedGen,
  }) async {
    final anonId = UrlSanitizer.anonymizeId(seriesId.toString());
    final outcome = await _fetchApiMapDetailed(
      'get_series_info',
      extraParams: {'series_id': seriesId.toString()},
    );

    if (outcome.category != SeriesInfoErrorCategory.none || outcome.data == null) {
      PlayerDiagnostics.logSeriesDiagnostic(
        SeriesDiagnosticRecord(
          timestamp: DateTime.now(),
          requestType: 'get_series_info',
          anonymizedId: anonId,
          cacheSource: 'network',
          httpStatus: outcome.httpStatus,
          elapsedMs: outcome.elapsedMs,
          seasonCount: 0,
          episodeCount: 0,
          rawEpisodesShape: 'none',
          rawEpisodeEntriesCount: 0,
          errorCategory: outcome.category,
          identityConsistency: SeriesIdentityConsistency.notApplicable,
          classification: outcome.classification,
          sanitizedNote: outcome.technicalSummary,
        ),
      );
      return SeriesInfoFetchResult(
        info: null,
        category: outcome.category,
        classification: outcome.classification,
        httpStatus: outcome.httpStatus,
        elapsedMs: outcome.elapsedMs,
        userMessage: outcome.userMessage,
        technicalSummary: outcome.technicalSummary,
      );
    }

    final data = outcome.data!;
    if (data.isEmpty) {
      PlayerDiagnostics.logSeriesDiagnostic(
        SeriesDiagnosticRecord(
          timestamp: DateTime.now(),
          requestType: 'get_series_info',
          anonymizedId: anonId,
          cacheSource: 'network',
          httpStatus: outcome.httpStatus,
          elapsedMs: outcome.elapsedMs,
          seasonCount: 0,
          episodeCount: 0,
          rawEpisodesShape: 'empty_map',
          rawEpisodeEntriesCount: 0,
          errorCategory: SeriesInfoErrorCategory.serverReturnedNoEpisodes,
          identityConsistency: SeriesIdentityConsistency.unverifiedMissingServerName,
          classification: DiagnosticClassification.confirmedServerIssue,
          sanitizedNote: 'Objeto JSON vazio em get_series_info.',
        ),
      );
      return SeriesInfoFetchResult(
        info: null,
        category: SeriesInfoErrorCategory.serverReturnedNoEpisodes,
        classification: DiagnosticClassification.confirmedServerIssue,
        identityConsistency: SeriesIdentityConsistency.unverifiedMissingServerName,
        httpStatus: outcome.httpStatus,
        elapsedMs: outcome.elapsedMs,
        userMessage: 'O servidor retornou resposta vazia (sem episódios) para esta série.',
        technicalSummary: 'Objeto JSON vazio em get_series_info.',
      );
    }

    final info = XtreamSeriesInfo.fromJson(data);
    final consistency = (expectedSeriesName != null && expectedSeriesName.trim().isNotEmpty)
        ? SeriesIdentityVerifier.verifySeriesInfoIdentity(
            requestedTitle: expectedSeriesName,
            serverReturnedName: info.serverReturnedName,
            expectedCoverUrl: expectedCoverUrl,
            serverReturnedCoverUrl: info.cover,
          )
        : SeriesIdentityConsistency.notApplicable;

    if (consistency == SeriesIdentityConsistency.mismatch) {
      _seriesInfoCache.remove(seriesId);
      try {
        final file = await _getCacheFile('series_info_$seriesId');
        if (file != null && await file.exists()) {
          await file.delete();
        }
      } catch (_) {}

      PlayerDiagnostics.logSeriesDiagnostic(
        SeriesDiagnosticRecord(
          timestamp: DateTime.now(),
          requestType: 'get_series_info',
          anonymizedId: anonId,
          cacheSource: 'network',
          httpStatus: outcome.httpStatus,
          elapsedMs: outcome.elapsedMs,
          seasonCount: info.seasons.length,
          episodeCount: info.totalEpisodeCount,
          rawEpisodesShape: info.rawEpisodesShape,
          rawEpisodeEntriesCount: info.rawEpisodeEntriesCount,
          errorCategory: SeriesInfoErrorCategory.identityMismatch,
          identityConsistency: consistency,
          classification: DiagnosticClassification.confirmedServerIssue,
          sanitizedNote: 'Divergência de identidade no retorno de get_series_info.',
        ),
      );
      return SeriesInfoFetchResult(
        info: null,
        category: SeriesInfoErrorCategory.identityMismatch,
        classification: DiagnosticClassification.confirmedServerIssue,
        identityConsistency: consistency,
        httpStatus: outcome.httpStatus,
        elapsedMs: outcome.elapsedMs,
        userMessage:
            'O servidor retornou dados incompatíveis com esta série. Atualize ou tente novamente.',
        technicalSummary: 'Divergência de identidade entre título solicitado e resposta do servidor.',
      );
    }

    if (info.rawEpisodeEntriesCount > 0 && info.totalEpisodeCount == 0) {
      PlayerDiagnostics.logSeriesDiagnostic(
        SeriesDiagnosticRecord(
          timestamp: DateTime.now(),
          requestType: 'get_series_info',
          anonymizedId: anonId,
          cacheSource: 'network',
          httpStatus: outcome.httpStatus,
          elapsedMs: outcome.elapsedMs,
          seasonCount: info.seasons.length,
          episodeCount: 0,
          rawEpisodesShape: info.rawEpisodesShape,
          rawEpisodeEntriesCount: info.rawEpisodeEntriesCount,
          errorCategory: SeriesInfoErrorCategory.parserIgnoredEpisodes,
          identityConsistency: consistency,
          classification: DiagnosticClassification.confirmedAppBug,
          sanitizedNote:
              'raw=${info.rawEpisodeEntriesCount}, skipped=${info.skippedEpisodeEntriesCount}',
        ),
      );
      return SeriesInfoFetchResult(
        info: info,
        category: SeriesInfoErrorCategory.parserIgnoredEpisodes,
        classification: DiagnosticClassification.confirmedAppBug,
        identityConsistency: consistency,
        httpStatus: outcome.httpStatus,
        elapsedMs: outcome.elapsedMs,
        userMessage:
            'O servidor enviou ${info.rawEpisodeEntriesCount} entrada(s) de episódios, mas em formato não suportado pelo leitor.',
        technicalSummary:
            'shape=${info.rawEpisodesShape}, raw=${info.rawEpisodeEntriesCount}, skipped=${info.skippedEpisodeEntriesCount}',
      );
    }

    if (info.seasons.isEmpty || info.totalEpisodeCount == 0) {
      PlayerDiagnostics.logSeriesDiagnostic(
        SeriesDiagnosticRecord(
          timestamp: DateTime.now(),
          requestType: 'get_series_info',
          anonymizedId: anonId,
          cacheSource: 'network',
          httpStatus: outcome.httpStatus,
          elapsedMs: outcome.elapsedMs,
          seasonCount: info.seasons.length,
          episodeCount: 0,
          rawEpisodesShape: info.rawEpisodesShape,
          rawEpisodeEntriesCount: info.rawEpisodeEntriesCount,
          errorCategory: SeriesInfoErrorCategory.serverReturnedNoEpisodes,
          identityConsistency: consistency,
          classification: DiagnosticClassification.confirmedServerIssue,
          sanitizedNote: 'Servidor retornou 0 episódios válidos.',
        ),
      );
      return SeriesInfoFetchResult(
        info: info,
        category: SeriesInfoErrorCategory.serverReturnedNoEpisodes,
        classification: DiagnosticClassification.confirmedServerIssue,
        identityConsistency: consistency,
        httpStatus: outcome.httpStatus,
        elapsedMs: outcome.elapsedMs,
        userMessage: 'O servidor retornou 0 episódios cadastrados para esta série.',
        technicalSummary: 'shape=${info.rawEpisodesShape}, seasons=0, eps=0',
      );
    }

    if (!info.isOrphanedOrStub && expectedGen == _cacheGeneration) {
      _putBoundedIntMap(
        _seriesInfoCache,
        seriesId,
        info,
        maxEntries: _maxSeriesInfoMemoryEntries,
      );
      unawaited(_writeDiskCacheMap('series_info_$seriesId', data));
      unawaited(_pruneDiskCache('series_info_', maxFiles: 25));
    }

    PlayerDiagnostics.logSeriesDiagnostic(
      SeriesDiagnosticRecord(
        timestamp: DateTime.now(),
        requestType: 'get_series_info',
        anonymizedId: anonId,
        cacheSource: 'network',
        httpStatus: outcome.httpStatus,
        elapsedMs: outcome.elapsedMs,
        seasonCount: info.seasons.length,
        episodeCount: info.totalEpisodeCount,
        rawEpisodesShape: info.rawEpisodesShape,
        rawEpisodeEntriesCount: info.rawEpisodeEntriesCount,
        errorCategory: SeriesInfoErrorCategory.none,
        identityConsistency: consistency,
        classification: DiagnosticClassification.indeterminate,
      ),
    );

    return SeriesInfoFetchResult(
      info: info,
      category: SeriesInfoErrorCategory.none,
      classification: DiagnosticClassification.indeterminate,
      identityConsistency: consistency,
      httpStatus: outcome.httpStatus,
      elapsedMs: outcome.elapsedMs,
    );
  }

  /// Consulta os detalhes e episódios de uma série (`action=get_series_info&series_id=...`).
  Future<XtreamSeriesInfo?> fetchSeriesInfo(
    int seriesId, {
    bool forceRefresh = false,
    String? expectedSeriesName,
    String? expectedCoverUrl,
  }) async {
    final result = await fetchSeriesInfoDetailed(
      seriesId,
      forceRefresh: forceRefresh,
      expectedSeriesName: expectedSeriesName,
      expectedCoverUrl: expectedCoverUrl,
    );
    return result.info;
  }

  /// Consulta o Guia Eletrônico de Programação (EPG) para um canal ao vivo (`action=get_short_epg&stream_id=...`).
  /// Se a API retornar dados válidos, retorna os programas encontrados.
  /// Se não houver dados, o servidor retornar vazio ou falhar, retorna lista vazia de forma segura (sem dados fictícios).
  Future<List<XtreamEpgProgram>> fetchShortEpg(int streamId, {int limit = 4}) async {
    try {
      final data = await _fetchApiMap(
        'get_short_epg',
        extraParams: {
          'stream_id': streamId.toString(),
          'limit': limit.toString(),
        },
      );

      if (data.isEmpty || data['epg_listings'] == null) {
        return const [];
      }

      final listings = data['epg_listings'];
      if (listings is List) {
        return listings
            .whereType<Map<String, dynamic>>()
            .map((item) => XtreamEpgProgram.fromJson(item))
            .toList();
      }
      return const [];
    } catch (e) {
      debugPrint('[EPG] Dados de programação não disponíveis para stream_id=$streamId: $e');
      return const [];
    }
  }

  // =========================================================================
  // MÉTODO AUXILIAR PRIVADO DE REQUISIÇÃO E PARSING SEGURO
  // =========================================================================

  Future<List<dynamic>> _fetchApiList(
    String action, {
    Map<String, String>? extraParams,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final cleanServer = XtreamAuthService.normalizeServerUrl(serverUrl);
    final sanitizedBase = UrlSanitizer.sanitize(cleanServer);

    final uri = Uri.tryParse('$cleanServer/player_api.php');
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      throw const XtreamCatalogException('Endereço de servidor inválido.');
    }

    final query = <String, String>{
      'username': username.trim(),
      'password': password.trim(),
      'action': action,
    };

    if (extraParams != null) {
      query.addAll(extraParams);
    }

    final requestUri = uri.replace(queryParameters: query);

    final swHttp = Stopwatch()..start();
    try {
      final response = await _client
          .get(
            requestUri,
            headers: {
              'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PlayerTV/1.0',
              'Accept': 'application/json, */*',
            },
          )
          .timeout(timeout);

      swHttp.stop();
      final bodySizeBytes = response.bodyBytes.length;
      final sizeDesc = bodySizeBytes > 1024 * 1024
          ? '${(bodySizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB'
          : '${(bodySizeBytes / 1024).toStringAsFixed(1)} KB';

      debugPrint(
        '[PERF] [HTTP] action=$action '
        '${extraParams != null && extraParams.containsKey('category_id') ? '(cat: ${extraParams['category_id']}) ' : ''}'
        'em ${swHttp.elapsedMilliseconds}ms | Payload: $sizeDesc ($bodySizeBytes bytes)',
      );

      if (response.statusCode == 401 || response.statusCode == 403) {
        throw XtreamCatalogException(
          'Sessão expirada ou acesso negado pelo servidor.',
          statusCode: response.statusCode,
        );
      }

      if (response.statusCode == 404) {
        throw XtreamCatalogException(
          'Endpoint "player_api.php?action=$action" não foi encontrado no servidor.',
          statusCode: response.statusCode,
        );
      }

      if (response.statusCode != 200) {
        throw XtreamCatalogException(
          'O servidor retornou erro HTTP ${response.statusCode}.',
          statusCode: response.statusCode,
        );
      }

      if (response.bodyBytes.isEmpty) {
        return [];
      }

      // Decodificação JSON: se o payload for maior que 30KB, processa em segundo plano via Isolate.run
      final swParse = Stopwatch()..start();
      List<dynamic> decodedList;

      if (bodySizeBytes > 30 * 1024) {
        decodedList = await Isolate.run(() => _decodeBytesToJsonList(response.bodyBytes));
      } else {
        decodedList = _decodeBytesToJsonList(response.bodyBytes);
      }

      swParse.stop();
      debugPrint(
        '[PERF] [PARSE] action=$action: decodificado em ${swParse.elapsedMilliseconds}ms | '
        '${decodedList.length} registros',
      );

      return decodedList;
    } on XtreamCatalogException {
      rethrow;
    } on TimeoutException {
      throw XtreamCatalogException('Tempo limite esgotado ao consultar $action em $sanitizedBase.');
    } on SocketException catch (e) {
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.message);
      throw XtreamCatalogException('Erro de conexão ao acessar $sanitizedBase: $safeErr');
    } catch (e) {
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.toString());
      throw XtreamCatalogException('Erro ao processar dados de $action: $safeErr');
    }
  }

  /// Função auxiliar estática pura para decodificação em Isolate
  static List<dynamic> _decodeBytesToJsonList(List<int> bytes) {
    String text;
    try {
      text = utf8.decode(bytes);
    } catch (_) {
      text = latin1.decode(bytes);
    }

    final trimmed = text.trim();
    if (trimmed.isEmpty) return [];

    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) return decoded;
      return [];
    } catch (_) {
      return [];
    }
  }

  /// Constrói a lista ordenada de URLs candidatas para reprodução de um canal ao vivo.
  List<String> buildLiveStreamUrls(XtreamLiveStream stream) {
    return buildLiveStreamUrlsById(
      stream.streamId,
      directSource: stream.directSource,
    );
  }

  /// Constrói URLs de stream por ID, garantindo a codificação correta de credenciais.
  List<String> buildLiveStreamUrlsById(int streamId, {String? directSource}) {
    final cleanServer = XtreamAuthService.normalizeServerUrl(serverUrl);
    final user = Uri.encodeComponent(username.trim());
    final pass = Uri.encodeComponent(password.trim());

    final urls = <String>[];

    final direct = directSource?.trim();
    if (direct != null && (direct.startsWith('http://') || direct.startsWith('https://'))) {
      urls.add(direct);
    }

    urls.add('$cleanServer/live/$user/$pass/$streamId.ts');
    urls.add('$cleanServer/live/$user/$pass/$streamId.m3u8');
    urls.add('$cleanServer/$user/$pass/$streamId.ts');

    return urls;
  }

  /// Constrói a lista ordenada de URLs candidatas para reprodução de um filme (VOD).
  List<String> buildVodStreamUrls(XtreamVodStream stream) {
    return buildVodStreamUrlsById(
      stream.streamId,
      extension: stream.containerExtension,
      directSource: stream.directSource,
    );
  }

  /// Constrói URLs de filme por ID, respeitando a extensão fornecida pelo catálogo
  /// com rotas de contingência e codificação segura de credenciais.
  List<String> buildVodStreamUrlsById(
    int streamId, {
    String? extension,
    String? directSource,
  }) {
    final cleanServer = XtreamAuthService.normalizeServerUrl(serverUrl);
    final user = Uri.encodeComponent(username.trim());
    final pass = Uri.encodeComponent(password.trim());

    final cleanExt = (extension != null && extension.trim().isNotEmpty)
        ? extension.trim().toLowerCase().replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')
        : 'mp4';

    final urls = <String>[];
    void addUrl(String u) {
      if (!urls.contains(u)) urls.add(u);
    }

    // 1. Rota padrão Xtream Codes para VOD: /movie/$user/$pass/$id.$ext
    addUrl('$cleanServer/movie/$user/$pass/$streamId.$cleanExt');

    // 2. Contingência com extensão alternativa prioritária
    if (cleanExt != 'mp4') {
      addUrl('$cleanServer/movie/$user/$pass/$streamId.mp4');
    } else {
      addUrl('$cleanServer/movie/$user/$pass/$streamId.mkv');
    }

    // 3. Rota legada direta sem /movie/
    addUrl('$cleanServer/$user/$pass/$streamId.$cleanExt');

    // 4. Contingências adicionais para formatos comuns e variação de rota
    for (final ext in ['mp4', 'mkv', 'ts', 'avi']) {
      addUrl('$cleanServer/movie/$user/$pass/$streamId.$ext');
    }
    for (final ext in ['mp4', 'mkv']) {
      addUrl('$cleanServer/$user/$pass/$streamId.$ext');
    }

    // 5. Direct source caso o servidor forneça URL direta
    final direct = directSource?.trim();
    if (direct != null && direct.isNotEmpty) {
      if (direct.startsWith('http://') || direct.startsWith('https://')) {
        addUrl(direct);
      } else {
        final normalizedDirect = direct.startsWith('/') ? direct : '/$direct';
        addUrl('$cleanServer$normalizedDirect');
      }
    }

    return urls;
  }

  /// Constrói a lista ordenada de URLs candidatas para reprodução de um episódio de série.
  List<String> buildSeriesStreamUrls(XtreamSeriesEpisode episode) {
    return buildSeriesStreamUrlsById(
      episode.id,
      extension: episode.containerExtension,
      directSource: episode.directSource,
      alternativeEpisodeId: (episode.streamId != null && episode.streamId != episode.id)
          ? episode.streamId
          : null,
    );
  }

  /// Constrói URLs de episódio de série por ID, respeitando a extensão fornecida pelo catálogo
  /// com rotas de contingência e codificação segura de credenciais.
  List<String> buildSeriesStreamUrlsById(
    int episodeId, {
    String? extension,
    String? directSource,
    int? alternativeEpisodeId,
  }) {
    final cleanServer = XtreamAuthService.normalizeServerUrl(serverUrl);
    final user = Uri.encodeComponent(username.trim());
    final pass = Uri.encodeComponent(password.trim());

    final cleanExt = (extension != null && extension.trim().isNotEmpty)
        ? extension.trim().toLowerCase().replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')
        : 'mp4';

    final urls = <String>[];
    void addUrl(String u) {
      if (!urls.contains(u)) urls.add(u);
    }

    final hasAltId = alternativeEpisodeId != null &&
        alternativeEpisodeId > 0 &&
        alternativeEpisodeId != episodeId;

    // 1. Rota padrão Xtream Codes para Séries: /series/$user/$pass/$id.$ext com extensão do catálogo
    addUrl('$cleanServer/series/$user/$pass/$episodeId.$cleanExt');
    if (hasAltId) {
      addUrl('$cleanServer/series/$user/$pass/$alternativeEpisodeId.$cleanExt');
    }

    // 2. Alternativa prioritária de formato (se mkv -> mp4; senão se mp4 -> mkv; senão mp4)
    final altExt = cleanExt == 'mkv' ? 'mp4' : (cleanExt == 'mp4' ? 'mkv' : 'mp4');
    addUrl('$cleanServer/series/$user/$pass/$episodeId.$altExt');
    if (hasAltId) {
      addUrl('$cleanServer/series/$user/$pass/$alternativeEpisodeId.$altExt');
    }

    // 3. Rota legada direta sem /series/
    addUrl('$cleanServer/$user/$pass/$episodeId.$cleanExt');
    if (hasAltId) {
      addUrl('$cleanServer/$user/$pass/$alternativeEpisodeId.$cleanExt');
    }

    // 4. Contingências adicionais para cobrir todas as extensões comuns ('mp4', 'mkv', 'ts')
    for (final ext in ['mp4', 'mkv', 'ts']) {
      addUrl('$cleanServer/series/$user/$pass/$episodeId.$ext');
      if (hasAltId) {
        addUrl('$cleanServer/series/$user/$pass/$alternativeEpisodeId.$ext');
      }
    }

    // 5. Contingência de directSource (seja URL absoluta ou relativa)
    final direct = directSource?.trim();
    if (direct != null && direct.isNotEmpty) {
      if (direct.startsWith('http://') || direct.startsWith('https://')) {
        addUrl(direct);
      } else {
        final normalizedDirect = direct.startsWith('/') ? direct : '/$direct';
        addUrl('$cleanServer$normalizedDirect');
      }
    }

    return urls;
  }

  Future<_ApiMapOutcome> _fetchApiMapDetailed(
    String action, {
    Map<String, String>? extraParams,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final sw = Stopwatch()..start();
    final cleanServer = XtreamAuthService.normalizeServerUrl(serverUrl);
    final sanitizedBase = UrlSanitizer.sanitize(cleanServer);

    final uri = Uri.tryParse('$cleanServer/player_api.php');
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      sw.stop();
      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.invalidServerUrl,
        classification: DiagnosticClassification.confirmedAppBug,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Endereço de servidor inválido.',
        technicalSummary: 'URL do servidor inválida para ação $action.',
      );
    }

    final query = <String, String>{
      'username': username.trim(),
      'password': password.trim(),
      'action': action,
    };

    if (extraParams != null) {
      query.addAll(extraParams);
    }

    final requestUri = uri.replace(queryParameters: query);

    try {
      final response = await _client
          .get(
            requestUri,
            headers: {
              'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PlayerTV/1.0',
              'Accept': 'application/json, */*',
            },
          )
          .timeout(timeout);

      sw.stop();
      final status = response.statusCode;

      if (status == 401 || status == 403) {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.authDenied,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'Sessão expirada ou acesso negado pelo servidor (HTTP $status).',
          technicalSummary: 'HTTP $status em $action.',
        );
      }

      if (status == 404) {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.httpNotFound,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'Série ou endpoint não encontrado no servidor (HTTP 404).',
          technicalSummary: 'HTTP 404 em $action.',
        );
      }

      if (status >= 500) {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.httpServerError,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'O servidor retornou erro interno (HTTP $status).',
          technicalSummary: 'HTTP $status em $action.',
        );
      }

      if (status != 200) {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.httpOtherError,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'O servidor retornou erro HTTP $status.',
          technicalSummary: 'HTTP $status em $action.',
        );
      }

      if (response.bodyBytes.isEmpty) {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.emptyBody,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'O servidor retornou resposta vazia.',
          technicalSummary: 'Corpo HTTP vazio em $action.',
        );
      }

      String text;
      try {
        text = utf8.decode(response.bodyBytes);
      } catch (_) {
        text = latin1.decode(response.bodyBytes);
      }

      final trimmed = text.trim();
      if (trimmed.isEmpty) {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.emptyBody,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'O servidor retornou resposta em branco.',
          technicalSummary: 'Corpo JSON em branco em $action.',
        );
      }

      if (trimmed.startsWith('<')) {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.htmlErrorPage,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'O servidor retornou uma página HTML em vez de JSON.',
          technicalSummary: 'Resposta HTML recebida em $action.',
        );
      }

      final dynamic decoded;
      try {
        decoded = trimmed.length > 30720
            ? await Isolate.run(() => jsonDecode(trimmed))
            : jsonDecode(trimmed);
      } on FormatException {
        return _ApiMapOutcome(
          category: SeriesInfoErrorCategory.invalidJson,
          classification: DiagnosticClassification.confirmedServerIssue,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
          userMessage: 'O servidor retornou JSON inválido ou truncado.',
          technicalSummary: 'FormatException ao decodificar $action (${trimmed.length} chars).',
        );
      }

      if (decoded is Map<String, dynamic>) {
        return _ApiMapOutcome(
          data: decoded,
          category: SeriesInfoErrorCategory.none,
          classification: DiagnosticClassification.indeterminate,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
        );
      } else if (decoded is Map) {
        return _ApiMapOutcome(
          data: Map<String, dynamic>.from(decoded),
          category: SeriesInfoErrorCategory.none,
          classification: DiagnosticClassification.indeterminate,
          httpStatus: status,
          elapsedMs: sw.elapsedMilliseconds,
        );
      }

      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.unexpectedJsonStructure,
        classification: DiagnosticClassification.confirmedServerIssue,
        httpStatus: status,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Estrutura JSON inesperada (${decoded.runtimeType}) retornada pelo servidor.',
        technicalSummary: 'Tipo raiz ${decoded.runtimeType} inesperado em $action.',
      );
    } on TimeoutException {
      sw.stop();
      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.timeout,
        classification: DiagnosticClassification.networkFailure,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Tempo limite esgotado ao consultar $action em $sanitizedBase.',
        technicalSummary: 'Timeout após ${sw.elapsedMilliseconds}ms em $action.',
      );
    } on HandshakeException catch (e) {
      sw.stop();
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.toString());
      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.tlsError,
        classification: DiagnosticClassification.networkFailure,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Falha SSL/TLS ao acessar $sanitizedBase.',
        technicalSummary: 'HandshakeException em $action: $safeErr',
      );
    } on TlsException catch (e) {
      sw.stop();
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.toString());
      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.tlsError,
        classification: DiagnosticClassification.networkFailure,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Falha de certificado TLS ao acessar $sanitizedBase.',
        technicalSummary: 'TlsException em $action: $safeErr',
      );
    } on SocketException catch (e) {
      sw.stop();
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.message);
      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.networkError,
        classification: DiagnosticClassification.networkFailure,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Erro de conexão ao acessar $sanitizedBase: $safeErr',
        technicalSummary: 'SocketException em $action: $safeErr',
      );
    } on HttpException catch (e) {
      sw.stop();
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.message);
      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.networkError,
        classification: DiagnosticClassification.networkFailure,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Erro de transporte HTTP ao acessar $sanitizedBase: $safeErr',
        technicalSummary: 'HttpException em $action: $safeErr',
      );
    } on http.ClientException catch (e) {
      sw.stop();
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.message);
      final lower = safeErr.toLowerCase();
      final isTls = lower.contains('handshake') || lower.contains('certificate') || lower.contains('tls');
      return _ApiMapOutcome(
        category: isTls ? SeriesInfoErrorCategory.tlsError : SeriesInfoErrorCategory.networkError,
        classification: DiagnosticClassification.networkFailure,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Erro de cliente HTTP ao acessar $sanitizedBase: $safeErr',
        technicalSummary: 'ClientException em $action: $safeErr',
      );
    } on FormatException {
      sw.stop();
      return _ApiMapOutcome(
        category: SeriesInfoErrorCategory.invalidJson,
        classification: DiagnosticClassification.confirmedServerIssue,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'O servidor retornou JSON inválido em $action.',
        technicalSummary: 'FormatException ao processar $action.',
      );
    } catch (e) {
      sw.stop();
      final safeErr = UrlSanitizer.sanitizeErrorMessage(e.toString());
      final isFormat = safeErr.contains('FormatException');
      return _ApiMapOutcome(
        category: isFormat ? SeriesInfoErrorCategory.invalidJson : SeriesInfoErrorCategory.unknown,
        classification: isFormat
            ? DiagnosticClassification.confirmedServerIssue
            : DiagnosticClassification.indeterminate,
        elapsedMs: sw.elapsedMilliseconds,
        userMessage: 'Erro ao processar dados de $action: $safeErr',
        technicalSummary: safeErr,
      );
    }
  }

  Future<Map<String, dynamic>> _fetchApiMap(
    String action, {
    Map<String, String>? extraParams,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final outcome = await _fetchApiMapDetailed(
      action,
      extraParams: extraParams,
      timeout: timeout,
    );
    if (outcome.data != null) {
      return outcome.data!;
    }
    if (outcome.category == SeriesInfoErrorCategory.emptyBody ||
        outcome.category == SeriesInfoErrorCategory.unexpectedJsonStructure) {
      return {};
    }
    throw XtreamCatalogException(
      outcome.userMessage ?? 'Erro ao processar dados de $action.',
      statusCode: outcome.httpStatus,
    );
  }
}

class _ApiMapOutcome {
  final Map<String, dynamic>? data;
  final SeriesInfoErrorCategory category;
  final DiagnosticClassification classification;
  final int? httpStatus;
  final int elapsedMs;
  final String? userMessage;
  final String? technicalSummary;

  const _ApiMapOutcome({
    this.data,
    required this.category,
    required this.classification,
    this.httpStatus,
    this.elapsedMs = 0,
    this.userMessage,
    this.technicalSummary,
  });
}
