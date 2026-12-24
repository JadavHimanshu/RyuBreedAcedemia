import 'dart:async';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import '../routes/app_routes.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../core/ui/gradient_button.dart';
import '../core/security/app_logger.dart';
import '../core/subscription/subscription_api_client.dart';

/// Minimal OTP-only email verification screen.
/// Uses Cloudflare Worker OTP flow (sendEmailOtp / verifyEmailOtp) instead of Firebase email links.
/// Shows "Two-Factor Verification" when user's email is already verified on Firebase,
/// otherwise shows "Verify your email" for initial verification.
class EmailVerificationScreen extends StatefulWidget {
  final AppState state;
  const EmailVerificationScreen({super.key, required this.state});

  @override
  State<EmailVerificationScreen> createState() => _EmailVerificationScreenState();
}

class _EmailVerificationScreenState extends State<EmailVerificationScreen> {
  bool _isSendingOtp = false;
  bool _isVerifyingOtp = false;
  bool _otpSent = false;
  String? _statusMessage;
  final TextEditingController _otpController = TextEditingController();
  final SubscriptionApiClient _apiClient = SubscriptionApiClient();

  @override
  void initState() {
    super.initState();
    // Auto-send the first OTP once when entering the screen; subsequent resends are manual.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_otpSent) {
        _sendOtpCode();
      }
    });
  }

  @override
  void dispose() {
    _otpController.dispose();
    super.dispose();
  }

  Future<void> _sendOtpCode() async {
    final user = FirebaseAuth.instance.currentUser;
    final email =
        (user?.email ?? widget.state.instituteEmail).trim();
    
    // Separate Firebase email verification from login re-verification/2FA
    // Only use 'email_verification' purpose for initial email verification
    // For login re-verification, we verify Firebase emailVerified first
    final isFirebaseEmailVerified = user?.emailVerified ?? false;
    final purpose = isFirebaseEmailVerified ? 'login_verification' : 'email_verification';

    if (email.isEmpty || _isSendingOtp) return;

    setState(() {
      _isSendingOtp = true;
      _statusMessage = null;
    });

    try {
      final res = await _apiClient.sendEmailOtp(
        email: email,
        purpose: purpose,
      );
      if (!mounted) return;
      if (res['success'] == true) {
        setState(() {
          _otpSent = true;
          _statusMessage = 'A 6-digit code was sent to $email (valid for 5 minutes).';
        });
      } else {
        final isRateLimited = res['rateLimited'] == true;
        final retryAfter = res['retryAfter'];
        final msg = isRateLimited
            ? 'Too many OTP requests. Please wait ${retryAfter ?? 900}s (15-min limit).'
            : (res['error']?['message']?.toString() ?? 'Could not send OTP.');
        setState(() {
          _statusMessage = msg;
        });
      }
    } catch (e) {
      AppLogger.warning('sendEmailOtp notice: $e');
      if (mounted) {
        setState(() {
          _statusMessage = 'Failed to send OTP: ${e.toString()}';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSendingOtp = false;
        });
      }
    }
  }

  Future<void> _verifyOtpCode() async {
    final user = FirebaseAuth.instance.currentUser;
    final email =
        (user?.email ?? widget.state.instituteEmail).trim();
    final otp = _otpController.text.trim();
    final isFirebaseEmailVerified = user?.emailVerified ?? false;
    final purpose = isFirebaseEmailVerified ? 'login_verification' : 'email_verification';

    if (email.isEmpty || _isVerifyingOtp) return;
    if (!RegExp(r'^\d{6}$').hasMatch(otp)) {
      setState(() {
        _statusMessage = 'Please enter the 6-digit OTP code.';
      });
      return;
    }

    setState(() {
      _isVerifyingOtp = true;
      _statusMessage = null;
    });

    try {
      final res = await _apiClient.verifyEmailOtp(
        email: email,
        otp: otp,
        purpose: purpose,
      );
      if (!mounted) return;
      if (res['success'] == true) {
        // Reload Firebase Auth user so emailVerified=true (set by Worker OTP or link)
        // is reflected before GoRouter guard checks it.
        try {
          await FirebaseAuth.instance.currentUser?.reload();
          await FirebaseAuth.instance.currentUser?.getIdToken(true);
          final reloadedUser = FirebaseAuth.instance.currentUser;
          if (isFirebaseEmailVerified &&
              reloadedUser != null &&
              !reloadedUser.emailVerified) {
            if (mounted) {
              setState(() {
                _statusMessage = 'Email not verified. Please verify your email first.';
              });
            }
            return;
          }
        } catch (_) {}
        if (!mounted) return;
        // Mark 2FA as verified and notify listeners
        widget.state.markTwoFactorVerified();
        if (mounted) {
          context.go(AppRoutes.dashboard);
        }
      } else {
        setState(() {
          _statusMessage =
              res['error']?['message']?.toString() ?? 'OTP verification failed.';
        });
      }
    } catch (e) {
      AppLogger.warning('verifyEmailOtp notice: $e');
      if (mounted) {
        setState(() {
          _statusMessage = 'OTP verification error: ${e.toString()}';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isVerifyingOtp = false;
        });
      }
    }
  }

  Future<void> _handleSignOut() async {
    try {
      await FirebaseAuth.instance.signOut();
    } catch (_) {}
    widget.state.logout();
    if (mounted) {
      context.go(AppRoutes.login);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surfaceColor = isDark ? AppColors.darkSurface : AppColors.lightSurfaceElevated;
    final textPrimary = isDark ? AppColors.darkTextPrimary : AppColors.lightTextPrimary;
    final borderColor = isDark ? AppColors.darkBorder : AppColors.lightBorder;

    final user = FirebaseAuth.instance.currentUser;
    final email = user?.email ?? widget.state.instituteEmail;

    return Scaffold(
      backgroundColor: isDark ? AppColors.darkBg : AppColors.lightBg,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Card(
              elevation: isDark ? 0 : 2,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: BorderSide(color: borderColor),
              ),
              color: surfaceColor,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 36),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Badge Icon
                    Container(
                      width: 80,
                      height: 80,
                      decoration: BoxDecoration(
                        color: AppColors.accent.withValues(alpha: 0.12),
                        shape: BoxShape.circle,
                      ),
                      child: Center(
                        child: Icon(
                          FirebaseAuth.instance.currentUser?.emailVerified == true
                              ? Icons.lock_open_rounded
                              : Icons.mark_email_unread_rounded,
                          size: 44,
                          color: AppColors.accent,
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),

                    // Title
                    Text(
                      FirebaseAuth.instance.currentUser?.emailVerified == true
                          ? 'Two-Factor Verification'
                          : 'Verify your email',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        color: textPrimary,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 12),

                    // User's email
                    Text(
                      email,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: textPrimary,
                      ),
                    ),
                    const SizedBox(height: 20),

                    // OTP Input Section
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.04)
                            : Colors.black.withValues(alpha: 0.03),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: borderColor),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            'Enter the 6-digit OTP sent to your email (expires in 5 min)',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: textPrimary,
                            ),
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _otpController,
                            keyboardType: TextInputType.number,
                            maxLength: 6,
                            autofillHints: const [AutofillHints.oneTimeCode],
                            textAlign: TextAlign.center,
                            decoration: InputDecoration(
                              hintText: 'Enter 6-digit OTP',
                              counterText: '',
                              isDense: true,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                          ),
                          const SizedBox(height: 14),
                          SizedBox(
                            width: double.infinity,
                            height: 48,
                            child: AppGradientButton(
                              expand: true,
                              borderRadius: 14,
                              onPressed: _isVerifyingOtp ? null : _verifyOtpCode,
                              icon: _isVerifyingOtp
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(Icons.verified_rounded, size: 18),
                              child: Text(
                                _isVerifyingOtp ? 'Verifying...' : 'Verify & Continue',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            height: 44,
                            child: OutlinedButton.icon(
                              onPressed: _isSendingOtp ? null : _sendOtpCode,
                              icon: _isSendingOtp
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : const Icon(Icons.send_rounded, size: 16),
                              label: Text(
                                _isSendingOtp
                                    ? 'Sending...'
                                    : (_otpSent ? 'Resend OTP' : 'Send OTP'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: textPrimary,
                                side: BorderSide(color: borderColor),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),

                    // Status message
                    if (_statusMessage != null) ...[
                      Text(
                        _statusMessage!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 13,
                          color: AppColors.warning,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],

                    const SizedBox(height: 24),

                    // Sign in with another account
                    TextButton.icon(
                      onPressed: _handleSignOut,
                      icon: const Icon(Icons.logout_rounded, size: 16, color: AppColors.error),
                      label: const Text(
                        'Sign in with another account',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.error,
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
}