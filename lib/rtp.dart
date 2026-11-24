/// RTP packets (RFC 3550) with RFC 8285 header extensions. Parse with
/// `Packet.unmarshal`; serialise with `Packet.serialize` or
/// `Packet.marshalTo`.
///
/// The same types are used by the SRTP layer and the codec payloaders.
library;

export 'src/rtp/packet.dart';