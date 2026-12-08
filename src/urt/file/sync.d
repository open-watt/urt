module urt.file.sync;

import urt.file : DirEntry, FileAdmission, FileAttributes, FileBackendCall, FileOpenFlags,
    DirectoryHandle, FileHandle, FileOpenMode, FileOperation, FileRequest, FileVolumeInfo, LegacyFileRenameSupported, LegacyStorage,
    wait_for_file_call, wait_for_mounted_file;
import urt.mem : alloc, free;
import urt.result;

nothrow @nogc:

private alias storage = LegacyStorage;

alias file_supports_rename = LegacyFileRenameSupported;

alias File = storage.File;
alias Directory = storage.Directory;
alias SystemTime = void;

bool file_exists(const(char)[] path)
    => wait_for_storage(() => storage.file_exists(path));

Result delete_file(const(char)[] path)
    => wait_for_storage(() => storage.delete_file(path));

Result rename_file(const(char)[] old_path, const(char)[] new_path)
    => wait_for_storage(() => storage.rename_file(old_path, new_path));

Result copy_file(const(char)[] old_path, const(char)[] new_path, bool overwrite_existing = false)
{
    static if (__traits(hasMember, storage, "copy_file"))
        return wait_for_storage(() => storage.copy_file(old_path, new_path, overwrite_existing));
    else
    {
        // byte-copy through this module's own File API, which covers every
        // backend alike; only Windows has a native copy worth preferring
        if (!overwrite_existing && file_exists(new_path))
            return InternalResult.already_exists;

        File src, dst;
        Result r = src.open(old_path, FileOpenMode.ReadExisting, FileOpenFlags.Sequential);
        if (!r)
            return r;
        r = dst.open(new_path, FileOpenMode.WriteTruncate);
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
            delete_file(new_path); // don't leave a half-written target behind
        return r;
    }
}

Result get_path(ref const File file, ref char[] buffer)
    => wait_for_storage(() => storage.get_path(file, buffer));

Result set_file_times(ref File file, const SystemTime* create_time, const SystemTime* access_time, const SystemTime* write_time);

Result get_volume_info(const(char)[] path, out FileVolumeInfo info)
    => MountedStorage.request(FileRequest.volume_info(path, info));

Result get_file_attributes(const(char)[] path, out FileAttributes out_attributes)
    => wait_for_storage(() => storage.get_file_attributes(path, out_attributes));

Result get_attributes(ref const File file, out FileAttributes out_attributes)
    => wait_for_storage(() => storage.get_attributes(file, out_attributes));

void[] load_file(const(char)[] path)
{
    File f;
    Result r = f.open(path, FileOpenMode.ReadExisting);
    if (!r)
        return null;
    ulong size = f.get_size();
    if (size > size_t.max)
    {
        f.close();
        return null;
    }
    void[] buffer = alloc(cast(size_t)size);
    size_t bytes_read;
    r = f.read(buffer[], bytes_read);
    f.close();
    if (!r)
    {
        free(buffer);
        return null;
    }
    return buffer[0..bytes_read];
}

Result save_file(const(char)[] path, const(void)[] data)
    => wait_for_storage(() => save_file_data(path, data));

Result create_directory(const(char)[] path)
    => wait_for_storage(() => storage.create_directory(path));

Result remove_directory(const(char)[] path)
    => wait_for_storage(() => storage.remove_directory(path));

Result sync_directory(const(char)[] path)
    => wait_for_storage(() => storage.sync_directory(path));

Result open(ref Directory dir, const(char)[] path)
    => wait_for_storage(() => storage.open(dir, path));

// A flat backend can scan a directory prefix before its first file exists.
Result open_for_create(ref Directory dir, const(char)[] path)
    => wait_for_storage(() => storage.open_for_create(dir, path));

bool read(ref Directory dir, out DirEntry entry)
{
    bool at_end;
    return read(dir, entry, at_end).succeeded() && !at_end;
}

Result read(ref Directory dir, out DirEntry entry, out bool at_end)
    => wait_for_storage(() => storage.read(dir, entry, at_end));

void close(ref Directory dir)
{
    wait_for_storage(() { storage.close(dir); });
}

bool is_open(ref const Directory dir)
    => storage.is_open(dir);

Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags open_flags = FileOpenFlags.None)
    => wait_for_storage(() => storage.open(file, path, mode, open_flags));

bool is_open(ref const File file)
    => storage.is_open(file);

void close(ref File file)
{
    wait_for_storage(() { storage.close(file); });
}

ulong get_size(ref const File file)
{
    ulong size;
    wait_for_storage(() => storage.get_size(file, size));
    return size;
}

Result set_size(ref File file, ulong size)
    => wait_for_storage(() => storage.set_size(file, size));

ulong get_pos(ref const File file)
    => wait_for_storage(() => storage.get_pos(file));

Result set_pos(ref File file, ulong offset)
    => wait_for_storage(() => storage.set_pos(file, offset));

Result read(ref File file, void[] buffer, out size_t bytes_read)
    => wait_for_storage(() => storage.read(file, buffer, bytes_read));

Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytes_read)
    => wait_for_storage(() => storage.read_at(file, buffer, offset, bytes_read));

