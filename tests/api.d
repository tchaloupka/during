module tests.api;

import during;
import tests.base;

import core.sys.linux.errno;
version (D_Exceptions) import std.exception : assertThrown;
import std.range;

@("Copy of an uninitialized Uring")
unittest
{
    Uring io;
    auto copy = io; // used to assert, a null dereference in release builds
    Uring other = copy;

    // the copies are independent and can be set up on their own
    auto res = copy.setup();
    assert(res >= 0, "Error initializing IO");
    auto copy2 = copy;
    assert(copy2.fd == copy.fd);
    assert(other.setup() >= 0);
    assert(other.fd != copy.fd);
}

@("Copy of a struct with an Uring member")
unittest
{
    static struct Holder { Uring io; int val; }

    Holder a;
    auto b = a; // uninitialized
    assert(a.io.setup() >= 0, "Error initializing IO");
    a.val = 42;
    auto c = a;
    assert(c.val == 42);
    assert(c.io.fd == a.io.fd);

    // the ring lives until its last copy is gone
    a = b;
    c.io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 1; }).submit(1);
    assert(c.io.front.user_data == 1);

    const Holder d = c;
    const e = d;
    assert(e.io.fd == c.io.fd);
}

@("Submission variants")
unittest
{
    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    SubmissionEntry entry;
    entry.opcode = Operation.NOP;
    entry.user_data = 1;

    struct MyOp
    {
        Operation opcode = Operation.NOP;
        ulong user_data;
    }

    // chain operations
    io
        .put(entry)
        .put(MyOp(Operation.NOP, 2))
        .putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 42; })
        .submit(1); // submit operations and wait for at least 1 completed

    // check completions
    assert(!io.empty);
    assert(io.front.user_data == 1);
    io.popFront();
    io.wait(2);
    assert(io.front.user_data == 2);
    io.popFront();
    assert(!io.empty);
    assert(io.front.user_data == 42);
    io.popFront();
    assert(io.empty);
}

@("Limits")
unittest
{
    struct Nop { Operation opcode = Operation.NOP; }

    Uring io;
    auto res = io.setup(16);
    assert(res >= 0, "Error initializing IO");
    assert(io.empty);
    assert(!io.length);
    assert(!io.full);
    assert(io.capacity == 16);
    assert(io.params.sq_entries == 16);
    assert(io.params.cq_entries == 32);

    // user_addr is used only with SetupFlags.NO_MMAP, the kernel reports 0 otherwise
    assert(io.params.sq_off.user_addr == 0);
    assert(io.params.cq_off.user_addr == 0);

    // fill submission queue
    foreach (_; 0..16) io.put(Nop());
    assert(io.capacity == 0);
    assert(io.full);
    assert(io.empty);
    assert(!io.length);
    assert(!io.overflow);
    assert(!io.dropped);
    version(D_Exceptions) assertThrown!Throwable(io.put(Nop()));

    io.submit(0); // submit them all
    assert(io.capacity == 16);
    assert(!io.full);
    assert(!io.dropped);

    io.wait(10);
    assert(io.capacity == 16);
    assert(!io.full);
    assert(!io.dropped);
    assert(!io.empty);
    assert(io.length == 16);
    assert(!io.overflow);
    io.popFront();
    assert(io.length == 15);

    // fill up completion queue
    foreach (_; 0..16) io.put(Nop());
    io.submit(16); // submit them and wait for all
    assert(io.length == 31);
    assert(!io.overflow); // still no overflow

    // cause overflow
    foreach (_; 0..2) io.put(Nop());
    immutable sub = io.submit(2);
    assert(io.length == 32);
    if ((io.params.features & SetupFeatures.NODROP) == 0)
    {
        assert(io.overflow == 1);

        io.drop(32);
        assert(io.empty);
        assert(io.length == 0);
    }
    else
    {
        // Linux 5.5 has NODROP feature
        assert(!io.overflow);
        io.drop(32);
        io.wait(1);
        assert(!io.empty);
        assert(io.length == 1);
        io.drop(1);
    }

    // put there another batch
    foreach (_; 0..16) io.put(Nop());
    io.submit(0);
    io.wait(16);
    assert(io.length == 16);
    if ((io.params.features & SetupFeatures.NODROP) == 0) assert(io.overflow == 1);
    else assert(!io.overflow);
}

