import 'dart:ui';

import 'package:pure_music/component/adaptive_action_layout.dart';
import 'package:pure_music/component/alphabet_index_bar.dart';
import 'package:pure_music/component/list_locate_buttons.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/enums.dart';
import 'package:pure_music/core/hotkeys.dart';
import 'package:pure_music/core/list_action_state.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/page/uni_detail_header_blur.dart';
import 'package:pure_music/page/uni_detail_header_layout.dart';
import 'package:pure_music/page/uni_page.dart';
import 'package:pure_music/page/uni_page_components.dart';
import 'package:pure_music/play_service/play_service.dart';
import 'package:pure_music/component/stacked_list_view.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

/// `ArtistDetailPage`, `AlbumDetailPage` 页面的主要组件。
///
/// `P`: 第一内容；`S`: 第二内容（主要）；`T`: 第三内容
///
/// 例如：对于 `ArtistDetailPage` 来说，
/// `P` 是 `Artist` 类，`S` 是 `Audio` 类，`T` 是 `Album` 类
///
/// `multiSelectController` 可以使页面进入多选状态。如果它不为空，则 `multiSelectViewActions` 也不可为空
class UniDetailPage<P, S, T> extends StatefulWidget {
  const UniDetailPage({
    super.key,
    required this.pref,
    required this.primaryContent,
    required this.primaryPic,
    required this.picShape,
    required this.title,
    required this.subtitle,
    required this.secondaryContent,
    required this.secondaryContentBuilder,
    this.secondaryContentSectionBuilder,
    this.tertiaryContentTitle,
    this.tertiaryContent,
    this.tertiaryContentBuilder,
    required this.enableShufflePlay,
    this.enablePlayAll = false,
    required this.enableSortMethod,
    required this.enableSortOrder,
    required this.enableSecondaryContentViewSwitch,
    this.sortMethods,
    this.multiSelectController,
    this.multiSelectViewActions,
    this.enableTabs = false,
    this.secondaryContentTitle = '歌曲',
    this.tertiaryTabIcon = Symbols.list,
    this.onSortMethodChanged,
    this.extraActions,
    this.bodyOverride,
    this.onPrimaryPicTap,
    this.picTapLabel = '更换封面',
    this.picTapIcon = Symbols.brush,
    this.primaryPicBusy = false,
    this.enableSearch = false,
    this.searchQuery = '',
    this.onSearchChanged,
    this.locateButtonsController,
    this.heroTag,
    this.primaryPicSeed,
    this.primaryPicFallback,
    this.headerTrailing,
    this.headerTrailingSideMinWidth = 0,
    this.headerCoverOverlay,
    this.subtitleExtra,
  });

  final PagePreference pref;

  final P primaryContent;

  /// 用来展示内容图片，较高清
  final Future<ImageProvider?> primaryPic;

  final PicShape picShape;

  final String title;
  final String subtitle;

  final List<S> secondaryContent;
  final ContentBuilder<S> secondaryContentBuilder;
  final Widget? Function(BuildContext context, S content, int index)?
  secondaryContentSectionBuilder;

  final String? tertiaryContentTitle;
  final List<T>? tertiaryContent;
  final ContentBuilder<T>? tertiaryContentBuilder;

  final bool enableShufflePlay;
  final bool enablePlayAll;
  final bool enableSortMethod;
  final bool enableSortOrder;
  final bool enableSecondaryContentViewSwitch;

  final List<SortMethodDesc<S>>? sortMethods;

  final MultiSelectController<S>? multiSelectController;
  final List<Widget>? multiSelectViewActions;

  final bool enableTabs;
  final String secondaryContentTitle;
  final IconData tertiaryTabIcon;
  final VoidCallback? onSortMethodChanged;
  final List<Widget>? extraActions;
  final Widget? bodyOverride;
  final VoidCallback? onPrimaryPicTap;

  /// 头图悬停提示文案。
  final String picTapLabel;

  /// 头图悬停提示图标。
  final IconData picTapIcon;

  final bool primaryPicBusy;
  final bool enableSearch;
  final String searchQuery;
  final ValueChanged<String>? onSearchChanged;

  /// 覆盖默认活动滚动控制器（bodyOverride 使用外部列表时传入）。
  final ScrollController? locateButtonsController;

  /// Hero 共享元素动画标签。传入后头图会与来源列表的封面配对飞行。
  final String? heroTag;

  /// 列表上已经在显示的封面。飞行动画落地时先画它，避免头图重新加载闪一下。
  final ImageProvider? primaryPicSeed;

  /// 主封面解码失败时回退显示的本地封面。
  final ImageProvider? primaryPicFallback;

  /// 头部附加内容，例如专辑的在线信息面板。宽屏在右侧，中等宽度移到标题下方，
  /// 窄屏不展示。
  final Widget? headerTrailing;

  /// 头部右侧摆放 [headerTrailing] 所需的最小宽度。低于该值时面板移到
  /// 标题下方，避免挤压标题与操作区。
  final double headerTrailingSideMinWidth;

  /// 叠加在头图上的控件，例如在线封面切换器。
  final Widget? headerCoverOverlay;

  /// 标题下方附加的一行内容，例如歌手详情页的关联歌手入口。
  final Widget? subtitleExtra;

  @override
  State<UniDetailPage<P, S, T>> createState() => _UniDetailPageState<P, S, T>();
}

class _UniDetailPageState<P, S, T> extends State<UniDetailPage<P, S, T>> {
  static const _headerCollapseExtent = 120.0;
  static const _listItemExtent = 64.0;
  static const _sectionHeaderExtent = 44.0;

  late SortMethodDesc<S>? currSortMethod = resolveSortMethod(
    widget.pref,
    widget.sortMethods,
  );
  late SortOrder currSortOrder = widget.pref.sortOrder;
  late ContentView currContentView = widget.pref.contentView;
  int _currentTabIndex = 0;
  final _searchController = TextEditingController();
  final _secondaryScrollController = SmoothScrollController();
  final _tertiaryScrollController = SmoothScrollController();
  final _combinedScrollController = SmoothScrollController();
  Map<String, int> _alphabetSectionIndexes = const {};
  double _contentViewportWidth = 0;

  /// 折叠进度处于静止区间（完全展开/完全折叠）时复用的头部 widget。
  /// 滚动期间 [AnimatedBuilder] 每帧重建会重新执行 builder，命中缓存后
  /// 返回同一个 widget 实例，Element 走 identical 快速路径，避免每帧
  /// 重新计算封面尺寸、阴影与副标题透明度。
  Widget? _staticHeaderCache;

