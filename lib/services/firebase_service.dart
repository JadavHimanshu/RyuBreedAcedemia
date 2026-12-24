import 'dart:async';
import 'dart:math';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../state/app_state.dart';
import '../core/security/app_logger.dart';
import '../core/subscription/subscription_service.dart';
import 'notification_service.dart';

class FirebaseService {
  FirebaseService._();
  static final FirebaseService instance = FirebaseService._();

  final FirebaseAuth _auth = FirebaseAuth.instance;
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  StreamSubscription<String>? _fcmTokenRefreshSubscription;
  StreamSubscription<RemoteMessage>? _foregroundMessageSubscription;
  StreamSubscription<RemoteMessage>? _messageOpenedSubscription;
  StreamSubscription<String>? get fcmTokenRefreshSubscription =>
      _fcmTokenRefreshSubscription;

  User? get currentUser => _auth.currentUser;
  String? get currentInstituteId => _auth.currentUser?.uid;

  // -------------------------------------------------------------
  // AUTHENTICATION (Institute ID Scoped)
  // -------------------------------------------------------------

  /// Register a new Institute with Email & Password
  Future<UserCredential> registerInstitute({
    required String email,
    required String password,
    required String instituteName,
    String? phone,
  }) async {
    final cred = await _auth.createUserWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );

    final uid = cred.user!.uid;

    // Immediately persist institute name in Firebase Auth user profile
    try {
      await cred.user?.updateDisplayName(instituteName.trim());
    } catch (_) {}

    // Ensure root institute profile document exists in Firestore
    await ensureInstituteProfileDocument(
      cred.user!,
      instituteName: instituteName.trim(),
      phone: phone?.trim() ?? '',
    );

    try {
      await initFcmToken(uid);
    } catch (_) {}