@("Range interface")
unittest
{
    import std.algorithm : copy, equal, map;

    Uring io;
    auto res = io.setup(16);
    assert(res >= 0, "Error initializing IO");

    struct MyOp { Operation opcode; ulong user_data; }
    static assert(isOutputRange!(Uring, MyOp));

    // add 32 entries (in 2 batches as we have capacity only for 16 entries)
    iota(0, 16).map!(a => MyOp(Operation.NOP, a)).copy(io);
    assert(io.capacity == 0);
    assert(io.full);
    res = io.submit(0); // just submit
    assert(res == 16);
    iota(16, 32).map!(a => MyOp(Operation.NOP, a)).copy(io);
    res = io.submit(32); // submit and wait
    assert(res == 16);
    assert(!io.empty);
    assert(io.length == 32);
    assert(io.map!(c => c.user_data).equal(iota(0, 32)));
}

@("sample")
unittest
{
    import during;
    import std.range : drop, iota;
    import std.algorithm : copy, equal, map;

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    SubmissionEntry entry;
    entry.opcode = Operation.NOP;
    entry.user_data = 1;

    // custom operation to allow usage customization
    struct MyOp { Operation opcode = Operation.NOP; ulong user_data; }

    // chain operations
    res = io
        .put(entry) // whole entry as defined by io_uring
        .put(MyOp(Operation.NOP, 2)) // custom op that would be filled over submission queue entry
        .putWith!((ref SubmissionEntry e) // own function to directly fill entry in a queue
            {
                e.prepNop();
                e.user_data = 42;
            })
        .submit(1); // submit operations and wait for at least 1 completed

    assert(res == 3); // 3 operations were submitted to the submission queue
    assert(!io.empty); // at least one operation has been completed
    assert(io.front.user_data == 1);
    io.popFront(); // drop it from the completion queue

    // wait for and drop rest of the operations
    io.wait(2);
    io.drop(2);

    // use range API to post some operations
    iota(0, 16).map!(a => MyOp(Operation.NOP, a)).copy(io);

    // submit them and wait for their completion
    res = io.submit(16);
    assert(res == 16);
    assert(io.length == 16); // all operations has completed
    assert(io.map!(c => c.user_data).equal(iota(0, 16)));
}

@("setup parameters")
unittest
{
    import during;

    Uring io;
    SetupParameters params;
    params.sq_thread_cpu = 0;
    params.flags = SetupFlags.SQPOLL | SetupFlags.SQ_AFF;

    auto res = io.setup(16, params);
    assert(res >= 0, "Error initializing IO");

    res = io.putWith!((ref SubmissionEntry e)
        {
            e.prepNop();
            e.user_data = 43;
        })
    .submit(1); // submit and wait for 1 completion

    assert(res == 1); // One operation submitted
    assert(!io.empty); // one operation returned
    assert(io.front.user_data == 43);
    io.popFront();
}

@("sqpoll wakeup")
unittest
{
    import during;
    import core.sys.posix.unistd : usleep;

    Uring io;
    SetupParameters params;
    params.flags = SetupFlags.SQPOLL;
    params.sq_thread_idle = 10; // ms

    auto res = io.setup(16, params);
    assert(res >= 0, "Error initializing IO");

    // without a wait in `submit` the completion has to come from the kernel thread alone:
    // first while it still polls, then after it went idle and has to be woken
    foreach (i; 0 .. 4)
    {
        if (i >= 2) usleep(50_000); // let the thread go to sleep
        res = io.putWith!((ref SubmissionEntry e, int i)
            {
                e.prepNop();
                e.user_data = i;
            })(i)
        .submit();
        // not == 1: the kernel thread may not have released the previous entry from the SQ yet
        assert(res >= 1);

        foreach (_; 0 .. 2000) // up to 2 s
        {
            if (!io.empty) break;
            usleep(1000);
        }
        assert(!io.empty, "SQPOLL thread didn't process the request");
        assert(io.front.user_data == i);
        io.popFront();
    }
}

