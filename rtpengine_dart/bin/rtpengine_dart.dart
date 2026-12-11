// The media relay daemon under its package name (same as media_proxy).
import 'dart:io';

import 'package:rtpengine_dart/rtpengine_dart.dart';

Future<void> main(List<String> args) async =>
    exit(await runMediaProxy(args, name: 'rtpengine_dart'));
