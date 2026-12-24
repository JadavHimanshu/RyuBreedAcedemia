import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../providers/app_providers.dart';
import '../../../theme/app_theme.dart';
import '../../../core/scheduling/schedule_timing.dart';

/// Clean Material 3 Dashboard Screen.
/// Connects directly to verified Riverpod providers and SQLite state.
class DashboardScreen extends ConsumerWidget {
  final void Function(int tabIndex)? onNavigateTab;

  const DashboardScreen({super.key, this.onNavigateTab});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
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
    final accentColor = isDark ? const Color(0xFF93C5FD) : AppColors.accent;

    // Real verified Riverpod providers
    final totalStudents = ref.watch(studentsCountProvider);
    final totalBatches = ref.watch(batchesCountProvider);
    final presentStudents = ref.watch(presentStudentsCountProvider);
    final totalFeePaid = ref.watch(totalFeePaidProvider);
    final totalFeeDue = ref.watch(totalFeeDueProvider);
    final timetableAsync = ref.watch(timetableProvider);

    final attendancePct = totalStudents > 0
        ? ((presentStudents / totalStudents) * 100).toInt()
        : 0;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(studentsProvider);
          ref.invalidate(batchesProvider);
          ref.invalidate(attendanceRecordsProvider);
          ref.invalidate(feePaymentsProvider);
        },
        color: accentColor,
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            16,
            20,
            16,
            28 + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            // Overview Heading
            Text(
              'Overview',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: textPrimary,
                letterSpacing: -0.3,
              ),
            ),
            const SizedBox(height: 16),

            // 4 Compact Operational Metric Cards (2x2 Grid)
            _buildMetricGrid(
              context,
              isDark: isDark,
              surfaceColor: surfaceColor,
              borderColor: borderColor,
              textPrimary: textPrimary,
              textSecondary: textSecondary,
              totalStudents: totalStudents,
              totalBatches: totalBatches,
              presentStudents: presentStudents,
              attendancePct: attendancePct,
              totalFeePaid: totalFeePaid,
              totalFeeDue: totalFeeDue,
            ),

            const SizedBox(height: 24),

            // Today's Schedule (weekly timetable slots for today)
            _buildTodaySchedule(
              timetableAsync: timetableAsync,
              isDark: isDark,
              surfaceColor: surfaceColor,
              borderColor: borderColor,
              textPrimary: textPrimary,
              textSecondary: textSecondary,
              accentColor: accentColor,
            ),
          ],
        ),
      ),
    );
  }

  static const List<String> _dayNames = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday',
  ];

  static String _todayName() => _dayNames[DateTime.now().weekday - 1];

  Widget _buildTodaySchedule({
    required AsyncValue<List<TimetableSlotModel>> timetableAsync,
    required bool isDark,
    required Color surfaceColor,
    required Color borderColor,
    required Color textPrimary,
    required Color textSecondary,
    required Color accentColor,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          "Today's Schedule",
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: textPrimary,
          ),
        ),
        const SizedBox(height: 10),
        timetableAsync.when(
          loading: () => _buildScheduleNotice(
            icon: Icons.schedule_outlined,
            title: 'Loading schedule...',
            surfaceColor: surfaceColor,
            borderColor: borderColor,
            textPrimary: textPrimary,
            textSecondary: textSecondary,
            accentColor: accentColor,
          ),
          error: (err, _) => _buildScheduleNotice(
            icon: Icons.event_busy_outlined,
            title: 'Unable to load today\'s schedule',
            subtitle: 'Pull down to refresh and try again.',
            surfaceColor: surfaceColor,
            borderColor: borderColor,
            textPrimary: textPrimary,
            textSecondary: textSecondary,
            accentColor: accentColor,
          ),
          data: (slots) {
            final today = _todayName();
            final todaySlots = slots
                .where((s) => s.dayOfWeek.toLowerCase() == today.toLowerCase())
                .toList()
              ..sort((a, b) {
                final aStart =
                    ScheduleTiming.parseTimeToMinutes(a.startTime) ?? 24 * 60;
                final bStart =
                    ScheduleTiming.parseTimeToMinutes(b.startTime) ?? 24 * 60;
                if (aStart != bStart) return aStart.compareTo(bStart);
                final aEnd =
                    ScheduleTiming.parseTimeToMinutes(a.endTime) ?? 24 * 60;
                final bEnd =
                    ScheduleTiming.parseTimeToMinutes(b.endTime) ?? 24 * 60;
                return aEnd.compareTo(bEnd);
              });

            if (todaySlots.isEmpty) {
              return _buildScheduleNotice(
                icon: Icons.event_available_outlined,
                title: 'No classes scheduled today',
                subtitle: 'Your timetable is clear for $today.',
                surfaceColor: surfaceColor,
                borderColor: borderColor,
                textPrimary: textPrimary,
                textSecondary: textSecondary,
                accentColor: accentColor,
              );
            }

            return Column(
              children: todaySlots
                  .map(
                    (slot) => _buildScheduleSlotCard(
                      slot: slot,
                      isDark: isDark,
                      surfaceColor: surfaceColor,
                      borderColor: borderColor,
                      textPrimary: textPrimary,
                      textSecondary: textSecondary,
                      accentColor: accentColor,
                    ),
                  )
                  .toList(),
            );
          },
        ),
      ],
    );
  }

  Widget _buildScheduleSlotCard({
    required TimetableSlotModel slot,
    required bool isDark,
    required Color surfaceColor,
    required Color borderColor,
    required Color textPrimary,
    required Color textSecondary,
    required Color accentColor,
  }) {
    final meta = [
      if (slot.batchName.isNotEmpty) slot.batchName,
      if (slot.teacherName.isNotEmpty) slot.teacherName,
      if (slot.room.isNotEmpty) slot.room,
    ].join(' • ');

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      elevation: 0,
      color: surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: borderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: isDark
                    ? const Color(0xFF1E2942)
                    : const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    slot.startTime.isNotEmpty ? slot.startTime : '--',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: accentColor,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    slot.endTime.isNotEmpty ? slot.endTime : '--',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    slot.subject.isNotEmpty ? slot.subject : 'Class',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: textPrimary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (meta.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      meta,
                      style: TextStyle(fontSize: 12, color: textSecondary),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildScheduleNotice({
    required IconData icon,
    required String title,
    String? subtitle,
    required Color surfaceColor,
    required Color borderColor,
    required Color textPrimary,
    required Color textSecondary,
    required Color accentColor,
  }) {
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: borderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: accentColor.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, size: 20, color: accentColor),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: textPrimary,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(fontSize: 12, color: textSecondary),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMetricGrid(
    BuildContext context, {
    required bool isDark,
    required Color surfaceColor,
    required Color borderColor,
    required Color textPrimary,
    required Color textSecondary,
    required int totalStudents,
    required int totalBatches,
    required int presentStudents,
    required int attendancePct,
    required double totalFeePaid,
    required double totalFeeDue,
  }) {
    final isWide = MediaQuery.sizeOf(context).width >= 900;

    final studentCard = _buildMetricCard(
      title: 'Students',
      value: '$totalStudents',
      subtitle: 'Total Enrolled',
      icon: Icons.people_outline,
      surfaceColor: surfaceColor,
      borderColor: borderColor,
      textPrimary: textPrimary,
      textSecondary: textSecondary,
      isDark: isDark,
      onTap: () => onNavigateTab?.call(1),
    );

    final batchCard = _buildMetricCard(
      title: 'Batches',
      value: '$totalBatches',
      subtitle: 'Active Classrooms',
      icon: Icons.menu_book_outlined,
      surfaceColor: surfaceColor,
      borderColor: borderColor,
      textPrimary: textPrimary,
      textSecondary: textSecondary,
      isDark: isDark,
      onTap: () => onNavigateTab?.call(2),
    );

    final attendanceCard = _buildMetricCard(
      title: 'Attendance',
      value: '$attendancePct%',
      subtitle: '$presentStudents Present Today',
      icon: Icons.event_available_outlined,
      surfaceColor: surfaceColor,
      borderColor: borderColor,
      textPrimary: textPrimary,
      textSecondary: textSecondary,
      isDark: isDark,
      onTap: () => onNavigateTab?.call(3),
    );

    final feesCard = _buildMetricCard(
      title: 'Fees Collected',
      value: '₹${totalFeePaid.toInt()}',
      subtitle: 'Due: ₹${totalFeeDue.toInt()}',
      icon: Icons.account_balance_wallet_outlined,
      surfaceColor: surfaceColor,
      borderColor: borderColor,
      textPrimary: textPrimary,
      textSecondary: textSecondary,
      isDark: isDark,
      onTap: () => onNavigateTab?.call(4),
    );

    if (isWide) {
      return Row(
        children: [
          Expanded(child: studentCard),
          const SizedBox(width: 12),
          Expanded(child: batchCard),
          const SizedBox(width: 12),
          Expanded(child: attendanceCard),
          const SizedBox(width: 12),
          Expanded(child: feesCard),
        ],
      );
    }

    return Column(
      children: [
        Row(
          children: [
            Expanded(child: studentCard),
            const SizedBox(width: 12),
            Expanded(child: batchCard),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(child: attendanceCard),
            const SizedBox(width: 12),
            Expanded(child: feesCard),
          ],
        ),
      ],
    );
  }

  Widget _buildMetricCard({
    required String title,
    required String value,
    required String subtitle,
    required IconData icon,
    required Color surfaceColor,
    required Color borderColor,
    required Color textPrimary,
    required Color textSecondary,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    final badgeDecoration = BoxDecoration(
      gradient: LinearGradient(
        colors: isDark
            ? const [Color(0xFF1E2942), Color(0xFF281E46)]
            : const [Color(0xFFEFF6FF), Color(0xFFF3E8FF)],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      ),
      borderRadius: BorderRadius.circular(9),
    );
    final iconColor = isDark ? const Color(0xFF93C5FD) : AppColors.accentHover;

    return Material(
      color: surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: borderColor, width: 1),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.all(14.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        title,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: textSecondary,
                        ),
                        maxLines: 1,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    width: 30,
                    height: 30,
                    decoration: badgeDecoration,
                    alignment: Alignment.center,
                    child: Icon(icon, size: 16, color: iconColor),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                value,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  color: textPrimary,
                  letterSpacing: -0.5,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w400,
                  color: textSecondary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
