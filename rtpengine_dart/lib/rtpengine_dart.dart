/// A media relay (RTP anchor) for SIP proxies and B2BUAs, controlled
/// over REST with server-sent events.
library;

export 'src/cli.dart' show runMediaProxy;
export 'package:media_termination/media_termination.dart'
    show DtlsIdentity, Stun, StunMessage;
export 'src/events.dart';
export 'src/media_proxy.dart';
export 'src/pcap.dart';
export 'src/sdp.dart';
export 'src/server.dart';
export 'src/udp_send_queue.dart';
