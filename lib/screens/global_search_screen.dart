import 'dart:async';
import 'package:flutter/material.dart';
import '../models/channel.dart';
import '../models/playlist.dart';
import '../models/xtream_catalog.dart';
import '../services/hidden_categories_service.dart';
import '../services/pin_service.dart';
import '../services/playlist_storage.dart';
import '../services/series_identity_verifier.dart';
import '../services/url_sanitizer.dart';
import '../services/user_profile_service.dart';
import '../services/xtream_catalog_service.dart';
import '../theme/app_colors.dart';
import '../utils/device_utils.dart';
import 'playlist_channels_screen.dart';
import 'series_detail_screen.dart';
import 'vod_detail_screen.dart';
import 'xtream_catalog_screen.dart';

enum SearchFilterTab { all, live, movies, series }

class _SearchListEntry {
  final String? headerTitle;
  final IconData? headerIcon;
  final Color? headerColor;
  final Object? item;
  final bool isLoadMore;

  const _SearchListEntry.header({
    required this.headerTitle,
    required this.headerIcon,
    required this.headerColor,
  })  : item = null,
        isLoadMore = false;

  const _SearchListEntry.item(this.item)
      : headerTitle = null,
        headerIcon = null,
        headerColor = null,
        isLoadMore = false;

  const _SearchListEntry.loadMore()
      : headerTitle = null,
        headerIcon = null,
        headerColor = null,
        item = null,
        isLoadMore = true;
}

/// Tela de Pesquisa Global Unificada do Player TV.
/// Busca simultaneamente em canais de TV ao vivo, filmes e séries
/// com debounce, proteção parental, seções agrupadas, paginação virtualizada e D-pad.
class GlobalSearchScreen extends StatefulWidget {
  final XtreamCatalogService? catalogService;
  final String accountKey;
  final M3uPlaylist? activeM3uPlaylist;

  const GlobalSearchScreen({
    super.key,
    this.catalogService,
    required this.accountKey,
    this.activeM3uPlaylist,
  });

  @override
  State<GlobalSearchScreen> createState() => _GlobalSearchScreenState();
}

class _GlobalSearchScreenState extends State<GlobalSearchScreen> {
  static const int _pageIncrement = 100;

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();

  Timer? _debounceTimer;
  String _currentQuery = '';
  SearchFilterTab _selectedTab = SearchFilterTab.all;
  int _loadGeneration = 0;
  int _visibleResultLimit = _pageIncrement;

  bool _isLoadingAll = false;
  String? _loadingError;
  final List<String> _partialErrors = [];

  List<XtreamLiveStream> _allLiveStreams = [];
  List<XtreamVodStream> _allVodStreams = [];
  List<XtreamSeriesItem> _allSeries = [];
  List<M3uChannel> _m3uChannels = [];

  Set<String> _restrictedLiveCats = {};
  Set<String> _restrictedVodCats = {};
  Set<String> _restrictedSeriesCats = {};

  List<XtreamLiveStream> _filteredLive = [];
  List<XtreamVodStream> _filteredVod = [];
  List<XtreamSeriesItem> _filteredSeries = [];
  List<M3uChannel> _filteredM3u = [];

