import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:fushi/src/focus/focus_geometry.dart';
import 'package:fushi/src/focus/fushi_focus_pane.dart';
import 'package:fushi/src/focus/page_scroll_registry.dart';

/// The curve every focus-driven scroll animates with.
const Curve _kFocusScrollCurve = Curves.easeOutCubic;

class FushiFocusScroll {
  const FushiFocusScroll._();

  static int _activeFocusScrolls = 0;

  /// True while a focus-driven scroll animation is in flight so floating chrome
  /// controllers do not drop back onto posters mid-climb when pressing Up.
  static bool get isFocusScrolling => _activeFocusScrolls > 0;

  /// Walks enclosing scrollables from innermost to outermost so nested
  /// horizontal shelves also scroll their outer vertical container, and
  /// discounts visible floating chrome occlusion edges from
  /// [FushiChromeOcclusionScope].
  static Future<void> ensureVisible(
    BuildContext context, {
    Duration duration = const Duration(milliseconds: 120),
    double alignment = 0.5,
    Curve curve = _kFocusScrollCurve,
    ScrollPositionAlignmentPolicy alignmentPolicy =
        ScrollPositionAlignmentPolicy.explicit,
  }) => _reveal(
    context,
    onlyIfHidden: false,
    duration: duration,
    alignment: alignment,
    curve: curve,
    alignmentPolicy: alignmentPolicy,
  );

  static void ensureVisibleIfHidden(BuildContext context) {
    unawaited(_reveal(context, onlyIfHidden: true));
  }

  /// Animates the nearest vertical scrollable back to its start edge when
  /// scrolled down (used when D-pad climbs out of content into topChrome).
  static void scrollVerticalToStartIfScrolled(
    BuildContext context, {
    Duration duration = const Duration(milliseconds: 160),
    Curve curve = _kFocusScrollCurve,
  }) {
    if (!context.mounted) return;
    final ScrollableState? vertical = Scrollable.maybeOf(
      context,
      axis: Axis.vertical,
    );
    if (vertical == null) return;
    final ScrollPosition position = vertical.position;
    if (!position.hasPixels || !position.hasContentDimensions) return;
    final double target = position.minScrollExtent;
    if ((position.pixels - target).abs() < 0.5) return;
    _trackFocusScroll(
      position.animateTo(target, duration: duration, curve: curve),
    );
  }

  static Future<void> _trackFocusScroll(Future<void> future) {
    _activeFocusScrolls++;
    return future.whenComplete(() {
      if (_activeFocusScrolls > 0) _activeFocusScrolls--;
    });
  }

  static List<ScrollableState> _enclosingScrollables(BuildContext context) {
    final List<ScrollableState> scrollables = <ScrollableState>[];
    context.visitAncestorElements((Element element) {
      if (element is StatefulElement && element.state is ScrollableState) {
        scrollables.add(element.state as ScrollableState);
      }
      return true;
    });
    return scrollables;
  }

