// The media relay daemon. See runMediaProxy for the options.
import 'dart:io';

import 'package:rtpengine_dart/rtpengine_dart.dart';

Future<void> main(List<String> args) async =>
    exit(await runMediaProxy(args, name: 'media_proxy'));
