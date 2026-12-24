import 'dart:convert';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart' show Firebase;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import '../../../core/subscription/subscription_provider.dart';
import '../../../core/subscription/subscription_service.dart';
import '../../../core/ui/app_dialogs.dart';
import '../../../database/sqlite_service.dart';
import '../../../providers/app_providers.dart';
import '../../../providers/app_state_provider.dart';
import '../../../routes/app_routes.dart';
import '../../../services/backup_service.dart';
import '../../../services/file_export_service.dart';
import '../../../services/firebase_service.dart';
import '../../../state/app_state.dart';
import '../../../sync/sync_manager.dart';
import '../../../theme/app_theme.dart';
import '../../../core/subscription/subscription_guard_modal.dart';
import '../../profile/presentation/edit_institute_dialog.dart';
import '../../profile/presentation/profile_page.dart';
import '../../subscription/presentation/subscription_page.dart';

/// Clean Material 3 Settings Screen.
/// - Institute Information summary (SQLite counts, verified email, link to Profile Page, AppBar Edit button)
/// - Subscription summary container (Title Case active plan + Manage button to Subscription Page)
/// - Four separated Data & Backup cards (Cloud Sync + auto backup, Restore Data, Export Backup File, Restore Data From File)
/// - Account section with Sign Out only
class SettingsScreen extends ConsumerStatefulWidget {
  final bool showAppBar;

  const SettingsScreen({super.key, this.showAppBar = true});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  bool _isSyncing = false;
  bool _isRestoringCloud = false;
  bool _isExporting = false;
  bool _isImporting = false;
  bool _autoBackupEnabled = true;

  int? _sqliteBatchCount;
  int? _sqliteStudentCount;

