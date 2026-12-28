module tests.registered_fd;

import during;
import tests.base;

import core.stdc.stdio : printf;
import core.sys.linux.errno;
import core.sys.linux.fcntl;
import core.sys.linux.sys.eventfd;
import core.sys.posix.pthread;
import core.atomic : atomicLoad;
import core.sys.posix.sys.mman;
import core.sys.posix.time : nanosleep, timespec;
import core.sys.posix.unistd;

// Rings set up with REGISTERED_FD_ONLY (Linux 6.5): no fd, an index in the calling thread's
// table of 16 registered rings. Tests that need an empty table (index 0, filling it) run in
// fresh threads, which record a failure in `Ctx`; it is checked after the join.

private size_t ringSize() @safe { return ringMemSize(4, SetupFlags.REGISTERED_FD_ONLY); }

// memory for `n` rings of 4 entries (one page per region)
private void[] mapRings(size_t n) @trusted
{
    auto p = mmap(null, n * ringSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(p != MAP_FAILED, "mmap failed");
    return p[0 .. n * ringSize];
}

private void unmapRings(void[] mem) @trusted { munmap(mem.ptr, mem.length); }

// REGISTERED_FD_ONLY ring of 4 entries in the `i`-th ring of `mem`: 0 or -errno
private int setupRegOnly(ref Uring io, void[] mem, size_t i, SetupFlags flags = SetupFlags.NONE)
{
    SetupParameters params;
    params.flags = flags | SetupFlags.REGISTERED_FD_ONLY;
    immutable r = io.setupMem(4, params, mem[i * ringSize .. (i + 1) * ringSize]);
    return r < 0 ? r : 0;
}

// waits at most 1 s
private struct Timeout
{
    KernelTimespec ts = { tv_sec: 1 };
    io_uring_getevents_arg arg;
    io_uring_getevents_arg* ptr() return { arg.ts = cast(ulong)cast(void*)&ts; return &arg; }
}

// NOP round-trip, waiting at most 1 s: 1 or the failed result
private int nop(ref Uring io, ulong data)
{
    io.putWith!((ref SubmissionEntry e, ulong d) { e.prepNop(); e.user_data = d; })(data);
    Timeout tm;
    immutable r = io.submit(1, tm.ptr);
    // SQPOLL: the count can include the previous entry, completed already but not yet
    // released from the SQ by the kernel thread
    if (r < 1 || (r > 1 && !(io.params.flags & SetupFlags.SQPOLL))) return r;
    if (io.empty || io.front.user_data != data || io.front.res != 0) return -1000;
    io.popFront();
    return 1;
}

// is the ring at `index` of the calling thread's table there (probe through the index)?
private bool indexUsed(int index) @trusted
{
    static struct ProbeBuf { io_uring_probe p; io_uring_probe_op[64] ops; }
    ProbeBuf buf;
    return io_uring_register(index,
        cast(RegisterOpCode)(RegisterOpCode.REGISTER_PROBE | RegisterOpCode.REGISTER_USE_REGISTERED_RING),
        &buf, cast(uint)buf.ops.length) >= 0;
}

private struct Ctx
{
    void[] mem;     // ring memory, mapped and unmapped by the test
    Uring ring;     // the first thread's ring
    ubyte[] buf;    // a buffer to register
    int line;       // the check that failed, 0 if none
    int res;        // its result
}

private void* fail(Ctx* t, int res, int line = __LINE__)
{
    if (t.line == 0) { t.line = line; t.res = res; }
    return null;
}

private void runThread(typeof(&threadFn) fn, Ctx* t)
{
    pthread_t tid;
    assert(pthread_create(&tid, null, fn, t) == 0, "pthread_create()");
    assert(pthread_join(tid, null) == 0, "pthread_join()");
}

private extern(C) void* threadFn(void*) { return null; } // the type of the thread functions

private void checkCtx(ref Ctx t)
{
    if (t.line == 0) return;
    printf("registered_fd thread failed at line %d with %d\n", t.line, t.res);
    assert(0, "registered_fd thread failed");
}

@("REGISTERED_FD_ONLY: setupMem and NOP round-trips")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    assert(ringMemSize(4, SetupFlags.REGISTERED_FD_ONLY) == ringMemSize(4));
    auto mem = mapRings(3);
    scope (exit) unmapRings(mem);

    Uring io;
    // refused by the kernel: the Uring stays reusable
    assert(setupRegOnly(io, mem, 2, SetupFlags.CQE32 | SetupFlags.CQE_MIXED) == -EINVAL);
    assert(setupRegOnly(io, mem, 0) == 0, "setupMem");
    assert(io.fd == -1, "fd");
    assert((io.params.flags & (SetupFlags.REGISTERED_FD_ONLY | SetupFlags.NO_MMAP))
        == (SetupFlags.REGISTERED_FD_ONLY | SetupFlags.NO_MMAP));

    foreach (i; 0 .. 10) assert(nop(io, i + 1) == 1, "submit(1)"); // wraps SQ and CQ

    Timeout tm;
    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 42; });
    assert(io.submit() == 1, "submit");
    assert(io.wait(1, tm.ptr) == 0, "wait");
    assert(io.front.user_data == 42 && io.front.res == 0);
    io.popFront();
    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 43; });
    assert(io.submitAndWait(1, tm.ptr) == 1, "submitAndWait");
    assert(io.front.user_data == 43 && io.front.res == 0);
    io.popFront();

    // the two region setupMem, a copy in use
    SetupParameters params;
    params.flags = SetupFlags.REGISTERED_FD_ONLY;
    size_t sqesSize, ringsSize;
    assert(ringMemSize(4, params, sqesSize, ringsSize) == ringSize);
    Uring io2;
    assert(io2.setupMem(4, params, mem[ringSize .. ringSize + sqesSize],
        mem[ringSize + sqesSize .. 2 * ringSize]) == 0);
    Uring copy = io2;
    assert(nop(copy, 1) == 1 && nop(io2, 2) == 1 && nop(io, 3) == 1);
}

