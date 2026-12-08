module urt.file.types;

import urt.time : SysTime;

enum FileResult
{
    Success,
    Failure,
    AccessDenied,
    AlreadyExists,
    DiskFull,
    NotFound,
    NoData
}

enum FileOpenMode
{
    Write,
    ReadWrite,
    ReadExisting,
    ReadWriteExisting,
    WriteTruncate,
    ReadWriteTruncate,
    WriteAppend,
    ReadWriteAppend
}

enum FileOpenFlags
{
    None            = 0,
    NoBuffering     = (1 << 1), // The file or device is being opened with no system caching for data reads and writes.
    RandomAccess    = (1 << 2), // Access is intended to be random. The system can use this as a hint to optimize file caching. Mutually exclusive with `SequentialScan`.
    Sequential      = (1 << 3), // Access is intended to be sequential from beginning to end. The system can use this as a hint to optimize file caching. Mutually exclusive with `RandomAccess`.
}

enum FileAttributeFlag
{
    None            = 0,
    Directory       = (1 << 0),
    Hidden          = (1 << 1),
    ReadOnly        = (1 << 2),
    Symlink         = (1 << 3),
}

struct FileAttributes
{
    FileAttributeFlag attributes;
    ulong size;

    SysTime createTime;
    SysTime accessTime;
    SysTime writeTime;
}

// One entry from a Directory walk. `name` points at storage owned by the
// Directory, so it lives only until the next read or the close.
struct DirEntry
{
    const(char)[] name;
    ulong size;
    FileAttributeFlag attributes;

    bool is_directory() const pure nothrow @nogc
        => (attributes & FileAttributeFlag.Directory) != 0;
    bool is_symlink() const pure nothrow @nogc
        => (attributes & FileAttributeFlag.Symlink) != 0;
}

version (FreeRTOS)
{
    version (FreeStanding)
    {
        version (UseLittleFS) version = EmbeddedFileWorker;
        else version (UseSpiffs) version = EmbeddedFileWorker;
        else version (UseTuyaUF) version = EmbeddedFileWorker;
    }
}
version (EmbeddedFileWorker) package(urt) enum EmbeddedFileWorkerSupported = true;
else package(urt) enum EmbeddedFileWorkerSupported = false;
