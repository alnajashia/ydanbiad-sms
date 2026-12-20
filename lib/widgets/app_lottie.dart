import 'package:flutter/material.dart';
import 'package:lottie/lottie.dart';

/// The app's own Lottie animations (original artwork in the brand
/// colours — flat orange `#F05A1A` / teal `#0D9488`, no gradients).
abstract final class AppLottieAssets {
  static const onboardingDelivery = 'assets/lottie/onboarding_delivery.json';
  static const phoneVerification = 'assets/lottie/phone_verification.json';
  static const successConfirmation = 'assets/lottie/success_confirmation.json';

  static const all = <String>[
    onboardingDelivery,
    phoneVerification,
    successConfirmation,
  ];
}

/// A brand Lottie animation at a fixed square [size].
///
/// Loops when [repeat] is true, otherwise plays once and rests on
/// its final frame. When the platform asks to reduce motion
/// ([MediaQueryData.disableAnimations]) nothing moves at all: the
/// animation is parked on its final frame, so a success check is
/// still shown fully drawn instead of mid-stroke.
class AppLottie extends StatefulWidget {
  const AppLottie({
    super.key,
    required this.asset,
    this.size = 180,
    this.repeat = true,
  });

  final String asset;
  final double size;
  final bool repeat;

  @override
  State<AppLottie> createState() => _AppLottieState();
}

class _AppLottieState extends State<AppLottie>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this);
  bool _loaded = false;
  bool _reducedMotion = false;

  void _applyMotionPreference() {
    if (!_loaded) return;
    if (_reducedMotion) {
      _controller.stop();
      _controller.value = 1;
    } else if (widget.repeat) {
      if (!_controller.isAnimating) _controller.repeat();
    } else if (_controller.value < 1 && !_controller.isAnimating) {
      _controller.forward();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reducedMotion = MediaQuery.disableAnimationsOf(context);
    _applyMotionPreference();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: Lottie.asset(
        widget.asset,
        controller: _controller,
        fit: BoxFit.contain,
        onLoaded: (composition) {
          _controller.duration = composition.duration;
          _loaded = true;
          _applyMotionPreference();
        },
      ),
    );
  }
}
