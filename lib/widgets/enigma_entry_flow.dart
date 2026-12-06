import 'package:flutter/material.dart';
import '../services/enigma_intro_preference.dart';
import 'enigma_coin_intro.dart';
import 'enigma_info_dialog.dart';
class EnigmaEntryFlow extends StatefulWidget {
  const EnigmaEntryFlow({super.key, required this.child, this.bypassIntro = false});
  final Widget child;
  final bool bypassIntro;
  @override
  State<EnigmaEntryFlow> createState() => _EnigmaEntryFlowState();
}
class _EnigmaEntryFlowState extends State<EnigmaEntryFlow> {
  late bool _showCoin = !widget.bypassIntro;
  bool _finished = false;
  Future<void> _finishCoin() async {
    if (_finished || !mounted || widget.bypassIntro) return;
    _finished = true;
    setState(() => _showCoin = false);
    bool showInfo = true;
    try { showInfo = await EnigmaIntroPreference.shouldShow(); } catch (_) {}
    if (!mounted || !showInfo) return;
    final hide = await showDialog<bool>(context: context, barrierDismissible: false, builder: (_) => const EnigmaInfoDialog());
    if (!mounted || hide != true) return;
    try { await EnigmaIntroPreference.setHidden(true); } catch (_) {}
  }
  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
    widget.child,
    if (_showCoin) Positioned.fill(child: EnigmaCoinIntro(onFinished: _finishCoin)),
  ]);
}
