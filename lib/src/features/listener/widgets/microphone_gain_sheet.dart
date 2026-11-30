import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../control/control_client_controller.dart';
import '../../../state/app_state.dart';
import '../../../state/connected_monitor_settings.dart';

class MicrophoneGainSheet extends ConsumerWidget {
  const MicrophoneGainSheet({
    super.key,
    required this.monitorId,
    required this.name,
  });

  final String monitorId;
  final String name;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final connection = ref.watch(controlClientProvider);
    final connected =
        connection.status == ControlClientStatus.connected &&
        connection.remoteDeviceId == monitorId;
    final settings = connected ? connection.monitorSettings : null;
    final cached = ref.watch(connectedMonitorSettingsProvider).asData?.value;
    final previous = cached?.getOrDefault(monitorId);
    final gain =
        settings?.audioInputGain ??
        (previous?.lastReceivedEpochMs == null
            ? null
            : previous?.baseAudioInputGain);
    final status = !connected
        ? 'Monitor disconnected'
        : settings == null
        ? 'Reading monitor settings…'
        : !settings.canSetMicrophoneGain
        ? 'Update CribCall on the monitor to adjust its gain.'
        : null;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Microphone gain · $name',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            _GainSlider(
              key: ValueKey(connected ? connection.connectionId : null),
              gain: gain,
              status: status,
              save: (percent) => ref
                  .read(controlClientProvider.notifier)
                  .setMicrophoneGain(monitorId, percent),
            ),
          ],
        ),
      ),
    );
  }
}

class _GainSlider extends StatefulWidget {
  const _GainSlider({
    super.key,
    required this.gain,
    required this.status,
    required this.save,
  });
  final int? gain;
  final String? status;
  final Future<void> Function(int) save;

  @override
  State<_GainSlider> createState() => _GainSliderState();
}

class _GainSliderState extends State<_GainSlider> {
  int? _draft;
  bool _saving = false;
  String? _error;

  Future<void> _commit(double value) async {
    final percent = value.round();
    setState(() {
      _draft = null;
      _saving = true;
      _error = null;
    });
    try {
      await widget.save(percent);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'Gain change unconfirmed. Check the monitor connection and try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final percent = _draft ?? widget.gain;
    final label = switch (percent) {
      null => '—',
      0 => '0% · Muted',
      100 => '100% · Normal',
      _ => '$percent%',
    };
    final enabled = widget.status == null && !_saving && widget.gain != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label),
        Slider(
          value: (percent ?? 100).clamp(0, 200).toDouble(),
          min: 0,
          max: 200,
          divisions: 20,
          label: label,
          semanticFormatterCallback: (value) => '${value.round()}%',
          onChanged: enabled
              ? (value) => setState(() => _draft = value.round())
              : null,
          onChangeEnd: enabled ? _commit : null,
        ),
        Text(
          widget.status ??
              _error ??
              (_saving
                  ? 'Saving…'
                  : 'Affects live audio and sound detection for all viewers.'),
        ),
      ],
    );
  }
}
