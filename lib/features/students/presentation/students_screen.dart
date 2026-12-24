import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../providers/app_providers.dart';
import '../../../providers/app_state_provider.dart';
import '../../../state/app_state.dart';
import '../../../theme/app_theme.dart';
import '../../../core/ui/empty_view.dart';
import '../../../core/ui/loading_view.dart';
import '../../../core/ui/error_view.dart';
import '../../../core/ui/swipe_conflict_blocker.dart';
import '../../../core/ui/app_dialogs.dart';
import '../../../core/ui/gradient_button.dart';
import '../../../services/file_export_service.dart';
import 'student_form_sheet.dart';
import 'student_details_screen.dart';
import 'multi_student_form_sheet.dart';
import 'student_excel_import_sheet.dart';
import '../services/student_excel_service.dart';
import '../../../core/fees/fee_accounting.dart';
import '../../../core/subscription/subscription_model.dart';
import '../../../core/subscription/subscription_provider.dart';
import '../../../core/subscription/subscription_feature_guard.dart';
import '../../../core/subscription/subscription_guard_modal.dart';

/// Clean Material 3 Students Management Screen.
/// Provides searching, filtering by batch, detailed student profiles,
/// enrollment, editing, and deletion with full Riverpod reactivity.
class StudentsScreen extends ConsumerStatefulWidget {
  const StudentsScreen({super.key});

  @override
  ConsumerState<StudentsScreen> createState() => _StudentsScreenState();
}

class _StudentsScreenState extends ConsumerState<StudentsScreen> {
  final TextEditingController _searchController = TextEditingController();
  String _selectedBatchFilter = 'All';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _confirmDelete(
    BuildContext context,
    StudentModel student,
  ) async {
    final confirmed = await AppDialogs.showConfirm(
      context,
      title: 'Mark Student as Left',
      message:
          'Mark ${student.name} as Inactive/Left? Their Student ID, roll number, attendance, and fee history will be preserved.',
      confirmLabel: 'Mark Left',
      isDestructive: true,
    );

    if (confirmed) {
      final appState = ref.read(appStateProvider);
      await ref.read(studentsProvider.notifier).markStudentLeft(
            student.id,
            instituteId: appState.instituteId,
            leftOn: DateTime.now(),
            leftStatus: 'Inactive',
          );
      ref.invalidate(batchesProvider);
      if (context.mounted) {
        await AppDialogs.showSuccess(
          context,
          'Marked ${student.name} as left. Historical records preserved.',
          title: 'Student Marked Left',
        );
      }
    }
  }

