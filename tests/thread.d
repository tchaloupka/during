module tests.thread;

import during;
import tests.base;

import core.stdc.stdio;
import core.sys.linux.errno;
import core.sys.posix.pthread;
import core.sys.posix.signal : kill, SIGKILL;
import core.sys.posix.sys.mman;
import core.sys.posix.sys.wait : waitpid, WNOHANG;
import core.sys.posix.time : nanosleep, timespec;
import core.sys.posix.unistd : fork, _exit, pid_t;

import std.algorithm : filter;
import std.range : drop, empty;

// setup io_uring from multiple threads at once
@("setup")
unittest
{
    enum NUM_THREADS = 4;
    ThreadInfo[NUM_THREADS] threads;

    // start threads
    foreach (i; 0..NUM_THREADS)
    {
        threads[i].num = i;
        auto ret = pthread_create(&threads[i].tid, null, &doTest, &threads[i]);
        assert(ret == 0, "pthread_create()");
    }

    // join threads
    foreach (i; 0..NUM_THREADS)
    {
        auto ret = pthread_join(threads[i].tid, cast(void**)null);
        assert(ret == 0, "pthread_join()");
    }

    // check for errors
    auto errors = threads[].filter!(a => a.err != 0);
    if (!errors.empty)
    {
        version (D_BetterC) errmsg = "failed (check 'ulimit -l')";
        else assert(0, "failed (check 'ulimit -l')");
    }
}

extern(C) void* doTest(void *arg)
{
    enum RING_SIZE = 32;
    // printf("%d: start\n", (cast(ThreadInfo*)arg).num);

    Uring io;
    auto res = io.setup(RING_SIZE);
    if (res < 0)
    {
        // printf("%d: error=%d\n", (cast(ThreadInfo*)arg).num, -res);
        (cast(ThreadInfo*)arg).err = -res;
        return null;
    }

    // simulate some work
    foreach (_; 0..5)
    {
        foreach (i; 0..RING_SIZE) io.putWith!((ref SubmissionEntry e) => e.prepNop());
        res = io.submit(RING_SIZE);
        if (res != RING_SIZE)
        {
            // printf("%d: submit error=%d\n", (cast(ThreadInfo*)arg).num, -res);
            (cast(ThreadInfo*)arg).err = -res;
            return null;
        }
        io.drop(RING_SIZE);
    }

    // printf("%d: done\n", (cast(ThreadInfo*)arg).num);
    return null;
}

struct ThreadInfo
{
    pthread_t tid;
    int num;
    int err;
}

// registerRingFd puts the ring into the calling thread's table of 16 registered rings. The tests
// run in fresh threads, so the table is empty and the first index is 0 in each of them.

struct RingFdThreads
{
    Uring ring;     // registered in the first thread
    int line;       // the check that failed, 0 if none
    int res;        // its result
}

private bool failed(RingFdThreads* t, int res, int line = __LINE__)
{
    if (t.line == 0) { t.line = line; t.res = res; }
    return true;
}

// NOP round-trip on `io`, `user_data` = `data`, waiting at most 1 s; returns the failed check's
// result or 1
private int ringFdNop(ref Uring io, ulong data)
{
    io.putWith!((ref SubmissionEntry e, ulong d) { e.prepNop(); e.user_data = d; })(data);
    KernelTimespec ts = { tv_sec: 1 };
    io_uring_getevents_arg arg;
    arg.ts = cast(ulong)cast(void*)&ts;
    immutable r = io.submit(1, &arg);
    if (r != 1) return r;
    if (io.empty || io.front.user_data != data || io.front.res != 0) return -1000;
    io.popFront();
    return 1;
}

private void joinRingFdThread(typeof(&doTest) fn, RingFdThreads* t)
{
    pthread_t tid;
    assert(pthread_create(&tid, null, fn, t) == 0, "pthread_create()");
    assert(pthread_join(tid, null) == 0, "pthread_join()");
}

