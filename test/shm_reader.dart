import 'dart:convert';
import 'dart:io';

import 'package:lazily/ipc.dart';
import 'package:lazily/shm.dart';

/// Another process for `shm_test.dart`: opens the region named by the first
/// argument, resolves the frame on each line of stdin, and prints the payload.
void main(List<String> args) {
  final router = BlobRouter()..register(ShmBackend.open(args.single));
  while (true) {
    final line = stdin.readLineSync();
    if (line == null) return;
    final delta = (IpcMessage.decodeJson(line) as IpcMessageDelta).value;
    final bytes = router.resolve((delta.ops.single as DeltaOpCellSet).payload);
    stdout.writeln(bytes == null ? 'none' : base64.encode(bytes));
  }
}