@("REGISTERED_FD_ONLY: register calls through the index")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    auto mem = mapRings(2);
    scope (exit) unmapRings(mem);

    Uring io;
    assert(setupRegOnly(io, mem, 0) == 0);

    auto p = io.probe();
    assert(p, "probe");
    assert(p.isSupported(Operation.NOP));

    int[2] fds;
    assert(pipe(fds) == 0);
    scope (exit) { close(fds[0]); close(fds[1]); }
    assert(io.registerFiles(fds[]) == 0, "registerFiles");
    assert(io.unregisterFiles() == 0, "unregisterFiles");

    auto buf = (cast(ubyte*)mmap(null, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0))[0 .. 4096];
    assert(cast(void*)buf.ptr != MAP_FAILED);
    scope (exit) munmap(buf.ptr, buf.length);
    assert(io.registerBuffers(buf) == 0, "registerBuffers");
    assert(io.unregisterBuffers() == 0, "unregisterBuffers");

    immutable id = io.registerPersonality();
    assert(id > 0, "registerPersonality");
    assert(io.unregisterPersonality(id) == 0);

    immutable efd = eventfd(0, EFD_NONBLOCK);
    assert(efd >= 0);
    scope (exit) close(efd);
    assert(io.registerEventFD(efd) == 0, "registerEventFD");
    assert(nop(io, 1) == 1);
    ulong cnt;
    assert(read(efd, &cnt, cnt.sizeof) == cnt.sizeof && cnt >= 1, "eventfd not signalled");
    assert(io.unregisterEventFD() == 0);

    // R_DISABLED: enabled through the index
    Uring dis;
    assert(setupRegOnly(dis, mem, 1, SetupFlags.R_DISABLED) == 0);
    assert(dis.enableRings() == 0, "enableRings");
    assert(nop(dis, 1) == 1);
}

@("REGISTERED_FD_ONLY: registerRingFd, unregisterRingFd, resizeRings and MSG_RING")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    auto mem = mapRings(1);
    scope (exit) unmapRings(mem);

    Uring io;
    assert(setupRegOnly(io, mem, 0) == 0);
    assert(io.registerRingFd() == -EEXIST);
    assert(io.unregisterRingFd() == -EINVAL);
    SetupParameters np;
    np.sq_entries = 8;
    np.cq_entries = 16;
    assert(io.resizeRings(np) == -EINVAL);
    assert(nop(io, 1) == 1, "ring broken");

    // a message to a normal ring
    Uring target;
    assert(target.setup(4) == 0);
    io.putWith!((ref SubmissionEntry e, int fd) { e.prepMsgRing(fd, 0x55, 0xabc, 0); e.user_data = 7; })(target.fd);
    assert(io.submit(1) == 1);
    assert(!io.empty && io.front.user_data == 7 && io.front.res == 0, "MSG_RING");
    io.popFront();
    KernelTimespec ts = { tv_sec: 1 };
    io_uring_getevents_arg arg;
    arg.ts = cast(ulong)cast(void*)&ts;
    assert(target.wait(1, &arg) == 0, "no message");
    assert(target.front.user_data == 0xabc && target.front.res == 0x55);
    target.popFront();
}

