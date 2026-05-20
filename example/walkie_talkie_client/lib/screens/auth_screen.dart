// Sign-in / sign-up screen.

import 'package:flutter/material.dart';

import '../src/api_client.dart';
import '../src/app_session.dart';

class AuthScreen extends StatefulWidget {
  final AppSession session;
  const AuthScreen({super.key, required this.session});

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  final _form = GlobalKey<FormState>();
  final _serverCtl = TextEditingController();
  final _uidCtl = TextEditingController();
  final _pwCtl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _serverCtl.text = widget.session.serverUrl.isEmpty
        ? 'http://10.0.0.5:9090'
        : widget.session.serverUrl;
    _uidCtl.text = widget.session.uid ?? '';
  }

  @override
  void dispose() {
    _serverCtl.dispose();
    _uidCtl.dispose();
    _pwCtl.dispose();
    super.dispose();
  }

  Future<void> _submit({required bool register}) async {
    if (!(_form.currentState?.validate() ?? false)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.session.setServerUrl(_serverCtl.text);
      final base = widget.session.httpBase;
      if (base == null) {
        setState(() => _error = 'Invalid server URL');
        return;
      }
      final api = WalkieApi(base);
      try {
        final result = register
            ? await api.register(_uidCtl.text.trim(), _pwCtl.text)
            : await api.login(_uidCtl.text.trim(), _pwCtl.text);
        await widget.session.setAuth(result.uid, result.token);
      } finally {
        api.close();
      }
    } on WalkieApiException catch (e) {
      setState(() => _error = '${e.code}: ${e.message}');
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Walkie-Talkie')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Form(
              key: _form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextFormField(
                    controller: _serverCtl,
                    decoration: const InputDecoration(
                      labelText: 'Server URL',
                      hintText: 'http://host:9090',
                    ),
                    validator: (v) =>
                        (v == null || v.trim().isEmpty) ? 'required' : null,
                  ),
                  TextFormField(
                    controller: _uidCtl,
                    decoration: const InputDecoration(labelText: 'Username'),
                    validator: (v) => (v == null || v.trim().length < 3)
                        ? 'min 3 chars'
                        : null,
                  ),
                  TextFormField(
                    controller: _pwCtl,
                    decoration: const InputDecoration(labelText: 'Password'),
                    obscureText: true,
                    validator: (v) =>
                        (v == null || v.length < 6) ? 'min 6 chars' : null,
                  ),
                  const SizedBox(height: 16),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        _error!,
                        style: const TextStyle(color: Colors.red),
                      ),
                    ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      OutlinedButton(
                        onPressed: _busy ? null : () => _submit(register: true),
                        child: const Text('Register'),
                      ),
                      FilledButton(
                        onPressed: _busy
                            ? null
                            : () => _submit(register: false),
                        child: const Text('Sign in'),
                      ),
                    ],
                  ),
                  if (_busy) ...[
                    const SizedBox(height: 16),
                    const LinearProgressIndicator(),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
