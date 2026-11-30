import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';
import '../../domain/epoch_day.dart';
import '../../domain/rest_days.dart';
import '../../domain/suggestions.dart';
import '../database/app_database.dart';
import '../database/database_provider.dart';

// -----------------------------------------------------------------------------
// Read models
// -----------------------------------------------------------------------------

class ExerciseLogView {
  const ExerciseLogView({
    required this.log,
    required this.exercise,
    required this.sets,
  });
  final ExerciseLog log;
  final Exercise exercise;
  final List<SetEntry> sets;
}

class DayDetail {
  const DayDetail({
    required this.session,
    required this.program,
    required this.logs,
    required this.messages,
  });
  final Session session;
  final Program program;
  final List<ExerciseLogView> logs;

  /// Suggestion texts, best priority first.
  final List<String> messages;
}

class HeatmapData {
  const HeatmapData({
    required this.year,
    required this.firstYear,
    required this.setCounts,
  });
  final int year;


  /// First year that has any data, for the year switcher.
  final int firstYear;

  /// Epoch-day -> set count, for days that have a session.
  final Map<int, int> setCounts;
}

/// One row of the year list: a day with a session, or a rest day.
class YearDay {
  const YearDay({
    required this.day,
    required this.sessionId,
    required this.programName,
    required this.summaryPct,
    required this.setCount,
    required this.isRest,
  });
  final int day;
  final int? sessionId;
  final String? programName;
  final int? summaryPct;
  final int setCount;
  final bool isRest;
}

class YearData {
  const YearData({required this.year, required this.firstYear, required this.days});
  final int year;
  final int firstYear;

  /// Newest first. Only summaries: sets load when a day is expanded.
  final List<YearDay> days;
}

class ProgramView {
  const ProgramView({required this.program, required this.exerciseCount});
  final Program program;
  final int exerciseCount;
}

class ProgramDetail {
  const ProgramDetail({required this.program, required this.exercises});
  final Program program;

  /// Every exercise of the program, archived ones included.
  final List<Exercise> exercises;
}

class ExercisePicker {
  const ExercisePicker({required this.programId, required this.options});
  final int programId;
  final List<ExerciseOption> options;
}

class ExerciseOption {
  const ExerciseOption({
    required this.exercise,
    required this.lastWeight,
    required this.lastReps,
    required this.added,
  });
  final Exercise exercise;

  /// Top set of the most recent logged occurrence (null if never logged).
  final int? lastWeight;
  final int? lastReps;

  /// Already part of this session.
  final bool added;
}

// -----------------------------------------------------------------------------
// Queries
// -----------------------------------------------------------------------------

class WorkoutQueries {
  WorkoutQueries(this.db);
  final AppDatabase db;

  /// Most suggestion messages one day shows (requirements FR-22).
  static const int maxMessages = 3;

  /// Emits once, then again after every committed change to [tables].
  Stream<T> _watch<T>(
    Future<T> Function() load,
    List<ResultSetImplementation<dynamic, dynamic>> tables,
  ) async* {
    yield await load();
    await for (final _ in db.tableUpdates(TableUpdateQuery.onAllTables(tables))) {
      yield await load();
    }
  }

  // --- day ---

  Future<DayDetail?> loadDay(int day) async {
    final session = await (db.select(db.sessions)
          ..where((t) => t.day.equals(day)))
        .getSingleOrNull();
    if (session == null) return null;

    final program = await (db.select(db.programs)
          ..where((t) => t.id.equals(session.programId)))
        .getSingle();
    final logs = await (db.select(db.exerciseLogs)
          ..where((t) => t.sessionId.equals(session.id))
          ..orderBy([(t) => OrderingTerm.asc(t.sortOrder)]))
        .get();

    final views = <ExerciseLogView>[];
    for (final log in logs) {
      final exercise = await (db.select(db.exercises)
            ..where((t) => t.id.equals(log.exerciseId)))
          .getSingle();
      final sets = await (db.select(db.setEntries)
            ..where((t) => t.exerciseLogId.equals(log.id))
            ..orderBy([(t) => OrderingTerm.asc(t.idx)]))
          .get();
      views.add(ExerciseLogView(log: log, exercise: exercise, sets: sets));
    }

    final nameByLog = {for (final v in views) v.log.id: v.exercise.name};
    final orderByLog = {
      for (var i = 0; i < views.length; i++) views[i].log.id: i,
    };
    final rows = await (db.select(db.suggestions)
          ..where((t) => t.sessionId.equals(session.id)))
        .get();
    // Best priority first, ties in exercise order. A day shows at most three.
    rows.sort((a, b) {
      final byPriority = a.priority.compareTo(b.priority);
      if (byPriority != 0) return byPriority;
      return (orderByLog[a.exerciseLogId] ?? 999)
          .compareTo(orderByLog[b.exerciseLogId] ?? 999);
    });
    final messages = [
      for (final r in rows.take(maxMessages))
        suggestionMessage(SuggestionHit(
          ruleId: r.ruleId,
          priority: r.priority,
          exerciseName: nameByLog[r.exerciseLogId] ?? '',
          params: Map<String, Object?>.from(jsonDecode(r.params) as Map),
        )),
    ];

    return DayDetail(
      session: session,
      program: program,
      logs: views,
      messages: messages,
    );
  }