  User? get _currentUser {
    try {
      if (Firebase.apps.isEmpty) return null;
      return FirebaseAuth.instance.currentUser;
    } catch (_) {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshAll();
    });
  }

  Future<void> _refreshAll() async {
    await Future.wait([
      _refreshSubscription(),
      _loadSqliteCounts(),
      _loadAutoBackupSetting(),
    ]);
  }

  Future<void> _loadAutoBackupSetting() async {
    final enabled = await SyncManager().isAutoBackupEnabled();
    if (mounted) {
      setState(() => _autoBackupEnabled = enabled);
    }
  }

  Future<void> _loadSqliteCounts() async {
    final state = ref.read(appStateProvider);
    try {
      final counts = await SQLiteService().getInstituteCounts(
        instituteId: state.instituteId,
      );
      if (mounted) {
        setState(() {
          _sqliteBatchCount = counts.batches;
          _sqliteStudentCount = counts.students;
        });
      }
    } catch (_) {}
  }

  Future<void> _refreshSubscription() async {
    final state = ref.read(appStateProvider);
    final user = _currentUser;
    final instituteId = state.instituteId.isNotEmpty
        ? state.instituteId
        : (user?.uid ?? '');
    if (instituteId.isNotEmpty && !instituteId.startsWith('mock-')) {
      try {
        final sub = await SubscriptionService.instance.fetchAndVerifyLicense(
          instituteId,
          forceRefresh: true,
        );
        await ref.read(subscriptionProvider.notifier).refreshBackupQuota(instituteId);
        state.setPlan(sub.plan);
        if (sub.licenseKey != null && sub.licenseKey!.isNotEmpty) {
          state.activateSmartLicense(sub.effectivePlanId, sub.licenseKey!);
        }
        ref.read(subscriptionProvider.notifier).refresh();
      } catch (_) {}
    }
  }

  void _openProfilePage() {
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      router.push(AppRoutes.profile);
      return;
    }
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const ProfilePage()));
  }

  void _openSubscriptionPage() {
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      router.push(AppRoutes.subscription).then((_) => _refreshSubscription());
      return;
    }
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const SubscriptionPage()))
        .then((_) => _refreshSubscription());
  }

  Future<void> _handleSyncNow(AppState state) async {
    if (_isSyncing || _isRestoringCloud) return;
    setState(() => _isSyncing = true);

    try {
      final instituteId = state.instituteId.isNotEmpty
          ? state.instituteId
          : (_currentUser?.uid ?? '');
      if (instituteId.isEmpty) {
        if (mounted) {
          await AppDialogs.showError(
            context,
            'No active institute account found. Please sign in before syncing.',
            title: 'Sign In Required',
          );
        }
        return;
      }

      if (!SubscriptionService.instance.canAccess(FeatureKey.cloudSync)) {
        await _refreshSubscription();
      }
      if (!SubscriptionService.instance.canAccess(FeatureKey.cloudSync)) {
        if (mounted) {
          setState(() => _isSyncing = false);
          await SubscriptionGuardModal.show(
            context,
            FeatureKey.cloudSync,
            customMessage:
                'Cloud sync requires an active subscription or 7-day trial.',
          );
        }
        return;
      }

      final result = await SyncManager().performSync(instituteId, force: true);
      await state.refreshPendingChangesCount();
      await state.loadDataFromLocalSQLite();
      invalidateAllAcademicProviders(ref);
      await _loadSqliteCounts();
      ref.read(subscriptionProvider.notifier).refresh();

      if (!mounted) return;
      setState(() => _isSyncing = false);
      final tone = result.status == SyncStatus.error
          ? AppDialogTone.error
          : (result.status == SyncStatus.offline
                ? AppDialogTone.warning
                : AppDialogTone.success);
      await AppDialogs.showInfo(
        context,
        title: result.isSuccess ? 'Backup Complete' : 'Cloud Sync',
        message: result.message,
        tone: tone,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _isSyncing = false);
        await AppDialogs.showError(context, 'Sync failed: $e');
      }
    } finally {
      if (mounted && _isSyncing) setState(() => _isSyncing = false);
    }
  }

  Future<void> _handleRestoreCloudData(AppState state) async {
    if (_isRestoringCloud || _isSyncing) return;

    final confirmed = await AppDialogs.showConfirm(
      context,
      title: 'Restore Cloud Data?',
      message:
          'Download records from cloud and merge them into your local database?',
      confirmLabel: 'Restore',
    );
    if (!confirmed || !mounted) return;

    setState(() => _isRestoringCloud = true);

    try {
      final instituteId = state.instituteId.isNotEmpty
          ? state.instituteId
          : (_currentUser?.uid ?? '');
      if (instituteId.isEmpty) {
        if (mounted) {
          await AppDialogs.showError(
            context,
            'No active institute account found. Please sign in first.',
            title: 'Sign In Required',
          );
        }
        return;
      }

      final result = await SyncManager().pullInitialDataFromCloud(instituteId);
      await state.refreshPendingChangesCount();
      await state.loadDataFromLocalSQLite();
      invalidateAllAcademicProviders(ref);
      await _loadSqliteCounts();
      ref.read(subscriptionProvider.notifier).refresh();

      if (!mounted) return;
      setState(() => _isRestoringCloud = false);
      if (result.status == SyncStatus.error &&
          !SubscriptionService.instance.canAccess(FeatureKey.cloudSync)) {
        await SubscriptionGuardModal.show(
          context,
          FeatureKey.cloudSync,
          customMessage: result.message,
        );
        return;
      }

      final tone = result.status == SyncStatus.error
          ? AppDialogTone.error
          : (result.status == SyncStatus.offline
                ? AppDialogTone.warning
                : AppDialogTone.success);
      await AppDialogs.showInfo(
        context,
        title: result.isSuccess ? 'Restore Complete' : 'Restore Data',
        message: result.message,
        tone: tone,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _isRestoringCloud = false);
        await AppDialogs.showError(context, 'Restore failed: $e');
      }
    } finally {
      if (mounted && _isRestoringCloud) {
        setState(() => _isRestoringCloud = false);
      }
    }
  }

  Future<void> _exportDatabaseBackup(AppState state) async {
    if (_isExporting) return;
    setState(() => _isExporting = true);
    try {
      final backup = await BackupService.instance.exportFullBackup(
        instituteId: state.instituteId,
        instituteName: state.instituteName,
        instituteEmail: state.instituteEmail,
        planTier: state.activePlan.title,
      );

      final total = backup['stats']?['totalRecords'] ?? 0;
      final jsonString = const JsonEncoder.withIndent('  ').convert(backup);
      final timestamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
      final filename = 'ryubreed_backup_$timestamp.json';

      final saveResult = await FileExportService.saveJsonWithLocationPicker(
        jsonContent: jsonString,
        suggestedFilename: filename,
      );

      if (!mounted) return;
      setState(() => _isExporting = false);
      if (saveResult.isCancelled) {
        return;
      }

      final locationNote =
          saveResult.path != null && saveResult.path!.isNotEmpty
          ? '\nSaved to: ${saveResult.path}'
          : '';
      await AppDialogs.showSuccess(
        context,
        'Exported $total records as a JSON backup file.$locationNote',
        title: 'Backup Exported',
      );
    } catch (e) {
      if (mounted) {
        setState(() => _isExporting = false);
        await AppDialogs.showError(context, 'Export failed: $e');
      }
    } finally {
      if (mounted && _isExporting) setState(() => _isExporting = false);
    }
  }

  Future<void> _handleImportDatabaseBackup(AppState state) async {
    if (_isImporting) return;
    final textController = TextEditingController();
    String? selectedFilename;
    bool isPickingFile = false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: const Text('Restore Data From File'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Select a JSON backup file or paste exported JSON content below.',
                    style: TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: isPickingFile
                              ? null
                              : () async {
                                  setDialogState(() => isPickingFile = true);
                                  try {
                                    final content =
                                        await FileExportService.pickJsonFileContent();
                                    if (content != null &&
                                        content.trim().isNotEmpty) {
                                      setDialogState(() {
                                        textController.text = content;
                                        selectedFilename = 'JSON file loaded';
                                      });
                                    }
                                  } catch (e) {
                                    if (ctx.mounted) {
                                      AppDialogs.showError(
                                        ctx,
                                        'Unable to read selected file: $e',
                                      );
                                    }
                                  } finally {
                                    if (ctx.mounted) {
                                      setDialogState(
                                        () => isPickingFile = false,
                                      );
                                    }
                                  }
                                },
                          icon: const Icon(
                            Icons.folder_open_outlined,
                            size: 18,
                          ),
                          label: Text(selectedFilename ?? 'Choose JSON File'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: () async {
                          final data = await Clipboard.getData(
                            Clipboard.kTextPlain,
                          );
                          if (data?.text != null) {
                            setDialogState(() {
                              textController.text = data!.text!;
                            });
                          }
                        },
                        icon: const Icon(Icons.paste_rounded, size: 18),
                        label: const Text('Paste'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: textController,
                    maxLines: 7,
                    decoration: const InputDecoration(
                      hintText: 'Paste backup JSON content here...',
                      border: OutlineInputBorder(),
                      contentPadding: EdgeInsets.all(12),
                    ),
                    style: const TextStyle(
                      fontSize: 12,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: const Text('Import'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true || !mounted) return;
    final jsonStr = textController.text.trim();
    if (jsonStr.isEmpty) {
      await AppDialogs.showWarning(
        context,
        'Please select a JSON file or paste backup JSON content first.',
      );
      return;
    }

    final confirmRestore = await AppDialogs.showConfirm(
      context,
      title: 'Confirm Data Restore',
      message:
          'Restore records from the provided JSON backup? Matching records will be updated locally.',
      confirmLabel: 'Restore',
    );
    if (!confirmRestore || !mounted) return;

    setState(() => _isImporting = true);
    try {
      final decoded = jsonDecode(jsonStr);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected a JSON object backup.');
      }

      final result = await BackupService.instance.importFullBackup(
        decoded,
        instituteId: state.instituteId,
        allowCrossInstitute: false,
      );

      if (!mounted) return;
      setState(() => _isImporting = false);
      if (result.success) {
        invalidateAllAcademicProviders(ref);
        await state.loadDataFromLocalSQLite();
        await state.refreshPendingChangesCount();
        await _loadSqliteCounts();

        if (mounted) {
          await AppDialogs.showSuccess(
            context,
            result.message,
            title: 'Restore Complete',
          );
        }
      } else {
        await AppDialogs.showError(
          context,
          result.message,
          title: 'Import Failed',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isImporting = false);
        await AppDialogs.showError(
          context,
          'Invalid backup JSON format: $e',
          title: 'Import Failed',
        );
      }
    } finally {
      if (mounted && _isImporting) setState(() => _isImporting = false);
    }
  }

  Future<void> _confirmSignOut(BuildContext context, AppState state) async {
    final confirmed = await AppDialogs.showConfirm(
      context,
      title: 'Sign Out?',
      message:
          'Are you sure you want to sign out? Your local SQLite database stays safe on this device.',
      confirmLabel: 'Sign Out',
      isDestructive: true,
    );

    if (confirmed) {
      try {
        if (_currentUser != null) {
          await FirebaseService.instance.signOut();
        }
      } catch (_) {}
      ref.read(subscriptionProvider.notifier).reset();
      state.logout();
      invalidateAllAcademicProviders(ref);
      if (context.mounted) {
        await AppDialogs.showSuccess(
          context,
          'Signed out successfully.',
          title: 'Signed Out',
        );
        if (context.mounted) {
          GoRouter.maybeOf(context)?.go(AppRoutes.login);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surfaceColor = isDark
        ? AppColors.darkSurface
        : AppColors.lightSurfaceElevated;
    final textPrimary = isDark
        ? AppColors.darkTextPrimary
        : AppColors.lightTextPrimary;
    final textSecondary = isDark
        ? AppColors.darkTextSecondary
        : AppColors.lightTextSecondary;
    final borderColor = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final accentFg = isDark ? const Color(0xFF93C5FD) : AppColors.accent;
    final purpleFg = isDark
        ? const Color(0xFFC4B5FD)
        : AppColors.gradientPurple;
    final bottomPadding = MediaQuery.paddingOf(context).bottom;
    final stackActions =
        MediaQuery.textScalerOf(context).scale(14) > 18 ||
        MediaQuery.sizeOf(context).width < 340;

    final state = ref.watch(appStateProvider);
    final sub = ref.watch(subscriptionProvider);
    final dynamicPlans =
        ref.watch(subscriptionPlansProvider).valueOrNull ??
        SubscriptionService.instance.cachedPlans;

    // Resolve active plan name strictly in Title Case
    final String planNameTitleCase;
    if (sub.isValid) {
      planNameTitleCase = sub.resolveDisplayTitle(
        dynamicPlans: dynamicPlans,
      );
    } else if (sub.isExpired) {
      planNameTitleCase = 'Plan Expired';
    } else if (state.activePlan != PlanTier.free && sub.instituteId.isEmpty) {
      planNameTitleCase = SubscriptionModel.formatPlanTitleCase(
        state.activePlan.title,
      );
    } else {
      planNameTitleCase = 'No Active Plan';
    }

    // Recompute direct SQLite counts whenever academic lists update
    final fallbackBatches = ref.watch(batchesProvider).valueOrNull ?? [];
    final fallbackStudents = (ref.watch(studentsProvider).valueOrNull ?? [])
        .where((s) => s.isActive)
        .length;
    ref.listen(batchesProvider, (_, _) => _loadSqliteCounts());
    ref.listen(studentsProvider, (_, _) => _loadSqliteCounts());

    final batchCount = _sqliteBatchCount ?? fallbackBatches.length;
    final studentCount = _sqliteStudentCount ?? fallbackStudents;

    final user = _currentUser;
    final isMockUser = state.instituteId.startsWith('mock-');
    final isEmailVerified = user == null || user.emailVerified || isMockUser;
    final displayName = state.instituteName.isNotEmpty
        ? state.instituteName
        : 'RyuBreed Academia';
    final displayEmail = state.instituteEmail.isNotEmpty
        ? state.instituteEmail
        : (user?.email ?? 'academia@ryubreed.com');

    final listContent = ListView(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 112 + bottomPadding),
      children: [
        // 1. Institute Information Container (navigates to Profile Page)
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: borderColor),
          ),
          color: surfaceColor,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: _openProfilePage,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Container(
                    width: 52,
                    height: 52,
                    decoration: AppTheme.primaryGradientDecoration(
                      borderRadius: 14,
                    ),
                    child: Center(
                      child: Text(
                        displayName.isNotEmpty
                            ? displayName[0].toUpperCase()
                            : 'R',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          displayName,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: textPrimary,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                displayEmail,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: textSecondary,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (isEmailVerified) ...[
                              const SizedBox(width: 6),
                              const Icon(
                                Icons.verified_rounded,
                                size: 15,
                                color: AppColors.success,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: accentFg.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '$batchCount Batches',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: accentFg,
                                ),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: purpleFg.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '$studentCount Students',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: purpleFg,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, color: textSecondary),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),

        // 2. Subscription Container (ONLY Title + Title Case plan name + Manage button)
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            'Subscription',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: textSecondary,
            ),
          ),
        ),
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: borderColor),
          ),
          color: surfaceColor,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: accentFg.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        Icons.workspace_premium_outlined,
                        color: accentFg,
                        size: 20,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text(
                        planNameTitleCase,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: textPrimary,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (!stackActions) ...[
                      const SizedBox(width: 12),
                      _SettingsActionButton(
                        label: 'Manage',
                        borderColor: borderColor,
                        foregroundColor: accentFg,
                        onPressed: _openSubscriptionPage,
                      ),
                    ],
                  ],
                ),
                if (stackActions) ...[
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerRight,
                    child: _SettingsActionButton(
                      label: 'Manage',
                      borderColor: borderColor,
                      foregroundColor: accentFg,
                      onPressed: _openSubscriptionPage,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),

        // 3. Appearance (Theme Toggle Container)
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            'Appearance',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: textSecondary,
            ),
          ),
        ),
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: borderColor),
          ),
          color: surfaceColor,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: accentFg.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        state.isDarkMode
                            ? Icons.dark_mode_outlined
                            : Icons.light_mode_outlined,
                        color: accentFg,
                        size: 20,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Theme',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            state.isDarkMode
                                ? 'Dark mode enabled'
                                : 'Light mode enabled',
                            style: TextStyle(
                              fontSize: 12,
                              color: textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!stackActions) ...[
                      const SizedBox(width: 8),
                      _ThemeToggleCluster(
                        isDarkMode: state.isDarkMode,
                        accentFg: accentFg,
                        textSecondary: textSecondary,
                        onToggle: state.toggleTheme,
                      ),
                    ],
                  ],
                ),
                if (stackActions) ...[
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerRight,
                    child: _ThemeToggleCluster(
                      isDarkMode: state.isDarkMode,
                      accentFg: accentFg,
                      textSecondary: textSecondary,
                      onToggle: state.toggleTheme,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),

        // 4. Data & Backup (Four separate containers)
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            'Data & Backup',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: textSecondary,
            ),
          ),
        ),

        // Container 1: Cloud Sync
        _DataActionCard(
          icon: Icons.cloud_sync_outlined,
          title: 'Cloud Sync',
          description: 'Save Local Data to Cloud',
          buttonLabel: 'Backup & Sync',
          isLoading: _isSyncing,
          surfaceColor: surfaceColor,
          borderColor: borderColor,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
          accentColor: accentFg,
          onPressed: () => _handleSyncNow(state),
          footer: Column(
            children: [
              Divider(height: 1, color: borderColor),
              SwitchListTile.adaptive(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                title: Text(
                  'Automatic Cloud Backup',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: textPrimary,
                  ),
                ),
                subtitle: Text(
                  state.lastSyncedAt != null
                      ? 'Last synced ${DateFormat('MMM d, h:mm a').format(state.lastSyncedAt!)}'
                      : 'Auto-backup when local data changes',
                  style: TextStyle(fontSize: 12, color: textSecondary),
                ),
                value: _autoBackupEnabled,
                onChanged: (value) async {
                  setState(() => _autoBackupEnabled = value);
                  await SyncManager().setAutoBackupEnabled(value);
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Container 2: Restore Data
        _DataActionCard(
          icon: Icons.cloud_download_outlined,
          title: 'Restore Data',
          description: 'Download Data From Cloud',
          buttonLabel: 'Restore',
          isLoading: _isRestoringCloud,
          surfaceColor: surfaceColor,
          borderColor: borderColor,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
          accentColor: accentFg,
          onPressed: () => _handleRestoreCloudData(state),
        ),
        const SizedBox(height: 12),

        // Container 3: Export Backup File
        _DataActionCard(
          icon: Icons.file_download_outlined,
          title: 'Export Backup File',
          description: 'Export JSON File for Backup',
          buttonLabel: 'Export',
          isLoading: _isExporting,
          surfaceColor: surfaceColor,
          borderColor: borderColor,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
          accentColor: accentFg,
          onPressed: () => _exportDatabaseBackup(state),
        ),
        const SizedBox(height: 12),

        // Container 4: Restore Data From File
        _DataActionCard(
          icon: Icons.file_upload_outlined,
          title: 'Restore Data From File',
          description:
              'Import Data from JSON File or Paste JSON to Restore Data',
          buttonLabel: 'Import',
          isLoading: _isImporting,
          surfaceColor: surfaceColor,
          borderColor: borderColor,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
          accentColor: accentFg,
          onPressed: () => _handleImportDatabaseBackup(state),
        ),
        const SizedBox(height: 20),

        // 5. Account (with optional 2FA Email OTP)
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            'Account',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: textSecondary,
            ),
          ),
        ),
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: borderColor),
          ),
          color: surfaceColor,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Two-Factor Email OTP (2FA) Switch
                SwitchListTile.adaptive(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                  title: Text(
                    'Two-Factor Email OTP (2FA)',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    'Requires 6-digit email OTP on every login',
                    style: TextStyle(fontSize: 12, color: textSecondary),
                  ),
                  value: state.twoFactorEnabled,
                  onChanged: (value) async {
                    setState(() {});
                    await state.setTwoFactorEnabled(value);
                  },
                ),
                const SizedBox(height: 12),
                Card(
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(color: borderColor),
                  ),
                  color: surfaceColor,
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 6,
                    ),
                    leading: const Icon(Icons.lock_outlined,
                        color: AppColors.warning),
                    title: const Text(
                      'Sign Out',
                      style: TextStyle(
                        color: AppColors.error,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    subtitle: const Text('Keep local data safe on this device'),
                    onTap: () => _confirmSignOut(context, state),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 28),

        // App Version Footer
        Center(
          child: Text(
            'RyuBreed Academia',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: textSecondary,
            ),
          ),
        ),
      ],
    );

    if (!widget.showAppBar) {
      return Scaffold(
        backgroundColor: isDark ? AppColors.darkBg : AppColors.lightBg,
        body: listContent,
      );
    }

    return Scaffold(
      backgroundColor: isDark ? AppColors.darkBg : AppColors.lightBg,
      appBar: AppBar(
        title: const Text('Settings'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: TextButton.icon(
              onPressed: () => showEditInstituteProfileDialog(
                context,
                state,
                onSaved: _loadSqliteCounts,
              ),
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: const Text('Edit'),
            ),
          ),
        ],
      ),
      body: listContent,
    );
  }
}

