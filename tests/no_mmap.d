module tests.no_mmap;

import during;
import tests.base;

import core.stdc.string : memset;
import core.sys.linux.errno;
import core.sys.posix.sys.mman;
import core.sys.posix.unistd : sysconf, usleep, _SC_PAGESIZE;

// Rings in caller memory (setupMem, IORING_SETUP_NO_MMAP). Linux 6.5 and 6.6 take only one page
// per region, 6.7 - 6.9 physically contiguous pages: multi-page regions are tested from 6.10.

private size_t pageSize() @trusted { return cast(size_t)sysconf(_SC_PAGESIZE); }

private size_t pageRound(size_t n) @safe { return (n + pageSize - 1) / pageSize * pageSize; }

// Anonymous mapping of `len` bytes filled with 0xFF and followed by a PROT_NONE guard page.
// Release with `unmapGuarded`.
private void[] mapGuarded(size_t len) @trusted
{
    auto p = mmap(null, len + pageSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(p != MAP_FAILED, "mmap failed");
    assert(mprotect(p + len, pageSize, PROT_NONE) == 0, "mprotect failed");
    memset(p, 0xFF, len);
    return p[0 .. len];
}

private void unmapGuarded(void[] mem) @trusted
{
    munmap(mem.ptr, mem.length + pageSize);
}

private bool allFF(const(void)[] mem) @trusted
{
    foreach (b; cast(const(ubyte)[])mem) if (b != 0xFF) return false;
    return true;
}

private void nopRoundTrip(ref Uring io, ulong data)
{
    io.putWith!((ref SubmissionEntry e, ulong d) { e.prepNop(); e.user_data = d; })(data);
    assert(io.submit(1) == 1, "submit");
    assert(!io.empty, "no completion");
    assert(io.front.user_data == data && io.front.res == 0, "wrong completion");
    io.popFront();
}

@("setupMem NOP round-trip over memory filled with 0xFF")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    immutable size = ringMemSize(4);
    assert(size == 2 * pageSize, "one page for SQEs, one for the rings");
    auto mem = mapGuarded(size + pageSize); // a page more: must stay untouched
    scope (exit) unmapGuarded(mem);

    SetupParameters params;
    Uring io;
    auto r = io.setupMem(4, params, mem);
    assert(r == size, "setupMem returns the bytes used");
    assert(allFF(mem[size .. $]), "setupMem wrote behind the bytes it used");
    assert(io.params.flags & SetupFlags.NO_MMAP, "NO_MMAP");
    assert(io.params.sq_off.user_addr == cast(size_t)mem.ptr, "SQEs first");
    assert(io.params.cq_off.user_addr == cast(size_t)mem.ptr + pageSize, "rings on the next page");
    assert(io.params.sq_entries == 4 && io.params.cq_entries == 8);

    // the 0xFF the kernel doesn't clear before Linux 6.19 must not leak into the ring state
    assert(io.empty && io.length == 0 && !io.overflow && !io.dropped, "stale ring header");
    assert(io.capacity == 4, "stale SQ head / tail");
    foreach (i; 0 .. 20) nopRoundTrip(io, i + 1); // wraps SQ and CQ
}

@("setupMem memory stays mapped after the last Uring copy is gone")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    immutable size = ringMemSize(4);
    auto mem = mapGuarded(size);
    scope (exit) unmapGuarded(mem);

    {
        SetupParameters params;
        Uring io;
        assert(io.setupMem(4, params, mem) == size);
        {
            Uring copy = io;
            nopRoundTrip(copy, 1);
        }
        nopRoundTrip(io, 2);
    }

    // still mapped (msync fails with ENOMEM on unmapped memory) and writable
    assert(msync(mem.ptr, size, MS_ASYNC) == 0, "memory was unmapped");
    memset(mem.ptr, 0xAB, size);
    assert((cast(const(ubyte)[])mem)[size - 1] == 0xAB);
}

@("setupMem two rings packed into one buffer")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    immutable size = ringMemSize(4);
    auto mem = mapGuarded(2 * size + pageSize);
    scope (exit) unmapGuarded(mem);

    SetupParameters params;
    Uring io1, io2;
    immutable r1 = io1.setupMem(4, params, mem);
    assert(r1 == size, "first ring");
    immutable r2 = io2.setupMem(4, params, mem[r1 .. $]);
    assert(r2 == size, "second ring");
    assert(allFF(mem[r1 + r2 .. $]), "wrote behind the second ring");

    // SQ of 4 and CQ of 8 entries: 20 rounds of 3 wrap both several times
    foreach (round; 0 .. 20)
    {
        foreach (ring; 0 .. 2)
        {
            Uring* io = ring == 0 ? &io1 : &io2;
            foreach (k; 0 .. 3)
                io.putWith!((ref SubmissionEntry e, ulong d) { e.prepNop(); e.user_data = d; })(
                    (cast(ulong)ring << 32) | (round * 3 + k));
            assert(io.submit(3) == 3);
            foreach (k; 0 .. 3)
            {
                assert(!io.empty);
                assert(io.front.user_data == ((cast(ulong)ring << 32) | (round * 3 + k)), "wrong ring or order");
                assert(io.front.res == 0);
                io.popFront();
            }
        }
    }
}

