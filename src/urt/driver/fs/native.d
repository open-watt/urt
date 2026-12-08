module urt.driver.fs.native;

version (Windows) version = NativeFilesystem;
else version (Posix) version = NativeFilesystem;
version (NativeFilesystem):

import urt.file : DirEntry, FileAttributes, FileAttributeFlag,
    FileOpenFlags, FileOpenMode, FileQueueSupported;
import urt.mem;
import urt.platform;
import urt.result;
import urt.string.uni;
import urt.time;

version(Windows)
{
    import urt.internal.sys.windows.winbase;
    import urt.internal.sys.windows;
    import urt.internal.sys.windows.windef : MAX_PATH;
    import urt.internal.sys.windows.winnt;
    import urt.string : twstringz;

    // TODO: remove this when LDC/GDC are up to date...
    version (DigitalMars) {} else {
        extern(Windows) DWORD GetFinalPathNameByHandleW(HANDLE hFile, LPWSTR lpszFilePath, DWORD cchFilePath, DWORD dwFlags) nothrow @nogc;
        enum FILE_NAME_OPENED = 8;
    }
}
else version (Posix)
{
    import urt.internal.sys.posix;
    import urt.internal.stdc.errno;
    import urt.mem.temp : tconcat;
    import urt.string : tstringz;

    enum SEEK_SET = 0;
    enum SEEK_CUR = 1;
    enum SEEK_END = 2;

    enum POSIX_FADV_NORMAL = 0;
    enum POSIX_FADV_RANDOM = 1;
    enum POSIX_FADV_SEQUENTIAL = 2;
    extern(C) int posix_fadvise(int fd, off_t offset, off_t len, int advice) nothrow @nogc;
    extern(C) int rename(scope const char*, scope const char*) nothrow @nogc;
}

nothrow @nogc:

static if (FileQueueSupported)
{
    import urt.atomic : MemoryOrder, atomicExchange, atomicLoad, atomicStore;
    import urt.file : FileAdmission, FileBackend, FileBackendCall, FileBackendOps, FileCallbackContext, FileHandle,
        FileOperation, FileOperationState, FileRequest, FileRequestKind, DirectoryHandle, file_backends, file_mounts,
        file_result, FileResult;
    import urt.sync.semaphore : Semaphore;
    import urt.sync.spsc : SPSCRing;
    import urt.thread : Thread, ThreadId, current_thread_id, thread_join, thread_spawn;

    bool register_native_filesystem()
        => file_backends.register("native", _worker.backend());
}

struct File
{
    version (Windows)
        void* handle = INVALID_HANDLE_VALUE;
    else version (Posix)
        int fd = -1;
}

struct Directory
{
    version (Windows)
    {
        void* handle = INVALID_HANDLE_VALUE;
        WIN32_FIND_DATAW find_data = void;
        bool pending;   // find_data holds the entry FindFirstFileW already produced
        char[MAX_PATH * 3] name_buffer = void;
    }
    else version (Posix)
        DIR* dir;
}

package(urt):

bool file_exists(const(char)[] path)
{
    version (Windows)
    {
        DWORD attr = GetFileAttributesW(path.twstringz);
        return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
    }
    else version (Posix)
    {
        stat_t st;
        return stat(path.tstringz, &st) == 0 && S_ISREG(st.st_mode);
    }
}

Result delete_file(const(char)[] path)
{
    version (Windows)
    {
        if (!DeleteFileW(path.twstringz))
            return getlasterror_result();
    }
    else version (Posix)
    {
        if (unlink(path.tstringz) == -1)
            return errno_result();
    }

    return Result.success;
}

Result rename_file(const(char)[] oldPath, const(char)[] newPath)
{
    version (Windows)
    {
        if (!MoveFileW(oldPath.twstringz, newPath.twstringz))
            return getlasterror_result();
    }
    else version (Posix)
    {
        if (rename(oldPath.tstringz, newPath.tstringz) != 0)
            return errno_result();
    }

    return Result.success;
}

version (Windows)
Result copy_file(const(char)[] oldPath, const(char)[] newPath, bool overwriteExisting = false)
{
    if (!CopyFileW(oldPath.twstringz, newPath.twstringz, !overwriteExisting))
        return getlasterror_result();
    return Result.success;
}

