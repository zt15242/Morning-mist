part of 'mail_investigation_files_io.dart';

// NT accepts one UTF-16 component relative to an already opened directory.
// Keep the directory handle until its child is open. Reopening a checked
// absolute path would allow a junction swap to redirect an investigation.
final class _UnicodeString extends Struct {
  @Uint16()
  external int length;
  @Uint16()
  external int maximumLength;
  external Pointer<Utf16> buffer;
}

final class _ObjectAttributes extends Struct {
  @Uint32()
  external int length;
  external Pointer<Void> root;
  external Pointer<_UnicodeString> name;
  @Uint32()
  external int attributes;
  external Pointer<Void> securityDescriptor;
  external Pointer<Void> securityQoS;
}

typedef _Handle = Pointer<Void>;

final class _WindowsFiles implements InvestigationFiles {
  static InvestigationFiles? load() {
    if (!const {Abi.windowsX64, Abi.windowsArm64}.contains(Abi.current())) {
      return null;
    }
    try {
      return _WindowsFiles();
    } on ArgumentError {
      return null;
    }
  }

  static final _kernel = DynamicLibrary.open('kernel32.dll');
  final _driveType = _kernel
      .lookupFunction<
        Uint32 Function(Pointer<Utf16>),
        int Function(Pointer<Utf16>)
      >('GetDriveTypeW');
  final _open = DynamicLibrary.open('ntdll.dll')
      .lookupFunction<
        Int32 Function(
          Pointer<_Handle>,
          Uint32,
          Pointer<_ObjectAttributes>,
          Pointer<IntPtr>,
          Uint32,
          Uint32,
        ),
        int Function(
          Pointer<_Handle>,
          int,
          Pointer<_ObjectAttributes>,
          Pointer<IntPtr>,
          int,
          int,
        )
      >('NtOpenFile');
  final _close = _kernel
      .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
        'CloseHandle',
      );
  final _info = _kernel
      .lookupFunction<
        Int32 Function(_Handle, Pointer<Uint32>),
        int Function(_Handle, Pointer<Uint32>)
      >('GetFileInformationByHandle');
  final _list = _kernel
      .lookupFunction<
        Int32 Function(_Handle, Int32, Pointer<Uint8>, Uint32),
        int Function(_Handle, int, Pointer<Uint8>, int)
      >('GetFileInformationByHandleEx');
  final _read = _kernel
      .lookupFunction<
        Int32 Function(
          _Handle,
          Pointer<Uint8>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Void>,
        ),
        int Function(
          _Handle,
          Pointer<Uint8>,
          int,
          Pointer<Uint32>,
          Pointer<Void>,
        )
      >('ReadFile');

  static const _directory = 0x10;
  static const _reparsePoint = 0x400;
  static const _openReparsePoint = 0x00200000;
  static const _syncNonAlert = 0x20;
  static const _synchronizeAndReadAttributes = 0x00100080;
  static final _drive = RegExp(r'^[a-zA-Z]:\\');
  static final _unsafe = RegExp(r'[\x00-\x1f\\/:*?"<>|]|[. ]$');
  static final _device = RegExp(
    r'^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)',
    caseSensitive: false,
  );

  T? _withHandle<T>(
    String root,
    List<String> relative, {
    required bool directory,
    bool list = false,
    required T? Function(Arena, _Handle, Pointer<Uint32>) use,
  }) {
    final path = root.replaceAll('/', r'\');
    if (!_drive.hasMatch(path) || path.length <= 3 || path.length > 4096) {
      return null;
    }
    final parts = [...path.substring(3).split(r'\'), ...relative];
    if (parts.any(
      (s) =>
          s.isEmpty ||
          s.length > 255 ||
          _unsafe.hasMatch(s) ||
          _device.hasMatch(s),
    )) {
      return null;
    }
    return using((arena) {
      final drive = path.substring(0, 3);
      final type = _driveType(drive.toNativeUtf16(allocator: arena));
      if (type != 2 && type != 3) return null; // Local removable or fixed disk.
      final name = arena<_UnicodeString>();
      final attrs = arena<_ObjectAttributes>();
      attrs.ref
        ..length = sizeOf<_ObjectAttributes>()
        ..name = name
        ..attributes =
            0x40 // OBJ_CASE_INSENSITIVE
        ..securityDescriptor = nullptr
        ..securityQoS = nullptr;
      final result = arena<_Handle>();
      final status = arena<IntPtr>(2); // IO_STATUS_BLOCK
      final info = arena<Uint32>(13); // BY_HANDLE_FILE_INFORMATION
      _Handle handle = nullptr;
      try {
        for (var i = -1; i < parts.length; ++i) {
          final component = i < 0 ? r'\??\' + drive : parts[i];
          final last = i == parts.length - 1;
          final isDir = !last || directory;
          name.ref
            ..length = component.length * 2
            ..maximumLength = component.length * 2 + 2
            ..buffer = component.toNativeUtf16(allocator: arena);
          attrs.ref.root = handle;
          // FILE_TRAVERSE on parents. Only request FILE_LIST_DIRECTORY or
          // FILE_READ_DATA on the leaf. Never request write or execute access.
          final access =
              _synchronizeAndReadAttributes |
              (last && (list || !directory) ? 1 : 0x20);
          final options =
              _openReparsePoint |
              _syncNonAlert |
              (isDir
                  ? 1
                  : 0x40); // FILE_DIRECTORY_FILE / FILE_NON_DIRECTORY_FILE
          if (_open(result, access, attrs, status, 7, options) != 0) {
            return null;
          }
          if (handle != nullptr) _close(handle);
          handle = result.value;
          if (_info(handle, info) == 0 ||
              info[0] & _reparsePoint != 0 ||
              (info[0] & _directory != 0) != isDir) {
            return null;
          }
        }
        return use(arena, handle, info);
      } finally {
        if (handle != nullptr) _close(handle);
      }
    });
  }

  @override
  bool available(String path) =>
      _withHandle(path, const [], directory: true, use: (_, _, _) => true) ??
      false;

  @override
  String? read(String root, List<String> relative, int limit) => _withHandle(
    root,
    relative,
    directory: false,
    use: (arena, handle, info) {
      final size = info[9]; // nFileSizeLow
      if (info[8] != 0 || size == 0 || size > limit || info[10] != 1) {
        return null;
      }
      final bytes = arena<Uint8>(size + 1);
      final count = arena<Uint32>();
      if (_read(handle, bytes, size + 1, count, nullptr) == 0 ||
          count.value != size) {
        return null;
      }
      final data = bytes.asTypedList(size);
      if (data.contains(0)) return null;
      try {
        return utf8.decode(data);
      } on FormatException {
        return null;
      }
    },
  );

  @override
  List<String> skillFolders(String root, List<String> folder) =>
      _withHandle(
        root,
        folder,
        directory: true,
        list: true,
        use: (arena, handle, _) {
          const capacity = 16384;
          final buffer = arena<Uint8>(capacity);
          final data = ByteData.sublistView(buffer.asTypedList(capacity));
          final names = <String>[];
          var remaining = 256;
          // FileFullDirectoryInfo continues from the previous batch on this handle.
          while (remaining > 0 && _list(handle, 14, buffer, capacity) != 0) {
            var offset = 0;
            while (remaining-- > 0 && offset <= capacity - 68) {
              final next = data.getUint32(offset, Endian.little);
              final flags = data.getUint32(offset + 56, Endian.little);
              final length = data.getUint32(offset + 60, Endian.little);
              if (length.isOdd || length > capacity - offset - 68) {
                return const <String>[];
              }
              if (flags & (_directory | _reparsePoint) == _directory) {
                final units = (buffer + offset + 68).cast<Uint16>().asTypedList(
                  length ~/ 2,
                );
                final name = String.fromCharCodes(units);
                if (!name.startsWith('.')) names.add(name);
              }
              if (next == 0) break;
              if (next < 68 + length ||
                  next % 8 != 0 ||
                  next > capacity - offset - 68) {
                return const <String>[];
              }
              offset += next;
            }
          }
          return names..sort();
        },
      ) ??
      const [];
}
