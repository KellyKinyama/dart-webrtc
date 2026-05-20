import 'package:flutter/material.dart';

import '../src/app_settings.dart';
import 'broadcast_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.settings});
  final AppSettings settings;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _server;
  late final TextEditingController _token;
  late final TextEditingController _name;
  late final TextEditingController _width;
  late final TextEditingController _height;
  late final TextEditingController _fps;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final s = widget.settings;
    _server = TextEditingController(text: s.serverUrl);
    _token = TextEditingController(text: s.token);
    _name = TextEditingController(text: s.cameraName);
    _width = TextEditingController(text: s.captureWidth.toString());
    _height = TextEditingController(text: s.captureHeight.toString());
    _fps = TextEditingController(text: s.captureFps.toString());
  }

  @override
  void dispose() {
    _server.dispose();
    _token.dispose();
    _name.dispose();
    _width.dispose();
    _height.dispose();
    _fps.dispose();
    super.dispose();
  }

  Future<void> _onSave() async {
    if (!_form.currentState!.validate()) return;
    setState(() => _saving = true);
    try {
      await widget.settings.save(
        serverUrl: _server.text,
        token: _token.text,
        cameraName: _name.text,
        captureWidth: int.parse(_width.text),
        captureHeight: int.parse(_height.text),
        captureFps: int.parse(_fps.text),
      );
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => BroadcastScreen(settings: widget.settings),
        ),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String? _validateUrl(String? v) {
    if (v == null || v.trim().isEmpty) return 'Required';
    if (!RegExp(r'^https?://').hasMatch(v.trim())) {
      return 'Must start with http:// or https://';
    }
    if (Uri.tryParse(v.trim()) == null) return 'Not a valid URL';
    return null;
  }

  String? _validateInt(String? v, {int min = 1, int max = 4096}) {
    if (v == null || v.trim().isEmpty) return 'Required';
    final n = int.tryParse(v.trim());
    if (n == null) return 'Number';
    if (n < min || n > max) return '$min..$max';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Camera settings')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Form(
            key: _form,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  controller: _server,
                  decoration: const InputDecoration(
                    labelText: 'WHIP server',
                    hintText: 'http://192.168.0.10:8080',
                  ),
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  validator: _validateUrl,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _token,
                  decoration: const InputDecoration(
                    labelText: 'Bearer token',
                    hintText: 'leave empty if server has no auth',
                  ),
                  obscureText: true,
                  autocorrect: false,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _name,
                  decoration: const InputDecoration(
                    labelText: 'Camera label',
                    hintText: 'lobby, gate, warehouse-west…',
                  ),
                  autocorrect: false,
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextFormField(
                        controller: _width,
                        decoration: const InputDecoration(labelText: 'Width'),
                        keyboardType: TextInputType.number,
                        validator: (v) => _validateInt(v, min: 64, max: 3840),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextFormField(
                        controller: _height,
                        decoration: const InputDecoration(labelText: 'Height'),
                        keyboardType: TextInputType.number,
                        validator: (v) => _validateInt(v, min: 64, max: 2160),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextFormField(
                        controller: _fps,
                        decoration: const InputDecoration(labelText: 'FPS'),
                        keyboardType: TextInputType.number,
                        validator: (v) => _validateInt(v, min: 1, max: 60),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _saving ? null : _onSave,
                  icon: const Icon(Icons.save),
                  label: Text(_saving ? 'Saving…' : 'Save & continue'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
