import 'dart:ui' show PointerDeviceKind, PlatformDispatcher;
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:responsive_framework/responsive_framework.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'state/app_state.dart';
import 'theme/app_theme.dart';
import 'package:firebase_core/firebase_core.dart' show Firebase;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'firebase_options.dart';
import 'providers/app_state_provider.dart';
import 'services/firebase_service.dart';
import 'services/notification_service.dart';
import 'screens/splash_screen.dart';
import 'screens/login_screen.dart';
import 'screens/portal_login_screen.dart';
import 'screens/parent_student_portal.dart';
import 'screens/email_verification_screen.dart';
import 'core/subscription/subscription_service.dart';
import 'core/config/app_config_provider.dart';
import 'core/subscription/subscription_provider.dart';
import 'app/navigation/app_shell.dart';
import 'features/profile/presentation/profile_page.dart';
import 'features/subscription/presentation/subscription_page.dart';
import 'features/notifications/presentation/notifications_screen.dart';
import 'features/about/presentation/about_app_screen.dart';
import 'database/sqlite_service.dart';
import 'routes/app_routes.dart';
import 'core/security/app_logger.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb) {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  }
  SQLiteService.ensureFactoryInitialized();

  // Load persisted theme before app starts
  final appState = AppState();
  await appState.loadTheme();

  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
    if (!kIsWeb) {
      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
      unawaited(AppNotificationService.instance.initialize(requestPermissions: false));
    }
  } catch (e) {
    AppLogger.error('Firebase initialization error on startup: $e');
  }

  // Run SQLite integrity check asynchronously after startup so first frame renders immediately.
  unawaited(
    SQLiteService()
        .checkIntegrity()
        .then((isDbHealthy) {
          if (!isDbHealthy) {
            AppLogger.error(
              'ALERT: SQLite database integrity check failed on startup. Corruption detected.',
            );
          }
        })
        .catchError((Object e) {
          AppLogger.error('SQLite integrity check notice on startup: $e');
        }),
  );

  // SQLite is our sole offline database; disable Firestore's redundant disk cache
  // so Firestore is only used for explicit cloud backup & restore operations.
  if (!kIsWeb && Firebase.apps.isNotEmpty) {
    try {
      FirebaseFirestore.instance.settings = const Settings(
        persistenceEnabled: false,
      );
    } catch (e) {
      AppLogger.info('Firestore config notice: $e');
    }
  }

  // Global error handling
  _setupErrorHandling();

  runApp(
    ProviderScope(
      overrides: [appStateProvider.overrideWith((ref) => appState)],
      child: const RyuBreedAcademiaApp(),
    ),
  );
}

void _setupErrorHandling() {
  // Capture Flutter framework errors
  FlutterError.onError = (FlutterErrorDetails details) {
    if (kReleaseMode) {
      // In production, send to error reporting service
      _reportError(details.exception, details.stack);
    } else {
      // In debug, use default behavior
      FlutterError.presentError(details);
    }
  };

  // Capture platform errors (e.g., native crashes, unhandled promise rejections)
  PlatformDispatcher.instance.onError = (error, stack) {
    _reportError(error, stack);
    return true; // Prevent default handling
  };

  // Capture Zone errors (async errors)
  runZonedGuarded(
    () {
      // App runs inside this zone
    },
    (error, stack) {
      _reportError(error, stack);
    },
  );
}

void _reportError(Object error, StackTrace? stack) {
  // In production, integrate with Sentry, Crashlytics, or custom endpoint
  // For now, log to console with structured format
  final timestamp = DateTime.now().toIso8601String();
  final errorReport = {
    'timestamp': timestamp,
    'error': error.toString(),
    'stack': stack?.toString() ?? 'No stack trace',
    'releaseMode': kReleaseMode,
  };

  if (kDebugMode) {
    AppLogger.error('ERROR REPORT: $errorReport');
  }
}

class SmoothScrollBehavior extends MaterialScrollBehavior {
  const SmoothScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
    PointerDeviceKind.touch,
    PointerDeviceKind.mouse,
    PointerDeviceKind.stylus,
    PointerDeviceKind.trackpad,
  };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    return const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics());
  }
}

class RyuBreedAcademiaApp extends ConsumerStatefulWidget {
  const RyuBreedAcademiaApp({super.key});

  @override
  ConsumerState<RyuBreedAcademiaApp> createState() =>
      _RyuBreedAcademiaAppState();
}

class _RyuBreedAcademiaAppState extends ConsumerState<RyuBreedAcademiaApp> {
  late final AppState appState;
  late final GoRouter _router;

  bool _isInitializing = kIsWeb;
  final bool _showSplash = !kIsWeb;
  bool _splashDone = false;
  late final Future<void> _sessionRestoreFuture;