  static Future<void> _reveal(
    BuildContext context, {
    required bool onlyIfHidden,
    Duration duration = const Duration(milliseconds: 120),
    double alignment = 0.5,
    Curve curve = _kFocusScrollCurve,
    ScrollPositionAlignmentPolicy alignmentPolicy =
        ScrollPositionAlignmentPolicy.explicit,
  }) async {
    if (!context.mounted) return;
    final RenderObject? renderObject = context.findRenderObject();
    if (renderObject is! RenderBox ||
        !renderObject.hasSize ||
        !renderObject.attached) {
      return;
    }
    final List<ScrollableState> scrollables = _enclosingScrollables(context);
    if (scrollables.isEmpty) return;

    final FushiFocusPaneRole? role = FushiFocusPane.roleOf(context);
    final bool inTopChrome = role == FushiFocusPaneRole.topChrome;
    final bool inBottomNav = role == FushiFocusPaneRole.bottomNav;
    final double? topOcc = inTopChrome
        ? null
        : FushiChromeOcclusionScope.topOcclusionGlobalYOf(context);
    final double? bottomOcc = inBottomNav
        ? null
        : FushiChromeOcclusionScope.bottomOcclusionGlobalYOf(context);

    // Preserve exact legacy behavior for simple unoccluded single-scrollable
    // reveal calls (and keeps focus_architecture_static_test satisfied).
    if (scrollables.length == 1 &&
        topOcc == null &&
        bottomOcc == null &&
        !onlyIfHidden) {
      await _trackFocusScroll(
        Scrollable.ensureVisible(
          context,
          alignment: alignment,
          duration: duration,
          curve: curve,
          alignmentPolicy: alignmentPolicy,
        ),
      );
      return;
    }

    const double tolerance = 0.5;
    final Rect widgetRect = globalRectOfBox(renderObject);
    final List<Future<void>> animations = <Future<void>>[];

    for (final ScrollableState scrollable in scrollables) {
      final ScrollPosition position = scrollable.position;
      if (!position.hasPixels || !position.hasContentDimensions) continue;
      final RenderObject? viewport = scrollable.context.findRenderObject();
      if (viewport is! RenderBox || !viewport.hasSize || !viewport.attached) {
        continue;
      }
      final Rect viewportRect = globalRectOfBox(viewport);
      final bool vertical = position.axis == Axis.vertical;
      final double scale = vertical
          ? (viewport.size.height > 0
                ? viewportRect.height / viewport.size.height
                : 1.0)
          : (viewport.size.width > 0
                ? viewportRect.width / viewport.size.width
                : 1.0);
      final double effectiveScale = scale > 0 ? scale : 1.0;

      final double widgetStart = vertical ? widgetRect.top : widgetRect.left;
      final double widgetEnd = vertical ? widgetRect.bottom : widgetRect.right;
      final double widgetExtent = widgetEnd - widgetStart;

      double safeStart;
      double safeEnd;
      if (vertical) {
        safeStart = topOcc != null
            ? math.max(viewportRect.top, topOcc + 8.0 * effectiveScale)
            : viewportRect.top;
        safeEnd = bottomOcc != null
            ? math.min(viewportRect.bottom, bottomOcc - 8.0 * effectiveScale)
            : viewportRect.bottom;
        if (safeEnd <= safeStart) {
          safeStart = viewportRect.top;
          safeEnd = viewportRect.bottom;
        }
      } else {
        final double margin = math.min(
          12.0 * effectiveScale,
          viewportRect.width * 0.1,
        );
        safeStart = viewportRect.left + margin;
        safeEnd = viewportRect.right - margin;
      }
      final double safeSpan = safeEnd - safeStart;

      final bool fullyVisible =
          widgetStart >= safeStart - tolerance &&
          widgetEnd <= safeEnd + tolerance;
      if (onlyIfHidden && fullyVisible) continue;

      final double desiredStart;
      if (widgetExtent >= safeSpan) {
        // Tall card: pin top cleanly below floating chrome instead of centering
        // half-underneath the bar.
        desiredStart = safeStart;
      } else if (alignmentPolicy ==
          ScrollPositionAlignmentPolicy.keepVisibleAtStart) {
        desiredStart = safeStart;
      } else if (alignmentPolicy ==
          ScrollPositionAlignmentPolicy.keepVisibleAtEnd) {
        desiredStart = safeEnd - widgetExtent;
      } else {
        desiredStart = safeStart + (safeSpan - widgetExtent) * alignment;
      }

      final double globalDelta = widgetStart - desiredStart;
      final bool isReversed =
          position.axisDirection == AxisDirection.up ||
          position.axisDirection == AxisDirection.left;
      final double pixelsDelta =
          (isReversed ? -globalDelta : globalDelta) / effectiveScale;
      final double targetPixels = (position.pixels + pixelsDelta).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((targetPixels - position.pixels).abs() < 0.5) continue;

      if (duration == Duration.zero) {
        position.jumpTo(targetPixels);
      } else {
        animations.add(
          _trackFocusScroll(
            position.animateTo(targetPixels, duration: duration, curve: curve),
          ),
        );
      }
    }

    if (animations.isNotEmpty) {
      await Future.wait<void>(animations);
    }
  }