  Stream<DayDetail?> watchDay(int day) => _watch(
        () => loadDay(day),
        [db.sessions, db.exerciseLogs, db.setEntries, db.suggestions],
      );

  /// The best set of the previous occurrence of [log]'s exercise, for the
  /// "Last session" line and for prefilling the next set. Best means: heaviest
  /// (then most reps) for strength, farthest for a run that tracks distance, and
  /// longest otherwise.
  Future<SetEntry?> previousBestSet(ExerciseLog log) async {
    final prevId = log.prevLogId;
    if (prevId == null) return null;
    final sets = await (db.select(db.setEntries)
          ..where((t) => t.exerciseLogId.equals(prevId)))
        .get();
    if (sets.isEmpty) return null;
    final exercise = await (db.select(db.exercises)
          ..where((t) => t.id.equals(log.exerciseId)))
        .getSingle();

    bool better(SetEntry a, SetEntry b) {
      if (exercise.type.isTimeBased) {
        if (exercise.tracksDistance) {
          final byDistance = (a.distance ?? 0).compareTo(b.distance ?? 0);
          if (byDistance != 0) return byDistance > 0;
        }
        return a.reps > b.reps;
      }
      final byWeight = (a.weight ?? 0).compareTo(b.weight ?? 0);
      if (byWeight != 0) return byWeight > 0;
      return a.reps > b.reps;
    }

    var best = sets.first;
    for (final s in sets.skip(1)) {
      if (better(s, best)) best = s;
    }
    return best;
  }

  // --- heatmap ---

  /// Earliest day that has a session or a rest mark, or null.
  Future<int?> _firstDataDay() async {
    final minDay = db.daySummaries.day.min();
    final row =
        await (db.selectOnly(db.daySummaries)..addColumns([minDay])).getSingle();
    return row.read(minDay);
  }

  /// First year with any data, or [fallback] when there is none.
  Future<int> _firstYear(int fallback) async {
    final first = await _firstDataDay();
    return first == null ? fallback : EpochDay.toDate(first).year;
  }

  Future<HeatmapData> loadHeatmap(int year) async {
    final start = EpochDay.fromDate(DateTime(year, 1, 1));
    final end = EpochDay.fromDate(DateTime(year, 12, 31));
    final rows = await (db.select(db.daySummaries)
          ..where((t) =>
              t.day.isBetweenValues(start, end) & t.sessionId.isNotNull()))
        .get();

    final first = await _firstDataDay();
    return HeatmapData(
      year: year,
      firstYear: first == null ? year : EpochDay.toDate(first).year,
      setCounts: {for (final r in rows) r.day: r.setCount},
    );
  }

  Stream<HeatmapData> watchHeatmap(int year) =>
      _watch(() => loadHeatmap(year), [db.daySummaries]);

  // --- year list ---

  /// Every day of [year] that History shows, newest first: sessions, manual rest
  /// marks, and a rest row for every other day from the first day with data up
  /// to yesterday ([today] is epoch-day; today itself only appears once it has a
  /// session). Rest days are worked out here, never stored.
  Future<YearData> loadYear(int year, {required int today}) async {
    final start = EpochDay.fromDate(DateTime(year, 1, 1));
    final end = EpochDay.fromDate(DateTime(year, 12, 31));
    final query = db.select(db.daySummaries).join([
      leftOuterJoin(
        db.sessions,
        db.sessions.id.equalsExp(db.daySummaries.sessionId),
      ),
      leftOuterJoin(
        db.programs,
        db.programs.id.equalsExp(db.sessions.programId),
      ),
    ])
      ..where(db.daySummaries.day.isBetweenValues(start, end));

    final rows = await query.get();
    final days = <YearDay>[];
    for (final r in rows) {
      final summary = r.readTable(db.daySummaries);
      days.add(YearDay(
        day: summary.day,
        sessionId: summary.sessionId,
        programName: r.readTableOrNull(db.programs)?.name,
        summaryPct: r.readTableOrNull(db.sessions)?.summaryPct,
        setCount: summary.setCount,
        isRest: summary.isRest,
      ));
    }

    final first = await _firstDataDay();
    final range = RestDays.range(year: year, firstDataDay: first, today: today);
    if (range != null) {
      for (final d in RestDays.missing(
        present: [for (final y in days) y.day],
        from: range.from,
        to: range.to,
      )) {
        days.add(YearDay(
          day: d,
          sessionId: null,
          programName: null,
          summaryPct: null,
          setCount: 0,
          isRest: true,
        ));
      }
    }

    days.sort((a, b) => b.day.compareTo(a.day));
    return YearData(
      year: year,
      firstYear: first == null ? year : EpochDay.toDate(first).year,
      days: days,
    );
  }

