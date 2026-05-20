// Channel directory — lists currently-active channels (from /channels)
// and lets the user type any channel id to tune in (channels are
// dynamic on the SFU).

import 'dart:async';

import 'package:flutter/material.dart';

import '../src/api_client.dart';
import '../src/app_session.dart';
import 'channel_screen.dart';

class ChannelListScreen extends StatefulWidget {
  final AppSession session;
  const ChannelListScreen({super.key, required this.session});

  @override
  State<ChannelListScreen> createState() => _ChannelListScreenState();
}

class _ChannelListScreenState extends State<ChannelListScreen> {
  final _tuneCtl = TextEditingController(text: 'general');
  List<ChannelInfo> _channels = const [];
  String? _error;
  bool _loading = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _refresh();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) => _refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _tuneCtl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final base = widget.session.httpBase;
    final token = widget.session.token;
    if (base == null || token == null) return;
    setState(() => _loading = true);
    final api = WalkieApi(base);
    try {
      final list = await api.listChannels(token);
      if (!mounted) return;
      setState(() {
        _channels = list;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      api.close();
      if (mounted) setState(() => _loading = false);
    }
  }

  void _tune(String sid) {
    final s = sid.trim();
    if (s.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChannelScreen(session: widget.session, channelSid: s),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Channels — ${widget.session.uid ?? ''}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _refresh,
          ),
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: () => widget.session.signOut(),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _tuneCtl,
                    decoration: const InputDecoration(
                      labelText: 'Tune to channel',
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: _tune,
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () => _tune(_tuneCtl.text),
                  child: const Text('Tune in'),
                ),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(_error!, style: const TextStyle(color: Colors.red)),
            ),
          const Divider(),
          Expanded(
            child: _channels.isEmpty
                ? const Center(child: Text('No active channels yet'))
                : ListView.builder(
                    itemCount: _channels.length,
                    itemBuilder: (_, i) {
                      final c = _channels[i];
                      return ListTile(
                        leading: const Icon(Icons.podcasts),
                        title: Text(c.sid),
                        subtitle: Text(
                          '${c.peerCount} listening: ${c.peers.join(", ")}',
                        ),
                        trailing: const Icon(Icons.arrow_forward),
                        onTap: () => _tune(c.sid),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