  @override
  void initState() {
    super.initState();
    PinService.instance.addListener(_onRestrictionChanged);
    UserProfileService.instance.addListener(_onRestrictionChanged);
    HiddenCategoriesService.instance.addListener(_onRestrictionChanged);
    _loadCatalogsForSearch();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _searchFocusNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _loadGeneration++;
    _debounceTimer?.cancel();
    PinService.instance.removeListener(_onRestrictionChanged);
    UserProfileService.instance.removeListener(_onRestrictionChanged);
    HiddenCategoriesService.instance.removeListener(_onRestrictionChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _onRestrictionChanged() {
    if (!mounted) return;
    _loadCatalogsForSearch();
  }

  Set<String> _computeRestrictedCategories(List<XtreamCategory> categories) {
    final hidden = HiddenCategoriesService.instance.getHiddenCategories(
      widget.accountKey,
    );
    final isKids = UserProfileService.instance.currentProfile.isKids;
    final out = <String>{};
    for (final cat in categories) {
      if (cat.id == 'all' || cat.id == 'favorites') continue;
      if (hidden.contains(cat.id) || hidden.contains(cat.name.trim())) {
        out.add(cat.id);
        continue;
      }
      final isAdult = XtreamCatalogScreen.isAdultCategory(cat.name) ||
          PinService.instance.isAdultCategory(cat.name);
      if (isKids && isAdult) {
        out.add(cat.id);
        continue;
      }
      if (PinService.instance.isCategoryLocked(cat.id, categoryName: cat.name)) {
        out.add(cat.id);
      }
    }
    return out;
  }

  Future<void> _loadCatalogsForSearch() async {
    if (widget.catalogService == null && widget.activeM3uPlaylist == null) {
      return;
    }

    final gen = ++_loadGeneration;
    setState(() {
      _isLoadingAll = true;
      _loadingError = null;
      _partialErrors.clear();
    });

    if (widget.catalogService != null) {
      final service = widget.catalogService!;

      // 1. Hidrata apenas listas em cache, mantendo restrições antes de exibir resultados
      if (service.cachedAllLiveStreams != null &&
          service.cachedAllLiveStreams!.isNotEmpty) {
        _allLiveStreams = service.cachedAllLiveStreams!;
      }
      if (service.cachedAllVodStreams != null &&
          service.cachedAllVodStreams!.isNotEmpty) {
        _allVodStreams = service.cachedAllVodStreams!;
      }
      if (service.cachedAllSeries != null &&
          service.cachedAllSeries!.isNotEmpty) {
        _allSeries = service.cachedAllSeries!;
      }

      // 2. Categorias + catálogos isolados e concorrentes (categorias definem bloqueios/ocultos)
      Future<void> loadLive() async {
        bool catsLoaded = false;
        try {
          final liveCats = await service.fetchLiveCategories();
          if (!mounted || gen != _loadGeneration) return;
          _restrictedLiveCats = _computeRestrictedCategories(liveCats);
          catsLoaded = true;
        } catch (e) {
          if (!mounted || gen != _loadGeneration) return;
          _partialErrors.add('Categorias TV: ${UrlSanitizer.sanitizeErrorMessage(e.toString())}');
        }

        if (!catsLoaded) {
          // Sem categorias carregadas com segurança, evita expor canais possivelmente ocultos/bloqueados
          _allLiveStreams = [];
          return;
        }

        if (_allLiveStreams.isEmpty) {
          try {
            final live = await service.fetchLiveStreams(categoryId: 'all');
            if (!mounted || gen != _loadGeneration) return;
            _allLiveStreams = live;
          } catch (e) {
            if (!mounted || gen != _loadGeneration) return;
            _partialErrors.add('TV ao vivo: ${UrlSanitizer.sanitizeErrorMessage(e.toString())}');
          }
        }
      }

      Future<void> loadVod() async {
        bool catsLoaded = false;
        try {
          final vodCats = await service.fetchVodCategories();
          if (!mounted || gen != _loadGeneration) return;
          _restrictedVodCats = _computeRestrictedCategories(vodCats);
          catsLoaded = true;
        } catch (e) {
          if (!mounted || gen != _loadGeneration) return;
          _partialErrors.add('Categorias Filmes: ${UrlSanitizer.sanitizeErrorMessage(e.toString())}');
        }

        if (!catsLoaded) {
          _allVodStreams = [];
          return;
        }

        if (_allVodStreams.isEmpty) {
          try {
            final vod = await service.fetchVodStreams(categoryId: 'all');
            if (!mounted || gen != _loadGeneration) return;
            _allVodStreams = vod;
          } catch (e) {
            if (!mounted || gen != _loadGeneration) return;
            _partialErrors.add('Filmes: ${UrlSanitizer.sanitizeErrorMessage(e.toString())}');
          }
        }
      }

      Future<void> loadSeries() async {
        bool catsLoaded = false;
        try {
          final seriesCats = await service.fetchSeriesCategories();
          if (!mounted || gen != _loadGeneration) return;
          _restrictedSeriesCats = _computeRestrictedCategories(seriesCats);
          catsLoaded = true;
        } catch (e) {
          if (!mounted || gen != _loadGeneration) return;
          _partialErrors.add('Categorias Séries: ${UrlSanitizer.sanitizeErrorMessage(e.toString())}');
        }

        if (!catsLoaded) {
          _allSeries = [];
          return;
        }

        if (_allSeries.isEmpty) {
          try {
            final series = await service.fetchSeries(categoryId: 'all');
            if (!mounted || gen != _loadGeneration) return;
            _allSeries = series;
          } catch (e) {
            if (!mounted || gen != _loadGeneration) return;
            _partialErrors.add('Séries: ${UrlSanitizer.sanitizeErrorMessage(e.toString())}');
          }
        }
      }

      await Future.wait<void>([
        loadLive(),
        loadVod(),
        loadSeries(),
      ]);

      if (mounted && gen == _loadGeneration) {
        final allFailed = _allLiveStreams.isEmpty &&
            _allVodStreams.isEmpty &&
            _allSeries.isEmpty &&
            _partialErrors.isNotEmpty;
        setState(() {
          _isLoadingAll = false;
          _loadingError = allFailed
              ? 'Não foi possível carregar o catálogo para busca (${_partialErrors.first}).'
              : null;
          if (_currentQuery.isNotEmpty) {
            _applyFilter();
          }
        });
      }
    } else if (widget.activeM3uPlaylist != null) {
      setState(() {
        _m3uChannels = widget.activeM3uPlaylist!.channels ?? [];
        _isLoadingAll = false;
        if (_currentQuery.isNotEmpty) {
          _applyFilter();
        }
      });
    }
  }

  void _onSearchChanged(String text) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      setState(() {
        _currentQuery = text.trim();
        _visibleResultLimit = _pageIncrement;
        _applyFilter();
      });
    });
  }

  void _applyFilter() {
    if (_currentQuery.isEmpty) {
      _filteredLive = [];
      _filteredVod = [];
      _filteredSeries = [];
      _filteredM3u = [];
      return;
    }

    final query = SeriesIdentityVerifier.stripDiacritics(_currentQuery).toLowerCase();
    final isKids = UserProfileService.instance.currentProfile.isKids;

    _filteredLive = _allLiveStreams.where((s) {
      if (_restrictedLiveCats.contains(s.categoryId)) return false;
      if (isKids && XtreamCatalogScreen.isAdultCategory(s.name)) return false;
      return SeriesIdentityVerifier.stripDiacritics(s.name)
          .toLowerCase()
          .contains(query);
    }).toList();

    _filteredVod = _allVodStreams.where((m) {
      if (_restrictedVodCats.contains(m.categoryId)) return false;
      if (isKids && XtreamCatalogScreen.isAdultCategory(m.name)) return false;
      return SeriesIdentityVerifier.stripDiacritics(m.name)
          .toLowerCase()
          .contains(query);
    }).toList();

    final seenSeriesIds = <int>{};
    _filteredSeries = _allSeries.where((s) {
      if (s.seriesId <= 0 || !seenSeriesIds.add(s.seriesId)) return false;
      if (_restrictedSeriesCats.contains(s.categoryId)) return false;
      if (isKids && XtreamCatalogScreen.isAdultCategory(s.name)) return false;
      final normName = SeriesIdentityVerifier.stripDiacritics(s.name).toLowerCase();
      final normGenre = s.genre != null
          ? SeriesIdentityVerifier.stripDiacritics(s.genre!).toLowerCase()
          : '';
      return normName.contains(query) || normGenre.contains(query);
    }).toList();

    _filteredM3u = _m3uChannels.where((c) {
      if (isKids &&
          (XtreamCatalogScreen.isAdultCategory(c.groupTitle) ||
              XtreamCatalogScreen.isAdultCategory(c.name))) {
        return false;
      }
      return SeriesIdentityVerifier.stripDiacritics(c.name)
              .toLowerCase()
              .contains(query) ||
          SeriesIdentityVerifier.stripDiacritics(c.groupTitle)
              .toLowerCase()
              .contains(query);
    }).toList();
  }

  int get _totalResultsCount =>
      _filteredLive.length +
      _filteredVod.length +
      _filteredSeries.length +
      _filteredM3u.length;

  void _clearSearch() {
    _searchController.clear();
    setState(() {
      _currentQuery = '';
      _applyFilter();
    });
  }

  void _openLiveStream(XtreamLiveStream stream) {
    if (widget.catalogService == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => XtreamCatalogScreen(
          type: XtreamCatalogType.live,
          catalogService: widget.catalogService,
          initialLiveStream: stream,
        ),
      ),
    );
  }

  void _openVodDetail(XtreamVodStream movie) {
    if (widget.catalogService == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => VodDetailScreen(
          movie: movie,
          catalogService: widget.catalogService!,
          accountKey: widget.accountKey,
        ),
      ),
    );
  }

  void _openSeriesDetail(XtreamSeriesItem series) {
    if (widget.catalogService == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SeriesDetailScreen(
          series: series,
          catalogService: widget.catalogService!,
          accountKey: widget.accountKey,
        ),
      ),
    );
  }

  void _openM3uChannel(M3uChannel channel) {
    final playlist = widget.activeM3uPlaylist ??
        M3uPlaylist(
          id: 'search_m3u',
          name: channel.groupTitle.isNotEmpty ? channel.groupTitle : 'Lista M3U',
          url: channel.streamUrl,
          channelCount: 1,
          lastUpdated: DateTime.now(),
          channels: [channel],
        );

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistChannelsScreen(
          playlist: playlist,
          storageService: PlaylistStorageService(),
          initialChannel: channel,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const accent = AppColors.primary;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, color: AppColors.textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: _buildSearchBar(accent),
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_currentQuery.isNotEmpty) _buildFilterTabs(accent),
            Expanded(child: _buildBody(accent)),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchBar(Color accent) {
    return Container(
      height: 44,
      decoration: BoxDecoration(
        color: AppColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.borderSubtle, width: 1),
      ),
      child: TextField(
        controller: _searchController,
        focusNode: _searchFocusNode,
        onChanged: _onSearchChanged,
        style: const TextStyle(color: AppColors.textPrimary, fontSize: 15),
        decoration: InputDecoration(
          hintText: 'Buscar canais, filmes ou séries...',
          hintStyle: const TextStyle(color: AppColors.textMuted, fontSize: 14),
          prefixIcon: const Icon(Icons.search_rounded, color: AppColors.primary, size: 20),
          suffixIcon: _searchController.text.isNotEmpty
              ? IconButton(
                  icon: const Icon(Icons.close_rounded, color: AppColors.textSecondary, size: 18),
                  onPressed: _clearSearch,
                )
              : null,
          border: InputBorder.none,
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
        ),
      ),
    );
  }

  Widget _buildFilterTabs(Color accent) {
    final liveTotal = _filteredLive.length + _filteredM3u.length;
    final vodTotal = _filteredVod.length;
    final seriesTotal = _filteredSeries.length;
    final total = _totalResultsCount;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: const BoxDecoration(
        color: AppColors.background,
        border: Border(bottom: BorderSide(color: AppColors.borderSubtle, width: 1)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _buildTabChip('Todos ($total)', SearchFilterTab.all, accent),
            const SizedBox(width: 8),
            _buildTabChip('TV ao vivo ($liveTotal)', SearchFilterTab.live, accent),
            const SizedBox(width: 8),
            _buildTabChip('Filmes ($vodTotal)', SearchFilterTab.movies, accent),
            const SizedBox(width: 8),
            _buildTabChip('Séries ($seriesTotal)', SearchFilterTab.series, accent),
          ],
        ),
      ),
    );
  }

  Widget _buildTabChip(String label, SearchFilterTab tab, Color accent) {
    final isSelected = _selectedTab == tab;
    return _SearchTabChip(
      label: label,
      isSelected: isSelected,
      onTap: () => setState(() => _selectedTab = tab),
    );
  }

  Widget _buildBody(Color accent) {
    if (_isLoadingAll) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: accent),
            const SizedBox(height: 16),
            const Text(
              'Preparando catálogo para pesquisa...',
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 14),
            ),
          ],
        ),
      );
    }

    if (_loadingError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline_rounded, color: Color(0xFFEF5350), size: 48),
              const SizedBox(height: 12),
              Text(
                _loadingError!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xFFF5F8FC), fontSize: 14),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(backgroundColor: accent, foregroundColor: Colors.black),
                onPressed: _loadCatalogsForSearch,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Tentar Novamente'),
              ),
            ],
          ),
        ),
      );
    }

    if (_currentQuery.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.search_rounded, color: accent, size: 48),
              ),
              const SizedBox(height: 16),
              const Text(
                'Pesquisa Global no JessFlix',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFFF5F8FC),
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Digite o que deseja assistir para pesquisar simultaneamente em canais de TV ao vivo, filmes e séries.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 14, height: 1.4),
              ),
            ],
          ),
        ),
      );
    }

    if (_totalResultsCount == 0) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.search_off_rounded, color: Color(0xFF64748B), size: 56),
              const SizedBox(height: 16),
              Text(
                'Nenhum resultado para "$_currentQuery"',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFFF5F8FC),
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Verifique a ortografia ou tente palavras-chave diferentes.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }

    final entries = <_SearchListEntry>[];
    var remaining = _visibleResultLimit;
    var hasMore = false;

    void appendSection<T>(
      String title,
      IconData icon,
      Color color,
      List<T> items,
    ) {
      if (items.isEmpty) return;
      if (remaining <= 0) {
        hasMore = true;
        return;
      }
      entries.add(_SearchListEntry.header(
        headerTitle: title,
        headerIcon: icon,
        headerColor: color,
      ));
      final takeCount = items.length <= remaining ? items.length : remaining;
      for (var i = 0; i < takeCount; i++) {
        entries.add(_SearchListEntry.item(items[i] as Object));
      }
      remaining -= takeCount;
      if (takeCount < items.length) {
        hasMore = true;
      }
    }

    if (_selectedTab == SearchFilterTab.all || _selectedTab == SearchFilterTab.live) {
      final combinedLive = <Object>[..._filteredLive, ..._filteredM3u];
      appendSection(
        'TV ao vivo (${combinedLive.length})',
        Icons.live_tv_rounded,
        accent,
        combinedLive,
      );
    }

    if (_selectedTab == SearchFilterTab.all || _selectedTab == SearchFilterTab.movies) {
      appendSection(
        'Filmes (${_filteredVod.length})',
        Icons.movie_outlined,
        const Color(0xFF29B6F6),
        _filteredVod,
      );
    }

    if (_selectedTab == SearchFilterTab.all || _selectedTab == SearchFilterTab.series) {
      appendSection(
        'Séries (${_filteredSeries.length})',
        Icons.video_library_outlined,
        const Color(0xFF1E88E5),
        _filteredSeries,
      );
    }

    if (hasMore) {
      entries.add(const _SearchListEntry.loadMore());
    }

    if (entries.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.filter_list_off_rounded, color: Color(0xFF64748B), size: 48),
              const SizedBox(height: 12),
              Text(
                'Nenhum resultado nesta aba para "$_currentQuery"',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFFF5F8FC),
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Selecione "Todos" acima para ver os resultados encontrados em outras categorias.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        if (entry.headerTitle != null) {
          return Padding(
            padding: EdgeInsets.only(top: index == 0 ? 0 : 12, bottom: 12),
            child: _buildSectionHeader(
              entry.headerTitle!,
              entry.headerIcon!,
              entry.headerColor!,
            ),
          );
        }
        if (entry.isLoadMore) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Center(
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.surfaceSecondary,
                  foregroundColor: AppColors.focusCyan,
                ),
                onPressed: () {
                  setState(() {
                    _visibleResultLimit += _pageIncrement;
                  });
                },
                icon: const Icon(Icons.expand_more_rounded),
                label: const Text('Carregar mais resultados'),
              ),
            ),
          );
        }

        final obj = entry.item;
        if (obj is XtreamLiveStream) {
          return _buildLiveItemTile(obj, accent);
        } else if (obj is M3uChannel) {
          return _buildM3uItemTile(obj, accent);
        } else if (obj is XtreamVodStream) {
          return _buildVodItemTile(obj, const Color(0xFF29B6F6));
        } else if (obj is XtreamSeriesItem) {
          return _buildSeriesItemTile(obj, const Color(0xFF1E88E5));
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _buildSectionHeader(String title, IconData icon, Color color) {
    return Row(
      children: [
        Icon(icon, color: color, size: 20),
        const SizedBox(width: 8),
        Text(
          title,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
            color: color,
            letterSpacing: 0.3,
          ),
        ),
      ],
    );
  }

  Widget _buildLiveItemTile(XtreamLiveStream stream, Color accent) {
    return _buildResultTile(
      title: stream.name,
      subtitle: 'Canal de TV ao vivo',
      badgeText: 'CANAL',
      badgeColor: accent,
      imageUrl: stream.streamIcon,
      fallbackIcon: Icons.live_tv_rounded,
      onTap: () => _openLiveStream(stream),
    );
  }

  Widget _buildM3uItemTile(M3uChannel channel, Color accent) {
    return _buildResultTile(
      title: channel.name,
      subtitle: channel.groupTitle.isNotEmpty ? channel.groupTitle : 'Lista M3U',
      badgeText: 'CANAL',
      badgeColor: accent,
      imageUrl: channel.logoUrl,
      fallbackIcon: Icons.live_tv_rounded,
      onTap: () => _openM3uChannel(channel),
    );
  }

  Widget _buildVodItemTile(XtreamVodStream movie, Color color) {
    final rating = movie.rating != null && movie.rating!.isNotEmpty ? '★ ${movie.rating}' : null;
    return _buildResultTile(
      title: movie.name,
      subtitle: rating ?? 'Filme (VOD)',
      badgeText: 'FILME',
      badgeColor: color,
      imageUrl: movie.streamIcon,
      fallbackIcon: Icons.movie_outlined,
      onTap: () => _openVodDetail(movie),
    );
  }

  Widget _buildSeriesItemTile(XtreamSeriesItem series, Color color) {
    final info = series.genre != null && series.genre!.isNotEmpty ? series.genre! : 'Série';
    return _buildResultTile(
      title: series.name,
      subtitle: info,
      badgeText: 'SÉRIE',
      badgeColor: color,
      imageUrl: series.cover,
      fallbackIcon: Icons.video_library_outlined,
      onTap: () => _openSeriesDetail(series),
    );
  }

  Widget _buildResultTile({
    required String title,
    required String subtitle,
    required String badgeText,
    required Color badgeColor,
    required String? imageUrl,
    required IconData fallbackIcon,
    required VoidCallback onTap,
  }) {
    return _SearchResultTile(
      title: title,
      subtitle: subtitle,
      badgeText: badgeText,
      badgeColor: badgeColor,
      imageUrl: imageUrl,
      fallbackIcon: fallbackIcon,
      onTap: onTap,
    );
  }
}