// @("single mmap")
// unittest
// {
//     // 5.4
//     version (D_BetterC) errmsg = "Not implemented";
//     else throw new Exception("Not implemented");
// }

// @("nodrop")
// unittest
// {
//     // 5.5
//     version (D_BetterC) errmsg = "Not implemented";
//     else throw new Exception("Not implemented");
// }

// @("cqsize")
// unittest
// {
//     // 5.5
//     version (D_BetterC) errmsg = "Not implemented";
//     else throw new Exception("Not implemented");
// }

// resizeRings grows then shrinks the ring; a NOP round-trip after each resize confirms
// the SQ/CQ memory and our cached pointers are in sync with the kernel's new layout.
@("resizeRings grows and shrinks")
unittest
{
    if (!checkKernelVersion(6, 13)) return; // IORING_REGISTER_RESIZE_RINGS

    Uring io;
    auto rs = io.setup(8);
    assert(rs >= 0);

    static void nopRoundTrip(ref Uring io, ulong tag)
    {
        io.putWith!(
            (ref SubmissionEntry e, ulong t) { e.prepNop(); e.user_data = t; })(tag);
        auto sret = io.submit(1);
        assert(sret == 1);
        auto cqe = io.front;
        assert(cqe.user_data == tag);
        assert(cqe.res == 0);
        io.popFront();
    }
    nopRoundTrip(io, 1);

    // Grow to 32 SQEs / 64 CQEs.
    SetupParameters bigger;
    bigger.sq_entries = 32;
    bigger.cq_entries = 64;
    auto rg = io.resizeRings(bigger);
    if (rg == -EINVAL || rg == -EOPNOTSUPP) return;
    assert(rg == 0, "resizeRings grow");
    nopRoundTrip(io, 2);

    // Shrink back.
    SetupParameters smaller;
    smaller.sq_entries = 4;
    smaller.cq_entries = 8;
    auto rsh = io.resizeRings(smaller);
    assert(rsh == 0, "resizeRings shrink");
    nopRoundTrip(io, 3);
}

// `IORING_NOP_INJECT_RESULT`: the kernel sets `cqe.res` to the value the caller passed in
// `sqe.len`. Lets test code drive arbitrary error codes through the completion path. Linux
// 6.13+.
@("nop inject_result drives custom cqe.res")
unittest
{
    if (!checkKernelVersion(6, 13)) return;

    Uring io;
    auto res = io.setup();
    assert(res >= 0);

    enum INJECTED = 1234;
    io.putWith!(
        (ref SubmissionEntry e)
        {
            e.prepNop();
            e.nop_flags = IORING_NOP_INJECT_RESULT;
            e.len = INJECTED;
            e.user_data = 1;
        });
    auto sret = io.submit(0);
    assert(sret == 1);

    io.wait(1);
    auto cqe = io.front;
    scope (exit) io.popFront();
    if (cqe.res == -EINVAL || cqe.res == -EOPNOTSUPP)
        return; // older kernel without NOP flag support
    assert(cqe.res == INJECTED, "INJECT_RESULT should surface sqe.len in cqe.res");
    assert(cqe.user_data == 1);
}

