/// Listener-specific detection settings applied to the monitor's microphone.
class SoundTrigger {
  const SoundTrigger({
    required this.manualDb,
    this.automatic = false,
    this.marginDb = 6,
  });

  final bool automatic;
  final double manualDb;
  final double marginDb;

  SoundGate get gate =>
      (automatic: automatic, db: automatic ? marginDb : manualDb);

  SoundTrigger copyWith({
    bool? automatic,
    double? manualDb,
    double? marginDb,
  }) => SoundTrigger(
    automatic: automatic ?? this.automatic,
    manualDb: manualDb ?? this.manualDb,
    marginDb: marginDb ?? this.marginDb,
  );

  Map<String, dynamic> toJson() => {
    'automatic': automatic,
    'manualDb': manualDb.toString(),
    'marginDb': marginDb.toString(),
  };

  static SoundTrigger? tryParse(Object? json) {
    if (json is! Map) return null;
    final automatic = json['automatic'];
    double? parse(Object? value) =>
        value is String ? double.tryParse(value) : null;
    final manual = parse(json['manualDb']), margin = parse(json['marginDb']);
    if (automatic is! bool ||
        manual == null ||
        !manual.isFinite ||
        margin == null ||
        !margin.isFinite)
      return null;
    return SoundTrigger(
      automatic: automatic,
      manualDb: manual,
      marginDb: margin,
    );
  }
}

typedef SoundGate = ({bool automatic, double db});
