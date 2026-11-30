import 'exercise_type.dart';

/// One logged set. [weight] is stored hundredths of a kg; null for pure
/// bodyweight sets (for "BW + 10 kg" it holds the added weight).
class SetData {
  const SetData(this.weight, this.reps, {this.distance});
  final int? weight;
  final int reps;

  /// Metres, for timed and sport exercises that track distance.
  final int? distance;

  @override
  bool operator ==(Object other) =>
      other is SetData &&
      other.weight == weight &&
      other.reps == reps &&
      other.distance == distance;

  @override
  int get hashCode => Object.hash(weight, reps, distance);

  @override
  String toString() => 'SetData($weight x $reps, distance $distance)';
}

/// Per-exercise numbers derived from its sets (the cached columns on
/// exercise_log).
class ExerciseMetrics {
  const ExerciseMetrics({
    required this.score,
    required this.setCount,
    required this.topWeight,
    required this.repsAtTop,
  });

  /// The number compared between sessions to get the progress percentage:
  /// the best set's estimated one-rep max for strength exercises, total time
  /// (or distance) for timed ones. See [Progress.metrics]. Stored in the
  /// exercise_log `volume` column, which keeps its old name.
  final int score;
  final int setCount;

  /// Heaviest set weight (stored form); 0 when no set has a weight.
  final int topWeight;

  /// Most reps in a single set at [topWeight].
  final int repsAtTop;
}

abstract final class Progress {
  /// Reference body weight (70 kg) used to give bodyweight exercises a
  /// meaningful volume. A future setting can replace this constant.
  static const int defaultBodyweightRef = 7000;

  /// Estimated one-rep max of a set (Epley: weight x (1 + reps / 30)), scaled
  /// by 30 so it stays a whole number and percentages stay exact. A single rep
  /// counts as the weight itself. [load] is in stored weight units.
  static int estimatedMaxScaled(int load, int reps) =>
      load * (reps <= 1 ? 30 : 30 + reps);

  /// Numbers for one exercise from its sets.
  ///
  /// The [ExerciseMetrics.score] is what progress is measured on:
  ///  * Weighted: the best set's estimated one-rep max. Lifting more weight for
  ///    fewer reps counts as getting stronger, which total volume gets wrong.
  ///  * Bodyweight: the same, with the load being the reference body weight
  ///    plus any added weight.
  ///  * Timed and sport: each set's `reps` holds its duration in seconds, and the
  ///    score is the total time. When [trackDistance] is on, the total distance
  ///    in metres instead (a longer run is progress).
  static ExerciseMetrics metrics(
    List<SetData> sets, {
    ExerciseType type = ExerciseType.weighted,
    int bodyweightRef = defaultBodyweightRef,
    bool trackDistance = false,
  }) {
    if (type.isTimeBased) {
      var total = 0;
      var longest = 0;
      for (final s in sets) {
        final amount = trackDistance ? (s.distance ?? 0) : s.reps;
        total += amount;
        if (amount > longest) longest = amount;
      }
      return ExerciseMetrics(
        score: total,
        setCount: sets.length,
        topWeight: 0,
        repsAtTop: longest,
      );
    }

    final bodyweight = type == ExerciseType.bodyweight;
    var best = 0;
    var top = 0;
    for (final s in sets) {
      final w = s.weight ?? 0;
      final load = bodyweight ? bodyweightRef + w : w;
      final estimate = estimatedMaxScaled(load, s.reps);
      if (estimate > best) best = estimate;
      if (w > top) top = w;
    }
    var repsAtTop = 0;
    for (final s in sets) {
      if ((s.weight ?? 0) == top && s.reps > repsAtTop) repsAtTop = s.reps;
    }
    return ExerciseMetrics(
      score: best,
      setCount: sets.length,
      topWeight: top,
      repsAtTop: repsAtTop,
    );
  }

  /// Change versus the previous score, in tenths of a percent
  /// (+3.8% = 38). Null means "New" (no usable previous value).
  static int? pctTenths(int now, int? previous) {
    if (previous == null || previous <= 0) return null;
    return ((now - previous) * 1000 / previous).round();
  }

  /// Session %: the average of each repeated exercise's own change, so every
  /// exercise counts equally whatever the weights or units (a lateral raise
  /// matters as much as a squat). Only exercises present in both sessions
  /// count, so skipped or newly added ones don't distort it. Maps are
  /// exerciseId -> score. Null when no exercise can be compared.
  static int? sessionPctTenths(Map<int, int> now, Map<int, int> previous) {
    var sum = 0.0;
    var count = 0;
    for (final e in now.entries) {
      final p = previous[e.key];
      if (p == null || p <= 0) continue;
      sum += (e.value - p) * 1000 / p;
      count++;
    }
    if (count == 0) return null;
    return (sum / count).round();
  }

  /// "+3.8%", "-2.1%", "0.0%", or "New". The sign is always shown so color is
  /// never the only signal.
  static String format(int? tenths) {
    if (tenths == null) return 'New';
    final sign = tenths > 0 ? '+' : (tenths < 0 ? '-' : '');
    final abs = tenths.abs();
    return '$sign${abs ~/ 10}.${abs % 10}%';
  }
}