// A NOP round-trip on a ring with SINGLE_ISSUER + DEFER_TASKRUN — confirms the flags reach
// the kernel correctly and don't break the basic submit/wait path. The combo is documented
// as requiring SINGLE_ISSUER for DEFER_TASKRUN to take effect.
@("single_issuer + defer_taskrun NOP round-trip")
unittest
{
    if (!checkKernelVersion(6, 1)) return;

    Uring io;
    auto res = io.setup(4, SetupFlags.SINGLE_ISSUER | SetupFlags.DEFER_TASKRUN);
    if (res == -EINVAL) return; // kernel without DEFER_TASKRUN — bail.
    assert(res >= 0, "setup with SINGLE_ISSUER | DEFER_TASKRUN");

    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 7; });
    auto sret = io.submit(1);
    assert(sret == 1);
    auto cqe = io.front;
    scope (exit) io.popFront();
    assert(cqe.res == 0);
    assert(cqe.user_data == 7);
}

@("failed setup closes nothing and leaves the Uring reusable")
unittest
{
    import core.sys.posix.fcntl : fcntl, F_GETFD;

    // fd 0 is the one a zeroed payload would close
    immutable fd0Open = () @trusted { return fcntl(0, F_GETFD); }() != -1;

    Uring io;
    assert(io.setup(0) == -EINVAL, "setup with 0 entries");
    {
        Uring other;
        assert(other.setup(1u << 31) == -EINVAL, "setup with too many entries");
    } // destructor of a Uring after a failed setup
    if (fd0Open) assert(() @trusted { return fcntl(0, F_GETFD); }() != -1, "fd 0 was closed");

    assert(io.setup(4) == 0, "setup after a failed one");
    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 1; });
    assert(io.submit(1) == 1);
    assert(io.front.user_data == 1 && io.front.res == 0);
    io.popFront();
}

@("setup rejects NO_MMAP and REGISTERED_FD_ONLY")
unittest
{
    // rings in caller memory (needed by REGISTERED_FD_ONLY) only through setupMem
    SetupParameters params;
    params.flags = SetupFlags.NO_MMAP;
    Uring io;
    assert(io.setup(4, params) == -EINVAL, "NO_MMAP");

    params.flags = SetupFlags.NO_MMAP | SetupFlags.REGISTERED_FD_ONLY;
    assert(io.setup(4, params) == -EINVAL, "NO_MMAP | REGISTERED_FD_ONLY");

    assert(io.setup(4, SetupFlags.REGISTERED_FD_ONLY) == -EINVAL, "REGISTERED_FD_ONLY");
}

@("no_sqarray NOP round-trip")
unittest
{
    if (!checkKernelVersion(6, 6)) return;

    Uring io;
    auto res = io.setup(4, SetupFlags.NO_SQARRAY);
    if (res == -EINVAL) return;
    assert(res >= 0, "setup(NO_SQARRAY)");

    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 1; });
    auto sret = io.submit(1);
    assert(sret == 1);
    auto cqe = io.front;
    scope (exit) io.popFront();
    assert(cqe.res == 0);
    assert(cqe.user_data == 1);
}

@("sq_rewind submits fresh entries from slot zero")
unittest
{
    if (!checkKernelVersion(7, 0)) return; // IORING_SETUP_SQ_REWIND

    Uring io;
    auto res = io.setup(4, SetupFlags.NO_SQARRAY | SetupFlags.SQ_REWIND);
    if (res == -EINVAL) return;
    assert(res >= 0, "setup(SQ_REWIND)");

    foreach (tag; 1UL .. 3UL)
    {
        io.putWith!(
            (ref SubmissionEntry e, ulong t)
            {
                e.prepNop();
                e.user_data = t;
            })(tag);
        auto sret = io.submit(1);
        assert(sret == 1);
        auto cqe = io.front;
        assert(cqe.res == 0);
        assert(cqe.user_data == tag);
        io.popFront();
    }
}

