import 'package:flutter_test/flutter_test.dart';
import 'package:tonfit/domain/exercise_type.dart';
import 'package:tonfit/domain/progress.dart';

void main() {
  group('strength score: best set as an estimated one-rep max', () {
    test('is the best set, scaled by 30 so percentages stay exact', () {
      final m = Progress.metrics(const [
        SetData(6000, 10), // 6000 x 40 = 240000  <- best
        SetData(6000, 8), //  6000 x 38 = 228000
        SetData(5750, 8), //  5750 x 38 = 218500
      ]);
      expect(m.score, equals(240000));
      expect(m.setCount, equals(3));
      expect(m.topWeight, equals(6000));
      expect(m.repsAtTop, equals(10));
    });

    test('a single rep counts as the weight itself', () {
      expect(Progress.estimatedMaxScaled(10000, 1), equals(300000));
      // ...so a heavy single beats a lighter set of three.
      final single = Progress.metrics(const [SetData(10000, 1)]);
      final triple = Progress.metrics(const [SetData(9000, 3)]);
      expect(single.score, greaterThan(triple.score));
    });

    test('heavier weight for fewer reps is progress, not a loss', () {
      // The reported case: 198.5 lb x 7 and x 4, then 242.5 lb x 5 and x 3
      // (stored in hundredths of a kilogram).
      const first = [SetData(9004, 7), SetData(9004, 4)];
      const second = [SetData(10999, 5), SetData(10999, 3)];

      final a = Progress.metrics(first).score; // 9004 x 37
      final b = Progress.metrics(second).score; // 10999 x 35
      expect(a, equals(333148));
      expect(b, equals(384965));
      expect(Progress.pctTenths(b, a), equals(156)); // +15.6%

      // Total volume, the old measure, called the same sessions a 11.2% loss.
      int volume(List<SetData> sets) =>
          sets.fold(0, (sum, s) => sum + s.weight! * s.reps);
      expect(Progress.pctTenths(volume(second), volume(first)), equals(-112));
    });

    test('more reps at the same weight is progress', () {
      final before = Progress.metrics(const [SetData(6000, 8)]).score;
      final after = Progress.metrics(const [SetData(6000, 10)]).score;
      expect(Progress.pctTenths(after, before), equals(53)); // +5.3%
    });

    test('extra sets at the same level do not change the score', () {
      final one = Progress.metrics(const [SetData(6000, 8)]).score;
      final three = Progress.metrics(
        const [SetData(6000, 8), SetData(6000, 8), SetData(6000, 8)],
      ).score;
      expect(three, equals(one));
    });

    test('no sets gives zeros', () {
      final m = Progress.metrics(const []);
      expect(m.score, equals(0));
      expect(m.topWeight, equals(0));
      expect(m.repsAtTop, equals(0));
    });
  });

  group('bodyweight', () {
    test('uses the reference body weight plus any added weight', () {
      final m = Progress.metrics(
        const [SetData(null, 10), SetData(null, 8)],
        type: ExerciseType.bodyweight,
      );
      expect(m.score, equals(7000 * 40)); // 70 kg, best set is the 10 reps
      expect(m.topWeight, equals(0));
      expect(m.repsAtTop, equals(10));
      expect(m.setCount, equals(2));
    });

    test('added weight with fewer reps still counts as progress', () {
      final before = Progress.metrics(const [SetData(null, 10)], type: ExerciseType.bodyweight);
      final after = Progress.metrics(const [SetData(2000, 6)], type: ExerciseType.bodyweight);
      // 70 kg x 10 reps -> 70 kg + 20 kg x 6 reps
      expect(Progress.pctTenths(after.score, before.score), equals(157)); // +15.7%
    });

    test('adding weight raises the score smoothly, not by thousands of percent', () {
      final plain = Progress.metrics(const [SetData(null, 8)], type: ExerciseType.bodyweight);
      final added = Progress.metrics(const [SetData(1000, 8)], type: ExerciseType.bodyweight);
      expect(Progress.pctTenths(added.score, plain.score), equals(143)); // +14.3%
    });
  });

  group('timed, sport and distance (unchanged measures)', () {
    test('timed score is total seconds and the best set is the longest', () {
      final m = Progress.metrics(
        const [SetData(null, 60), SetData(null, 45), SetData(null, 75)],
        type: ExerciseType.timed,
      );
      expect(m.score, equals(180));
      expect(m.setCount, equals(3));
      expect(m.topWeight, equals(0));
      expect(m.repsAtTop, equals(75));
    });

    test('sport is measured the same way, in seconds', () {
      final m = Progress.metrics(const [SetData(null, 5400)], type: ExerciseType.sport);
      expect(m.score, equals(5400));
      expect(m.repsAtTop, equals(5400));
    });

    test('with distance tracked, the score is total metres and the best set the farthest', () {
      final m = Progress.metrics(
        const [
          SetData(null, 1710, distance: 5000),
          SetData(null, 600, distance: 2000),
        ],
        type: ExerciseType.timed,
        trackDistance: true,
      );
      expect(m.score, equals(7000));
      expect(m.setCount, equals(2));
      expect(m.repsAtTop, equals(5000));
    });

    test('without tracking distance, time is still what counts', () {
      final m = Progress.metrics(
        const [SetData(null, 1710, distance: 5000)],
        type: ExerciseType.timed,
      );
      expect(m.score, equals(1710));
    });

    test('a longer run shows as a gain, a faster one over the same distance does not', () {
      int score(int metres, int seconds) => Progress.metrics(
            [SetData(null, seconds, distance: metres)],
            type: ExerciseType.timed,
            trackDistance: true,
          ).score;
      expect(Progress.pctTenths(score(5500, 1800), score(5000, 1800)), equals(100));
      expect(Progress.pctTenths(score(5000, 1500), score(5000, 1800)), equals(0));
    });

    test('a longer plank shows as a gain', () {
      final before = Progress.metrics(const [SetData(null, 60)], type: ExerciseType.timed);
      final after = Progress.metrics(const [SetData(null, 66)], type: ExerciseType.timed);
      expect(Progress.pctTenths(after.score, before.score), equals(100)); // +10.0%
    });

    test('sets with different distances are not equal', () {
      expect(const SetData(null, 60, distance: 1000) == const SetData(null, 60, distance: 2000),
          isFalse);
      expect(const SetData(null, 60, distance: 1000) == const SetData(null, 60, distance: 1000),
          isTrue);
    });
  });

  group('pctTenths', () {
    test('gain, loss, flat', () {
      expect(Progress.pctTenths(1038, 1000), equals(38));
      expect(Progress.pctTenths(979, 1000), equals(-21));
      expect(Progress.pctTenths(1000, 1000), equals(0));
    });

    test('rounds to the nearest tenth', () {
      expect(Progress.pctTenths(154000, 147000), equals(48)); // 4.76%
    });

    test('New when there is no usable previous value', () {
      expect(Progress.pctTenths(1000, null), isNull);
      expect(Progress.pctTenths(1000, 0), isNull);
    });
  });

  group('sessionPctTenths: the average of each exercise\'s own change', () {
    test('averages the changes', () {
      // +10.0% and 0.0%
      expect(Progress.sessionPctTenths({1: 1100, 2: 500}, {1: 1000, 2: 500}), equals(50));
    });

    test('every exercise counts equally, whatever its weights', () {
      // A +1.0% on a heavy lift and +10.0% on a light one: the average, not
      // dominated by the heavy one.
      expect(Progress.sessionPctTenths({1: 10100, 2: 110}, {1: 10000, 2: 100}), equals(55));
    });

    test('a single exercise gives its own percentage', () {
      expect(Progress.sessionPctTenths({1: 384965}, {1: 333148}), equals(156));
    });

    test('only exercises present in both sessions count', () {
      final now = {1: 1100, 3: 99999}; // 3 is new this time
      final prev = {1: 1000, 4: 99999}; // 4 was skipped
      expect(Progress.sessionPctTenths(now, prev), equals(100));
    });

    test('New when nothing can be compared', () {
      expect(Progress.sessionPctTenths({1: 10}, {2: 10}), isNull);
      expect(Progress.sessionPctTenths({1: 10}, {}), isNull);
      expect(Progress.sessionPctTenths({1: 10}, {1: 0}), isNull);
    });

    test('a mix of strength and timed work averages the percentages', () {
      // strength +10.0%, timed -20.0% -> -5.0%. No units are added together.
      expect(Progress.sessionPctTenths({1: 1100, 5: 240}, {1: 1000, 5: 300}), equals(-50));
    });
  });

  group('format', () {
    test('always signed with one decimal', () {
      expect(Progress.format(38), equals('+3.8%'));
      expect(Progress.format(-21), equals('-2.1%'));
      expect(Progress.format(0), equals('0.0%'));
      expect(Progress.format(5), equals('+0.5%'));
      expect(Progress.format(-5), equals('-0.5%'));
      expect(Progress.format(1234), equals('+123.4%'));
      expect(Progress.format(null), equals('New'));
    });
  });
}
