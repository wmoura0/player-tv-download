import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import '../models/epg_program.dart';
import '../models/favorite_item.dart';
import '../models/live_mini_channel.dart';
import '../models/xtream_catalog.dart';
import '../services/app_toast_service.dart';
import '../services/epg_service.dart';
import '../services/favorites_service.dart';
import '../services/hidden_categories_service.dart';
import '../services/pin_service.dart';
import '../services/playback_metrics.dart';
import '../services/playback_progress_service.dart';
import '../services/player_diagnostics.dart';
import '../services/player_stability_manager.dart';
import '../services/secure_storage_service.dart';
import '../services/series_identity_verifier.dart';
import '../services/url_sanitizer.dart';
import '../services/user_profile_service.dart';
import '../services/xtream_catalog_service.dart';
import '../theme/app_colors.dart';
import '../utils/device_utils.dart';
import '../widgets/catalog_sidebar.dart';
import '../widgets/epg_guide_view.dart';
import '../widgets/live_player_view.dart';
import 'series_detail_screen.dart';
import 'vod_detail_screen.dart';

enum XtreamCatalogType { live, movies, series }

/// Tela genérica e responsiva para exibição do catálogo real de TV ao vivo, Filmes ou Séries.
class XtreamCatalogScreen extends StatefulWidget {
  final XtreamCatalogType type;
  final XtreamCatalogService? catalogService;
  final XtreamLiveStream? initialLiveStream;

  const XtreamCatalogScreen({
    super.key,
    required this.type,
    this.catalogService,
    this.initialLiveStream,
  });

  /// Identifica com precisão se o nome da categoria refere-se a conteúdo adulto (+18/XXX).
  static bool isAdultCategory(String name) {
    final lower = name.toLowerCase().trim();
    const adultKeywords = [
      'adulto',
      'adultos',
      'xxx',
      '18+',
      '+18',
      'erotico',
      'erótico',
      'porn',
      'porno',
      'pornô',
      'playboy',
      'sexy',
      'venus',
      'privé',
      'prive',
      'sensual',
      'hardcore',
      'hentai',
    ];
    for (final kw in adultKeywords) {
      if (lower == kw || lower.contains(kw)) {
        return true;
      }
    }
    final sexMatch = RegExp(r'\bsex(o)?\b', caseSensitive: false);
    if (sexMatch.hasMatch(lower)) {
      return true;
    }
    return false;
  }

  /// Seleciona a categoria inicial para Filmes (VOD):
  /// 1. Prioriza categorias de lançamentos/recentes/novidades reais do servidor.
  /// 2. Se não houver categoria explícita de lançamentos, seleciona a primeira categoria segura.
  /// 3. NUNCA seleciona 'all' (Todas) por padrão para não expor acidentalmente conteúdos variados/adultos.
  /// 4. NUNCA seleciona categoria adulta.
  static String determineInitialVodCategory(List<XtreamCategory> categories) {
    final safeCats = categories.where((c) => !isAdultCategory(c.name)).toList();
    if (safeCats.isEmpty) return 'favorites';

    const releaseKeywords = [
      'lançamento',
      'lancamento',
      'lançamentos',
      'lancamentos',
      'recém',
      'recem',
      'recém-adicionados',
      'recem-adicionados',
      'novidade',
      'novidades',
      'novos',
      'cinema',
      'destaque',
      'destaques',
      'premiere',
      'estreia',
      'estréia',
      '2026',
      '2025',
    ];

    for (final kw in releaseKeywords) {
      for (final cat in safeCats) {
        if (cat.name.toLowerCase().contains(kw)) {
          return cat.id;
        }
      }
    }

    return safeCats.first.id;
  }

  /// Seleciona a categoria inicial para Séries:
  /// 1. Prioriza categorias de lançamentos/recentes/novidades/atualizadas reais do servidor.
  /// 2. Se não houver categoria explícita de lançamentos, seleciona a primeira categoria segura.
  /// 3. NUNCA seleciona 'all' (Todas) por padrão para evitar baixar catálogos gigantescos e OOM no Fire TV.
  /// 4. NUNCA seleciona categoria adulta.
  static String determineInitialSeriesCategory(List<XtreamCategory> categories) {
    final safeCats = categories.where((c) => !isAdultCategory(c.name)).toList();
    if (safeCats.isEmpty) return 'favorites';

    const releaseKeywords = [
      'lançamento',
      'lancamento',
      'lançamentos',
      'lancamentos',
      'atualizado',
      'atualizada',
      'atualizados',
      'atualizadas',
      'recém',
      'recem',
      'recém-adicionados',
      'recem-adicionados',
      'novidade',
      'novidades',
      'novas',
      'novos',
      'destaque',
      'destaques',
      'populares',
      'em alta',
      'premiere',
      'estreia',
      'estréia',
      '2026',
      '2025',
    ];

    for (final kw in releaseKeywords) {
      for (final cat in safeCats) {
        if (cat.name.toLowerCase().contains(kw)) {
          return cat.id;
        }
      }
    }

    return safeCats.first.id;
  }

  @override
  State<XtreamCatalogScreen> createState() => _XtreamCatalogScreenState();
}

