import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hiddify/features/happ/happify_prefs.dart';

/// A server row that slides sideways to show an action, as in Happ:
/// - to the left: a red trash button on the right ([onHide]);
/// - to the right: a green speedometer on the left ([onTest]: ping and Gemini of this server).
///
/// Nothing happens on the swipe itself, only on a tap of the button. One row is open at a time;
/// a tap anywhere else, a scroll or a tap on the open row closes it. A vertical drag is the list's
/// scroll and the long press stays the row's own (pin, details): only a horizontal drag slides.
class HappSwipeRow extends HookWidget {
  const HappSwipeRow({super.key, required this.id, required this.child, this.onHide, this.onTest});

  /// Which row this is (its server tag with the subscription), for «one open at a time».
  final Object id;
  final Widget child;

  /// Null: the row does not slide to the left (the active server, lowest and balance).
  final VoidCallback? onHide;

  /// Null: the row does not slide to the right.
  final VoidCallback? onTest;

  /// The row open now, across every list.
  static final open = ValueNotifier<Object?>(null);

  static const actionWidth = 76.0;

  @override
  Widget build(BuildContext context) {
    // -1: the trash shown (slid left), 1: the speedometer shown (slid right), 0: closed
    final slide = useAnimationController(
      lowerBound: -1,
      upperBound: 1,
      duration: const Duration(milliseconds: 180),
    );
    useListenable(slide);

    void close() {
      if (slide.value != 0) slide.animateTo(0, curve: Curves.easeOut);
      if (open.value == id) open.value = null;
    }

    void settle(double to) {
      slide.animateTo(to, curve: Curves.easeOut);
      if (to != 0) {
        open.value = id;
      } else if (open.value == id) {
        open.value = null;
      }
    }

    // another row opened: this one closes
    useEffect(() {
      void other() {
        if (open.value != id && slide.value != 0) slide.animateTo(0, curve: Curves.easeOut);
      }

      open.addListener(other);
      return () => open.removeListener(other);
    }, [id]);

    // the action went away while the row was open (the server became the active one: no trash
    // for it; a group): closed, or it stayed shifted with nothing to tap and ignored every tap
    final hideGone = onHide == null;
    final testGone = onTest == null;
    useEffect(() {
      if ((hideGone && slide.value < 0) || (testGone && slide.value > 0)) {
        // after this frame: the controller's listeners rebuild this row
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!context.mounted) return;
          if ((onHide == null && slide.value < 0) || (onTest == null && slide.value > 0)) slide.value = 0;
          if (open.value == id && slide.value == 0) open.value = null;
        });
      }
      return null;
    }, [hideGone, testGone]);

    // the row goes away while open: «one open at a time» forgets it
    useEffect(() => () {
      if (open.value == id) open.value = null;
    }, [id]);

    // the list scrolls: closed
    final scroll = Scrollable.maybeOf(context)?.position.isScrollingNotifier;
    useEffect(() {
      if (scroll == null) return null;
      void moved() {
        if (scroll.value && slide.value != 0) close();
      }

      scroll.addListener(moved);
      return () => scroll.removeListener(moved);
    }, [scroll]);

    final isOpen = slide.value != 0;
    final dx = slide.value * actionWidth;

    Widget action({
      required Color color,
      required IconData icon,
      required String tooltip,
      required VoidCallback onTap,
    }) => SizedBox(
      width: actionWidth,
      child: Material(
        color: color,
        child: InkWell(
          onTap: () {
            close();
            onTap();
          },
          child: Tooltip(
            message: tooltip,
            child: Center(child: Icon(icon, color: Colors.white, size: 24)),
          ),
        ),
      ),
    );

    return TapRegion(
      onTapOutside: (_) {
        if (isOpen) close();
      },
      child: ClipRect(
        child: Stack(
          children: [
            if (isOpen)
              Positioned.fill(
                child: Row(
                  children: [
                    if (dx > 0 && onTest != null)
                      action(
                        color: const Color(0xFF30A46C),
                        icon: Icons.speed_rounded,
                        tooltip: hr(context, 'Пинг и Gemini', 'Ping and Gemini'),
                        onTap: onTest!,
                      ),
                    const Spacer(),
                    if (dx < 0 && onHide != null)
                      action(
                        color: const Color(0xFFE5484D),
                        icon: Icons.delete_outline_rounded,
                        tooltip: hr(context, 'Скрыть сервер', 'Hide server'),
                        onTap: onHide!,
                      ),
                  ],
                ),
              ),
            Transform.translate(
              offset: Offset(dx, 0),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragUpdate: (d) {
                  var v = slide.value + d.primaryDelta! / actionWidth;
                  if (onHide == null && v < 0) v = 0;
                  if (onTest == null && v > 0) v = 0;
                  slide.value = v.clamp(-1.0, 1.0);
                },
                onHorizontalDragEnd: (d) {
                  final velocity = d.primaryVelocity ?? 0;
                  final v = slide.value;
                  if (velocity < -300 && onHide != null && v <= 0) return settle(-1);
                  if (velocity > 300 && onTest != null && v >= 0) return settle(1);
                  if (v <= -.5 && onHide != null) return settle(-1);
                  if (v >= .5 && onTest != null) return settle(1);
                  settle(0);
                },
                // open: a tap on the row closes it instead of picking the server
                onTap: isOpen ? close : null,
                child: IgnorePointer(ignoring: isOpen, child: child),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
