/// The shared-memory blob path between processes (`#lzdartshm`).
///
/// Separate from `package:lazily/ipc.dart`, because it needs `dart:ffi` and so
/// cannot be compiled for a browser.
library lazily.shm;

export 'src/shm_backend.dart';
export 'src/shm_blob_buffer.dart';
