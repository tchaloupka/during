module tests.fixed_fd;

import during;
import tests.base;

import core.sys.linux.errno;
import core.sys.linux.fcntl;
import during.openat2 : OpenHow;
import core.sys.posix.sys.stat : fstat, stat_t;
import core.sys.posix.unistd : close, ftruncate, unlink, write;

// FTRUNCATE: shrink a regular file via io_uring and verify the on-disk size changed.
@("ftruncate regular file")
unittest
{
    if (!checkKernelVersion(6, 9)) return;

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    auto fname = getTestFileName!"ftruncate_test";
    auto fd = openFile(fname, O_CREAT | O_RDWR);
    scope (exit) { close(fd); unlink(&fname[0]); }

    ubyte[256] data;
    foreach (i, ref b; data) b = cast(ubyte)i;
    auto w = write(fd, &data[0], data.length);
    assert(w == data.length);

    io.putWith!(
        (ref SubmissionEntry e, int f)
        {
            e.prepFtruncate(f, 64);
            e.user_data = 1;
        })(fd);
    auto sret = io.submit(1);
    assert(sret == 1);

    io.wait(1);
    auto cqe = io.front;
    scope (exit) io.popFront();
    if (cqe.res == -EINVAL || cqe.res == -EOPNOTSUPP)
        return;
    assert(cqe.res == 0, "FTRUNCATE failed");

    stat_t st;
    auto sr = fstat(fd, &st);
    assert(sr == 0);
    assert(st.st_size == 64, "file should have been truncated to 64 bytes");
}

// FIXED_FD_INSTALL: open a file into the registered-files table via OPENAT_DIRECT, then
// install it as a real fd via FIXED_FD_INSTALL. Verify the returned fd works by reading
// through it with a regular libc read().
@("fixed_fd_install promotes direct fd to real fd")
unittest
{
    if (!checkKernelVersion(6, 8)) return; // IORING_OP_FIXED_FD_INSTALL

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    // Reserve a single sparse slot in the files table.
    int[1] sparse = void;
    foreach (ref fd; sparse) fd = -1; // not `= -1`: dmd 2.098 -betterC needs _memset32 for that
    auto rr = io.registerFiles(sparse[]);
    if (rr != 0) return;
    scope (exit) io.unregisterFiles();

    auto fname = getTestFileName!"fixed_fd_install_test";
    {
        auto fd = openFile(fname, O_CREAT | O_WRONLY);
        ubyte[8] data = [10,20,30,40,50,60,70,80];
        write(fd, &data[0], data.length);
        close(fd);
    }
    scope (exit) unlink(&fname[0]);

    // OPENAT_DIRECT into slot 0.
    io.putWith!(
        (ref SubmissionEntry e, char* path)
        {
            e.prepOpenatDirect(AT_FDCWD, path, O_RDONLY, 0, 0);
            e.user_data = 1;
        })(&fname[0]);
    auto sret = io.submit(1);
    assert(sret == 1);
    io.wait(1);
    auto cqe = io.front;
    if (cqe.res < 0)
    {
        io.popFront();
        return; // OPENAT_DIRECT not supported — bail.
    }
    assert(cqe.res == 0, "OPENAT_DIRECT failed");
    io.popFront();

    // FIXED_FD_INSTALL slot 0 → real fd.
    io.putWith!(
        (ref SubmissionEntry e)
        {
            e.prepFixedFdInstall(0, 0);
            e.user_data = 2;
        })();
    sret = io.submit(1);
    assert(sret == 1);
    io.wait(1);
    cqe = io.front;
    scope (exit) io.popFront();
    if (cqe.res == -EINVAL || cqe.res == -EOPNOTSUPP)
        return;
    assert(cqe.res >= 0, "FIXED_FD_INSTALL failed");

    int newFd = cqe.res;
    scope (exit) close(newFd);

    import core.sys.posix.unistd : read;
    ubyte[8] readBuf;
    auto rd = read(newFd, &readBuf[0], readBuf.length);
    assert(rd == 8, "real fd from FIXED_FD_INSTALL should be readable");
    ubyte[8] expected = [10,20,30,40,50,60,70,80];
    assert(readBuf[] == expected[]);
}

