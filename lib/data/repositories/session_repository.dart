import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';
import '../../domain/epoch_day.dart';
import '../../domain/progress.dart';
import '../../domain/streak.dart';
import '../../domain/suggestions.dart';
import '../database/app_database.dart';
import '../database/database_provider.dart';
import '../database/tables.dart';

/// All writes to workout data. Every public method runs in ONE transaction
/// that updates the set rows and every cached summary together, so caches never
/// drift out of sync (requirements NFR-14).
///
/// Cache pipeline after a change to an exercise on a day:
///   exercise log -> following logs of that exercise -> session totals ->
///   following sessions of the program -> exercise stats -> suggestions ->
///   weekly summary and streak.
/// Every step is an indexed lookup bounded by a small LIMIT or one day/week
/// range, never a scan of the whole history (requirements NFR-1).
class SessionRepository {
  SessionRepository(
    this.db, {
    DateTime Function()? clock,
    SuggestionEngine? engine,
    int Function()? weeklyGoal,
  })  : _clock = clock ?? DateTime.now,
        _engine = engine ?? SuggestionEngine(),
        _weeklyGoal = weeklyGoal ?? (() => 4);

  final AppDatabase db;
  final DateTime Function() _clock;
  final SuggestionEngine _engine;
  final int Function() _weeklyGoal;

  /// How many recent logs of one exercise the suggestion rules may read.
  static const int _historyLimit = 5;

  /// How many later sessions' suggestions are refreshed after a past edit.
  static const int _rippleSessions = 3;

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  /// Creates the session for [day] (default: today) or returns the existing
  /// one. One session per day in the MVP (requirements FR-14).
  Future<int> startSession({required int programId, int? day}) {
    return db.transaction(() async {
      final d = day ?? EpochDay.today(_clock());
      final existing = await (db.select(db.sessions)
            ..where((t) => t.day.equals(d)))
          .getSingleOrNull();
      if (existing != null) return existing.id;

      final id = await db
          .into(db.sessions)
          .insert(SessionsCompanion.insert(day: d, programId: programId));
      await _refreshSession(id);
      return id;
    });
  }

  /// Adds an exercise to a session, or returns the existing log.
  Future<int> addExercise({required int sessionId, required int exerciseId}) {
    return db.transaction(() async {
      final session = await _session(sessionId);
      final existing = await (db.select(db.exerciseLogs)
            ..where((t) =>
                t.sessionId.equals(sessionId) & t.exerciseId.equals(exerciseId)))
          .getSingleOrNull();
      if (existing != null) return existing.id;

      final maxOrder = db.exerciseLogs.sortOrder.max();
      final row = await (db.selectOnly(db.exerciseLogs)
            ..addColumns([maxOrder])
            ..where(db.exerciseLogs.sessionId.equals(sessionId)))
          .getSingle();
      final next = (row.read(maxOrder) ?? -1) + 1;

      final id = await db.into(db.exerciseLogs).insert(
            ExerciseLogsCompanion.insert(
              sessionId: sessionId,
              exerciseId: exerciseId,
              day: session.day,
              sortOrder: Value(next),
            ),
          );
      await _refreshLog(id);
      return id;
    });
  }

  /// Logs one set. [weight] is stored hundredths of a kg, or null for a pure
  /// bodyweight set. Time in / time out are stamped from [at] (default: now),
  /// but only for today's session, so editing a past day never changes its
  /// times (requirements FR-13).
  Future<int> addSet({
    required int exerciseLogId,
    int? weight,
    required int reps,
    int? distance,
    DateTime? at,
  }) {
    return db.transaction(() async {
      final log = await _log(exerciseLogId);
      final maxIdx = db.setEntries.idx.max();
      final row = await (db.selectOnly(db.setEntries)
            ..addColumns([maxIdx])
            ..where(db.setEntries.exerciseLogId.equals(exerciseLogId)))
          .getSingle();
      final next = (row.read(maxIdx) ?? 0) + 1;

      final id = await db.into(db.setEntries).insert(
            SetEntriesCompanion.insert(
              exerciseLogId: exerciseLogId,
              idx: next,
              reps: reps,
              weight: Value(weight),
              distance: Value(distance),
            ),
          );

      final when = at ?? _clock();
      final session = await _session(log.sessionId);
      if (session.day == EpochDay.today(when)) {
        final ts = _seconds(when);
        await (db.update(db.sessions)..where((t) => t.id.equals(session.id)))
            .write(SessionsCompanion(
          timeIn: Value(session.timeIn ?? ts),
          timeOut: Value(ts),
        ));
      }

      await _afterLogChange(exerciseLogId, log: log, session: session);
      return id;
    });
  }