  /// 缓存对应的折叠进度端点：-1 表示无缓存，0 表示完全展开，1 表示完全折叠。
  double _staticHeaderCacheProgress = -1;

  /// 缓存对应的多选态，多选切换时头部操作区不同，必须失效重建。
  bool? _staticHeaderCacheMultiSelect;

  void _invalidateStaticHeaderCache() {
    _staticHeaderCache = null;
    _staticHeaderCacheProgress = -1;
    _staticHeaderCacheMultiSelect = null;
  }

  bool get _hasTertiaryContent =>
      canShowRelatedContentTab(widget.tertiaryContent?.length ?? 0);

  ScrollController get _activeScrollController {
    if (widget.bodyOverride != null) {
      return widget.locateButtonsController ?? _combinedScrollController;
    }
    if (widget.enableTabs && _hasTertiaryContent) {
      return _currentTabIndex == 0
          ? _secondaryScrollController
          : _tertiaryScrollController;
    }
    return _combinedScrollController;
  }

  bool _enableHeaderCollapse(BuildContext context) =>
      AppSettings.instance.enableDetailHeaderCollapseMotion &&
      !MediaQuery.disableAnimationsOf(context) &&
      MediaQuery.sizeOf(context).width >= 560;

  double get _headerCollapseProgress {
    final positions = _activeScrollController.positions;
    if (positions.length != 1) return 0;
    return (positions.first.pixels / _headerCollapseExtent).clamp(0.0, 1.0);
  }

  /// 当前正在播放乐曲在列表中的索引；不在列表中或当前视图不可定位时返回 null。
  int? _locateTargetAt() {
    if (widget.enableTabs && _hasTertiaryContent && _currentTabIndex == 1) {
      return null;
    }
    if (widget.bodyOverride != null) return null;
    final nowPlaying = PlayService.instance.playbackService.nowPlaying;
    if (nowPlaying == null) return null;
    final targetAt = widget.secondaryContent.indexWhere(
      (item) => item is Audio && item.path == nowPlaying.path,
    );
    return targetAt < 0 ? null : targetAt;
  }

  /// 按钮浮层不拦截滚轮：把滚轮位移转发给列表的平滑滚动。
  void _forwardWheelToList(double delta) {
    if (!AppSettings.instance.enableStackedScrollEffect ||
        MediaQuery.disableAnimationsOf(context)) {
      return;
    }
    final controller = _activeScrollController;
    if (!controller.hasClients) return;
    final position = controller.position;
    if (position is SmoothScrollPosition) {
      position.pointerScroll(delta);
    }
  }

  /// 平滑滚动到指定位置。行滚出视口后 key 会被卸掉，所以按偏移定位，不依赖 item context。
  void _smoothScrollTo(double offset) {
    final controller = _activeScrollController;
    if (!controller.hasClients) return;
    final position = controller.position;
    if (position is SmoothScrollPosition) {
      position.smoothScrollTo(offset);
      return;
    }
    controller.animateTo(
      offset.clamp(position.minScrollExtent, position.maxScrollExtent),
      duration: const Duration(milliseconds: 250),
      curve: Curves.fastOutSlowIn,
    );
  }