  Stream<YearData> watchYear(int year, int today) => _watch(
        () => loadYear(year, today: today),
        [db.daySummaries, db.sessions, db.programs],
      );

  // --- streak ---

  Stream<StreakState> watchStreak() => (db.select(db.streakStates)
        ..where((t) => t.id.equals(1)))
      .watchSingle();

  // --- programs and exercises ---

  Future<List<ProgramView>> loadPrograms({bool includeArchived = false}) async {
    final programs = await (db.select(db.programs)
          ..where((t) => includeArchived
              ? const Constant(true)
              : t.archived.equals(false))
          ..orderBy([(t) => OrderingTerm.asc(t.sortOrder)]))
        .get();
    final result = <ProgramView>[];
    for (final p in programs) {
      final count = db.exercises.id.count();
      final row = await (db.selectOnly(db.exercises)
            ..addColumns([count])
            ..where(db.exercises.programId.equals(p.id) &
                db.exercises.archived.equals(false)))
          .getSingle();
      result.add(ProgramView(program: p, exerciseCount: row.read(count) ?? 0));
    }
    return result;
  }

  Stream<List<ProgramView>> watchPrograms({bool includeArchived = false}) =>
      _watch(
        () => loadPrograms(includeArchived: includeArchived),
        [db.programs, db.exercises],
      );

  Future<ProgramDetail> loadProgramDetail(int programId) async {
    final program = await (db.select(db.programs)
          ..where((t) => t.id.equals(programId)))
        .getSingle();
    final exercises = await (db.select(db.exercises)
          ..where((t) => t.programId.equals(programId))
          ..orderBy([(t) => OrderingTerm.asc(t.id)]))
        .get();
    return ProgramDetail(program: program, exercises: exercises);
  }

  Stream<ProgramDetail> watchProgramDetail(int programId) => _watch(
        () => loadProgramDetail(programId),
        [db.programs, db.exercises],
      );

  Future<ExercisePicker> loadExercisePicker(int sessionId) async {
    final session = await (db.select(db.sessions)
          ..where((t) => t.id.equals(sessionId)))
        .getSingle();
    final exercises = await (db.select(db.exercises)
          ..where((t) =>
              t.programId.equals(session.programId) & t.archived.equals(false))
          ..orderBy([(t) => OrderingTerm.asc(t.id)]))
        .get();
    final inSession = await (db.select(db.exerciseLogs)
          ..where((t) => t.sessionId.equals(sessionId)))
        .get();
    final addedIds = {for (final l in inSession) l.exerciseId};

    final options = <ExerciseOption>[];
    for (final e in exercises) {
      final last = await (db.select(db.exerciseLogs)
            ..where((t) =>
                t.exerciseId.equals(e.id) &
                t.setCount.isBiggerThanValue(0) &
                t.sessionId.equals(sessionId).not())
            ..orderBy([(t) => OrderingTerm.desc(t.day)])
            ..limit(1))
          .getSingleOrNull();
      options.add(ExerciseOption(
        exercise: e,
        lastWeight: last?.bestWeight,
        lastReps: last?.repsAtTop,
        added: addedIds.contains(e.id),
      ));
    }
    return ExercisePicker(programId: session.programId, options: options);
  }

  Stream<ExercisePicker> watchExercisePicker(int sessionId) => _watch(
        () => loadExercisePicker(sessionId),
        [db.exercises, db.exerciseLogs],
      );
}

// -----------------------------------------------------------------------------
// Providers
// -----------------------------------------------------------------------------

final workoutQueriesProvider = Provider<WorkoutQueries>(
  (ref) => WorkoutQueries(ref.watch(appDatabaseProvider)),
);

final dayDetailProvider = StreamProvider.family<DayDetail?, int>(
  (ref, day) => ref.watch(workoutQueriesProvider).watchDay(day),
);

final heatmapProvider = StreamProvider.family<HeatmapData, int>(
  (ref, year) => ref.watch(workoutQueriesProvider).watchHeatmap(year),
);

/// Depends on today's date, so the list gains a rest row when midnight passes.
final yearDataProvider = StreamProvider.family<YearData, int>((ref, year) {
  final today = ref.watch(todayProvider);
  return ref.watch(workoutQueriesProvider).watchYear(year, today);
});

final streakProvider = StreamProvider<StreakState>(
  (ref) => ref.watch(workoutQueriesProvider).watchStreak(),
);

final programsProvider = StreamProvider<List<ProgramView>>(
  (ref) => ref.watch(workoutQueriesProvider).watchPrograms(),
);

final allProgramsProvider = StreamProvider<List<ProgramView>>(
  (ref) => ref.watch(workoutQueriesProvider).watchPrograms(includeArchived: true),
);

final programDetailProvider = StreamProvider.family<ProgramDetail, int>(
  (ref, id) => ref.watch(workoutQueriesProvider).watchProgramDetail(id),
);

final exercisePickerProvider = StreamProvider.family<ExercisePicker, int>(
  (ref, sessionId) => ref.watch(workoutQueriesProvider).watchExercisePicker(sessionId),
);
