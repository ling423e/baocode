import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_button.dart';
import '../../kernel/pi/pi_probe.dart';
import '../../l10n/l10n.dart';
import '../../theme/codicons.dart';
import 'settings_widgets.dart';

/// Settings → General: the Pi CLI this machine has, its version, and the
/// models it is set up for.
class PiSettingsGroup extends StatefulWidget {
  const PiSettingsGroup({super.key, this.probe});

  /// Reads what Pi says of itself; the machine's when null.
  final Future<PiProbeResult> Function()? probe;

  @override
  State<PiSettingsGroup> createState() => _PiSettingsGroupState();
}

class _PiSettingsGroupState extends State<PiSettingsGroup> {
  PiProbeResult? _result;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  Future<void> _reload() async {
    if (_busy) return;
    setState(() => _busy = true);
    final result = await (widget.probe ?? probePi)();
    if (!mounted) return;
    setState(() {
      _result = result;
      _busy = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final result = _result;
    final String status;
    String? detail;
    if (result == null) {
      status = l10n.settingsPiChecking;
    } else if (!result.installed) {
      status = l10n.settingsPiNotInstalled;
      detail = result.error;
    } else if (result.version == null) {
      status = l10n.settingsPiNotRunning;
      detail = result.error;
    } else {
      status = 'Pi ${result.version}';
      detail = result.error ?? result.cli;
      if (result.signedIn) {
        detail = '${l10n.settingsPiModels(result.models.length)} · $detail';
      } else {
        detail = '${l10n.settingsPiNoModels} · $detail';
      }
    }
    return SettingsGroup(
      title: l10n.settingsPiTitle,
      description: l10n.settingsPiDescription,
      children: [
        SettingsRow(
          label: status,
          description: detail,
          trailing: IdeButton(
            label: l10n.settingsPiRecheck,
            icon: Codicons.refresh,
            secondary: true,
            spinning: _busy,
            onPressed: _reload,
          ),
        ),
      ],
    );
  }
}
