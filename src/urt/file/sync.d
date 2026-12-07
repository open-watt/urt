module urt.file.sync;

import urt.file : DirEntry, FileAttributes, FileOpenFlags, FileOpenMode, file_result, FileResult;
import urt.mem : alloc, free;
import urt.result;

version (Windows) version = NativeFilesystem;
else version (Posix) version = NativeFilesystem;

version (NativeFilesystem)
{
    static import storage = urt.driver.fs.native;
    enum file_supports_rename = true;
}
else
{
    static import storage = urt.file.embedded_compat;
    enum file_supports_rename = storage.file_supports_rename;
}

alias File = storage.File;
alias Directory = storage.Directory;
alias SystemTime = void;

nothrow @nogc:

bool file_exists(const(char)[] path)
    => storage.file_exists(path);

Result delete_file(const(char)[] path)
    => storage.delete_file(path);

Result rename_file(const(char)[] oldPath, const(char)[] newPath)
    => storage.rename_file(oldPath, newPath);

Result copy_file(const(char)[] oldPath, const(char)[] newPath, bool overwriteExisting = false)
{
    version (Windows)
        return storage.copy_file(oldPath, newPath, overwriteExisting);
    else
    {
        // byte-copy through this module's own File API, which covers every
        // backend alike; only Windows has a native copy worth preferring
        if (!overwriteExisting && file_exists(newPath))
            return InternalResult.already_exists;

        File src, dst;
        Result r = src.open(oldPath, FileOpenMode.ReadExisting, FileOpenFlags.Sequential);
        if (!r)
            return r;
        r = dst.open(newPath, FileOpenMode.WriteTruncate);
        if (!r)
        {
            src.close();
            return r;
        }

        ubyte[4096] buffer = void;
        for (;;)
        {
            size_t got;
            r = src.read(buffer[], got);
            if (!r || got == 0)
                break;
            size_t written;
            r = dst.write(buffer[0 .. got], written);
            if (!r)
                break;
            if (written != got)
            {
                r = InternalResult.failed;
                break;
            }
        }
        src.close();
        dst.close();
        if (!r)
            delete_file(newPath); // don't leave a half-written target behind
        return r;
    }
}

Result get_path(ref const File file, ref char[] buffer)
    => storage.get_path(file, buffer);

Result set_file_times(ref File file, const SystemTime* createTime,
                      const SystemTime* accessTime, const SystemTime* writeTime);

Result get_file_attributes(const(char)[] path, out FileAttributes outAttributes)
    => storage.get_file_attributes(path, outAttributes);

Result get_attributes(ref const File file, out FileAttributes outAttributes)
    => storage.get_attributes(file, outAttributes);

void[] load_file(const(char)[] path)
{
    File f;
    Result r = f.open(path, FileOpenMode.ReadExisting);
    if (!r)
    {
        if (r.file_result == FileResult.NotFound)
            return null;
        return null; // TODO: are there any errors we can handle?
    }
    ulong size = f.get_size();
    if (size > size_t.max)
    {
        f.close();
        return null;
    }
    void[] buffer = alloc(cast(size_t)size);
    size_t bytesRead;
    r = f.read(buffer[], bytesRead);
    f.close();
    if (!r)
    {
        free(buffer);
        return null;
    }
    return buffer[0..bytesRead];
}

Result save_file(const(char)[] path, const(void)[] data)
    => save_file_data(path, data);

Result create_directory(const(char)[] path)
    => storage.create_directory(path);

Result remove_directory(const(char)[] path)
    => storage.remove_directory(path);

Result sync_directory(const(char)[] path)
    => storage.sync_directory(path);

Result open(ref Directory dir, const(char)[] path)
    => storage.open(dir, path);

// A flat backend can scan a directory prefix before its first file exists.
Result open_for_create(ref Directory dir, const(char)[] path)
    => storage.open_for_create(dir, path);

bool read(ref Directory dir, out DirEntry entry)
{
    bool at_end;
    return read(dir, entry, at_end).succeeded() && !at_end;
}

Result read(ref Directory dir, out DirEntry entry, out bool at_end)
    => storage.read(dir, entry, at_end);

void close(ref Directory dir)
{
    storage.close(dir);
}

bool is_open(ref const Directory dir)
    => storage.is_open(dir);

Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags openFlags = FileOpenFlags.None)
    => storage.open(file, path, mode, openFlags);

bool is_open(ref const File file)
    => storage.is_open(file);

void close(ref File file)
{
    storage.close(file);
}

ulong get_size(ref const File file)
{
    ulong size;
    storage.get_size(file, size);
    return size;
}


Result set_size(ref File file, ulong size)
    => storage.set_size(file, size);

ulong get_pos(ref const File file)
    => storage.get_pos(file);

Result set_pos(ref File file, ulong offset)
    => storage.set_pos(file, offset);

Result read(ref File file, void[] buffer, out size_t bytesRead)
    => storage.read(file, buffer, bytesRead);

Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytesRead)
    => storage.read_at(file, buffer, offset, bytesRead);

Result write(ref File file, const(void)[] data, out size_t bytesWritten)
    => storage.write(file, data, bytesWritten);

Result write_at(ref File file, const(void)[] data, ulong offset, out size_t bytesWritten)
    => storage.write_at(file, data, offset, bytesWritten);

Result flush(ref File file)
    => storage.flush(file);

Result get_temp_filename(ref char[] buffer, const(char)[] dstDir, const(char)[] prefix)
    => storage.get_temp_filename(buffer, dstDir, prefix);

package(urt) Result save_file_data(const(char)[] path, const(void)[] data)
{
    File f;
    Result r = storage.open(f, path, FileOpenMode.WriteTruncate);
    if (!r)
        return r;
    size_t written;
    r = storage.write(f, data, written);
    storage.close(f);
    if (!r)
        return r;
    if (written != data.length)
        return InternalResult.failed;
    return Result.success;
}