  Future<void> updateSet({
    required int setId,
    int? weight,
    required int reps,
    int? distance,
  }) {
    return db.transaction(() async {
      final row = await (db.select(db.setEntries)
            ..where((t) => t.id.equals(setId)))
          .getSingle();
      await (db.update(db.setEntries)..where((t) => t.id.equals(setId)))
          .write(SetEntriesCompanion(
        weight: Value(weight),
        reps: Value(reps),
        distance: Value(distance),
      ));
      await _afterLogChange(row.exerciseLogId);
    });
  }

  /// Deletes a set and renumbers the ones after it (1, 2, 3, ...).
  Future<void> deleteSet(int setId) {
    return db.transaction(() async {
      final row = await (db.select(db.setEntries)
            ..where((t) => t.id.equals(setId)))
          .getSingle();
      await (db.delete(db.setEntries)..where((t) => t.id.equals(setId))).go();

      // One at a time, in order, so the unique (log, idx) key never collides.
      final later = await (db.select(db.setEntries)
            ..where((t) =>
                t.exerciseLogId.equals(row.exerciseLogId) &
                t.idx.isBiggerThanValue(row.idx))
            ..orderBy([(t) => OrderingTerm.asc(t.idx)]))
          .get();
      for (final s in later) {
        await (db.update(db.setEntries)..where((t) => t.id.equals(s.id)))
            .write(SetEntriesCompanion(idx: Value(s.idx - 1)));
      }
      await _afterLogChange(row.exerciseLogId);
    });
  }

  /// Removes an exercise (and all its sets) from a session.
  Future<void> removeExercise(int exerciseLogId) {
    return db.transaction(() async {
      final log = await _log(exerciseLogId);
      final session = await _session(log.sessionId);
      await (db.delete(db.exerciseLogs)
            ..where((t) => t.id.equals(exerciseLogId)))
          .go();
      await _relinkFollowingLogs(log.exerciseId, log.day);
      await _afterExerciseDayChange(session, await _exercise(log.exerciseId));
    });
  }

  /// Saves a new order for a session's exercises: [orderedLogIds] lists the
  /// exercise-log ids from first to last. Ids that don't belong to the session
  /// are ignored. Order is display-only: nothing else needs recalculating,
  /// because the suggestion list is put in exercise order when it is read.
  Future<void> reorderExercises({
    required int sessionId,
    required List<int> orderedLogIds,
  }) {
    return db.transaction(() async {
      for (var i = 0; i < orderedLogIds.length; i++) {
        await (db.update(db.exerciseLogs)
              ..where((t) =>
                  t.id.equals(orderedLogIds[i]) & t.sessionId.equals(sessionId)))
            .write(ExerciseLogsCompanion(sortOrder: Value(i)));
      }
    });
  }

  /// Recomputes one session's suggestion messages. Normal edits already do this
  /// as part of their own transaction; this is here so the performance
  /// benchmark (lib/dev) can time the suggestion engine on its own.
  Future<void> rebuildSuggestionsFor(int sessionId) =>
      db.transaction(() => _refreshSuggestions(sessionId));

