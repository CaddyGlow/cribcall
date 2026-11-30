import 'dart:convert';
import 'package:flutter/material.dart';

typedef PeopleCommand =
    Future<List<Map<String, dynamic>>> Function({
      String? kind,
      String name,
      String? personId,
      String? audioId,
      String? eventId,
      String? clipId,
      int index,
      Offset? point,
      String? operation,
      String? target,
      double start,
      double end,
    });

class PeopleSheet extends StatefulWidget {
  const PeopleSheet({
    super.key,
    required this.command,
    this.audioId,
    this.eventId,
    this.clipId,
    this.point,
    this.index = 0,
    required this.cameraOpen,
  });
  final PeopleCommand command;
  final String? audioId;
  final String? eventId;
  final String? clipId;
  final Offset? point;
  final int index;
  final bool cameraOpen;
  @override
  State<PeopleSheet> createState() => _PeopleSheetState();
}

class _PeopleSheetState extends State<PeopleSheet> {
  final name = TextEditingController();
  List<Map<String, dynamic>> profiles = [];
  String? personId;
  bool busy = true;
  List<Map<String,dynamic>> choices = [];
  String? status;
  RangeValues segment = const RangeValues(0, 1);

  @override
  void initState() {
    super.initState();
    run();
  }

  Future<void> run([String? kind, String? operation, String? target]) async {
    if (kind != null && personId == null && name.text.trim().isEmpty) {
      setState(() => status = 'Enter a name or select a person.');
      return;
    }
    setState(() {
      busy = true;
      status = null;
    });
    try {
      final result = await widget.command(
        kind: kind,
        operation: operation,
        target: target,
        clipId: widget.clipId,
        index: widget.index,
        point: widget.point,
        name: name.text,
        personId: personId,
        audioId: widget.audioId,
        eventId: widget.eventId,
        start: segment.start,
        end: segment.end,
      );
      if (!mounted) return;
      setState(() {
        if (operation == 'captureFaces') {
          choices = result;
          status = 'Tap the face to save it to this profile.';
          return;
        }
        profiles = result;
        if (operation == 'merge') personId = target;
        if (operation == 'rename' || operation == 'merge')
          status = 'Profile updated.';
        if (kind != null) {
          personId ??= profiles.last['id'] as String;
          choices = [];
          status = 'Sample saved.';
        }
      });
    } catch (error) {
      if (mounted)
        setState(
          () {choices = []; status = error is StateError ? error.message : 'Could not access the monitor or capture this sample.';},
        );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        16 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('People', style: Theme.of(context).textTheme.titleLarge),
          DropdownButton<String>(
            value: personId ?? '',
            isExpanded: true,
            items: [
              const DropdownMenuItem(value: '', child: Text('Create person')),
              for (final p in profiles)
                DropdownMenuItem(
                  value: p['id'] as String,
                  child: Text(
                    "${p['name']} · ${p['face']} face · ${p['voice']} voice",
                  ),
                ),
            ],
            onChanged: busy
                ? null
                : (id) => setState(() {
                    personId = id == '' ? null : id;
                    status = null;
                  }),
          ),
          TextField(
            controller: name,
            maxLength: 80,
            decoration: const InputDecoration(labelText: 'Name or ID'),
          ),
          if (personId != null)
            Wrap(
              children: [
                TextButton(
                  onPressed: busy ? null : () => run(null, 'rename'),
                  child: const Text('Rename profile'),
                ),
                if (profiles.length > 1)
                  TextButton(
                    onPressed: busy
                        ? null
                        : () async {
                            final target = await showDialog<String>(
                              context: context,
                              builder: (context) => SimpleDialog(
                                title: const Text(
                                  'Merge this profile into which person?',
                                ),
                                children: [
                                  for (final p in profiles.where(
                                    (p) => p['id'] != personId,
                                  ))
                                    SimpleDialogOption(
                                      onPressed: () =>
                                          Navigator.pop(context, p['id']),
                                      child: Text(p['name'] as String),
                                    ),
                                ],
                              ),
                            );
                            if (target != null && mounted)
                              await run(null, 'merge', target);
                          },
                    child: const Text('Merge profiles'),
                  ),
              ],
            ),
          Text(
            widget.clipId != null
                ? 'Save the selected face to this profile.'
                : widget.audioId == null
                ? 'Speak near the monitor, then save the last three seconds. For a face sample, open one camera and frame one person.'
                : 'Choose the part of the excerpt with one speaker.',
          ),
          if (widget.audioId != null)
            RangeSlider(
              values: segment,
              divisions: 30,
              onChanged: busy
                  ? null
                  : (v) {
                      if (v.start < v.end) setState(() => segment = v);
                    },
            ),
          Wrap(
            spacing: 8,
            children: [
              if (widget.clipId == null)
                FilledButton(
                  onPressed: busy ? null : () => run('voice'),
                  child: const Text('Save voice sample'),
                ),
              if (widget.clipId != null ||
                  (widget.audioId == null && widget.cameraOpen))
                OutlinedButton(
                  onPressed: busy ? null : () => widget.clipId == null ? run(null,'captureFaces') : run('face'),
                  child: Text(widget.clipId == null ? 'Capture faces' : 'Save face sample'),
                ),
            ],
          ),
          if (choices.isNotEmpty) Wrap(spacing:8,children:[
            for (final face in choices) Semantics(button:true,label:'Save detected face',child:InkWell(
              onTap:busy ? null : () => run('face',null,face['token'] as String),
              child:Image.memory(base64Decode(face['image'] as String),width:96,height:96),
            )),
          ]),
          if (busy) const LinearProgressIndicator(),
          if (status != null) Text(status!),
        ],
      ),
    ),
  );
}