class _ThemeToggleCluster extends StatelessWidget {
  final bool isDarkMode;
  final Color accentFg;
  final Color textSecondary;
  final VoidCallback onToggle;

  const _ThemeToggleCluster({
    required this.isDarkMode,
    required this.accentFg,
    required this.textSecondary,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ExcludeSemantics(
          child: Icon(
            Icons.light_mode_outlined,
            size: 16,
            color: !isDarkMode ? const Color(0xFFD97706) : textSecondary,
          ),
        ),
        const SizedBox(width: 4),
        MergeSemantics(
          child: Semantics(
            label: 'Toggle Light or Dark Theme',
            child: Switch.adaptive(
              value: isDarkMode,
              activeTrackColor: AppColors.accent,
              activeThumbColor: Colors.white,
              onChanged: (_) => onToggle(),
            ),
          ),
        ),
        const SizedBox(width: 4),
        ExcludeSemantics(
          child: Icon(
            Icons.dark_mode_outlined,
            size: 16,
            color: isDarkMode ? accentFg : textSecondary,
          ),
        ),
      ],
    );
  }
}

class _SettingsActionButton extends StatelessWidget {
  final String label;
  final Color borderColor;
  final Color foregroundColor;
  final VoidCallback onPressed;

  const _SettingsActionButton({
    required this.label,
    required this.borderColor,
    required this.foregroundColor,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        foregroundColor: foregroundColor,
        side: BorderSide(color: borderColor),
        minimumSize: const Size(88, 40),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      child: Text(label),
    );
  }
}