@("setupMem exact-size regions followed by a guard page")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    static struct Case { uint entries; SetupFlags flags; uint cqEntries; ubyte minor; }
    // minor: Linux 6.<minor> needed (6.6 NO_SQARRAY); regions over one page need 6.10
    static immutable Case[] cases = [
        Case(1),
        Case(4),
        Case(4, SetupFlags.SQE128),
        Case(4, SetupFlags.CQE32),
        Case(3, SetupFlags.CQSIZE, 13), // 4 SQ, 16 CQ entries
        Case(4, SetupFlags.NO_SQARRAY, 0, 6),
        Case(4, SetupFlags.CQE32 | SetupFlags.SQE128 | SetupFlags.NO_SQARRAY, 0, 6),
        Case(64),                                       // rings 2368 B
        Case(128, SetupFlags.NO_SQARRAY, 0, 6),         // rings 4160 B: the header needs a page
        Case(128, SetupFlags.CQE32),
        Case(256),
        Case(32, SetupFlags.CQSIZE | SetupFlags.SQE128, 1000),
    ];

    foreach (c; cases)
    {
        if (!checkKernelVersion(6, c.minor)) continue;
        SetupParameters params;
        params.flags = c.flags;
        params.cq_entries = c.cqEntries;
        immutable size = ringMemSize(c.entries, params);
        assert(size > 0);
        if (size > 2 * pageSize && !checkKernelVersion(6, 10)) continue;

        auto mem = mapGuarded(size);
        scope (exit) unmapGuarded(mem);
        Uring io;
        assert(io.setupMem(c.entries, params, mem) == size, "setupMem");
        assert((io.params.flags & (c.flags | SetupFlags.NO_MMAP)) == (c.flags | SetupFlags.NO_MMAP));
        if (c.cqEntries == 13) assert(io.params.cq_entries == 16, "CQSIZE rounded up");
        foreach (i; 0 .. io.params.cq_entries + 3) nopRoundTrip(io, i + 1);
    }
}

@("setupMem with separate regions")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    // rings below the SQEs, each region exact size with a guard page behind
    auto rings = mapGuarded(pageSize);
    scope (exit) unmapGuarded(rings);
    auto sqes = mapGuarded(pageSize);
    scope (exit) unmapGuarded(sqes);

    SetupParameters params;
    params.flags = SetupFlags.CQE32;
    Uring io;
    assert(io.setupMem(8, params, sqes, rings) == 0, "setupMem");
    assert(io.params.sq_off.user_addr == cast(size_t)sqes.ptr);
    assert(io.params.cq_off.user_addr == cast(size_t)rings.ptr);
    foreach (i; 0 .. 40) nopRoundTrip(io, i + 1);

    // the sizes of the two regions
    size_t sqesSize, ringsSize;
    assert(ringMemSize(8, params, sqesSize, ringsSize) == 2 * pageSize);
    assert(sqesSize == pageSize && ringsSize == pageSize);

    // a page of SQEs (64 with 4K pages): they still fit their page, the rings
    // (2 * (64 + 2 * n * 16) + n * 4) don't
    immutable n = cast(uint)(pageSize / 64);
    Uring io2;
    assert(ringMemSize(n, params, sqesSize, ringsSize) == 3 * pageSize);
    assert(sqesSize == pageSize && ringsSize == 2 * pageSize);
    assert(io2.setupMem(n, params, sqes, rings) == -ENOMEM);
}

@("setupMem rejects bad memory and arguments before the syscall")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    immutable size = ringMemSize(4);
    auto mem = mapGuarded(size + pageSize);
    scope (exit) unmapGuarded(mem);

    SetupParameters params;
    Uring io;
    int call(uint entries, void[] m) { return io.setupMem(entries, params, m); }
    int call2(void[] s, void[] r) { return io.setupMem(4, params, s, r); }

    assert(call(4, mem[0 .. size - 1]) == -ENOMEM, "too short");
    assert(call(4, mem[1 .. size + 1]) == -EINVAL, "unaligned");
    assert(call(4, null) == -EFAULT, "null");
    assert(call(0, mem) == -EINVAL, "0 entries");
    assert(call(40_000, mem) == -EINVAL, "too many entries");
    assert(call2(mem[0 .. pageSize], mem[0 .. pageSize]) == -EINVAL, "overlapping regions");
    assert(call2(mem[0 .. pageSize - 1], mem[pageSize .. $]) == -ENOMEM, "short SQE region");
    assert(call2(mem[0 .. pageSize], mem[pageSize + 64 .. $]) == -EINVAL, "unaligned rings");
    params.flags = SetupFlags.CQSIZE; // without cq_entries
    assert(call(4, mem) == -EINVAL, "CQSIZE without cq_entries");
    assert(allFF(mem), "memory written by a rejected call");

    // refused by the kernel (after the memory was zeroed): flags that exclude each other,
    // or CQE_MIXED unknown to the kernel
    params.flags = SetupFlags.CQE32 | SetupFlags.CQE_MIXED;
    assert(call(4, mem) == -EINVAL, "CQE32 | CQE_MIXED");

    // nothing is attached to the Uring after these
    params.flags = SetupFlags.NONE;
    assert(call(4, mem) == size, "setupMem after the rejected ones");
    nopRoundTrip(io, 1);
}