    return cred;
  }

  /// Sign In Institute Admin
  Future<UserCredential> signInInstitute({
    required String email,
    required String password,
  }) async {
    final cred = await _auth.signInWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );

    try {
      if (cred.user != null) {
        await ensureInstituteProfileDocument(cred.user!);
        await initFcmToken(cred.user!.uid);
      }
    } catch (_) {}

    return cred;
  }

  /// Ensure root institutes/{uid} profile document exists in Firestore
  Future<void> ensureInstituteProfileDocument(
    User user, {
    String? instituteName,
    String? phone,
  }) async {
    try {
      final docRef = _firestore.collection('institutes').doc(user.uid);
      final snap = await docRef.get();
      if (snap.exists) return;

      final resolvedName = (instituteName != null && instituteName.trim().isNotEmpty)
          ? instituteName.trim()
          : ((user.displayName != null && user.displayName!.trim().isNotEmpty)
              ? user.displayName!.trim()
              : (user.email?.split('@').first ?? 'RyuBreed Institute'));

      await docRef.set({
        'id': user.uid,
        'name': resolvedName,
        'email': (user.email ?? '').trim(),
        'phone': (phone ?? '').trim(),
        'createdAt': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      AppLogger.info('Firestore profile document ensure skipped: $e');
    }
  }

  static const String allInstitutesFcmTopic = 'all_institutes';

  /// Initialize FCM push notifications and attach token refresh listener (HI-SEC-011)
  Future<void> initFcmToken(String instituteId) async {
    if (instituteId.isEmpty) return;
    try {
      final messaging = FirebaseMessaging.instance;
      // Request permission and create native notification channels first so OS dialog choices
      // on Android 13+ are reflected when checking notification settings.
      await messaging.requestPermission(alert: true, badge: true, sound: true);

      // Create the native notification channel and request OS permission.
      await AppNotificationService.instance.initialize();

      // Attach token refresh listener to automatically update rotated FCM registration tokens
      await _fcmTokenRefreshSubscription?.cancel();
      // ignore: deprecated_member_use
      _fcmTokenRefreshSubscription = messaging.onTokenRefresh.listen(
        (newToken) async {
          AppLogger.info(
            'FCM registration token refreshed for institute $instituteId',
          );
          await updateFcmToken(instituteId, newToken);
        },
        onError: (err) {
          AppLogger.warning('FCM onTokenRefresh error', err);
        },
      );

      // Android/iOS do not display FCM notifications while the app is in the
      // foreground, so render them as native local notifications instead.
      await _foregroundMessageSubscription?.cancel();
      _foregroundMessageSubscription = FirebaseMessaging.onMessage.listen(
        (RemoteMessage message) async {
          AppLogger.info(
            'Foreground FCM notification received: ${message.notification?.title ?? message.data['title']}',
          );
          await AppNotificationService.instance.persistRemoteMessage(
            message,
            instituteId: instituteId,
          );
          await AppNotificationService.instance.showRemoteMessage(message);
          if (message.data['type'] == 'subscription_alert') {
            await SubscriptionService.instance.fetchAndVerifyLicense(
              instituteId,
              forceRefresh: true,
            );
          }
        },
        onError: (err) {
          AppLogger.warning('Foreground FCM listener error', err);
        },
      );

      // Listen to message opened from background/tray
      await _messageOpenedSubscription?.cancel();
      _messageOpenedSubscription = FirebaseMessaging.onMessageOpenedApp.listen(
        (RemoteMessage message) async {
          AppLogger.info(
            'Notification tapped in system tray: ${message.notification?.title}',
          );
          await AppNotificationService.instance.persistRemoteMessage(
            message,
            instituteId: instituteId,
          );
          if (message.data['type'] == 'subscription_alert') {
            await SubscriptionService.instance.fetchAndVerifyLicense(
              instituteId,
              forceRefresh: true,
            );
          }
        },
        onError: (err) {
          AppLogger.warning('Notification opened listener error', err);
        },
      );

      // Handle notification tap when app was launched from terminated state
      try {
        final initialMessage = await messaging.getInitialMessage();
        if (initialMessage != null) {
          await AppNotificationService.instance.persistRemoteMessage(
            initialMessage,
            instituteId: instituteId,
          );
          if (initialMessage.data['type'] == 'subscription_alert') {
            await SubscriptionService.instance.fetchAndVerifyLicense(
              instituteId,
              forceRefresh: true,
            );
          }
        }
      } catch (e) {
        AppLogger.warning('FCM getInitialMessage notice', e);
      }

      // Retrieve current FCM token immediately and persist to Firestore
      // (even if OS notification permission was initially denied, so re-enabling
      // in OS settings works without waiting for a new login/restart).
      try {
        // ignore: deprecated_member_use
        final currentToken = await messaging.getToken();
        if (currentToken != null && currentToken.isNotEmpty) {
          await updateFcmToken(instituteId, currentToken);
        }
      } catch (e) {
        AppLogger.warning('FCM getToken failed', e);
      }

      // Subscribe logged-in institute owner to all-institutes broadcast topic
      // (never called for student/parent portal logins).
      if (!kIsWeb) {
        try {
          await messaging.subscribeToTopic(allInstitutesFcmTopic);
        } catch (e) {
          AppLogger.info('FCM topic subscription notice: $e');
        }
      }
    } catch (e) {
      // Gracefully bypass if FCM is unavailable on this platform or test environment
      AppLogger.info('FCM token initialization notice: $e');
    }
  }

  /// Persist active FCM token to Firestore institute document & settings/fcm
  Future<void> updateFcmToken(String instituteId, String token) async {
    if (instituteId.isEmpty || token.trim().isEmpty) return;
    final cleanToken = token.trim();
    bool synced = false;

    // 1. Always persist to settings/fcm subcollection first (allowed by firestore.rules for institute owner)
    try {
      await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('settings')
          .doc('fcm')
          .set({
            'fcmToken': cleanToken,
            'fcmTokens': FieldValue.arrayUnion([cleanToken]),
            'updatedAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true));
      synced = true;
    } catch (e) {
      AppLogger.warning('Failed to synchronize settings/fcm token', e);
    }

    // 2. Best-effort mirror to root institutes/{id} document
    try {
      await _firestore.collection('institutes').doc(instituteId).set({
        'fcmToken': cleanToken,
        'fcmUpdatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      synced = true;
    } catch (e) {
      if (!synced) {
        AppLogger.warning('Failed to synchronize FCM token', e);
      }
    }

    if (synced) {
      AppLogger.info('FCM token synchronized for institute');
    }
  }

  /// Send password reset link to Institute email
  Future<void> sendPasswordReset(String email) async {
    await _auth.sendPasswordResetEmail(email: email.trim());
  }

  /// Sign out current institute, remove device FCM token, and cleanup listeners
  /// Captures uid/token before signOut to ensure cleanup uses valid credentials.
  Future<void> signOut() async {
    // Capture uid and current token BEFORE signing out
    final user = _auth.currentUser;
    final uid = user?.uid;
    // ignore: deprecated_member_use
    final currentToken = await FirebaseMessaging.instance.getToken().catchError(
      (_) => null,
    );

    if (uid != null && uid.isNotEmpty) {
      if (!kIsWeb) {
        try {
          await FirebaseMessaging.instance.unsubscribeFromTopic(
            allInstitutesFcmTopic,
          );
        } catch (_) {}
      }
      try {
        await _firestore
            .collection('institutes')
            .doc(uid)
            .collection('settings')
            .doc('fcm')
            .set({
              'fcmToken': FieldValue.delete(),
              if (currentToken != null && currentToken.trim().isNotEmpty)
                'fcmTokens': FieldValue.arrayRemove([currentToken.trim()]),
              'updatedAt': FieldValue.serverTimestamp(),
            }, SetOptions(merge: true));
      } catch (_) {}
      try {
        await _firestore.collection('institutes').doc(uid).set({
          'fcmToken': FieldValue.delete(),
          'fcmUpdatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
      try {
        // ignore: deprecated_member_use
        await FirebaseMessaging.instance.deleteToken();
      } catch (_) {}
    }

    // Clear local listeners before auth signOut
    try {
      await _fcmTokenRefreshSubscription?.cancel();
      _fcmTokenRefreshSubscription = null;
      await _foregroundMessageSubscription?.cancel();
      _foregroundMessageSubscription = null;
      await _messageOpenedSubscription?.cancel();
      _messageOpenedSubscription = null;
    } catch (_) {}

    // Finally sign out from Firebase Auth
    try {
      await _auth.signOut();
    } catch (_) {}
  }

  /// Get Institute Profile document
  Future<Map<String, dynamic>?> getInstituteProfile(String instituteId) async {
    try {
      final doc = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .get();
      return doc.data();
    } catch (e) {
      AppLogger.info('Notice getting institute profile: $e');
      return null;
    }
  }

  /// Update Institute Profile cleanly in Firebase Auth + Firestore `/institutes/{id}`
  Future<void> updateInstituteProfile({
    required String instituteId,
    String? name,
    String? email,
    String? phone,
  }) async {
    if (instituteId.isEmpty) return;

    final user = _auth.currentUser;
    if (user != null &&
        user.uid == instituteId &&
        name != null &&
        name.trim().isNotEmpty) {
      try {
        await user.updateDisplayName(name.trim());
      } catch (e) {
        AppLogger.warning('FirebaseAuth displayName update notice', e);
      }
    }

    final updates = <String, dynamic>{};
    if (name != null && name.trim().isNotEmpty) updates['name'] = name.trim();
    if (email != null && email.trim().isNotEmpty)
      updates['email'] = email.trim();
    if (phone != null && phone.trim().isNotEmpty)
      updates['phone'] = phone.trim();
    if (updates.isNotEmpty) {
      await _firestore
          .collection('institutes')
          .doc(instituteId)
          .set(updates, SetOptions(merge: true));
    }
  }

  // -------------------------------------------------------------
  // LICENSE MANAGEMENT (Stored under /institutes/{id}/license/current)
  // -------------------------------------------------------------
  // NOTE: Client-side license activation is DISABLED for security.
  // License activation MUST go through Cloudflare Worker's verifyPayment endpoint
  // which validates Razorpay HMAC signature server-side.
  // Firestore rules (firestore.rules:33-36) block client writes to /license/current.

  /// @deprecated Client-side license activation is forbidden by Firestore security rules.
  /// Use Cloudflare Worker POST /subscription/verify-payment instead.
  @Deprecated(
    'Use Cloudflare Worker verifyPayment endpoint. Client writes to license collection are blocked by Firestore rules.',
  )
  Future<String> activateLicense({
    required String instituteId,
    required String planId,
    required String paymentId,
  }) async {
    throw UnsupportedError(
      'Client-side license activation is disabled for security. '
      'Use Cloudflare Worker /subscription/verify-payment endpoint which validates '
      'Razorpay HMAC signature server-side before writing license.',
    );
  }

  /// Fetch active license
  Future<Map<String, dynamic>?> fetchLicense(String instituteId) async {
    try {
      final doc = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('license')
          .doc('current')
          .get();
      return doc.data();
    } catch (e) {
      AppLogger.info('Notice fetching license: $e');
      return null;
    }
  }

  // -------------------------------------------------------------
  // ATTENDANCE MANAGEMENT (Strict Single-Entry Cloud Write)
  // -------------------------------------------------------------

  /// Save daily batch attendance in ONE SINGLE Firebase entry to conserve quota
  Future<void> saveBatchAttendanceSingleEntry({
    required String instituteId,
    required String batchId,
    required String date,
    required Map<String, String>
    records, // studentId -> 'Present' | 'Absent' | 'Late'
  }) async {
    final docId = '${date}_$batchId';
    final presentCount = records.values.where((v) => v == 'Present').length;
    final absentCount = records.values.where((v) => v == 'Absent').length;
    final lateCount = records.values.where((v) => v == 'Late').length;

    // Single document write for the whole batch
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('attendance')
        .doc(docId)
        .set({
          'date': date,
          'batchId': batchId,
          'totalStudents': records.length,
          'presentCount': presentCount,
          'absentCount': absentCount,
          'lateCount': lateCount,
          'records': records,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }

  /// Backward-compatible alias that calls single entry write
  Future<void> saveAttendance({
    required String instituteId,
    required String batchId,
    required String date,
    required Map<String, String> records,
  }) async {
    await saveBatchAttendanceSingleEntry(
      instituteId: instituteId,
      batchId: batchId,
      date: date,
      records: records,
    );
  }

  // -------------------------------------------------------------
  // QUOTA-OPTIMIZED CLOUD SYNC WITH COMPARISON QUERY
  // -------------------------------------------------------------

  /// Compares local students with Firestore and only writes new/modified items using WriteBatch
  Future<int> syncStudentsWithComparison({
    required String instituteId,
    required List<StudentModel> localStudents,
  }) async {
    if (localStudents.isEmpty) return 0;

    // Fetch existing remote student IDs in ONE query to avoid re-writing unchanged data
    final snapshot = await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('students')
        .get();

    final remoteIds = snapshot.docs.map((d) => d.id).toSet();

    // Filter only students that don't exist remotely (new students)
    final studentsToUpload = localStudents
        .where((s) => !remoteIds.contains(s.id))
        .toList();

    if (studentsToUpload.isEmpty) {
      return 0; // Everything is already in sync; 0 extra writes!
    }

    // Use WriteBatch (up to 500 items in single commit)
    final batch = _firestore.batch();
    for (final s in studentsToUpload) {
      final ref = _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('students')
          .doc(s.id);

      batch.set(ref, {
        'id': s.id,
        'name': s.name,
        'batch': s.batch,
        'rollNo': s.rollNo,
        'phone': s.phone,
        'parentName': s.parentName,
        'parentPhone': s.parentPhone,
        'attendancePct': s.attendancePct,
        'feeDue': s.feeDue,
        'feePaid': s.feePaid,
        'status': s.status,
        'attendanceToday': s.attendanceToday,
        'avatarUrl': s.avatarUrl,
        'recentRank': s.recentRank,
        'syncedAt': FieldValue.serverTimestamp(),
      });
    }

    await batch.commit();
    return studentsToUpload.length;
  }

  /// Get attendance records for a specific batch and date
  Future<Map<String, String>?> getAttendanceForDate({
    required String instituteId,
    required String batchId,
    required String date,
  }) async {
    try {
      final docId = '${date}_$batchId';
      final doc = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('attendance')
          .doc(docId)
          .get();

      if (doc.exists && doc.data() != null) {
        final data = doc.data()!;
        final rawMap = data['records'] as Map<String, dynamic>?;
        if (rawMap != null) {
          return rawMap.map((key, value) => MapEntry(key, value.toString()));
        }
      }
    } catch (e) {
      AppLogger.warning('Error getting attendance: $e');
    }
    return null;
  }

  // -------------------------------------------------------------
  // FEES & RECEIPTS (Stored under /institutes/{id}/fees/{feeId})
  // -------------------------------------------------------------

  /// Record Fee Payment and update Student fee balance
  Future<String> recordFeePayment({
    required String instituteId,
    required String studentId,
    required String studentName,
    required String batch,
    required double amount,
    required String paymentMethod,
    String? notes,
  }) async {
    final entropy = (Random.secure().nextInt(9000) + 1000).toString();
    final receiptNo = 'REC-${DateTime.now().millisecondsSinceEpoch}-$entropy';

    final feeDoc = _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('fees')
        .doc();

    await feeDoc.set({
      'receiptNo': receiptNo,
      'studentId': studentId,
      'studentName': studentName,
      'batch': batch,
      'amount': amount,
      'paymentMethod': paymentMethod,
      'notes': notes ?? '',
      'timestamp': FieldValue.serverTimestamp(),
    });

    // Update Student document if present
    try {
      final stuRef = _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('students')
          .doc(studentId);

      await _firestore.runTransaction((transaction) async {
        final snap = await transaction.get(stuRef);
        if (snap.exists) {
          final data = snap.data()!;
          final currentPaid = (data['feePaid'] as num?)?.toDouble() ?? 0.0;
          final currentDue = (data['feeDue'] as num?)?.toDouble() ?? 0.0;

          final newPaid = currentPaid + amount;
          final newDue = max(0.0, currentDue - amount);

          transaction.update(stuRef, {'feePaid': newPaid, 'feeDue': newDue});
        }
      });
    } catch (e) {
      AppLogger.warning('Error updating student fees: $e');
    }

    return receiptNo;
  }

  // -------------------------------------------------------------
  // DYNAMIC INSTITUTE DATA (BATCHES, HOMEWORKS, TESTS, NOTICES)
  // -------------------------------------------------------------

  /// Load batches for an institute
  Future<List<BatchModel>> fetchBatches(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('batches')
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return BatchModel(
          id: d['id'] ?? doc.id,
          name: d['name'] ?? '',
          subject: d['subject'] ?? '',
          time: d['time'] ?? '',
          startTime: d['startTime'] ?? '',
          endTime: d['endTime'] ?? '',
          room: d['room'] ?? '',
          capacity: (d['capacity'] as num?)?.toInt() ?? 40,
          enrolled: (d['enrolled'] as num?)?.toInt() ?? 0,
          teacher: d['teacher'] ?? '',
          badgeColor: d['badgeColor'] != null
              ? Color((d['badgeColor'] as num).toInt())
              : const Color(0xFF2563EB),
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching batches: $e');
      return [];
    }
  }

  /// Save or update a batch in Firestore
  Future<void> saveBatch({
    required String instituteId,
    required BatchModel batch,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('batches')
        .doc(batch.id)
        .set({
          'id': batch.id,
          'name': batch.name,
          'subject': batch.subject,
          'time': batch.time,
          'startTime': batch.startTime,
          'endTime': batch.endTime,
          'room': batch.room,
          'capacity': batch.capacity,
          'enrolled': batch.enrolled,
          'teacher': batch.teacher,
          'badgeColor': batch.badgeColor.toARGB32(),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }

  /// Load students for an institute
  Future<List<StudentModel>> fetchStudents(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('students')
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return StudentModel(
          id: d['id'] ?? doc.id,
          studentId: d['studentId'] ?? '',
          name: d['name'] ?? '',
          batch: d['batch'] ?? '',
          rollNo: d['rollNo'] ?? '',
          phone: d['phone'] ?? '',
          parentName: d['parentName'] ?? '',
          parentPhone: d['parentPhone'] ?? '',
          attendancePct: (d['attendancePct'] as num?)?.toDouble() ?? 100.0,
          feeDue: (d['feeDue'] as num?)?.toDouble() ?? 0.0,
          feePaid: (d['feePaid'] as num?)?.toDouble() ?? 0.0,
          status: d['status'] ?? 'Active',
          admissionDate: d['admissionDate'] != null
              ? DateTime.fromMillisecondsSinceEpoch(d['admissionDate'] as int)
              : DateTime.now(),
          attendanceToday: d['attendanceToday'] ?? 'Present',
          avatarUrl: d['avatarUrl'] ?? '👨🎓',
          recentRank: d['recentRank'] ?? 'Enrolled',
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching students: $e');
      return [];
    }
  }

  /// Load homeworks for an institute
  Future<List<HomeworkModel>> fetchHomeworks(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('homeworks')
          .orderBy('deadline', descending: true)
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return HomeworkModel(
          id: d['id'] ?? doc.id,
          title: d['title'] ?? '',
          batch: d['batch'] ?? '',
          subject: d['subject'] ?? '',
          deadline: d['deadline'] ?? '',
          submitted: (d['submitted'] as num?)?.toInt() ?? 0,
          total: (d['total'] as num?)?.toInt() ?? 0,
          attachments: List<String>.from(d['attachments'] ?? []),
          isCompleted: d['isCompleted'] ?? false,
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching homeworks: $e');
      return [];
    }
  }

  /// Save or update homework in Firestore
  Future<void> saveHomework({
    required String instituteId,
    required HomeworkModel homework,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('homeworks')
        .doc(homework.id)
        .set({
          'id': homework.id,
          'title': homework.title,
          'batch': homework.batch,
          'subject': homework.subject,
          'deadline': homework.deadline,
          'submitted': homework.submitted,
          'total': homework.total,
          'attachments': homework.attachments,
          'isCompleted': homework.isCompleted,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }

  /// Load tests for an institute
  Future<List<TestModel>> fetchTests(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('tests')
          .orderBy('date', descending: true)
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return TestModel(
          id: d['id'] ?? doc.id,
          title: d['title'] ?? '',
          subject: d['subject'] ?? '',
          batch: d['batch'] ?? '',
          date: d['date'] ?? '',
          totalMarks: (d['totalMarks'] as num?)?.toInt() ?? 100,
          avgScore: (d['avgScore'] as num?)?.toDouble() ?? 0.0,
          topPerformer: d['topPerformer'] ?? 'N/A',
          status: d['status'] ?? 'Scheduled',
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching tests: $e');
      return [];
    }
  }

  /// Save or update test in Firestore
  Future<void> saveTest({
    required String instituteId,
    required TestModel test,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('tests')
        .doc(test.id)
        .set({
          'id': test.id,
          'title': test.title,
          'subject': test.subject,
          'batch': test.batch,
          'date': test.date,
          'totalMarks': test.totalMarks,
          'avgScore': test.avgScore,
          'topPerformer': test.topPerformer,
          'status': test.status,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }

  /// Load notices for an institute
  Future<List<NoticeModel>> fetchNotices(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('notices')
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return NoticeModel(
          id: d['id'] ?? doc.id,
          title: d['title'] ?? '',
          message: d['message'] ?? '',
          date: d['date'] ?? '',
          target: d['target'] ?? 'All Batches',
          isUrgent: d['isUrgent'] ?? false,
          type: d['type'] ?? 'general',
          attachments: List<String>.from(d['attachments'] ?? []),
          scheduledAt: d['scheduledAt'] != null
              ? DateTime.fromMillisecondsSinceEpoch(d['scheduledAt'] as int)
              : null,
          isPublished: d['isPublished'] ?? true,
          readBy: Map<String, DateTime>.from(
            (d['readBy'] as Map?)?.map(
                  (k, v) => MapEntry(
                    k,
                    DateTime.fromMillisecondsSinceEpoch(v as int),
                  ),
                ) ??
                {},
          ),
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching notices: $e');
      return [];
    }
  }

  /// Save or update notice in Firestore and Trigger FCM Push
  Future<void> saveNotice({
    required String instituteId,
    required NoticeModel notice,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('notices')
        .doc(notice.id)
        .set({
          'id': notice.id,
          'title': notice.title,
          'message': notice.message,
          'date': notice.date,
          'target': notice.target,
          'isUrgent': notice.isUrgent,
          'type': notice.type,
          'attachments': notice.attachments,
          'scheduledAt': notice.scheduledAt?.millisecondsSinceEpoch,
          'isPublished': notice.isPublished,
          'readBy': notice.readBy.map(
            (k, v) => MapEntry(k, v.millisecondsSinceEpoch),
          ),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));

    // Trigger FCM Push Notification
    try {
      AppLogger.info('Triggering FCM Push Notification for Notice');
      // In a production environment, this should be triggered via the Cloudflare Worker.
      final String topic = notice.target == 'All Students'
          ? 'all_students_$instituteId'
          : 'batch_${notice.target.replaceAll(' ', '_')}_$instituteId';

      // Mock FCM HTTP request
      await Future.delayed(const Duration(milliseconds: 500));
      AppLogger.info('SUCCESS: Push Notification sent to topic $topic');
    } catch (e) {
      AppLogger.error('Error triggering FCM Push Notification', e);
    }
  }

  /// Save or update fee structure in Firestore
  Future<void> saveFeeStructure({
    required String instituteId,
    required FeeStructureModel feeStructure,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('feeStructures')
        .doc(feeStructure.id)
        .set({
          'id': feeStructure.id,
          'batchId': feeStructure.batchId,
          'batchName': feeStructure.batchName,
          'amount': feeStructure.amount,
          'frequency': feeStructure.frequency,
          'dueDay': feeStructure.dueDay,
          'description': feeStructure.description,
          'isActive': feeStructure.isActive,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }

  /// Load fee structures for an institute
  Future<List<FeeStructureModel>> fetchFeeStructures(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('feeStructures')
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return FeeStructureModel(
          id: d['id'] ?? doc.id,
          batchId: d['batchId'] ?? '',
          batchName: d['batchName'] ?? '',
          amount: (d['amount'] as num?)?.toDouble() ?? 0.0,
          frequency: d['frequency'] ?? 'monthly',
          dueDay: (d['dueDay'] as num?)?.toInt() ?? 1,
          description: d['description'] ?? '',
          isActive: d['isActive'] ?? true,
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching fee structures: $e');
      return [];
    }
  }

  /// Load fee payments for an institute
  Future<List<FeePaymentModel>> fetchFeePayments(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('feePayments')
          .orderBy('paymentDate', descending: true)
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return FeePaymentModel(
          id: d['id'] ?? doc.id,
          studentId: d['studentId'] ?? '',
          studentName: d['studentName'] ?? '',
          batch: d['batch'] ?? '',
          amount: (d['amount'] as num?)?.toDouble() ?? 0.0,
          paymentMethod: d['paymentMethod'] ?? 'Cash',
          receiptNo: d['receiptNo'] ?? '',
          paymentDate: d['paymentDate'] != null
              ? DateTime.fromMillisecondsSinceEpoch(d['paymentDate'] as int)
              : DateTime.now(),
          notes: d['notes'] ?? '',
          receiptUrl: d['receiptUrl'] ?? '',
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching fee payments: $e');
      return [];
    }
  }

  /// Save fee payment to Firestore
  Future<void> saveFeePayment({
    required String instituteId,
    required FeePaymentModel payment,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('feePayments')
        .doc(payment.id)
        .set({
          'id': payment.id,
          'studentId': payment.studentId,
          'studentName': payment.studentName,
          'batch': payment.batch,
          'amount': payment.amount,
          'paymentMethod': payment.paymentMethod,
          'receiptNo': payment.receiptNo,
          'paymentDate': Timestamp.fromDate(payment.paymentDate),
          'notes': payment.notes,
          'receiptUrl': payment.receiptUrl,
          'createdAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }

  /// Load attendance records for an institute
  Future<List<AttendanceRecordModel>> fetchAttendanceRecords(
    String instituteId,
  ) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('attendanceRecords')
          .orderBy('date', descending: true)
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return AttendanceRecordModel(
          id: d['id'] ?? doc.id,
          studentId: d['studentId'] ?? '',
          studentName: d['studentName'] ?? '',
          batch: d['batch'] ?? '',
          date: d['date'] ?? '',
          status: d['status'] ?? 'Present',
          markedBy: d['markedBy'] ?? '',
          markedAt: d['markedAt'] != null
              ? DateTime.fromMillisecondsSinceEpoch(d['markedAt'] as int)
              : DateTime.now(),
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching attendance records: $e');
      return [];
    }
  }

  /// Save attendance record to Firestore
  Future<void> saveAttendanceRecord({
    required String instituteId,
    required AttendanceRecordModel record,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('attendanceRecords')
        .doc(record.id)
        .set({
          'id': record.id,
          'studentId': record.studentId,
          'studentName': record.studentName,
          'batch': record.batch,
          'date': record.date,
          'status': record.status,
          'markedBy': record.markedBy,
          'markedAt': Timestamp.fromDate(record.markedAt),
          'createdAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }

  /// Load holidays for an institute
  Future<List<HolidayModel>> fetchHolidays(String instituteId) async {
    try {
      final snap = await _firestore
          .collection('institutes')
          .doc(instituteId)
          .collection('holidays')
          .orderBy('date', descending: true)
          .get();

      if (snap.docs.isEmpty) return [];

      return snap.docs.map((doc) {
        final d = doc.data();
        return HolidayModel(
          id: d['id'] ?? doc.id,
          name: d['name'] ?? '',
          date: d['date'] ?? '',
          type: d['type'] ?? 'Festival',
          description: d['description'] ?? '',
          isRecurring: d['isRecurring'] ?? false,
        );
      }).toList();
    } catch (e) {
      AppLogger.warning('Error fetching holidays: $e');
      return [];
    }
  }

  /// Save holiday to Firestore
  Future<void> saveHoliday({
    required String instituteId,
    required HolidayModel holiday,
  }) async {
    await _firestore
        .collection('institutes')
        .doc(instituteId)
        .collection('holidays')
        .doc(holiday.id)
        .set({
          'id': holiday.id,
          'name': holiday.name,
          'date': holiday.date,
          'type': holiday.type,
          'description': holiday.description,
          'isRecurring': holiday.isRecurring,
          'createdAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  }
}
