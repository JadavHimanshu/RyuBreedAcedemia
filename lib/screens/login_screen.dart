import 'dart:async';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/firebase_service.dart';
import '../state/app_state.dart';
import '../sync/sync_manager.dart';
import '../theme/app_theme.dart';
import 'package:go_router/go_router.dart';
import '../routes/app_routes.dart';
import 'forgot_password_screen.dart';
import '../core/security/app_logger.dart';
import '../core/ui/app_dialogs.dart';
import '../core/validation/validators.dart';
import '../core/ui/gradient_button.dart';
import '../core/subscription/subscription_service.dart';
import '../core/subscription/subscription_provider.dart';
import '../core/subscription/subscription_api_client.dart';
import '../providers/app_providers.dart';

class LoginScreen extends ConsumerStatefulWidget {
  final AppState state;

  const LoginScreen({super.key, required this.state});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> with SingleTickerProviderStateMixin {
  late TabController _tabController;

  // Sign In Controllers
  final _signInEmailController = TextEditingController();
  final _signInPasswordController = TextEditingController();
  bool _obscureSignInPassword = true;
  bool _rememberMe = true;
  bool _restoreCloudDataOnLogin = true;

  // Register Controllers
  final _regNameController = TextEditingController();
  final _regEmailController = TextEditingController();
  final _regPhoneController = TextEditingController();
  final _regPasswordController = TextEditingController();
  final _regConfirmPasswordController = TextEditingController();
  bool _obscureRegPassword = true;

  bool _isLoading = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _loadSavedCredentials();
    if (widget.state.isLoggedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) context.go(AppRoutes.dashboard);
      });
    }
  }

  Future<void> _loadSavedCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedEmail = prefs.getString('saved_institute_email');
      final savedRemember = prefs.getBool('remember_me') ?? true;

      if (mounted) {
        setState(() {
          _rememberMe = savedRemember;
          if (savedEmail != null && savedEmail.isNotEmpty) {
            _signInEmailController.text = savedEmail;
          }
        });
      }
    } catch (_) {}
  }

  Future<void> _persistCredentials(String email) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_rememberMe) {
        await prefs.setString('saved_institute_email', email);
        await prefs.setBool('remember_me', true);
      } else {
        await prefs.remove('saved_institute_email');
        await prefs.setBool('remember_me', false);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _tabController.dispose();
    _signInEmailController.dispose();
    _signInPasswordController.dispose();
    _regNameController.dispose();
    _regEmailController.dispose();
    _regPhoneController.dispose();
    _regPasswordController.dispose();
    _regConfirmPasswordController.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------
  // Sign In Handler (Direct Firebase Auth & Dynamic Cloud Load)
  // -------------------------------------------------------------
  Future<void> _handleSignIn() async {
    final email = _signInEmailController.text.trim();
    final password = _signInPasswordController.text;

    if (email.isEmpty || password.isEmpty) {
      setState(() => _errorMessage = 'Please enter both your institute email and password.');
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      String uid = '';
      String instituteName = '';
      String planTierStr = '';
      User? authUser;

      if (kDebugMode && email == 'free@ryubreed.com') {
        uid = 'mock-free-id';
        instituteName = 'Mock Free Institute';
        planTierStr = 'free';
        await Future.delayed(const Duration(milliseconds: 500));
      } else if (kDebugMode && email == 'pro@ryubreed.com') {
        uid = 'mock-pro-id';
        instituteName = 'Mock Pro Institute';
        planTierStr = 'smart199';
        await Future.delayed(const Duration(milliseconds: 500));
      } else {
        final cred = await FirebaseService.instance.signInInstitute(
          email: email,
          password: password,
        );

        final user = cred.user;
        if (user == null) {
          throw FirebaseAuthException(
            code: 'user-not-found',
            message: 'Unable to authenticate institute user.',
          );
        }
        authUser = user;
        uid = user.uid;
        if (user.displayName != null && user.displayName!.isNotEmpty) {
          instituteName = user.displayName!;
        } else {
          // Derive institute name from email if display name is unpopulated
          final localPart = email.split('@').first;
          instituteName = localPart.isNotEmpty
              ? localPart[0].toUpperCase() + localPart.substring(1)
              : 'RyuBreed Institute';
        }
        if (user.displayName == null || user.displayName!.trim().isEmpty) {
          try {
            final profile = await FirebaseService.instance
                .getInstituteProfile(uid);
            final cloudName = profile?['name']?.toString().trim();
            if (cloudName != null && cloudName.isNotEmpty) {
              instituteName = cloudName;
            }
          } catch (_) {}
        }
      }
      await _persistCredentials(email);

      final isMock = !kReleaseMode && uid.startsWith('mock-');
      final needsVerification =
          authUser != null && !authUser.emailVerified && !isMock;

      PlanTier plan = PlanTier.free;
      String? licenseKey;
      if (planTierStr == 'smart199') {
        plan = PlanTier.smart199;
      } else if (planTierStr == 'free') {
        plan = PlanTier.free;
      } else if (!needsVerification && uid.isNotEmpty && !isMock) {
        try {
          final sub = await SubscriptionService.instance
              .loadCachedSubscription(uid);
          plan = sub.plan;
          licenseKey = sub.licenseKey;
          if (mounted) {
            ref.read(subscriptionProvider.notifier).refresh();
          }
        } catch (e) {
          AppLogger.info('Login cached license notice: $e');
        }
      }

      // Best-effort: sync twoFactorEnabled from Firestore before notifying GoRouter
      if (!isMock) {
        await widget.state.syncTwoFactorFromCloud(uid);
      }

      // Best-effort login notification email (non-blocking)
      if (!isMock) {
        unawaited(
          SubscriptionApiClient().notifyLogin(
            method: 'Email & Password',
            deviceInfo: kIsWeb ? 'Web' : defaultTargetPlatform.name,
          ),
        );
      }

      // If requested, restore existing cloud records directly into local SQLite before navigating
      if (!needsVerification &&
          _restoreCloudDataOnLogin &&
          uid.isNotEmpty &&
          !isMock) {
        try {
          final syncResult = await SyncManager().pullInitialDataFromCloud(uid);
          AppLogger.info('Login cloud restore (${syncResult.status.name}): fetched ${syncResult.recordsPulled} records for $uid.');
          await widget.state.loadDataFromLocalSQLite();
          if (mounted) {
            invalidateAllAcademicProviders(ref);
            if (syncResult.status != SyncStatus.success && syncResult.message.isNotEmpty) {
              await AppDialogs.showWarning(
                context,
                syncResult.message,
                title: 'Cloud Restore Notice',
              );
            }
          }
        } catch (e) {
          AppLogger.info('Initial cloud restore notice: $e');
        }
      } else if (mounted) {
        invalidateAllAcademicProviders(ref);
      }

      // Log in after pre-navigation sync so GoRouter redirects once cleanly
      widget.state.loginInstitute(
        id: uid,
        name: instituteName,
        email: email,
        plan: plan,
        licenseKey: licenseKey,
      );

      if (mounted) {
        if (needsVerification) {
          context.go(AppRoutes.verifyEmail);
        } else {
          context.go(AppRoutes.dashboard);
        }
      }
    } on FirebaseAuthException catch (e) {
      AppLogger.warning('FirebaseAuthException during sign in: [${e.code}]');
      setState(() {
        if (e.code == 'user-not-found') {
          _errorMessage = 'No account found with this email. Please register your institute under the "Register Institute" tab.';
        } else if (e.code == 'wrong-password') {
          _errorMessage = 'Incorrect password. Please verify and try again or use Forgot Password.';
        } else if (e.code == 'invalid-credential') {
          _errorMessage = 'Invalid email or password. Please verify your credentials or register a new institute account.';
        } else if (e.code == 'invalid-email') {
          _errorMessage = 'The email address format is not valid.';
        } else if (e.code == 'user-disabled') {
          _errorMessage = 'This institute account has been disabled. Please contact support.';
        } else if (e.code == 'network-request-failed') {
          _errorMessage = 'Network connection failed. Please check your internet connection.';
        } else if (e.code == 'operation-not-allowed') {
          _errorMessage = 'Email/Password sign-in is disabled in Firebase console. Please enable Email/Password provider under Authentication.';
        } else if (e.code == 'too-many-requests') {
          _errorMessage = 'Too many failed login attempts. Please reset your password or try again later.';
        } else if (e.code == 'service-unavailable' || e.code == 'unavailable') {
          _errorMessage = 'Firebase Authentication is temporarily unavailable. Please check your internet connection or Google Play Services, or test with free@ryubreed.com.';
        } else if (e.code == 'channel-error') {
          _errorMessage = 'Authentication channel error. Please verify your input and try again.';
        } else if (e.code == 'app-not-authorized') {
          _errorMessage = 'App is not authorized in Firebase Console. Please verify SHA-1 fingerprint and package configuration.';
        } else if (e.code == 'api-key-not-valid') {
          _errorMessage = 'Firebase API key is invalid or restricted. Please verify firebase_options.dart.';
        } else {
          _errorMessage = e.message ?? 'Authentication failed (${e.code}). Please try again.';
        }
      });
    } catch (e, stack) {
      AppLogger.error('General error during sign in', e, stack);
      setState(() => _errorMessage = 'Authentication error: ${e.toString()}');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // -------------------------------------------------------------
  // Register Handler (Institute Profile Registration)
  // -------------------------------------------------------------
  Future<void> _handleRegister() async {
    final name = _regNameController.text.trim();
    final email = _regEmailController.text.trim();
    final phone = _regPhoneController.text.trim();
    final password = _regPasswordController.text;
    final confirmPass = _regConfirmPasswordController.text;

    if (name.isEmpty || email.isEmpty || password.isEmpty) {
      setState(() => _errorMessage = 'Please fill in all mandatory fields.');
      return;
    }

    if (phone.isNotEmpty) {
      final phoneErr = Validators.indianMobile(
        phone,
        isRequired: false,
        fieldName: 'contact number',
      );
      if (phoneErr != null) {
        setState(() => _errorMessage = phoneErr);
        return;
      }
    }

    if (password != confirmPass) {
      setState(() => _errorMessage = 'Passwords do not match. Please re-enter.');
      return;
    }

    if (password.length < 6) {
      setState(() => _errorMessage = 'Password must be at least 6 characters long.');
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final cred = await FirebaseService.instance.registerInstitute(
        email: email,
        password: password,
        instituteName: name,
        phone: phone,
      );

      final user = cred.user;
      if (user == null) {
        throw Exception('Account creation failed. Please try again.');
      }

      final uid = user.uid;
      await _persistCredentials(email);

      

      // Log the institute identity in, then redirect cleanly to compulsory email verification
      widget.state.loginInstitute(
        id: uid,
        name: name,
        email: email,
        plan: PlanTier.free,
      );
      ref.read(subscriptionProvider.notifier).reset();
      invalidateAllAcademicProviders(ref);

      if (mounted) {
        context.go(AppRoutes.verifyEmail);
      }
    } on FirebaseAuthException catch (e) {
      AppLogger.warning('FirebaseAuthException during registration: [${e.code}]');
      if (e.code == 'email-already-in-use') {
        try {
          final existingCred = await FirebaseService.instance.signInInstitute(
            email: email,
            password: password,
          );
          final existingUser = existingCred.user;
          if (existingUser != null && !existingUser.emailVerified) {
            await _persistCredentials(email);
            try {
              if (existingUser.displayName == null ||
                  existingUser.displayName!.trim().isEmpty) {
                await existingUser.updateDisplayName(name);
              }
            } catch (_) {}

            widget.state.loginInstitute(
              id: existingUser.uid,
              name: (existingUser.displayName != null &&
                      existingUser.displayName!.trim().isNotEmpty)
                  ? existingUser.displayName!.trim()
                  : name,
              email: email,
              plan: PlanTier.free,
            );
            ref.read(subscriptionProvider.notifier).reset();
            invalidateAllAcademicProviders(ref);

            if (mounted) {
              await AppDialogs.showInfo(
                context,
                title: 'Email Verification Pending',
                message:
                    'This email is already registered but not yet verified. A fresh verification email has been sent to $email.',
              );
              if (mounted) {
                context.go(AppRoutes.verifyEmail);
              }
            }
            return;
          } else {
            // Already verified: sign out so user signs in explicitly on Sign In tab
            try {
              await FirebaseAuth.instance.signOut();
            } catch (_) {}
            if (mounted) {
              setState(() {
                _errorMessage =
                    'This email is already registered and verified. Please sign in.';
                _signInEmailController.text = email;
                _tabController.animateTo(0);
              });
            }
            return;
          }
        } on FirebaseAuthException {
          // Wrong password for existing account -> fall through to Sign In tab message
        } catch (_) {}
      }

      if (!mounted) return;
      setState(() {
        if (e.code == 'email-already-in-use') {
          _errorMessage =
              'An account already exists with this email. Please sign in or use Forgot Password.';
          _signInEmailController.text = email;
          _tabController.animateTo(0);
        } else if (e.code == 'weak-password') {
          _errorMessage = 'The password is too weak. Please use at least 6 characters.';
        } else if (e.code == 'invalid-email') {
          _errorMessage = 'The email address format is not valid.';
        } else if (e.code == 'network-request-failed') {
          _errorMessage = 'Network connection failed. Please check your internet connection.';
        } else if (e.code == 'operation-not-allowed') {
          _errorMessage = 'Email/Password registration is disabled in Firebase console. Please enable Email/Password provider under Authentication.';
        } else if (e.code == 'service-unavailable' || e.code == 'unavailable') {
          _errorMessage = 'Firebase Authentication is temporarily unavailable. Please check your internet connection or Google Play Services.';
        } else if (e.code == 'channel-error') {
          _errorMessage = 'Authentication channel error. Please verify your input and try again.';
        } else if (e.code == 'app-not-authorized') {
          _errorMessage = 'App is not authorized in Firebase Console. Please verify SHA-1 fingerprint and package configuration.';
        } else {
          _errorMessage = e.message ?? 'Registration failed (${e.code}). Please try again.';
        }
      });
    } catch (e, stack) {
      AppLogger.error('General error during registration', e, stack);
      setState(() => _errorMessage = 'Registration error: ${e.toString()}');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.state.isDarkMode;
    final surfaceColor = isDark ? AppColors.darkSurface : AppColors.lightSurfaceElevated;
    final borderColor = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final screenWidth = MediaQuery.of(context).size.width;
    final isWide = screenWidth >= 960;

    return Scaffold(
      backgroundColor: isDark ? AppColors.darkBg : AppColors.lightBg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            padding: EdgeInsets.symmetric(
              horizontal: isWide ? 40 : 20,
              vertical: isWide ? 36 : 20,
            ),
            child: isWide
                ? ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1080),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        // Left Pane: Hero Branding & Features
                        Expanded(
                          flex: 5,
                          child: _buildDesktopHero(isDark),
                        ),
                        const SizedBox(width: 48),
                        // Right Pane: Max-width Constrained Auth Card
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 460),
                          child: _buildAuthCard(isDark, borderColor, surfaceColor, isWide: true),
                        ),
                      ],
                    ),
                  )
                : ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: _buildAuthCard(isDark, borderColor, surfaceColor, isWide: false),
                  ),
          ),
        ),
      ),
    );
  }

  Widget _buildDesktopHero(bool isDark) {
    final textPrimary = isDark ? AppColors.darkTextPrimary : AppColors.lightTextPrimary;

    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.asset(
                  'assets/images/app_logo.png',
                  width: 48,
                  height: 48,
                  fit: BoxFit.contain,
                ),
              ),
              const SizedBox(width: 12),
              const Flexible(
                child: Text(
                  'RYUBREED ACADEMIA',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.6,
                    color: AppColors.accent,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Text(
            'Smart, Offline-First Institute Management',
            style: TextStyle(
              fontSize: 28,
              fontWeight: FontWeight.w800,
              color: textPrimary,
              letterSpacing: -0.5,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAuthCard(
    bool isDark,
    Color borderColor,
    Color surfaceColor, {
    required bool isWide,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: surfaceColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: borderColor),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!isWide) ...[
            Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Image.asset(
                    'assets/images/app_logo.png',
                    width: 40,
                    height: 40,
                    fit: BoxFit.contain,
                  ),
                ),
                const SizedBox(width: 10),
                const Flexible(
                  child: Text(
                    'RyuBreed Academia',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: AppColors.accent,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],

          // Title
          AnimatedBuilder(
            animation: _tabController,
            builder: (context, _) {
              final isLogin = _tabController.index == 0;
              return Text(
                isLogin ? 'Institute Login' : 'Register Institute',
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.4,
                  color: isDark ? AppColors.darkTextPrimary : AppColors.lightTextPrimary,
                ),
              );
            },
          ),

          const SizedBox(height: 18),

          // Segmented Tab for Login / Register
          Container(
            height: 46,
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: isDark ? AppColors.darkSurface : const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: isDark ? AppColors.darkBorder : AppColors.lightBorder),
            ),
            child: TabBar(
              controller: _tabController,
              indicator: BoxDecoration(
                color: AppColors.accent,
                borderRadius: BorderRadius.circular(8),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.accent.withValues(alpha: 0.25),
                    blurRadius: 4,
                    offset: const Offset(0, 1),
                  ),
                ],
              ),
              indicatorSize: TabBarIndicatorSize.tab,
              dividerColor: Colors.transparent,
              labelColor: Colors.white,
              unselectedLabelColor: isDark ? AppColors.darkTextSecondary : AppColors.lightTextSecondary,
              labelStyle: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
              unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
              tabs: const [
                Tab(text: 'Login'),
                Tab(text: 'Register'),
              ],
            ),
          ),

          if (_errorMessage != null) ...[
            const SizedBox(height: 12),
            // WCAG-compliant error banner using errorContainer/onErrorContainer
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.errorContainer,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Theme.of(context).colorScheme.error.withValues(alpha: 0.3)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    color: Theme.of(context).colorScheme.onErrorContainer,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _errorMessage!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onErrorContainer,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 14),

          // Tab View Forms
          AnimatedBuilder(
            animation: _tabController,
            builder: (context, _) {
              final isLogin = _tabController.index == 0;
              return AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                child: KeyedSubtree(
                  key: ValueKey<int>(_tabController.index),
                  child: isLogin ? _buildSignInTab(isDark) : _buildRegisterTab(isDark),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------
  // Sign In Tab UI
  // -------------------------------------------------------------
  Widget _buildSignInTab(bool isDark) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 8),
          _buildLabel('Institute Email', isDark),
          const SizedBox(height: 6),
          TextField(
            controller: _signInEmailController,
            keyboardType: TextInputType.emailAddress,
            autofillHints: const [AutofillHints.email, AutofillHints.username],
            decoration: _inputDecoration('Enter registered institute email', Icons.email_outlined, isDark),
          ),

          const SizedBox(height: 14),

          _buildLabel('Password', isDark),
          const SizedBox(height: 6),
          TextField(
            controller: _signInPasswordController,
            obscureText: _obscureSignInPassword,
            autofillHints: const [AutofillHints.password],
            decoration: _inputDecoration(
              'Enter your password',
              Icons.lock_outline_rounded,
              isDark,
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureSignInPassword ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                  size: 18,
                  color: isDark ? AppColors.darkTextSecondary : AppColors.lightTextSecondary,
                ),
                onPressed: () => setState(() => _obscureSignInPassword = !_obscureSignInPassword),
              ),
            ),
          ),

          const SizedBox(height: 12),

          // Remember Me & Forgot Password
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Semantics(
                    checked: _rememberMe,
                    label: 'Remember Me',
                    onTap: () => setState(() => _rememberMe = !_rememberMe),
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: Checkbox(
                        value: _rememberMe,
                        activeColor: AppColors.accent,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                        onChanged: (val) => setState(() => _rememberMe = val ?? true),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Remember Me',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: isDark ? AppColors.darkTextSecondary : AppColors.lightTextSecondary,
                    ),
                  ),
                ],
              ),
              TextButton(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => ForgotPasswordScreen(isDark: isDark)),
                  );
                },
                child: const Text(
                  'Forgot Password?',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.accent,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 10),

          // Fetch / Restore initial cloud data option
          Row(
            children: [
              Semantics(
                checked: _restoreCloudDataOnLogin,
                label: 'Restore existing institute data from cloud',
                onTap: () => setState(() => _restoreCloudDataOnLogin = !_restoreCloudDataOnLogin),
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: Checkbox(
                    value: _restoreCloudDataOnLogin,
                    activeColor: AppColors.accent,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                    onChanged: (val) => setState(() => _restoreCloudDataOnLogin = val ?? true),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: GestureDetector(
                  onTap: () => setState(() => _restoreCloudDataOnLogin = !_restoreCloudDataOnLogin),
                  child: Text(
                    'Restore existing institute data from cloud',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: isDark ? AppColors.darkTextSecondary : AppColors.lightTextSecondary,
                    ),
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 20),

          // Sign In Button
          SizedBox(
            width: double.infinity,
            height: 48,
            child: AppGradientButton(
              expand: true,
              borderRadius: 12,
              onPressed: _isLoading ? null : _handleSignIn,
              child: _isLoading
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.2),
                    )
                  : const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            'Sign In to Institute',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                        SizedBox(width: 8),
                        Icon(Icons.arrow_forward_rounded, size: 17),
                      ],
                    ),
            ),
          ),
          // Temporarily disabled for current stage: Parent & Student Portal
          // const SizedBox(height: 12),
          // Center(
          //   child: TextButton.icon(
          //     onPressed: _isLoading ? null : () => context.go(AppRoutes.portalLogin),
          //     icon: const Icon(Icons.family_restroom_rounded, size: 17),
          //     label: const Text(
          //       'Student or Parent? Open Portal',
          //       style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          //     ),
          //   ),
          // ),
        ],
      );
  }

  // -------------------------------------------------------------
  // Register Tab UI
  // -------------------------------------------------------------
  Widget _buildRegisterTab(bool isDark) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 8),
          _buildLabel('Institute / Academy Name *', isDark),
          const SizedBox(height: 6),
          TextField(
            controller: _regNameController,
            autofillHints: const [AutofillHints.organizationName],
            decoration: _inputDecoration('e.g. Apex Science Institute', Icons.account_balance_rounded, isDark),
          ),

          const SizedBox(height: 12),

          _buildLabel('Official Institute Email *', isDark),
          const SizedBox(height: 6),
          TextField(
            controller: _regEmailController,
            keyboardType: TextInputType.emailAddress,
            autofillHints: const [AutofillHints.email, AutofillHints.username],
            decoration: _inputDecoration('e.g. admin@apexinstitute.com', Icons.email_outlined, isDark),
          ),

          const SizedBox(height: 12),

          _buildLabel('Contact Number / WhatsApp', isDark),
          const SizedBox(height: 6),
          TextField(
            controller: _regPhoneController,
            keyboardType: TextInputType.phone,
            autofillHints: const [AutofillHints.telephoneNumber],
            decoration: _inputDecoration('+91 98765 43210', Icons.phone_outlined, isDark),
          ),

          const SizedBox(height: 12),

          _buildLabel('Password (Min 6 chars) *', isDark),
          const SizedBox(height: 6),
          TextField(
            controller: _regPasswordController,
            obscureText: _obscureRegPassword,
            autofillHints: const [AutofillHints.newPassword],
            decoration: _inputDecoration(
              'Create a secure password',
              Icons.lock_outline_rounded,
              isDark,
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureRegPassword ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                  size: 18,
                  color: isDark ? AppColors.darkTextSecondary : AppColors.lightTextSecondary,
                ),
                onPressed: () => setState(() => _obscureRegPassword = !_obscureRegPassword),
              ),
            ),
          ),

          const SizedBox(height: 12),

          _buildLabel('Confirm Password *', isDark),
          const SizedBox(height: 6),
          TextField(
            controller: _regConfirmPasswordController,
            obscureText: true,
            autofillHints: const [AutofillHints.newPassword],
            decoration: _inputDecoration('Re-enter password', Icons.lock_clock_outlined, isDark),
          ),

          const SizedBox(height: 20),

          // Register Button
          SizedBox(
            width: double.infinity,
            height: 48,
            child: AppGradientButton(
              expand: true,
              borderRadius: 12,
              onPressed: _isLoading ? null : _handleRegister,
              child: _isLoading
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.2),
                    )
                  : const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            'Create Institute Account',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                        SizedBox(width: 8),
                        Icon(Icons.arrow_forward_rounded, size: 17),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 16),
        ],
      );
  }

  Widget _buildLabel(String text, bool isDark) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        color: isDark ? AppColors.darkTextPrimary : AppColors.lightTextPrimary,
      ),
    );
  }

  InputDecoration _inputDecoration(String hint, IconData icon, bool isDark, {Widget? suffixIcon}) {
    return InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(
        fontSize: 13,
        color: isDark ? AppColors.darkTextSecondary.withAlpha(128) : AppColors.lightTextSecondary.withAlpha(128),
      ),
      prefixIcon: Icon(icon, color: AppColors.accent, size: 19),
      suffixIcon: suffixIcon,
      filled: true,
      fillColor: isDark ? AppColors.darkSurface : AppColors.lightSurface,
      contentPadding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(11),
        borderSide: BorderSide(color: isDark ? AppColors.darkBorder : AppColors.lightBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(11),
        borderSide: BorderSide(color: isDark ? AppColors.darkBorder : AppColors.lightBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(11),
        borderSide: const BorderSide(color: AppColors.accent, width: 1.8),
      ),
    );
  }
}