  /// 定位到指定行。
  void _scrollToIndex(int targetAt) {
    if (targetAt < 0 || targetAt >= widget.secondaryContent.length) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_activeScrollController.hasClients) return;
      _smoothScrollTo(_offsetForIndex(targetAt));
    });
  }

  void _jumpToIndex(int targetAt) {
    if (targetAt < 0 || targetAt >= widget.secondaryContent.length) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_activeScrollController.hasClients) return;
      final position = _activeScrollController.position;
      _activeScrollController.jumpTo(
        _offsetForIndex(
          targetAt,
        ).clamp(position.minScrollExtent, position.maxScrollExtent),
      );
    });
  }

  void _updateAlphabetSections() {
    final valueOf = currSortMethod?.alphabetValueOf;
    if (valueOf == null || widget.secondaryContent.length < 2) {
      _alphabetSectionIndexes = const {};
      return;
    }
    final indexes = <String, int>{};
    for (var i = 0; i < widget.secondaryContent.length; i++) {
      indexes.putIfAbsent(
        alphabetSectionFor(valueOf(widget.secondaryContent[i])),
        () => i,
      );
    }
    _alphabetSectionIndexes = indexes;
  }

  int _indexForOffset(double offset) {
    if (currContentView == ContentView.list) {
      final sectionBuilder = widget.secondaryContentSectionBuilder;
      if (sectionBuilder == null) {
        return (offset / _listItemExtent).floor().clamp(
          0,
          widget.secondaryContent.length - 1,
        );
      }
      if (widget.secondaryContent.isEmpty) return 0;
      var y = 0.0;
      for (var i = 0; i < widget.secondaryContent.length; i++) {
        final section = sectionBuilder(context, widget.secondaryContent[i], i);
        final height =
            _listItemExtent + (section != null ? _sectionHeaderExtent : 0.0);
        if (offset < y + height) return i;
        y += height;
      }
      return widget.secondaryContent.length - 1;
    }
    final crossAxisCount = _gridCrossAxisCount();
    final mainAxisStep =
        gridDelegate.mainAxisExtent! + gridDelegate.mainAxisSpacing;
    return ((offset / mainAxisStep).floor() * crossAxisCount).clamp(
      0,
      widget.secondaryContent.length - 1,
    );
  }

  int _gridCrossAxisCount() {
    final crossAxisExtent = _contentViewportWidth > 0
        ? _contentViewportWidth
        : SidebarMotionScope.columnLayoutWidthOf(context);
    return maxExtentGridCrossAxisCount(
      crossAxisExtent: crossAxisExtent,
      maxCrossAxisExtent: gridDelegate.maxCrossAxisExtent,
      crossAxisSpacing: gridDelegate.crossAxisSpacing,
    );
  }

  double _offsetForIndex(int index) {
    if (currContentView == ContentView.list) {
      final sectionBuilder = widget.secondaryContentSectionBuilder;
      if (sectionBuilder == null) return index * _listItemExtent;
      var offset = 0.0;
      for (var i = 0; i <= index && i < widget.secondaryContent.length; i++) {
        final section = sectionBuilder(context, widget.secondaryContent[i], i);
        if (section != null) offset += _sectionHeaderExtent;
        if (i < index) offset += _listItemExtent;
      }
      return offset;
    }
    final crossAxisCount = _gridCrossAxisCount();
    final mainAxisStep =
        gridDelegate.mainAxisExtent! + gridDelegate.mainAxisSpacing;
    return (index ~/ crossAxisCount) * mainAxisStep;
  }

  @override
  void initState() {
    super.initState();
    currSortMethod?.method(widget.secondaryContent, currSortOrder);
    _updateAlphabetSections();
  }

  @override
  void dispose() {
    _invalidateStaticHeaderCache();
    _searchController.dispose();
    _secondaryScrollController.dispose();
    _tertiaryScrollController.dispose();
    _combinedScrollController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 主题亮度与 MediaQuery（compact/宽度）变化时头部外观可能改变，
    // 失效静态缓存，避免返回过期封面阴影或标题形态。
    _invalidateStaticHeaderCache();
  }

  @override
  void didUpdateWidget(covariant UniDetailPage<P, S, T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    _invalidateStaticHeaderCache();
    final resolvedSortMethod = resolveSortMethod(
      widget.pref,
      widget.sortMethods,
    );
    if (resolvedSortMethod != null) {
      currSortMethod = resolvedSortMethod;
    }
    currContentView = resolveContentViewAvailabilityChange(
      currentView: currContentView,
      preferredView: widget.pref.contentView,
      wasSwitchAvailable: oldWidget.enableSecondaryContentViewSwitch,
      isSwitchAvailable: widget.enableSecondaryContentViewSwitch,
    );
    currSortMethod?.method(widget.secondaryContent, currSortOrder);
    _updateAlphabetSections();
  }

  void setSortMethod(SortMethodDesc<S> sortMethod) {
    setState(() {
      currSortMethod = sortMethod;
      widget.pref.sortMethod = widget.sortMethods?.indexOf(sortMethod) ?? 0;
      currSortMethod?.method(widget.secondaryContent, currSortOrder);
      _updateAlphabetSections();
    });
    widget.onSortMethodChanged?.call();
  }

  void setSortOrder(SortOrder sortOrder) {
    setState(() {
      currSortOrder = sortOrder;
      widget.pref.sortOrder = sortOrder;
      currSortMethod?.method(widget.secondaryContent, currSortOrder);
      _updateAlphabetSections();
    });
  }

  void setContentView(ContentView contentView) {
    setState(() {
      currContentView = contentView;
      widget.pref.contentView = contentView;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    final List<Widget> actions = [];
    if (widget.enablePlayAll) {
      actions.add(PlayAll<S>(contentList: widget.secondaryContent));
    }
    if (widget.enableShufflePlay) {
      actions.add(ShufflePlay<S>(contentList: widget.secondaryContent));
    }
    if (widget.enableSortMethod) {
      actions.add(
        SortMethodComboBox<S>(
          sortMethods: widget.sortMethods!,
          contentList: widget.secondaryContent,
          currSortMethod: currSortMethod!,
          setSortMethod: setSortMethod,
        ),
      );
    }
    if (widget.enableSortOrder) {
      actions.add(
        SortOrderSwitch<S>(
          sortOrder: currSortOrder,
          setSortOrder: setSortOrder,
        ),
      );
    }
    if (widget.enableSecondaryContentViewSwitch) {
      actions.add(
        ContentViewSwitch<S>(
          contentView: currContentView,
          setContentView: setContentView,
        ),
      );
    }
    if (widget.extraActions != null) {
      actions.addAll(widget.extraActions!);
    }

    return widget.multiSelectController == null
        ? result(null, actions, scheme)
        : ListenableBuilder(
            listenable: widget.multiSelectController!,
            builder: (context, _) =>
                result(widget.multiSelectController!, actions, scheme),
          );
  }

  Widget result(
    MultiSelectController<S>? multiSelectController,
    List<Widget> actions,
    ColorScheme scheme,
  ) {
    final hasTertiaryContent = canShowRelatedContentTab(
      widget.tertiaryContent?.length ?? 0,
    );
    final currentTabIndex = hasTertiaryContent ? _currentTabIndex : 0;
    return ListenableBuilder(
      listenable: AppSettings.backgroundNotifier,
      builder: (context, _) => _buildResultScaffold(
        multiSelectController: multiSelectController,
        actions: actions,
        scheme: scheme,
        hasTertiaryContent: hasTertiaryContent,
        currentTabIndex: currentTabIndex,
      ),
    );
  }

  Widget _buildResultScaffold({
    required MultiSelectController<S>? multiSelectController,
    required List<Widget> actions,
    required ColorScheme scheme,
    required bool hasTertiaryContent,
    required int currentTabIndex,
  }) {
    final useAppBackground =
        AppSettings.instance.appBackgroundImagePath != null ||
        AppSettings.instance.appWindowTransparent;
    return ColoredBox(
      color: useAppBackground ? Colors.transparent : scheme.surfaceContainer,
      child: Stack(
        children: [
          if (!useAppBackground)
            Positioned.fill(
              child: DetailCoverAtmosphere(pic: widget.primaryPic),
            ),
          Column(
            children: [
              _buildResultHeader(actions, multiSelectController),
              Expanded(
                child: _buildResultBody(
                  multiSelectController: multiSelectController,
                  scheme: scheme,
                  hasTertiaryContent: hasTertiaryContent,
                  currentTabIndex: currentTabIndex,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildResultHeader(
    List<Widget> actions,
    MultiSelectController<S>? multiSelectController,
  ) {
    // 只有 State.build（或多选切换）重新执行才会走到这里；滚动仅触发下方
    // AnimatedBuilder 的局部重建。因此在入口失效缓存即可跟随数据变化，
    // 又不会在滚动期间清掉缓存。
    _invalidateStaticHeaderCache();
    return ListenableBuilder(
      listenable: AppSettings.listMotionNotifier,
      builder: (context, _) {
        Widget buildHeader(double collapseProgress) => UniDetailPageHeader(
          pic: widget.primaryPic,
          picShape: widget.picShape,
          title: widget.title,
          subtitle: widget.subtitle,
          actions: actions,
          multiSelectController: multiSelectController,
          multiSelectViewActions: widget.multiSelectViewActions,
          onPicTap: widget.onPrimaryPicTap,
          picTapLabel: widget.picTapLabel,
          picTapIcon: widget.picTapIcon,
          picBusy: widget.primaryPicBusy,
          searchController: widget.enableSearch ? _searchController : null,
          searchQuery: widget.searchQuery,
          onSearchChanged: widget.onSearchChanged,
          collapseProgress: collapseProgress,
          heroTag: widget.heroTag,
          initialPic: widget.primaryPicSeed,
          fallbackPic: widget.primaryPicFallback,
          headerTrailing: widget.headerTrailing,
          trailingSideMinWidth: widget.headerTrailingSideMinWidth,
          headerCoverOverlay: widget.headerCoverOverlay,
          subtitleExtra: widget.subtitleExtra,
        );
        if (!_enableHeaderCollapse(context)) {
          return _cachedStaticHeader(0, buildHeader, multiSelectController);
        }
        return AnimatedBuilder(
          animation: _activeScrollController,
          builder: (context, _) {
            final progress = _headerCollapseProgress;
            // 静止区间：clamp 边界处端点形态与逐帧计算的 lerp 结果完全相等。
            if (progress <= 0) {
              return _cachedStaticHeader(0, buildHeader, multiSelectController);
            }
            if (progress >= 1) {
              return _cachedStaticHeader(1, buildHeader, multiSelectController);
            }
            // 过渡区间保持逐帧与现状一致。
            return buildHeader(progress);
          },
        );
      },
    );
  }

  /// 返回指定端点的静态头部 widget。滚动期间命中缓存后直接复用同一个
  /// widget 实例，Element 走 identical 快速路径，不再执行封面 lerp、
  /// BoxShadow 构造与副标题 heightFactor/Opacity 的每帧布局。
  Widget _cachedStaticHeader(
    double progress,
    Widget Function(double) buildHeader,
    MultiSelectController<S>? multiSelectController,
  ) {
    final multiSelect = multiSelectController?.enableMultiSelectView ?? false;
    final cached = _staticHeaderCache;
    if (cached != null &&
        _staticHeaderCacheProgress == progress &&
        _staticHeaderCacheMultiSelect == multiSelect) {
      return cached;
    }
    final header = buildHeader(progress);
    _staticHeaderCache = header;
    _staticHeaderCacheProgress = progress;
    _staticHeaderCacheMultiSelect = multiSelect;
    return header;
  }

  Widget _buildResultBody({
    required MultiSelectController<S>? multiSelectController,
    required ColorScheme scheme,
    required bool hasTertiaryContent,
    required int currentTabIndex,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16.0, 0.0, 16.0, 16.0),
      child: Column(
        children: [
          if (widget.enableTabs && hasTertiaryContent) ...[
            const SizedBox(height: 16.0),
            Align(alignment: Alignment.centerLeft, child: _buildTabBar(scheme)),
          ],
          const SizedBox(height: 16.0),
          Expanded(
            child: _resultStack(
              multiSelectController: multiSelectController,
              scheme: scheme,
              hasTertiaryContent: hasTertiaryContent,
              currentTabIndex: currentTabIndex,
            ),
          ),
        ],
      ),
    );
  }


  Widget _resultStack({
    required MultiSelectController<S>? multiSelectController,
    required ColorScheme scheme,
    required bool hasTertiaryContent,
    required int currentTabIndex,
  }) {
    return Stack(
      // 头部异常变高时正文可能只剩极小高度；裁剪掉浮层溢出，避免按钮
      // 绘制到头部或侧栏区域。
      clipBehavior: Clip.hardEdge,
      children: [
        Positioned.fill(
          child: _buildResultContentRow(
            multiSelectController: multiSelectController,
            scheme: scheme,
            hasTertiaryContent: hasTertiaryContent,
            currentTabIndex: currentTabIndex,
          ),
        ),
        ListLocateButtons(
          controller: _activeScrollController,
          locateTargetAt: _locateTargetAt,
          onScrollToIndex: _scrollToIndex,
          onWheel: _forwardWheelToList,
        ),
      ],
    );
  }

  Widget _buildResultContentRow({
    required MultiSelectController<S>? multiSelectController,
    required ColorScheme scheme,
    required bool hasTertiaryContent,
    required int currentTabIndex,
  }) {
    final showAlphabetIndex =
        widget.bodyOverride == null &&
        currentTabIndex == 0 &&
        _alphabetSectionIndexes.length >= 3;
    return Row(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              _contentViewportWidth = constraints.maxWidth;
              return MultiSelectPointerRegion<S>(
                controller: multiSelectController,
                child: _buildResultList(
                  multiSelectController: multiSelectController,
                  scheme: scheme,
                  hasTertiaryContent: hasTertiaryContent,
                  currentTabIndex: currentTabIndex,
                ),
              );
            },
          ),
        ),
        if (showAlphabetIndex)
          AlphabetIndexBar(
            controller: _activeScrollController,
            sectionIndexes: _alphabetSectionIndexes,
            indexForOffset: _indexForOffset,
            onSelectIndex: _jumpToIndex,
            onWheel: _forwardWheelToList,
            descending: currSortOrder == SortOrder.decending,
          ),
      ],
    );
  }


  Widget _resultListBody(
    MultiSelectController<S>? multiSelectController,
    ColorScheme scheme,
    bool hasTertiaryContent,
    int currentTabIndex,
  ) {
    if (widget.bodyOverride != null) return widget.bodyOverride!;
    if (!widget.enableTabs) {
      return _buildCombinedContent(multiSelectController, scheme);
    }
    return DirectionalTabView(
      index: currentTabIndex,
      children: [
        _buildSecondaryContent(multiSelectController, scheme),
        if (hasTertiaryContent) _buildTertiaryContent(scheme),
      ],
    );
  }

  Widget _buildResultList({
    required MultiSelectController<S>? multiSelectController,
    required ColorScheme scheme,
    required bool hasTertiaryContent,
    required int currentTabIndex,
  }) {
    return ListenableBuilder(
      listenable: AppSettings.listMotionNotifier,
      builder: (context, _) => _resultListBody(
        multiSelectController,
        scheme,
        hasTertiaryContent,
        currentTabIndex,
      ),
    );
  }

  Widget _buildTabBar(ColorScheme scheme) {
    final hasTertiary = canShowRelatedContentTab(
      widget.tertiaryContent?.length ?? 0,
    );
    final tabs = <(String, IconData)>[
      (widget.secondaryContentTitle, Symbols.music_note),
      if (hasTertiary)
        (widget.tertiaryContentTitle ?? '', widget.tertiaryTabIcon),
    ];
    return Wrap(
      spacing: 8.0,
      runSpacing: 8.0,
      children: List.generate(tabs.length, (i) {
        final selected = _currentTabIndex == i;
        final canSwitch = canSwitchTab(
          currentIndex: _currentTabIndex,
          targetIndex: i,
        );
        return OutlinedButton.icon(
          onPressed: canSwitch
              ? () => setState(() => _currentTabIndex = i)
              : null,
          icon: Icon(tabs[i].$2, size: 18),
          label: Text(tabs[i].$1),
          style: ButtonStyle(
            foregroundColor: WidgetStatePropertyAll(
              selected ? scheme.onSecondaryContainer : scheme.onSurfaceVariant,
            ),
            backgroundColor: WidgetStatePropertyAll(
              selected
                  ? scheme.secondaryContainer
                  : scheme.surfaceContainerHighest,
            ),
            side: WidgetStatePropertyAll(
              BorderSide(color: selected ? scheme.primary : scheme.outline),
            ),
            shape: WidgetStatePropertyAll(
              RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
            ),
            padding: const WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
          ),
        );
      }),
    );
  }

  Widget _buildSecondaryContent(
    MultiSelectController<S>? multiSelectController,
    ColorScheme scheme,
  ) {
    final enableStackedEffect = AppSettings.instance.enableStackedScrollEffect;
    final enableSmoothScrolling =
        enableStackedEffect && !MediaQuery.disableAnimationsOf(context);
    return Material(
      borderRadius: AppRadius.smCircular,
      type: MaterialType.transparency,
      child: SidebarFrozenViewport(
        enabled: currContentView == ContentView.table,
        child: CustomScrollView(
          controller: _secondaryScrollController,
          physics: enableSmoothScrolling ? const SmoothScrollPhysics() : null,
          slivers: [
            _secondarySliver(
              multiSelectController,
              enableStackedEffect,
              _gridCrossAxisCount(),
            ),
            const SliverPadding(padding: EdgeInsets.only(bottom: 96.0)),
          ],
        ),
      ),
    );
  }

  Widget _secondarySliver(
    MultiSelectController<S>? multiSelectController,
    bool enableStackedEffect,
    int crossAxisCount,
  ) {
    return switch (currContentView) {
      ContentView.list when widget.secondaryContentSectionBuilder != null =>
        _secondarySectionedList(multiSelectController),
      ContentView.list => _secondaryFixedList(
        multiSelectController,
        enableStackedEffect,
      ),
      ContentView.table => _secondaryGrid(
        multiSelectController,
        enableStackedEffect,
        crossAxisCount,
      ),
    };
  }

  Widget _secondarySectionedList(
    MultiSelectController<S>? multiSelectController,
  ) {
    return SliverList.builder(
      itemCount: widget.secondaryContent.length,
      itemBuilder: (context, i) {
        final item = widget.secondaryContent[i];
        final section = widget.secondaryContentSectionBuilder!(
          context,
          item,
          i,
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ?section,
            SizedBox(
              height: _listItemExtent,
              child: widget.secondaryContentBuilder(
                context,
                item,
                i,
                multiSelectController,
                ContentView.list,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _secondaryFixedList(
    MultiSelectController<S>? multiSelectController,
    bool enableStackedEffect,
  ) {
    return SliverFixedExtentList.builder(
      itemExtent: _listItemExtent,
      itemCount: widget.secondaryContent.length,
      itemBuilder: (context, i) => StackedSliverItem(
        controller: _secondaryScrollController,
        rowIndex: i,
        itemExtent: _listItemExtent,
        enabled: enableStackedEffect,
        child: widget.secondaryContentBuilder(
          context,
          widget.secondaryContent[i],
          i,
          multiSelectController,
          ContentView.list,
        ),
      ),
    );
  }

  Widget _secondaryGrid(
    MultiSelectController<S>? multiSelectController,
    bool enableStackedEffect,
    int crossAxisCount,
  ) {
    return SliverGrid.builder(
      gridDelegate: gridDelegate,
      itemCount: widget.secondaryContent.length,
      itemBuilder: (context, i) => StackedSliverItem(
        controller: _secondaryScrollController,
        rowIndex: i ~/ crossAxisCount,
        itemExtent: gridDelegate.mainAxisExtent! + gridDelegate.mainAxisSpacing,
        enabled: enableStackedEffect,
        child: widget.secondaryContentBuilder(
          context,
          widget.secondaryContent[i],
          i,
          multiSelectController,
          ContentView.table,
        ),
      ),
    );
  }

  Widget _buildTertiaryContent(ColorScheme scheme) {
    if (widget.tertiaryContent == null ||
        widget.tertiaryContent!.isEmpty ||
        widget.tertiaryContentBuilder == null) {
      return const SizedBox.shrink();
    }
    final enableStackedEffect = AppSettings.instance.enableStackedScrollEffect;
    final enableSmoothScrolling =
        enableStackedEffect && !MediaQuery.disableAnimationsOf(context);
    return Material(
      borderRadius: AppRadius.smCircular,
      type: MaterialType.transparency,
      child: _tertiaryScrollView(
        enableStackedEffect,
        enableSmoothScrolling,
      ),
    );
  }

  Widget _tertiaryScrollView(
    bool enableStackedEffect,
    bool enableSmoothScrolling,
  ) {
    final crossAxisCount = _gridCrossAxisCount();
    final content = CustomScrollView(
      controller: _tertiaryScrollController,
      physics: enableSmoothScrolling ? const SmoothScrollPhysics() : null,
      slivers: [
        _tertiaryGrid(enableStackedEffect, crossAxisCount),
        const SliverPadding(padding: EdgeInsets.only(bottom: 96.0)),
      ],
    );
    return SidebarFrozenViewport(child: content);
  }

  Widget _tertiaryGrid(bool enableStackedEffect, int crossAxisCount) {
    return SliverGrid.builder(
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 300,
        mainAxisExtent: 72,
        mainAxisSpacing: 8.0,
        crossAxisSpacing: 8.0,
      ),
      itemCount: widget.tertiaryContent!.length,
      itemBuilder: (context, i) => StackedSliverItem(
        controller: _tertiaryScrollController,
        rowIndex: i ~/ crossAxisCount,
        itemExtent: 80,
        enabled: enableStackedEffect,
        child: widget.tertiaryContentBuilder!(
          context,
          widget.tertiaryContent![i],
          i,
          null,
          ContentView.list,
        ),
      ),
    );
  }

  Widget _buildCombinedContent(
    MultiSelectController<S>? multiSelectController,
    ColorScheme scheme,
  ) {
    final enableStackedEffect = AppSettings.instance.enableStackedScrollEffect;
    final enableSmoothScrolling =
        enableStackedEffect && !MediaQuery.disableAnimationsOf(context);
    final crossAxisCount = _gridCrossAxisCount();
    return Material(
      borderRadius: AppRadius.smCircular,
      type: MaterialType.transparency,
      child: SidebarFrozenViewport(
        enabled: currContentView == ContentView.table,
        child: CustomScrollView(
          controller: _combinedScrollController,
          physics: enableSmoothScrolling ? const SmoothScrollPhysics() : null,
          slivers: [
            _combinedPrimarySliver(
              multiSelectController,
              enableStackedEffect,
              crossAxisCount,
            ),
            ..._combinedTertiarySlivers(
              scheme,
              enableStackedEffect,
              crossAxisCount,
            ),
            const SliverPadding(padding: EdgeInsets.only(bottom: 96.0)),
          ],
        ),
      ),
    );
  }

  Widget _combinedPrimarySliver(
    MultiSelectController<S>? multiSelectController,
    bool enableStackedEffect,
    int crossAxisCount,
  ) {
    return switch (currContentView) {
      ContentView.list when widget.secondaryContentSectionBuilder != null =>
        _combinedSectionedList(multiSelectController),
      ContentView.list => _combinedFixedList(
        multiSelectController,
        enableStackedEffect,
      ),
      ContentView.table => _combinedGrid(
        multiSelectController,
        enableStackedEffect,
        crossAxisCount,
      ),
    };
  }

  Widget _combinedSectionedList(
    MultiSelectController<S>? multiSelectController,
  ) {
    return SliverList.builder(
      itemCount: widget.secondaryContent.length,
      itemBuilder: (context, i) {
        final item = widget.secondaryContent[i];
        final section = widget.secondaryContentSectionBuilder!(
          context,
          item,
          i,
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ?section,
            SizedBox(
              height: _listItemExtent,
              child: widget.secondaryContentBuilder(
                context,
                item,
                i,
                multiSelectController,
                ContentView.list,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _combinedFixedList(
    MultiSelectController<S>? multiSelectController,
    bool enableStackedEffect,
  ) {
    return SliverFixedExtentList.builder(
      itemExtent: _listItemExtent,
      itemCount: widget.secondaryContent.length,
      itemBuilder: (context, i) => StackedSliverItem(
        controller: _combinedScrollController,
        rowIndex: i,
        itemExtent: _listItemExtent,
        enabled: enableStackedEffect,
        child: widget.secondaryContentBuilder(
          context,
          widget.secondaryContent[i],
          i,
          multiSelectController,
          ContentView.list,
        ),
      ),
    );
  }

  Widget _combinedGrid(
    MultiSelectController<S>? multiSelectController,
    bool enableStackedEffect,
    int crossAxisCount,
  ) {
    return SliverGrid.builder(
      gridDelegate: gridDelegate,
      itemCount: widget.secondaryContent.length,
      itemBuilder: (context, i) => StackedSliverItem(
        controller: _combinedScrollController,
        rowIndex: i ~/ crossAxisCount,
        itemExtent: gridDelegate.mainAxisExtent! + gridDelegate.mainAxisSpacing,
        enabled: enableStackedEffect,
        child: widget.secondaryContentBuilder(
          context,
          widget.secondaryContent[i],
          i,
          multiSelectController,
          ContentView.table,
        ),
      ),
    );
  }

  List<Widget> _combinedTertiarySlivers(
    ColorScheme scheme,
    bool enableStackedEffect,
    int crossAxisCount,
  ) {
    if (widget.tertiaryContent == null ||
        widget.tertiaryContent!.isEmpty ||
        widget.tertiaryContentTitle == null) {
      return const [];
    }
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.all(8.0),
          child: Text(
            widget.tertiaryContentTitle!,
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.sectionTitle,
              fontWeight: AppType.weightBold,
            ),
          ),
        ),
      ),
      SliverGrid.builder(
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 300,
          mainAxisExtent: 72,
          mainAxisSpacing: 8.0,
          crossAxisSpacing: 8.0,
        ),
        itemCount: widget.tertiaryContent!.length,
        itemBuilder: (context, i) => StackedSliverItem(
          controller: _combinedScrollController,
          rowIndex: i ~/ crossAxisCount,
          itemExtent: 80,
          enabled: enableStackedEffect,
          child: widget.tertiaryContentBuilder!(
            context,
            widget.tertiaryContent![i],
            i,
            null,
            ContentView.list,
          ),
        ),
      ),
    ];
  }
}

enum PicShape { oval, rrect }

class _ActionsRow extends StatelessWidget {
  const _ActionsRow({
    required this.actions,
    this.searchController,
    required this.searchQuery,
    this.onSearchChanged,
    required this.scheme,
  });

  final List<Widget> actions;
  final TextEditingController? searchController;
  final String searchQuery;
  final ValueChanged<String>? onSearchChanged;
  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    final showSearch = searchController != null;
    final searchField = showSearch
        ? _CompactSearchBar(
            controller: searchController!,
            query: searchQuery,
            onChanged: onSearchChanged,
            scheme: scheme,
          )
        : null;

    if (SidebarMotionScope.hasScope(context)) {
      return AdaptiveActionLayout(
        compact: MediaQuery.sizeOf(context).width < 600,
        actions: actions,
        trailing: searchField,
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) => AdaptiveActionLayout(
        compact: SidebarMotionScope.layoutWidthOf(context, constraints.maxWidth) < 600,
        actions: actions,
        trailing: searchField,
      ),
    );
  }
}

class _CompactSearchBar extends StatefulWidget {
  const _CompactSearchBar({
    required this.controller,
    required this.query,
    this.onChanged,
    required this.scheme,
  });

  final TextEditingController controller;
  final String query;
  final ValueChanged<String>? onChanged;
  final ColorScheme scheme;

  @override
  State<_CompactSearchBar> createState() => _CompactSearchBarState();
}

class _CompactSearchBarState extends State<_CompactSearchBar> {
  late final FocusNode _focusNode;
  bool _isFocused = false;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    _focusNode.addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    setState(() => _isFocused = _focusNode.hasFocus);
    HotkeysHelper.onFocusChanges(_focusNode.hasFocus);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChanged);
    if (_focusNode.hasFocus) HotkeysHelper.onFocusChanges(false);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bgColor = _isFocused
        ? widget.scheme.secondaryContainer.withValues(alpha: 0.7)
        : widget.scheme.surfaceContainerHighest.withValues(alpha: 0.5);
    return SizedBox(
      height: 40.0,
      child: TextField(
        controller: widget.controller,
        focusNode: _focusNode,
        style: TextStyle(
          color: widget.scheme.onSurface,
          fontSize: AppType.body,
          fontWeight: AppType.weightRegular,
        ),
        decoration: _searchDecoration(bgColor),
        onChanged: widget.onChanged,
      ),
    );
  }

  InputDecoration _searchDecoration(Color bgColor) {
    return InputDecoration(
      isDense: true,
      filled: true,
      fillColor: bgColor,
      hintText: '搜索…',
      hintStyle: TextStyle(
        color: widget.scheme.onSurfaceVariant.withValues(alpha: 0.5),
        fontSize: AppType.body,
        fontWeight: AppType.weightRegular,
      ),
      prefixIcon: Padding(
        padding: const EdgeInsets.only(left: 10),
        child: Icon(
          Symbols.search,
          size: 18,
          color: widget.scheme.onSurfaceVariant.withValues(alpha: 0.6),
        ),
      ),
      prefixIconConstraints: const BoxConstraints(minWidth: 34, maxHeight: 40),
      suffixIcon: widget.query.isNotEmpty ? _searchClearButton() : null,
      suffixIconConstraints: const BoxConstraints(maxHeight: 40),
      border: OutlineInputBorder(
        borderRadius: AppRadius.mdCircular,
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: AppRadius.mdCircular,
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: AppRadius.mdCircular,
        borderSide: BorderSide(
          color: widget.scheme.primary.withValues(alpha: 0.5),
          width: 1.5,
        ),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    );
  }

  Widget _searchClearButton() {
    return IconButton(
      icon: Icon(
        Symbols.close,
        size: 16,
        color: widget.scheme.onSurfaceVariant.withValues(alpha: 0.6),
      ),
      onPressed: () {
        widget.controller.clear();
        widget.onChanged?.call('');
      },
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(
        minWidth: 30,
        maxWidth: 30,
        minHeight: 40,
        maxHeight: 40,
      ),
    );
  }
}

/// 详情页头部。公开以便布局回归测试直接构造。
class UniDetailPageHeader extends StatelessWidget {
  const UniDetailPageHeader({
    super.key,
    required this.pic,
    required this.picShape,
    required this.title,
    required this.subtitle,
    this.multiSelectController,
    required this.actions,
    this.multiSelectViewActions,
    this.onPicTap,
    this.picTapLabel = '更换封面',
    this.picTapIcon = Symbols.brush,
    this.picBusy = false,
    this.searchController,
    this.searchQuery = '',
    this.onSearchChanged,
    this.collapseProgress = 0,
    this.heroTag,
    this.initialPic,
    this.fallbackPic,
    this.headerTrailing,
    this.trailingSideMinWidth = 0,
    this.headerCoverOverlay,
    this.subtitleExtra,
  });

  final Future<ImageProvider?> pic;
  final PicShape picShape;

  final String title;
  final String subtitle;
  final MultiSelectController<dynamic>? multiSelectController;
  final List<Widget> actions;
  final List<Widget>? multiSelectViewActions;
  final VoidCallback? onPicTap;

  /// 悬停提示文案。
  final String picTapLabel;

  /// 悬停提示图标。
  final IconData picTapIcon;

  final bool picBusy;
  final TextEditingController? searchController;
  final String searchQuery;
  final ValueChanged<String>? onSearchChanged;
  final double collapseProgress;
  final String? heroTag;
  final ImageProvider? initialPic;
  final ImageProvider? fallbackPic;
  final Widget? headerTrailing;
  final double trailingSideMinWidth;
  final Widget? headerCoverOverlay;
  final Widget? subtitleExtra;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 头部附加面板按父级实际宽度决定摆放方式；侧栏展开后正文会明显变窄。
    return LayoutBuilder(
      builder: (context, constraints) =>
          _buildHeaderBody(context, theme, constraints),
    );
  }

  Widget _buildHeaderBody(
    BuildContext context,
    ThemeData theme,
    BoxConstraints constraints,
  ) {
    final scheme = theme.colorScheme;
    final layoutWidth = SidebarMotionScope.layoutWidthOf(
      context,
      constraints.maxWidth,
    );
    final compact = layoutWidth < 560;
    final expandedCoverSize = compact ? 156.0 : 200.0;
    // Scroll-scrubbed layout stays 1:1 with pixels. Easing the scrub
    // front-loads the collapse (easeOutCubic(0.5) ≈ 0.875) so the first
    // ticks read as a snap and the rest crawls.
    final progress = compact ? 0.0 : MotionCurve.scrub(collapseProgress);
    final coverSize = lerpDouble(expandedCoverSize, 72.0, progress)!;
    final gap = lerpDouble(compact ? 12.0 : 16.0, 12.0, progress)!;
    final titleSize = lerpDouble(
      compact ? AppType.pageTitle : AppType.hero,
      AppType.pageTitle,
      progress,
    )!;
    final expandedContentOpacity = 1.0 - progress;
    final horizontalInset = lerpDouble(compact ? 12.0 : 16.0, 12.0, progress)!;
    final verticalInset = lerpDouble(12.0, 8.0, progress)!;
    // 按封面、间距与 trailing 面板的实际宽度做预算：标题区至少保留可读
    // 宽度，右侧放不下时把面板移到标题下方，再窄则隐藏。
    final headerLayout = UniDetailHeaderLayout.resolve(
      maxWidth: constraints.maxWidth,
      horizontalInset: horizontalInset,
      coverSize: coverSize,
      gap: gap,
      hasTrailing: headerTrailing != null,
      trailingSideMinWidth: trailingSideMinWidth,
    );
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: horizontalInset,
        vertical: verticalInset,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            key: const ValueKey('detail-header-cover'),
            child: _headerCover(scheme, theme.brightness, coverSize),
          ),
          SizedBox(width: gap),
          Expanded(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: coverSize),
              child: _headerInfo(
                scheme,
                titleSize,
                expandedContentOpacity,
                headerLayout.showTrailing ? headerTrailing : null,
                headerLayout.trailingWidth,
                headerLayout.showStackedTrailing,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _headerCover(ColorScheme scheme, Brightness brightness, double size) {
    final image = _HoverableCover(
      futurePic: pic,
      initialPic: initialPic,
      fallbackPic: fallbackPic,
      picShape: picShape,
      scheme: scheme,
      size: size,
      onTap: onPicTap,
      tapLabel: picTapLabel,
      tapIcon: picTapIcon,
      busy: picBusy,
      placeholder: Icon(
        Symbols.queue_music,
        size: size,
        color: scheme.onSurface,
      ),
    );
    final framed = DecoratedBox(
      decoration: BoxDecoration(
        shape: picShape == PicShape.oval ? BoxShape.circle : BoxShape.rectangle,
        borderRadius: picShape == PicShape.rrect ? AppRadius.smCircular : null,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: brightness == Brightness.dark ? 0.30 : 0.18,
            ),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: image,
    );
    final base = heroTag == null ? framed : Hero(tag: heroTag!, child: framed);
    final overlay = headerCoverOverlay;
    if (overlay == null || size < 150) return base;
    return Stack(
      children: [base, Positioned.fill(child: overlay)],
    );
  }

  Widget _headerInfo(
    ColorScheme scheme,
    double titleSize,
    double expandedContentOpacity,
    Widget? trailing,
    double trailingWidth,
    bool stackTrailing,
  ) {
    final info = Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.end,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: titleSize,
            color: scheme.onSurface,
            fontWeight: AppType.weightBold,
          ),
        ),
        ClipRect(
          child: Align(
            alignment: Alignment.topLeft,
            heightFactor: expandedContentOpacity,
            child: Opacity(
              opacity: expandedContentOpacity,
              child: Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.body,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
        if (subtitleExtra != null)
          ClipRect(
            child: Align(
              alignment: Alignment.topLeft,
              heightFactor: expandedContentOpacity,
              child: Opacity(
                opacity: expandedContentOpacity,
                child: subtitleExtra,
              ),
            ),
          ),
        SizedBox(height: 8.0 * expandedContentOpacity),
        _ActionsRow(
          actions: multiSelectController == null
              ? actions
              : multiSelectController!.enableMultiSelectView
              ? multiSelectViewActions!
              : actions,
          searchController: searchController,
          searchQuery: searchQuery,
          onSearchChanged: onSearchChanged,
          scheme: scheme,
        ),
      ],
    );
    if (trailing == null) return info;
    if (stackTrailing) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          info,
          ClipRect(
            child: Align(
              alignment: Alignment.topLeft,
              heightFactor: expandedContentOpacity,
              child: Opacity(
                opacity: expandedContentOpacity,
                child: Padding(
                  padding: EdgeInsets.only(
                    top: 8.0 * expandedContentOpacity,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: UniDetailHeaderLayout.stackedMaxTrailingWidth,
                      maxHeight:
                          UniDetailHeaderLayout.stackedMaxTrailingHeight,
                    ),
                    child: KeyedSubtree(
                      key: const ValueKey('detail-header-trailing'),
                      child: trailing,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: UniDetailHeaderLayout.minInfoWidth,
            ),
            child: info,
          ),
        ),
        SizedBox(
          width:
              UniDetailHeaderLayout.trailingGap * expandedContentOpacity,
        ),
        Flexible(
          flex: 0,
          fit: FlexFit.loose,
          child: ClipRect(
            child: Align(
              alignment: Alignment.bottomRight,
              widthFactor: expandedContentOpacity,
              heightFactor: expandedContentOpacity,
              child: Opacity(
                opacity: expandedContentOpacity,
                child: SizedBox(
                  width: trailingWidth,
                  child: KeyedSubtree(
                    key: const ValueKey('detail-header-trailing'),
                    child: trailing,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _HoverableCover extends StatefulWidget {
  final Future<ImageProvider?> futurePic;
  final ImageProvider? initialPic;
  final ImageProvider? fallbackPic;
  final PicShape picShape;
  final ColorScheme scheme;
  final double size;
  final VoidCallback? onTap;
  final String tapLabel;
  final IconData tapIcon;
  final bool busy;
  final Widget placeholder;
  const _HoverableCover({
    required this.futurePic,
    this.initialPic,
    this.fallbackPic,
    required this.picShape,
    required this.scheme,
    required this.size,
    this.onTap,
    required this.tapLabel,
    required this.tapIcon,
    this.busy = false,
    required this.placeholder,
  });

  @override
  State<_HoverableCover> createState() => _HoverableCoverState();
}

class _HoverableCoverState extends State<_HoverableCover> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final cover = _coverImage();
    if (widget.onTap == null && !widget.busy) return cover;
    return MouseRegion(
      onEnter: (_) {
        if (!widget.busy) setState(() => _isHovered = true);
      },
      onExit: (_) => setState(() => _isHovered = false),
      child: GestureDetector(
        onTap: widget.busy ? null : widget.onTap,
        child: Stack(
          children: [
            cover,
            if (_isHovered || widget.busy) _coverOverlay(scheme),
          ],
        ),
      ),
    );
  }

  Widget _coverImage() {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: FutureBuilder(
        initialData: widget.initialPic,
        future: widget.futurePic,
        builder: (context, snapshot) => _coverSnapshot(snapshot),
      ),
    );
  }

  Widget _coverSnapshot(AsyncSnapshot<ImageProvider?> snapshot) {
    if (snapshot.hasError || snapshot.data == null) {
      if (!snapshot.hasError &&
          snapshot.connectionState != ConnectionState.done) {
        return const Center(child: CircularProgressIndicator());
      }
      final fallback = widget.fallbackPic;
      if (fallback == null) return widget.placeholder;
      return RepaintBoundary(
        child: _shapeCover(
          Image(
            image: _resizedCover(fallback),
            width: widget.size,
            height: widget.size,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => widget.placeholder,
          ),
        ),
      );
    }
    return RepaintBoundary(
      child: _shapeCover(
        Image(
          image: _resizedCover(snapshot.data!),
          width: widget.size,
          height: widget.size,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _errorCover(snapshot.data!),
        ),
      ),
    );
  }

  /// 在线封面按字节缓存原图，这里限制到实际显示像素，切换封面时不再解码整张。
  ImageProvider<Object> _resizedCover(ImageProvider<Object> provider) {
    final pixelWidth = (widget.size *
            MediaQuery.devicePixelRatioOf(context))
        .round();
    if (pixelWidth <= 0) return provider;
    return ResizeImage(
      provider,
      width: pixelWidth,
      height: pixelWidth,
      allowUpscaling: false,
    );
  }

  /// 在线封面解码失败时优先回退本地专辑封面；回退图也失败则显示占位。
  Widget _errorCover(ImageProvider failedProvider) {
    final fallback = widget.fallbackPic;
    if (fallback == null || identical(fallback, failedProvider)) {
      return widget.placeholder;
    }
    return Image(
      image: _resizedCover(fallback),
      width: widget.size,
      height: widget.size,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => widget.placeholder,
    );
  }

  Widget _shapeCover(Widget image) {
    return switch (widget.picShape) {
      PicShape.oval => ClipOval(child: image),
      PicShape.rrect => ClipRRect(
        borderRadius: AppRadius.smCircular,
        child: image,
      ),
    };
  }

  Widget _coverOverlay(ColorScheme scheme) {
    return Positioned.fill(
      child: Container(
        decoration: BoxDecoration(
          color: scheme.onSurface.withValues(alpha: 0.25),
          borderRadius: BorderRadius.circular(
            widget.picShape == PicShape.oval ? widget.size / 2 : AppRadius.sm,
          ),
        ),
        child: Center(child: _overlayStatus(scheme)),
      ),
    );
  }

  Widget _overlayStatus(ColorScheme scheme) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        widget.busy
            ? SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  color: scheme.onSurface,
                ),
              )
            : Icon(widget.tapIcon, size: 28, color: scheme.onSurface),
        const SizedBox(height: 4),
        Text(
          widget.busy ? '选择中' : widget.tapLabel,
          style: TextStyle(
            color: scheme.onSurface,
            fontSize: AppType.body,
          ),
        ),
      ],
    );
  }
}