@("setupMem SQPOLL ring")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    SetupParameters params;
    params.flags = SetupFlags.SQPOLL;
    params.sq_thread_idle = 10; // ms
    immutable size = ringMemSize(4, params);
    auto mem = mapGuarded(size); // 0xFF: the poll thread must not see it as SQ tail
    scope (exit) unmapGuarded(mem);

    Uring io;
    immutable r = io.setupMem(4, params, mem);
    if (r == -EPERM || r == -EACCES) return; // SQPOLL refused on this host
    assert(r == size, "setupMem(SQPOLL)");

    foreach (i; 0 .. 6)
    {
        if (i == 3) usleep(50_000); // let the thread go to sleep
        io.putWith!((ref SubmissionEntry e, ulong d) { e.prepNop(); e.user_data = d; })(i);
        assert(io.submit() >= 1); // the kernel thread may not have released the previous entry yet
        foreach (_; 0 .. 2000) // up to 2 s
        {
            if (!io.empty) break;
            usleep(1000);
        }
        assert(!io.empty, "SQPOLL thread didn't process the request");
        assert(io.front.user_data == i && io.front.res == 0);
        io.popFront();
    }
    assert(!io.dropped);
}

@("resizeRings is refused on setupMem rings")
unittest
{
    if (!checkKernelVersion(6, 5)) return;

    immutable size = ringMemSize(4);
    auto mem = mapGuarded(size);
    scope (exit) unmapGuarded(mem);
    // memory for the resized rings, so that the kernel (6.13+) would accept the resize
    size_t sqesSize, ringsSize;
    SetupParameters plain;
    immutable newSize = ringMemSize(8, plain, sqesSize, ringsSize);
    auto newMem = mapGuarded(newSize);
    scope (exit) unmapGuarded(newMem);
    memset(newMem.ptr, 0, newSize);

    SetupParameters params;
    params.flags = SetupFlags.SINGLE_ISSUER | SetupFlags.DEFER_TASKRUN; // needed for a resize
    Uring io;
    assert(io.setupMem(4, params, mem) == size);
    SetupParameters np;
    np.sq_entries = 8;
    np.cq_entries = 16;
    np.sq_off.user_addr = cast(size_t)newMem.ptr;
    np.cq_off.user_addr = cast(size_t)newMem.ptr + sqesSize;
    assert(io.resizeRings(np) == -EINVAL);
    assert(io.params.cq_off.user_addr == cast(size_t)mem.ptr + pageSize, "ring moved");
    nopRoundTrip(io, 1);
}

@("ringMemSize")
unittest
{
    assert(ringMemSize(0) == 0);
    assert(ringMemSize(4, SetupFlags.REGISTERED_FD_ONLY) == ringMemSize(4));
    assert(ringMemSize(4, SetupFlags.CQSIZE) == 0, "CQSIZE needs cq_entries");
    assert(ringMemSize(40_000) == 0);
    assert(ringMemSize(40_000, SetupFlags.CLAMP) == ringMemSize(32_768));
    assert(ringMemSize(1, SetupFlags.SQE_MIXED) == 0);
    assert(ringMemSize(3) == ringMemSize(4));
    assert(ringMemSize(4) == 2 * pageSize);
    assert(ringMemSize(4, SetupFlags.NO_MMAP) == ringMemSize(4));

    // SQEs + header, CQEs and SQ array (x86-64: 64 B header, 64 B alignment)
    assert(ringMemSize(128) == pageRound(128 * 64) + pageRound(64 + 256 * 16 + 128 * 4));
    assert(ringMemSize(128, SetupFlags.NO_SQARRAY) == pageRound(128 * 64) + pageRound(64 + 256 * 16));
    assert(ringMemSize(128, SetupFlags.SQE128 | SetupFlags.CQE32)
        == pageRound(128 * 128) + pageRound(2 * (64 + 256 * 16) + 128 * 4));

    SetupParameters params;
    params.flags = SetupFlags.CQSIZE;
    params.cq_entries = 8;
    assert(ringMemSize(16, params) == 0, "CQ smaller than SQ");
    params.cq_entries = 100_000;
    assert(ringMemSize(16, params) == 0);
    params.flags |= SetupFlags.CLAMP;
    assert(ringMemSize(16, params) == pageRound(16 * 64) + pageRound(64 + 65_536 * 16 + 16 * 4));
}