class _DataActionCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String description;
  final String buttonLabel;
  final bool isLoading;
  final Color surfaceColor;
  final Color borderColor;
  final Color textPrimary;
  final Color textSecondary;
  final Color accentColor;
  final VoidCallback onPressed;
  final Widget? footer;

  const _DataActionCard({
    required this.icon,
    required this.title,
    required this.description,
    required this.buttonLabel,
    required this.isLoading,
    required this.surfaceColor,
    required this.borderColor,
    required this.textPrimary,
    required this.textSecondary,
    required this.accentColor,
    required this.onPressed,
    this.footer,
  });

  @override
  Widget build(BuildContext context) {
    final stackAction =
        MediaQuery.textScalerOf(context).scale(14) > 18 ||
        MediaQuery.sizeOf(context).width < 340;
    final Widget trailingAction = isLoading
        ? const SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : _SettingsActionButton(
            label: buttonLabel,
            borderColor: borderColor,
            foregroundColor: accentColor,
            onPressed: onPressed,
          );

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: borderColor),
      ),
      color: surfaceColor,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: accentColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(icon, color: accentColor, size: 20),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            description,
                            style: TextStyle(
                              fontSize: 12,
                              color: textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!stackAction) ...[
                      const SizedBox(width: 12),
                      trailingAction,
                    ],
                  ],
                ),
                if (stackAction) ...[
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerRight,
                    child: trailingAction,
                  ),
                ],
              ],
            ),
          ),
          ?footer,
        ],
      ),
    );
  }
}