@("cqe_mixed advances over 32-byte CQEs")
unittest
{
    if (!checkKernelVersion(6, 18)) return;

    Uring io;
    auto res = io.setup(4, SetupFlags.CQE_MIXED);
    if (res == -EINVAL) return;
    assert(res >= 0, "setup(CQE_MIXED)");

    io.putWith!((ref SubmissionEntry e)
    {
        e.prepNop();
        e.nop_flags = IORING_NOP_CQE32;
        e.user_data = 1;
    });
    auto sret = io.submit(1);
    assert(sret == 1);

    auto cqe = io.front;
    if (cqe.res == -EINVAL || cqe.res == -EOPNOTSUPP)
    {
        io.popFront();
        return;
    }
    assert(cqe.res == 0);
    assert(cqe.user_data == 1);
    assert((cqe.flags & CQEFlags.F_32) != 0, "expected 32-byte CQE marker");
    io.popFront();
    assert(io.empty, "popFront must advance past both slots of a 32-byte CQE");

    io.putWith!((ref SubmissionEntry e)
    {
        e.prepNop();
        e.user_data = 2;
    });
    sret = io.submit(1);
    assert(sret == 1);
    cqe = io.front;
    scope (exit) io.popFront();
    assert(cqe.res == 0);
    assert(cqe.user_data == 2);
}

// Regression guard for the undersized CQ mmap on CQE32 rings: the kernel sizes the cqes area
// for 32-byte CQEs, so the mmap must be doubled. NO_SQARRAY is used so the cqes are the last
// thing in the single mmap region — otherwise the sq-array term of the size formula happens
// to cover the shortfall and hides the bug. Driving the CQ tail past a full ring wrap reads
// the high 32-byte slots; with the old (16-byte-scaled) mmap this faults.
@("cqe32 ring drains the full mapped cqe area")
unittest
{
    if (!checkKernelVersion(6, 6)) return; // IORING_SETUP_NO_SQARRAY

    Uring io;
    auto res = io.setup(1024, SetupFlags.CQE32 | SetupFlags.NO_SQARRAY);
    if (res == -EINVAL) return; // CQE32 / NO_SQARRAY unsupported on this host
    assert(res >= 0, "setup(CQE32)");

    enum total = 1024 * 3; // > one full wrap of the cq_entries (== 2*sq_entries) ring
    uint done;
    while (done < total)
    {
        uint batch = total - done < 256 ? total - done : 256;
        foreach (i; 0..batch)
            io.putWith!((ref SubmissionEntry e, ulong ud) { e.prepNop(); e.user_data = ud; })
                (cast(ulong)(done + i));
        auto sret = io.submit(batch);
        assert(sret == batch, "submit batch");
        foreach (i; 0..batch)
        {
            assert(!io.empty, "missing CQE");
            assert(io.front.res == 0, "nop res");
            io.popFront();
        }
        done += batch;
    }
}

// Regression guard: a wait carrying an io_uring_getevents_arg must set IORING_ENTER_EXT_ARG.
// Without it the kernel reads the pointer as a sigset_t and the enter fails with -EINVAL.
@("submitAndWaitMinTimeout drives the EXT_ARG getevents path")
unittest
{
    if (!checkKernelVersion(5, 11)) return; // EXT_ARG timespec wait

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "setup");

    // Empty ring: the wait must go through io_uring_enter with the getevents_arg; a 10ms
    // timeout makes it return cleanly. Pre-fix this returns -EINVAL instead of 0.
    KernelTimespec ts = { tv_sec: 0, tv_nsec: 10_000_000 };
    auto wr = io.submitAndWaitMinTimeout(1, ts, 0);
    // A valid EXT_ARG wait either gets a completion (0) or times out (-ETIME). Pre-fix the
    // missing IORING_ENTER_EXT_ARG flag made the kernel reject the call with -EINVAL.
    assert(wr == 0 || wr == -ETIME, "getevents_arg wait rejected — IORING_ENTER_EXT_ARG missing?");
}

@("submitAndWait passes the wait args on with nothing to submit")
unittest
{
    import core.sys.posix.unistd : alarm;

    if (!checkKernelVersion(5, 11)) return; // EXT_ARG timespec wait

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "setup");

    KernelTimespec ts = { tv_sec: 0, tv_nsec: 10_000_000 };
    io_uring_getevents_arg arg;
    arg.ts = cast(ulong)cast(void*)&ts;

    // empty SQ and CQ: without the timeout from `arg` this would wait forever
    alarm(10); // so that a regression fails instead of hanging the test run
    auto wr = io.submitAndWait(1, &arg);
    alarm(0);
    assert(wr == -ETIME);
}