  Future<void> _handleExportExcel(List<StudentModel> students) async {
    if (students.isEmpty) {
      await AppDialogs.showWarning(context, 'No students available to export.');
      return;
    }

    try {
      final bytes = StudentExcelService.exportStudentsToExcel(students);
      final filename =
          'students_roster_${DateTime.now().toIso8601String().split('T').first}.xlsx';

      final saved = await FileExportService.saveOrShareFile(
        bytes: bytes,
        filename: filename,
        mimeType:
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        shareSubject: 'Students Roster',
      );

      if (!saved) return;

      if (mounted) {
        await AppDialogs.showSuccess(
          context,
          'Exported ${students.length} students to Excel successfully.',
          title: 'Export Complete',
        );
      }
    } catch (e) {
      if (mounted) {
        await AppDialogs.showError(context, 'Failed to export students: $e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surfaceColor = isDark
        ? AppColors.darkSurface
        : AppColors.lightSurfaceElevated;
    final borderColor = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final textPrimary = isDark
        ? AppColors.darkTextPrimary
        : AppColors.lightTextPrimary;
    final textSecondary = isDark
        ? AppColors.darkTextSecondary
        : AppColors.lightTextSecondary;
    final actionBlue = isDark ? const Color(0xFF93C5FD) : AppColors.accent;
    final excelGreen = isDark
        ? const Color(0xFF4ADE80)
        : const Color(0xFF15803D);
    final inactiveRed = isDark
        ? const Color(0xFFFCA5A5)
        : const Color(0xFFB91C1C);

    final studentsAsync = ref.watch(studentsProvider);
    final batchesAsync = ref.watch(batchesProvider);
    final feeStructures =
        ref.watch(feeStructuresProvider).valueOrNull ?? const <FeeStructureModel>[];
    final feePayments =
        ref.watch(feePaymentsProvider).valueOrNull ?? const <FeePaymentModel>[];

    final availableBatches = (batchesAsync.value ?? [])
        .map((b) => b.name)
        .toSet()
        .toList();

    return Scaffold(
      body: Column(
        children: [
          // Top Search Bar
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _searchController,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'Search by name, roll no, phone...',
                hintStyle: TextStyle(fontSize: 13, color: textSecondary),
                prefixIcon: const Icon(
                  Icons.search,
                  size: 20,
                  color: AppColors.accent,
                ),
                suffixIcon: _searchController.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          setState(() {});
                        },
                      )
                    : null,
                filled: true,
                fillColor: isDark
                    ? AppColors.darkSurface
                    : AppColors.lightSurface,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: borderColor),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: borderColor),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(
                    color: AppColors.accent,
                    width: 1.5,
                  ),
                ),
              ),
            ),
          ),

          // Horizontal Batch Filter Chips
          HorizontalScrollShield(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(
                children: [
                  FilterChip(
                    label: const Text('All'),
                    selected: _selectedBatchFilter == 'All',
                    onSelected: (selected) {
                      if (selected) {
                        setState(() => _selectedBatchFilter = 'All');
                      }
                    },
                    selectedColor: AppColors.accent.withValues(alpha: 0.15),
                    checkmarkColor: AppColors.accent,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    side: BorderSide(color: borderColor),
                  ),
                  const SizedBox(width: 8),
                  ...availableBatches.map((b) {
                    final isSelected = _selectedBatchFilter == b;
                    return Padding(
                      padding: const EdgeInsets.only(right: 8.0),
                      child: FilterChip(
                        label: Text(b),
                        selected: isSelected,
                        onSelected: (selected) {
                          setState(
                            () => _selectedBatchFilter = selected ? b : 'All',
                          );
                        },
                        selectedColor: AppColors.accent.withValues(alpha: 0.15),
                        checkmarkColor: AppColors.accent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        side: BorderSide(color: borderColor),
                      ),
                    );
                  }),
                  FilterChip(
                    label: const Text('Inactive / Suspended'),
                    selected: _selectedBatchFilter == 'Inactive',
                    onSelected: (selected) {
                      setState(
                        () => _selectedBatchFilter = selected
                            ? 'Inactive'
                            : 'All',
                      );
                    },
                    selectedColor: AppColors.error.withValues(alpha: 0.15),
                    checkmarkColor: inactiveRed,
                    labelStyle: TextStyle(
                      fontSize: 12,
                      color: _selectedBatchFilter == 'Inactive'
                          ? inactiveRed
                          : textSecondary,
                      fontWeight: _selectedBatchFilter == 'Inactive'
                          ? FontWeight.w600
                          : FontWeight.normal,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    side: BorderSide(color: borderColor),
                  ),
                ],
              ),
            ),
          ),

          // Action Bar for Multi-Student and Excel Import
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () {
                      SubscriptionFeatureGuard.protectScreen(
                        context,
                        ref,
                        AppScreenKey.students,
                        () {
                          MultiStudentFormSheet.show(
                            context,
                            initialBatch:
                                _selectedBatchFilter != 'All' &&
                                    _selectedBatchFilter != 'Inactive'
                                ? _selectedBatchFilter
                                : null,
                          );
                        },
                      );
                    },
                    icon: const Icon(Icons.group_add_outlined, size: 16),
                    label: const Text(
                      'Add Multiple',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: actionBlue,
                      side: BorderSide(color: actionBlue),
                      padding: const EdgeInsets.symmetric(
                        vertical: 8,
                        horizontal: 8,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () {
                      SubscriptionFeatureGuard.protectScreen(
                        context,
                        ref,
                        AppScreenKey.students,
                        () {
                          StudentExcelImportSheet.show(context);
                        },
                      );
                    },
                    icon: Icon(
                      Icons.upload_file_outlined,
                      size: 16,
                      color: excelGreen,
                    ),
                    label: Text(
                      'Import Excel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: excelGreen,
                      ),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: excelGreen,
                      side: BorderSide(color: excelGreen),
                      padding: const EdgeInsets.symmetric(
                        vertical: 8,
                        horizontal: 8,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.outlined(
                  tooltip: 'Export Roster to Excel (.xlsx)',
                  onPressed: () {
                    final allStudents = studentsAsync.valueOrNull ?? [];
                    _handleExportExcel(allStudents);
                  },
                  icon: Icon(
                    Icons.download_rounded,
                    size: 18,
                    color: actionBlue,
                  ),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(color: actionBlue),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ],
            ),
          ),

          // Main Students List Content
          Expanded(
            child: studentsAsync.when(
              loading: () =>
                  const LoadingView(message: 'Loading enrolled students...'),
              error: (err, _) => ErrorView(
                message: 'Failed to load students: $err',
                onRetry: () => ref.refresh(studentsProvider),
              ),
              data: (students) {
                final query = _searchController.text.trim().toLowerCase();
                final filtered = students.where((s) {
                  if (_selectedBatchFilter == 'Inactive') {
                    if (s.isActive) return false;
                  } else {
                    if (!s.isActive) return false;
                    final matchesFilter =
                        _selectedBatchFilter == 'All' ||
                        s.batch == _selectedBatchFilter;
                    if (!matchesFilter) return false;
                  }

                  if (query.isEmpty) return true;
                  return s.name.toLowerCase().contains(query) ||
                      s.rollNo.toLowerCase().contains(query) ||
                      s.phone.toLowerCase().contains(query) ||
                      s.batch.toLowerCase().contains(query);
                }).toList();

                if (filtered.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 84),
                    child: EmptyView(
                      icon: Icons.people_outline,
                      title: _selectedBatchFilter == 'Inactive'
                          ? 'No Inactive Students'
                          : (students.isEmpty
                                ? 'No Students Enrolled'
                                : 'No Matching Students'),
                      subtitle: _selectedBatchFilter == 'Inactive'
                          ? 'There are no suspended or inactive students.'
                          : (students.isEmpty
                                ? 'Enroll your first student into a classroom batch using + Add Student.'
                                : 'No student found matching "$query".'),
                    ),
                  );
                }

                return RefreshIndicator(
                  onRefresh: () async => ref.refresh(studentsProvider),
                  color: AppColors.accent,
                  child: ListView.builder(
                    padding: EdgeInsets.fromLTRB(
                      16,
                      8,
                      16,
                      80 + MediaQuery.paddingOf(context).bottom,
                    ),
                    itemCount: filtered.length,
                    itemBuilder: (context, index) {
                      final s = filtered[index];
                      final feeSummary = FeeAccounting.calculate(
                        student: s,
                        feeStructure: FeeAccounting.resolveFeeStructure(
                          s,
                          feeStructures,
                        ),
                        payments: feePayments,
                      );
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        color: surfaceColor,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: BorderSide(color: borderColor),
                        ),
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 4,
                          ),
                          onTap: () => StudentDetailsScreen.push(context, s),
                          leading: CircleAvatar(
                            radius: 20,
                            backgroundColor: AppColors.accent.withValues(
                              alpha: 0.12,
                            ),
                            child: Text(
                              s.name.isNotEmpty ? s.name[0].toUpperCase() : 'S',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: AppColors.accent,
                              ),
                            ),
                          ),
                          title: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  s.name,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: textPrimary,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: isDark
                                      ? const Color(0xFF1E293B)
                                      : const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: borderColor),
                                ),
                                child: Text(
                                  '#${s.rollNo}',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: textSecondary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          subtitle: Padding(
                            padding: const EdgeInsets.only(top: 4.0),
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 2,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  s.batch,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: textSecondary,
                                  ),
                                ),
                                Text(
                                  '• ${s.attendancePct.toInt()}% Attn',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w500,
                                    color: s.attendancePct >= 75
                                        ? AppColors.success
                                        : AppColors.warning,
                                  ),
                                ),
                                Text(
                                  '• Paid ₹${feeSummary.totalReceived.toInt()}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.success,
                                  ),
                                ),
                                Text(
                                  '• Due ₹${feeSummary.outstanding.toInt()}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: feeSummary.outstandingPaise > 0
                                        ? AppColors.error
                                        : textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          trailing: PopupMenuButton<String>(
                            icon: Icon(
                              Icons.more_vert,
                              size: 20,
                              color: textSecondary,
                            ),
                            onSelected: (action) {
                              if (action == 'view') {
                                StudentDetailsScreen.push(context, s);
                              } else if (action == 'edit') {
                                StudentFormSheet.show(
                                  context,
                                  studentToEdit: s,
                                );
                              } else if (action == 'delete') {
                                _confirmDelete(context, s);
                              }
                            },
                            itemBuilder: (ctx) => [
                              const PopupMenuItem(
                                value: 'view',
                                child: Row(
                                  children: [
                                    Icon(Icons.visibility_outlined, size: 18),
                                    SizedBox(width: 10),
                                    Text('View Details'),
                                  ],
                                ),
                              ),
                              const PopupMenuItem(
                                value: 'edit',
                                child: Row(
                                  children: [
                                    Icon(Icons.edit_outlined, size: 18),
                                    SizedBox(width: 10),
                                    Text('Edit Student'),
                                  ],
                                ),
                              ),
                              const PopupMenuItem(
                                value: 'delete',
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.delete_outline,
                                      size: 18,
                                      color: AppColors.error,
                                    ),
                                    SizedBox(width: 10),
                                    Text(
                                      'Delete Student',
                                      style: TextStyle(color: AppColors.error),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            ),
          ),
        ],
      ),
      floatingActionButton: AppGradientFab(
        heroTag: null,
        onPressed: () {
          SubscriptionFeatureGuard.protectScreen(
            context,
            ref,
            AppScreenKey.students,
            () {
              final sub = ref.read(subscriptionProvider);
              final studentCount =
                  ref.read(studentsProvider).valueOrNull?.length ?? 0;
              if (!sub.canAddStudent(studentCount)) {
                final planTitle = sub.resolveDisplayTitle();
                SubscriptionGuardModal.showForQuota(
                  context,
                  'students',
                  customMessage: sub.isValid
                      ? 'Your current plan ($planTitle) allows up to ${sub.maxStudents} students. Upgrade your plan to enroll more students.'
                      : 'Your subscription or trial is inactive. Subscribe to add new students.',
                );
                return;
              }
              StudentFormSheet.show(context);
            },
          );
        },
        icon: const Icon(Icons.person_add_alt_1),
        label: const Text('Add Student'),
      ),
    );
  }
}