@("REGISTERED_FD_ONLY: cloneBuffers in all directions")
unittest
{
    if (!checkKernelVersion(6, 12)) return; // IORING_REGISTER_SRC_REGISTERED

    auto mem = mapRings(3);
    scope (exit) unmapRings(mem);
    auto buf = (cast(ubyte*)mmap(null, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0))[0 .. 4096];
    assert(cast(void*)buf.ptr != MAP_FAILED);
    scope (exit) munmap(buf.ptr, buf.length);
    int[2] fds;
    assert(pipe(fds) == 0);
    scope (exit) { close(fds[0]); close(fds[1]); }

    // a fixed read from the pipe into the buffer (index 0) of `dst`
    void readFixed(ref Uring dst, ubyte val)
    {
        ubyte[16] data = val;
        assert(write(fds[1], &data[0], data.length) == data.length);
        dst.putWith!((ref SubmissionEntry e, int fd, ubyte[] b) { e.prepReadFixed(fd, 0, b, 0); })(
            fds[0], buf[0 .. 16]);
        assert(dst.submit(1) == 1);
        assert(!dst.empty && dst.front.res == 16, "read fixed");
        dst.popFront();
        assert(buf[0] == val && buf[15] == val);
    }

    Uring a, b, c, n1, n2;
    assert(setupRegOnly(a, mem, 0) == 0 && setupRegOnly(b, mem, 1) == 0 && setupRegOnly(c, mem, 2) == 0);
    assert(n1.setup(4) == 0 && n2.setup(4) == 0);
    assert(a.registerBuffers(buf) == 0);
    assert(n2.registerBuffers(buf) == 0);

    assert(n1.cloneBuffers(a) == 0, "registered only -> normal");
    readFixed(n1, 1);
    assert(b.cloneBuffers(n2) == 0, "normal -> registered only");
    readFixed(b, 2);
    assert(c.cloneBuffers(a) == 0, "registered only -> registered only");
    readFixed(c, 3);
}

@("REGISTERED_FD_ONLY: first index 0, slots released, fd 0 untouched")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    static extern(C) void* run(void* arg)
    {
        auto t = cast(Ctx*)arg;
        immutable fd0 = fcntl(0, F_GETFD);
        if (indexUsed(0)) return fail(t, 0);
        {
            Uring io;
            auto r = setupRegOnly(io, t.mem, 0);
            if (r != 0) return fail(t, r);
            if (!indexUsed(0)) return fail(t, 0); // a fresh thread's first ring
            if (io.fd != -1) return fail(t, io.fd);
            r = nop(io, 1);
            if (r != 1) return fail(t, r);
        }
        if (indexUsed(0)) return fail(t, 0); // released with the last copy
        if (fcntl(0, F_GETFD) != fd0) return fail(t, fd0);

        foreach (i; 0 .. 40) // a table of 16; the kernel may still use a destroyed ring's memory
        {
            Uring io;
            auto r = setupRegOnly(io, t.mem, i + 1);
            if (r != 0) return fail(t, r);
            r = nop(io, i);
            if (r != 1) return fail(t, r);
        }
        return null;
    }

    Ctx t;
    t.mem = mapRings(41);
    scope (exit) unmapRings(t.mem);
    runThread(&run, &t);
    checkCtx(t);
}

@("REGISTERED_FD_ONLY: full table")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    static extern(C) void* run(void* arg)
    {
        auto t = cast(Ctx*)arg;
        // every setup in its own memory (the kernel may still use a failed or destroyed ring's);
        // -ENOMEM (RLIMIT_MEMLOCK) skips the test
        Uring[17] rings;
        foreach (i; 0 .. 16)
        {
            immutable r = setupRegOnly(rings[i], t.mem, i);
            if (r == -ENOMEM) return null;
            if (r != 0) return fail(t, r);
        }
        auto r = setupRegOnly(rings[16], t.mem, 16);
        if (r != -EBUSY) return fail(t, r);
        destroy(rings[5]);
        r = setupRegOnly(rings[16], t.mem, 17); // the Uring is reusable after the failure
        if (r == -ENOMEM) return null;
        if (r != 0) return fail(t, r);
        foreach (i; 0 .. 17)
        {
            if (i == 5) continue;
            r = nop(rings[i], i);
            if (r != 1) return fail(t, r);
        }
        return null;
    }

    Ctx t;
    t.mem = mapRings(18);
    scope (exit) unmapRings(t.mem);
    runThread(&run, &t);
    checkCtx(t);
}

