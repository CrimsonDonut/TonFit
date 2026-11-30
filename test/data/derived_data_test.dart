import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tonfit/core/providers.dart';
import 'package:tonfit/data/database/app_database.dart';
import 'package:tonfit/data/database/database_provider.dart';
import 'package:tonfit/data/repositories/session_repository.dart';
import 'package:tonfit/domain/epoch_day.dart';

void main() {
  test('cached values are rebuilt once after an update that changes the formula', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    // Two Push sessions, a week apart, 60 kg x 10 then 66 kg x 10.
    var now = DateTime(2026, 10, 19, 18);
    final repo = SessionRepository(db, clock: () => now);
    final push = (await (db.select(db.programs)..where((t) => t.name.equals('Push')))
            .getSingle())
        .id;
    final bench = (await (db.select(db.exercises)
              ..where((t) => t.programId.equals(push) & t.name.equals('Bench Press')))
            .getSingle())
        .id;
    for (final (date, kg) in [(DateTime(2026, 10, 19, 18), 60), (DateTime(2026, 10, 26, 18), 66)]) {
      now = date;
      final sid = await repo.startSession(programId: push, day: EpochDay.fromDate(date));
      final log = await repo.addExercise(sessionId: sid, exerciseId: bench);
      await repo.addSet(exerciseLogId: log, weight: kg * 100, reps: 10);
    }

    // What an older version of the app would have left behind.
    await db.customStatement('UPDATE exercise_logs SET pct = 999, volume = 1');

    ProviderContainer start() {
      final container = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWithValue(db),
        sharedPreferencesProvider.overrideWithValue(prefs),
      ]);
      addTearDown(container.dispose);
      return container;
    }

    Future<List<int?>> pcts() async => [
          for (final l in await (db.select(db.exerciseLogs)
                    ..orderBy([(t) => OrderingTerm.asc(t.day)]))
                  .get())
            l.pct,
        ];

    // First start after the update: everything is recalculated.
    await start().read(derivedDataProvider.future);
    expect(await pcts(), equals([null, 100])); // New, then +10.0%
    expect(prefs.getInt('derived_data_version'), equals(derivedDataVersion));

    // Later starts leave the data alone.
    await db.customStatement('UPDATE exercise_logs SET pct = 999');
    await start().read(derivedDataProvider.future);
    expect(await pcts(), equals([999, 999]));
  });
}
