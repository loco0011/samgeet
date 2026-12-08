import 'package:flutter/material.dart';

/// Leans towards the finger in 3D while pressed, with a soft light sweeping across, and springs
/// back when let go. Listens to raw pointer events, so taps, long presses and scrolling still
/// reach the card and its parents.
class TiltCard extends StatefulWidget {
  final Widget child;

  /// Largest lean, in radians.
  final double maxTilt;

  /// Rounds the light sheen to the card's corners.
  final BorderRadius? radius;

  /// Resting lean (for a card that stays slightly tilted, like a stack of photos).
  final double restX, restY;
  const TiltCard({super.key, required this.child, this.maxTilt = 0.14, this.radius, this.restX = 0, this.restY = 0});

  @override
  State<TiltCard> createState() => _TiltCardState();
}

class _TiltCardState extends State<TiltCard> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 420));
  Offset _target = Offset.zero; // -1..1 on each axis
  Offset _from = Offset.zero;
  bool _down = false;

  Offset get _now => Offset.lerp(_from, _target, Curves.easeOutBack.transform(_c.value))!;

  void _aim(Offset local, Size size) {
    final dx = ((local.dx / size.width) * 2 - 1).clamp(-1.0, 1.0);
    final dy = ((local.dy / size.height) * 2 - 1).clamp(-1.0, 1.0);
    _moveTo(Offset(dx, dy), const Duration(milliseconds: 160));
  }

  void _moveTo(Offset target, Duration d) {
    _from = _now;
    _target = target;
    _c.duration = d;
    _c.forward(from: 0);
  }

  void _release() {
    if (!_down) return;
    _down = false;
    _moveTo(Offset.zero, const Duration(milliseconds: 520));
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    return LayoutBuilder(builder: (context, box) {
      return Listener(
        onPointerDown: (e) {
          _down = true;
          final size = context.size;
          if (size != null) _aim(e.localPosition, size);
        },
        onPointerMove: (e) {
          final size = context.size;
          if (_down && size != null) _aim(e.localPosition, size);
        },
        onPointerUp: (_) => _release(),
        onPointerCancel: (_) => _release(),
        child: AnimatedBuilder(
          animation: _c,
          child: widget.child,
          builder: (context, child) {
            final p = _now;
            final m = Matrix4.identity()
              ..setEntry(3, 2, 0.0012) // perspective
              ..rotateX(widget.restX - p.dy * widget.maxTilt)
              ..rotateY(widget.restY + p.dx * widget.maxTilt);
            final glow = (p.distance / 1.4).clamp(0.0, 1.0);
            return Transform(
              alignment: Alignment.center,
              transform: m,
              child: glow <= 0.01
                  ? child
                  : Stack(children: [
                      child!,
                      // A sheen on the side lifted towards the light.
                      Positioned.fill(
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: widget.radius,
                              gradient: LinearGradient(
                                begin: Alignment(-p.dx, -p.dy),
                                end: Alignment(p.dx, p.dy),
                                colors: [Colors.white.withValues(alpha: 0.16 * glow), Colors.white.withValues(alpha: 0)],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ]),
            );
          },
        ),
      );
    });
  }
}