@("REGISTERED_FD_ONLY: ring of another thread")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    // own ring at the same index (0) as t.ring of the first thread: misuse of t.ring must not
    // touch it
    static extern(C) void* misuse(void* arg)
    {
        auto t = cast(Ctx*)arg;
        Uring own;
        auto r = setupRegOnly(own, t.mem, 1);
        if (r != 0) return fail(t, r);

        Timeout tm;
        t.ring.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 77; });
        r = t.ring.submit();
        if (r != -EBADF) return fail(t, r);
        r = t.ring.submitAndWait(1, tm.ptr);
        if (r != -EBADF) return fail(t, r);
        r = t.ring.wait(1, tm.ptr);
        if (r != -EBADF) return fail(t, r);
        r = t.ring.unregisterBuffers(); // the buffers stay registered for the owner
        if (r != -EBADF) return fail(t, r);
        r = t.ring.registerBuffers(t.buf);
        if (r != -EBADF) return fail(t, r);
        int[1] fds = [-1];
        r = t.ring.registerFiles(fds[]);
        if (r != -EBADF) return fail(t, r);
        if (t.ring.probe().error != -EBADF) return fail(t, 0);
        r = own.cloneBuffers(t.ring);
        if (r != -EBADF) return fail(t, r);
        r = t.ring.unregisterRingFd();
        if (r != -EINVAL) return fail(t, r);
        r = t.ring.registerRingFd();
        if (r != -EEXIST) return fail(t, r);

        if (!own.empty) return fail(t, cast(int)own.length);
        r = nop(own, 1);
        if (r != 1) return fail(t, r);
        int[1] fds2 = [-1];
        r = own.registerFiles(fds2[]); // no files registered there before
        if (r != 0) return fail(t, r);
        return null;
    }

    // own ring at index 0, then the last copy of t.ring destroyed here
    static extern(C) void* destroyRing(void* arg)
    {
        auto t = cast(Ctx*)arg;
        Uring own;
        auto r = setupRegOnly(own, t.mem, 2);
        if (r != 0) return fail(t, r);
        destroy(t.ring);
        r = nop(own, 1);
        if (r != 1) return fail(t, r);
        if (!own.probe()) return fail(t, 0);
        return null;
    }

    static extern(C) void* first(void* arg)
    {
        auto t = cast(Ctx*)arg;
        auto r = setupRegOnly(t.ring, t.mem, 0);
        if (r != 0) return fail(t, r);
        r = nop(t.ring, 1);
        if (r != 1) return fail(t, r);
        r = t.ring.registerBuffers(t.buf);
        if (r != 0) return fail(t, r);

        pthread_t tid;
        if (pthread_create(&tid, null, &misuse, t) != 0) return fail(t, -1);
        if (pthread_join(tid, null) != 0) return fail(t, -1);
        if (t.line) return null;

        r = t.ring.unregisterBuffers();
        if (r != 0) return fail(t, r);
        // the entry the other thread queued is submitted here
        Timeout tm;
        r = t.ring.submit(1, tm.ptr);
        if (r != 1) return fail(t, r);
        if (t.ring.empty || t.ring.front.user_data != 77) return fail(t, 0);
        t.ring.popFront();
        int[1] fds = [-1];
        r = t.ring.registerFiles(fds[]); // the other thread's files went to its own ring
        if (r != 0) return fail(t, r);

        if (pthread_create(&tid, null, &destroyRing, t) != 0) return fail(t, -1);
        if (pthread_join(tid, null) != 0) return fail(t, -1);
        return null; // the ring is destroyed with this thread
    }

    Ctx t;
    t.mem = mapRings(3);
    scope (exit) unmapRings(t.mem);
    auto buf = mmap(null, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(buf != MAP_FAILED);
    scope (exit) munmap(buf, 4096);
    t.buf = (cast(ubyte*)buf)[0 .. 4096];
    runThread(&first, &t);
    checkCtx(t);
}

@("REGISTERED_FD_ONLY: SQPOLL")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    auto mem = mapRings(1);
    scope (exit) unmapRings(mem);
    Uring io;
    SetupParameters params;
    params.flags = SetupFlags.REGISTERED_FD_ONLY | SetupFlags.SQPOLL;
    params.sq_thread_idle = 1; // ms
    immutable r = io.setupMem(4, params, mem);
    if (r == -EPERM || r == -EACCES) return; // SQPOLL not allowed here
    assert(r >= 0, "setupMem");

    foreach (i; 0 .. 3) assert(nop(io, i) == 1, "SQPOLL nop");

    // wait (at most 1 s) for the SQ thread to go idle, then wake it up through the index
    auto sqFlags = cast(shared(uint)*)(cast(ubyte*)io.params.cq_off.user_addr + io.params.sq_off.flags);
    foreach (_; 0 .. 1000)
    {
        if (atomicLoad(*sqFlags) & SubmissionQueueFlags.NEED_WAKEUP) break;
        timespec ts = { tv_nsec: 1_000_000 };
        nanosleep(&ts, null);
    }
    assert(atomicLoad(*sqFlags) & SubmissionQueueFlags.NEED_WAKEUP, "SQ thread not idle");
    foreach (i; 0 .. 3) assert(nop(io, 10 + i) == 1, "SQPOLL nop after idle");
}
