import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:hiddify/features/happ/happify_server_sort.dart';

/// Build-114 (like Happ): a row of a list that slides to its new place when the list's order
/// changes, instead of jumping there. Put it in a Column or keyed sliver, with the row’s stable
/// key, so the row keeps its state across the reorder.
///
/// Cheap: nothing runs until the row's place in the column changes; then one short animation of
/// its paint offset (no relayout, no rebuild). The place is the one in its column, so scrolling the
/// page never animates anything, and the column's height never changes with a reorder: the page
/// stays where it is.
class HappMoveOnReorder extends StatefulWidget {
  const HappMoveOnReorder({required super.key, required this.child, this.duration = happRowMoveDuration});

  final Widget child;
  final Duration duration;

  @override
  State<HappMoveOnReorder> createState() => _HappMoveOnReorderState();
}

class _HappMoveOnReorderState extends State<HappMoveOnReorder> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this, duration: widget.duration);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _Move(controller: _controller, child: widget.child);
}

class _Move extends SingleChildRenderObjectWidget {
  const _Move({required this.controller, required super.child});

  final AnimationController controller;

  @override
  RenderHappMove createRenderObject(BuildContext context) => RenderHappMove(controller);

  @override
  void updateRenderObject(BuildContext context, RenderHappMove renderObject) => renderObject.controller = controller;
}

/// Paints its child shifted from where it was towards where its parent put it now.
class RenderHappMove extends RenderProxyBox {
  RenderHappMove(this._controller);

  AnimationController _controller;
  AnimationController get controller => _controller;
  set controller(AnimationController c) {
    if (identical(c, _controller)) return;
    _controller.removeListener(_tick);
    _controller = c;
    if (attached) _controller.addListener(_tick);
  }

  double? _lastY;
  double _delta = 0;
  double _progress = 1;
  static const _curve = Curves.easeOutCubic;

  /// How far from its place the row is painted now.
  @visibleForTesting
  double get shift => _delta * (1 - _curve.transform(_progress.clamp(0, 1)));

  void _tick() {
    _progress = _controller.value;
    if (_controller.isCompleted) _delta = 0;
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller.addListener(_tick);
  }

  @override
  void detach() {
    _controller.removeListener(_tick);
    super.detach();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final pd = parentData;
    // SliverList automatically wraps its children with repaint/semantics proxies.
    RenderObject? node = this;
    while (node != null && node.parent is RenderProxyBox) {
      node = node.parent;
    }
    final data = node?.parentData;
    final y = data is SliverMultiBoxAdaptorParentData ? data.layoutOffset : (pd is BoxParentData ? pd.offset.dy : null);
    final last = _lastY;
    if (y != null && last != null && (y - last).abs() > 0.5) {
      // moved in its column: painted from where it was seen, sliding to the new place
      _delta = last + shift - y;
      _progress = 0;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (attached) _controller.forward(from: 0);
      });
    }
    _lastY = y;
    final s = shift;
    if (child == null) return;
    context.paintChild(child!, s.abs() < 0.5 ? offset : offset + Offset(0, s));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final s = shift;
    if (s.abs() < 0.5) return super.hitTestChildren(result, position: position);
    return result.addWithPaintOffset(
      offset: Offset(0, s),
      position: position,
      hitTest: (result, transformed) => super.hitTestChildren(result, position: transformed),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final s = shift;
    if (s.abs() >= 0.5) transform.translateByDouble(0, s, 0, 1);
  }
}