class _SearchResultTile extends StatefulWidget {
  final String title;
  final String subtitle;
  final String badgeText;
  final Color badgeColor;
  final String? imageUrl;
  final IconData fallbackIcon;
  final VoidCallback onTap;

  const _SearchResultTile({
    required this.title,
    required this.subtitle,
    required this.badgeText,
    required this.badgeColor,
    required this.imageUrl,
    required this.fallbackIcon,
    required this.onTap,
  });

  @override
  State<_SearchResultTile> createState() => _SearchResultTileState();
}

class _SearchResultTileState extends State<_SearchResultTile> {
  bool _isFocused = false;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: FocusableActionDetector(
        shortcuts: DeviceUtils.dpadSelectShortcuts,
        onShowFocusHighlight: (v) => setState(() => _isFocused = v),
        actions: DeviceUtils.activateAction(widget.onTap),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            decoration: BoxDecoration(
              color: _isFocused ? AppColors.surfaceSecondary : AppColors.surfaceSecondary.withValues(alpha: 0.8),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: _isFocused ? AppColors.focusCyan : AppColors.borderSubtle,
                width: _isFocused ? AppColors.focusBorderWidth : 1,
              ),
              boxShadow: _isFocused
                  ? [
                      BoxShadow(
                        color: AppColors.focusCyan.withValues(alpha: 0.35),
                        blurRadius: 10,
                        spreadRadius: 1,
                      )
                    ]
                  : null,
            ),
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                // Capa / Thumbnail com fallback gracioso
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    width: 54,
                    height: 70,
                    color: AppColors.background,
                    child: widget.imageUrl != null && widget.imageUrl!.isNotEmpty
                        ? Image.network(
                            widget.imageUrl!,
                            fit: BoxFit.cover,
                            cacheWidth: 120,
                            cacheHeight: 160,
                            errorBuilder: (context, error, stackTrace) =>
                                Icon(widget.fallbackIcon, color: AppColors.textSecondary, size: 24),
                          )
                        : Icon(widget.fallbackIcon, color: AppColors.textSecondary, size: 24),
                  ),
                ),
                const SizedBox(width: 14),
                // Informações do item
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: widget.badgeColor.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: widget.badgeColor, width: 0.8),
                            ),
                            child: Text(
                              widget.badgeText,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: widget.badgeColor,
                                letterSpacing: 0.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        widget.title,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: _isFocused ? AppColors.focusCyan : AppColors.textPrimary,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        widget.subtitle,
                        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: _isFocused ? AppColors.focusCyan : AppColors.textSecondary,
                  size: 22,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SearchTabChip extends StatefulWidget {
  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  const _SearchTabChip({
    required this.label,
    required this.isSelected,
    required this.onTap,
  });

  @override
  State<_SearchTabChip> createState() => _SearchTabChipState();
}

class _SearchTabChipState extends State<_SearchTabChip> {
  bool _isFocused = false;
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final highlighted = _isFocused || _isHovered;
    return FocusableActionDetector(
      actions: DeviceUtils.activateAction(widget.onTap),
      shortcuts: DeviceUtils.dpadSelectShortcuts,
      onShowFocusHighlight: (v) => setState(() => _isFocused = v),
      onShowHoverHighlight: (v) => setState(() => _isHovered = v),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          canRequestFocus: false,
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(20),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            decoration: BoxDecoration(
              color: highlighted
                  ? AppColors.focusCyan.withValues(alpha: 0.16)
                  : (widget.isSelected
                      ? AppColors.primary.withValues(alpha: 0.18)
                      : AppColors.surfaceSecondary),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: highlighted
                    ? AppColors.focusCyan
                    : (widget.isSelected
                        ? AppColors.primary
                        : AppColors.borderSubtle),
                width: highlighted
                    ? AppColors.focusBorderWidth
                    : (widget.isSelected ? 1.5 : 1),
              ),
              boxShadow: highlighted
                  ? [
                      BoxShadow(
                        color: AppColors.focusCyan.withValues(alpha: 0.3),
                        blurRadius: 8,
                      ),
                    ]
                  : null,
            ),
            child: Text(
              widget.label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: (widget.isSelected || highlighted)
                    ? FontWeight.bold
                    : FontWeight.normal,
                color: highlighted
                    ? Colors.white
                    : (widget.isSelected
                        ? AppColors.primary
                        : AppColors.textSecondary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