@("wait with a signal mask")
unittest
{
    import core.sys.posix.signal : sigemptyset, sigset_t;
    import core.sys.posix.unistd : alarm;

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "setup");

    sigset_t mask;
    sigemptyset(&mask);
    KernelTimespec ts = { tv_sec: 0, tv_nsec: 20_000_000 };

    alarm(10); // so that a regression fails instead of hanging the test run
    scope (exit) alarm(0);

    // the mask goes with the submit: the call has to wait for the timeout to fire
    io.putWith!((ref SubmissionEntry e, ref KernelTimespec ts) { e.prepTimeout(ts); e.user_data = 1; })(ts);
    auto wr = io.submitAndWait(1, &mask);
    assert(wr == 1);
    assert(!io.empty);
    assert(io.front.user_data == 1);
    io.popFront();

    // and with the plain wait when there is nothing to submit
    io.putWith!((ref SubmissionEntry e, ref KernelTimespec ts) { e.prepTimeout(ts); e.user_data = 2; })(ts);
    assert(io.submit() == 1);
    wr = io.submitAndWait(1, &mask);
    assert(wr == 0);
    assert(!io.empty);
    assert(io.front.user_data == 2);
    io.popFront();

    // a typed null is a wait without arguments
    io.putWith!((ref SubmissionEntry e, ref KernelTimespec ts) { e.prepTimeout(ts); e.user_data = 3; })(ts);
    assert(io.submit() == 1);
    wr = io.submitAndWait(1, cast(io_uring_getevents_arg*)null);
    assert(wr == 0);
    assert(!io.empty);
    assert(io.front.user_data == 3);
    io.popFront();
}

@("submitAndWaitMinTimeout submits the pending SQEs")
unittest
{
    if (!checkKernelVersion(5, 11)) return; // EXT_ARG timespec wait

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "setup");

    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 7; });

    KernelTimespec ts = { tv_sec: 1, tv_nsec: 0 };
    auto wr = io.submitAndWaitMinTimeout(1, ts, 0);
    assert(wr == 1); // one submitted; -ETIME when it only waited
    assert(!io.empty);
    assert(io.front.user_data == 7);
    assert(io.front.res == 0);
    io.popFront();
}

// Regression guard: on CQE_MIXED rings head/tail count 16-byte slots, so a 32-byte CQE spans
// two. length() must report logical completions, not the raw slot span.
@("cqe_mixed length counts logical CQEs not slots")
unittest
{
    if (!checkKernelVersion(6, 18)) return;

    Uring io;
    auto res = io.setup(8, SetupFlags.CQE_MIXED);
    if (res == -EINVAL) return;
    assert(res >= 0, "setup(CQE_MIXED)");

    // two 32-byte CQEs + one 16-byte == 5 slots, but 3 logical completions
    foreach (ud; 0..3)
        io.putWith!((ref SubmissionEntry e, ulong u)
        {
            e.prepNop();
            if (u < 2) e.nop_flags = IORING_NOP_CQE32;
            e.user_data = u;
        })(cast(ulong)ud);
    auto sret = io.submit(3);
    assert(sret == 3, "submit");

    if (io.front.res == -EINVAL || io.front.res == -EOPNOTSUPP)
    {
        foreach (_; 0..3) io.popFront();
        return; // 32-byte NOP CQEs unsupported on this host
    }
    assert(io.length == 3, "length must count logical CQEs, not 16-byte slots");

    foreach (_; 0..3) io.popFront();
    assert(io.empty, "all CQEs consumed");
}