  /// Recomputes everything that depends on one exercise's sets, across its whole
  /// history, without touching the rest of the data. Needed after distance
  /// tracking is switched on or off for the exercise, because that changes what
  /// its volume means. Bounded by that one exercise's logs.
  Future<void> recalculateExercise(int exerciseId) {
    return db.transaction(() async {
      final logs = await (db.select(db.exerciseLogs)
            ..where((t) => t.exerciseId.equals(exerciseId))
            ..orderBy([
              (t) => OrderingTerm.asc(t.day),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();
      for (final log in logs) {
        await _updateLogMetrics(log.id);
      }
      for (final log in logs) {
        await _relinkLog(log.id);
      }
      // Sessions containing it, oldest first, so each compares with an
      // already-corrected earlier one.
      final sessionIds = <int>[];
      for (final log in logs) {
        if (!sessionIds.contains(log.sessionId)) sessionIds.add(log.sessionId);
      }
      for (final id in sessionIds) {
        await _refreshSession(id);
      }
      await _refreshStats(exerciseId);
      for (final id in sessionIds) {
        await _refreshSuggestions(id);
      }
      await _refreshStreak();
    });
  }

  /// Deletes a whole session with its exercises and sets, then repairs
  /// everything that depended on it: the next sessions' percentages and links,
  /// personal bests, suggestions, the heatmap day, the week count and the
  /// streak. The day can be logged again afterwards.
  Future<void> deleteSession(int sessionId) {
    return db.transaction(() async {
      final session = await _session(sessionId);
      final logs = await (db.select(db.exerciseLogs)
            ..where((t) => t.sessionId.equals(sessionId)))
          .get();
      final exerciseIds = {for (final l in logs) l.exerciseId};

      // Cascades to the session's exercises, sets and suggestions.
      await (db.delete(db.sessions)..where((t) => t.id.equals(sessionId))).go();
      await (db.delete(db.daySummaries)
            ..where((t) => t.day.equals(session.day)))
          .go();

      for (final exerciseId in exerciseIds) {
        await _relinkFollowingLogs(exerciseId, session.day);
      }
      await _refreshFollowingSessions(session.programId, session.day);
      await _refreshWeek(session.day);
      for (final exerciseId in exerciseIds) {
        await _refreshStats(exerciseId);
        await _refreshSuggestionsAfter(session.day, await _exercise(exerciseId));
      }
      await _refreshStreak();
    });
  }

  /// Manual edit of time in / time out (epoch seconds).
  Future<void> setTimes({required int sessionId, int? timeIn, int? timeOut}) {
    return db.transaction(() async {
      await (db.update(db.sessions)..where((t) => t.id.equals(sessionId)))
          .write(SessionsCompanion(
        timeIn: Value(timeIn),
        timeOut: Value(timeOut),
      ));
    });
  }

  /// Marks [day] as a rest day, or clears the mark. Returns false (and does
  /// nothing) when the day already has a session. Rest days never affect the
  /// streak (requirements FR-15).
  Future<bool> markRest(int day, {bool rest = true}) {
    return db.transaction(() async {
      final session = await (db.select(db.sessions)
            ..where((t) => t.day.equals(day)))
          .getSingleOrNull();
      if (session != null) return false;

      if (rest) {
        await db.into(db.daySummaries).insertOnConflictUpdate(
              DaySummariesCompanion(
                day: Value(day),
                sessionId: const Value(null),
                setCount: const Value(0),
                isRest: const Value(true),
              ),
            );
      } else {
        await (db.delete(db.daySummaries)..where((t) => t.day.equals(day)))
            .go();
      }
      return true;
    });
  }

  /// Recalculates the streak, for example after the weekly goal changes.
  Future<void> refreshStreak() => db.transaction(_refreshStreak);

  /// Rebuilds EVERY cached value from the sets (requirements NFR-10), for
  /// repair, import and migrations. Rest-day marks are kept. This is the one
  /// place that touches the whole history, so it is an explicit action and
  /// never part of normal use. Takes a few seconds on a large history.
  Future<void> rebuildAll() {
    return db.transaction(() async {
      // Drop what is derived; keep sets, logs, sessions and rest-day marks.
      await db.delete(db.suggestions).go();
      await db.delete(db.exerciseStats).go();
      await db.delete(db.weekSummaries).go();
      await (db.delete(db.daySummaries)..where((t) => t.isRest.equals(false)))
          .go();

      final logs = await (db.select(db.exerciseLogs)
            ..orderBy([
              (t) => OrderingTerm.asc(t.day),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();

      // Metrics first for every log, then links (a link needs the earlier
      // logs' set counts to be right already).
      for (final log in logs) {
        await _updateLogMetrics(log.id);
      }
      for (final log in logs) {
        await _relinkLog(log.id);
      }

      final sessions = await (db.select(db.sessions)
            ..orderBy([(t) => OrderingTerm.asc(t.day)]))
          .get();
      for (final s in sessions) {
        await _refreshSession(s.id);
      }

      for (final exerciseId in {for (final l in logs) l.exerciseId}) {
        await _refreshStats(exerciseId);
      }
      for (final s in sessions) {
        await _refreshSuggestions(s.id);
      }
      await _refreshStreak();
    });
  }

  // ---------------------------------------------------------------------------
  // Cache pipeline
  // ---------------------------------------------------------------------------

  Future<void> _afterLogChange(
    int logId, {
    ExerciseLog? log,
    Session? session,
  }) async {
    // Callers that already read these rows pass them in, to save round trips.
    final l = log ?? await _log(logId);
    final s = session ?? await _session(l.sessionId);
    final exercise = await _exercise(l.exerciseId);
    await _refreshLogAndLink(l, exercise);
    await _relinkFollowingLogs(l.exerciseId, l.day);
    await _afterExerciseDayChange(s, exercise, ownLog: l);
  }

  Future<void> _afterExerciseDayChange(
    Session session,
    Exercise exercise, {
    ExerciseLog? ownLog,
  }) async {
    final weekChanged = await _refreshSession(session.id);
    await _refreshFollowingSessions(session.programId, session.day);
    await _refreshStats(exercise.id);
    await _refreshSuggestionsFrom(session.day, exercise, ownLog: ownLog);
    // The streak depends only on the weekly counts, so it needs recalculating
    // only when one changed (a session's first set, or its last one removed).
    // The dashboard also refreshes it as days pass: see streakRefreshProvider.
    if (weekChanged) await _refreshStreak();
  }

  /// Recomputes one log from its sets and links it to the previous occurrence
  /// in a single write. Does the work of [_updateLogMetrics] and [_relinkLog]
  /// with fewer round trips to the database, for the edit path.
  Future<void> _refreshLogAndLink(ExerciseLog log, Exercise exercise) async {
    final sets = await _sets(log.id);
    final m = Progress.metrics(
      sets,
      type: exercise.type,
      trackDistance: exercise.tracksDistance,
    );
    final prev = await (db.select(db.exerciseLogs)
          ..where((t) =>
              t.exerciseId.equals(log.exerciseId) &
              t.day.isSmallerThanValue(log.day) &
              t.setCount.isBiggerThanValue(0))
          ..orderBy([(t) => OrderingTerm.desc(t.day)])
          ..limit(1))
        .getSingleOrNull();
    // Sport has nothing to compare, and an empty log has no result yet.
    final pct = (m.setCount == 0 || !exercise.type.tracksProgress)
        ? null
        : Progress.pctTenths(m.score, prev?.volume);
    await (db.update(db.exerciseLogs)..where((t) => t.id.equals(log.id))).write(
      ExerciseLogsCompanion(
        volume: Value(m.score), // holds the progress score, see tables.dart
        setCount: Value(m.setCount),
        bestWeight: Value(m.setCount == 0 ? null : m.topWeight),
        repsAtTop: Value(m.repsAtTop),
        prevLogId: Value(prev?.id),
        pct: Value(pct),
      ),
    );
  }

  /// Recomputes one exercise log's cached numbers from its sets, then relinks
  /// it to the previous occurrence.
  Future<void> _refreshLog(int logId) async {
    await _updateLogMetrics(logId);
    await _relinkLog(logId);
  }

  /// Volume, set count and bests of one log, straight from its sets.
  Future<void> _updateLogMetrics(int logId) async {
    final log = await _log(logId);
    final exercise = await (db.select(db.exercises)
          ..where((t) => t.id.equals(log.exerciseId)))
        .getSingle();
    final sets = await _sets(logId);
    final m = Progress.metrics(
      sets,
      type: exercise.type,
      trackDistance: exercise.tracksDistance,
    );
    await (db.update(db.exerciseLogs)..where((t) => t.id.equals(logId))).write(
      ExerciseLogsCompanion(
        volume: Value(m.score), // holds the progress score, see tables.dart
        setCount: Value(m.setCount),
        bestWeight: Value(m.setCount == 0 ? null : m.topWeight),
        repsAtTop: Value(m.repsAtTop),
      ),
    );
  }

  /// Points the log at the most recent EARLIER log of the same exercise that
  /// has sets, and recomputes its percentage (null means "New").
  Future<void> _relinkLog(int logId) async {
    final log = await _log(logId);
    final prev = await (db.select(db.exerciseLogs)
          ..where((t) =>
              t.exerciseId.equals(log.exerciseId) &
              t.day.isSmallerThanValue(log.day) &
              t.setCount.isBiggerThanValue(0))
          ..orderBy([(t) => OrderingTerm.desc(t.day)])
          ..limit(1))
        .getSingleOrNull();
    final exercise = await (db.select(db.exercises)
          ..where((t) => t.id.equals(log.exerciseId)))
        .getSingle();
    // Sport has nothing to compare, and an empty log has no result yet.
    final pct = (log.setCount == 0 || !exercise.type.tracksProgress)
        ? null
        : Progress.pctTenths(log.volume, prev?.volume);
    await (db.update(db.exerciseLogs)..where((t) => t.id.equals(logId))).write(
      ExerciseLogsCompanion(prevLogId: Value(prev?.id), pct: Value(pct)),
    );
  }

  /// After a change on [afterDay], relinks the next log of the exercise, and
  /// keeps going past empty logs until it has relinked one that has sets.
  Future<void> _relinkFollowingLogs(int exerciseId, int afterDay) async {
    var day = afterDay;
    while (true) {
      final next = await (db.select(db.exerciseLogs)
            ..where((t) =>
                t.exerciseId.equals(exerciseId) & t.day.isBiggerThanValue(day))
            ..orderBy([(t) => OrderingTerm.asc(t.day)])
            ..limit(1))
          .getSingleOrNull();
      if (next == null) return;
      await _relinkLog(next.id);
      if (next.setCount > 0) return;
      day = next.day;
    }
  }

  /// Session totals, link to the previous same-program session, summary %,
  /// the day summary row (heatmap) and the week count.
  Future<bool> _refreshSession(int sessionId) async {
    final s = await _session(sessionId);
    final logs = await (db.select(db.exerciseLogs)
          ..where((t) => t.sessionId.equals(sessionId)))
        .get();
    final active = logs.where((l) => l.setCount > 0).toList();
    // Not shown anywhere: a sum of progress scores of different kinds.
    final volume = active.fold<int>(0, (a, l) => a + l.volume);
    final setCount = active.fold<int>(0, (a, l) => a + l.setCount);

    final prev = await (db.select(db.sessions)
          ..where((t) =>
              t.programId.equals(s.programId) &
              t.day.isSmallerThanValue(s.day) &
              t.setCount.isBiggerThanValue(0))
          ..orderBy([(t) => OrderingTerm.desc(t.day)])
          ..limit(1))
        .getSingleOrNull();

    int? pct;
    if (prev != null && setCount > 0) {
      final prevLogs = await (db.select(db.exerciseLogs)
            ..where((t) =>
                t.sessionId.equals(prev.id) & t.setCount.isBiggerThanValue(0)))
          .get();
      // The average of each repeated exercise's own change, so kilograms,
      // seconds and metres are never added together. Sport has nothing to
      // compare and is left out.
      final ids = {for (final l in [...active, ...prevLogs]) l.exerciseId};
      final tracked = {
        for (final e in await (db.select(db.exercises)
              ..where((t) => t.id.isIn(ids)))
            .get())
          if (e.type.tracksProgress) e.id,
      };
      Map<int, int> scores(List<ExerciseLog> logs) => {
            for (final l in logs)
              if (tracked.contains(l.exerciseId)) l.exerciseId: l.volume,
          };
      pct = Progress.sessionPctTenths(scores(active), scores(prevLogs));
    }

    await (db.update(db.sessions)..where((t) => t.id.equals(sessionId))).write(
      SessionsCompanion(
        volume: Value(volume),
        setCount: Value(setCount),
        summaryPct: Value(pct),
        prevSessionId: Value(prev?.id),
      ),
    );

    await db.into(db.daySummaries).insertOnConflictUpdate(
          DaySummariesCompanion(
            day: Value(s.day),
            sessionId: Value(s.id),
            setCount: Value(setCount),
            isRest: const Value(false),
          ),
        );
    return _refreshWeek(s.day);
  }

  /// Refreshes the next session of the program, continuing past empty ones
  /// until it has refreshed one that has sets.
  Future<void> _refreshFollowingSessions(int programId, int afterDay) async {
    var day = afterDay;
    while (true) {
      final next = await (db.select(db.sessions)
            ..where((t) =>
                t.programId.equals(programId) & t.day.isBiggerThanValue(day))
            ..orderBy([(t) => OrderingTerm.asc(t.day)])
            ..limit(1))
          .getSingleOrNull();
      if (next == null) return;
      await _refreshSession(next.id);
      if (next.setCount > 0) return;
      day = next.day;
    }
  }

  /// Number of sessions (with at least one set) in the week containing [day].
  /// Returns whether the stored count changed.
  Future<bool> _refreshWeek(int day) async {
    final start = EpochDay.weekStart(day);
    final count = db.sessions.id.count();
    final row = await (db.selectOnly(db.sessions)
          ..addColumns([count])
          ..where(db.sessions.day.isBetweenValues(start, start + 6) &
              db.sessions.setCount.isBiggerThanValue(0)))
        .getSingle();
    final n = row.read(count) ?? 0;
    final existing = await (db.select(db.weekSummaries)
          ..where((t) => t.weekStart.equals(start)))
        .getSingleOrNull();
    if (n == (existing?.sessionCount ?? 0)) return false;

    if (n == 0) {
      await (db.delete(db.weekSummaries)
            ..where((t) => t.weekStart.equals(start)))
          .go();
    } else {
      await db.into(db.weekSummaries).insertOnConflictUpdate(
            WeekSummariesCompanion(
              weekStart: Value(start),
              sessionCount: Value(n),
            ),
          );
    }
    return true;
  }

  /// Personal bests across logs of [exerciseId], optionally only before a day.
  Future<PriorBests?> _bests(int exerciseId, {int? beforeDay}) async {
    final logs = db.exerciseLogs;
    Expression<bool> where = logs.exerciseId.equals(exerciseId) &
        logs.setCount.isBiggerThanValue(0);
    if (beforeDay != null) {
      where = where & logs.day.isSmallerThanValue(beforeDay);
    }
    final maxWeight = logs.bestWeight.max();
    final first = await (db.selectOnly(logs)
          ..addColumns([maxWeight])
          ..where(where))
        .getSingle();
    final w = first.read(maxWeight);
    if (w == null) return null;

    final maxReps = logs.repsAtTop.max();
    final second = await (db.selectOnly(logs)
          ..addColumns([maxReps])
          ..where(where & logs.bestWeight.equals(w)))
        .getSingle();
    return PriorBests(maxWeight: w, repsAtMaxWeight: second.read(maxReps) ?? 0);
  }

  Future<void> _refreshStats(int exerciseId) async {
    final bests = await _bests(exerciseId);
    if (bests == null) {
      await (db.delete(db.exerciseStats)
            ..where((t) => t.exerciseId.equals(exerciseId)))
          .go();
      return;
    }
    final logs = db.exerciseLogs;
    final maxVolume = logs.volume.max();
    final vRow = await (db.selectOnly(logs)
          ..addColumns([maxVolume])
          ..where(logs.exerciseId.equals(exerciseId) &
              logs.setCount.isBiggerThanValue(0)))
        .getSingle();
    final last = await (db.select(logs)
          ..where((t) =>
              t.exerciseId.equals(exerciseId) & t.setCount.isBiggerThanValue(0))
          ..orderBy([(t) => OrderingTerm.desc(t.day)])
          ..limit(1))
        .getSingleOrNull();

    await db.into(db.exerciseStats).insertOnConflictUpdate(
          ExerciseStatsCompanion(
            exerciseId: Value(exerciseId),
            bestWeight: Value(bests.maxWeight),
            bestRepsAtWeight: Value(bests.repsAtMaxWeight),
            bestVolume: Value(vRow.read(maxVolume) ?? 0),
            lastLogId: Value(last?.id),
          ),
        );
  }

  /// The next few logs of the exercise after [day]: the ones whose suggestion
  /// history windows an edit can change.
  Future<List<ExerciseLog>> _followingLogs(int exerciseId, int day) =>
      (db.select(db.exerciseLogs)
            ..where((t) =>
                t.exerciseId.equals(exerciseId) &
                t.day.isBiggerThanValue(day) &
                t.setCount.isBiggerThanValue(0))
            ..orderBy([(t) => OrderingTerm.asc(t.day)])
            ..limit(_rippleSessions))
          .get();

  /// After an edit: the suggestion for the edited exercise, and for its next
  /// few occurrences. Only this one exercise can have changed, so the others in
  /// the session are left alone (this is what keeps saving a set fast).
  Future<void> _refreshSuggestionsFrom(
    int day,
    Exercise exercise, {
    ExerciseLog? ownLog,
  }) async {
    if (ownLog != null) await _suggestionForLog(ownLog, exercise);
    await _refreshSuggestionsAfter(day, exercise);
  }

  /// Same, for the occurrences after [day] only (the session at [day] may no
  /// longer exist: it was deleted).
  Future<void> _refreshSuggestionsAfter(int day, Exercise exercise) async {
    for (final log in await _followingLogs(exercise.id, day)) {
      await _suggestionForLog(log, exercise);
    }
  }

  /// Every exercise of one session. Used by repair, import and the benchmark.
  Future<void> _refreshSuggestions(int sessionId) async {
    await (db.delete(db.suggestions)
          ..where((t) => t.sessionId.equals(sessionId)))
        .go();
    final logs = await (db.select(db.exerciseLogs)
          ..where((t) =>
              t.sessionId.equals(sessionId) & t.setCount.isBiggerThanValue(0)))
        .get();
    if (logs.isEmpty) return;
    final exercises = {
      for (final e in await (db.select(db.exercises)
            ..where((t) => t.id.isIn({for (final l in logs) l.exerciseId})))
          .get())
        e.id: e,
    };
    for (final log in logs) {
      await _suggestionForLog(log, exercises[log.exerciseId]!);
    }
  }

  /// Replaces the stored suggestion of ONE exercise log with the best rule that
  /// fires for it now (or none). A day shows at most three messages, chosen when
  /// it is read, so each exercise simply keeps its own.
  Future<void> _suggestionForLog(ExerciseLog log, Exercise exercise) async {
    await (db.delete(db.suggestions)
          ..where((t) => t.exerciseLogId.equals(log.id)))
        .go();
    if (!exercise.type.tracksProgress) return; // sport: nothing to suggest

    final recent = await (db.select(db.exerciseLogs)
          ..where((t) =>
              t.exerciseId.equals(log.exerciseId) &
              t.day.isSmallerOrEqualValue(log.day) &
              t.setCount.isBiggerThanValue(0))
          ..orderBy([(t) => OrderingTerm.desc(t.day)])
          ..limit(_historyLimit))
        .get();
    // Nothing to say while this log has no sets yet.
    if (recent.isEmpty || recent.first.id != log.id) return;

    // All the sets of the recent logs in one query, grouped here.
    final setRows = await (db.select(db.setEntries)
          ..where((t) => t.exerciseLogId.isIn([for (final r in recent) r.id]))
          ..orderBy([
            (t) => OrderingTerm.asc(t.exerciseLogId),
            (t) => OrderingTerm.asc(t.idx),
          ]))
        .get();
    final setsByLog = <int, List<SetData>>{};
    for (final r in setRows) {
      (setsByLog[r.exerciseLogId] ??= [])
          .add(SetData(r.weight, r.reps, distance: r.distance));
    }

    final hit = _engine.evaluate(SuggestionContext(
      exerciseName: exercise.name,
      timeBased: exercise.type.isTimeBased,
      distanceBased: exercise.type.isTimeBased && exercise.tracksDistance,
      history: [
        for (final r in recent)
          ExerciseSession(
            day: r.day,
            score: r.volume,
            topWeight: r.bestWeight ?? 0,
            repsAtTop: r.repsAtTop,
            sets: setsByLog[r.id] ?? const [],
          ),
      ],
      priorBests: await _bests(log.exerciseId, beforeDay: log.day),
    ));
    if (hit == null) return;

    await db.into(db.suggestions).insert(
          SuggestionsCompanion.insert(
            sessionId: log.sessionId,
            ruleId: hit.ruleId,
            priority: hit.priority,
            exerciseLogId: Value(log.id),
            params: Value(jsonEncode(hit.params)),
          ),
        );
  }

  /// Streak from the weekly summary table (one row per week with sessions).
  Future<void> _refreshStreak() async {
    final rows = await db.select(db.weekSummaries).get();
    final result = computeStreak(
      weekCounts: {for (final r in rows) r.weekStart: r.sessionCount},
      goal: _weeklyGoal(),
      today: EpochDay.today(_clock()),
    );
    await db.into(db.streakStates).insertOnConflictUpdate(
          StreakStatesCompanion(
            id: const Value(1),
            currentWeeks: Value(result.current),
            longestWeeks: Value(result.longest),
            updatedAt: Value(_seconds(_clock())),
          ),
        );
  }

  // ---------------------------------------------------------------------------
  // Small helpers
  // ---------------------------------------------------------------------------

  Future<Session> _session(int id) =>
      (db.select(db.sessions)..where((t) => t.id.equals(id))).getSingle();

  Future<Exercise> _exercise(int id) =>
      (db.select(db.exercises)..where((t) => t.id.equals(id))).getSingle();

  Future<ExerciseLog> _log(int id) =>
      (db.select(db.exerciseLogs)..where((t) => t.id.equals(id))).getSingle();

  Future<List<SetData>> _sets(int logId) async {
    final rows = await (db.select(db.setEntries)
          ..where((t) => t.exerciseLogId.equals(logId))
          ..orderBy([(t) => OrderingTerm.asc(t.idx)]))
        .get();
    return [for (final r in rows) SetData(r.weight, r.reps, distance: r.distance)];
  }

  int _seconds(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
}

final sessionRepositoryProvider = Provider<SessionRepository>(
  (ref) => SessionRepository(
    ref.watch(appDatabaseProvider),
    weeklyGoal: () => ref.read(weeklyGoalProvider),
  ),
);

/// Keeps the stored streak correct as time passes. A new day or week can end a
/// streak without any workout data changing, so the dashboard watches this: it
/// runs when the dashboard first appears and again whenever the date rolls over.
final streakRefreshProvider = FutureProvider<void>((ref) {
  ref.watch(todayProvider);
  return ref.read(sessionRepositoryProvider).refreshStreak();
});

/// Bump this when the way cached values are CALCULATED changes (not the table
/// layout). On the next start the app rebuilds every cached value once, so
/// existing users see the new numbers for their old workouts too.
///
/// 2: progress is measured on the best set's estimated one-rep max, and the
///    session percentage is the average of each exercise's change (it was total
///    volume).
const int derivedDataVersion = 2;

/// Rebuilds the cached values once after an update that changed how they are
/// calculated. The app shows an "Updating" screen while it runs. A new install
/// has nothing to rebuild, so this is instant there.
final derivedDataProvider = FutureProvider<void>((ref) async {
  final prefs = ref.watch(sharedPreferencesProvider);
  const key = 'derived_data_version';
  if ((prefs.getInt(key) ?? 0) >= derivedDataVersion) return;
  await ref.read(sessionRepositoryProvider).rebuildAll();
  await prefs.setInt(key, derivedDataVersion);
});