class _XtreamCatalogScreenState extends State<XtreamCatalogScreen>
    with WidgetsBindingObserver {
  final GlobalKey<CatalogSidebarState> _sidebarKey =
      GlobalKey<CatalogSidebarState>();
  final FocusNode _gridContainerFocusNode =
      FocusNode(debugLabel: 'CatalogGridContainerFocus');
  final ScrollController _gridScrollController = ScrollController();
  final FocusNode _firstContentFocusNode =
      FocusNode(debugLabel: 'CatalogFirstItemFocus');
  final FocusNode _miniPlayerFocusNode =
      FocusNode(debugLabel: 'LiveMiniPlayerFocus');
  FocusNode? _lastFocusedLiveChannelNode;

  XtreamCatalogService? _service;
  bool _isInitLoading = true;
  String? _initError;

  List<XtreamCategory> _categories = [];
  String _selectedCategoryId = 'all';
  String _focusedCategoryId = 'all';
  bool _pendingFocusGrid = false;

  bool _isItemsLoading = false;
  String? _itemsError;
  List<dynamic> _currentItems = [];

  String _searchQuery = '';
  final _searchController = TextEditingController();
  Timer? _globalSearchDebounce;
  int _globalSearchGeneration = 0;
  List<dynamic>? _globalCatalogSearchResults;
  bool _isGlobalCatalogSearching = false;
  String? _globalSearchError;
  String? _categoryBeforeGlobalSearch;

  // Cache de memoização de _filteredItems (evita O(N) em cada rebuild)
  List<dynamic>? _memoFilteredItems;
  List<dynamic>? _memoSourceItems;
  List<dynamic>? _memoGlobalSearchResults;
  String _memoQuery = '';
  String _memoCatId = '';
  String _memoRestrictionSig = '';

  // Estado de reprodução de TV ao vivo (compartilhado entre mini player e tela cheia)
  XtreamLiveStream? _activeLiveStream;
  VideoPlayerController? _playerController;
  bool _isFullscreen = false;
  bool _isPlayerLoading = false;
  bool _isPlayerBuffering = false;
  String? _playerError;
  int _reconnectAttempts = 0;
  List<String> _candidateUrls = [];
  int _currentCandidateIndex = 0;
  LiveVideoFitMode _fitMode = LiveVideoFitMode.contain;
  String? _currentProgram;
  String? _nextProgram;
  EpgChannelSchedule? _activeSchedule;
  late final PlayerStabilityManager _stabilityManager;
  late XtreamCatalogType _currentType;
  bool _isSidebarVisible = true;
  int _connectionGeneration = 0;

  // Estado do canal e EPG em FOCO (navegação D-pad independente da reprodução)
  XtreamLiveStream? _focusedLiveStream;
  EpgChannelSchedule? _focusedSchedule;
  bool _isEpgLoading = false;
  Timer? _epgDebounceTimer;
  int _epgRequestToken = 0;
  int _itemRequestToken = 0;
  bool _isBackDebounced = false;
  bool _isExitingFullscreen = false;
  Timer? _backDebounceTimer;
  final GlobalKey<LivePlayerViewState> _livePlayerKey = GlobalKey<LivePlayerViewState>();
  final ScrollController _channelScrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _currentType = widget.type;
    _stabilityManager = PlayerStabilityManager(
      onReconnectRequest: (count) async {
        if (mounted && _activeLiveStream != null) {
          _retryPlayback();
        }
      },
      onStabilityConfirmed: () {
        if (mounted) {
          setState(() {
            _reconnectAttempts = 0;
          });
        }
      },
      onError: (msg) {
        if (mounted) {
          setState(() {
            _isPlayerLoading = false;
            _playerError = msg;
          });
        }
      },
    );
    FavoritesService.instance.addListener(_onFavoritesChanged);
    HiddenCategoriesService.instance.addListener(_onHiddenCategoriesChanged);
    PinService.instance.addListener(_onRestrictionStateChanged);
    UserProfileService.instance.addListener(_onRestrictionStateChanged);
    DeviceUtils.isPipMode.addListener(_onPipModeChanged);
    _initialize();
  }

  void _onPipModeChanged() {
    if (!mounted) return;
    final inPip = DeviceUtils.isPipMode.value;
    if (!inPip) {
      if (_isFullscreen) {
        DeviceUtils.setVideoOrientation();
      } else {
        DeviceUtils.restoreOrientation();
      }
    }
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) {
      return;
    }

    // Quando o app estiver em modo Picture-in-Picture (PiP) ou Multi-Janela/Pop-up,
    // o vídeo DEVE continuar reproduzindo normalmente sem pausar nem apagar a tela.
    if (DeviceUtils.isPipMode.value || DeviceUtils.isMultiWindowMode.value) {
      return;
    }

    if (state == AppLifecycleState.paused) {
      unawaited(_handleBackgroundLifecycle());
    } else if (state == AppLifecycleState.resumed) {
      if (mounted &&
          _activeLiveStream != null &&
          _playerController != null &&
          _playerController!.value.isInitialized) {
        DeviceUtils.updateScreenKeepAlive(shouldKeepOn: true, force: true);
        _stabilityManager.startStallMonitoring(_playerController!);
        // Transmissões ao vivo não devem executar seekTo para evitar salto para trás (~5s) ou perda de sincronia
        _playerController!.play().catchError((_) {});
      }
    }
  }

  Future<void> _handleBackgroundLifecycle() async {
    if (_activeLiveStream == null || _playerController == null) return;
    if (await DeviceUtils.isInMultiWindowOrPip()) {
      return;
    }
    if (!mounted) return;
    final currentLifecycle = WidgetsBinding.instance.lifecycleState;
    if (currentLifecycle != null && currentLifecycle != AppLifecycleState.paused) {
      return;
    }
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) {
      return;
    }
    _stabilityManager.pauseMonitoring();
    _playerController?.pause();
    DeviceUtils.updateScreenKeepAlive(shouldKeepOn: false);
  }



  @override
  void dispose() {
    AppToastService.instance.dismiss();
    _connectionGeneration++;
    _globalSearchGeneration++;
    _globalSearchDebounce?.cancel();
    DeviceUtils.updateScreenKeepAlive(shouldKeepOn: false, immediate: true);
    DeviceUtils.setPipState(enabled: false);
    DeviceUtils.isPipMode.removeListener(_onPipModeChanged);
    WidgetsBinding.instance.removeObserver(this);
    _stabilityManager.dispose();
    FavoritesService.instance.removeListener(_onFavoritesChanged);
    HiddenCategoriesService.instance.removeListener(_onHiddenCategoriesChanged);
    PinService.instance.removeListener(_onRestrictionStateChanged);
    UserProfileService.instance.removeListener(_onRestrictionStateChanged);
    _searchController.dispose();
    _channelScrollController.dispose();
    _gridScrollController.dispose();
    _lastFocusedLiveChannelNode = null;
    _miniPlayerFocusNode.dispose();
    _firstContentFocusNode.dispose();
    _gridContainerFocusNode.dispose();
    _playerController?.removeListener(_onPlayerStateChanged);
    _playerController?.pause();
    _playerController?.dispose();
    _epgDebounceTimer?.cancel();
    _backDebounceTimer?.cancel();
    DeviceUtils.restoreOrientation();
    super.dispose();
  }

  void _invalidateMemoizedFilter() {
    _memoFilteredItems = null;
  }

  bool get _supportsGlobalTabSearch =>
      _currentType == XtreamCatalogType.movies ||
      _currentType == XtreamCatalogType.series;

  void _onRestrictionStateChanged() {
    if (!mounted) return;
    _invalidateMemoizedFilter();
    if (_supportsGlobalTabSearch && _searchQuery.trim().isNotEmpty) {
      _onSearchChanged(_searchQuery);
    } else {
      setState(() {});
    }
  }

  void _onFavoritesChanged() {
    if (!mounted) return;
    _invalidateMemoizedFilter();
    if (_selectedCategoryId == 'favorites') {
      _loadItemsForCategory('favorites');
    } else {
      setState(() {});
    }
  }

  void _onHiddenCategoriesChanged() {
    if (!mounted) return;
    _invalidateMemoizedFilter();
    if (_currentType == XtreamCatalogType.live) {
      final hidden = HiddenCategoriesService.instance.getHiddenCategories(_accountKey);
      if (_selectedCategoryId != 'all' &&
          _selectedCategoryId != 'favorites' &&
          (hidden.contains(_selectedCategoryId) ||
              hidden.contains(_getCategoryName(_selectedCategoryId).trim()))) {
        _selectedCategoryId = 'all';
        _loadItemsForCategory('all');
      }
    } else if (_supportsGlobalTabSearch && _searchQuery.trim().isNotEmpty) {
      _onSearchChanged(_searchQuery);
      return;
    }
    setState(() {});
  }

  String get _accountKey {
    if (_service == null) return '';
    return PlaybackProgressService.buildAccountKey(
      _service!.serverUrl,
      _service!.username,
    );
  }

  FavoriteType get _favoriteType {
    switch (_currentType) {
      case XtreamCatalogType.live:
        return FavoriteType.live;
      case XtreamCatalogType.movies:
        return FavoriteType.movie;
      case XtreamCatalogType.series:
        return FavoriteType.series;
    }
  }

  String get _title {
    switch (_currentType) {
      case XtreamCatalogType.live:
        return 'TV ao vivo';
      case XtreamCatalogType.movies:
        return 'Filmes';
      case XtreamCatalogType.series:
        return 'Séries';
    }
  }

  IconData get _icon {
    switch (_currentType) {
      case XtreamCatalogType.live:
        return Icons.live_tv_rounded;
      case XtreamCatalogType.movies:
        return Icons.movie_outlined;
      case XtreamCatalogType.series:
        return Icons.video_library_outlined;
    }
  }

  Color get _accentColor => AppColors.primary;

  Future<void> _initialize() async {
    setState(() {
      _isInitLoading = true;
      _initError = null;
    });

    try {
      if (widget.catalogService != null) {
        _service = widget.catalogService;
      } else {
        final storage = SecureStorageService();
        final server = await storage.getServerUrl();
        final user = await storage.getUsername();
        final pass = await storage.getPassword();

        if (server == null || user == null || pass == null) {
          throw const XtreamCatalogException(
            'Nenhuma conta Xtream Codes ativa encontrada. Faça login para acessar o catálogo.',
          );
        }

        _service = XtreamCatalogService(
          serverUrl: server,
          username: user,
          password: pass,
        );
      }

      await FavoritesService.instance.loadFavorites(_accountKey);
      await _loadCategories();

      if (widget.initialLiveStream != null && _currentType == XtreamCatalogType.live && mounted) {
        _playLiveChannel(widget.initialLiveStream!);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isInitLoading = false;
          _initError = e.toString();
        });
      }
    }
  }

  bool _isCategoryRestricted(String categoryId, String categoryName) {
    final hidden = HiddenCategoriesService.instance.getHiddenCategories(_accountKey);
    if (categoryId != 'all' &&
        categoryId != 'favorites' &&
        (hidden.contains(categoryId) ||
            hidden.contains(categoryName.trim()))) {
      return true;
    }
    final isAdult = XtreamCatalogScreen.isAdultCategory(categoryName) ||
        PinService.instance.isAdultCategory(categoryName);
    if (UserProfileService.instance.currentProfile.isKids && isAdult) {
      return true;
    }
    if (PinService.instance.isCategoryLocked(
      categoryId,
      categoryName: categoryName,
    )) {
      return true;
    }
    return false;
  }

  Set<String> _restrictedCategoryIds() {
    final out = <String>{};
    for (final c in _categories) {
      if (c.id == 'all' || c.id == 'favorites') continue;
      if (_isCategoryRestricted(c.id, c.name)) {
        out.add(c.id);
      }
    }
    return out;
  }

  List<dynamic> _excludeRestrictedAllItems(
    List<dynamic> items,
    String categoryId,
  ) {
    if (categoryId != 'all' || _currentType == XtreamCatalogType.live) {
      return items;
    }
    final restricted = <String>{
      ..._restrictedCategoryIds(),
      for (final c in _categories)
        if (c.id != 'all' &&
            c.id != 'favorites' &&
            (XtreamCatalogScreen.isAdultCategory(c.name) ||
                PinService.instance.isAdultCategory(c.name)))
          c.id,
    };
    if (restricted.isEmpty) return items;
    return items.where((it) {
      if (it is XtreamVodStream) return !restricted.contains(it.categoryId);
      if (it is XtreamSeriesItem) return !restricted.contains(it.categoryId);
      return true;
    }).toList();
  }

  Future<void> _loadCategories({bool forceRefresh = false}) async {
    try {
      List<XtreamCategory> cats;
      switch (_currentType) {
        case XtreamCatalogType.live:
          cats = await _service!.fetchLiveCategories(forceRefresh: forceRefresh);
          break;
        case XtreamCatalogType.movies:
          cats = await _service!.fetchVodCategories(forceRefresh: forceRefresh);
          break;
        case XtreamCatalogType.series:
          cats = await _service!.fetchSeriesCategories(forceRefresh: forceRefresh);
          break;
      }

      // Organização de categorias:
      // - Categorias seguras no topo.
      // - Categorias adultas protegidas e realocadas ao final da lista.
      final safeServerCats =
          cats.where((c) => !XtreamCatalogScreen.isAdultCategory(c.name)).toList();
      final adultServerCats =
          cats.where((c) => XtreamCatalogScreen.isAdultCategory(c.name)).toList();

      final list = <XtreamCategory>[
        const XtreamCategory(id: 'all', name: 'Todas'),
        const XtreamCategory(id: 'favorites', name: 'Favoritos'),
        ...safeServerCats,
        ...adultServerCats,
      ];

      final String targetId;
      if (forceRefresh && list.any((c) => c.id == _selectedCategoryId)) {
        targetId = _selectedCategoryId;
      } else if (_currentType == XtreamCatalogType.movies) {
        targetId = XtreamCatalogScreen.determineInitialVodCategory(safeServerCats);
      } else if (_currentType == XtreamCatalogType.series) {
        targetId = XtreamCatalogScreen.determineInitialSeriesCategory(safeServerCats);
      } else {
        targetId = 'all';
      }

      final typeTag = _currentType == XtreamCatalogType.movies
          ? 'MOVIES'
          : (_currentType == XtreamCatalogType.series ? 'SERIES' : 'LIVE');
      debugPrint('[CATALOG][$typeTag] [SELECT_CAT] Categoria selecionada: "$targetId"');

      if (mounted) {
        setState(() {
          _categories = list;
          _selectedCategoryId = targetId;
          _focusedCategoryId = targetId;
          _isInitLoading = false;
        });
        if (!forceRefresh && widget.initialLiveStream == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              _sidebarKey.currentState?.focusCategory(targetId);
            }
          });
        }
        _loadItemsForCategory(targetId, forceRefresh: forceRefresh);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isInitLoading = false;
          _initError = e.toString();
        });
      }
    }
  }

  Future<void> _loadItemsForCategory(String categoryId, {bool forceRefresh = false}) async {
    final currentToken = ++_itemRequestToken;
    final sw = Stopwatch()..start();

    // 1. Favoritos (resolução local instantânea)
    if (categoryId == 'favorites') {
      setState(() {
        _isItemsLoading = true;
        _itemsError = null;
      });
      try {
        final favs = await FavoritesService.instance.getFavorites(
          scopeKey: _accountKey,
          type: _favoriteType,
        );
        if (!mounted || _itemRequestToken != currentToken) return;
        List<dynamic> items;
        switch (_currentType) {
          case XtreamCatalogType.live:
            items = favs.map((f) => f.toLiveStream()).toList();
            break;
          case XtreamCatalogType.movies:
            items = favs.map((f) => f.toVodStream()).toList();
            break;
          case XtreamCatalogType.series:
            items = favs.map((f) => f.toSeriesItem()).toList();
            break;
        }
        setState(() {
          _currentItems = items;
          _isItemsLoading = false;
        });
        _flushPendingGridFocus();
        return;
      } catch (e) {
        if (!mounted || _itemRequestToken != currentToken) return;
        setState(() {
          _isItemsLoading = false;
          _itemsError = 'Erro ao carregar favoritos: $e';
        });
        _flushPendingGridFocus();
        return;
      }
    }

    final String typeKey = _currentType == XtreamCatalogType.live
        ? 'live'
        : (_currentType == XtreamCatalogType.movies ? 'movies' : 'series');

    // 2. Notificação amigável na UI ao selecionar a categoria "Todas" para VOD (Filmes e Séries)
    if (_currentType != XtreamCatalogType.live && categoryId == 'all' && mounted) {
      final hasCache = _service?.hasLoadedCacheFor(typeKey) ?? false;
      if (!hasCache) {
        AppToastService.instance.show(
          context,
          message:
              'Carregando todo o acervo de $_title em segundo plano. Para melhor fluidez, navegue pelas categorias.',
          duration: const Duration(seconds: 4),
          icon: Icons.info_outline_rounded,
        );
      }
    }

    // 3. Verificação síncrona em memória (cache hit instantâneo sem nenhum frame de loading)
    final memCache = _currentType == XtreamCatalogType.movies
        ? _service?.getCachedVodStreamsSync(categoryId)
        : (_currentType == XtreamCatalogType.series
            ? _service?.getCachedSeriesSync(categoryId)
            : _service?.getCachedLiveStreamsSync(categoryId));

    if (!forceRefresh && memCache != null && memCache.isNotEmpty) {
      final displayItems = _excludeRestrictedAllItems(memCache, categoryId);
      setState(() {
        _currentItems = displayItems;
        _isItemsLoading = false;
        _itemsError = null;
      });
      _flushPendingGridFocus();
      debugPrint(
        '[CACHE] [MEM HIT] Categoria "$categoryId" exibida imediatamente da memória com ${displayItems.length} itens.',
      );
      return;
    }

    // Sem hit síncrono em memória: ativa imediatamente o estado de carregamento
    setState(() {
      _isItemsLoading = true;
      _itemsError = null;
    });

    // 4. Verificação em disco (Stale-While-Revalidate com carregamento local)
    if (!forceRefresh && _service != null) {
      final localItems = await _service!.getLocalItems(type: typeKey, categoryId: categoryId);
      if (!mounted || _itemRequestToken != currentToken) return;
      if (localItems != null && localItems.isNotEmpty) {
        final displayItems = _excludeRestrictedAllItems(localItems, categoryId);
        setState(() {
          _currentItems = displayItems;
          _isItemsLoading = false;
          _itemsError = null;
        });
        _flushPendingGridFocus();
        debugPrint(
          '[STALE-WHILE-REVALIDATE] Categoria "$categoryId" exibida imediatamente do disco com ${displayItems.length} itens.',
        );
        unawaited(_revalidateCategoryInBackground(categoryId, currentToken));
        return;
      }
    }

    try {
      List<dynamic> items;
      switch (_currentType) {
        case XtreamCatalogType.live:
          items = await _service!.fetchLiveStreams(
            categoryId: categoryId,
            forceRefresh: forceRefresh,
          );
          break;
        case XtreamCatalogType.movies:
          items = await _service!.fetchVodStreams(
            categoryId: categoryId,
            forceRefresh: forceRefresh,
          );
          break;
        case XtreamCatalogType.series:
          items = await _service!.fetchSeries(
            categoryId: categoryId,
            forceRefresh: forceRefresh,
          );
          break;
      }

      if (!mounted || _itemRequestToken != currentToken) return;
      sw.stop();

      items = _excludeRestrictedAllItems(items, categoryId);

      debugPrint(
        '[PERF] [UI RENDER] Categoria "$categoryId" exibida com ${items.length} itens em ${sw.elapsedMilliseconds}ms',
      );
      setState(() {
        _currentItems = items;
        _isItemsLoading = false;
      });
      _flushPendingGridFocus();
    } catch (e) {
      if (!mounted || _itemRequestToken != currentToken) return;
      setState(() {
        _isItemsLoading = false;
        _itemsError = e.toString();
      });
      _flushPendingGridFocus();
    }
  }

  Future<void> _revalidateCategoryInBackground(String categoryId, int token) async {
    try {
      List<dynamic> fresh;
      switch (_currentType) {
        case XtreamCatalogType.live:
          fresh = await _service!.fetchLiveStreams(categoryId: categoryId, forceRefresh: true);
          break;
        case XtreamCatalogType.movies:
          fresh = await _service!.fetchVodStreams(categoryId: categoryId, forceRefresh: true);
          break;
        case XtreamCatalogType.series:
          fresh = await _service!.fetchSeries(categoryId: categoryId, forceRefresh: true);
          break;
      }
      if (!mounted || _itemRequestToken != token || fresh.isEmpty) return;

      fresh = _excludeRestrictedAllItems(fresh, categoryId);
      if (mounted && _itemRequestToken == token) {
        setState(() {
          _currentItems = fresh;
        });
      }
    } catch (e) {
      debugPrint('[STALE-WHILE-REVALIDATE] Revalidação silenciosa para "$categoryId" preservou cache existente: $e');
    }
  }

  Set<String> _globalSearchRestrictedCategoryIds() {
    final out = <String>{..._restrictedCategoryIds()};
    if (!PinService.instance.isPinSet ||
        UserProfileService.instance.currentProfile.isKids) {
      for (final c in _categories) {
        if (c.id == 'all' || c.id == 'favorites') continue;
        if (XtreamCatalogScreen.isAdultCategory(c.name) ||
            PinService.instance.isAdultCategory(c.name)) {
          out.add(c.id);
        }
      }
    }
    return out;
  }

  static String _normalizeSearchText(String text) {
    return SeriesIdentityVerifier.stripDiacritics(text)
        .toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}\s]+', unicode: true), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  List<XtreamVodStream> _filterVodListGlobally(
    Iterable<XtreamVodStream> source,
    String query, {
    required Set<String> restrictedCatIds,
  }) {
    final normQ = _normalizeSearchText(query);
    if (normQ.isEmpty) return const [];

    final isKids = UserProfileService.instance.currentProfile.isKids;
    final prefixMatches = <XtreamVodStream>[];
    final containsMatches = <XtreamVodStream>[];
    final seenIds = <int>{};

    for (final m in source) {
      if (m.streamId <= 0 || !seenIds.add(m.streamId)) continue;
      if (restrictedCatIds.contains(m.categoryId)) continue;
      if (isKids && XtreamCatalogScreen.isAdultCategory(m.name)) continue;
      final normName = _normalizeSearchText(m.name);
      if (normName.startsWith(normQ)) {
        prefixMatches.add(m);
      } else if (normName.contains(normQ)) {
        containsMatches.add(m);
      }
    }
    return [...prefixMatches, ...containsMatches];
  }

  List<XtreamSeriesItem> _filterSeriesListGlobally(
    Iterable<XtreamSeriesItem> source,
    String query, {
    required Set<String> restrictedCatIds,
  }) {
    final normQ = _normalizeSearchText(query);
    if (normQ.isEmpty) return const [];

    final isKids = UserProfileService.instance.currentProfile.isKids;
    final prefixMatches = <XtreamSeriesItem>[];
    final containsMatches = <XtreamSeriesItem>[];
    final seenIds = <int>{};

    for (final s in source) {
      if (s.seriesId <= 0 || !seenIds.add(s.seriesId)) continue;
      if (restrictedCatIds.contains(s.categoryId)) continue;
      if (isKids && XtreamCatalogScreen.isAdultCategory(s.name)) continue;
      final normName = _normalizeSearchText(s.name);
      if (normName.startsWith(normQ)) {
        prefixMatches.add(s);
      } else if (normName.contains(normQ)) {
        containsMatches.add(s);
      }
    }
    return [...prefixMatches, ...containsMatches];
  }

  void _onSearchChanged(String rawQuery) {
    final trimmed = rawQuery.trim();

    if (!_supportsGlobalTabSearch) {
      setState(() {
        _searchQuery = rawQuery;
      });
      return;
    }

    // Pesquisa global em TODOS os filmes (aba Filmes) ou TODAS as séries (aba Séries),
    // preservando a categoria selecionada sem misturar tipos de conteúdo.
    if (trimmed.isEmpty) {
      _globalSearchDebounce?.cancel();
      _globalSearchGeneration++;
      final restoredCat = _categoryBeforeGlobalSearch;
      _categoryBeforeGlobalSearch = null;
      _invalidateMemoizedFilter();
      setState(() {
        _searchQuery = '';
        _globalCatalogSearchResults = null;
        _isGlobalCatalogSearching = false;
        _globalSearchError = null;
        if (restoredCat != null && restoredCat != _selectedCategoryId) {
          _selectedCategoryId = restoredCat;
        }
      });
      return;
    }

    _categoryBeforeGlobalSearch ??= _selectedCategoryId;
    final restricted = _globalSearchRestrictedCategoryIds();
    final bool isMovies = _currentType == XtreamCatalogType.movies;

    final List<dynamic>? cachedAll = isMovies
        ? _service?.cachedAllVodStreams
        : _service?.cachedAllSeries;
    final List<dynamic> interim = isMovies
        ? _filterVodListGlobally(
            _service?.cachedAllVodStreams ??
                _service?.getAllCachedVodUnionSync() ??
                const <XtreamVodStream>[],
            trimmed,
            restrictedCatIds: restricted,
          )
        : _filterSeriesListGlobally(
            _service?.cachedAllSeries ??
                _service?.getAllCachedSeriesUnionSync() ??
                const <XtreamSeriesItem>[],
            trimmed,
            restrictedCatIds: restricted,
          );

    _invalidateMemoizedFilter();
    _resetContentScrollToTop();
    setState(() {
      _searchQuery = rawQuery;
      _globalCatalogSearchResults = interim;
      _globalSearchError = null;
      _isGlobalCatalogSearching = _service != null && cachedAll == null;
    });

    if (_service == null || cachedAll != null) return;

    _globalSearchDebounce?.cancel();
    final gen = ++_globalSearchGeneration;
    _globalSearchDebounce = Timer(const Duration(milliseconds: 250), () async {
      if (!mounted || gen != _globalSearchGeneration) return;
      try {
        final List<dynamic> ranked;
        if (isMovies) {
          final allMovies = await _service!.fetchVodStreams(categoryId: 'all');
          if (!mounted || gen != _globalSearchGeneration || _searchQuery.trim().isEmpty) {
            return;
          }
          ranked = _filterVodListGlobally(
            allMovies,
            _searchQuery.trim(),
            restrictedCatIds: _globalSearchRestrictedCategoryIds(),
          );
        } else {
          final allSeries = await _service!.fetchSeries(categoryId: 'all');
          if (!mounted || gen != _globalSearchGeneration || _searchQuery.trim().isEmpty) {
            return;
          }
          ranked = _filterSeriesListGlobally(
            allSeries,
            _searchQuery.trim(),
            restrictedCatIds: _globalSearchRestrictedCategoryIds(),
          );
        }
        _invalidateMemoizedFilter();
        setState(() {
          _globalCatalogSearchResults = ranked;
          _isGlobalCatalogSearching = false;
          _globalSearchError = null;
        });
        _flushPendingGridFocus();
      } catch (_) {
        if (!mounted || gen != _globalSearchGeneration) return;
        setState(() {
          _isGlobalCatalogSearching = false;
          _globalSearchError = 'Exibindo resultados parciais em cache';
        });
        _flushPendingGridFocus();
      }
    });
  }

  void _resetContentScrollToTop() {
    if (_gridScrollController.hasClients && _gridScrollController.offset > 0) {
      _gridScrollController.jumpTo(0);
    }
    if (_channelScrollController.hasClients &&
        _channelScrollController.offset > 0) {
      _channelScrollController.jumpTo(0);
    }
  }

  void _flushPendingGridFocus() {
    if (!_pendingFocusGrid) return;
    _pendingFocusGrid = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_isItemsLoading && !(_isGlobalCatalogSearching && _filteredItems.isEmpty)) {
        _focusContentGridFirstItem();
      }
    });
  }

  bool _isFocusableNodeActive(FocusNode node) {
    final ctx = node.context;
    if (ctx == null || !ctx.mounted || !node.canRequestFocus) {
      return false;
    }
    final ro = ctx.findRenderObject();
    return ro != null && ro.attached;
  }

  bool _focusFirstDescendantInGrid() {
    FocusNode? bestVisible;
    double bestTop = double.infinity;
    double bestLeft = double.infinity;
    FocusNode? fallbackNode;

    for (final node in _gridContainerFocusNode.traversalDescendants) {
      if (node == _miniPlayerFocusNode ||
          node.ancestors.contains(_miniPlayerFocusNode)) {
        continue;
      }
      if (!_isFocusableNodeActive(node)) continue;
      fallbackNode ??= node;
      final ro = node.context!.findRenderObject();
      if (ro is RenderBox && ro.hasSize) {
        final topLeft = ro.localToGlobal(Offset.zero);
        if (topLeft.dy >= -8 && topLeft.dx >= 0) {
          if (topLeft.dy < bestTop - 10 ||
              ((topLeft.dy - bestTop).abs() <= 10 && topLeft.dx < bestLeft)) {
            bestTop = topLeft.dy;
            bestLeft = topLeft.dx;
            bestVisible = node;
          }
        }
      }
    }

    final target = bestVisible ?? fallbackNode;
    if (target == null) return false;
    target.requestFocus();
    return true;
  }

  void _focusContentGridFirstItem({int retries = 2}) {
    if (!mounted) return;
    if (_isItemsLoading || (_isGlobalCatalogSearching && _filteredItems.isEmpty)) {
      _pendingFocusGrid = true;
      return;
    }
    if (_isFocusableNodeActive(_firstContentFocusNode)) {
      _firstContentFocusNode.requestFocus();
      return;
    }
    if (_focusFirstDescendantInGrid()) {
      return;
    }
    _resetContentScrollToTop();
    if (retries > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _focusContentGridFirstItem(retries: retries - 1);
      });
    }
  }

  void _openMiniPlayerFullscreen() {
    if (!mounted || _activeLiveStream == null) return;
    if (!_isFullscreen) {
      _toggleFullscreen();
    }
  }

  void _focusMiniPlayer() {
    if (!mounted || _activeLiveStream == null) return;
    final current = FocusManager.instance.primaryFocus;
    if (current != null &&
        current != _miniPlayerFocusNode &&
        !_miniPlayerFocusNode.descendants.contains(current)) {
      _lastFocusedLiveChannelNode = current;
    }
    if (_isFocusableNodeActive(_miniPlayerFocusNode)) {
      _miniPlayerFocusNode.requestFocus();
    }
  }

  void _returnFocusFromMiniPlayer() {
    if (!mounted) return;
    final saved = _lastFocusedLiveChannelNode;
    if (saved != null && _isFocusableNodeActive(saved)) {
      saved.requestFocus();
      return;
    }
    _focusContentGridFirstItem();
  }

  void _focusSelectedSidebarCategory() {
    if (!mounted) return;
    _pendingFocusGrid = false;
    final targetCat = _categories.any((c) => c.id == _focusedCategoryId)
        ? _focusedCategoryId
        : _selectedCategoryId;
    if (!_isSidebarVisible) {
      setState(() => _isSidebarVisible = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _sidebarKey.currentState?.focusCategory(targetCat);
        }
      });
      return;
    }
    _sidebarKey.currentState?.focusCategory(_selectedCategoryId);
  }

  List<XtreamCategory> get _visibleCategories {
    List<XtreamCategory> list = _categories;
    final hidden = HiddenCategoriesService.instance.getHiddenCategories(_accountKey);
    if (hidden.isNotEmpty) {
      list = _categories.where((cat) {
        if (cat.id == 'all' || cat.id == 'favorites') return true;
        return !hidden.contains(cat.id) && !hidden.contains(cat.name.trim());
      }).toList();
    }

    return list.map((cat) {
      int? count;
      if (cat.id == 'all') {
        count = _currentType == XtreamCatalogType.live
            ? _service?.totalLiveCount
            : (_currentType == XtreamCatalogType.movies
                ? _service?.totalVodCount
                : _service?.totalSeriesCount);
      } else if (cat.id == 'favorites') {
        count = FavoritesService.instance.getFavoriteIdsSync(scopeKey: _accountKey, type: _favoriteType).length;
      } else {
        count = _currentType == XtreamCatalogType.live
            ? _service?.getCategoryLiveCount(cat.id)
            : (_currentType == XtreamCatalogType.movies
                ? _service?.getCategoryVodCount(cat.id)
                : _service?.getCategorySeriesCount(cat.id));
      }
      return cat.copyWith(itemCount: count);
    }).toList();
  }

  String _buildRestrictionSignature() {
    final hidden = HiddenCategoriesService.instance.getHiddenCategories(_accountKey);
    return '${UserProfileService.instance.currentProfile.id}|'
        '${UserProfileService.instance.currentProfile.isKids}|'
        '${PinService.instance.isPinSet}|'
        '${PinService.instance.isAdultContentHidden}|'
        '${PinService.instance.lockedCategories.length}|'
        '${hidden.length}';
  }

  List<dynamic> get _filteredItems {
    final trimmedQ = _searchQuery.trim();
    final restrictionSig = _buildRestrictionSignature();
    final usingGlobalSearch =
        _supportsGlobalTabSearch &&
        trimmedQ.isNotEmpty &&
        _globalCatalogSearchResults != null;

    if (_memoFilteredItems != null &&
        identical(_memoSourceItems, _currentItems) &&
        identical(_memoGlobalSearchResults, _globalCatalogSearchResults) &&
        _memoQuery == _searchQuery &&
        _memoCatId == _selectedCategoryId &&
        _memoRestrictionSig == restrictionSig) {
      return _memoFilteredItems!;
    }

    late final List<dynamic> computed;
    if (usingGlobalSearch) {
      computed = _globalCatalogSearchResults!;
    } else {
      final hidden = _currentType == XtreamCatalogType.live
          ? HiddenCategoriesService.instance.getHiddenCategories(_accountKey)
          : const <String>{};

      final items = _currentItems.where((item) {
        if (_currentType == XtreamCatalogType.live && item is XtreamLiveStream) {
          // Preserva favoritos existentes mesmo que sua categoria original esteja oculta
          if (_selectedCategoryId != 'favorites' && hidden.isNotEmpty) {
            if (hidden.contains(item.categoryId) ||
                hidden.contains(_getCategoryName(item.categoryId).trim())) {
              return false;
            }
          }
        }
        return true;
      }).toList();

      if (trimmedQ.isEmpty) {
        computed = items;
      } else {
        final q = _normalizeSearchText(trimmedQ);
        computed = items.where((item) {
          final String name;
          if (item is XtreamLiveStream) {
            name = item.name;
          } else if (item is XtreamVodStream) {
            name = item.name;
          } else if (item is XtreamSeriesItem) {
            name = item.name;
          } else {
            return false;
          }
          return _normalizeSearchText(name).contains(q);
        }).toList();
      }
    }

    _memoSourceItems = _currentItems;
    _memoGlobalSearchResults = _globalCatalogSearchResults;
    _memoQuery = _searchQuery;
    _memoCatId = _selectedCategoryId;
    _memoRestrictionSig = restrictionSig;
    _memoFilteredItems = computed;
    return computed;
  }

  Future<void> _toggleLiveFavorite(XtreamLiveStream stream) async {
    final item = FavoriteItem.fromLiveStream(
      accountKey: _accountKey,
      stream: stream,
    );
    final wasFav = FavoritesService.instance.isFavorite(
      scopeKey: _accountKey,
      type: FavoriteType.live,
      id: item.id,
    );
    await FavoritesService.instance.toggleFavorite(item);
    if (!mounted) return;
    AppToastService.instance.show(
      context,
      message: !wasFav ? 'Adicionado aos favoritos' : 'Removido dos favoritos',
      duration: const Duration(seconds: 2),
      icon: !wasFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
      accentColor: !wasFav ? const Color(0xFFEF5350) : AppColors.focusCyan,
    );
  }

  String _getCategoryName(String categoryId) {
    for (final cat in _categories) {
      if (cat.id == categoryId) return cat.name;
    }
    return '';
  }

  void _onPlayerStateChanged() {
    final c = _playerController;
    if (c == null || !mounted) return;
    final val = c.value;

    if (val.isPlaying) {
      DeviceUtils.updateScreenKeepAlive(shouldKeepOn: true);
      _stabilityManager.metrics?.markFirstFrame();
    }

    if (val.hasError && _playerError == null) {
      final details = PlayerDiagnostics.analyzeError(val.errorDescription ?? 'Falha na transmissão do canal.');
      PlayerDiagnostics.log('ERROR', 'Controller disparou erro em canal ao vivo: ${details.technicalSummary}');
      PlayerDiagnostics.logDiagnosticDetails(details);
      PlayerDiagnostics.log('ERROR_NAME', details.errorCodeName ?? 'N/D');
      PlayerDiagnostics.log('CAUSE', '${details.causeClass ?? 'N/D'}: ${details.causeMessage ?? 'N/D'}');
      PlayerDiagnostics.log('STATE', 'hasError=true, isPlaying=${val.isPlaying}, isBuffering=${val.isBuffering}');
      _stabilityManager.clearOpenWatchdog();
      _stabilityManager.metrics?.markError(details.shortUiMessage);
      setState(() {
        _playerError = details.shortUiMessage;
        _isPlayerLoading = false;
        _isPlayerBuffering = false;
      });
      _stabilityManager.scheduleRetry(details.shortUiMessage);
    } else if (val.isBuffering != _isPlayerBuffering) {
      if (val.isBuffering) {
        _stabilityManager.metrics?.markBufferingStart();
      } else {
        _stabilityManager.metrics?.markBufferingEnd();
      }
      _isPlayerBuffering = val.isBuffering;
      // Não dispara setState() na tela inteira do catálogo durante micro-buffering,
      // pois o LivePlayerView gerencia e debouça o indicador localmente, prevenindo
      // travamentos de 0,5s na thread principal da interface.
    }
  }

  Future<void> _playLiveChannel(XtreamLiveStream stream, {bool keepFullscreen = false}) async {
    // Requisito: Clicar novamente no canal que já está selecionado abre tela cheia sem reiniciar!
    if (_activeLiveStream?.streamId == stream.streamId &&
        _playerController != null &&
        _playerController!.value.isInitialized) {
      if (!_isFullscreen) {
        _toggleFullscreen();
      }
      return;
    }

    _stabilityManager.setUserPaused(false);
    _stabilityManager.metrics = PlaybackMetrics(
      mediaType: PlaybackMediaType.live,
      title: stream.name,
    );
    _stabilityManager.metrics?.markRequestStart();
    DeviceUtils.updateScreenKeepAlive(shouldKeepOn: true);

    _stabilityManager.resetRetries();

    setState(() {
      _activeLiveStream = stream;
      if (!keepFullscreen && !_isFullscreen) {
        _isFullscreen = false;
      }
      _isPlayerLoading = true;
      _isPlayerBuffering = false;
      _playerError = null;
      _reconnectAttempts = 0;
      _candidateUrls = _service?.buildLiveStreamUrls(stream) ?? [];
      _currentCandidateIndex = 0;
      _currentProgram = null;
      _nextProgram = null;
    });

    if (_candidateUrls.isEmpty) {
      setState(() {
        _isPlayerLoading = false;
        _playerError = 'Não foi possível gerar a URL de transmissão para este canal.';
      });
      return;
    }

    await _initControllerWithUrl(_candidateUrls[_currentCandidateIndex]);
    if (mounted && _activeLiveStream?.streamId == stream.streamId) {
      _fetchEpgForChannel(stream.streamId);
    }
  }

  void _playPreviousChannel() {
    if (_activeLiveStream == null) return;
    final items = _filteredItems.whereType<XtreamLiveStream>().toList();
    if (items.isEmpty) return;
    final currentIndex = items.indexWhere((s) => s.streamId == _activeLiveStream!.streamId);
    if (currentIndex > 0) {
      _playLiveChannel(items[currentIndex - 1], keepFullscreen: _isFullscreen);
    } else if (items.isNotEmpty) {
      _playLiveChannel(items.last, keepFullscreen: _isFullscreen);
    }
  }

  void _playNextChannel() {
    if (_activeLiveStream == null) return;
    final items = _filteredItems.whereType<XtreamLiveStream>().toList();
    if (items.isEmpty) return;
    final currentIndex = items.indexWhere((s) => s.streamId == _activeLiveStream!.streamId);
    if (currentIndex >= 0 && currentIndex < items.length - 1) {
      _playLiveChannel(items[currentIndex + 1], keepFullscreen: _isFullscreen);
    } else if (items.isNotEmpty) {
      _playLiveChannel(items.first, keepFullscreen: _isFullscreen);
    }
  }

  Future<void> _fetchEpgForChannel(int streamId) async {
    if (_service == null) return;
    try {
      final schedule = await EpgService.instance.fetchXtreamChannelEpg(
        streamId: streamId,
        catalogService: _service!,
      );
      if (!mounted || _activeLiveStream?.streamId != streamId) return;
      final newCurrent = schedule?.currentProgram?.title;
      final newNext = schedule?.nextProgram?.title;
      if (_currentProgram != newCurrent || _nextProgram != newNext || _activeSchedule != schedule) {
        setState(() {
          _activeSchedule = schedule;
          _currentProgram = newCurrent;
          _nextProgram = newNext;
        });
      }
    } catch (_) {}
  }

  Future<void> _initControllerWithUrl(String url) async {
    final generation = ++_connectionGeneration;

    // Desconecta o controlador antigo imediatamente sem bloquear com await
    final oldController = _playerController;
    _playerController = null;
    oldController?.removeListener(_onPlayerStateChanged);
    if (oldController != null) {
      oldController.pause().catchError((_) {});
      oldController.dispose().catchError((_) {});
    }

    if (!mounted || generation != _connectionGeneration) return;

    final sanitizedDisplay = UrlSanitizer.sanitize(url);
    final isMpegTs = PlayerStabilityManager.isMpegTsUrl(url);
    _stabilityManager.isMpegTsStream = isMpegTs;

    PlayerDiagnostics.log('REQUEST', 'Tipo=AO VIVO, ID=${_activeLiveStream?.streamId}, Nome="${_activeLiveStream?.name}", Formato=${isMpegTs ? "TS" : "HLS/Outro"}, Rota=${_currentCandidateIndex + 1}/${_candidateUrls.length}');
    PlayerDiagnostics.log('MEDIA_ITEM', 'URL: $sanitizedDisplay');
    PlayerDiagnostics.log('PREPARE', 'Iniciando controller.initialize() [gen=$generation, timeout=15s]');

    final uri = Uri.parse(url);
    final controller = VideoPlayerController.networkUrl(
      uri,
      videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
      httpHeaders: const {
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) PlayerTV/1.0',
      },
    );

    if (!mounted || generation != _connectionGeneration) {
      controller.dispose().catchError((_) {});
      return;
    }

    _playerController = controller;
    controller.addListener(_onPlayerStateChanged);

    _stabilityManager.startOpenWatchdog(() {
      if (mounted && generation == _connectionGeneration && _playerController == controller && _isPlayerLoading) {
        PlayerDiagnostics.log('TIMEOUT', 'Watchdog de 15s expirou antes do STATE_READY para canal ao vivo');
        setState(() {
          _isPlayerLoading = false;
          _playerError = 'Tempo limite de conexão excedido. Tentando reconectar...';
        });
        _stabilityManager.scheduleRetry('Timeout na conexão inicial');
      }
    });

    try {
      await controller.initialize().timeout(const Duration(seconds: 15));
      if (!mounted || generation != _connectionGeneration || _playerController != controller) {
        // Canal foi trocado enquanto este inicializava: descarta silenciosamente
        controller.pause().catchError((_) {});
        controller.dispose().catchError((_) {});
        return;
      }

      _stabilityManager.clearOpenWatchdog();
      _stabilityManager.metrics?.markConnectionEstablished();
      _stabilityManager.metrics?.markPlayerInitialized();
      _stabilityManager.startStallMonitoring(controller, isMpegTs: isMpegTs);

      PlayerDiagnostics.log('STATE', 'STATE_READY | Resolução: ${controller.value.size.width.toInt()}x${controller.value.size.height.toInt()}');
      await controller.play();
      if (!mounted || generation != _connectionGeneration || _playerController != controller) {
        controller.pause().catchError((_) {});
        controller.dispose().catchError((_) {});
        return;
      }
      PlayerDiagnostics.log('PLAY', 'controller.play() acionado com sucesso (Live TV)');

      DeviceUtils.setPipState(enabled: true);
      DeviceUtils.updateScreenKeepAlive(shouldKeepOn: true);
      setState(() {
        _isPlayerLoading = false;
        _playerError = null;
      });
    } catch (e) {
      if (mounted && generation == _connectionGeneration && _playerController == controller) {
        DeviceUtils.setPipState(enabled: false);
        _stabilityManager.clearOpenWatchdog();

        final probe = await PlayerDiagnostics.probeStreamUrl(url);
        if (generation != _connectionGeneration) return;
        final details = PlayerDiagnostics.analyzeError(e, probe: probe);

        PlayerDiagnostics.log('ERROR', 'Falha ao inicializar canal ao vivo: ${details.technicalSummary}');
        PlayerDiagnostics.logDiagnosticDetails(details);
        PlayerDiagnostics.log('ERROR_CODE', '${details.errorCode ?? 'N/D'}');
        PlayerDiagnostics.log('ERROR_NAME', details.errorCodeName ?? 'N/D');
        PlayerDiagnostics.log('CAUSE', '${details.causeClass ?? 'N/D'}: ${details.causeMessage ?? 'N/D'}');
        if (probe.statusCode != null) {
          PlayerDiagnostics.log('HTTP_STATUS', '${probe.statusCode} | Content-Type: ${probe.contentType ?? 'N/D'}');
        }

        // Tentativa de rota/extensão alternativa caso exista
        if (_currentCandidateIndex + 1 < _candidateUrls.length) {
          _currentCandidateIndex++;
          PlayerDiagnostics.log('RETRY_ROUTE', 'Tentando formato alternativo index $_currentCandidateIndex...');
          await _initControllerWithUrl(_candidateUrls[_currentCandidateIndex]);
          return;
        }

        setState(() {
          _isPlayerLoading = false;
          _playerError = details.shortUiMessage;
        });
        _stabilityManager.scheduleRetry(details.shortUiMessage);
      }
    }
  }

  void _togglePlayPause() {
    final c = _playerController;
    if (c == null || !c.value.isInitialized) return;
    if (c.value.isPlaying) {
      _stabilityManager.setUserPaused(true);
      c.pause();
      DeviceUtils.setPipState(enabled: false);
      DeviceUtils.updateScreenKeepAlive(shouldKeepOn: false);
    } else {
      _stabilityManager.setUserPaused(false);
      c.play();
      DeviceUtils.setPipState(enabled: true);
      DeviceUtils.updateScreenKeepAlive(shouldKeepOn: true);
    }
    setState(() {});
  }

  void _toggleFullscreen() {
    setState(() {
      _isFullscreen = !_isFullscreen;
    });
    if (_isFullscreen) {
      DeviceUtils.setVideoOrientation();
    } else {
      DeviceUtils.restoreOrientation();
    }
  }

  void _handleBackFromFullscreen() {
    if (_isBackDebounced || _isExitingFullscreen) return;
    _isBackDebounced = true;
    _isExitingFullscreen = true;
    _backDebounceTimer?.cancel();
    _backDebounceTimer = Timer(const Duration(milliseconds: 500), () {
      _isBackDebounced = false;
      _isExitingFullscreen = false;
    });
    _toggleFullscreen();
    _restoreActiveChannelVisibility();
  }

  void _restoreActiveChannelVisibility() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_activeLiveStream != null) {
        final items = _filteredItems;
        final idx = items.indexWhere(
          (it) => it is XtreamLiveStream && it.streamId == _activeLiveStream!.streamId,
        );
        if (idx >= 0 && _channelScrollController.hasClients) {
          final targetOffset = (idx * 78.0 - 80.0).clamp(
            0.0,
            _channelScrollController.position.maxScrollExtent,
          );
          _channelScrollController.animateTo(
            targetOffset,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
          );
        }
      }
      if (!_isFullscreen) {
        _returnFocusFromMiniPlayer();
      }
    });
  }

  void _onChannelFocusChanged(XtreamLiveStream stream) {
    if (_focusedLiveStream?.streamId == stream.streamId) return;

    _epgDebounceTimer?.cancel();
    final token = ++_epgRequestToken;

    setState(() {
      _focusedLiveStream = stream;
    });

    // 1. Verifica cache síncrono no EpgService
    final cached = EpgService.instance.getXtreamCachedSchedule(stream.streamId);
    if (cached != null) {
      if (mounted && _epgRequestToken == token) {
        setState(() {
          _focusedSchedule = cached;
          _isEpgLoading = false;
        });
      }
      return;
    }

    // 2. Limpa dados antigos do canal anterior
    setState(() {
      _focusedSchedule = null;
      _isEpgLoading = true;
    });

    // 3. Debounce de 250ms para navegação rápida
    _epgDebounceTimer = Timer(const Duration(milliseconds: 250), () async {
      if (!mounted || _service == null || _epgRequestToken != token) return;
      try {
        final schedule = await EpgService.instance.fetchXtreamChannelEpg(
          streamId: stream.streamId,
          catalogService: _service!,
        );
        if (mounted && _epgRequestToken == token && _focusedLiveStream?.streamId == stream.streamId) {
          setState(() {
            _focusedSchedule = schedule;
            _isEpgLoading = false;
          });
        }
      } catch (_) {
        if (mounted && _epgRequestToken == token) {
          setState(() {
            _isEpgLoading = false;
          });
        }
      }
    });
  }

  Future<void> _closeMiniPlayer() async {
    final hadMiniFocus =
        _miniPlayerFocusNode.hasFocus || _miniPlayerFocusNode.hasPrimaryFocus;
    _stabilityManager.setUserPaused(false);
    _stabilityManager.pauseMonitoring();
    DeviceUtils.setPipState(enabled: false);
    DeviceUtils.updateScreenKeepAlive(shouldKeepOn: false, immediate: true);
    _stabilityManager.clearOpenWatchdog();
    _stabilityManager.resetRetries();
    final oldController = _playerController;
    _playerController = null;
    oldController?.removeListener(_onPlayerStateChanged);
    await oldController?.pause();
    await oldController?.dispose();

    if (mounted) {
      final savedChannelFocus = _lastFocusedLiveChannelNode;
      _lastFocusedLiveChannelNode = null;
      setState(() {
        _activeLiveStream = null;
        _activeSchedule = null;
        _isFullscreen = false;
        _playerError = null;
        _isPlayerLoading = false;
        _isPlayerBuffering = false;
      });
      DeviceUtils.restoreOrientation();
      if (hadMiniFocus) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (savedChannelFocus != null &&
              _isFocusableNodeActive(savedChannelFocus)) {
            savedChannelFocus.requestFocus();
          } else {
            _focusContentGridFirstItem();
          }
        });
      }
    }
  }

  Future<void> _retryPlayback() async {
    if (_activeLiveStream == null || !mounted) return;
    final c = _playerController;
    if (c != null && c.value.isInitialized && c.value.isPlaying && _playerError == null) {
      debugPrint('[PLAYER] Reprodução ativa e saudável, ignorando reconexão redundante.');
      return;
    }
    _stabilityManager.clearOpenWatchdog();

    // Tenta soft recovery antes de descartar o controlador apenas se o fluxo NÃO for MPEG-TS,
    // se o controlador ainda estiver vivo e se ainda não estivermos no meio de um ciclo de retries ativo
    if (!_stabilityManager.isMpegTsStream &&
        c != null &&
        c.value.isInitialized &&
        !c.value.hasError &&
        _stabilityManager.retryCount == 0) {
      debugPrint('[PLAYER] Tentando recuperação suave (soft recovery)...');
      final ok = await _stabilityManager.attemptSoftRecovery(c);
      if (ok && mounted) {
        setState(() {
          _playerError = null;
          _isPlayerLoading = false;
          _isPlayerBuffering = false;
        });
        _stabilityManager.startStallMonitoring(c, isMpegTs: _stabilityManager.isMpegTsStream);
        return;
      }
    }

    // Se tentativas consecutivas na URL atual falharem e houver formato alternativo (ex: .ts -> .m3u8),
    // tenta o formato alternativo com segurança a partir da segunda tentativa de reconexão
    if (_reconnectAttempts >= 1 && _candidateUrls.length > 1) {
      _currentCandidateIndex = (_currentCandidateIndex + 1) % _candidateUrls.length;
      debugPrint('[PLAYER] Tentando formato alternativo: candidato $_currentCandidateIndex de ${_candidateUrls.length}');
    }

    setState(() {
      _reconnectAttempts++;
      _isPlayerLoading = true;
      _playerError = null;
    });
    debugPrint('[PLAYER] Reconectando com novo controlador (tentativa $_reconnectAttempts)...');
    if (_candidateUrls.isNotEmpty) {
      await _initControllerWithUrl(_candidateUrls[_currentCandidateIndex]);
    }
  }

  void _onItemTap(dynamic item) {
    if (_currentType == XtreamCatalogType.live && item is XtreamLiveStream) {
      _playLiveChannel(item);
      return;
    }

    if (_currentType == XtreamCatalogType.movies && item is XtreamVodStream && _service != null) {
      final accountKey = PlaybackProgressService.buildAccountKey(
        _service!.serverUrl,
        _service!.username,
      );
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => VodDetailScreen(
            movie: item,
            catalogService: _service!,
            accountKey: accountKey,
          ),
        ),
      ).then((_) {
        DeviceUtils.restoreOrientation();
        if (mounted) setState(() {});
      });
      return;
    }

    if (_currentType == XtreamCatalogType.series && item is XtreamSeriesItem && _service != null) {
      final accountKey = PlaybackProgressService.buildAccountKey(
        _service!.serverUrl,
        _service!.username,
      );
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SeriesDetailScreen(
            series: item,
            catalogService: _service!,
            accountKey: accountKey,
          ),
        ),
      ).then((_) {
        DeviceUtils.restoreOrientation();
        if (mounted) setState(() {});
      });
      return;
    }

    final String name = (item is XtreamSeriesItem)
        ? item.name
        : item.toString();

    AppToastService.instance.show(
      context,
      message: 'A reprodução de "$name" será disponibilizada na próxima etapa.',
      duration: const Duration(seconds: 2),
      icon: Icons.info_outline_rounded,
      accentColor: _accentColor,
    );
  }

  Future<void> _openGuideForActiveStream() async {
    if (_service == null || _activeLiveStream == null) return;
    final schedule = await EpgService.instance.fetchXtreamChannelEpg(
      streamId: _activeLiveStream!.streamId,
      catalogService: _service!,
    );
    if (!mounted) return;
    EpgGuideDialog.show(
      context,
      channelName: _activeLiveStream!.name,
      channelLogo: _activeLiveStream!.streamIcon,
      schedule: schedule,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 0. Modo Picture-in-Picture: exibe o player ocupando 100% da janela flutuante
    if (DeviceUtils.isPipMode.value && _currentType == XtreamCatalogType.live && _activeLiveStream != null) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: _buildLivePlayerWidget(isFullscreen: true),
      );
    }

    // 1. Modo Normal ou Tela Cheia Unificado com suporte a controle remoto e dois passos no Voltar
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || _isBackDebounced || _isExitingFullscreen) return;

        // Se estiver em tela cheia de TV ao vivo:
        if (_isFullscreen && _currentType == XtreamCatalogType.live && _activeLiveStream != null) {
          if (_livePlayerKey.currentState?.isMiniGuideOpen ?? false) {
            _livePlayerKey.currentState?.closeMiniGuide();
            return;
          }
          // Primeiro toque em Voltar com controles visíveis fecha apenas os controles
          if (_livePlayerKey.currentState?.isControlsVisible ?? false) {
            _livePlayerKey.currentState?.hideControls();
            return;
          }
          // Segundo toque (ou controles já ocultos): sai da tela cheia, restaura foco e posição do canal
          _handleBackFromFullscreen();
          return;
        }

        if (_searchQuery.isNotEmpty || _searchController.text.isNotEmpty) {
          _sidebarKey.currentState?.exitSearchEditing();
          _searchController.clear();
          _onSearchChanged('');
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              _resetContentScrollToTop();
              _sidebarKey.currentState?.focusCategory(_selectedCategoryId);
            }
          });
          return;
        }

        if (_currentType == XtreamCatalogType.live && _activeLiveStream != null) {
          _closeMiniPlayer();
          return;
        }

        Navigator.of(context).pop();
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF070F18),
        appBar: _isFullscreen
            ? null
            : AppBar(
                toolbarHeight: DeviceUtils.isTv ? 48 : null,
                backgroundColor: const Color(0xFF0A141D),
                title: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(_icon, color: _accentColor, size: 22),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        _title,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFFF5F8FC),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                actions: [
                  IconButton(
                    tooltip: 'Atualizar',
                    icon: Icon(Icons.refresh_rounded, color: _accentColor),
                    onPressed: () {
                      _globalSearchDebounce?.cancel();
                      _globalSearchGeneration++;
                      _service?.clearCache();
                      if (_searchQuery.trim().isNotEmpty) {
                        _searchController.clear();
                        setState(() {
                          _searchQuery = '';
                          _globalCatalogSearchResults = null;
                          _isGlobalCatalogSearching = false;
                          _globalSearchError = null;
                          _categoryBeforeGlobalSearch = null;
                        });
                      }
                      _loadCategories(forceRefresh: true);
                    },
                  ),
                ],
              ),
        body: _isFullscreen && _currentType == XtreamCatalogType.live && _activeLiveStream != null
            ? Container(
                color: Colors.black,
                child: _buildLivePlayerWidget(isFullscreen: true),
              )
            : SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isCompact = constraints.maxWidth < 600;
              final isLandscape = constraints.maxWidth > constraints.maxHeight;
              final showMini = _currentType == XtreamCatalogType.live && _activeLiveStream != null;

              Widget catalogContent;
              if (_isInitLoading) {
                catalogContent = Center(
                  child: CircularProgressIndicator(
                    valueColor: AlwaysStoppedAnimation<Color>(_accentColor),
                  ),
                );
              } else if (_initError != null) {
                catalogContent = _buildInitError();
              } else if (isLandscape && _currentType == XtreamCatalogType.live) {
                final channelListWidth = (constraints.maxWidth * 0.35).clamp(320.0, 420.0);
                catalogContent = Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Coluna 2: Cabeçalho da Categoria + Lista de Canais (sem barra horizontal de navegação superior)
                    SizedBox(
                      width: channelListWidth,
                      child: Column(
                        children: [
                          _buildLiveCategoryHeader(),
                          Expanded(child: _buildLiveChannelList()),
                        ],
                      ),
                    ),
                    // Coluna 3: Painel Direito com Mini Player 16:9 + Linha do tempo EPG
                    Expanded(
                      child: _buildLiveEpgAndPlayerPanel(),
                    ),
                  ],
                );
              } else {
                catalogContent = Column(
                  children: [
                    if (showMini)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                        child: _buildInteractiveMiniPlayer(),
                      ),
                    Expanded(child: _buildMainContent()),
                  ],
                );
              }

              return Stack(
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_isSidebarVisible)
                        FocusTraversalGroup(
                          child: CatalogSidebar(
                            key: _sidebarKey,
                            categories: _visibleCategories,
                            selectedCategoryId: _selectedCategoryId,
                            searchQuery: _searchQuery,
                            searchHint: _currentType == XtreamCatalogType.movies
                                ? 'Buscar em todos os filmes...'
                                : (_currentType == XtreamCatalogType.series
                                    ? 'Buscar em todas as séries...'
                                    : 'Buscar...'),
                            searchController: _searchController,
                            onCategoryFocused: (catId) {
                              _focusedCategoryId = catId;
                            },
                            onFocusContentGrid: _focusContentGridFirstItem,
                            onSearchChanged: _onSearchChanged,
                            onCategorySelected: (catId) {
                              _sidebarKey.currentState?.exitSearchEditing();
                              final hadSearch = _searchQuery.isNotEmpty ||
                                  _searchController.text.isNotEmpty;
                              if (_selectedCategoryId != catId || hadSearch) {
                                _globalSearchDebounce?.cancel();
                                _globalSearchGeneration++;
                                if (hadSearch) {
                                  _searchController.clear();
                                }
                                _lastFocusedLiveChannelNode = null;
                                _resetContentScrollToTop();
                                _invalidateMemoizedFilter();
                                setState(() {
                                  _searchQuery = '';
                                  _globalCatalogSearchResults = null;
                                  _isGlobalCatalogSearching = false;
                                  _globalSearchError = null;
                                  _categoryBeforeGlobalSearch = null;
                                  _selectedCategoryId = catId;
                                  _focusedCategoryId = catId;
                                });
                                _loadItemsForCategory(catId);
                              } else {
                                _focusContentGridFirstItem();
                              }
                            },
                            onHomeTap: () => Navigator.of(context).pop(),
                            onCloseTap: isCompact
                                ? () => setState(() => _isSidebarVisible = false)
                                : null,
                            accentColor: _accentColor,
                            isCompact: isCompact,
                            isLoading: _isInitLoading,
                          ),
                        ),
                      Expanded(
                        child: Focus(
                          focusNode: _gridContainerFocusNode,
                          canRequestFocus: false,
                          skipTraversal: true,
                          child: FocusTraversalGroup(
                            child: catalogContent,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (!_isSidebarVisible && isCompact)
                    Positioned(
                      left: 0,
                      top: 12,
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          key: const Key('btn_expand_sidebar'),
                          onTap: () => setState(() => _isSidebarVisible = true),
                          borderRadius: const BorderRadius.horizontal(right: Radius.circular(8)),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                            decoration: BoxDecoration(
                              color: const Color(0xFF141D2D),
                              borderRadius: const BorderRadius.horizontal(right: Radius.circular(8)),
                              border: Border.all(color: const Color(0xFF1E283D)),
                            ),
                            child: const Icon(
                              Icons.chevron_right_rounded,
                              size: 20,
                              color: Color(0xFF94A3B8),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildLivePlayerWidget({required bool isFullscreen}) {
    return LivePlayerView(
      key: _livePlayerKey,
      controller: _playerController,
      channelName: _activeLiveStream!.name,
      channelLogo: _activeLiveStream!.streamIcon,
      groupTitle: _getCategoryName(_activeLiveStream!.categoryId),
      isFullscreen: isFullscreen,
      isLoading: _isPlayerLoading,
      isBuffering: _isPlayerBuffering,
      errorMessage: _playerError,
      fitMode: _fitMode,
      onFitModeChanged: (mode) => setState(() => _fitMode = mode),
      onTogglePlayPause: _togglePlayPause,
      onToggleFullscreen: () =>
          _isFullscreen ? _handleBackFromFullscreen() : _toggleFullscreen(),
      onClose: isFullscreen ? null : _closeMiniPlayer,
      onRetry: _retryPlayback,
      onPreviousChannel: _playPreviousChannel,
      onNextChannel: _playNextChannel,
      currentProgram: _currentProgram,
      nextProgram: _nextProgram,
      onOpenGuide: _openGuideForActiveStream,
      isFavorite: _activeLiveStream != null &&
          FavoritesService.instance.isFavorite(
            scopeKey: _accountKey,
            type: FavoriteType.live,
            id: _activeLiveStream!.streamId.toString(),
          ),
      onToggleFavorite: _activeLiveStream == null
          ? null
          : () async {
              await FavoritesService.instance.toggleFavorite(
                FavoriteItem.fromLiveStream(
                  accountKey: _accountKey,
                  stream: _activeLiveStream!,
                ),
              );
            },
      miniGuideChannels: _filteredItems.asMap().entries.map((entry) {
        final idx = entry.key;
        final item = entry.value;
        if (item is! XtreamLiveStream) {
          return null;
        }
        final isCurrent = _activeLiveStream?.streamId == item.streamId;
        return LiveMiniChannelItem(
          id: item.streamId.toString(),
          name: item.name,
          number: item.num ?? (idx + 1),
          logoUrl: item.streamIcon,
          groupTitle: _getCategoryName(item.categoryId),
          currentProgram: isCurrent ? _currentProgram : null,
          isCurrent: isCurrent,
        );
      }).whereType<LiveMiniChannelItem>().toList(),
      onSelectMiniGuideChannel: (index) {
        final liveStreams = _filteredItems.whereType<XtreamLiveStream>().toList();
        if (index >= 0 && index < liveStreams.length) {
          _playLiveChannel(liveStreams[index], keepFullscreen: true);
        }
      },
    );
  }

  Widget _buildMiniPlayerWidget() => _buildLivePlayerWidget(isFullscreen: false);

  Widget _buildInteractiveMiniPlayer() {
    final active = _activeLiveStream;
    if (active == null) return _buildLivePlaceholderPlayer();
    return LiveMiniPlayerFrame(
      focusNode: _miniPlayerFocusNode,
      channelName: active.name,
      hasError: _playerError != null && !_isPlayerLoading,
      onOpenFullscreen: _openMiniPlayerFullscreen,
      onMoveLeft: _returnFocusFromMiniPlayer,
      onTogglePlayPause: _togglePlayPause,
      child: _buildMiniPlayerWidget(),
    );
  }

  Widget _buildLiveCategoryHeader() {
    final catName = _selectedCategoryId == 'all'
        ? 'Todos os canais'
        : (_selectedCategoryId == 'favorites'
            ? 'Favoritos'
            : _getCategoryName(_selectedCategoryId));
    final count = _filteredItems.length;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: const BoxDecoration(
        color: AppColors.surfaceSecondary,
        border: Border(
          bottom: BorderSide(color: AppColors.borderSubtle, width: 1.0),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 3.5,
            height: 16,
            decoration: BoxDecoration(
              color: AppColors.primary,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              catName.toUpperCase(),
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                letterSpacing: 0.8,
                color: AppColors.textPrimary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: AppColors.background,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.borderSubtle),
            ),
            child: Text(
              '$count ${count == 1 ? 'canal' : 'canais'}',
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: AppColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLiveChannelList() {
    if (_isItemsLoading) {
      return Center(
        child: CircularProgressIndicator(
          valueColor: AlwaysStoppedAnimation<Color>(_accentColor),
        ),
      );
    }
    if (_itemsError != null) {
      return _buildItemsError();
    }
    if (_filteredItems.isEmpty) {
      return _buildEmptyState();
    }

    return ListView.builder(
      controller: _channelScrollController,
      key: const PageStorageKey('xtream_live_channels_list'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      itemCount: _filteredItems.length,
      itemBuilder: (context, index) {
        final item = _filteredItems[index] as XtreamLiveStream;
        final isFav = FavoritesService.instance.isFavorite(
          scopeKey: _accountKey,
          type: FavoriteType.live,
          id: item.streamId.toString(),
        );
        final isCurrent = _activeLiveStream?.streamId == item.streamId;
        return Padding(
          padding: const EdgeInsets.only(bottom: 6.0),
          child: _LiveChannelCard(
            channelNumber: index + 1,
            stream: item,
            accentColor: _accentColor,
            isPlaying: isCurrent,
            autofocus: false,
            focusNode: index == 0 ? _firstContentFocusNode : null,
            onMoveLeft: _focusSelectedSidebarCategory,
            onMoveRight: _activeLiveStream != null ? _focusMiniPlayer : null,
            isFavorite: isFav,
            onFocus: () => _onChannelFocusChanged(item),
            onToggleFavorite: () => _toggleLiveFavorite(item),
            onTap: () => _onItemTap(item),
          ),
        );
      },
    );
  }

  Widget _buildLiveEpgAndPlayerPanel() {
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF070F18),
        border: Border(
          left: BorderSide(color: Color(0xFF162A38), width: 1.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Mini-player 16:9 + barra de abertura direta em tela cheia
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: _activeLiveStream != null
                ? _buildInteractiveMiniPlayer()
                : ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: AspectRatio(
                      aspectRatio: 16 / 9,
                      child: _buildLivePlaceholderPlayer(),
                    ),
                  ),
          ),
          // 2. Grade EPG diretamente abaixo do mini player (sem card intermediário)
          Expanded(
            child: _buildEpgScheduleList(),
          ),
        ],
      ),
    );
  }

  Widget _buildLivePlaceholderPlayer() {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.tv_rounded, size: 36, color: AppColors.primary.withValues(alpha: 0.6)),
              const SizedBox(height: 6),
              const Text(
                'Selecione um canal na lista',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: AppColors.textPrimary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 2),
              const Text(
                'Use o controle remoto e pressione OK para assistir',
                style: TextStyle(
                  fontSize: 11,
                  color: AppColors.textSecondary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }



  Widget _buildEpgScheduleList() {
    final targetStream = _focusedLiveStream ?? _activeLiveStream;
    final schedule = _focusedLiveStream != null
        ? _focusedSchedule
        : _activeSchedule;
    final programs = schedule?.programs ?? [];

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.event_note_rounded, size: 16, color: AppColors.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  targetStream != null
                      ? 'PROGRAMAÇÃO: ${targetStream.name}'
                      : 'PROGRAMAÇÃO',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.6,
                    color: AppColors.textSecondary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (_isEpgLoading) ...[
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(Color(0xFF00E5FF)),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              if (programs.isNotEmpty)
                Text(
                  '${programs.length} programas',
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFF6A829A),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          const Divider(color: Color(0xFF162A38), height: 1),
          const SizedBox(height: 8),
          Expanded(
            child: _isEpgLoading && programs.isEmpty
                ? const Center(
                    child: SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        valueColor: AlwaysStoppedAnimation<Color>(Color(0xFF00E5FF)),
                      ),
                    ),
                  )
                : programs.isEmpty
                    ? Center(
                        child: Text(
                          targetStream == null
                              ? 'Selecione ou foque em um canal para ver a programação.'
                              : 'Nenhuma programação disponível para ${targetStream.name}.',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF6A829A),
                          ),
                        ),
                      )
                    : ListView.builder(
                        itemCount: programs.length,
                        itemBuilder: (context, index) {
                          final p = programs[index];
                          final isNow = p.isAiringAt();
                          final progress = p.getProgress();

                          return Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: isNow ? AppColors.primary.withValues(alpha: 0.12) : AppColors.background,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: isNow ? AppColors.primary : AppColors.borderSubtle,
                                width: isNow ? 1.5 : 1.0,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text(
                                      p.formattedTimeRange.isNotEmpty
                                          ? p.formattedTimeRange
                                          : '--:--',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                        color: isNow ? AppColors.primary : AppColors.textSecondary,
                                      ),
                                    ),
                                    if (isNow) ...[
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                        decoration: BoxDecoration(
                                          color: AppColors.primary,
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                        child: const Text(
                                          'AGORA',
                                          style: TextStyle(
                                            fontSize: 9,
                                            fontWeight: FontWeight.bold,
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  p.title,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: isNow ? FontWeight.bold : FontWeight.w500,
                                    color: isNow ? const Color(0xFFF5F8FC) : const Color(0xFFD6E2EE),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (p.description != null && p.description!.trim().isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    p.description!,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: Color(0xFF6A829A),
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                                if (isNow && progress != null) ...[
                                  const SizedBox(height: 6),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(2),
                                    child: LinearProgressIndicator(
                                      value: progress,
                                      minHeight: 3,
                                      backgroundColor: const Color(0xFF132534),
                                      valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF00E5FF)),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildGlobalSearchHeader(int resultCount) {
    final isMovies = _currentType == XtreamCatalogType.movies;
    final scopeLabel = isMovies ? 'todos os filmes' : 'todas as séries';
    return Container(
      key: const Key('catalog_global_search_header'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFF0C1726),
        border: Border(
          bottom: BorderSide(color: Color(0xFF1A2A40), width: 1),
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.search_rounded, size: 16, color: _accentColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _isGlobalCatalogSearching
                  ? 'Buscando em $scopeLabel...'
                  : 'Resultados da busca em $scopeLabel ($resultCount)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFFF0F4F8),
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (_isGlobalCatalogSearching) ...[
            const SizedBox(width: 8),
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation<Color>(_accentColor),
              ),
            ),
          ] else if (_globalSearchError != null) ...[
            const SizedBox(width: 8),
            Text(
              _globalSearchError!,
              style: const TextStyle(
                color: Color(0xFFFFB74D),
                fontSize: 11,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMainContent() {
    final items = _filteredItems;
    final showGlobalSearchHeader =
        _supportsGlobalTabSearch && _searchQuery.trim().isNotEmpty;

    if (_isItemsLoading || (_isGlobalCatalogSearching && items.isEmpty)) {
      return Column(
        children: [
          if (showGlobalSearchHeader) _buildGlobalSearchHeader(0),
          Expanded(
            child: Center(
              child: CircularProgressIndicator(
                valueColor: AlwaysStoppedAnimation<Color>(_accentColor),
              ),
            ),
          ),
        ],
      );
    }
    if (_itemsError != null) {
      return _buildItemsError();
    }
    if (items.isEmpty) {
      if (showGlobalSearchHeader) {
        return Column(
          children: [
            _buildGlobalSearchHeader(0),
            Expanded(child: _buildEmptyState()),
          ],
        );
      }
      return _buildEmptyState();
    }
    if (showGlobalSearchHeader) {
      return Column(
        children: [
          _buildGlobalSearchHeader(items.length),
          Expanded(child: _buildCatalogGrid(items)),
        ],
      );
    }
    return _buildCatalogGrid(items);
  }

  Widget _buildCatalogGrid(List<dynamic> items) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isLandscape = constraints.maxWidth > constraints.maxHeight;

        // Se for TV ao vivo: formato de cards horizontais (como canais)
        if (_currentType == XtreamCatalogType.live) {
          final crossAxisCount = isLandscape ? (constraints.maxWidth ~/ 280).clamp(1, 5) : 1;

          if (crossAxisCount > 1) {
            return GridView.builder(
              controller: _gridScrollController,
              padding: const EdgeInsets.all(16),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: crossAxisCount,
                mainAxisExtent: 74,
                crossAxisSpacing: 12,
                mainAxisSpacing: 12,
              ),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final item = items[index] as XtreamLiveStream;
                final isFav = FavoritesService.instance.isFavorite(
                  scopeKey: _accountKey,
                  type: FavoriteType.live,
                  id: item.streamId.toString(),
                );
                return _LiveChannelCard(
                  stream: item,
                  accentColor: _accentColor,
                  isPlaying: _activeLiveStream?.streamId == item.streamId,
                  focusNode: index == 0 ? _firstContentFocusNode : null,
                  onMoveLeft: (index % crossAxisCount == 0)
                      ? _focusSelectedSidebarCategory
                      : null,
                  isFavorite: isFav,
                  onFocus: () => _onChannelFocusChanged(item),
                  onToggleFavorite: () => _toggleLiveFavorite(item),
                  onTap: () => _onItemTap(item),
                );
              },
            );
          } else {
            return ListView.builder(
              controller: _gridScrollController,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final item = items[index] as XtreamLiveStream;
                final isFav = FavoritesService.instance.isFavorite(
                  scopeKey: _accountKey,
                  type: FavoriteType.live,
                  id: item.streamId.toString(),
                );
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8.0),
                  child: _LiveChannelCard(
                    stream: item,
                    accentColor: _accentColor,
                    isPlaying: _activeLiveStream?.streamId == item.streamId,
                    focusNode: index == 0 ? _firstContentFocusNode : null,
                    onMoveLeft: _focusSelectedSidebarCategory,
                    onMoveRight: _activeLiveStream != null ? _focusMiniPlayer : null,
                    isFavorite: isFav,
                    onFocus: () => _onChannelFocusChanged(item),
                    onToggleFavorite: () => _toggleLiveFavorite(item),
                    onTap: () => _onItemTap(item),
                  ),
                );
              },
            );
          }
        }

        // Se for Filmes ou Séries: formato de pôster vertical (aspect ratio ~2:3)
        return LayoutBuilder(
          builder: (context, gridConstraints) {
            final crossAxisCount = isLandscape
                ? (gridConstraints.maxWidth ~/ 175).clamp(4, 7)
                : 2;

            return GridView.builder(
              controller: _gridScrollController,
              padding: const EdgeInsets.all(14),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: crossAxisCount,
                childAspectRatio: 0.65,
                crossAxisSpacing: 12,
                mainAxisSpacing: 14,
              ),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final dynamic item = items[index];
                final String name = item.name;
                final String? image = _currentType == XtreamCatalogType.movies
                    ? (item as XtreamVodStream).streamIcon
                    : (item as XtreamSeriesItem).cover;
                final String? rating = _currentType == XtreamCatalogType.movies
                    ? (item as XtreamVodStream).rating
                    : (item as XtreamSeriesItem).rating;
                final String itemId = _currentType == XtreamCatalogType.movies
                    ? (item as XtreamVodStream).streamId.toString()
                    : (item as XtreamSeriesItem).seriesId.toString();
                final isFav = FavoritesService.instance.isFavorite(
                  scopeKey: _accountKey,
                  type: _favoriteType,
                  id: itemId,
                );

                return _MediaPosterCard(
                  title: name,
                  imageUrl: image,
                  rating: rating,
                  accentColor: _accentColor,
                  fallbackIcon: _icon,
                  focusNode: index == 0 ? _firstContentFocusNode : null,
                  onMoveLeft: (index % crossAxisCount == 0)
                      ? _focusSelectedSidebarCategory
                      : null,
                  isFavorite: isFav,
                  onToggleFavorite: () async {
                    final favItem = _currentType == XtreamCatalogType.movies
                        ? FavoriteItem.fromVodStream(
                            accountKey: _accountKey,
                            movie: item as XtreamVodStream,
                          )
                        : FavoriteItem.fromSeriesItem(
                            accountKey: _accountKey,
                            series: item as XtreamSeriesItem,
                          );
                    await FavoritesService.instance.toggleFavorite(favItem);
                  },
                  onTap: () => _onItemTap(item),
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _buildEmptyState() {
    final hasSearch = _searchQuery.trim().isNotEmpty;
    final isGlobalTab = _supportsGlobalTabSearch;
    final emptySearchTitle = isGlobalTab
        ? 'Nenhum resultado para "$_searchQuery"'
        : 'Nenhum item encontrado para "$_searchQuery"';
    final emptySearchSubtitle = isGlobalTab
        ? 'A busca foi feita em ${_currentType == XtreamCatalogType.movies ? "todos os filmes" : "todas as séries"}. Verifique a ortografia ou tente outras palavras-chave.'
        : 'Verifique a ortografia ou selecione a categoria "Todas" na barra lateral para buscar em todo o catálogo.';
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              hasSearch ? Icons.search_off_rounded : Icons.inbox_rounded,
              size: 52,
              color: const Color(0xFF5A6E85),
            ),
            const SizedBox(height: 14),
            Text(
              hasSearch ? emptySearchTitle : 'Nenhum item encontrado em "$_title"',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Color(0xFFF0F4F8)),
            ),
            const SizedBox(height: 6),
            Text(
              hasSearch
                  ? emptySearchSubtitle
                  : 'A categoria selecionada não possui registros no servidor.',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13, color: Color(0xFF8A99AD)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInitError() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24.0),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 450),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_rounded, size: 54, color: Color(0xFFEF5350)),
              const SizedBox(height: 18),
              const Text(
                'Falha ao carregar categorias',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFFF0F4F8)),
              ),
              const SizedBox(height: 10),
              Text(
                _initError!,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13, color: Color(0xFFEF9A9A), height: 1.4),
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: _initialize,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Tentar novamente'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: _accentColor,
                  foregroundColor: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildItemsError() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline_rounded, size: 44, color: Color(0xFFEF5350)),
            const SizedBox(height: 12),
            const Text(
              'Erro ao carregar itens da categoria',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFFF0F4F8)),
            ),
            const SizedBox(height: 8),
            Text(
              _itemsError!,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13, color: Color(0xFFEF9A9A)),
            ),
            const SizedBox(height: 18),
            OutlinedButton(
              focusNode: _firstContentFocusNode,
              onPressed: () => _loadItemsForCategory(_selectedCategoryId, forceRefresh: true),
              style: OutlinedButton.styleFrom(foregroundColor: _accentColor),
              child: const Text('Tentar novamente'),
            ),
          ],
        ),
      ),
    );
  }
}

