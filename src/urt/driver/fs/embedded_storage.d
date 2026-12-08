module urt.driver.fs.embedded_storage;

package(urt) template EmbeddedStorage(FileBackends...)
{
    import urt.file.types : DirEntry, FileAttributes, FileAttributeFlag, FileOpenFlags, FileOpenMode;
    import urt.fs.flat_directory : FlatDirectory;
    import urt.result;

    enum has_file_backend = FileBackends.length != 0;
    enum has_flat_backend = {
        bool flat;
        static foreach (B; FileBackends)
            flat |= B.flat;
        return flat;
    }();

    static if (has_file_backend)
        enum file_supports_rename = FileBackends[0].supports_rename;
    else
        enum file_supports_rename = false;

    private enum : int { seek_set = 0, seek_cur = 1, seek_end = 2 }

    struct File
    {
        int fd = -1;
        static if (has_file_backend)
            ubyte backend = ubyte.max;
    }

    struct Directory
    {
        int fd = -1;
        static if (has_file_backend)
        {
            ubyte backend = ubyte.max;
            char[256] name_buffer = void;
            static if (has_flat_backend)
                private FlatDirectory flat_directory;
        }
    }

    nothrow @nogc:
    package(urt):

    bool file_exists(const(char)[] path)
    {
        static if (has_file_backend)
        {
            static foreach (B; FileBackends)
                if (B.exists(path))
                    return true;
            return false;
        }
        else
            return false;
    }

    Result delete_file(const(char)[] path)
    {
        static if (has_file_backend)
        {
            static foreach (B; FileBackends)
            {
                if (B.exists(path))
                    return B.remove(path) ? Result.success : InternalResult.failed;
            }
            return InternalResult.failed;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result rename_file(const(char)[] oldPath, const(char)[] newPath)
    {
        static if (has_file_backend)
        {
            static foreach (B; FileBackends)
            {
                if (B.exists(oldPath))
                    return B.rename(oldPath, newPath) ? Result.success : InternalResult.failed;
            }
            return InternalResult.failed;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result get_path(ref const File file, ref char[] buffer)
    {
        return InternalResult.unsupported; // no filesystem on this platform
    }

    Result get_file_attributes(const(char)[] path, out FileAttributes outAttributes)
    {
        static if (has_file_backend)
        {
            static foreach (B; FileBackends)
            {
                if (B.exists(path))
                {
                    ulong size;
                    if (!B.stat(path, size))
                        return InternalResult.failed;
                    outAttributes.attributes = FileAttributeFlag.None;
                    outAttributes.size = size;
                    return Result.success;
                }
            }
            return InternalResult.failed;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result get_attributes(ref const File file, out FileAttributes outAttributes)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            outAttributes.attributes = FileAttributeFlag.None;
            get_size(file, outAttributes.size);
            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result create_directory(const(char)[] path)
    {
        static if (has_file_backend)
        {
            // create in the backend new files land in (the first); a flat
            // namespace has no directories, the name simply works as a prefix
            alias B = FileBackends[0];
            static if (is(typeof(B.mkdir)))
                return B.mkdir(path) ? Result.success : InternalResult.failed;
            else
                return Result.success;
        }
        else
        {
            return InternalResult.unsupported; // no filesystem on this platform
        }
    }

    Result remove_directory(const(char)[] path)
    {
        static if (has_file_backend)
        {
            static foreach (B; FileBackends)
            {
                if (B.exists(path))
                    return B.remove(path) ? Result.success : InternalResult.failed;
            }
            return InternalResult.failed;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result sync_directory(const(char)[] path)
    {
        static if (has_file_backend)
            return Result.success; // backend operations commit atomically, entries included
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result open(ref Directory dir, const(char)[] path)
    {
        static if (has_file_backend)
        {
            static foreach (i, B; FileBackends)
            {
                if (dir.fd < 0)
                {
                    static if (B.flat)
                    {
                        dir.fd = dir.flat_directory.open!B(path);
                        if (dir.fd >= 0)
                            dir.backend = i;
                    }
                    else
                    {
                        int fd = B.dir_open(path);
                        if (fd >= 0)
                        {
                            dir.fd = fd;
                            dir.backend = i;
                        }
                    }
                }
            }
            if (dir.fd < 0)
            {
                static foreach (B; FileBackends)
                {
                    if (B.available())
                        return InternalResult.failed;
                }
                return InternalResult.unsupported;
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result open_for_create(ref Directory dir, const(char)[] path)
    {
        static if (has_file_backend) enum flat = FileBackends[0].flat;
        else enum flat = false;
        static if (flat)
        {
            dir.fd = dir.flat_directory.open!(FileBackends[0], true)(path);
            if (dir.fd < 0)
                return InternalResult.failed;
            dir.backend = 0;
            return Result.success;
        }
        else
            return open(dir, path);
    }

    Result read(ref Directory dir, out DirEntry entry, out bool at_end)
    {
        at_end = true;
        static if (has_file_backend)
        {
            if (dir.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (dir.backend == i)
                {
                    static if (B.flat)
                    {
                        bool is_dir;
                        if (!dir.flat_directory.read!B(dir.fd, dir.name_buffer[], entry.name, entry.size, is_dir))
                            return Result.success;
                        if (is_dir)
                            entry.attributes |= FileAttributeFlag.Directory;
                        at_end = false;
                        return Result.success;
                    }
                    else
                    for (;;)
                    {
                        bool is_dir;
                        ulong size;
                        ptrdiff_t len = B.dir_read(dir.fd, dir.name_buffer[], size, is_dir);
                        if (len < 0)
                            return InternalResult.failed;
                        if (len == 0)
                            return Result.success;
                        const(char)[] name = dir.name_buffer[0 .. len];
                        if (name == "." || name == "..")
                            continue;
                        entry.name = name;
                        entry.size = size;
                        if (is_dir)
                            entry.attributes |= FileAttributeFlag.Directory;
                        at_end = false;
                        return Result.success;
                    }
                }
            }
            return InternalResult.failed;
        }
        else
            return InternalResult.unsupported;
    }

    void close(ref Directory dir)
    {
        static if (has_file_backend)
        {
            if (dir.fd < 0)
                return;
            static foreach (i, B; FileBackends)
            {
                if (dir.backend == i)
                {
                    static if (B.flat)
                        B.scan_close(dir.fd);
                    else
                        B.dir_close(dir.fd);
                }
            }
            dir.fd = -1;
            dir.backend = ubyte.max;
        }
    }

    bool is_open(ref const Directory dir)
    {
        static if (has_file_backend)
            return dir.fd >= 0;
        else
            return false;
    }

    Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags openFlags = FileOpenFlags.None)
    {
        static if (has_file_backend)
        {
            const bool write = mode != FileOpenMode.ReadExisting;
            const bool truncate = mode == FileOpenMode.WriteTruncate || mode == FileOpenMode.ReadWriteTruncate;
            const bool create = mode != FileOpenMode.ReadExisting && mode != FileOpenMode.ReadWriteExisting;

            // Prefer the backend already holding it, so writes land on the copy
            // that reads will find.
            static foreach (i, B; FileBackends)
            {
                if (file.fd < 0 && B.exists(path))
                {
                    int fd = B.open(path, write, truncate);
                    if (fd >= 0)
                    {
                        file.fd = fd;
                        file.backend = i;
                    }
                }
            }
            if (file.fd < 0 && create)
            {
                int fd = FileBackends[0].open(path, true, truncate);
                if (fd >= 0)
                {
                    file.fd = fd;
                    file.backend = 0;
                }
            }
            if (file.fd < 0)
            {
                static foreach (B; FileBackends)
                {
                    if (B.available())
                        return InternalResult.failed;
                }
                return InternalResult.unsupported;
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    bool is_open(ref const File file)
    {
        static if (has_file_backend)
            return file.fd >= 0;
        else
            return false;
    }

    void close(ref File file)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i)
                    B.close(file.fd);
            }
            file.fd = -1;
            file.backend = ubyte.max;
        }
    }

    Result set_size(ref File file, ulong size)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i && !B.set_size(file.fd, size))
                    return InternalResult.failed;
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    ulong get_pos(ref const File file)
    {
        static if (has_file_backend)
        {
            if (file.fd >= 0)
            {
                static foreach (i, B; FileBackends)
                {
                    if (file.backend == i)
                    {
                        long pos = B.seek(file.fd, 0, seek_cur);
                        return pos < 0 ? 0 : cast(ulong)pos;
                    }
                }
            }
            return 0;
        }
        else
            return 0;
    }

    Result set_pos(ref File file, ulong offset)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i && B.seek(file.fd, cast(long)offset, seek_set) < 0)
                    return InternalResult.failed;
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result read(ref File file, void[] buffer, out size_t bytesRead)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i)
                {
                    ptrdiff_t n = B.read(file.fd, buffer);
                    if (n < 0)
                        return InternalResult.failed;
                    bytesRead = n;
                }
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytesRead)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i)
                {
                    // no pread; emulate it and put the position back
                    long restore = B.seek(file.fd, 0, seek_cur);
                    if (restore < 0 || B.seek(file.fd, cast(long)offset, seek_set) < 0)
                        return InternalResult.failed;
                    ptrdiff_t n = B.read(file.fd, buffer);
                    B.seek(file.fd, restore, seek_set);
                    if (n < 0)
                        return InternalResult.failed;
                    bytesRead = n;
                }
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result write(ref File file, const(void)[] data, out size_t bytesWritten)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i)
                {
                    ptrdiff_t n = B.write(file.fd, data);
                    if (n < 0)
                        return InternalResult.failed;
                    bytesWritten = n;
                }
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result write_at(ref File file, const(void)[] data, ulong offset, out size_t bytesWritten)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i)
                {
                    // no pwrite; emulate it and put the position back
                    long restore = B.seek(file.fd, 0, seek_cur);
                    if (restore < 0 || B.seek(file.fd, cast(long)offset, seek_set) < 0)
                        return InternalResult.failed;
                    ptrdiff_t n = B.write(file.fd, data);
                    B.seek(file.fd, restore, seek_set);
                    if (n < 0)
                        return InternalResult.failed;
                    bytesWritten = n;
                }
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result flush(ref File file)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i && !B.sync(file.fd))
                    return InternalResult.failed;
            }

            return Result.success;
        }
        else
            return InternalResult.unsupported; // no filesystem on this platform
    }

    Result get_temp_filename(ref char[] buffer, const(char)[] dstDir, const(char)[] prefix)
    {
        return InternalResult.unsupported; // no filesystem on this platform
    }

    Result get_size(ref const File file, out ulong size)
    {
        static if (has_file_backend)
        {
            if (file.fd < 0)
                return InternalResult.invalid_parameter;
            static foreach (i, B; FileBackends)
            {
                if (file.backend == i)
                {
                    size = B.size(file.fd);
                    return Result.success;
                }
            }
            return InternalResult.failed;
        }
        else
            return InternalResult.unsupported;
    }
}