  @override
  void initState() {
    super.initState();
    appState = ref.read(appStateProvider);
    _sessionRestoreFuture = _restoreActiveSession();

    _router = GoRouter(
      refreshListenable: appState,
      initialLocation: _showSplash ? AppRoutes.splash : AppRoutes.dashboard,
      redirect: _guardRedirect,
      routes: [
        GoRoute(
          path: AppRoutes.splash,
          builder: (context, state) => SplashScreen(
            state: appState,
            onFinished: () async {
              await _sessionRestoreFuture;
              if (!mounted) return;
              _splashDone = true;
              _router.go(
                appState.isLoggedIn ? AppRoutes.dashboard : AppRoutes.login,
              );
            },
          ),
        ),
        GoRoute(
          path: AppRoutes.login,
          builder: (context, state) => LoginScreen(state: appState),
        ),
        GoRoute(
          path: AppRoutes.portalLogin,
          builder: (context, state) => PortalLoginScreen(state: appState),
        ),
        GoRoute(
          path: AppRoutes.portal,
          builder: (context, state) => ParentStudentPortal(state: appState),
        ),
        GoRoute(
          path: AppRoutes.verifyEmail,
          builder: (context, state) => EmailVerificationScreen(state: appState),
        ),
        // All authenticated routes go through AppShell with NoTransitionPage for seamless URL switching
        GoRoute(
          path: AppRoutes.dashboard,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 0),
          ),
        ),
        GoRoute(
          path: AppRoutes.students,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 1),
          ),
        ),
        GoRoute(
          path: AppRoutes.batches,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 2),
          ),
        ),
        GoRoute(
          path: AppRoutes.attendance,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 3),
          ),
        ),
        GoRoute(
          path: AppRoutes.fees,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 4),
          ),
        ),
        GoRoute(
          path: AppRoutes.academics,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 5),
          ),
        ),
        GoRoute(
          path: AppRoutes.notices,
          redirect: (context, state) => AppRoutes.dashboard,
        ),
        GoRoute(
          path: AppRoutes.notifications,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: const NotificationsScreen(),
          ),
        ),
        GoRoute(
          path: AppRoutes.reports,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 7),
          ),
        ),
        GoRoute(
          path: AppRoutes.staff,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 8),
          ),
        ),
        GoRoute(
          path: AppRoutes.scheduling,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 9),
          ),
        ),
        GoRoute(
          path: AppRoutes.settings,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: AppShell(state: appState, initialIndex: 10),
          ),
        ),
        GoRoute(
          path: AppRoutes.profile,
          builder: (context, state) => const ProfilePage(),
        ),
        GoRoute(
          path: AppRoutes.subscription,
          builder: (context, state) => const SubscriptionPage(),
        ),
        GoRoute(
          path: AppRoutes.about,
          builder: (context, state) => const AboutAppScreen(),
        ),
      ],
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      appState.loadToolkitState();
      appState.loadTwoFactorEnabled();
    });
  }

  Future<void> _restoreActiveSession() async {
    try {
      if (Firebase.apps.isNotEmpty) {
        User? user = FirebaseAuth.instance.currentUser;
        if (user == null && kIsWeb) {
          user = await FirebaseAuth.instance.authStateChanges().first.timeout(
            const Duration(milliseconds: 900),
            onTimeout: () => null,
          );
        }
        if (user != null) {
          try {
            await user.reload().timeout(const Duration(seconds: 4));
          } on FirebaseAuthException catch (e) {
            if (e.code == 'user-not-found' ||
                e.code == 'user-disabled' ||
                e.code == 'user-token-expired' ||
                e.code == 'invalid-user-token') {
              await FirebaseService.instance.signOut().catchError((_) {});
              appState.logout();
              return;
            }
          } catch (_) {
            // Network timeout / offline: keep cached session available offline
          }
          final current = FirebaseAuth.instance.currentUser;
          if (current == null) {
            appState.logout();
            return;
          }
          user = current;
          String name =
              (user.displayName != null && user.displayName!.isNotEmpty)
              ? user.displayName!
              : (user.email?.split('@').first ?? 'RyuBreed Institute');
          String email = user.email ?? '';

          PlanTier userPlan = PlanTier.free;
          String? licenseKey;
          try {
            final sub = await SubscriptionService.instance
                .loadCachedSubscription(user.uid);
            userPlan = sub.plan;
            licenseKey = sub.licenseKey;
          } catch (e) {
            AppLogger.info('Startup cached subscription notice: $e');
          }

          appState.loginInstitute(
            id: user.uid,
            name: name,
            email: email,
            plan: userPlan,
            licenseKey: licenseKey,
          );
          ref.read(subscriptionProvider.notifier).refresh();
          unawaited(FirebaseService.instance.initFcmToken(user.uid));
          unawaited(
            ref
                .read(appConfigProvider.notifier)
                .refresh(instituteId: user.uid, forceRefresh: true),
          );

          // If displayName was empty, enrich institute name asynchronously without blocking startup.
          if (user.displayName == null || user.displayName!.trim().isEmpty) {
            final uid = user.uid;
            unawaited(
              FirebaseService.instance
                  .getInstituteProfile(uid)
                  .then((profile) {
                    if (!mounted || profile == null) return;
                    final cloudName = profile['name']?.toString().trim();
                    final cloudEmail = profile['email']?.toString().trim();
                    if ((cloudName != null && cloudName.isNotEmpty) ||
                        (cloudEmail != null && cloudEmail.isNotEmpty)) {
                      appState.loginInstitute(
                        id: uid,
                        name: (cloudName != null && cloudName.isNotEmpty)
                            ? cloudName
                            : name,
                        email: (cloudEmail != null && cloudEmail.isNotEmpty)
                            ? cloudEmail
                            : email,
                        plan: userPlan,
                        licenseKey: licenseKey,
                      );
                    }
                  })
                  .catchError((_) {}),
            );
          }
        }
      }
    } catch (e) {
      AppLogger.info('Startup auth check notice: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isInitializing = false;
        });
      }
    }
  }

  /// Central auth guard — runs on every navigation.
  String? _guardRedirect(BuildContext context, GoRouterState state) {
    if (_isInitializing) return null;

    final isLoggedIn = appState.isLoggedIn;
    final location = state.uri.path;

    // 1. Mobile splash: show once, then never again.
    if (!kIsWeb && !_splashDone) {
      return location == AppRoutes.splash ? null : AppRoutes.splash;
    }

    // 2. Portal session (Student/Parent) stays confined to Portal screen
    if (appState.isPortalLoggedIn) {
      if (location != AppRoutes.portal) {
        return AppRoutes.portal;
      }
      return null;
    }

    // 3. Not logged in → force login (except splash and portal login).
    if (!isLoggedIn &&
        location != AppRoutes.login &&
        location != AppRoutes.portalLogin &&
        location != AppRoutes.splash) {
      return AppRoutes.login;
    }

    // 4. User is logged in: Check email verification status and 2FA verification
    if (isLoggedIn) {
      User? user;
      try {
        if (Firebase.apps.isNotEmpty) {
          user = FirebaseAuth.instance.currentUser;
        }
      } catch (_) {}
      final hasFirebase = Firebase.apps.isNotEmpty;
      final isMockUser =
          !kReleaseMode && appState.instituteId.startsWith('mock-');
      final isVerified =
          !hasFirebase || (user != null && user.emailVerified) || isMockUser;

      // UNVERIFIED USER or 2FA NOT VERIFIED (when 2FA enabled): Strictly restrict to verifyEmail screen
      if (!isVerified ||
          (appState.twoFactorEnabled && !appState.isTwoFactorVerified)) {
        if (location != AppRoutes.verifyEmail) {
          return AppRoutes.verifyEmail;
        }
        return null;
      }

      // VERIFIED USER and 2FA VERIFIED: Advance away from verifyEmail, login, or splash to dashboard
      if (location == AppRoutes.verifyEmail ||
          location == AppRoutes.login ||
          (location == AppRoutes.splash && (kIsWeb || _splashDone))) {
        return AppRoutes.dashboard;
      }
    }

    return null;
  }

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  Widget _buildLoadingIndicator(bool isDark) {
    return Scaffold(
      backgroundColor: isDark ? AppColors.darkBg : AppColors.lightBg,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 38,
              height: 38,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
              ),
            ),
            const SizedBox(height: 18),
            Text(
              'Loading RyuBreed Academia...',
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
                color: isDark
                    ? AppColors.darkTextSecondary
                    : AppColors.lightTextSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        return MaterialApp.router(
          routerConfig: _router,
          title: 'RyuBreed Academia',
          debugShowCheckedModeBanner: false,
          scrollBehavior: const SmoothScrollBehavior(),
          theme: AppTheme.lightTheme,
          darkTheme: AppTheme.darkTheme,
          themeMode: appState.themeMode,
          themeAnimationDuration: Duration.zero,
          builder: (context, child) {
            final mq = MediaQuery.of(context);
            final clampedChild = MediaQuery(
              data: mq.copyWith(
                textScaler: mq.textScaler.clamp(
                  minScaleFactor: 0.85,
                  maxScaleFactor: 1.25,
                ),
              ),
              child: _isInitializing
                  ? _buildLoadingIndicator(appState.isDarkMode)
                  : ResponsiveBreakpoints.builder(
                      child: child!,
                      breakpoints: [
                        const Breakpoint(start: 0, end: 480, name: MOBILE),
                        const Breakpoint(start: 481, end: 800, name: TABLET),
                        const Breakpoint(start: 801, end: 1200, name: DESKTOP),
                        const Breakpoint(start: 1201, end: double.infinity, name: 'XL'),
                      ],
                    ),
            );
            return clampedChild;
          },
        );
      },
    );
  }
}