  /// 把 [context] 最近的可滚动祖先按 viewport 的 [signedFraction] 比例滚动一段。
  ///
  /// 这是手柄"独立滚动通道"的唯一实现：D-pad 走到列表边缘（无几何焦点目标）时
  /// 接管滚动，与"焦点切换的 reveal 副作用"解耦。命中且仍能滚返回 true；
  /// 无 Scrollable 祖先 / 已到边界 / [wantAxis] 与滚动轴不匹配时返回 false。
  static bool scrollByViewportFraction(
    BuildContext context,
    AxisDirection? wantAxis,
    double signedFraction,
  ) {
    if (!context.mounted) return false;
    final ScrollableState? scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) return false;
    final ScrollPosition position = scrollable.position;
    if (wantAxis != null && axisDirectionToAxis(wantAxis) != position.axis) {
      return false;
    }
    return scrollPositionByViewportFraction(position, signedFraction);
  }

  /// 把 [context] 最近的 [PrimaryScrollController] 滚动 viewport 的
  /// [signedFraction] 比例。用于手柄 LB/RB 整页翻屏——纯展示零焦点页（统计/日志）
  /// 没有焦点几何目标，只能靠页面主滚动区翻屏。命中且仍能滚返回 true；无
  /// PrimaryScrollController / 无 client / 已到边界返回 false。
  static bool scrollPrimary(BuildContext context, double signedFraction) {
    final ScrollController? controller = PrimaryScrollController.maybeOf(
      context,
    );
    if (controller == null) return false;
    return scrollController(controller, signedFraction);
  }

  /// Page a [controller] by the viewport [signedFraction]. Used by the gamepad
  /// LB/RB fallback via PageScrollRegistry so it works even when focus is the
  /// top-level fallback node (which has no PrimaryScrollController ancestor).
  /// Exactly one attached position required: 0 = nothing to scroll; >1 =
  /// ambiguous and `.position` would throw.
  static bool scrollController(
    ScrollController controller,
    double signedFraction,
  ) {
    if (controller.positions.length != 1) return false;
    return scrollPositionByViewportFraction(
      controller.position,
      signedFraction,
    );
  }

  /// 把一个已附着的 [position] 按 viewport 的 [signedFraction] 比例滚动一段。
  ///
  /// [scrollByViewportFraction] / [scrollController] / 页面级滚动动作最终都落到
  /// 这里：一份 clamp + 「已到边界返回 false」判据，三条入口不再各抄一遍。
  static bool scrollPositionByViewportFraction(
    ScrollPosition position,
    double signedFraction,
  ) {
    if (!position.hasPixels || !position.hasContentDimensions) return false;
    final double target =
        (position.pixels + position.viewportDimension * signedFraction).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
    if ((target - position.pixels).abs() < 0.5) return false;
    position.animateTo(
      target,
      duration: const Duration(milliseconds: 120),
      curve: _kFocusScrollCurve,
    );
    return true;
  }

  /// 把 [position] 滚到顶（[toEnd] 为 false）或滚到底（true）。已在该端返回 false。
  ///
  /// 懒构建列表的 `maxScrollExtent` 只是估计值，一次 End 未必真到最底——那是列表
  /// 自身的性质，用户再按一次即可，这里不做「循环追到底」的花活。
  static bool scrollPositionToEdge(
    ScrollPosition position, {
    required bool toEnd,
  }) {
    if (!position.hasPixels || !position.hasContentDimensions) return false;
    final double target = toEnd
        ? position.maxScrollExtent
        : position.minScrollExtent;
    if ((target - position.pixels).abs() < 0.5) return false;
    position.animateTo(
      target,
      duration: const Duration(milliseconds: 200),
      curve: _kFocusScrollCurve,
    );
    return true;
  }

  /// [position] 还能不能朝 [towardEnd] 指定的方向再滚动一点。
  static bool canScrollToward(
    ScrollPosition position, {
    required bool towardEnd,
  }) {
    if (!position.hasPixels || !position.hasContentDimensions) return false;
    return towardEnd
        ? position.pixels < position.maxScrollExtent - 0.5
        : position.pixels > position.minScrollExtent + 0.5;
  }

  /// [position] 所在的滚动视图此刻是否真的呈现给用户：属于**当前**路由，且祖先
  /// 里没有藏起它的 `Offstage(offstage: true)` / 不可见的 [Visibility]。
  ///
  /// [PageScrollRegistry] 是一个栈：书架页登记的控制器在阅读器 / 对话框压上来之后
  /// 仍是栈顶且仍有 position（页面被 maintainState 保活）。不查路由就会把 Home/End
  /// 打到被盖住的页面上——用户看不见任何变化，却把书架偷偷滚走了。同理，
  /// `MediaLibraryShell` 对各视图「惰性构建 + Offstage 保活」：漫画库进过一次
  /// 「发现」再切回「书架」，栈顶仍是发现页（FushiPageScaffold）的控制器，不查
  /// Offstage 就会把可见书架晾着、去滚看不见的发现页。无路由（widget 测试直接
  /// pump 的宿主）视为当前。
  static bool _positionIsPresented(ScrollPosition position) {
    final BuildContext? context = position.context.notificationContext;
    if (context == null || !context.mounted) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    if (!Visibility.of(context)) return false;
    bool hidden = false;
    context.visitAncestorElements((Element ancestor) {
      if (_hidesSubtree(ancestor.widget)) {
        hidden = true;
        return false;
      }
      return true;
    });
    return !hidden;
  }

  /// [widget] 是否把整棵子树藏起来了：`Offstage(offstage: true)`，或不可见的
  /// [Visibility]（它的 maintainSize 形态仍有几何，光看 Offstage 抓不到）。
  ///
  /// [IndexedStack] 的非当前 child 从 Flutter 3.47 起（3.50.0 仍是）**不再**包 `Visibility`
  /// widget，而是直接包私有的 `_VisibilityScope`（+ `ExcludeFocus`），按 widget
  /// 类型认不出来；那一路由调用方对 Scrollable 的 context 查 [Visibility.of]
  /// （SDK 公开的「这里是否可见」判据，`Visibility` 与 IndexedStack 都经它上报），
  /// 仍不对 IndexedStack 做「按 index 挑子元素」的特例。
  static bool _hidesSubtree(Widget widget) =>
      (widget is Offstage && widget.offstage) ||
      (widget is Visibility && !widget.visible);

  /// [canScrollToward] 且真的呈现在用户面前——阶梯前三级的统一准入。
  static bool _eligible(ScrollPosition position, {required bool towardEnd}) =>
      canScrollToward(position, towardEnd: towardEnd) &&
      _positionIsPresented(position);

  /// 解析「当前页面该被键盘 / 手柄 / 鼠标滚动动作滚的那个 ScrollPosition」。
  ///
  /// 这是全 app 页面级滚动动作（global scope 六件套：整屏 / 单步 / 到顶到底）的
  /// **唯一**目标解析器，四级阶梯，取第一个**仍能朝 [towardEnd] 方向滚**的：
  ///
  ///   1. [focusContext] 最近的**纵向** Scrollable —— 焦点在某个列表里时先滚它
  ///      （列表已到边缘时自然落到下一级，这就是「列表边缘接管」）；
  ///   2. [PageScrollRegistry.current] —— 页面主动登记过的主滚动区；
  ///   3. [focusContext] 的 [PrimaryScrollController] —— `primary: true` 的滚动视图；
  ///   4. **零登记兜底**：从 [navigator] 当前可见路由的子树里按 element 树顺序找
  ///      第一个纵向 Scrollable。跳过非当前路由（被整页 / 对话框盖住的页面不能被
  ///      滚）、`Offstage`（首页各 tab 靠它隐藏未选中者）、不可见的 `Visibility`
  ///      与 [Visibility.of] 为假的位置（[IndexedStack] 的非当前 child），并要求
  ///      viewport 真的与 Navigator
  ///      可见区域相交（排除 [PageView] / [TabBarView] 里已布局但滑到屏幕外的
  ///      相邻页）。
  ///
  /// 前三级是 2026-05 手柄 LB/RB 翻屏就有的路径；第 4 级是本次新增的兜底——
  /// 全仓只有 9 个页面登记 [PageScrollRegistry]，而桌面端的 ListView 默认**不**挂
  /// PrimaryScrollController（`PrimaryScrollController.shouldInherit` 只在移动端为
  /// 真），于是绝大多数页面此前对键盘滚动完全不可达。宁可每次按键做一遍 element
  /// 树遍历（一次按键、几千个 element、亚毫秒级），也不逐页手加登记。
  ///
  /// 找不到任何能滚的返回 null，调用方应放行按键（ignored）让更外层 / 框架接手。
  static ScrollPosition? resolveActivePageScrollable({
    required bool towardEnd,
    BuildContext? focusContext,
    NavigatorState? navigator,
  }) {
    if (focusContext != null && focusContext.mounted) {
      final ScrollableState? nearest = Scrollable.maybeOf(
        focusContext,
        axis: Axis.vertical,
      );
      if (nearest != null &&
          _eligible(nearest.position, towardEnd: towardEnd)) {
        return nearest.position;
      }
    }
    final ScrollController? registered = PageScrollRegistry.current;
    if (registered != null &&
        _eligible(registered.position, towardEnd: towardEnd)) {
      return registered.position;
    }
    if (focusContext != null && focusContext.mounted) {
      final ScrollController? primary = PrimaryScrollController.maybeOf(
        focusContext,
      );
      if (primary != null &&
          primary.positions.length == 1 &&
          _eligible(primary.position, towardEnd: towardEnd)) {
        return primary.position;
      }
    }
    if (navigator != null && navigator.mounted) {
      return _firstScrollableInCurrentRoute(navigator, towardEnd: towardEnd);
    }
    return null;
  }

  /// 第 4 级兜底的 element 树遍历，见 [resolveActivePageScrollable]。
  static ScrollPosition? _firstScrollableInCurrentRoute(
    NavigatorState navigator, {
    required bool towardEnd,
  }) {
    final Rect? stage = globalRectOfContext(navigator.context);
    if (stage == null) return null;
    ScrollPosition? found;

    void visit(Element element) {
      if (found != null) return;
      final Widget widget = element.widget;
      if (_hidesSubtree(widget)) return;
      if (widget is FocusScope) {
        // 每个 ModalRoute 的子树根部都是它自己的 FocusScope；非当前路由（被整页
        // 或对话框盖住）整棵剪掉——盖在下面的页面不能被滚。页面内部自己包的
        // FocusScope 解析到的仍是当前路由，照常下钻。
        final ModalRoute<dynamic>? route = ModalRoute.of(element);
        if (route != null && !route.isCurrent) return;
      }
      if (element is StatefulElement && element.state is ScrollableState) {
        final ScrollableState scrollable = element.state as ScrollableState;
        final ScrollPosition position = scrollable.position;
        if (position.axis == Axis.vertical &&
            canScrollToward(position, towardEnd: towardEnd) &&
            Visibility.of(scrollable.context) &&
            _viewportIsOnStage(scrollable.context, stage)) {
          found = position;
          return;
        }
        // 外层滚不动（NestedScrollView 头已收起 / 空壳容器）就继续往里找。
      }
      element.visitChildren(visit);
    }

    navigator.context.visitChildElements(visit);
    return found;
  }

  /// 滚动视图的 viewport 与 [stage]（Navigator 可见区域）有实际相交面积。
  static bool _viewportIsOnStage(BuildContext context, Rect stage) {
    final Rect? rect = globalRectOfContext(context);
    if (rect == null) return false;
    final Rect overlap = rect.intersect(stage);
    return overlap.width > 1 && overlap.height > 1;
  }

  /// 方向 → viewport 比例正负号：down/right 为正（向后/下滚），up/left 为负。
  static double signedFractionFor(
    TraversalDirection direction,
    double fraction,
  ) {
    switch (direction) {
      case TraversalDirection.down:
      case TraversalDirection.right:
        return fraction;
      case TraversalDirection.up:
      case TraversalDirection.left:
        return -fraction;
    }
  }
}