// Regression guard: a malformed SQE makes the kernel stop a batch mid-way. On a SQ_REWIND ring
// the kernel rewinds its head, so the SQEs past the bad one must be kept for the next submit —
// pre-fix submitted() reset localTail to 0 and dropped them.
@("SQ_REWIND keeps unsubmitted SQEs after a partial submit")
unittest
{
    if (!checkKernelVersion(7, 0)) return; // IORING_SETUP_SQ_REWIND

    Uring io;
    auto res = io.setup(8, SetupFlags.SQ_REWIND | SetupFlags.NO_SQARRAY);
    if (res == -EINVAL) return; // SQ_REWIND unsupported
    assert(res >= 0, "setup(SQ_REWIND|NO_SQARRAY)");

    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 1; });
    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.opcode = cast(Operation)0xFF; e.user_data = 2; });
    io.putWith!((ref SubmissionEntry e) { e.prepNop(); e.user_data = 3; });

    auto first = io.submit();
    assert(first > 0 && first < 3, "kernel should stop the batch at the malformed SQE");

    io.wait(1);
    while (!io.empty) io.popFront();

    // the trailing good NOP must still be queued; pre-fix it was lost
    auto second = io.submit();
    assert(second == 1, "the SQE after the malformed one must survive the partial submit");
    io.wait(1);
    assert(io.front.user_data == 3, "leftover NOP completes");
    io.popFront();
}

@("putWith clears a reused SQE slot before calling the callback")
unittest
{
    Uring io;
    auto res = io.setup(2);
    assert(res >= 0, "setup");

    foreach (ud; 0UL .. 2UL)
        io.putWith!((ref SubmissionEntry e, ulong u) { e.prepNop(); e.user_data = u; })(ud);
    assert(io.submit(2) == 2);
    foreach (_; 0 .. 2) io.popFront();

    auto bytes = io.debugSubmissionSlotBytes(0);
    foreach (ref b; bytes) b = 0xA5;

    io.putWith!((ref SubmissionEntry e)
    {
        e.opcode = Operation.NOP;
        e.fd = -1;
        e.user_data = 7;
    });

    auto sqe = cast(const SubmissionEntry*)io.debugSubmissionSlotBytes(0).ptr;
    assert((*sqe).opcode == Operation.NOP, "opcode");
    assert((*sqe).fd == -1, "fd");
    assert((*sqe).user_data == 7, "user_data");
    assert((*sqe).flags == SubmissionEntryFlags.NONE, "stale flags must be cleared");
    assert((*sqe).ioprio == 0, "stale ioprio must be cleared");
    assert((*sqe).addr == 0, "stale addr must be cleared");
    assert((*sqe).addr3 == 0, "stale addr3 must be cleared");
}

@("put(custom op) clears a reused SQE slot before fill")
unittest
{
    static struct MinimalNop
    {
        Operation opcode;
        int fd;
        ulong user_data;
    }

    Uring io;
    auto res = io.setup(2);
    assert(res >= 0, "setup");

    foreach (ud; 0UL .. 2UL)
        io.putWith!((ref SubmissionEntry e, ulong u) { e.prepNop(); e.user_data = u; })(ud);
    assert(io.submit(2) == 2);
    foreach (_; 0 .. 2) io.popFront();

    auto bytes = io.debugSubmissionSlotBytes(0);
    foreach (ref b; bytes) b = 0x5A;

    MinimalNop op = { opcode: Operation.NOP, fd: -1, user_data: 11 };
    io.put(op);

    auto sqe = cast(const SubmissionEntry*)io.debugSubmissionSlotBytes(0).ptr;
    assert((*sqe).opcode == Operation.NOP, "opcode");
    assert((*sqe).fd == -1, "fd");
    assert((*sqe).user_data == 11, "user_data");
    assert((*sqe).flags == SubmissionEntryFlags.NONE, "stale flags must be cleared");
    assert((*sqe).ioprio == 0, "stale ioprio must be cleared");
    assert((*sqe).addr == 0, "stale addr must be cleared");
    assert((*sqe).addr3 == 0, "stale addr3 must be cleared");
}