Result write(ref File file, const(void)[] data, out size_t bytes_written)
    => wait_for_storage(() => storage.write(file, data, bytes_written));

Result write_at(ref File file, const(void)[] data, ulong offset, out size_t bytes_written)
    => wait_for_storage(() => storage.write_at(file, data, offset, bytes_written));

Result flush(ref File file)
    => wait_for_storage(() => storage.flush(file));

Result get_temp_filename(ref char[] buffer, const(char)[] dst_dir, const(char)[] prefix)
    => wait_for_storage(() => storage.get_temp_filename(buffer, dst_dir, prefix));

package(urt) Result save_file_data(const(char)[] path, const(void)[] data)
{
    File f;
    Result r = storage.open(f, path, FileOpenMode.WriteTruncate, FileOpenFlags.None);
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


private T wait_for_storage(T)(scope T delegate() nothrow @nogc work)
{
    static if (!is(T == void))
        T result;

    scope FileBackendCall call = () {
        static if (is(T == void))
            work();
        else
            result = work();
    };

    auto admission = wait_for_file_call(&call);
    static if (is(T == Result))
    {
        if (admission == FileAdmission.busy)
            return InternalResult.failed;
        if (admission != FileAdmission.accepted)
            return InternalResult.unsupported;
        return result;
    }
    else static if (!is(T == void))
        return result;
}


package(urt) struct MountedStorage
{
nothrow @nogc:
    alias File = FileHandle;
    alias Directory = DirectoryHandle;

static:

    bool file_exists(const(char)[] path)
    {
        FileAttributes attributes;
        return get_file_attributes(path, attributes).succeeded();
    }

    Result delete_file(const(char)[] path)
        => request(FileRequest.remove(path));

    Result rename_file(const(char)[] source, const(char)[] destination)
        => request(FileRequest.rename(source, destination));

    Result get_file_attributes(const(char)[] path, out FileAttributes attributes)
        => request(FileRequest.stat(path, attributes));

    Result get_attributes(ref const File file, out FileAttributes attributes)
        => get_size(file, attributes.size);

    Result get_path(ref const File, ref char[])
        => InternalResult.unsupported;

    Result get_temp_filename(ref char[], const(char)[], const(char)[])
        => InternalResult.unsupported;

    Result create_directory(const(char)[] path)
        => request(FileRequest.create_directory(path));

    Result remove_directory(const(char)[] path)
        => request(FileRequest.remove_directory(path));

    Result sync_directory(const(char)[] path)
        => request(FileRequest.sync_directory(path));

    Result open(ref Directory dir, const(char)[] path)
        => request(FileRequest.open_directory(dir, path));

    Result open_for_create(ref Directory dir, const(char)[] path)
        => request(FileRequest.open_directory_for_create(dir, path));

    Result read(ref Directory dir, out DirEntry entry, out bool at_end)
    {
        FileOperation operation;
        auto result = run(operation, FileRequest.read_directory(dir, entry));
        at_end = operation.end_of_directory();
        return result;
    }

    void close(ref Directory dir)
    {
        request(FileRequest.close_directory(dir));
    }

    bool is_open(ref const Directory dir)
        => dir.is_open();

    Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags)
        => request(FileRequest.open(file, path, mode, flags));

    void close(ref File file)
    {
        request(FileRequest.close(file));
    }

    bool is_open(ref const File file)
        => file.is_open();

    Result get_size(ref const File file, out ulong size)
        => request(FileRequest.get_size(*cast(File*)&file, size));

    Result set_size(ref File file, ulong size)
        => request(FileRequest.set_size(file, size));

    ulong get_pos(ref const File file)
    {
        ulong position;
        request(FileRequest.get_pos(*cast(File*)&file, position));
        return position;
    }

    Result set_pos(ref File file, ulong position)
        => request(FileRequest.set_pos(file, position));

    Result read(ref File file, void[] buffer, out size_t bytes)
        => transfer(FileRequest.read(file, buffer), bytes);

    Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytes)
        => transfer(FileRequest.read_at(file, buffer, offset), bytes);

    Result write(ref File file, const(void)[] data, out size_t bytes)
        => transfer(FileRequest.write(file, data), bytes);

    Result write_at(ref File file, const(void)[] data, ulong offset, out size_t bytes)
        => transfer(FileRequest.write_at(file, data, offset), bytes);

    Result flush(ref File file)
        => request(FileRequest.sync(file));

private:
    Result request(FileRequest command)
    {
        FileOperation operation;
        return run(operation, command);
    }

    Result transfer(FileRequest command, out size_t bytes)
    {
        FileOperation operation;
        auto result = run(operation, command);
        bytes = operation.bytes_transferred();
        return result;
    }

    Result run(ref FileOperation operation, FileRequest command)
    {
        final switch (wait_for_mounted_file(operation, command))
        {
            case FileAdmission.accepted: return operation.result();
            case FileAdmission.invalid:
            case FileAdmission.cross_mount: return InternalResult.invalid_parameter;
            case FileAdmission.busy: return InternalResult.failed;
            case FileAdmission.unsupported: return InternalResult.unsupported;
        }
    }
}
