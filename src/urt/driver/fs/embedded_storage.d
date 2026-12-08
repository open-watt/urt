module urt.driver.fs.embedded_storage;

import urt.driver.fs.flat_directory : FlatDirectory;
import urt.file : DirEntry, FileAttributes, FileAttributeFlag, FileOpenFlags, FileOpenMode;
import urt.result;

package(urt) template EmbeddedStorage(Backend)
{
    struct File
    {
        int fd = -1;
    }

    struct Directory
    {
        int fd = -1;
        char[256] name_buffer = void;
        static if (Backend.flat)
            FlatDirectory flat_directory;
    }

    nothrow @nogc:
    package(urt):

    Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags)
    {
        const write = mode != FileOpenMode.ReadExisting;
        const truncate = mode == FileOpenMode.WriteTruncate || mode == FileOpenMode.ReadWriteTruncate;
        const create = mode != FileOpenMode.ReadExisting && mode != FileOpenMode.ReadWriteExisting;
        if (create || Backend.exists(path))
            file.fd = Backend.open(path, write, truncate);
        if (file.fd >= 0)
            return Result.success;
        return Backend.available() ? InternalResult.failed : InternalResult.unsupported;
    }

    void close(ref File file)
    {
        Backend.close(file.fd);
        file.fd = -1;
    }

    Result get_size(ref const File file, out ulong size)
    {
        size = Backend.size(file.fd);
        return Result.success;
    }

    Result set_size(ref File file, ulong size)
        => Backend.set_size(file.fd, size) ? Result.success : InternalResult.failed;

    Result get_pos(ref File file, out ulong position)
    {
        auto pos = Backend.seek(file.fd, 0, seek_cur);
        if (pos < 0)
            return InternalResult.failed;
        position = cast(ulong)pos;
        return Result.success;
    }

    Result set_pos(ref File file, ulong position)
        => Backend.seek(file.fd, cast(long)position, seek_set) >= 0
            ? Result.success : InternalResult.failed;

    Result read(ref File file, void[] buffer, out size_t bytes)
    {
        auto count = Backend.read(file.fd, buffer);
        if (count < 0)
            return InternalResult.failed;
        bytes = count;
        return Result.success;
    }

    Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytes)
    {
        auto restore = Backend.seek(file.fd, 0, seek_cur);
        if (restore < 0 || !set_pos(file, offset))
            return InternalResult.failed;
        auto result = read(file, buffer, bytes);
        Backend.seek(file.fd, restore, seek_set);
        return result;
    }

    Result write(ref File file, const(void)[] buffer, out size_t bytes)
    {
        auto count = Backend.write(file.fd, buffer);
        if (count < 0)
            return InternalResult.failed;
        bytes = count;
        return Result.success;
    }

    Result write_at(ref File file, const(void)[] buffer, ulong offset, out size_t bytes)
    {
        auto restore = Backend.seek(file.fd, 0, seek_cur);
        if (restore < 0 || !set_pos(file, offset))
            return InternalResult.failed;
        auto result = write(file, buffer, bytes);
        Backend.seek(file.fd, restore, seek_set);
        return result;
    }

    Result flush(ref File file)
        => Backend.sync(file.fd) ? Result.success : InternalResult.failed;

    Result get_file_attributes(const(char)[] path, out FileAttributes attributes)
    {
        if (!Backend.stat(path, attributes.size))
            return InternalResult.failed;
        return Result.success;
    }

    Result rename_file(const(char)[] source, const(char)[] destination)
        => Backend.rename(source, destination) ? Result.success : InternalResult.failed;

    Result delete_file(const(char)[] path)
        => Backend.remove(path) ? Result.success : InternalResult.failed;

    Result create_directory(const(char)[] path)
    {
        static if (__traits(hasMember, Backend, "mkdir"))
            return Backend.mkdir(path) ? Result.success : InternalResult.failed;
        else
            return Result.success;
    }

    Result open(ref Directory dir, const(char)[] path, bool for_create)
    {
        static if (Backend.flat)
        {
            if (for_create)
                dir.fd = dir.flat_directory.open!(Backend, true)(path);
            else
                dir.fd = dir.flat_directory.open!Backend(path);
        }
        else
            dir.fd = Backend.dir_open(path);
        if (dir.fd >= 0)
            return Result.success;
        return Backend.available() ? InternalResult.failed : InternalResult.unsupported;
    }

    Result read(ref Directory dir, out DirEntry entry, out bool at_end)
    {
        at_end = true;
        bool is_dir;
        static if (Backend.flat)
        {
            if (!dir.flat_directory.read!Backend(dir.fd, dir.name_buffer[], entry.name, entry.size, is_dir))
                return Result.success;
        }
        else
        {
            for (;;)
            {
                auto len = Backend.dir_read(dir.fd, dir.name_buffer[], entry.size, is_dir);
                if (len < 0)
                    return InternalResult.failed;
                if (len == 0)
                    return Result.success;
                auto name = dir.name_buffer[0 .. len];
                if (name == "." || name == "..")
                    continue;
                entry.name = name;
                break;
            }
        }
        if (is_dir)
            entry.attributes |= FileAttributeFlag.Directory;
        at_end = false;
        return Result.success;
    }

    void close(ref Directory dir)
    {
        static if (Backend.flat)
            Backend.scan_close(dir.fd);
        else
            Backend.dir_close(dir.fd);
        dir.fd = -1;
    }

private:
    enum : int { seek_set = 0, seek_cur = 1 }
}
