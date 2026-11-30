import 'package:flutter/material.dart';

import '../../../sound/sound_detector.dart';
import '../../../domain/sound_trigger.dart';

class DetectionLimitControl extends StatefulWidget {
  const DetectionLimitControl({
    super.key,
    this.levelDb,
    this.backgroundDb,
    this.soundTrigger,
    this.onSetTrigger,
    required this.threshold,
    this.monitorThreshold,
    this.supportsQuietThresholds = false,
    required this.onSave,
  });

  static const floorDb = -96;
  final double? levelDb, backgroundDb;
  final SoundTrigger? soundTrigger;
  final Future<void> Function(SoundTrigger)? onSetTrigger;
  final int threshold;
  final int? monitorThreshold;
  final bool supportsQuietThresholds;
  final Future<void> Function(int) onSave;

  @override
  State<DetectionLimitControl> createState() => _DetectionLimitControlState();
}

class _DetectionLimitControlState extends State<DetectionLimitControl> {
  double? _draft;
  bool _saving = false;
  static String _number(double db) =>
      db.toString().replaceFirst(RegExp(r'\.0$'), '');

  Future<void> _save(Future<void> Function() save) async {
    setState(() => _saving = true);
    try {
      await save();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not save the detection limit.')),
        );
      }
    } finally {
      if (mounted)
        setState(() {
          _saving = false;
          _draft = null;
        });
    }
  }

  Future<void> _enterNumber(SoundTrigger trigger) async {
    final auto = trigger.automatic;
    final initial = _number(auto ? trigger.marginDb : trigger.manualDb);
    var input = initial;
    final form = GlobalKey<FormState>();
    final value = await showDialog<double>(
      context: context,
      builder: (dialog) {
        double? parsed() => double.tryParse(input.trim().replaceAll(',', '.'));
        void submit() {
          if (form.currentState!.validate()) Navigator.pop(dialog, parsed());
        }

        return AlertDialog(
          title: Text(auto ? 'Margin above background' : 'Detection limit'),
          content: Form(
            key: form,
            child: TextFormField(
              autofocus: true,
              initialValue: initial,
              selectAllOnFocus: true,
              keyboardType: const TextInputType.numberWithOptions(
                signed: true,
                decimal: true,
              ),
              decoration: InputDecoration(suffixText: auto ? 'dB' : 'dBFS'),
              validator: (_) =>
                  parsed()?.isFinite == true ? null : 'Enter a finite number',
              onChanged: (text) => input = text,
              onFieldSubmitted: (_) => submit(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Cancel'),
            ),
            FilledButton(onPressed: submit, child: const Text('Save')),
          ],
        );
      },
    );
    if (value != null && mounted) {
      await _save(
        () => widget.onSetTrigger!(
          auto
              ? trigger.copyWith(marginDb: value)
              : trigger.copyWith(manualDb: value),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final exact = widget.supportsQuietThresholds && widget.onSetTrigger != null;
    final trigger =
        widget.soundTrigger ??
        SoundTrigger(manualDb: SoundDetector.dbForThreshold(widget.threshold));
    final auto = exact && trigger.automatic;
    final selected =
        _draft ??
        (exact ? trigger.gate.db : widget.threshold.clamp(10, 100).toDouble());
    final legacyTrigger = (widget.monitorThreshold ?? widget.threshold).clamp(
      selected.clamp(10, 100).round(),
      100,
    );
    final background = widget.backgroundDb;
    final limitDb = exact
        ? (auto
              ? (background == null ? null : background + selected)
              : selected)
        : SoundDetector.dbForThreshold(legacyTrigger);
    final level = widget.levelDb;
    final dbLabel = level == null || level <= DetectionLimitControl.floorDb
        ? '≤−96 dBFS'
        : '${level.toStringAsFixed(1)} dBFS';
    double fraction(double db) =>
        ((db - DetectionLimitControl.floorDb) / -DetectionLimitControl.floorDb)
            .clamp(0.0, 1.0);
    final unit = auto ? 'dB' : 'dBFS';
    final label = exact ? '${_number(selected)} $unit' : '${selected.round()}%';
    final minimum = exact ? (auto ? 0.0 : -96.0) : 10.0;
    final maximum = exact ? (auto ? 24.0 : 0.0) : 100.0;
    double tick(double value) =>
        exact ? (value * 10).round() / 10 : value.roundToDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (level != null)
          Row(
            children: [
              const Text('Room level'),
              const SizedBox(width: 8),
              Expanded(
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    LinearProgressIndicator(
                      value: fraction(level),
                      minHeight: 6,
                      color: limitDb != null && level >= limitDb
                          ? Colors.amber
                          : Colors.teal,
                      semanticsLabel: 'Room sound level',
                      semanticsValue: exact
                          ? dbLabel
                          : '$dbLabel, detection limit $legacyTrigger% (${limitDb!.round()} dBFS)',
                    ),
                    if (limitDb != null)
                      Align(
                        alignment: AlignmentDirectional(
                          2 * fraction(limitDb) - 1,
                          0,
                        ),
                        child: Container(
                          width: 2,
                          height: 14,
                          color: Theme.of(context).colorScheme.onSurface,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(dbLabel, style: Theme.of(context).textTheme.labelSmall),
            ],
          ),
        if (exact)
          Row(
            children: [
              const Expanded(child: Text('Detection mode')),
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: false, label: Text('Manual')),
                  ButtonSegment(value: true, label: Text('Auto')),
                ],
                selected: {auto},
                onSelectionChanged: _saving
                    ? null
                    : (values) => _save(
                        () => widget.onSetTrigger!(
                          trigger.copyWith(automatic: values.single),
                        ),
                      ),
              ),
            ],
          ),
        Row(
          children: [
            Text(auto ? 'Above room' : 'Detection limit'),
            Expanded(
              child: Slider(
                min: minimum,
                max: maximum,
                divisions: exact ? ((maximum - minimum) * 10).round() : 18,
                value: selected.clamp(minimum, maximum),
                label: label,
                semanticFormatterCallback: (v) =>
                    exact ? '${_number(tick(v))} $unit' : '${v.round()}%',
                onChanged: _saving
                    ? null
                    : (v) => setState(() => _draft = tick(v)),
                onChangeEnd: _saving
                    ? null
                    : (v) => _save(
                        () => exact
                            ? widget.onSetTrigger!(
                                auto
                                    ? trigger.copyWith(marginDb: tick(v))
                                    : trigger.copyWith(manualDb: tick(v)),
                              )
                            : widget.onSave(v.round()),
                      ),
              ),
            ),
            if (exact)
              Flexible(
                fit: FlexFit.loose,
                child: TextButton(
                  onPressed: _saving ? null : () => _enterNumber(trigger),
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              )
            else
              Text(label),
          ],
        ),
        if (auto)
          Text(
            level != null && limitDb != null
                ? 'Estimated trigger ${limitDb.toStringAsFixed(1)} dBFS'
                : 'The monitor follows the background sound level.',
          ),
        if (!exact && legacyTrigger > selected)
          Text('This monitor starts detecting at $legacyTrigger%.'),
      ],
    );
  }
}