Result get_path(ref const File file, ref char[] buffer)
{
    version (Windows)
    {
        // TODO: waiting for the associated WINAPI functions to be merged into druntime...

        wchar[MAX_PATH] tmp = void;
        DWORD dwPathLen = tmp.length - 1;
        DWORD result = GetFinalPathNameByHandleW(cast(HANDLE)file.handle, tmp.ptr, dwPathLen, FILE_NAME_OPENED);
        if (result == 0 || result > dwPathLen)
            return getlasterror_result();

        size_t pathLen = tmp[0..result].uni_convert(buffer);
        if (!pathLen)
            return InternalResult.buffer_too_small;
        if (buffer.length >= 4 && buffer[0..4] == `\\?\`)
            buffer = buffer[4..pathLen];
        else
            buffer = buffer[0..pathLen];
    }
    else version (Darwin)
    {
        import urt.mem : strlen;

        char[PATH_MAX] src = void;
        int r = fcntl(file.fd, F_GETPATH, src.ptr);
        if (r == -1)
            return errno_result();
        size_t l = strlen(src.ptr);
        if (l > buffer.length)
            return InternalResult.buffer_too_small;
        buffer[0..l] = src[0..l];
        buffer = buffer[0..l];
    }
    else version (Posix)
    {
        ptrdiff_t r = readlink(tconcat("/proc/self/fd/", file.fd, '\0').ptr, buffer.ptr, buffer.length);
        if (r == -1)
            return errno_result();
        if (r == buffer.length)
        {
            // TODO: if r == buffer.length, truncation MAY have occurred, but also maybe not...
            //       is there any way to fix this? for now, we'll just assume it did and return an error
            return InternalResult.buffer_too_small;
        }
        buffer = buffer[0..r];
    }
    return Result.success;
}

Result get_file_attributes(const(char)[] path, out FileAttributes outAttributes)
{
    version (Windows)
    {
        WIN32_FILE_ATTRIBUTE_DATA attrData = void;
        if (!GetFileAttributesExW(path.twstringz, GET_FILEEX_INFO_LEVELS.GetFileExInfoStandard, &attrData))
            return getlasterror_result();

        outAttributes.attributes = FileAttributeFlag.None;
        if ((attrData.dwFileAttributes & FILE_ATTRIBUTE_HIDDEN) == FILE_ATTRIBUTE_HIDDEN)
            outAttributes.attributes |= FileAttributeFlag.Hidden;
        if ((attrData.dwFileAttributes & FILE_ATTRIBUTE_READONLY) == FILE_ATTRIBUTE_READONLY)
            outAttributes.attributes |= FileAttributeFlag.ReadOnly;
        if ((attrData.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == FILE_ATTRIBUTE_DIRECTORY)
        {
            outAttributes.attributes |= FileAttributeFlag.Directory;
            outAttributes.size = 0;
        }
        else
            outAttributes.size = cast(ulong)attrData.nFileSizeHigh << 32 | attrData.nFileSizeLow;

        outAttributes.createTime = SysTime(cast(ulong)attrData.ftCreationTime.dwHighDateTime << 32 | attrData.ftCreationTime.dwLowDateTime);
        outAttributes.accessTime = SysTime(cast(ulong)attrData.ftLastAccessTime.dwHighDateTime << 32 | attrData.ftLastAccessTime.dwLowDateTime);
        outAttributes.writeTime = SysTime(cast(ulong)attrData.ftLastWriteTime.dwHighDateTime << 32 | attrData.ftLastWriteTime.dwLowDateTime);
    }
    else version (Posix)
    {
        stat_t st;
        if (stat(path.tstringz, &st) != 0)
            return errno_result();

        outAttributes.attributes = FileAttributeFlag.None;
        if (S_ISDIR(st.st_mode))
        {
            outAttributes.attributes |= FileAttributeFlag.Directory;
            outAttributes.size = 0;
        }
        else
            outAttributes.size = st.st_size;

        // st_ctim is inode-change time; POSIX has no creation time, this is the nearest thing
        outAttributes.createTime = from_unix_time_ns(st.st_ctim.tv_sec * 1_000_000_000UL + st.st_ctim.tv_nsec);
        outAttributes.accessTime = from_unix_time_ns(st.st_atim.tv_sec * 1_000_000_000UL + st.st_atim.tv_nsec);
        outAttributes.writeTime = from_unix_time_ns(st.st_mtim.tv_sec * 1_000_000_000UL + st.st_mtim.tv_nsec);
    }

    return Result.success;
}

Result get_attributes(ref const File file, out FileAttributes outAttributes)
{
    version (Windows)
    {
        // TODO: waiting for the associated WINAPI functions to be merged into druntime...
/+
        FILE_BASIC_INFO basicInfo = void;
        FILE_STANDARD_INFO standardInfo = void;
        if (!GetFileInformationByHandleEx(cast(HANDLE)file.handle, FILE_INFO_BY_HANDLE_CLASS.FileBasicInfo, &basicInfo, FILE_BASIC_INFO.sizeof))
            return getlasterror_result();
        if (!GetFileInformationByHandleEx(cast(HANDLE)file.handle, FILE_INFO_BY_HANDLE_CLASS.FileStandardInfo, &standardInfo, FILE_STANDARD_INFO.sizeof))
            return getlasterror_result();

        outAttributes.attributes = FileAttributeFlag.None;
        if ((basicInfo.FileAttributes & FILE_ATTRIBUTE_HIDDEN) == FILE_ATTRIBUTE_HIDDEN)
            outAttributes.attributes |= FileAttributeFlag.Hidden;
        if ((basicInfo.FileAttributes & FILE_ATTRIBUTE_READONLY) == FILE_ATTRIBUTE_READONLY)
            outAttributes.attributes |= FileAttributeFlag.ReadOnly;
        if (standardInfo.Directory == TRUE)
        {
            outAttributes.attributes |= FileAttributeFlag.Directory;
            outAttributes.size = 0;
        }
        else
            outAttributes.size = standardInfo.EndOfFile.QuadPart;

        outAttributes.createTime = SysTime(basicInfo.CreationTime.QuadPart);
        outAttributes.accessTime = SysTime(basicInfo.LastAccessTime.QuadPart);
        outAttributes.writeTime = SysTime(basicInfo.LastWriteTime.QuadPart);

        return Result.success;
+/
    }
    else version (Posix)
    {
        // TODO
        assert(false);
    }

    return InternalResult.unsupported;
}

Result create_directory(const(char)[] path)
{
    Result r;
    version (Windows)
    {
        if (CreateDirectoryW(path.twstringz, null))
            return Result.success;
        r = getlasterror_result();
    }
    else version (Posix)
    {
        if (!urt.internal.sys.posix.mkdir(tconcat(path, "\0").ptr, 493 /* 0755 */) != 0)
            return Result.success;
        r = errno_result();
    }

    if (r == InternalResult.already_exists)
        return Result.success;
    return r;
}

Result remove_directory(const(char)[] path)
{
    version (Windows)
    {
        if (!RemoveDirectoryW(path.twstringz))
            return getlasterror_result();
    }
    else version (Posix)
    {
        if (urt.internal.sys.posix.rmdir(tconcat(path, "\0").ptr) != 0)
            return errno_result();
    }

    return Result.success;
}

Result sync_directory(const(char)[] path)
{
    version (Windows)
    {
        HANDLE h = CreateFileW(path.twstringz, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
        if (h == INVALID_HANDLE_VALUE)
            return getlasterror_result();
        Result r = FlushFileBuffers(h) ? Result.success : getlasterror_result();
        CloseHandle(h);
        return r;
    }
    else version (Posix)
    {
        int fd = urt.internal.sys.posix.open(path.tstringz, O_RDONLY | O_CLOEXEC);
        if (fd < 0)
            return errno_result();
        Result r = fsync(fd) == 0 ? Result.success : errno_result();
        urt.internal.sys.posix.close(fd);
        return r;
    }
}

Result open_for_create(ref Directory dir, const(char)[] path)
    => open(dir, path);

Result open(ref Directory dir, const(char)[] path)
{
    version (Windows)
    {
        import urt.mem.temp : tconcat;

        // FindFirstFileW enumerates a wildcard, not a directory, and it
        // produces the first entry up front rather than on the first read.
        const(char)[] pattern = tconcat(path, path.length && path[$-1] != '\\' && path[$-1] != '/' ? "\\*" : "*");
        dir.handle = FindFirstFileW(pattern.twstringz, &dir.find_data);
        if (dir.handle == INVALID_HANDLE_VALUE)
            return getlasterror_result();
        dir.pending = true;
    }
    else version (Posix)
    {
        dir.dir = opendir(path.tstringz);
        if (dir.dir is null)
            return errno_result();
    }

    return Result.success;
}

Result read(ref Directory dir, out DirEntry entry, out bool at_end)
{
    at_end = true;
    version (Windows)
    {
        if (dir.handle == INVALID_HANDLE_VALUE)
            return InternalResult.invalid_parameter;
        for (;;)
        {
            if (!dir.pending && !FindNextFileW(cast(HANDLE)dir.handle, &dir.find_data))
            {
                auto result = getlasterror_result();
                return result.system_code == ERROR_NO_MORE_FILES ? Result.success : result;
            }
            dir.pending = false;

            size_t wlen = 0;
            while (wlen < dir.find_data.cFileName.length && dir.find_data.cFileName[wlen] != 0)
                ++wlen;
            char[] name = dir.name_buffer[];
            size_t len = dir.find_data.cFileName[0 .. wlen].uni_convert(name);
            if (len == 0)
                continue;
            name = dir.name_buffer[0 .. len];
            if (name == "." || name == "..")
                continue;

            entry.name = name;
            entry.size = (cast(ulong)dir.find_data.nFileSizeHigh << 32) | dir.find_data.nFileSizeLow;
            if (dir.find_data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
                entry.attributes |= FileAttributeFlag.Directory;
            if (dir.find_data.dwFileAttributes & FILE_ATTRIBUTE_HIDDEN)
                entry.attributes |= FileAttributeFlag.Hidden;
            if (dir.find_data.dwFileAttributes & FILE_ATTRIBUTE_READONLY)
                entry.attributes |= FileAttributeFlag.ReadOnly;
            if (dir.find_data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
                entry.attributes |= FileAttributeFlag.Symlink;
            at_end = false;
            return Result.success;
        }
    }
    else version (Posix)
    {
        import urt.internal.stdc.errno : errno;
        import urt.mem : strlen;

        if (dir.dir is null)
            return InternalResult.invalid_parameter;
        for (;;)
        {
            errno = 0;
            dirent* e = readdir(dir.dir);
            if (e is null)
                return errno_result();

            const(char)[] name = e.d_name.ptr[0 .. strlen(e.d_name.ptr)];
            if (name == "." || name == "..")
                continue;

            // d_type is not filled in by every filesystem, so the stat below settles
            // both the size and the kind. It must not follow, or a link to a directory
            // is indistinguishable from the directory itself.
            stat_t st;
            if (fstatat(dirfd(dir.dir), e.d_name.ptr, &st, AT_SYMLINK_NOFOLLOW) == 0)
            {
                if (S_ISLNK(st.st_mode))
                {
                    entry.attributes |= FileAttributeFlag.Symlink;
                    // the kind and size reported stay those of the target, as before
                    stat_t target;
                    if (fstatat(dirfd(dir.dir), e.d_name.ptr, &target, 0) == 0)
                        st = target;
                }
                entry.size = st.st_size;
                if (S_ISDIR(st.st_mode))
                    entry.attributes |= FileAttributeFlag.Directory;
            }
            else if (e.d_type == DT_DIR)
                entry.attributes |= FileAttributeFlag.Directory;
            else if (e.d_type == DT_LNK)
                entry.attributes |= FileAttributeFlag.Symlink;

            if (name.length && name[0] == '.')
                entry.attributes |= FileAttributeFlag.Hidden;
            entry.name = name;
            at_end = false;
            return Result.success;
        }
    }
}

void close(ref Directory dir)
{
    version (Windows)
    {
        if (dir.handle == INVALID_HANDLE_VALUE)
            return;
        FindClose(cast(HANDLE)dir.handle);
        dir.handle = INVALID_HANDLE_VALUE;
        dir.pending = false;
    }
    else version (Posix)
    {
        if (dir.dir is null)
            return;
        closedir(dir.dir);
        dir.dir = null;
    }
}

bool is_open(ref const Directory dir)
{
    version (Windows)
        return dir.handle != INVALID_HANDLE_VALUE;
    else version (Posix)
        return dir.dir !is null;
}

Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags openFlags = FileOpenFlags.None)
{
    version (Windows)
    {
        assert(file.handle == INVALID_HANDLE_VALUE);

        uint dwDesiredAccess = 0;
        uint dwShareMode = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
        uint dwCreationDisposition = 0;

        switch (mode)
        {
            case FileOpenMode.Write:
                dwDesiredAccess = GENERIC_WRITE;
                dwCreationDisposition = OPEN_ALWAYS;
                break;
            case FileOpenMode.ReadWrite:
                dwDesiredAccess = GENERIC_READ | GENERIC_WRITE;
                dwCreationDisposition = OPEN_ALWAYS;
                break;
            case FileOpenMode.ReadExisting:
                dwDesiredAccess = GENERIC_READ;
                dwCreationDisposition = OPEN_EXISTING;
                break;
            case FileOpenMode.ReadWriteExisting:
                dwDesiredAccess = GENERIC_READ | GENERIC_WRITE;
                dwCreationDisposition = OPEN_EXISTING;
                break;
            case FileOpenMode.WriteTruncate:
                dwDesiredAccess = GENERIC_WRITE;
                dwCreationDisposition = CREATE_ALWAYS;
                break;
            case FileOpenMode.ReadWriteTruncate:
                dwDesiredAccess = GENERIC_READ | GENERIC_WRITE;
                dwCreationDisposition = CREATE_ALWAYS;
                break;
            case FileOpenMode.WriteAppend:
                dwDesiredAccess = GENERIC_WRITE;
                dwCreationDisposition = OPEN_ALWAYS;
                break;
            case FileOpenMode.ReadWriteAppend:
                dwDesiredAccess = GENERIC_READ | GENERIC_WRITE;
                dwCreationDisposition = OPEN_ALWAYS;
                break;
            default:
                return InternalResult.invalid_parameter;
        }

        uint dwFlagsAndAttributes = FILE_ATTRIBUTE_NORMAL;
        if (openFlags & FileOpenFlags.NoBuffering)
            dwFlagsAndAttributes |= FILE_FLAG_NO_BUFFERING;
        if (openFlags & FileOpenFlags.RandomAccess)
            dwFlagsAndAttributes |= FILE_FLAG_RANDOM_ACCESS;
        else if (openFlags & FileOpenFlags.Sequential)
            dwFlagsAndAttributes |= FILE_FLAG_SEQUENTIAL_SCAN;

        file.handle = CreateFileW(path.twstringz, dwDesiredAccess, dwShareMode, null, dwCreationDisposition, dwFlagsAndAttributes, null);
        if (file.handle == INVALID_HANDLE_VALUE)
            return getlasterror_result();

        if (mode == FileOpenMode.WriteAppend || mode == FileOpenMode.ReadWriteAppend)
            SetFilePointer(file.handle, 0, null, FILE_END);
    }
    else version (Posix)
    {
        assert(file.fd == -1);

        int flags;
        switch (mode)
        {
            case FileOpenMode.Write:
                flags = O_WRONLY | O_CREAT;
                break;
            case FileOpenMode.ReadWrite:
                flags = O_RDWR | O_CREAT;
                break;
            case FileOpenMode.ReadExisting:
                flags = O_RDONLY;
                break;
            case FileOpenMode.ReadWriteExisting:
                flags = O_RDWR;
                break;
            case FileOpenMode.WriteTruncate:
                flags = O_WRONLY | O_CREAT | O_TRUNC;
                break;
            case FileOpenMode.ReadWriteTruncate:
                flags = O_RDWR | O_CREAT | O_TRUNC;
                break;
            case FileOpenMode.WriteAppend:
                flags = O_WRONLY | O_APPEND | O_CREAT;
                break;
            case FileOpenMode.ReadWriteAppend:
                flags = O_RDWR | O_APPEND | O_CREAT;
                break;
            default:
                return InternalResult.invalid_parameter;
        }

        flags |= O_CLOEXEC;

        version (Darwin) {} else {
            if (openFlags & FileOpenFlags.NoBuffering)
                flags |= O_DIRECT;
        }

        int fd = urt.internal.sys.posix.open(path.tstringz, flags, 0b110_110_110);
        if (fd < 0)
            return errno_result();
        file.fd = fd;

        version (Darwin) {
            if (openFlags & FileOpenFlags.NoBuffering)
                fcntl(fd, F_NOCACHE, 1);
        }

        int advice = POSIX_FADV_NORMAL;
        if (openFlags & FileOpenFlags.RandomAccess)
            advice = POSIX_FADV_RANDOM;
        else if (openFlags & FileOpenFlags.Sequential)
            advice = POSIX_FADV_SEQUENTIAL;
        if (advice != POSIX_FADV_NORMAL)
        {
            // Not checking the error case because the file should continue
            // to operate correctly even if this fails.
            posix_fadvise(fd, 0, 0, advice);
        }

        if (mode == FileOpenMode.WriteAppend || mode == FileOpenMode.ReadWriteAppend)
            lseek(file.fd, 0, SEEK_END);
    }

    return Result.success;
}

bool is_open(ref const File file)
{
    version (Windows)
        return file.handle != INVALID_HANDLE_VALUE;
    else version (Posix)
        return file.fd != -1;
}

void close(ref File file)
{
    version (Windows)
    {
        if (file.handle == INVALID_HANDLE_VALUE)
            return;
        CloseHandle(file.handle);
        file.handle = INVALID_HANDLE_VALUE;
    }
    else version (Posix)
    {
        if (file.fd == -1)
            return;
        urt.internal.sys.posix.close(file.fd);
        file.fd = -1;
    }
}

ulong get_size(ref const File file)
{
    ulong size;
    get_size(file, size);
    return size;
}

Result get_size(ref const File file, out ulong size)
{
    version (Windows)
    {
        LARGE_INTEGER fileSize;
        if (!GetFileSizeEx(cast(void*)file.handle, &fileSize))
            return getlasterror_result();
        size = fileSize.QuadPart;
        return Result.success;
    }
    else version (Posix)
    {
        stat_t fs;
        if (fstat(file.fd, &fs))
            return errno_result();
        size = fs.st_size;
        return Result.success;
    }
}

Result set_size(ref File file, ulong size)
{
    version (Windows)
    {
        ulong curPos = file.get_pos();
        scope(exit)
            file.set_pos(curPos);

        ulong curFileSize = file.get_size();
        if (size > curFileSize)
        {
            if (!file.set_pos(curFileSize))
                return getlasterror_result();

            // zero-fill
            char[4096] buf = void;
            ulong n = size - curFileSize;
            uint bufSize = buf.sizeof;
            if (bufSize > n)
                bufSize = cast(uint)n;
            buf[0..bufSize] = 0;

            while (n)
            {
                uint bytesToWrite = n >= buf.sizeof ? buf.sizeof : cast(uint)n;
                size_t bytesWritten;
                Result result = file.write(buf[0..bytesToWrite], bytesWritten);
                if (!result)
                    return result;
                n -= bytesWritten;
            }
        }
        else
        {
            if (!file.set_pos(size))
                return getlasterror_result();
            if (!SetEndOfFile(file.handle))
                return getlasterror_result();
        }
    }
    else version (Posix)
    {
        if (ftruncate(file.fd, size))
            return errno_result();
    }
    return Result.success;
}

ulong get_pos(ref const File file)
{
    ulong offset;
    return get_pos(file, offset).succeeded() ? offset : ulong.max;
}

Result get_pos(ref const File file, out ulong offset)
{
    version (Windows)
    {
        LARGE_INTEGER zero;
        LARGE_INTEGER position = void;
        if (!SetFilePointerEx(cast(HANDLE)file.handle, zero, &position, FILE_CURRENT))
            return getlasterror_result();
        offset = position.QuadPart;
    }
    else version (Posix)
    {
        auto position = lseek(file.fd, 0, SEEK_CUR);
        if (position < 0)
            return errno_result();
        offset = position;
    }
    return Result.success;
}

Result set_pos(ref File file, ulong offset)
{
    version (Windows)
    {
        LARGE_INTEGER liDistanceToMove = void;
        liDistanceToMove.QuadPart = offset;
        if (!SetFilePointerEx(file.handle, liDistanceToMove, null, FILE_BEGIN))
            return getlasterror_result();
    }
    else version (Posix)
    {
        off_t rc = lseek(file.fd, offset, SEEK_SET);
        if (rc < 0)
            return errno_result();
    }
    return Result.success;
}

Result read(ref File file, void[] buffer, out size_t bytesRead)
{
    version (Windows)
    {
        import urt.util : min;

        DWORD dwBytesRead;
        if (!ReadFile(file.handle, buffer.ptr, cast(uint)min(buffer.length, uint.max), &dwBytesRead, null))
        {
            DWORD lastError = GetLastError();
            return (lastError == ERROR_BROKEN_PIPE) ? Result.success : win32_result(lastError);
        }
        bytesRead = dwBytesRead;
    }
    else version (Posix)
    {
        ptrdiff_t n = urt.internal.sys.posix.read(file.fd, buffer.ptr, buffer.length);
        if (n < 0)
            return errno_result();
        bytesRead = n;
    }
    return Result.success;
}

Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytesRead)
{
    version (Windows)
    {
        if (buffer.length > DWORD.max)
            return InternalResult.invalid_parameter;

        OVERLAPPED o;
        o.Offset = cast(DWORD)offset;
        o.OffsetHigh = cast(DWORD)(offset >> 32);

        DWORD dwBytesRead;
        if (!ReadFile(file.handle, buffer.ptr, cast(DWORD)buffer.length, &dwBytesRead, &o))
        {
            Result error = getlasterror_result();
            if (error.system_code != ERROR_HANDLE_EOF)
                return error;
        }
        bytesRead = dwBytesRead;
    }
    else version (Posix)
    {
        ssize_t n = pread(file.fd, buffer.ptr, buffer.length, offset);
        if (n < 0)
            return errno_result();
        bytesRead = n;
    }
    return Result.success;
}

Result write(ref File file, const(void)[] data, out size_t bytesWritten)
{
    version (Windows)
    {
        DWORD dwBytesWritten;
        if (!WriteFile(file.handle, data.ptr, cast(uint)data.length, &dwBytesWritten, null))
            return getlasterror_result();
        bytesWritten = dwBytesWritten;
    }
    else version (Posix)
    {
        ptrdiff_t n = urt.internal.sys.posix.write(file.fd, data.ptr, data.length);
        if (n < 0)
            return errno_result();
        bytesWritten = n;
    }
    return Result.success;
}

Result write_at(ref File file, const(void)[] data, ulong offset, out size_t bytesWritten)
{
    version (Windows)
    {
        if (data.length > DWORD.max)
            return InternalResult.invalid_parameter;

        OVERLAPPED o;
        o.Offset = cast(DWORD)offset;
        o.OffsetHigh = cast(DWORD)(offset >> 32);

        DWORD dwBytesWritten;
        if (!WriteFile(file.handle, data.ptr, cast(DWORD)data.length, &dwBytesWritten, &o))
            return getlasterror_result();
        bytesWritten = dwBytesWritten;
    }
    else version (Posix)
    {
        ptrdiff_t n = pwrite(file.fd, data.ptr, data.length, offset);
        if (n < 0)
            return errno_result();
        bytesWritten = n;
    }
    return Result.success;
}

Result flush(ref File file)
{
    version (Windows)
    {
        if (!FlushFileBuffers(file.handle))
            return getlasterror_result();
    }
    else version (Posix)
    {
        if (fsync(file.fd))
            return errno_result();
    }
    return Result.success;
}

Result get_temp_filename(ref char[] buffer, const(char)[] dstDir, const(char)[] prefix)
{
    version (Windows)
    {
        import urt.mem : wcslen;

        wchar[MAX_PATH] dir = void;
        const(wchar)* dir_z;
        if (dstDir.length == 0)
        {
            DWORD dir_len = GetTempPathW(MAX_PATH, dir.ptr);
            if (dir_len == 0 || dir_len > MAX_PATH)
                return getlasterror_result();
            dir_z = dir.ptr;
        }
        else
            dir_z = dstDir.twstringz;

        wchar[MAX_PATH] tmp = void;
        if (!GetTempFileNameW(dir_z, prefix.twstringz, 0, tmp.ptr))
            return getlasterror_result();
        size_t resLen = tmp[0 .. wcslen(tmp.ptr)].uni_convert(buffer);
        if (resLen == 0)
        {
            DeleteFileW(tmp.ptr);
            return InternalResult.buffer_too_small;
        }
        buffer = buffer[0 .. resLen];
    }
    else version (Posix)
    {
        if (dstDir.length == 0)
            dstDir = "/tmp";
        // Construct a format string which will be the supplied dir with prefix and 8 generated random characters
        char[] fn = cast(char[])tconcat(dstDir, dstDir[$-1] != '/' ? "/" : "", prefix, "XXXXXX\0");
        File file;
        file.fd = mkstemp(fn.ptr);
        if (file.fd == -1)
            return errno_result();
        Result r = get_path(file, buffer);
        urt.internal.sys.posix.close(file.fd);
        return r;
    }
    return Result.success;
}


static if (FileQueueSupported)
{
    FileAdmission wait_for_file_call(FileBackendCall* call)
    {
        auto backend = file_backends.find("native");
        if (file_mounts.has_root() && backend.available())
        {
            auto admission = wait_for_native_callback(backend, call);
            if (admission != FileAdmission.unsupported && admission != FileAdmission.invalid)
                return admission;
        }

        // Legacy callers may run before runtime initialization.
        (*call)();
        return FileAdmission.accepted;
    }

private:

    // POSIX rename provides atomic namespace replacement on a supporting
    // filesystem when both paths are on that filesystem. Windows MoveFile does
    // not replace an existing destination.
    version (linux) enum FileRenameReplaces = true;
    else enum FileRenameReplaces = false;

    FileAdmission wait_for_native_callback(FileBackend backend, FileBackendCall* call)
    {
        Semaphore done;
        if (!done.init())
            return FileAdmission.unsupported;
        scope(exit) done.destroy();

        FileOperation operation;
        operation.user_data = &done;
        operation.callback = &notify_waiter;
        auto admission = backend.submit(operation, FileRequest.backend_call(call));
        if (admission != FileAdmission.accepted)
            return admission;

        done.wait();
        return admission;
    }

    bool notify_waiter(ref FileOperation operation, FileCallbackContext context)
    {
        (cast(Semaphore*)operation.user_data).signal();
        return false;
    }

    // One submitter owns this queue. Keep it at a stable address from start
    // through stop. Callbacks run on the worker and can signal a reactor or
    // fibre scheduler. They must not submit to or stop this queue.
    struct FileQueue
    {
    nothrow @nogc:
        @disable this(this);

        enum capacity = 7;

        FileBackend backend()
            => FileBackend(&this, &_backend_ops);

        bool start()
        {
            if (_worker)
                return true;
            if (!_wake.init())
                return false;
            _jobs.init();
            _owner = current_thread_id();
            atomicStore!(MemoryOrder.relaxed)(_stopping, false);
            _worker = thread_spawn(&run);
            if (!_worker)
                _wake.destroy();
            return _worker !is null;
        }

        // Drains accepted requests and joins the worker. Call during teardown,
        // outside of the reactor. A stopped queue can be restarted.
        void stop()
        {
            if (!_worker)
                return;
            assert(current_thread_id() == _owner);
            atomicStore!(MemoryOrder.release)(_stopping, true);
            _wake.signal();
            thread_join(_worker);
            _worker = null;
            _wake.destroy();
        }

        // No storage calls, memory allocations or wait for queue space.
        // The callback can be delivered before submit returns. From interrupt
        // context the callback return value is the scheduler wake indication.
        FileAdmission submit(ref FileOperation operation, FileRequest request)
        {
            if (!_worker || current_thread_id() != _owner ||
                request.kind() == FileRequestKind.invalid || !operation.callback ||
                operation.state() != FileOperationState.idle)
                return FileAdmission.invalid;

            if (request.kind() == FileRequestKind.format ||
                (request.kind() == FileRequestKind.replace && !FileRenameReplaces))
                return FileAdmission.unsupported;

            const reserved = _jobs.free_space() == 0;
            if (reserved && (request.kind() != FileRequestKind.backend_call ||
                atomicLoad!(MemoryOrder.acquire)(_reserved) != 0))
                return FileAdmission.busy;

            if (!operation.accept(request))
                return FileAdmission.invalid;

            if (reserved)
                atomicStore!(MemoryOrder.release)(_reserved, cast(size_t)&operation);
            else
            {
                *_jobs.reserve() = cast(size_t)&operation;
                _jobs.commit();
            }
            _wake.signal();
            return FileAdmission.accepted;
        }

    private:
        static immutable FileBackendOps _backend_ops =
            FileBackendOps(&submit_backend, &start_backend, &stop_backend, FileRenameReplaces);

        static FileAdmission submit_backend(void* context, ref FileOperation operation, FileRequest request)
            => (cast(FileQueue*)context).submit(operation, request);

        static bool start_backend(void* context)
            => (cast(FileQueue*)context).start();

        static void stop_backend(void* context)
        {
            (cast(FileQueue*)context).stop();
        }


        Thread _worker;
        ThreadId _owner;
        shared bool _stopping;
        // The submitter can issue one blocking request even when the async ring is full.
        shared size_t _reserved;
        Semaphore _wake;
        // The ring's bulk methods require value-copyable elements.
        SPSCRing!(size_t, capacity + 1) _jobs;

        void run()
        {
            for (;;)
            {
                _wake.wait();
                auto slot = _jobs.peek();
                auto next = slot ? *slot : atomicExchange!(MemoryOrder.acquire)(&_reserved, cast(size_t)0);
                if (slot)
                    _jobs.pop(1);
                if (next == 0)
                {
                    if (atomicLoad!(MemoryOrder.acquire)(_stopping))
                        return;
                    continue;
                }

                auto operation = cast(FileOperation*)next;
                bool wake;
                if (!operation.begin_execution(FileCallbackContext.thread, wake))
                    continue;

                auto request = operation.request();
                size_t bytes;
                bool end_of_directory;
                auto result = execute(request, bytes, end_of_directory);
                operation.complete(result, FileCallbackContext.thread, bytes, end_of_directory);
            }
        }
    }


    __gshared FileQueue _worker;

    bool native_paths_fit(ref const FileRequest request)
    {
        import urt.mem.temp : TempMemSize;

        // The native wrappers convert paths in the thread-local temp arena.
        // Keep both path conversions within half the arena so a wrap cannot
        // overwrite the first path. Leave room for terminators and alignment.
        enum scratch = TempMemSize / 2 - 16;
        version (Windows)
        {
            // Directory enumeration first appends a wildcard to the UTF-8
            // path, then converts that temporary string to UTF-16.
            if (request.kind() == FileRequestKind.open_directory ||
                request.kind() == FileRequestKind.open_directory_for_create)
                return request.path().length <= scratch / (1 + wchar.sizeof);
            enum limit = scratch / wchar.sizeof;
        }
        else
            enum limit = scratch;

        return request.path().length <= limit &&
            request.destination().length <= limit - request.path().length;
    }

    Result execute(ref FileRequest request, out size_t bytes, out bool end_of_directory)
    {
        if (!native_paths_fit(request))
            return InternalResult.out_of_range;

        // The native mount starts at the working directory.
        auto path = request.path();
        auto destination = request.destination();
        if (request.is_mounted())
        {
            if (path.length == 0)
                path = ".";
            if (destination.length == 0 &&
                (request.kind() == FileRequestKind.rename || request.kind() == FileRequestKind.replace))
                destination = ".";
        }

        final switch (request.kind())
        {
            case FileRequestKind.invalid:
                return InternalResult.invalid_parameter;
            case FileRequestKind.format:
            case FileRequestKind.volume_info:
                return InternalResult.unsupported;
            case FileRequestKind.backend_call:
                (*request.callback_work())();
                return Result.success;
            case FileRequestKind.open:
                return open(request.file()._native, path, request.mode(), request.flags());
            case FileRequestKind.read_at:
                return read_at(request.file()._native, request.read_buffer(), request.offset(), bytes);
            case FileRequestKind.write_at:
                return write_at(request.file()._native, request.write_buffer(), request.offset(), bytes);
            case FileRequestKind.read:
                return read(request.file()._native, request.read_buffer(), bytes);
            case FileRequestKind.write:
                return write(request.file()._native, request.write_buffer(), bytes);
            case FileRequestKind.set_size:
                return set_size(request.file()._native, request.offset());
            case FileRequestKind.get_pos:
                return get_pos(request.file()._native, *request.size_output());
            case FileRequestKind.set_pos:
                return set_pos(request.file()._native, request.offset());
            case FileRequestKind.get_size:
                return get_size(request.file()._native, *request.size_output());
            case FileRequestKind.sync:
                return flush(request.file()._native);
            case FileRequestKind.close:
                close(request.file()._native);
                return Result.success;
            case FileRequestKind.stat:
                return get_file_attributes(path, *request.attributes());
            case FileRequestKind.rename:
            case FileRequestKind.replace:
                return rename_file(path, destination);
            case FileRequestKind.remove:
                return delete_file(path);
            case FileRequestKind.create_directory:
                return create_directory(path);
            case FileRequestKind.remove_directory:
                return remove_directory(path);
            case FileRequestKind.sync_directory:
                return sync_directory(path);
            case FileRequestKind.open_directory_for_create:
                return open_for_create(request.directory()._native, path);
            case FileRequestKind.open_directory:
                return open(request.directory()._native, path);
            case FileRequestKind.read_directory:
                return read(request.directory()._native, *request.entry(), end_of_directory);
            case FileRequestKind.close_directory:
                close(request.directory()._native);
                return Result.success;
        }
    }
}

unittest
{
    import urt.string;

    char[320] buffer = void;
    char[] filename = buffer[];
    assert(get_temp_filename(filename, "", "pre"));

    File file;
    assert(file.open(filename, FileOpenMode.ReadWriteTruncate));
    assert(file.is_open);

    char[320] buffer2 = void;
    char[] path = buffer2[];
    assert(file.get_path(path));
    assert(path.endsWith(filename));

    file.close();
    assert(!file.is_open);

    assert(filename.delete_file());

    // create a temp file with known content
    filename = buffer[];
    assert(get_temp_filename(filename, "", "stat_test"));

    assert(file.open(filename, FileOpenMode.WriteTruncate));

    // write exactly 42 bytes
    ubyte[42] data;
    size_t written;
    assert(file.write(data[], written));
    assert(written == 42);

    // get_size exercises fstat + st_size
    assert(file.get_size() == 42);

    // set_size exercises ftruncate, then fstat again
    assert(file.set_size(100));
    assert(file.get_size() == 100);

    file.close();

    // file_exists exercises stat + S_ISREG + st_mode
    assert(file_exists(filename));

    // clean up and verify
    assert(filename.delete_file());
    assert(!file_exists(filename));
}

unittest
{
    import urt.file : read_next = read, save_file_data;
    import urt.mem.temp : tconcat;
    import urt.string;

    // A temp *file* name is the only unique name on offer, so borrow one and
    // hang a directory off it.
    char[320] buffer = void;
    char[] temp_name = buffer[];
    assert(get_temp_filename(temp_name, "", "dirtest"));
    const(char)[] dir_path = tconcat(temp_name, ".dir");
    assert(create_directory(dir_path));

    assert(save_file_data(tconcat(dir_path, "/one.txt"), cast(const(void)[])"12345"));
    assert(save_file_data(tconcat(dir_path, "/two.txt"), cast(const(void)[])"12345678"));
    assert(create_directory(tconcat(dir_path, "/sub")));

    Directory dir;
    assert(sync_directory(dir_path));
    assert(!sync_directory(tconcat(dir_path, "/nope")));

    assert(dir.open(dir_path));
    assert(dir.is_open);

    size_t files, dirs;
    bool saw_one, saw_two, saw_sub;
    DirEntry entry;
    while (read_next(dir, entry))
    {
        // "." and ".." are the walker's business, never the caller's
        assert(entry.name != "." && entry.name != "..");
        if (entry.is_directory)
        {
            ++dirs;
            saw_sub |= entry.name == "sub";
        }
        else
        {
            ++files;
            if (entry.name == "one.txt")
            {
                saw_one = true;
                assert(entry.size == 5);
            }
            else if (entry.name == "two.txt")
            {
                saw_two = true;
                assert(entry.size == 8);
            }
        }
    }
    assert(files == 2 && dirs == 1);
    assert(saw_one && saw_two && saw_sub);

    dir.close();
    assert(!dir.is_open);

    // Reading a closed walk ends rather than faulting, and so does a walk that
    // never opened.
    assert(!read_next(dir, entry));
    Directory missing;
    assert(!missing.open(tconcat(dir_path, "/nope")));
    assert(!read_next(missing, entry));

    assert(tconcat(dir_path, "/one.txt").delete_file());
    assert(tconcat(dir_path, "/two.txt").delete_file());
    assert(remove_directory(tconcat(dir_path, "/sub")));
    assert(remove_directory(dir_path));
    assert(temp_name.delete_file());
}

static if (FileQueueSupported)
unittest
{
    import urt.async : PromiseState, async, async_update, free_promise, yield;
    import urt.fibre : AwakenEvent, YieldResult;
    import urt.file : FileBackendRegistry, FileMountTable;
    import urt.mem.temp : tconcat;
    import urt.system : sleep;
    import urt.time : Timer, msecs, seconds;
    import urt.util : InPlace;

    static struct Notify
    {
        Semaphore done;
        Semaphore entered;
        Semaphore gate;
        ThreadId owner;
        FileOperationState state;
        Result result;
        size_t bytes;
        bool block;

        static bool callback(ref FileOperation operation, FileCallbackContext context) nothrow @nogc
        {
            auto notify = cast(Notify*)operation.user_data;
            assert(context == FileCallbackContext.thread);
            assert(current_thread_id() != notify.owner);
            assert(operation.is_done());
            if (notify.block)
            {
                notify.entered.signal();
                assert(notify.gate.wait(10.seconds));
            }
            notify.state = operation.state();
            notify.result = operation.result();
            notify.bytes = operation.bytes_transferred();
            notify.done.signal();
            return false;
        }
    }

    static class CompletionEvent : AwakenEvent
    {
    nothrow @nogc:
        Semaphore* done;

        this(Semaphore* done)
        {
            this.done = done;
        }

        override bool ready()
            => done.try_wait();
    }

    static size_t await_write(FileOperation* operation, Semaphore* done) nothrow @nogc
    {
        auto event = InPlace!CompletionEvent(done);
        if (!event.ready())
            assert(yield(event) == YieldResult.resumed);
        assert(operation.is_done() && operation.result().succeeded());
        return operation.bytes_transferred();
    }

    FileQueue queue;
    assert(queue.start());
    scope(exit) queue.stop();

    ThreadId completion_thread;
    scope FileBackendCall work = () { completion_thread = current_thread_id(); };
    assert(wait_for_native_callback(queue.backend(), &work) == FileAdmission.accepted);
    assert(completion_thread != current_thread_id());

    Notify notify;
    notify.owner = current_thread_id();
    assert(notify.done.init());
    assert(notify.entered.init());
    assert(notify.gate.init());
    scope(exit)
    {
        queue.stop();
        notify.gate.destroy();
        notify.entered.destroy();
        notify.done.destroy();
    }

    FileOperation operation;
    operation.callback = &Notify.callback;
    operation.user_data = &notify;

    void complete(FileRequest request, size_t bytes = 0) nothrow @nogc
    {
        assert(queue.submit(operation, request) == FileAdmission.accepted);
        assert(notify.done.wait(10.seconds));
        assert(notify.state == FileOperationState.complete && notify.result.succeeded());
        assert(notify.bytes == bytes);
        assert(operation.bytes_transferred() == bytes);
        operation.reset();
    }

    char[512] path_buffer;
    char[] temp = path_buffer[];
    assert(get_temp_filename(temp, "", "urt_async"));
    FileBackendRegistry!1 backends;
    assert(backends.register("native", queue.backend()));
    FileMountTable!1 mounts;
    assert(mounts.mount("", backends.find("native")));
    assert(mounts.mount("host", backends.find("native")));

    FileAttributes mounted_attributes;
    assert(mounts.submit(operation, FileRequest.stat("host", mounted_attributes)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    assert(operation.result().succeeded());
    assert((mounted_attributes.attributes & FileAttributeFlag.Directory) != 0);
    operation.reset();

    auto folder = tconcat(temp, ".d");
    auto stage = tconcat(folder, "/stage");
    auto active = tconcat(folder, "/active");

    FileHandle staged_file;
    complete(FileRequest.create_directory(folder));
    complete(FileRequest.open(staged_file, stage, FileOpenMode.ReadWriteTruncate));
    notify.block = true;
    assert(queue.submit(operation, FileRequest.write_at(staged_file, "new ", 0)) == FileAdmission.accepted);
    assert(notify.entered.wait(10.seconds));
    auto first_write = async(&await_write, &operation, &notify.done);
    async_update();
    assert(first_write.state() == PromiseState.pending);
    notify.gate.signal();

    auto timeout = Timer(10.seconds);
    while (first_write.state() == PromiseState.pending)
    {
        assert(!timeout.expired());
        sleep(1.msecs);
        async_update();
    }
    assert(first_write.result() == 4);
    free_promise(first_write);
    operation.reset();
    notify.block = false;

    assert(queue.submit(operation, FileRequest.write_at(staged_file, "image", 4)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    notify.done.signal();
    auto second_write = async(&await_write, &operation, &notify.done);
    assert(second_write.state() == PromiseState.ready && second_write.result() == 5);
    free_promise(second_write);
    operation.reset();
    complete(FileRequest.sync(staged_file));
    complete(FileRequest.close(staged_file));

    static if (FileRenameReplaces)
    {
        FileHandle old_file;
        complete(FileRequest.open(old_file, active, FileOpenMode.WriteTruncate));
        complete(FileRequest.write_at(old_file, "old", 0), 3);
        complete(FileRequest.close(old_file));
        complete(FileRequest.replace(stage, active));
        complete(FileRequest.sync_directory(folder));
    }
    else
    {
        assert(queue.submit(operation, FileRequest.replace(stage, active)) == FileAdmission.unsupported);
        assert(operation.state() == FileOperationState.idle);
        complete(FileRequest.rename(stage, active));
    }

    FileAttributes attributes;
    complete(FileRequest.stat(active, attributes));
    assert(attributes.size == 9);
    FileHandle active_file;
    complete(FileRequest.open(active_file, active, FileOpenMode.ReadExisting));
    ulong opened_size;
    complete(FileRequest.get_size(active_file, opened_size));
    assert(opened_size == 9);
    ubyte[16] contents;
    complete(FileRequest.read_at(active_file, contents[], 0), 9);
    assert(contents[0 .. 9] == cast(const(ubyte)[])"new image");
    complete(FileRequest.read_at(active_file, contents[], 9));
    complete(FileRequest.close(active_file));

    DirectoryHandle directory;
    DirEntry entry;
    complete(FileRequest.open_directory(directory, folder));
    bool found;
    do
    {
        assert(queue.submit(operation, FileRequest.read_directory(directory, entry)) == FileAdmission.accepted);
        assert(notify.done.wait(10.seconds));
        assert(operation.result().succeeded());
        if (operation.end_of_directory())
            break;
        found |= entry.name == "active";
        operation.reset();
    } while (true);
    assert(found);
    operation.reset();
    complete(FileRequest.close_directory(directory));

    // Stop the worker at the callback so queue occupancy and cancellation are
    // deterministic regardless of filesystem latency.
    notify.block = true;
    assert(queue.submit(operation, FileRequest.stat(active, attributes)) == FileAdmission.accepted);
    assert(notify.entered.wait(10.seconds));
    assert(!operation.cancel());

    Notify pending_notify;
    pending_notify.owner = current_thread_id();
    assert(pending_notify.done.init());
    scope(exit) pending_notify.done.destroy();
    FileOperation[FileQueue.capacity + 1] pending;
    foreach (i, ref request; pending)
    {
        request.callback = &Notify.callback;
        request.user_data = &pending_notify;
        auto admission = queue.submit(request, FileRequest.remove(active));
        assert(admission == (i == FileQueue.capacity ? FileAdmission.busy : FileAdmission.accepted));
        if (admission == FileAdmission.accepted)
            assert(request.cancel());
        else
            assert(request.state() == FileOperationState.idle);
    }
    assert(!pending[0].cancel());
    bool reserved_ran;
    scope FileBackendCall reserved_work = () { reserved_ran = true; };
    auto reserved = &pending[$ - 1];
    assert(queue.submit(*reserved, FileRequest.backend_call(&reserved_work)) == FileAdmission.accepted);
    notify.gate.signal();
    assert(notify.done.wait(10.seconds));
    queue.stop();

    foreach (ref request; pending[0 .. FileQueue.capacity])
    {
        assert(pending_notify.done.try_wait());
        assert(request.state() == FileOperationState.cancelled);
        assert(request.result() == InternalResult.aborted);
        assert(request.bytes_transferred() == 0);
    }
    assert(pending_notify.done.try_wait());
    assert(reserved_ran && reserved.state() == FileOperationState.complete);
    assert(!pending_notify.done.try_wait());
    assert(file_exists(active));

    assert(queue.start());
    operation.reset();
    notify.block = false;
    complete(FileRequest.remove(active));
    complete(FileRequest.remove_directory(folder));
    complete(FileRequest.remove(temp));
    assert(queue.submit(operation, FileRequest.rename(stage, active)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    assert(operation.result().failed());
    assert(file_result(operation.result()) == FileResult.NotFound);
    operation.reset();

    char[2050] long_path;
    long_path[] = 'a';
    assert(queue.submit(operation, FileRequest.stat(long_path[], attributes)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    assert(operation.result() == InternalResult.out_of_range);
    operation.reset();

    version (Windows)
    {
        char[710] mounted_long;
        mounted_long[] = 'a';
        mounted_long[0 .. "host/".length] = "host/";
        assert(mounts.submit(operation, FileRequest.open_directory(directory, mounted_long[])) == FileAdmission.accepted);
        assert(notify.done.wait(10.seconds));
        assert(operation.result() == InternalResult.out_of_range);
    }
}