// IORING_FILE_INDEX_ALLOC with the direct open helpers: the kernel picks a free slot of the
// fixed file table and returns it. The helpers used to turn the value into "no fixed file"
// (index + 1 overflowed to 0), which made it a plain open returning a real fd.
@("direct open with IORING_FILE_INDEX_ALLOC")
unittest
{
    if (!checkKernelVersion(5, 19)) return;

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    int[2] sparse = void;
    foreach (ref fd; sparse) fd = -1; // not `= -1`: dmd 2.098 -betterC needs _memset32 for that
    auto rr = io.registerFiles(sparse[]);
    assert(rr == 0, "registerFiles");
    scope (exit) io.unregisterFiles();

    auto fname = getTestFileName!"direct_alloc_test";
    close(openFile(fname, O_CREAT | O_WRONLY));
    scope (exit) unlink(&fname[0]);

    int submitOne()
    {
        auto sret = io.submit(1);
        assert(sret == 1);
        io.wait(1);
        auto r = io.front.res;
        io.popFront();
        return r;
    }

    // result must be a slot of the table that can be closed as a direct descriptor
    void checkSlot(int slot)
    {
        if (slot > 1) close(slot); // a real fd: don't leak it before failing
        assert(slot == 0 || slot == 1, "expected an allocated fixed file slot");
        io.next().prepCloseDirect(0, slot);
        assert(submitOne() == 0, "CLOSE direct of the allocated slot failed");
    }

    {
        auto e = &io.next();
        prepOpenatDirect(*e, AT_FDCWD, &fname[0], O_RDONLY, 0, IORING_FILE_INDEX_ALLOC);
        assert(e.file_index == IORING_FILE_INDEX_ALLOC);
    }
    checkSlot(submitOne());

    {
        auto e = &io.next();
        prepOpenDirect(*e, &fname[0], O_RDONLY, 0, IORING_FILE_INDEX_ALLOC);
        assert(e.file_index == IORING_FILE_INDEX_ALLOC);
    }
    checkSlot(submitOne());

    OpenHow how;
    how.flags = O_RDONLY;
    {
        auto e = &io.next();
        prepOpenat2Direct(*e, AT_FDCWD, &fname[0], how, IORING_FILE_INDEX_ALLOC);
        assert(e.file_index == IORING_FILE_INDEX_ALLOC);
    }
    checkSlot(submitOne());
}

// AT_FDCWD variants of the path helpers: a mkdir / open / symlink / rename / unlink round trip
// in a fresh directory, plus opening a file straight into the fixed file table.
@("path helpers relative to cwd")
unittest
{
    if (!checkKernelVersion(5, 15)) return;

    import core.stdc.stdio : snprintf;
    import core.stdc.string : strcmp;
    import core.sys.posix.stdlib : mkdtemp;
    import core.sys.posix.sys.stat : lstat, S_IFDIR, S_IFLNK, S_IFMT, S_IFREG;
    import core.sys.posix.unistd : access, F_OK, readlink, rmdir;

    enum AT_REMOVEDIR = 0x200; // not in older druntime's Linux core.sys.posix.fcntl

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    int submitOne()
    {
        auto sret = io.submit(1);
        assert(sret == 1);
        io.wait(1);
        auto r = io.front.res;
        io.popFront();
        return r;
    }

    char[24] dir = "/tmp/during_path_XXXXXX\0";
    assert(mkdtemp(&dir[0]) !is null, "mkdtemp");
    char[64] sub, file, moved, link;
    snprintf(&sub[0], sub.length, "%s/d", &dir[0]);
    snprintf(&file[0], file.length, "%s/f", &dir[0]);
    snprintf(&moved[0], moved.length, "%s/d/g", &dir[0]);
    snprintf(&link[0], link.length, "%s/l", &dir[0]);
    scope (exit)
    {
        // only matters after a failed assert, the test removes all of these itself
        unlink(&link[0]); unlink(&moved[0]); unlink(&file[0]);
        rmdir(&sub[0]); rmdir(&dir[0]);
    }

    stat_t st;

    // mkdir
    io.next().prepMkdir(&sub[0], 0x1ed); // 0755
    assert(submitOne() == 0, "MKDIRAT failed");
    assert(lstat(&sub[0], &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR);

    // open + close
    io.next().prepOpen(&file[0], O_CREAT | O_WRONLY, 0x1a4); // 0644
    auto fd = submitOne();
    assert(fd >= 0, "OPENAT failed");
    close(fd);
    assert(lstat(&file[0], &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG);

    // open directly into slot 0 of the fixed file table, then close the slot
    int[1] sparse = void;
    foreach (ref f; sparse) f = -1; // not `= -1`: dmd 2.098 -betterC needs _memset32 for that
    assert(io.registerFiles(sparse[]) == 0, "registerFiles");
    {
        auto e = &io.next();
        prepOpenDirect(*e, &file[0], O_RDONLY, 0, 0);
        assert(e.opcode == Operation.OPENAT);
        assert(e.fd == AT_FDCWD);
        assert(e.file_index == 1);
    }
    assert(submitOne() == 0, "OPENAT direct failed");
    io.next().prepCloseDirect(0, 0);
    assert(submitOne() == 0, "CLOSE direct failed");
    assert(io.unregisterFiles() == 0);

    // symlink
    io.next().prepSymlink(&file[0], &link[0]);
    assert(submitOne() == 0, "SYMLINKAT failed");
    assert(lstat(&link[0], &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK);
    char[64] target;
    auto tl = readlink(&link[0], &target[0], target.length - 1);
    assert(tl > 0);
    target[tl] = 0;
    assert(strcmp(&target[0], &file[0]) == 0, "wrong symlink target");

    // rename
    io.next().prepRename(&file[0], &moved[0]);
    assert(submitOne() == 0, "RENAMEAT failed");
    assert(access(&file[0], F_OK) != 0);
    assert(access(&moved[0], F_OK) == 0);

    // unlink everything
    io.next().prepUnlink(&link[0], 0);
    assert(submitOne() == 0, "UNLINKAT(link) failed");
    io.next().prepUnlink(&moved[0], 0);
    assert(submitOne() == 0, "UNLINKAT(file) failed");
    io.next().prepUnlink(&sub[0], AT_REMOVEDIR);
    assert(submitOne() == 0, "UNLINKAT(dir) failed");

    assert(rmdir(&dir[0]) == 0, "temp dir should be empty now");
}