class _LiveChannelCard extends StatefulWidget {
  final int? channelNumber;
  final XtreamLiveStream stream;
  final Color accentColor;
  final bool isPlaying;
  final bool isFavorite;
  final FocusNode? focusNode;
  final VoidCallback? onMoveLeft;
  final VoidCallback? onMoveRight;
  final VoidCallback? onFocus;
  final VoidCallback? onToggleFavorite;
  final VoidCallback onTap;
  final bool autofocus;

  const _LiveChannelCard({
    this.channelNumber,
    required this.stream,
    required this.accentColor,
    this.isPlaying = false,
    this.isFavorite = false,
    this.focusNode,
    this.onMoveLeft,
    this.onMoveRight,
    this.onFocus,
    this.onToggleFavorite,
    required this.onTap,
    this.autofocus = false,
  });

  @override
  State<_LiveChannelCard> createState() => _LiveChannelCardState();
}

class _LiveChannelCardState extends State<_LiveChannelCard> {
  bool _isFocused = false;
  bool _isHovered = false;

  Timer? _longPressTimer;
  bool _longPressTriggered = false;
  bool _isKeyDown = false;

  @override
  void dispose() {
    _longPressTimer?.cancel();
    super.dispose();
  }

  bool _isSelectKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.numpadEnter;
  }

  bool _isMenuKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.contextMenu ||
        key == LogicalKeyboardKey.info ||
        key == LogicalKeyboardKey.f1 ||
        key == LogicalKeyboardKey.gameButtonX;
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft &&
        widget.onMoveLeft != null) {
      if (event is KeyDownEvent) {
        widget.onMoveLeft!();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight &&
        widget.onMoveRight != null) {
      if (event is KeyDownEvent) {
        widget.onMoveRight!();
      }
      return KeyEventResult.handled;
    }
    if (_isSelectKey(event.logicalKey)) {
      if (event is KeyDownEvent) {
        if (!_isKeyDown) {
          _isKeyDown = true;
          _longPressTriggered = false;
          _longPressTimer?.cancel();
          _longPressTimer = Timer(const Duration(milliseconds: 700), () {
            if (mounted && _isKeyDown) {
              _longPressTriggered = true;
              HapticFeedback.mediumImpact();
              widget.onToggleFavorite?.call();
            }
          });
        }
        return KeyEventResult.handled;
      } else if (event is KeyRepeatEvent) {
        return KeyEventResult.handled;
      } else if (event is KeyUpEvent) {
        _longPressTimer?.cancel();
        final shouldTap = _isKeyDown && !_longPressTriggered;
        _isKeyDown = false;
        _longPressTriggered = false;
        if (shouldTap) {
          widget.onTap();
        }
        return KeyEventResult.handled;
      }
    } else if (_isMenuKey(event.logicalKey)) {
      if (event is KeyUpEvent) {
        widget.onToggleFavorite?.call();
        return KeyEventResult.handled;
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final isHighlighted = _isFocused || _isHovered || widget.isPlaying;

    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onFocusChange: (focused) {
        if (!focused) {
          _longPressTimer?.cancel();
          _isKeyDown = false;
          _longPressTriggered = false;
        } else {
          widget.onFocus?.call();
          Scrollable.ensureVisible(
            context,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
            duration: const Duration(milliseconds: 140),
          );
        }
        setState(() => _isFocused = focused);
      },
      onKeyEvent: _handleKeyEvent,
      child: MouseRegion(
        onEnter: (_) {
          widget.onFocus?.call();
          setState(() => _isHovered = true);
        },
        onExit: (_) => setState(() => _isHovered = false),
        child: AnimatedScale(
          scale: DeviceUtils.isTv ? 1.0 : (isHighlighted ? 1.02 : 1.0),
          duration: const Duration(milliseconds: 150),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            decoration: BoxDecoration(
              color: AppColors.surfaceSecondary,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isHighlighted
                    ? AppColors.focusCyan
                    : (widget.isPlaying ? AppColors.primary : AppColors.borderSubtle),
                width: isHighlighted
                    ? AppColors.focusBorderWidth
                    : (widget.isPlaying ? 2.0 : AppColors.normalBorderWidth),
              ),
              boxShadow: isHighlighted
                  ? [
                      BoxShadow(
                        color: AppColors.focusCyan.withValues(alpha: 0.35),
                        blurRadius: 10,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                canRequestFocus: false,
                onTap: widget.onTap,
                onLongPress: widget.onToggleFavorite,
                borderRadius: BorderRadius.circular(10),
                splashColor: widget.accentColor.withValues(alpha: 0.15),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      // Número do Canal (#01)
                      if (widget.channelNumber != null) ...[
                        Container(
                          width: 32,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            '#${widget.channelNumber!.toString().padLeft(2, '0')}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: widget.isPlaying ? widget.accentColor : const Color(0xFF6A829A),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],

                      // Logo do Canal
                      _buildLogo(widget.stream.streamIcon),
                      const SizedBox(width: 12),

                      // Nome do canal e status
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              widget.stream.name,
                              maxLines: widget.isPlaying ? 1 : 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFFF0F4F8),
                              ),
                            ),
                            if (widget.isPlaying)
                              Padding(
                                padding: const EdgeInsets.only(top: 2.0),
                                child: Row(
                                  children: [
                                    Icon(Icons.graphic_eq_rounded, size: 12, color: widget.accentColor),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Text(
                                        'EM REPRODUÇÃO • Toque p/ tela cheia',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                          color: widget.accentColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),

                      Icon(
                        widget.isPlaying
                            ? Icons.play_circle_filled_rounded
                            : Icons.play_circle_outline_rounded,
                        size: 22,
                        color: isHighlighted ? widget.accentColor : const Color(0xFF3E506B),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLogo(String? logoUrl) {
    const double size = 42;
    final fallback = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: const Color(0xFF1A2436),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Icon(Icons.live_tv_rounded, color: widget.accentColor, size: 20),
    );

    if (logoUrl == null || logoUrl.trim().isEmpty) return fallback;

    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: size,
        height: size,
        child: Image.network(
          logoUrl,
          fit: BoxFit.contain,
          cacheWidth: 120,
          cacheHeight: 120,
          errorBuilder: (_, _, _) => fallback,
        ),
      ),
    );
  }
}

class _MediaPosterCard extends StatefulWidget {
  final String title;
  final String? imageUrl;
  final String? rating;
  final Color accentColor;
  final IconData fallbackIcon;
  final FocusNode? focusNode;
  final VoidCallback? onMoveLeft;
  final bool isFavorite;
  final VoidCallback? onToggleFavorite;
  final VoidCallback onTap;

  const _MediaPosterCard({
    required this.title,
    required this.imageUrl,
    this.rating,
    required this.accentColor,
    required this.fallbackIcon,
    this.focusNode,
    this.onMoveLeft,
    this.isFavorite = false,
    this.onToggleFavorite,
    required this.onTap,
  });

  @override
  State<_MediaPosterCard> createState() => _MediaPosterCardState();
}

class _MediaPosterCardState extends State<_MediaPosterCard> {
  bool _isFocused = false;
  bool _isHovered = false;
  Timer? _longPressTimer;
  bool _longPressTriggered = false;
  bool _isKeyDown = false;
  int _repeatCount = 0;

  @override
  void dispose() {
    _longPressTimer?.cancel();
    super.dispose();
  }

  void _cancelHold() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _isKeyDown = false;
    _longPressTriggered = false;
    _repeatCount = 0;
  }

  bool _isSelectKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.numpadEnter;
  }

  bool _isFavoriteKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.contextMenu ||
        key == LogicalKeyboardKey.info ||
        key == LogicalKeyboardKey.f1 ||
        key == LogicalKeyboardKey.gameButtonX;
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowLeft && widget.onMoveLeft != null) {
      if (event is KeyDownEvent) {
        _cancelHold();
        widget.onMoveLeft!();
      }
      return KeyEventResult.handled;
    }
    if (_isFavoriteKey(key)) {
      if (event is KeyDownEvent) {
        _cancelHold();
        widget.onToggleFavorite?.call();
      }
      return KeyEventResult.handled;
    }
    if (_isSelectKey(key)) {
      if (event is KeyDownEvent) {
        _cancelHold();
        _isKeyDown = true;
        if (widget.onToggleFavorite != null) {
          _longPressTimer = Timer(const Duration(milliseconds: 600), () {
            if (mounted && _isKeyDown && !_longPressTriggered) {
              _longPressTriggered = true;
              _isKeyDown = false;
              HapticFeedback.mediumImpact();
              widget.onToggleFavorite?.call();
            }
          });
        }
        return KeyEventResult.handled;
      } else if (event is KeyRepeatEvent) {
        if (_isKeyDown &&
            !_longPressTriggered &&
            widget.onToggleFavorite != null) {
          _repeatCount++;
          if (_repeatCount >= 2) {
            _longPressTriggered = true;
            _isKeyDown = false;
            _longPressTimer?.cancel();
            HapticFeedback.mediumImpact();
            widget.onToggleFavorite?.call();
          }
        }
        return KeyEventResult.handled;
      } else if (event is KeyUpEvent) {
        final shouldTap = _isKeyDown && !_longPressTriggered;
        _cancelHold();
        if (shouldTap) {
          widget.onTap();
        }
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final isHighlighted = _isFocused || _isHovered;

    return Focus(
      focusNode: widget.focusNode,
      onFocusChange: (v) {
        if (!v) {
          _cancelHold();
        } else {
          Scrollable.ensureVisible(
            context,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
            duration: const Duration(milliseconds: 140),
          );
        }
        if (mounted) setState(() => _isFocused = v);
      },
      onKeyEvent: _handleKeyEvent,
      child: MouseRegion(
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: AnimatedScale(
          scale: DeviceUtils.isTv ? 1.0 : (isHighlighted ? 1.03 : 1.0),
          duration: const Duration(milliseconds: 150),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            decoration: BoxDecoration(
              color: AppColors.surfaceSecondary,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isHighlighted ? AppColors.focusCyan : AppColors.borderSubtle,
                width: isHighlighted ? AppColors.focusBorderWidth : AppColors.normalBorderWidth,
              ),
              boxShadow: isHighlighted
                  ? [
                      BoxShadow(
                        color: AppColors.focusCyan.withValues(alpha: 0.25),
                        blurRadius: 14,
                        offset: const Offset(0, 4),
                      ),
                    ]
                  : const [
                      BoxShadow(
                        color: Color(0x33000000),
                        blurRadius: 6,
                        offset: Offset(0, 2),
                      ),
                    ],
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                canRequestFocus: false,
                onTap: widget.onTap,
                onLongPress: widget.onToggleFavorite,
                borderRadius: BorderRadius.circular(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Imagem do Poster com Badge de Nota e Coração
                    Expanded(
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: ClipRRect(
                              borderRadius: const BorderRadius.vertical(top: Radius.circular(11)),
                              child: widget.imageUrl != null && widget.imageUrl!.isNotEmpty
                                  ? Image.network(
                                      widget.imageUrl!,
                                      fit: BoxFit.cover,
                                      alignment: const Alignment(0, -0.25),
                                      cacheWidth: 360,
                                      cacheHeight: 540,
                                      errorBuilder: (_, _, _) => _buildFallback(),
                                    )
                                  : _buildFallback(),
                            ),
                          ),
                          if (widget.onToggleFavorite != null)
                            Positioned(
                              top: 6,
                              left: 6,
                              child: Material(
                                color: Colors.transparent,
                                child: InkWell(
                                  canRequestFocus: false,
                                  onTap: widget.onToggleFavorite,
                                  borderRadius: BorderRadius.circular(16),
                                  child: Container(
                                    padding: const EdgeInsets.all(5),
                                    decoration: BoxDecoration(
                                      color: const Color(0xDD090D14),
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: widget.isFavorite
                                            ? const Color(0xFFEF5350)
                                            : const Color(0xFF37474F),
                                        width: 0.8,
                                      ),
                                    ),
                                    child: Icon(
                                      widget.isFavorite
                                          ? Icons.favorite_rounded
                                          : Icons.favorite_outline_rounded,
                                      size: 14,
                                      color: widget.isFavorite
                                          ? const Color(0xFFEF5350)
                                          : Colors.white70,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          if (widget.rating != null &&
                              widget.rating!.isNotEmpty &&
                              widget.rating != '0' &&
                              widget.rating != '0.0')
                            Positioned(
                              top: 6,
                              right: 6,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: const Color(0xDD090D14),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: const Color(0xFFFFA726), width: 0.8),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.star_rounded, size: 12, color: Color(0xFFFFA726)),
                                    const SizedBox(width: 2),
                                    Text(
                                      widget.rating!,
                                      style: const TextStyle(
                                        color: Color(0xFFF0F4F8),
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),

                    // Título na parte inferior
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 7.0, vertical: 6.0),
                      child: Text(
                        widget.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFFF0F4F8),
                          height: 1.2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFallback() {
    return Container(
      color: const Color(0xFF141D2D),
      child: Center(
        child: Icon(widget.fallbackIcon, size: 36, color: widget.accentColor.withValues(alpha: 0.4)),
      ),
    );
  }
}
