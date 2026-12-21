import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

part 'mail_investigation_files_windows.dart';

abstract interface class InvestigationFiles {
  static final InvestigationFiles? instance = Platform.isWindows
      ? _WindowsFiles.load()
      : _PosixFiles.load();

  bool available(String path);
  List<String> skillFolders(String root, List<String> folder);
  String? read(String root, List<String> relative, int limit);
}

/// Never check a path and then open it by name. An editor may have replaced
/// any component with a link between those operations. Walk from / using
/// directory descriptors and O_NOFOLLOW, then stat and read the *same* fd.
/// Dart's File.open follows links and FileStat doesn't report the link count.
/// Fail closed on ABIs for which the native stat layout isn't known.
final class _PosixFiles implements InvestigationFiles {
  static InvestigationFiles? load() {
    if (!const {
      Abi.macosArm64,
      Abi.macosX64,
      Abi.linuxArm64,
      Abi.linuxX64,
    }.contains(Abi.current())) {
      return null;
    }
    try {
      return _PosixFiles._();
    } on ArgumentError {
      return null;
    }
  }

  static final _libc = DynamicLibrary.process();
  static final _mac = Platform.isMacOS;
  static final _legacyMac = Abi.current() == Abi.macosX64;
  _PosixFiles._();

  final _alloc = _libc
      .lookupFunction<
        Pointer<Uint8> Function(IntPtr),
        Pointer<Uint8> Function(int)
      >('malloc');
  final _free = _libc
      .lookupFunction<
        Void Function(Pointer<Uint8>),
        void Function(Pointer<Uint8>)
      >('free');
  final _openAt = _libc
      .lookupFunction<
        Int32 Function(Int32, Pointer<Uint8>, Int32),
        int Function(int, Pointer<Uint8>, int)
      >('openat');
  final _close = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>(
    'close',
  );
  final _stat = _libc
      .lookupFunction<
        Int32 Function(Int32, Pointer<Uint8>),
        int Function(int, Pointer<Uint8>)
      >(_legacyMac ? r'fstat$INODE64' : 'fstat');
  final _read = _libc
      .lookupFunction<
        IntPtr Function(Int32, Pointer<Uint8>, IntPtr),
        int Function(int, Pointer<Uint8>, int)
      >('read');
  final _dir = _libc
      .lookupFunction<
        Pointer<Void> Function(Int32),
        Pointer<Void> Function(int)
      >('fdopendir');
  final _next = _libc
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>),
        Pointer<Uint8> Function(Pointer<Void>)
      >(_legacyMac ? r'readdir$INODE64' : 'readdir');
  final _end = _libc
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('closedir');

  // O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, and O_DIRECTORY.
  // Linux arm64 uses the ARM (not x86) O_NOFOLLOW and O_DIRECTORY.
  static final _armLinux = Abi.current() == Abi.linuxArm64;
  static final _flags = _mac
      ? 0x01000104
      : _armLinux
      ? 0x00088800
      : 0x000a0800;
  static final _directory = _mac
      ? 0x00100000
      : _armLinux
      ? 0x00004000
      : 0x00010000;

  int _open(String root, List<String> relative, {required bool directory}) {
    if (!p.isAbsolute(root) ||
        root == '/' ||
        p.normalize(root) != root ||
        root.length > 4096 ||
        root.contains('\x00') ||
        relative.any(
          (s) =>
              s.isEmpty ||
              s == '.' ||
              s == '..' ||
              s.contains('/') ||
              s.contains('\\') ||
              s.contains('\x00'),
        )) {
      return -1;
    }
    final parts = [...p.split(root), ...relative];
    // Darwin's system temp paths normally use these two system aliases.
    if (_mac && (parts[1] == 'var' || parts[1] == 'tmp')) {
      parts.insert(1, 'private');
    }
    final name = _alloc(256);
    if (name == nullptr) return -1;
    var fd = _mac ? -2 : -100; // AT_FDCWD; the first component is always /.
    try {
      for (var i = 0; i < parts.length; i++) {
        final bytes = utf8.encode(parts[i]);
        if (bytes.length > 255) return -1;
        name.asTypedList(256).setAll(0, bytes);
        name[bytes.length] = 0;
        final next = _openAt(
          fd,
          name,
          _flags | (directory || i < parts.length - 1 ? _directory : 0),
        );
        if (fd >= 0) _close(fd);
        fd = next;
        if (fd < 0) return -1;
      }
      final result = fd;
      fd = -1;
      return result;
    } finally {
      if (fd >= 0) _close(fd);
      _free(name);
    }
  }

  @override
  bool available(String path) {
    final fd = _open(path, const [], directory: true);
    if (fd < 0) return false;
    _close(fd);
    return true;
  }

  /// Bounded, non-recursive name listing for the two skills directories only.
  @override
  List<String> skillFolders(String root, List<String> folder) {
    final fd = _open(root, folder, directory: true);
    if (fd < 0) return const [];
    final dir = _dir(fd);
    if (dir == nullptr) {
      _close(fd);
      return const [];
    }
    final names = <String>[];
    try {
      for (var i = 0; i < 256; i++) {
        final entry = _next(dir);
        if (entry == nullptr) break;
        // dirent64: d_reclen at offset 16, then d_type (Darwin also has
        // d_namlen), followed by the nul-terminated name.
        final length = entry
            .asTypedList(18)
            .buffer
            .asByteData()
            .getUint16(16, Endian.host);
        final start = _mac ? 21 : 19;
        if (length <= start) continue;
        final bytes = entry.asTypedList(length);
        final end = bytes.indexOf(0, start);
        if (end <= start || bytes[start] == 46) continue;
        try {
          names.add(utf8.decode(bytes.sublist(start, end)));
        } on FormatException {
          continue;
        }
      }
    } finally {
      _end(dir); // closedir owns the fd after fdopendir succeeds.
    }
    return names..sort();
  }

  @override
  String? read(String root, List<String> relative, int limit) {
    final fd = _open(root, relative, directory: false);
    if (fd < 0) return null;
    final buffer = _alloc(limit + 512);
    try {
      if (buffer == nullptr || _stat(fd, buffer) != 0) return null;
      // Darwin stat64 and glibc/musl stat on LP64. Reject non-regular,
      // multiply linked and executable files before reading any contents.
      final data = ByteData.sublistView(buffer.asTypedList(512));
      final x64 = Abi.current() == Abi.linuxX64;
      final mode = _mac
          ? data.getUint16(4, Endian.host)
          : data.getUint32(x64 ? 24 : 16, Endian.host);
      final links = _mac
          ? data.getUint16(6, Endian.host)
          : x64
          ? data.getUint64(16, Endian.host)
          : data.getUint32(20, Endian.host);
      final size = data.getInt64(_mac ? 96 : 48, Endian.host);
      if (mode & 0xf000 != 0x8000 ||
          mode & 0x49 != 0 ||
          links != 1 ||
          size <= 0 ||
          size > limit) {
        return null;
      }
      if (_read(fd, buffer, size + 1) != size) return null;
      final bytes = buffer.asTypedList(size);
      if (bytes.contains(0)) return null;
      return utf8.decode(bytes);
    } on FormatException {
      return null;
    } finally {
      _close(fd);
      if (buffer != nullptr) _free(buffer);
    }
  }
}