// exit status of the forked child `pid`, -1 when it doesn't exit normally within 10 s
private int waitChild(pid_t pid)
{
    foreach (_; 0 .. 1000)
    {
        int status;
        immutable r = waitpid(pid, &status, WNOHANG);
        if (r == pid) return (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1;
        if (r < 0) return -1;
        timespec ts = { tv_nsec: 10_000_000 };
        nanosleep(&ts, null);
    }
    kill(pid, SIGKILL);
    waitpid(pid, null, 0);
    return -1;
}

private void checkRingFdThreads(ref RingFdThreads t)
{
    if (t.line == 0) return;
    printf("registered ring thread test failed at line %d with %d\n", t.line, t.res);
    assert(0, "registered ring thread test failed");
}

@("registerRingFd: the index is released with the last copy")
unittest
{
    if (!checkKernelVersion(5, 18)) return;

    static extern(C) void* run(void* arg)
    {
        auto t = cast(RingFdThreads*)arg;
        foreach (i; 0 .. 40) // a table of 16 indexes
        {
            Uring io;
            auto r = io.setup(4);
            if (r < 0 && failed(t, r)) return null;
            r = io.registerRingFd();
            if (r != 0 && failed(t, r)) return null;
            r = ringFdNop(io, i);
            if (r != 1 && failed(t, r)) return null;
        }
        return null;
    }

    RingFdThreads t;
    joinRingFdThread(&run, &t);
    checkRingFdThreads(t);
}

@("registerRingFd: the ring used and destroyed on another thread")
unittest
{
    if (!checkKernelVersion(5, 18)) return;

    // second thread: its own ring at the same index, the first thread's ring entered through
    // its fd and its last copy destroyed there
    static extern(C) void* other(void* arg)
    {
        auto t = cast(RingFdThreads*)arg;
        Uring own;
        auto r = own.setup(4);
        if (r < 0 && failed(t, r)) return null;
        r = own.registerRingFd();
        if (r != 0 && failed(t, r)) return null;

        foreach (i; 0 .. 3)
        {
            r = ringFdNop(t.ring, 100 + i);
            if (r != 1 && failed(t, r)) return null;
            r = ringFdNop(own, 200 + i);
            if (r != 1 && failed(t, r)) return null;
        }
        if (!own.empty && failed(t, cast(int)own.length)) return null;
        r = t.ring.unregisterRingFd(); // the index isn't this thread's
        if (r != -EBADF && failed(t, r)) return null;

        destroy(t.ring); // the last copy: must not unregister this thread's index
        foreach (i; 0 .. 3)
        {
            r = ringFdNop(own, 300 + i);
            if (r != 1 && failed(t, r)) return null;
        }
        return null;
    }

    static extern(C) void* first(void* arg)
    {
        auto t = cast(RingFdThreads*)arg;
        auto r = t.ring.setup(4);
        if (r < 0 && failed(t, r)) return null;
        r = t.ring.registerRingFd();
        if (r != 0 && failed(t, r)) return null;
        r = ringFdNop(t.ring, 1);
        if (r != 1 && failed(t, r)) return null;

        pthread_t tid;
        if (pthread_create(&tid, null, &other, t) != 0 && failed(t, -1)) return null;
        if (pthread_join(tid, null) != 0 && failed(t, -1)) return null;
        return null;
    }

    RingFdThreads t;
    joinRingFdThread(&first, &t);
    checkRingFdThreads(t);
}

@("registerRingFd: a forked child enters the inherited ring through its fd")
unittest
{
    if (!checkKernelVersion(5, 18)) return;

    // in the child: its own ring at the inherited ring's index (0), which must stay untouched;
    // only syscalls and the ring code (one calloc, fork safe in glibc), exit status 0 if fine
    static int child(ref Uring inherited)
    {
        Uring own;
        if (own.setup(4) < 0) return 2;
        if (own.registerRingFd() != 0) return 3;
        if (ringFdNop(inherited, 7) != 1) return 4;
        if (!own.empty) return 5;
        if (inherited.unregisterRingFd() != -EBADF) return 6;
        if (ringFdNop(own, 8) != 1) return 7;
        return 0;
    }

    static extern(C) void* run(void* arg)
    {
        auto t = cast(RingFdThreads*)arg;
        auto r = t.ring.setup(4);
        if (r < 0 && failed(t, r)) return null;
        r = t.ring.registerRingFd();
        if (r != 0 && failed(t, r)) return null;

        immutable pid = fork();
        if (pid < 0 && failed(t, -1)) return null;
        if (pid == 0) _exit(child(t.ring));
        r = waitChild(pid);
        if (r != 0 && failed(t, r)) return null;
        return null;
    }

    RingFdThreads t;
    joinRingFdThread(&run, &t);
    checkRingFdThreads(t);
}

@("REGISTERED_FD_ONLY: a forked child can't use the inherited ring")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    static struct Fork
    {
        RingFdThreads t;
        void[] mem;     // memory for two rings: the inherited one and the child's own
    }

    static int setupRegOnly(ref Uring io, void[] mem)
    {
        SetupParameters params;
        params.flags = SetupFlags.REGISTERED_FD_ONLY;
        return io.setupMem(4, params, mem);
    }

    // in the child: its own ring at the inherited ring's index (0), which must stay untouched
    static int child(ref Uring inherited, void[] mem)
    {
        Uring own;
        if (setupRegOnly(own, mem) < 0) return 2;
        inherited.putWith!((ref SubmissionEntry e) => e.prepNop());
        if (inherited.submit() != -EBADF) return 3;
        int[1] fds = [-1];
        if (inherited.registerFiles(fds[]) != -EBADF) return 4;
        if (!own.empty) return 5;
        if (ringFdNop(own, 8) != 1) return 6;
        return 0;
    }

    static extern(C) void* run(void* arg)
    {
        auto f = cast(Fork*)arg;
        immutable half = f.mem.length / 2;
        auto r = setupRegOnly(f.t.ring, f.mem[0 .. half]);
        if (r < 0 && failed(&f.t, r)) return null;

        immutable pid = fork();
        if (pid < 0 && failed(&f.t, -1)) return null;
        if (pid == 0) _exit(child(f.t.ring, f.mem[half .. $]));
        r = waitChild(pid);
        if (r != 0 && failed(&f.t, r)) return null;
        destroy(f.t.ring);
        return null;
    }

    Fork f;
    immutable size = 2 * ringMemSize(4, SetupFlags.REGISTERED_FD_ONLY);
    auto p = mmap(null, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(p != MAP_FAILED, "mmap failed");
    scope (exit) munmap(p, size);
    f.mem = p[0 .. size];
    pthread_t tid;
    assert(pthread_create(&tid, null, &run, &f) == 0, "pthread_create()");
    assert(pthread_join(tid, null) == 0, "pthread_join()");
    checkRingFdThreads(f.t);
}
