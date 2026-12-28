/**
 * Simple idiomatic dlang wrapper around linux io_uring
 * (see: https://kernel.dk/io_uring.pdf) asynchronous API.
 */
module during;

version(linux):

public import during.io_uring;
import during.openat2;

import core.atomic : MemoryOrder;
debug import core.stdc.stdio;
import core.stdc.stdlib;
import core.sys.linux.epoll;
import core.sys.linux.errno;
import core.sys.linux.sched;
import core.sys.linux.sys.mman;
import core.sys.linux.unistd;
import core.sys.posix.fcntl;
import core.sys.posix.signal;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.types;
import core.sys.posix.sys.uio;
import core.stdc.string : memset;
import std.algorithm.comparison : among;
import std.traits : Unqual;

nothrow @nogc:

/**
 * Setup new instance of io_uring into provided `Uring` structure.
 *
 * Params:
 *     uring = `Uring` structure to be initialized (must not be already initialized)
 *     entries = Number of entries to initialize uring with
 *     flags = `SetupFlags` to use to initialize uring.
 *
 * Returns: On succes it returns 0, `-errno` otherwise.
 */
int setup(ref Uring uring, uint entries = 128, SetupFlags flags = SetupFlags.NONE) @safe
{
    SetupParameters params;
    params.flags = flags;
    return setup(uring, entries, params);
}

/**
 * Setup new instance of io_uring into provided `Uring` structure.
 *
 * Params:
 *     uring = `Uring` structure to be initialized (must not be already initialized)
 *     entries = Number of entries to initialize uring with
 *     params = `SetupParameters` to use to initialize uring.
 *
 * Returns: On succes it returns 0, `-errno` otherwise.
 */
int setup(ref Uring uring, uint entries, ref const SetupParameters params) @safe
{
    assert(uring.payload is null, "Uring is already initialized");
    if (params.flags & (SetupFlags.NO_MMAP | SetupFlags.REGISTERED_FD_ONLY))
        return -EINVAL; // NO_MMAP rings: see setupMem

    return () @trusted { return setupRing(uring, entries, params, null, null); }();
}

/**
 * Setup new instance of io_uring with its rings in memory provided by the caller
 * (`IORING_SETUP_NO_MMAP`, set by this function) instead of memory mapped from the kernel.
 *
 * `mem` holds the SQE array first, then (from the next page) the SQ and CQ rings; needs
 * `ringMemSize(entries, params)` bytes. The memory must be page aligned, writable, of a kind
 * the kernel can pin (anonymous, memfd / shm, hugetlb or heap memory; shared mappings of
 * regular files are refused with `-EFAULT`), used by nothing else and stay mapped as long as
 * any copy of `uring` exists. The bytes used are zeroed before the kernel is asked, so their
 * content is lost also when the call fails after that.
 *
 * The memory is never unmapped by this library. After the last copy of `uring` is gone,
 * unmapping it is always safe (the kernel keeps its pages pinned as long as it needs them),
 * but reusing the bytes for something else is not: the ring is torn down asynchronously
 * (requests in flight, a ring fd registered with `registerRingFd`, the `SQPOLL` thread) and
 * the kernel can still write to it for a while.
 *
 * Upstream Linux 6.5 and 6.6 accept only one page per region (SQEs and rings), 6.7 - 6.9
 * only physically contiguous pages (e.g. a huge page); from 6.10 any pages. Linux 6.14 - 7.2
 * count the pages against `RLIMIT_MEMLOCK` (unless `CAP_IPC_LOCK`).
 * `Uring.resizeRings` isn't supported on these rings.
 *
 * With `SetupFlags.REGISTERED_FD_ONLY` (`IORING_SETUP_REGISTERED_FD_ONLY`) the ring gets no fd,
 * only an index in the calling thread's table of registered rings (16 per thread, shared with
 * `Uring.registerRingFd`; `-EBUSY` when it is full). Such a ring is bound to that thread: on
 * other threads the calls that enter the kernel or register return `-EBADF` (`probe()` in its
 * `error`; `wait` can still return 0 when the completions are already there, and
 * queued entries stay in the queue for the owner thread). Forked children can't use it.
 * `Uring.fd` is -1, so the ring can't be polled or be the target of `MSG_RING`;
 * `Uring.registerRingFd` returns `-EEXIST` and `Uring.unregisterRingFd` `-EINVAL`.
 * The ring and its index are released when the last copy of `uring` is destroyed on the thread
 * that set it up. That is best effort: when registration restrictions forbid
 * `IORING_UNREGISTER_RING_FDS`, or the last copy is destroyed on another thread, the ring (with
 * `SQPOLL` also its thread) lives until the owner thread exits, and `mem` must not be reused or
 * freed before that.
 *
 * Params:
 *     uring = `Uring` structure to be initialized (must not be already initialized)
 *     entries = Number of entries to initialize uring with
 *     params = `SetupParameters` to use to initialize uring
 *     mem = memory for the SQEs and the rings
 *
 * Returns: On success the number of bytes of `mem` used (more rings can follow behind them),
 *          `-errno` otherwise: `-EINVAL` for invalid entries or flags or unaligned `mem`,
 *          `-ENOMEM` when `mem` is too short, `-EFAULT` for `null` or memory the kernel can't
 *          pin, `-EOVERFLOW` for `SQE_MIXED` / `CQE_MIXED` with a single entry, and whatever
 *          else `io_uring_setup` fails with.
 *
 * C API: `io_uring_queue_init_mem` (liburing)
 *
 * Note: Available from Linux 6.5 (also `REGISTERED_FD_ONLY`)
 */
int setupMem(ref Uring uring, uint entries, ref const SetupParameters params, void[] mem) @system
{
    assert(uring.payload is null, "Uring is already initialized");
    RingMemLayout l;
    auto r = ringMemLayout(entries, params, l);
    if (r < 0) return r;
    r = checkRingMem(mem, l.sqesSize + l.ringsSize);
    if (r < 0) return r;

    memset(mem.ptr, 0, l.sqesSize + l.ringsSize);
    r = setupRing(uring, entries, params, mem[0 .. l.sqesSize],
        mem[l.sqesSize .. l.sqesSize + l.ringsSize]);
    return r < 0 ? r : cast(int)(l.sqesSize + l.ringsSize);
}

/**
 * Same as above with separate regions for the SQE array (`sqes`, `sq_off.user_addr`) and the
 * SQ and CQ rings (`rings`, `cq_off.user_addr`). Each must be page aligned and at least as
 * long as its size from `ringMemSize(entries, params, sqesSize, ringsSize)`.
 *
 * Returns: On success 0, `-errno` otherwise (`-EINVAL` also for overlapping regions).
 */
int setupMem(ref Uring uring, uint entries, ref const SetupParameters params,
    void[] sqes, void[] rings) @system
{
    assert(uring.payload is null, "Uring is already initialized");
    RingMemLayout l;
    auto r = ringMemLayout(entries, params, l);
    if (r < 0) return r;
    r = checkRingMem(sqes, l.sqesSize);
    if (r == 0) r = checkRingMem(rings, l.ringsSize);
    if (r < 0) return r;
    if (sqes.ptr < rings.ptr + l.ringsSize && rings.ptr < sqes.ptr + l.sqesSize) return -EINVAL;

    memset(sqes.ptr, 0, l.sqesSize);
    memset(rings.ptr, 0, l.ringsSize);
    return setupRing(uring, entries, params, sqes[0 .. l.sqesSize], rings[0 .. l.ringsSize]);
}

/**
 * Number of bytes the one buffer `setupMem` needs (and returns) for these entries and setup
 * parameters (flags and, with `SetupFlags.CQSIZE`, `cq_entries`), 0 when the entries or the
 * flags that decide the size are invalid (other combinations the kernel refuses still get a
 * size). `sqesSize` and `ringsSize` are its two page rounded parts, the sizes of the regions
 * of the two region `setupMem`.
 *
 * Asks the running kernel for the size of the rings header where it can tell
 * (`IO_URING_QUERY_SCQ`, Linux 6.19).
 *
 * C API: like `io_uring_memory_size_params` / `io_uring_memory_size` (liburing), but sized as
 * the kernel's `rings_size()`
 */
size_t ringMemSize(uint entries, ref const SetupParameters params) @safe
{
    size_t sqesSize, ringsSize;
    return ringMemSize(entries, params, sqesSize, ringsSize);
}

/// ditto
size_t ringMemSize(uint entries, ref const SetupParameters params,
    out size_t sqesSize, out size_t ringsSize) @safe
{
    RingMemLayout l;
    if (ringMemLayout(entries, params, l) < 0) return 0;
    sqesSize = l.sqesSize;
    ringsSize = l.ringsSize;
    return l.sqesSize + l.ringsSize;
}

/// ditto
size_t ringMemSize(uint entries, SetupFlags flags = SetupFlags.NONE) @safe
{
    SetupParameters params;
    params.flags = flags;
    return ringMemSize(entries, params);
}

// Shared by `setup` and `setupMem`: `sqes` and `rings` are the caller's memory (checked and
// zeroed) of a NO_MMAP ring, null otherwise.
private int setupRing(ref Uring uring, uint entries, ref const SetupParameters params,
    void[] sqes, void[] rings) @system
{
    uring.payload = cast(UringDesc*)calloc(1, UringDesc.sizeof);
    if (uring.payload is null) return -errno;

    uring.payload.fd = -1; // nothing to close until io_uring_setup succeeds
    uring.payload.enterFd = -1;
    uring.payload.params = params;
    uring.payload.refs = 1;
    if (rings.ptr !is null)
    {
        uring.payload.appMem = true;
        uring.payload.params.flags |= SetupFlags.NO_MMAP;
        uring.payload.params.sq_off.user_addr = cast(size_t)sqes.ptr;
        uring.payload.params.cq_off.user_addr = cast(size_t)rings.ptr;
    }
    auto r = io_uring_setup(entries, uring.payload.params);
    if (r < 0)
    {
        r = -errno; // before dispose() can clobber it
        dispose(uring);
        return r;
    }

    if (params.flags & SetupFlags.REGISTERED_FD_ONLY)
    {
        // r is an index in this thread's table, no fd: set before anything can fail, so that
        // dispose() unregisters it (and so destroys the ring)
        uring.payload.enterFd = r;
        uring.payload.regRing = true;
        uring.payload.setOwner();
    }
    else
    {
        uring.payload.fd = r;
        uring.payload.enterFd = r; // until/unless registerRingFd() swaps in a registered index
    }

    // the layout the kernel uses must fit the caller's memory before anything touches it
    if (rings.ptr !is null && !ringMemFits(uring.payload.params, sqes, rings))
        r = -ENOMEM;
    else
        r = uring.payload.mapRings();
    if (r < 0)
    {
        dispose(uring);
        return r;
    }

    // debug printf("uring(%d): setup\n", uring.payload.fd);

    return 0;
}

/**
 * Simplified wrapper around `io_uring_probe` that is used to check what io_uring operations current
 * kernel is actually supporting.
 */
struct Probe
{
    static assert (Operation.max < 128, "Needs to be adjusted");
    private
    {
        io_uring_probe probe;
        io_uring_probe_op[128] ops;
        int err;
    }

    const @safe pure nothrow @nogc:

    /// Is operation supported?
    bool isSupported(Operation op)
    in (op <= Operation.max, "Invalid operation")
    {
        if (op > probe.last_op) return false;
        assert(ops[op].op == op, "Operations differs");
        return (ops[op].flags & IO_URING_OP_SUPPORTED) != 0;
    }

    /// Error code when we fail to get `Probe`.
    @property int error() { return err; }

    /// `true` if probe was sucesfully retrieved.
    T opCast(T)() if (is(T == bool)) { return err == 0; }
}

/// Probes supported operations on a temporary created uring instance
Probe probe() @safe nothrow @nogc
{
    Uring io;
    immutable ret = io.setup(2);
    if (ret < 0) {
        Probe res;
        res.err = ret;
        return res;
    }

    return io.probe();
}

/**
 * Owns page-aligned memory suitable for `Uring.registerWaitReg`.
 *
 * The kernel pins wait-registration regions by page. This helper allocates anonymous mmap
 * storage sized to whole pages while exposing only the requested number of
 * `io_uring_reg_wait` entries via `entries`.
 */
struct WaitRegRegion
{
    // owned mapping is private so callers can't reslice it and break `release()`
    private io_uring_reg_wait[] _entries;
    private size_t mappingSize;
    int error;

    @disable this(this);

    ~this() @trusted nothrow @nogc
    {
        release();
    }

    /// Usable wait entries (`count` passed to `allocWaitRegRegion`).
    inout(io_uring_reg_wait)[] entries() inout @safe pure nothrow @nogc return
    {
        return _entries;
    }

    void release() @trusted nothrow @nogc
    {
        if (_entries.ptr is null) return;
        munmap(_entries.ptr, mappingSize);
        _entries = null;
        mappingSize = 0;
    }

    size_t mappingBytes() const @safe pure nothrow @nogc
    {
        return mappingSize;
    }

    T opCast(T)() const @safe pure nothrow @nogc
        if (is(T == bool))
    {
        return _entries.ptr !is null;
    }
}

/**
 * Allocate a wait-registration region with `count` usable entries.
 *
 * Returns a `WaitRegRegion` with `error == 0` on success. On failure `entries` is empty and
 * `error` contains `-errno` (or `-EINVAL` for invalid input).
 */
WaitRegRegion allocWaitRegRegion(size_t count) @trusted
{
    WaitRegRegion region;
    if (count == 0)
    {
        region.error = -EINVAL;
        return region;
    }

    immutable pageSize = systemPageSize();
    if (pageSize == 0 || count > size_t.max / io_uring_reg_wait.sizeof)
    {
        region.error = -EINVAL;
        return region;
    }

    immutable bytes = roundUpToPage(count * io_uring_reg_wait.sizeof, pageSize);
    if (bytes == 0)
    {
        region.error = -EINVAL;
        return region;
    }

    auto ptr = mmap(null, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (ptr == MAP_FAILED)
    {
        region.error = -errno;
        return region;
    }

    region._entries = (cast(io_uring_reg_wait*)ptr)[0 .. count];
    region.mappingSize = bytes;
    return region;
}

/**
 * Main entry point to work with io_uring.
 *
 * It hides `SubmissionQueue` and `CompletionQueue` behind standard range interface.
 * We put in `SubmissionEntry` entries and take out `CompletionEntry` entries.
 *
 * Use predefined `prepXX` methods to fill required fields of `SubmissionEntry` before `put` or during `putWith`.
 *
 * Note: `prepXX` functions doesn't touch previous entry state, just fills in operation properties. This is because for
 * less error prone interface it is cleared automatically when prepared using `putWith`. So when using on own `SubmissionEntry`
 * (outside submission queue), that would be added to the submission queue using `put`, be sure its cleared if it's
 * reused for multiple operations.
 */
struct Uring
{
    nothrow @nogc:

    private UringDesc* payload;

    /**
     * Copy constructor. A copy of an `Uring` that isn't initialized isn't initialized either.
     *
     * It is `inout`, so that structs with an `Uring` member are copyable without a copy
     * constructor of their own (the one the compiler generates for them is `inout`).
     */
    this(ref return scope inout Uring rhs) inout @trusted pure
    {
        if (rhs.payload is null) return;
        // debug printf("uring(%d): copy\n", rhs.payload.fd);
        this.payload = rhs.payload;
        (cast(UringDesc*)rhs.payload).refs++; // the reference count isn't part of the handle's constness
    }

    /// Destructor
    ~this() @safe
    {
        dispose(this);
    }

    /// Probes supported operations
    Probe probe() @safe
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        Probe res;
        immutable ret = () @trusted { return payload.doRegister(
            RegisterOpCode.REGISTER_PROBE,
            cast(void*)&res.probe, res.ops.length
        ); }();
        if (ret < 0) res.err = ret;
        return res;
    }

    /// Native io_uring file descriptor, -1 for a ring set up with `SetupFlags.REGISTERED_FD_ONLY`
    /// (it has none)
    int fd() const @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.fd;
    }

    /// io_uring parameters
    SetupParameters params() const @safe pure return
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.params;
    }

    /// Check if there is some `CompletionEntry` to process.
    bool empty() const @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.cq.empty;
    }

    /// Check if there is space for another `SubmissionEntry` to submit.
    bool full() const @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.sq.full;
    }

    /// Available space in submission queue before it becomes full
    size_t capacity() const @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.sq.capacity;
    }

    /// Number of entries in completion queue
    size_t length() const @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.cq.length;
    }

    /// Peek at a pending CQE by index without consuming it (for diagnostics).
    /// Index 0 = front (oldest unprocessed), up to length()-1.
    ref const(CompletionEntry) peekAt(size_t i) const @safe pure return
    in (payload !is null, "Uring hasn't been initialized yet")
    in (i < payload.cq.length, "peekAt index out of range")
    {
        return payload.cq.peekAt(i);
    }

    /// Get first `CompletionEntry` from cq ring
    ref CompletionEntry front() @safe pure return
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.cq.front;
    }

    /// Move to next `CompletionEntry`
    void popFront() @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.cq.popFront;
    }

    /**
     * Adds new entry to the `SubmissionQueue`.
     *
     * Note that this just adds entry to the queue and doesn't advance the tail
     * marker kernel sees. For that `finishSq()` is needed to be called next.
     *
     * Also note that to actually enter new entries to kernel,
     * it's needed to call `submit()`.
     *
     * Params:
     *     FN    = Function to fill next entry in queue by `ref` (should be faster).
     *             It is expected to be in a form of `void function(ARGS)(ref SubmissionEntry, auto ref ARGS)`.
     *             Note that in this case queue entry is cleaned first before function is called.
     *     entry = Custom built `SubmissionEntry` to be posted as is.
     *             Note that in this case it is copied whole over one in the `SubmissionQueue`.
     *     args  = Optional arguments passed to the function
     *
     * Returns: reference to `Uring` structure so it's possible to chain multiple commands.
     */
    ref Uring put()(auto ref SubmissionEntry entry) @safe pure return
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        payload.sq.put(entry);
        return this;
    }

    /// ditto
    ref Uring putWith(alias FN, ARGS...)(auto ref ARGS args) return
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        import std.functional : forward;
        payload.sq.putWith!FN(forward!args);
        return this;
    }

    /**
     * Similar to `put(SubmissionEntry)` but in this case we can provide our custom type (args) to be filled
     * to next `SubmissionEntry` in queue.
     *
     * Fields in the provided type must use the same names as in `SubmissionEntry` to be automagically copied.
     *
     * Params:
     *   op = Custom operation definition.
     * Returns:
     */
    ref Uring put(OP)(auto ref OP op) return
        if (!is(OP == SubmissionEntry))
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        payload.sq.put(op);
        return this;
    }

    /**
     * Advances the userspace submision queue and returns last `SubmissionEntry`.
     */
    ref SubmissionEntry next()() @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.sq.next();
    }

    /**
     * Advances the userspace submission queue and returns a slot suitable for a 128-byte SQE
     * (`Operation.NOP128` / `Operation.URING_CMD128`). On `SetupFlags.SQE128` rings this is
     * equivalent to `next`; on `SetupFlags.SQE_MIXED` rings it reserves two contiguous 64-byte
     * slots, inserting a skipped NOP if needed to avoid wrapping a 128-byte SQE over the ring end.
     */
    ref SubmissionEntry next128()() @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    in (payload.params.flags & (SetupFlags.SQE128 | SetupFlags.SQE_MIXED),
        "Ring was not created with SQE128 or SQE_MIXED")
    {
        return payload.sq.next128();
    }

    version (unittest)
    ubyte[] debugSubmissionSlotBytes(uint i) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        auto ptr = cast(ubyte*)payload.sq.sqesPtr
            + cast(size_t)(i & payload.sq.ringMask) * payload.sq.stride;
        return ptr[0 .. payload.sq.stride];
    }

    /**
     * If completion queue is full, the new event maybe dropped.
     * This value records number of dropped events.
     */
    uint overflow() const @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.cq.overflow;
    }

    /// Counter of invalid submissions (out-of-bound index in submission array)
    uint dropped() const @safe pure
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return payload.sq.dropped;
    }

    /**
     * Submits qued `SubmissionEntry` to be processed by kernel.
     *
     * Params:
     *     want  = number of `CompletionEntries` to wait for.
     *             If 0, this just submits queued entries and returns.
     *             If > 0, it blocks until at least wanted number of entries were completed.
     *     sig   = See io_uring_enter(2) man page
     *
     * Returns: Number of submitted entries on success, `-errno` on error
     *
     * Note: On `SQPOLL` rings it is the number of entries in the submission queue the kernel
     *       thread hasn't taken over yet, so it can also count entries of an earlier submit.
     */
    int submit(S)(uint want, const S* args)
        if (is(S == sigset_t) || is(S == io_uring_getevents_arg))
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        if (_expect(want > 0, false)) return submitAndWait(want, args);
        return submit(args);
    }

    /// ditto
    int submit(uint want) @safe
    {
        pragma(inline, true)
        if (_expect(want > 0, true)) return submitAndWait(want, cast(sigset_t*)null);
        return submit(cast(sigset_t*)null);
    }

    /// ditto
    int submit(S)(const S* args) @trusted
        if (is(S == sigset_t) || is(S == io_uring_getevents_arg))
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable len = cast(int)payload.sq.length;
        if (_expect(len > 0, true)) // anything to submit?
        {
            EnterFlags flags;
            immutable ringFd = payload.enterTarget(flags);
            if (_expect(ringFd < 0, false)) return ringFd; // nothing published to the kernel
            payload.sq.flushTail(); // advance queue index

            if (payload.params.flags & SetupFlags.SQPOLL)
            {
                if (_expect(payload.sq.needsWakeup, false))
                    flags |= EnterFlags.SQ_WAKEUP;
                else return len; // fast poll
            }
            immutable r = io_uring_enter(ringFd, len, 0, flags, args);
            if (_expect(r < 0, false)) return -errno;
            payload.sq.submitted(r);
            return r;
        }
        return 0;
    }

    /// ditto
    int submit() @safe
    {
        pragma(inline, true)
        return submit(cast(sigset_t*)null);
    }

    /**
     * Flushes submission queue index to the kernel.
     * Doesn't call any syscall, it just advances the SQE queue for kernel.
     * This can be used with `IORING_SETUP_SQPOLL` when kernel polls the submission queue.
     *
     * Note: It doesn't wake the kernel thread when it sleeps (`IORING_SQ_NEED_WAKEUP`), the
     * entries are then processed with the next `submit`.
     */
    void flush() @safe
    {
        payload.sq.flushTail(); // advance queue index
    }

    /**
     * Simmilar to `submit` but with this method we just wait for required number
     * of `CompletionEntries`.
     *
     * Returns: `0` on success, `-errno` on error
     */
    int wait(S)(uint want = 1, const S* args = null) @trusted
        if (is(S == sigset_t) || is(S == io_uring_getevents_arg))
    in (payload !is null, "Uring hasn't been initialized yet")
    in (want > 0, "Invalid want value")
    {
        pragma(inline);
        if (payload.cq.length >= want) return 0; // we don't need to syscall
        EnterFlags flags = EnterFlags.GETEVENTS;
        immutable ringFd = payload.enterTarget(flags);
        if (_expect(ringFd < 0, false)) return ringFd;
        immutable r = io_uring_enter(ringFd, 0, want, flags, args);
        if (_expect(r < 0, false)) return -errno;
        return 0;
    }

    /// ditto
    int wait(uint want = 1)
    {
        pragma(inline, true)
        return wait(want, cast(sigset_t*)null);
    }

    /**
     * Special case of a `submit` that can be used when we know beforehead that we want to wait for
     * some amount of CQEs.
     */
    int submitAndWait(S)(uint want, const S* args) @trusted
        if (is(S == sigset_t) || is(S == io_uring_getevents_arg))
    in (payload !is null, "Uring hasn't been initialized yet")
    in (want > 0, "Invalid want value")
    {
        immutable len = cast(int)payload.sq.length;
        if (_expect(len > 0, true)) // anything to submit?
        {
            EnterFlags flags = EnterFlags.GETEVENTS;
            immutable ringFd = payload.enterTarget(flags);
            if (_expect(ringFd < 0, false)) return ringFd; // nothing published to the kernel
            payload.sq.flushTail(); // advance queue index

            if (payload.params.flags & SetupFlags.SQPOLL)
            {
                if (_expect(payload.sq.needsWakeup, false))
                    flags |= EnterFlags.SQ_WAKEUP;
            }
            immutable r = io_uring_enter(ringFd, len, want, flags, args);
            if (_expect(r < 0, false)) return -errno;
            payload.sq.submitted(r);
            return r;
        }
        return wait(want, args); // just simple wait
    }

    /// ditto
    int submitAndWait(uint want) @safe
    {
        pragma(inline, true)
        return submitAndWait(want, cast(sigset_t*)null);
    }

    /**
     * Registers buffers to be mapped into the kernel for faster buffered operations.
     *
     * To use the buffers, the application must specify the fixed variants for of operations,
     * `READ_FIXED` or `WRITE_FIXED` in the `SubmissionEntry` also with used `buf_index` set
     * in entry extra data.
     *
     * An application can increase or decrease the size or number of registered buffers by first
     * unregistering the existing buffers, and then issuing a new call to io_uring_register() with
     * the new buffers.
     *
     * The buffers must stay valid as long as they are registered; the slices themselves aren't
     * needed after the call.
     *
     * Params:
     *   buffers = Buffers to be registered
     *
     * Returns: On success, returns 0. On error, `-errno` is returned: `-EBUSY` when the ring has
     *          a buffer table already, however it was made.
     *
     * Note: On Linux before 5.13 the call waits for the requests in flight on the ring.
     */
    int registerBuffers(T)(T buffers) @system
        if (is(T == ubyte[]) || is(T == ubyte[][])) // TODO: something else?
    in (payload !is null, "Uring hasn't been initialized yet")
    in (buffers.length, "Empty buffer")
    {
        // the kernel copies the iovecs during the call and keeps the table's state itself
        static if (is(T == ubyte[]))
        {
            iovec iov;
            iov.iov_base = cast(void*)&buffers[0];
            iov.iov_len = buffers.length;
            immutable r = payload.doRegister(RegisterOpCode.REGISTER_BUFFERS, &iov, 1);
        }
        else static if (is(T == ubyte[][]))
        {
            auto p = malloc(buffers.length * iovec.sizeof);
            if (_expect(p is null, false)) return -errno;
            auto iovs = (cast(iovec*)p)[0..buffers.length];

            foreach (i, b; buffers)
            {
                assert(b.length, "Empty buffer");
                iovs[i].iov_base = cast(void*)&b[0];
                iovs[i].iov_len = b.length;
            }
            immutable r = payload.doRegister(RegisterOpCode.REGISTER_BUFFERS, p, cast(uint)iovs.length);
            free(p);
        }

        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Releases the buffer table of the `io_uring` instance, whichever call made it
     * (`registerBuffers`, `registerBuffersSparse`, `registerRsrc`, `cloneBuffers`).
     *
     * An application need not unregister buffers explicitly before shutting down the io_uring instance.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned: `-ENXIO` when the ring has
     *          no buffer table.
     *
     * Note: On Linux before 5.13 the call waits for all requests in flight on the ring, before
     *       6.13 for those that use registered buffers or files.
     */
    int unregisterBuffers() @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_BUFFERS, null, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Register files for I/O.
     *
     * To make use of the registered files, the `IOSQE_FIXED_FILE` flag must be set in the flags
     * member of the `SubmissionEntry`, and the `fd` member is set to the index of the file in the
     * file descriptor array.
     *
     * Files are automatically unregistered when the `io_uring` instance is torn down. An application
     * need only unregister if it wishes to register a new set of fds.
     *
     * Use `-1` as a file descriptor to mark it as reserved in the array.*
     * Params: fds = array of file descriptors to be registered
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     */
    int registerFiles(const(int)[] fds)
    in (payload !is null, "Uring hasn't been initialized yet")
    in (fds.length, "No file descriptors provided")
    in (fds.length < uint.max, "Too many file descriptors")
    {
        // arg contains a pointer to an array of nr_args file descriptors (signed 32 bit integers).
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_FILES, &fds[0], cast(uint)fds.length);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Register an update for an existing file set. The updates will start at
     * `off` in the original array.
     *
     * Use `-1` as a file descriptor to mark it as reserved in the array, and
     * `IORING_REGISTER_FILES_SKIP` (from Linux 5.12) to leave it as it is.
     *
     * Params:
     *      off = offset to the original registered files to be updated
     *      fds = array of file descriptors to update with
     *
     * Returns: number of files updated on success, `-errno` on failure. The kernel stops at the
     *          first descriptor it refuses and reports the error only when it's the first one,
     *          so compare the number with `fds.length`; entries of `-1` and
     *          `IORING_REGISTER_FILES_SKIP` count too. What the slot of the refused descriptor
     *          holds then depends on the kernel: older ones empty it, newer ones (mainline
     *          from Linux 7.4) leave it as it was.
     *
     * Note: Available from Linux 5.5
     */
    int registerFilesUpdate(uint off, const(int)[] fds) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    in (fds.length, "No file descriptors provided to update")
    in (fds.length < uint.max, "Too many file descriptors")
    {
        io_uring_rsrc_update u;
        u.offset = off;
        u.data = cast(ulong)&fds[0];
        return payload.doRegister(RegisterOpCode.REGISTER_FILES_UPDATE, &u, cast(uint)fds.length);
    }

    /**
     * All previously registered files associated with the `io_uring` instance will be unregistered.
     *
     * Files are automatically unregistered when the `io_uring` instance is torn down. An application
     * need only unregister if it wishes to register a new set of fds.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     */
    int unregisterFiles() @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_FILES, null, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Registers event file descriptor that would be used as a notification mechanism on completion
     * queue change.
     *
     * Params: eventFD = event filedescriptor to be notified about change
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     */
    int registerEventFD(int eventFD) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_EVENTFD, &eventFD, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Same as `registerEventFD`, but the event file descriptor is only notified about
     * completions that happen asynchronously (IRQ or io-wq worker), not about requests completed
     * inline during submission. Mirrors liburing's `io_uring_register_eventfd_async`.
     *
     * Params: eventFD = event filedescriptor to be notified about change
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     *
     * Note: Available from Linux 5.6
     */
    int registerEventFDAsync(int eventFD) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_EVENTFD_ASYNC, &eventFD, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Unregister previously registered notification event file descriptor.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     */
    int unregisterEventFD() @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_EVENTFD, null, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Registers a personality (a snapshot of the calling task's credentials) with the ring.
     * The returned id can be set on an SQE via `SubmissionEntry.personality` so the request runs
     * with those credentials. Mirrors liburing's `io_uring_register_personality`.
     *
     * Returns: On success, the personality id (`> 0`). On error, `-errno`.
     */
    int registerPersonality() @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_PERSONALITY, null, 0);
        if (_expect(r < 0, false)) return r;
        return r;
    }

    /**
     * Unregisters a personality previously obtained from `registerPersonality`.
     * Mirrors liburing's `io_uring_unregister_personality`.
     *
     * Returns: On success, returns 0. On error, `-errno`.
     */
    int unregisterPersonality(int id) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_PERSONALITY, null, id);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Registers a kernel-side provided-buffer ring (`IORING_REGISTER_PBUF_RING`). `reg` must be
     * filled with the buffer ring address, entry count and group id; `flags` is OR'd into
     * `reg.flags` (e.g. `IOU_PBUF_RING_INC`). Mirrors liburing's `io_uring_register_buf_ring`.
     *
     * Returns: On success, returns 0. On error, `-errno`.
     */
    int registerBufRing(scope ref io_uring_buf_reg reg, uint flags = 0) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        reg.flags = cast(ushort)(reg.flags | flags);
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_PBUF_RING, &reg, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Unregisters the provided-buffer ring with group id `bgid`.
     * Mirrors liburing's `io_uring_unregister_buf_ring`.
     *
     * Returns: On success, returns 0. On error, `-errno`.
     */
    int unregisterBufRing(int bgid) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        io_uring_buf_reg reg;
        reg.bgid = cast(ushort)bgid;
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_PBUF_RING, &reg, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Registers the ring's own file descriptor with the kernel (`IORING_REGISTER_RING_FDS`).
     * Once registered, `during` transparently passes the registered index plus
     * `EnterFlags.ENTER_REGISTERED_RING` to every `io_uring_enter(2)`, avoiding the fdget/fdput
     * cost on each call. Mirrors liburing's `io_uring_register_ring_fd`.
     *
     * The index is in the calling thread's table of registered rings (16 per thread): on other
     * threads the ring is entered through its fd. Destroying the last copy of the `Uring` on
     * this thread unregisters the index (best effort: not when registration restrictions
     * forbid `IORING_UNREGISTER_RING_FDS`); on another thread it stays registered (and the ring
     * alive) until this thread exits.
     *
     * Returns: On success, returns 0. On error, `-errno` (`-EEXIST` if already registered,
     *          also for a ring set up with `SetupFlags.REGISTERED_FD_ONLY`).
     */
    int registerRingFd() @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        if (payload.regRing) return -EEXIST;
        io_uring_rsrc_update up;
        up.data = cast(ulong)payload.fd;
        up.offset = -1U;
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_RING_FDS, &up, 1);
        if (_expect(r < 0, false)) return r;
        if (r == 1)
        {
            payload.enterFd = cast(int)up.offset;
            payload.regRing = true;
            payload.setOwner();
        }
        return 0;
    }

    /**
     * Reverts `registerRingFd` — subsequent `io_uring_enter(2)` calls use the real ring fd again.
     * Mirrors liburing's `io_uring_unregister_ring_fd`.
     *
     * Returns: On success, returns 0. On error, `-errno` (`-EINVAL` if not registered or set up
     *          with `SetupFlags.REGISTERED_FD_ONLY`, `-EBADF` on another thread than the one
     *          that registered it).
     */
    int unregisterRingFd() @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        if (!payload.regRing || payload.fd < 0) return -EINVAL; // no fd to go back to
        if (!payload.onOwnerThread()) return -EBADF; // the index belongs to another thread
        io_uring_rsrc_update up;
        up.offset = cast(uint)payload.enterFd;
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_RING_FDS, &up, 1);
        if (_expect(r < 0, false)) return r;
        if (r == 1)
        {
            payload.enterFd = payload.fd;
            payload.regRing = false;
        }
        return 0;
    }

    /**
     * Registers a sparse buffer table: `nr` empty slots to be filled later by
     * `registerRsrcUpdate` (`REGISTER_BUFFERS_UPDATE`) or `registerBuffersUpdate`. liburing's
     * `io_uring_register_buffers_sparse`.
     *
     * Params: nr = number of slots, at most 16384
     *
     * Returns: On success, returns 0. On error, `-errno` is returned: `-EINVAL` for no or too
     *          many slots and on kernels that don't know sparse tables, `-EBUSY` when the ring
     *          has a buffer table already.
     *
     * Note: Available from Linux 5.19
     */
    int registerBuffersSparse(uint nr) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return registerSparse(RegisterOpCode.REGISTER_BUFFERS2, nr);
    }

    /**
     * Registers a sparse file table: `nr` empty slots to be filled later by
     * `registerFilesUpdate`, `registerRsrcUpdate` (`REGISTER_FILES_UPDATE2`) or by requests
     * that install direct descriptors. liburing's `io_uring_register_files_sparse`, except that
     * the limit of open files isn't raised here.
     *
     * Params: nr = number of slots, at most 1048576
     *
     * Returns: On success, returns 0. On error, `-errno` is returned: `-EINVAL` for no slots
     *          and on kernels that don't know sparse tables, `-EMFILE` for more slots than 1048576
     *          or than the limit of open files (`RLIMIT_NOFILE`) allows, `-EBUSY` when the ring has a file
     *          table already.
     *
     * Note: Available from Linux 5.19
     */
    int registerFilesSparse(uint nr) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        return registerSparse(RegisterOpCode.REGISTER_FILES2, nr);
    }

    private int registerSparse(RegisterOpCode type, uint nr) @trusted
    {
        io_uring_rsrc_register reg;
        reg.nr = nr;
        reg.flags = IORING_RSRC_REGISTER_SPARSE;
        immutable r = payload.doRegister(type, &reg, reg.sizeof);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Generic means to register resources.
     *
     * Note: Available from Linux 5.13
     */
    int registerRsrc(R)(RegisterOpCode type, const(R)[] data, const(ulong)[] tags)
    in (payload !is null, "Uring hasn't been initialized yet")
    in (data.length == tags.length, "Different array lengths")
    in (data.length < uint.max, "Too many resources")
    {
        struct Register // represents io_uring_rsrc_register
        {
            uint nr;
            uint flags;
            ulong _resv2;
            ulong data;
            ulong tags;
        }

        static assert (Register.sizeof == 32);

        Register r = {
            nr: cast(uint)data.length,
            data: cast(ulong)&data[0],
            tags: cast(ulong)&tags[0]
        };
        immutable ret = payload.doRegister(
            type,
            &r, r.sizeof);
        if (_expect(ret < 0, false)) return ret;
        return 0;
    }

    /**
     * Generic means to update registered resources.
     *
     * Returns: number of updated resources on success, `-errno` on error
     *
     * Note: Available from Linux 5.13
     */
    int registerRsrcUpdate(R)(RegisterOpCode type, uint off, const(R)[] data, const(ulong)[] tags) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    in (data.length == tags.length, "Different array lengths")
    in (data.length < uint.max, "Too many file descriptors")
    {
        struct Update // represents io_uring_rsrc_update2
        {
            uint offset;
            uint _resv;
            ulong data;
            ulong tags;
            uint nr;
            uint _resv2;
        }

        static assert (Update.sizeof == 32);

        Update u = {
            offset: off,
            data: cast(ulong)&data[0],
            tags: cast(ulong)&tags[0],
            nr: cast(uint)data.length,
        };
        immutable r = payload.doRegister(type, &u, u.sizeof);
        if (_expect(r < 0, false)) return r;
        return r;
    }

    /**
     * Updates registered buffers with typed descriptors (`IORING_RSRC_UPDATE_EXTENDED` of
     * `IORING_REGISTER_BUFFERS_UPDATE`): user memory (`IO_REGBUF_TYPE_UADDR`), a dma-buf
     * (`IO_REGBUF_TYPE_DMABUF`), or nothing, which removes the buffer from its slot
     * (`IO_REGBUF_TYPE_EMPTY`).
     *
     * The buffer table must exist already (`registerBuffers`, `registerBuffersSparse`,
     * `registerRsrc` with `REGISTER_BUFFERS2` or `cloneBuffers`).
     *
     * In a descriptor, `flags` and the reserved fields must be zero, and so must `dmabuf_fd` and
     * `target_fd` unless it's a dma-buf. `uaddr` and `size` are only for user memory and must be
     * zero in the other types (a dma-buf is registered whole). An empty one can't have a nonzero
     * tag. The memory of the buffers isn't checked here and must stay valid as long as it's
     * registered, hence `@system`.
     *
     * Params:
     *   off = index of the first buffer to update
     *   descs = descriptors of the new buffers
     *   tags = tags of the new buffers, as many as `descs`, or none. Zero is no tag, any other
     *          comes back as `user_data` of a CQE once the buffer is replaced or removed and
     *          no request uses it.
     *
     * Returns: number of updated buffers, `-errno` on error. The kernel stops at the first
     *          descriptor it refuses and reports the error only when it's the first one, so
     *          compare the number with `descs.length`. `-EINVAL` on kernels without
     *          `SetupFeatures.REGBUF_TYPES`, `-ENXIO` without a buffer table.
     *
     * Note: Available from Linux 7.4
     */
    int registerBuffersUpdate(uint off, const(io_uring_regbuf_desc)[] descs, const(ulong)[] tags = null) @system
    in (payload !is null, "Uring hasn't been initialized yet")
    in (descs.length > 0 && descs.length < uint.max, "Invalid number of buffers")
    in (tags.length == 0 || tags.length == descs.length, "Different array lengths")
    {
        io_uring_rsrc_update2 u;
        u.offset = off;
        u.flags = IORING_RSRC_UPDATE_EXTENDED;
        u.data = cast(ulong)descs.ptr;
        u.tags = tags.length ? cast(ulong)tags.ptr : 0;
        u.nr = cast(uint)descs.length;
        return payload.doRegister(RegisterOpCode.REGISTER_BUFFERS_UPDATE, &u, u.sizeof);
    }

    /**
     * Register a feature whitelist. Attempting to call any operations which are not whitelisted
     * will result in an error.
     *
     * Note: Can only be called once to prevent other code from bypassing the whitelist.
     *
     * Params: res = the struct containing the restriction info.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     *
     * Note: Available from Linux 5.10
     */
    int registerRestrictions(scope ref io_uring_restriction res) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_RESTRICTIONS, &res, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Enable the "rings" of this Uring if they were previously disabled with
     * `IORING_SETUP_R_DISABLED`.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     *
     * Note: Available from Linux 5.10
     */
    int enableRings() @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.ENABLE_RINGS, null, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * By default, async workers created by io_uring will inherit the CPU mask of its parent. This
     * is usually all the CPUs in the system, unless the parent is being run with a limited set. If
     * this isn't the desired outcome, the application may explicitly tell io_uring what CPUs the
     * async workers may run on.
     *
     * Note: Available since 5.14.
     */
    int registerIOWQAffinity(cpu_set_t[] cpus) @trusted
    in (cpus.length)
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_IOWQ_AFF, cpus.ptr,
            cast(uint)(cpus.length * cpu_set_t.sizeof)); // size of the mask in bytes
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Undoes a CPU mask previously set with `registerIOWQAffinity`.
     *
     * Note: Available since 5.14
     */
    int unregisterIOWQAffinity() @trusted
    {
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_IOWQ_AFF, null, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * By default, io_uring limits the unbounded workers created to the maximum processor count set
     * by `RLIMIT_NPROC` and the bounded workers is a function of the SQ ring size and the number of
     * CPUs in the system. Sometimes this can be excessive (or too little, for bounded), and this
     * command provides a way to change the count per ring (per NUMA node) instead.
     *
     * `val` must be set to an `uint` pointer to an array of two values, with the values in the
     * array being set to the maximum count of workers per NUMA node. Index 0 holds the bounded
     * worker count, and index 1 holds the unbounded worker count. On successful return, the passed
     * in array will contain the previous maximum values for each type. If the count being passed in
     * is 0, then this command returns the current maximum values and doesn't modify the current
     * setting.
     *
     * Note: Available since 5.15
     */
    int registerIOWQMaxWorkers(ref uint[2] workers) @trusted
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_IOWQ_MAX_WORKERS, &workers, 2);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Synchronously cancel one or more in-flight requests matching the keys in `reg`. Returns
     * the number of cancelled requests on success, `-errno` on failure. Use
     * `KernelTimespec(-1, -1)` in `reg.timeout` to wait indefinitely.
     *
     * Note: Available from Linux 6.0
     */
    int registerSyncCancel(scope ref io_uring_sync_cancel_reg reg) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_SYNC_CANCEL, &reg, 1);
        if (_expect(r < 0, false)) return r;
        return r;
    }

    /**
     * Restrict the range of indices within the registered file table that the kernel will use
     * for direct-fd allocations (e.g. when an SQE has `file_index == IORING_FILE_INDEX_ALLOC`).
     * Requires a prior `registerFiles[Sparse]` setup.
     *
     * Note: Available from Linux 6.0
     */
    int registerFileAllocRange(uint off, uint len) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        io_uring_file_index_range range;
        range.off = off;
        range.len = len;
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_FILE_ALLOC_RANGE, &range, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Read the current head index of a provided buffer ring. The caller fills `status.buf_group`
     * to identify the target ring; on success `status.head` is populated.
     *
     * Note: Available from Linux 6.8
     */
    int bufRingStatus(scope ref io_uring_buf_status status) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_PBUF_STATUS, &status, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Enable NAPI busy-polling on the ring. `napi.busy_poll_to` is the busy-poll timeout in
     * microseconds, `napi.prefer_busy_poll` selects busy poll over interrupt-driven receive.
     * On return, `napi` is filled with the previous configuration.
     *
     * Note: Available from Linux 6.9
     */
    int registerNapi(scope ref io_uring_napi napi) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_NAPI, &napi, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Disable NAPI busy-polling on the ring. On return, `napi` is filled with the
     * configuration that was in effect.
     *
     * Note: Available from Linux 6.9
     */
    int unregisterNapi(scope ref io_uring_napi napi) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.UNREGISTER_NAPI, &napi, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Select the clock source used for ring-side timeouts (e.g. `IORING_OP_TIMEOUT`).
     * `clockid` is one of the `CLOCK_*` values from `<time.h>`.
     *
     * Note: Available from Linux 6.12
     */
    int registerClock(uint clockid) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        io_uring_clock_register reg;
        reg.clockid = clockid;
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_CLOCK, &reg, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Clone the entire registered-buffer table from `src` into this ring (`dst`). The two
     * rings can be in the same or different processes (passed by ring fd). The destination
     * ring must not already have buffers registered unless `flags` includes
     * `IORING_REGISTER_DST_REPLACE`. A `src` set up with `SetupFlags.REGISTERED_FD_ONLY` is
     * passed by its index with `IORING_REGISTER_SRC_REGISTERED` (`-EBADF` on another thread
     * than the one that set it up).
     *
     * Note: Available from Linux 6.12
     */
    int cloneBuffers(ref const Uring src, uint flags = 0) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    in (src.payload !is null, "Source Uring hasn't been initialized")
    {
        return cloneBuffersOffset(src, 0, 0, 0, flags);
    }

    /**
     * Clone a sub-range of registered buffers from `src`. `nr == 0` is shorthand for "clone
     * the whole source table starting at `srcOff`".
     *
     * Note: Available from Linux 6.13
     */
    int cloneBuffersOffset(ref const Uring src, uint dstOff, uint srcOff, uint nr, uint flags) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    in (src.payload !is null, "Source Uring hasn't been initialized")
    {
        io_uring_clone_buffers cb;
        cb.flags   = flags & ~IORING_REGISTER_SRC_REGISTERED;
        if (src.payload.fd >= 0) cb.src_fd = cast(uint)src.payload.fd;
        else // REGISTERED_FD_ONLY: by its index, which is valid on its owner thread only
        {
            if (!src.payload.onOwnerThread()) return -EBADF;
            cb.src_fd = cast(uint)src.payload.enterFd;
            cb.flags |= IORING_REGISTER_SRC_REGISTERED;
        }
        cb.src_off = srcOff;
        cb.dst_off = dstOff;
        cb.nr      = nr;
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_CLONE_BUFFERS, &cb, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Resize the SQ / CQ of this ring in-place. `newParams.sq_entries` / `cq_entries` set
     * the new sizes; the kernel preserves in-flight requests across the resize. Internally
     * unmaps and re-mmaps the rings to point at the kernel's new regions. Returns `-EINVAL`
     * on rings set up with `setupMem` (`IORING_SETUP_NO_MMAP`): the kernel would need new
     * caller memory for them, which this wrapper doesn't take.
     *
     * Note: Available from Linux 6.13
     */
    int resizeRings(ref SetupParameters newParams) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        if (payload.appMem) return -EINVAL;
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_RESIZE_RINGS, &newParams, 1);
        if (_expect(r < 0, false)) return r;

        // The kernel atomically swaps the underlying ring memory. Drop the old mappings
        // (the file descriptor is unchanged) and re-map with the params it just filled in.
        munmap(payload.sq.sqesPtr, payload.sq.entries * payload.sq.stride);
        munmap(payload.sq.ring, payload.sq.ringSize);
        if (payload.cq.ring && payload.cq.ring != payload.sq.ring)
            munmap(payload.cq.ring, payload.cq.ringSize);

        payload.sq = SubmissionQueue.init;
        payload.cq = CompletionQueue.init;
        payload.params = newParams;

        return payload.mapRings();
    }

    /**
     * Register a memory region with the kernel. Currently the practical use is the wait-arg
     * registration path (`IORING_MEM_REGION_REG_WAIT_ARG` in `reg.flags`).
     *
     * Note: Available from Linux 6.13
     */
    int registerMemRegion(scope ref io_uring_mem_region_reg reg) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_MEM_REGION, &reg, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Register an array of wait-arg entries (`reg`/`nr`). Each slot pre-configures a timeout,
     * minimum wait, and sigmask that `submitAndWaitReg` (below) can reference by index. The
     * wait-arg region is exposed via `REGISTER_MEM_REGION` with the `WAIT_ARG` flag set.
     *
     * The kernel pins whole pages for the region, so `reg` must point at page-aligned memory
     * backed by a whole number of pages (e.g. an `mmap`-ed buffer). The ring must have been
     * created with `SetupFlags.R_DISABLED`; call `enableRings` afterwards.
     *
     * Note: Available from Linux 6.13 — liburing 2.9 stubs its own helper to return `-EINVAL`,
     * so this wrapper goes through the `MEM_REGION` opcode directly.
     */
    int registerWaitReg(io_uring_reg_wait[] reg) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    in (reg.length > 0, "empty wait_reg array")
    {
        immutable pageSize = systemPageSize();
        immutable addr = cast(size_t)cast(void*)reg.ptr;
        if (!(payload.params.flags & SetupFlags.R_DISABLED)) return -EINVAL;
        if (pageSize == 0 || addr % pageSize != 0) return -EINVAL;
        if (reg.length > size_t.max / io_uring_reg_wait.sizeof) return -EINVAL;
        immutable byteLen = reg.length * io_uring_reg_wait.sizeof;
        immutable regionSize = roundUpToPage(byteLen, pageSize);
        if (regionSize == 0) return -EINVAL;

        io_uring_region_desc desc;
        desc.user_addr   = cast(ulong)cast(void*)reg.ptr;
        // Both user_addr and size must be page-aligned (io_create_region rejects otherwise).
        desc.size        = regionSize;
        desc.flags       = IORING_MEM_REGION_TYPE_USER;

        io_uring_mem_region_reg mr;
        mr.region_uptr = cast(ulong)cast(void*)&desc;
        mr.flags       = IORING_MEM_REGION_REG_WAIT_ARG;

        immutable r = payload.doRegister(RegisterOpCode.REGISTER_MEM_REGION, &mr, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Submit pending SQEs and wait for at least `want` CQEs against the wait-arg slot at
     * `regIndex` (pre-registered via `registerWaitReg`). The wait inherits the timeout,
     * minimum-wait and sigmask configured in that slot.
     *
     * Note: Available from Linux 6.13
     */
    int submitAndWaitReg(uint want, uint regIndex) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    in (want > 0, "Invalid want value")
    {
        immutable len = cast(int)payload.sq.length;
        // EXT_ARG_REG requires EXT_ARG to also be set; the kernel reads `arg` as a byte offset
        // into the registered wait region and requires `argsz == io_uring_reg_wait.sizeof`.
        EnterFlags flags = EnterFlags.GETEVENTS | EnterFlags.EXT_ARG | EnterFlags.EXT_ARG_REG;
        immutable ringFd = payload.enterTarget(flags);
        if (_expect(ringFd < 0, false)) return ringFd; // nothing published to the kernel
        if (len > 0) payload.sq.flushTail();
        if (len > 0 && (payload.params.flags & SetupFlags.SQPOLL))
        {
            if (payload.sq.needsWakeup)
                flags |= EnterFlags.SQ_WAKEUP;
        }
        immutable r = io_uring_enter(
            ringFd, len, want, flags,
            cast(const(void)*)(cast(size_t)regIndex * io_uring_reg_wait.sizeof),
            io_uring_reg_wait.sizeof);
        if (_expect(r < 0, false)) return -errno;
        payload.sq.submitted(r);
        return r;
    }

    /**
     * Submit pending SQEs and wait for at least `want` CQEs with a timeout `ts`
     * and a minimum wait `minWaitUsec` (the kernel will let through completions arriving
     * sooner than `ts` once it has waited at least `minWaitUsec` microseconds).
     *
     * Returns: Number of submitted entries on success, `-errno` on error. `-ETIME` comes
     *          only when nothing was submitted and the timeout expired: after a submit the
     *          count is returned also when the wait timed out, so check the completion queue.
     *
     * Note: Available from Linux 6.13
     */
    int submitAndWaitMinTimeout(uint want, ref const KernelTimespec ts, uint minWaitUsec,
        const(sigset_t)* sigmask = null) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    in (want > 0, "Invalid want value")
    {
        io_uring_getevents_arg arg;
        arg.sigmask     = cast(ulong)cast(const(void*))sigmask;
        arg.sigmask_sz  = sigmask is null ? 0 : cast(uint)KERNEL_SIGSET_SIZE;
        arg.min_wait_usec = minWaitUsec;
        arg.ts          = cast(ulong)cast(const(void*))&ts;
        return submitAndWait(want, &arg);
    }

    /**
     * `IORING_REGISTER_SEND_MSG_RING` — synchronously deliver an `IORING_OP_MSG_RING` SQE
     * to another ring without owning a fully-fledged ring. The provided `sqe` must already
     * be prepared with `prepMsgRing` (or `prepMsgRingCqeFlags`) targeting the destination
     * ring fd.
     *
     * Note: This is a thin wrapper around `io_uring_register(-1, REGISTER_SEND_MSG_RING, sqe, 1)`
     * and does NOT require an initialized `Uring`. Available from Linux 6.13.
     */
    static int sendMsgRingSync(ref SubmissionEntry sqe) @trusted
    {
        immutable r = io_uring_register(-1, RegisterOpCode.REGISTER_SEND_MSG_RING, &sqe, 1);
        if (_expect(r < 0, false)) return -errno;
        return r;
    }

    /**
     * Register a NIC hardware receive queue for zerocopy receive. Requires a supported NIC
     * and is hence environment-dependent — the SQE-side counterpart is `IORING_OP_RECV_ZC`.
     *
     * Note: Available from Linux 6.15
     */
    int registerIfq(scope ref io_uring_zcrx_ifq_reg reg) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_ZCRX_IFQ, &reg, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Auxiliary control operation on a zerocopy receive interface queue registered with
     * `registerIfq`; `ctrl.zcrx_id` selects the queue and `ctrl.op` the subcommand
     * (`ZCRX_CTRL_*`). Mirrors liburing's `io_uring_register_zcrx_ctrl`.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     *
     * Note: Available from Linux 6.19
     */
    int registerZcrxCtrl(scope ref zcrx_ctrl ctrl) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_ZCRX_CTRL, &ctrl, 0);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * `IORING_REGISTER_QUERY` — query various aspects of io_uring (supported opcodes, flags, ...).
     * `query` is the first `io_uring_query_hdr` of a chain (`next_entry`); the kernel stores the
     * outcome of each query in its `result`. Mirrors liburing's `io_uring_register_query`.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     *
     * Note: This is a thin wrapper around `io_uring_register(-1, REGISTER_QUERY, &query, 0)`
     * and does NOT require an initialized `Uring`. Available from Linux 6.18.
     */
    static int registerQuery(scope ref io_uring_query_hdr query) @trusted
    {
        immutable r = io_uring_register(-1, RegisterOpCode.REGISTER_QUERY, &query, 0);
        if (_expect(r < 0, false)) return -errno;
        return 0;
    }

    /**
     * Install a classic-BPF filter rule that the kernel evaluates before accepting matching
     * SQEs. `bpf.filter.filter_ptr` points at `sock_filter` instructions.
     *
     * Note: Available from Linux 7.0
     */
    int registerBpfFilter(scope ref io_uring_bpf bpf) @trusted
    in (payload !is null, "Uring hasn't been initialized yet")
    {
        immutable r = payload.doRegister(RegisterOpCode.REGISTER_BPF_FILTER, &bpf, 1);
        if (_expect(r < 0, false)) return r;
        return 0;
    }

    /**
     * Same as `registerBpfFilter`, but installs the filter for the calling task instead of a
     * ring: it applies to rings the task creates afterwards, is inherited by child tasks and
     * can't be removed. Requires `PR_SET_NO_NEW_PRIVS` or `CAP_SYS_ADMIN` (`-EACCES` otherwise).
     * Mirrors liburing's `io_uring_register_bpf_filter_task`.
     *
     * Returns: On success, returns 0. On error, `-errno` is returned.
     *
     * Note: This is a thin wrapper around `io_uring_register(-1, REGISTER_BPF_FILTER, &bpf, 1)`
     * and does NOT require an initialized `Uring`. Available from Linux 7.0.
     */
    static int registerBpfFilterTask(scope ref io_uring_bpf bpf) @trusted
    {
        immutable r = io_uring_register(-1, RegisterOpCode.REGISTER_BPF_FILTER, &bpf, 1);
        if (_expect(r < 0, false)) return -errno;
        return 0;
    }
}

/**
 * Uses custom operation definition to fill fields of `SubmissionEntry`.
 * Can be used in cases, when builtin prep* functions aren't enough.
 *
 * Custom definition fields must correspond to fields of `SubmissionEntry` for this to work.
 *
 * Note: This doesn't touch previous state of the entry, just fills the corresponding fields.
 *       So it might be needed to call `clear` first on the entry (depends on usage).
 *
 * Params:
 *   entry = entry to set parameters to
 *   op = operation to fill entry with (can be custom type)
 */
ref SubmissionEntry fill(E)(return ref SubmissionEntry entry, auto ref E op)
{
    pragma(inline);
    import std.traits : hasMember, FieldNameTuple;

    // fill entry from provided operation fields (they must have same name as in SubmissionEntry)
    foreach (m; FieldNameTuple!E)
    {
        static assert(hasMember!(SubmissionEntry, m), "unknown member: " ~ E.stringof ~ "." ~ m);
        __traits(getMember, entry, m) = __traits(getMember, op, m);
    }

    return entry;
}

/**
 * Template function to help set `SubmissionEntry` `user_data` field.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      data = data to set to the `SubmissionEntry`
 *
 * Note: data are passed by ref and must live during whole operation.
 */
ref SubmissionEntry setUserData(D)(return ref SubmissionEntry entry, ref D data) @trusted
{
    pragma(inline);
    entry.user_data = cast(ulong)(cast(void*)&data);
    return entry;
}

/**
 * Template function to help set `SubmissionEntry` `user_data` field. This differs to `setUserData`
 * in that it emplaces the provided data directly into SQE `user_data` field and not the pointer to
 * the data.
 *
 * Because of that, data must be of `ulong.sizeof`.
 */
ref SubmissionEntry setUserDataRaw(D)(return ref SubmissionEntry entry, auto ref D data) @trusted
    if (D.sizeof == ulong.sizeof)
{
    pragma(inline);
    entry.user_data = *(cast(ulong*)(cast(void*)&data));
    return entry;
}

/**
 * Helper function to retrieve data set directly to the `CompletionEntry` user_data (set by `setUserDataRaw`).
 */
D userDataAs(D)(ref CompletionEntry entry) @trusted
    if (D.sizeof == ulong.sizeof)
{
    pragma(inline);
    return *(cast(D*)(cast(void*)&entry.user_data));
}

ref SubmissionEntry prepRW(return ref SubmissionEntry entry, Operation op,
    int fd = -1, const void* addr = null, uint len = 0, ulong offset = 0) @safe
{
    pragma(inline);
    entry.opcode = op;
    entry.fd = fd;
    entry.off = offset;
    entry.flags = SubmissionEntryFlags.NONE;
    entry.ioprio = 0;
    entry.addr = cast(ulong)addr;
    entry.len = len;
    entry.rw_flags = ReadWriteFlags.NONE;
	entry.user_data = 0;
    entry.buf_index = 0;
    entry.personality = 0;
    entry.file_index = 0;
    entry.addr3 = 0;
    entry.__pad2[0] = 0;
    return entry;
}

/**
 * Prepares `nop` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 */
ref SubmissionEntry prepNop(return ref SubmissionEntry entry) @safe
{
    entry.prepRW(Operation.NOP);
    return entry;
}

/**
 * Prepares `readv` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor of file we are operating on
 *      offset = offset
 *      buffer = iovec buffers to be used by the operation
 */
ref SubmissionEntry prepReadv(V)(return ref SubmissionEntry entry, int fd, ref const V buffer, long offset) @trusted
    if (is(V == iovec[]) || is(V == iovec))
{
    static if (is(V == iovec[]))
    {
        assert(buffer.length, "Empty buffer");
        assert(buffer.length < uint.max, "Too many iovec buffers");
        return entry.prepRW(Operation.READV, fd, cast(void*)&buffer[0], cast(uint)buffer.length, offset);
    }
    else return entry.prepRW(Operation.READV, fd, cast(void*)&buffer, 1, offset);
}

/**
 * Prepares `writev` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor of file we are operating on
 *      offset = offset
 *      buffer = iovec buffers to be used by the operation
 */
ref SubmissionEntry prepWritev(V)(return ref SubmissionEntry entry, int fd, ref const V buffer, long offset) @trusted
    if ((is(Unqual!V == U[], U) && is(Unqual!U == iovec)) || is(Unqual!V == iovec))
{
    static if (is(typeof(buffer.length)))
    {
        assert(buffer.length, "Empty buffer");
        assert(buffer.length < uint.max, "Too many iovec buffers");
        return entry.prepRW(Operation.WRITEV, fd, cast(void*)&buffer[0], cast(uint)buffer.length, offset);
    }
    else return entry.prepRW(Operation.WRITEV, fd, cast(void*)&buffer, 1, offset);
}

/**
 * Same as `prepReadv` but additionally sets `rw_flags` (`RWF_*`, e.g. `HIPRI`, `NOWAIT`).
 * Mirrors liburing's `io_uring_prep_readv2`.
 */
ref SubmissionEntry prepReadv2(V)(return ref SubmissionEntry entry, int fd, ref const V buffer, long offset,
    ReadWriteFlags flags) @trusted
    if (is(V == iovec[]) || is(V == iovec))
{
    entry.prepReadv(fd, buffer, offset);
    entry.rw_flags = flags;
    return entry;
}

/**
 * Same as `prepWritev` but additionally sets `rw_flags` (`RWF_*`).
 * Mirrors liburing's `io_uring_prep_writev2`.
 */
ref SubmissionEntry prepWritev2(V)(return ref SubmissionEntry entry, int fd, ref const V buffer, long offset,
    ReadWriteFlags flags) @trusted
    if ((is(Unqual!V == U[], U) && is(Unqual!U == iovec)) || is(Unqual!V == iovec))
{
    entry.prepWritev(fd, buffer, offset);
    entry.rw_flags = flags;
    return entry;
}

/**
 * Prepares `read_fixed` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor of file we are operating on
 *      offset = offset
 *      buffer = slice to preregistered buffer
 *      bufferIndex = index to the preregistered buffers array buffer belongs to
 */
ref SubmissionEntry prepReadFixed(return ref SubmissionEntry entry, int fd, long offset, ubyte[] buffer, ushort bufferIndex) @safe
{
    assert(buffer.length, "Empty buffer");
    assert(buffer.length < uint.max, "Buffer too large");
    entry.prepRW(Operation.READ_FIXED, fd, cast(void*)&buffer[0], cast(uint)buffer.length, offset);
    entry.buf_index = bufferIndex;
    return entry;
}

/**
 * Prepares `write_fixed` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor of file we are operating on
 *      offset = offset
 *      buffer = slice to preregistered buffer
 *      bufferIndex = index to the preregistered buffers array buffer belongs to
 */
ref SubmissionEntry prepWriteFixed(return ref SubmissionEntry entry, int fd, long offset, ubyte[] buffer, ushort bufferIndex) @safe
{
    assert(buffer.length, "Empty buffer");
    assert(buffer.length < uint.max, "Buffer too large");
    entry.prepRW(Operation.WRITE_FIXED, fd, cast(void*)&buffer[0], cast(uint)buffer.length, offset);
    entry.buf_index = bufferIndex;
    return entry;
}

/**
 * Prepares `recvmsg(2)` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor of file we are operating on
 *      msg = message to operate with
 *      flags = `recvmsg` operation flags
 *
 * Note: Available from Linux 5.3
 *
 * See_Also: `recvmsg(2)` man page for details.
 */
ref SubmissionEntry prepRecvMsg(return ref SubmissionEntry entry, int fd, ref msghdr msg, MsgFlags flags = MsgFlags.NONE) @trusted
{
    entry.prepRW(Operation.RECVMSG, fd, cast(void*)&msg, 1, 0);
    entry.msg_flags = flags;
    return entry;
}

/**
 * Multishot variant of `prepRecvMsg` — keeps posting CQEs for incoming messages until cancelled
 * or an error occurs. Requires provided buffers. Mirrors liburing's `io_uring_prep_recvmsg_multishot`.
 */
ref SubmissionEntry prepRecvmsgMultishot(return ref SubmissionEntry entry, int fd, ref msghdr msg,
    MsgFlags flags = MsgFlags.NONE) @trusted
{
    entry.prepRecvMsg(fd, msg, flags);
    entry.ioprio = cast(ushort)(entry.ioprio | IORING_RECV_MULTISHOT);
    return entry;
}

/**
 * Prepares `sendmsg(2)` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor of file we are operating on
 *      msg = message to operate with
 *      flags = `sendmsg` operation flags
 *
 * Note: Available from Linux 5.3
 *
 * See_Also: `sendmsg(2)` man page for details.
 */
ref SubmissionEntry prepSendMsg(return ref SubmissionEntry entry, int fd, ref msghdr msg, MsgFlags flags = MsgFlags.NONE) @trusted
{
    entry.prepRW(Operation.SENDMSG, fd, cast(void*)&msg, 1, 0);
    entry.msg_flags = flags;
    return entry;
}

/**
 * Prepares `fsync` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor of a file to call `fsync` on
 *      flags = `fsync` operation flags
 */
ref SubmissionEntry prepFsync(return ref SubmissionEntry entry, int fd, FsyncFlags flags = FsyncFlags.NORMAL) @safe
{
    entry.prepRW(Operation.FSYNC, fd);
    entry.fsync_flags = flags;
    return entry;
}

/**
 * Poll the fd specified in the submission queue entry for the events specified in the poll_events
 * field. Unlike poll or epoll without `EPOLLONESHOT`, this interface always works in one shot mode.
 * That is, once the poll operation is completed, it will have to be resubmitted.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = file descriptor to poll
 *      events = events to poll on the FD
 *      flags = poll operation flags
 */
ref SubmissionEntry prepPollAdd(return ref SubmissionEntry entry,
    int fd, PollEvents events, PollFlags flags = PollFlags.NONE) @safe
{
    import std.system : endian, Endian;

    entry.prepRW(Operation.POLL_ADD, fd, null, flags);
    static if (endian == Endian.bigEndian)
        entry.poll_events32 = (events & 0x0000ffffUL) << 16 | (events & 0xffff0000) >> 16;
    else
        entry.poll_events32 = events;
    return entry;
}

/**
 * Multishot variant of `prepPollAdd` — keeps reporting CQEs (each flagged `CQEFlags.MORE`) for
 * the polled events until cancelled or an error. Mirrors liburing's `io_uring_prep_poll_multishot`.
 */
ref SubmissionEntry prepPollMultishot(return ref SubmissionEntry entry,
    int fd, PollEvents events, PollFlags flags = PollFlags.NONE) @safe
{
    return entry.prepPollAdd(fd, events, flags | PollFlags.ADD_MULTI);
}

/**
 * Remove an existing poll request. If found, the res field of the `CompletionEntry` will contain
 * `0`.  If not found, res will contain `-ENOENT`.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      userData = data with the previously issued poll operation
 */
ref SubmissionEntry prepPollRemove(D)(return ref SubmissionEntry entry, ref D userData) @trusted
{
    return entry.prepRW(Operation.POLL_REMOVE, -1, cast(void*)&userData);
}

/**
 * Allow events and user_data update of running poll requests.
 *
 * Note: available from Linux 5.13
 */
ref SubmissionEntry prepPollUpdate(U, V)(return ref SubmissionEntry entry,
    ref U oldUserData, ref V newUserData, PollEvents events = PollEvents.NONE) @trusted
{
    import std.system : endian, Endian;

    PollFlags flags;
    if (events != PollEvents.NONE) flags |= PollFlags.UPDATE_EVENTS;
    if (cast(void*)&oldUserData !is cast(void*)&newUserData) flags |= PollFlags.UPDATE_USER_DATA;

    entry.prepRW(
        Operation.POLL_REMOVE,
        -1,
        cast(void*)&oldUserData,
        flags,
        cast(ulong)cast(void*)&newUserData
    );
    static if (endian == Endian.bigEndian)
        entry.poll_events32 = (events & 0x0000ffffUL) << 16 | (events & 0xffff0000) >> 16;
    else
        entry.poll_events32 = events;
    return entry;
}

/**
 * Prepares `sync_file_range(2)` operation.
 *
 * Sync a file segment with disk, permits fine control when synchronizing the open file referred to
 * by the file descriptor fd with disk.
 *
 * If `len` is 0, then all bytes from `offset` through to the end of file are synchronized.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = is the file descriptor to sync
 *      offset = the starting byte of the file range to be synchronized
 *      len = the length of the range to be synchronized, in bytes
 *      flags = the flags for the command.
 *
 * See_Also: `sync_file_range(2)` for the general description of the related system call.
 *
 * Note: available from Linux 5.2
 */
ref SubmissionEntry prepSyncFileRange(return ref SubmissionEntry entry, int fd, ulong offset, uint len,
    SyncFileRangeFlags flags = SyncFileRangeFlags.WRITE_AND_WAIT) @safe
{
    entry.prepRW(Operation.SYNC_FILE_RANGE, fd, null, len, offset);
    entry.sync_range_flags = flags;
    return entry;
}

/**
 * This command will register a timeout operation.
 *
 * A timeout will trigger a wakeup event on the completion ring for anyone waiting for events. A
 * timeout condition is met when either the specified timeout expires, or the specified number of
 * events have completed. Either condition will trigger the event. The request will complete with
 * `-ETIME` if the timeout got completed through expiration of the timer, or `0` if the timeout got
 * completed through requests completing on their own. If the timeout was cancelled before it
 * expired, the request will complete with `-ECANCELED`.
 *
 * Applications may delete existing timeouts before they occur with `TIMEOUT_REMOVE` operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      time = reference to `time64` data structure
 *      count = completion event count
 *      flags = define if it's a relative or absolute time
 *
 * Note: Available from Linux 5.4
 */
ref SubmissionEntry prepTimeout(return ref SubmissionEntry entry, ref KernelTimespec time,
    ulong count = 0, TimeoutFlags flags = TimeoutFlags.REL) @trusted
{
    entry.prepRW(Operation.TIMEOUT, -1, cast(void*)&time, 1, count);
    entry.timeout_flags = flags;
    return entry;
}

/**
 * Prepares operations to remove existing timeout registered using `TIMEOUT`operation.
 *
 * Attempt to remove an existing timeout operation. If the specified timeout request is found and
 * cancelled successfully, this request will terminate with a result value of `-ECANCELED`. If the
 * timeout request was found but expiration was already in progress, this request will terminate
 * with a result value of `-EALREADY`. If the timeout request wasn't found, the request will
 * terminate with a result value of `-ENOENT`.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      userData = user data provided with the previously issued timeout operation
 *
 * Note: Available from Linux 5.5
 */
ref SubmissionEntry prepTimeoutRemove(D)(return ref SubmissionEntry entry, ref D userData) @trusted
{
    return entry.prepRW(Operation.TIMEOUT_REMOVE, -1, cast(void*)&userData);
}

/**
 * Prepares operations to update existing timeout registered using `TIMEOUT`operation.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      userData = user data provided with the previously issued timeout operation
 *      time = reference to `time64` data structure with a new time spec
 *      flags = define if it's a relative or absolute time
 *
 * Note: Available from Linux 5.11
 */
ref SubmissionEntry prepTimeoutUpdate(D)(return ref SubmissionEntry entry,
    ref KernelTimespec time, ref D userData, TimeoutFlags flags) @trusted
{
    entry.prepRW(Operation.TIMEOUT_REMOVE, -1, cast(void*)&userData, 0, cast(ulong)(cast(void*)&time));
    entry.timeout_flags = flags | TimeoutFlags.UPDATE;
    return entry;
}

/**
 * Prepares `accept4(2)` operation.
 *
 * See_Also: `accept4(2)`` for the general description of the related system call.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      fd = socket file descriptor
 *      addr = reference to one of sockaddr structires to be filled with accepted client address
 *      addrlen = reference to addrlen field that would be filled with accepted client address length
 *
 * Note: Available from Linux 5.5
 */
ref SubmissionEntry prepAccept(ADDR)(return ref SubmissionEntry entry, int fd, ref ADDR addr, ref socklen_t addrlen,
    AcceptFlags flags = AcceptFlags.NONE) @trusted
{
    entry.prepRW(Operation.ACCEPT, fd, cast(void*)&addr, 0, cast(ulong)(cast(void*)&addrlen));
    entry.accept_flags = flags;
    return entry;
}

/**
 * Same as `prepAccept`, but fd is put directly into fixed file table on `fileIndex`
 * (or `IORING_FILE_INDEX_ALLOC` to let the kernel pick a free slot, from Linux 5.19; the
 * slot is then returned in the CQE's `res`).
 * Note: available from Linux 5.15
 */
ref SubmissionEntry prepAcceptDirect(ADDR)(return ref SubmissionEntry entry, int fd, ref ADDR addr, ref socklen_t addrlen,
    uint fileIndex, AcceptFlags flags = AcceptFlags.NONE) @trusted
{
    entry.prepRW(Operation.ACCEPT, fd, cast(void*)&addr, 0, cast(ulong)(cast(void*)&addrlen));
    entry.accept_flags = flags;
    entry.file_index = (fileIndex == IORING_FILE_INDEX_ALLOC) ? IORING_FILE_INDEX_ALLOC : (fileIndex + 1);
    return entry;
}

/**
 * Multishot variant of `prepAccept` — keeps accepting incoming connections, posting a CQE per
 * accepted socket until cancelled or an error. Mirrors liburing's `io_uring_prep_multishot_accept`.
 *
 * Note: available from Linux 5.19
 */
ref SubmissionEntry prepMultishotAccept(ADDR)(return ref SubmissionEntry entry, int fd, ref ADDR addr,
    ref socklen_t addrlen, AcceptFlags flags = AcceptFlags.NONE) @trusted
{
    entry.prepAccept(fd, addr, addrlen, flags);
    entry.ioprio = cast(ushort)(entry.ioprio | IORING_ACCEPT_MULTISHOT);
    return entry;
}

/**
 * Same as `prepMultishotAccept`, but accepted fds are installed directly into the fixed file
 * table; the kernel picks free slots (`IORING_FILE_INDEX_ALLOC`). Mirrors liburing's
 * `io_uring_prep_multishot_accept_direct`.
 *
 * Note: available from Linux 5.19
 */
ref SubmissionEntry prepMultishotAcceptDirect(ADDR)(return ref SubmissionEntry entry, int fd, ref ADDR addr,
    ref socklen_t addrlen, AcceptFlags flags = AcceptFlags.NONE) @trusted
{
    entry.prepMultishotAccept(fd, addr, addrlen, flags);
    entry.file_index = IORING_FILE_INDEX_ALLOC;
    return entry;
}

/**
 * Prepares operation that cancels existing async work.
 *
 * This works with any read/write request, accept,send/recvmsg, etc. There’s an important
 * distinction to make here with the different kinds of commands. A read/write on a regular file
 * will generally be waiting for IO completion in an uninterruptible state. This means it’ll ignore
 * any signals or attempts to cancel it, as these operations are uncancellable. io_uring can cancel
 * these operations if they haven’t yet been started. If they have been started, cancellations on
 * these will fail. Network IO will generally be waiting interruptibly, and can hence be cancelled
 * at any time. The completion event for this request will have a result of 0 if done successfully,
 * `-EALREADY` if the operation is already in progress, and `-ENOENT` if the original request
 * specified cannot be found. For cancellation requests that return `-EALREADY`, io_uring may or may
 * not cause this request to be stopped sooner. For blocking IO, the original request will complete
 * as it originally would have. For IO that is cancellable, it will terminate sooner if at all
 * possible.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      userData = `user_data` field of the request that should be cancelled
 *
 * Note: Available from Linux 5.5
 */
ref SubmissionEntry prepCancel(D)(return ref SubmissionEntry entry, ref D userData, uint flags = 0) @trusted
{
    entry.prepRW(Operation.ASYNC_CANCEL, -1, cast(void*)&userData);
    entry.cancel_flags = cast(CancelFlags)flags;
    return entry;
}

/**
 * Prepares an async cancel that matches in-flight requests by file descriptor rather than by
 * `user_data`. Mirrors liburing's `io_uring_prep_cancel_fd`; `IORING_ASYNC_CANCEL_FD` is always
 * set, additional `CancelFlags` (e.g. `ALL`, `FD_FIXED`) may be passed in `flags`.
 */
ref SubmissionEntry prepCancelFd(return ref SubmissionEntry entry, int fd, uint flags = 0) @safe
{
    entry.prepRW(Operation.ASYNC_CANCEL, fd, null, 0, 0);
    entry.cancel_flags = cast(CancelFlags)(flags | CancelFlags.CANCEL_FD);
    return entry;
}

/**
 * Prepares linked timeout operation.
 *
 * This request must be linked with another request through `IOSQE_IO_LINK` which is described below.
 * Unlike `IORING_OP_TIMEOUT`, `IORING_OP_LINK_TIMEOUT` acts on the linked request, not the completion
 * queue. The format of the command is otherwise like `IORING_OP_TIMEOUT`, except there's no
 * completion event count as it's tied to a specific request. If used, the timeout specified in the
 * command will cancel the linked command, unless the linked command completes before the
 * timeout. The timeout will complete with `-ETIME` if the timer expired and the linked request was
 * attempted cancelled, or `-ECANCELED` if the timer got cancelled because of completion of the linked
 * request.
 *
 * Note: Available from Linux 5.5
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      time = time specification
 *      flags = define if it's a relative or absolute time
 */
ref SubmissionEntry prepLinkTimeout(return ref SubmissionEntry entry, ref KernelTimespec time, TimeoutFlags flags = TimeoutFlags.REL) @trusted
{
    entry.prepRW(Operation.LINK_TIMEOUT, -1, cast(void*)&time, 1, 0);
    entry.timeout_flags = flags;
    return entry;
}

/**
 * Note: Available from Linux 5.5
 */
ref SubmissionEntry prepConnect(ADDR)(return ref SubmissionEntry entry, int fd, ref const(ADDR) addr) @trusted
{
    return entry.prepRW(Operation.CONNECT, fd, cast(void*)&addr, 0, ADDR.sizeof);
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepFilesUpdate(return ref SubmissionEntry entry, int[] fds, int offset) @safe
{
    return entry.prepRW(Operation.FILES_UPDATE, -1, cast(void*)&fds[0], cast(uint)fds.length, offset);
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepFallocate(return ref SubmissionEntry entry, int fd, int mode, long offset, long len) @trusted
{
    return entry.prepRW(Operation.FALLOCATE, fd, cast(void*)len, mode, offset);
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepOpenat(return ref SubmissionEntry entry, int fd, const(char)* path, int flags, uint mode)
{
    entry.prepRW(Operation.OPENAT, fd, cast(void*)path, mode, 0);
    entry.open_flags = flags;
    return entry;
}

/**
 * Same as `prepOpenat`, but relative to the current working directory (`AT_FDCWD`).
 * Mirrors liburing's `io_uring_prep_open`.
 *
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepOpen(return ref SubmissionEntry entry, const(char)* path, int flags, uint mode)
{
    return prepOpenat(entry, AT_FDCWD, path, flags, mode);
}

/**
 * Same as `prepOpenat`, but fd is put directly into fixed file table on `fileIndex`
 * (or `IORING_FILE_INDEX_ALLOC` to let the kernel pick a free slot, from Linux 5.19; the
 * slot is then returned in the CQE's `res`).
 * Note: available from Linux 5.15
 */
ref SubmissionEntry prepOpenatDirect(return ref SubmissionEntry entry, int fd, const(char)* path, int flags, uint mode, uint fileIndex)
{
    entry.prepRW(Operation.OPENAT, fd, cast(void*)path, mode, 0);
    entry.open_flags = flags;
    entry.file_index = (fileIndex == IORING_FILE_INDEX_ALLOC) ? IORING_FILE_INDEX_ALLOC : (fileIndex + 1);
    return entry;
}

/**
 * Same as `prepOpenatDirect`, but relative to the current working directory (`AT_FDCWD`).
 * Mirrors liburing's `io_uring_prep_open_direct`.
 *
 * Note: available from Linux 5.15
 */
ref SubmissionEntry prepOpenDirect(return ref SubmissionEntry entry, const(char)* path, int flags, uint mode, uint fileIndex)
{
    return prepOpenatDirect(entry, AT_FDCWD, path, flags, mode, fileIndex);
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepClose(return ref SubmissionEntry entry, int fd) @safe
{
    return entry.prepRW(Operation.CLOSE, fd);
}

/**
 * Same as `prepClose` but operation works directly with fd registered in fixed file table on index `fileIndex`.
 * Note: Available from Linux 5.15
 */
ref SubmissionEntry prepCloseDirect(return ref SubmissionEntry entry, int fd, uint fileIndex) @safe
{
    entry.prepRW(Operation.CLOSE, fd);
    entry.file_index = fileIndex+1;
    return entry;
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepRead(return ref SubmissionEntry entry, int fd, ubyte[] buffer, long offset) @safe
{
    return entry.prepRW(Operation.READ, fd, cast(void*)&buffer[0], cast(uint)buffer.length, offset);
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepWrite(return ref SubmissionEntry entry, int fd, const(ubyte)[] buffer, long offset) @trusted
{
    return entry.prepRW(Operation.WRITE, fd, cast(void*)&buffer[0], cast(uint)buffer.length, offset);
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepStatx(Statx)(return ref SubmissionEntry entry, int fd, const(char)* path,
    int flags, uint mask, ref Statx statxbuf)
{
    entry.prepRW(Operation.STATX, fd, cast(void*)path, mask, cast(ulong)(cast(void*)&statxbuf));
    entry.statx_flags = flags;
    return entry;
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepFadvise(return ref SubmissionEntry entry, int fd, long offset, uint len, int advice) @safe
{
    entry.prepRW(Operation.FADVISE, fd, null, len, offset);
    entry.fadvise_advice = advice;
    return entry;
}

/**
 * 64-bit length variant of `prepFadvise` — `len` is passed in `sqe->addr`, so it is not capped
 * to 32 bits. Mirrors liburing's `io_uring_prep_fadvise64` (new in liburing 2.9).
 */
ref SubmissionEntry prepFadvise64(return ref SubmissionEntry entry, int fd, long offset, ulong len, int advice) @safe
{
    entry.prepRW(Operation.FADVISE, fd, null, 0, offset);
    entry.addr = len;
    entry.fadvise_advice = advice;
    return entry;
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepMadvise(return ref SubmissionEntry entry, const(ubyte)[] block, int advice) @trusted
{
    entry.prepRW(Operation.MADVISE, -1, cast(void*)&block[0], cast(uint)block.length, 0);
    entry.fadvise_advice = advice;
    return entry;
}

/**
 * 64-bit length variant of `prepMadvise` — the block length is passed in `sqe->off`, so it is
 * not capped to 32 bits. Mirrors liburing's `io_uring_prep_madvise64` (new in liburing 2.9).
 */
ref SubmissionEntry prepMadvise64(return ref SubmissionEntry entry, const(ubyte)[] block, int advice) @trusted
{
    entry.prepRW(Operation.MADVISE, -1, cast(void*)&block[0], 0, block.length);
    entry.fadvise_advice = advice;
    return entry;
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepSend(return ref SubmissionEntry entry,
    int sockfd, const(ubyte)[] buf, MsgFlags flags = MsgFlags.NONE) @trusted
{
    entry.prepRW(Operation.SEND, sockfd, cast(void*)&buf[0], cast(uint)buf.length, 0);
    entry.msg_flags = flags;
    return entry;
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepRecv(return ref SubmissionEntry entry,
    int sockfd, ubyte[] buf, MsgFlags flags = MsgFlags.NONE) @trusted
{
    entry.prepRW(Operation.RECV, sockfd, cast(void*)&buf[0], cast(uint)buf.length, 0);
    entry.msg_flags = flags;
    return entry;
}

/**
 * Variant that uses registered buffers group.
 *
 * Note: Available from Linux 5.7
 */
ref SubmissionEntry prepRecv(return ref SubmissionEntry entry,
    int sockfd, ushort gid, uint len, MsgFlags flags = MsgFlags.NONE) @safe
{
    entry.prepRW(Operation.RECV, sockfd, null, len, 0);
    entry.msg_flags = flags;
    entry.buf_group = gid;
    entry.flags |= SubmissionEntryFlags.BUFFER_SELECT;
    return entry;
}

/**
 * Multishot variant of `prepRecv` — keeps posting CQEs for incoming data until cancelled or an
 * error. Mirrors liburing's `io_uring_prep_recv_multishot`.
 */
ref SubmissionEntry prepRecvMultishot(return ref SubmissionEntry entry,
    int sockfd, ubyte[] buf, MsgFlags flags = MsgFlags.NONE) @trusted
{
    entry.prepRecv(sockfd, buf, flags);
    entry.ioprio = cast(ushort)(entry.ioprio | IORING_RECV_MULTISHOT);
    return entry;
}

/// ditto — variant that uses a registered buffer group (the practical multishot setup).
ref SubmissionEntry prepRecvMultishot(return ref SubmissionEntry entry,
    int sockfd, ushort gid, uint len, MsgFlags flags = MsgFlags.NONE) @safe
{
    entry.prepRecv(sockfd, gid, len, flags);
    entry.ioprio = cast(ushort)(entry.ioprio | IORING_RECV_MULTISHOT);
    return entry;
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepOpenat2(return ref SubmissionEntry entry, int fd, const char *path, ref OpenHow how) @trusted
{
    return entry.prepRW(Operation.OPENAT2, fd, cast(void*)path, cast(uint)OpenHow.sizeof, cast(ulong)(cast(void*)&how));
}

/**
 * Same as `prepOpenat2`, but fd is put directly into fixed file table on `fileIndex`
 * (or `IORING_FILE_INDEX_ALLOC` to let the kernel pick a free slot, from Linux 5.19; the
 * slot is then returned in the CQE's `res`).
 * Note: available from Linux 5.15
 */
 ref SubmissionEntry prepOpenat2Direct(return ref SubmissionEntry entry, int fd, const char *path, ref OpenHow how, uint fileIndex) @trusted
{
    entry.prepRW(Operation.OPENAT2, fd, cast(void*)path, cast(uint)OpenHow.sizeof, cast(ulong)(cast(void*)&how));
    entry.file_index = (fileIndex == IORING_FILE_INDEX_ALLOC) ? IORING_FILE_INDEX_ALLOC : (fileIndex + 1);
    return entry;
}

/**
 * Note: Available from Linux 5.6
 */
ref SubmissionEntry prepEpollCtl(return ref SubmissionEntry entry, int epfd, int fd, int op, ref epoll_event ev) @trusted
{
    return entry.prepRW(Operation.EPOLL_CTL, epfd, cast(void*)&ev, op, fd);
}

/**
 * Note: Available from Linux 5.7
 *
 * This splice operation can be used to implement sendfile by splicing to an intermediate pipe
 * first, then splice to the final destination. In fact, the implementation of sendfile in kernel
 * uses splice internally.
 *
 * NOTE that even if fd_in or fd_out refers to a pipe, the splice operation can still fail with
 * EINVAL if one of the fd doesn't explicitly support splice operation, e.g. reading from terminal
 * is unsupported from kernel 5.7 to 5.11. Check issue #291 for more information.
 *
 * Either fd_in or fd_out must be a pipe.
 *
 * Params
 *   fd_in = input file descriptor
 *   off_in = If fd_in refers to a pipe, off_in must be -1.
 *            If fd_in does not refer to a pipe and off_in is -1, then bytes are read from
 *            fd_in starting from the file offset and it is adjust appropriately;
 *            If fd_in does not refer to a pipe and off_in is not -1, then the starting
 *            offset of fd_in will be off_in.
 *   fd_out = output filedescriptor
 *   off_out = The description of off_in also applied to off_out.
 *   len = Up to len bytes would be transfered between file descriptors.
 *   splice_flags = see man splice(2) for description of flags.
 */
ref SubmissionEntry prepSplice(return ref SubmissionEntry entry,
    int fd_in, ulong off_in,
    int fd_out, ulong off_out,
    uint len, uint splice_flags) @safe
{
    entry.prepRW(Operation.SPLICE, fd_out, null, len, off_out);
    entry.splice_off_in = off_in;
    entry.splice_fd_in = fd_in;
    entry.splice_flags = splice_flags;
    return entry;
}

/**
 * Note: Available from Linux 5.7
 *
 * Params:
 *    entry = `SubmissionEntry` to prepare
 *    buf   = buffers to provide
 *    len   = length of each buffer to add
 *    bgid  = buffers group id
 *    bid   = starting buffer id
 */
ref SubmissionEntry prepProvideBuffers(return ref SubmissionEntry entry, ubyte[][] buf, uint len, ushort bgid, int bid) @safe
{
    assert(buf.length <= int.max, "Too many buffers");
    assert(len <= uint.max, "Buffer too large");
    version (assert) {
        foreach (b; buf) assert(b.length <= len, "Invalid buffer length");
    }
    entry.prepRW(Operation.PROVIDE_BUFFERS, cast(int)buf.length, cast(void*)&buf[0][0], len, bid);
    entry.buf_group = bgid;
    return entry;
}

/// ditto
ref SubmissionEntry prepProvideBuffers(size_t M, size_t N)(return ref SubmissionEntry entry, ref ubyte[M][N] buf, ushort bgid, int bid) @safe
{
    static assert(N <= int.max, "Too many buffers");
    static assert(M <= uint.max, "Buffer too large");
    entry.prepRW(Operation.PROVIDE_BUFFERS, cast(int)N, cast(void*)&buf[0][0], cast(uint)M, bid);
    entry.buf_group = bgid;
    return entry;
}

/// ditto
ref SubmissionEntry prepProvideBuffer(size_t N)(return ref SubmissionEntry entry, ref ubyte[N] buf, ushort bgid, int bid) @safe
{
    static assert(N <= uint.max, "Buffer too large");
    entry.prepRW(Operation.PROVIDE_BUFFERS, 1, cast(void*)&buf[0], cast(uint)N, bid);
    entry.buf_group = bgid;
    return entry;
}

/// ditto
ref SubmissionEntry prepProvideBuffer(return ref SubmissionEntry entry, ref ubyte[] buf, ushort bgid, int bid) @safe
{
    assert(buf.length <= uint.max, "Buffer too large");
    entry.prepRW(Operation.PROVIDE_BUFFERS, 1, cast(void*)&buf[0], cast(uint)buf.length, bid);
    entry.buf_group = bgid;
    return entry;
}

/**
 * Note: Available from Linux 5.7
 */
ref SubmissionEntry prepRemoveBuffers(return ref SubmissionEntry entry, int nr, ushort bgid) @safe
{
    entry.prepRW(Operation.REMOVE_BUFFERS, nr);
    entry.buf_group = bgid;
    return entry;
}

/**
 * Note: Available from Linux 5.8
 */
ref SubmissionEntry prepTee(return ref SubmissionEntry entry, int fd_in, int fd_out, uint nbytes, uint flags) @safe
{
    entry.prepRW(Operation.TEE, fd_out, null, nbytes, 0);
    entry.splice_off_in = 0;
    entry.splice_fd_in = fd_in;
    entry.splice_flags = flags;
    return entry;
}

/**
 * Note: Available from Linux 5.11
 */
ref SubmissionEntry prepShutdown(return ref SubmissionEntry entry, int fd, int how) @safe
{
    return entry.prepRW(Operation.SHUTDOWN, fd, null, how, 0);
}

/**
 * Note: Available from Linux 5.11
 */
ref SubmissionEntry prepRenameat(return ref SubmissionEntry entry,
    int olddfd, const(char)* oldpath, int newfd, const(char)* newpath, int flags)
{
    entry.prepRW(Operation.RENAMEAT, olddfd, cast(void*)oldpath, newfd, cast(ulong)cast(void*)newpath);
    entry.rename_flags = flags;
    return entry;
}

/**
 * Same as `prepRenameat`, but both paths are relative to the current working directory
 * (`AT_FDCWD`) and no flags are used. Mirrors liburing's `io_uring_prep_rename`.
 *
 * Note: Available from Linux 5.11
 */
ref SubmissionEntry prepRename(return ref SubmissionEntry entry, const(char)* oldpath, const(char)* newpath)
{
    return prepRenameat(entry, AT_FDCWD, oldpath, AT_FDCWD, newpath, 0);
}

/**
 * Note: Available from Linux 5.11
 */
ref SubmissionEntry prepUnlinkat(return ref SubmissionEntry entry, int dirfd, const(char)* path, int flags)
{
    entry.prepRW(Operation.UNLINKAT, dirfd, cast(void*)path, 0, 0);
    entry.unlink_flags = flags;
    return entry;
}

/**
 * Same as `prepUnlinkat`, but relative to the current working directory (`AT_FDCWD`).
 * Mirrors liburing's `io_uring_prep_unlink`.
 *
 * Note: Available from Linux 5.11
 */
ref SubmissionEntry prepUnlink(return ref SubmissionEntry entry, const(char)* path, int flags)
{
    return prepUnlinkat(entry, AT_FDCWD, path, flags);
}

/**
 * Note: Available from Linux 5.15
 */
ref SubmissionEntry prepMkdirat(return ref SubmissionEntry entry, int dirfd, const(char)* path, mode_t mode)
{
    entry.prepRW(Operation.MKDIRAT, dirfd, cast(void*)path, mode, 0);
    return entry;
}

/**
 * Same as `prepMkdirat`, but relative to the current working directory (`AT_FDCWD`).
 * Mirrors liburing's `io_uring_prep_mkdir`.
 *
 * Note: Available from Linux 5.15
 */
ref SubmissionEntry prepMkdir(return ref SubmissionEntry entry, const(char)* path, mode_t mode)
{
    return prepMkdirat(entry, AT_FDCWD, path, mode);
}

/**
 * Note: Available from Linux 5.15
 */
ref SubmissionEntry prepSymlinkat(return ref SubmissionEntry entry, const(char)* target, int newdirfd, const(char)* linkpath)
{
    entry.prepRW(Operation.SYMLINKAT, newdirfd, cast(void*)target, 0, cast(ulong)cast(void*)linkpath);
    return entry;
}

/**
 * Same as `prepSymlinkat`, but `linkpath` is relative to the current working directory
 * (`AT_FDCWD`). Mirrors liburing's `io_uring_prep_symlink`.
 *
 * Note: Available from Linux 5.15
 */
ref SubmissionEntry prepSymlink(return ref SubmissionEntry entry, const(char)* target, const(char)* linkpath)
{
    return prepSymlinkat(entry, target, AT_FDCWD, linkpath);
}

/**
 * Note: Available from Linux 5.15
 */
ref SubmissionEntry prepLinkat(return ref SubmissionEntry entry,
    int olddirfd, const(char)* oldpath,
    int newdirfd, const(char)* newpath, int flags)
{
    entry.prepRW(Operation.LINKAT, olddirfd, cast(void*)oldpath, newdirfd, cast(ulong)cast(void*)newpath);
    entry.hardlink_flags = flags;
    return entry;
}

/**
 * Note: Available from Linux 5.15
 */
ref SubmissionEntry prepLink(return ref SubmissionEntry entry,
    const(char)* oldpath, const(char)* newpath, int flags)
{
    return prepLinkat(entry, AT_FDCWD, oldpath, AT_FDCWD, newpath, flags);
}

// ref SubmissionEntry prepMsgRingCqeFlags(return ref SubmissionEntry entry,
//     int fd, uint len, ulong data, uint flags, uint cqe_flags) @trusted
// {
        // io_uring_prep_rw(IORING_OP_MSG_RING, sqe, fd, NULL, len, data);
        // sqe->msg_ring_flags = IORING_MSG_RING_FLAGS_PASS | flags;
        // sqe->file_index = cqe_flags;
// }

/**
 * Note: Available from Linux 5.18
 */
ref SubmissionEntry prepMsgRing(return ref SubmissionEntry entry,
    int fd, uint len, ulong data, uint flags)
{
    entry.prepRW(Operation.MSG_RING, fd, null, len, data);
    entry.msg_ring_flags = flags;
    return entry;
}

/**
 * Sends a (registered) file descriptor `sourceFd` to another ring `fd`, installing it into the
 * target ring's fixed file table at `targetFd` (or `IORING_FILE_INDEX_ALLOC` to let the kernel
 * pick a slot). Mirrors liburing's `io_uring_prep_msg_ring_fd`.
 *
 * Note: Available from Linux 6.0
 */
ref SubmissionEntry prepMsgRingFd(return ref SubmissionEntry entry,
    int fd, int sourceFd, int targetFd, ulong data, uint flags) @trusted
{
    entry.prepRW(Operation.MSG_RING, fd, cast(void*)cast(size_t)IORING_MSG_SEND_FD, 0, data);
    entry.addr3 = cast(ulong)sourceFd;
    entry.file_index = (cast(uint)targetFd == IORING_FILE_INDEX_ALLOC)
        ? IORING_FILE_INDEX_ALLOC : (targetFd + 1);
    entry.msg_ring_flags = flags;
    return entry;
}

/// ditto — variant that always lets the kernel allocate the target slot.
ref SubmissionEntry prepMsgRingFdAlloc(return ref SubmissionEntry entry,
    int fd, int sourceFd, ulong data, uint flags) @trusted
{
    return entry.prepMsgRingFd(fd, sourceFd, cast(int)IORING_FILE_INDEX_ALLOC, data, flags);
}

/**
 * Note: Available from Linux 5.19
 */
ref SubmissionEntry prepGetxattr(return ref SubmissionEntry entry,
    const(char)* name, char* value, const(char)* path, uint len)
{
    entry.prepRW(Operation.GETXATTR, 0, name, len, cast(ulong)cast(void*)value);
    entry.addr3 = cast(ulong)cast(void*)path;
    entry.xattr_flags = 0;
    return entry;
}

/**
 * Note: Available from Linux 5.19
 */
ref SubmissionEntry prepSetxattr(return ref SubmissionEntry entry,
    const(char)* name, const(char)* value, const(char)* path, uint len, int flags)
{
    entry.prepRW(Operation.SETXATTR, 0, name, len, cast(ulong)cast(void*)value);
    entry.addr3 = cast(ulong)cast(void*)path;
    entry.xattr_flags = flags;
    return entry;
}

/**
 * Note: Available from Linux 5.19
 */
ref SubmissionEntry prepFgetxattr(return ref SubmissionEntry entry,
    int fd, const(char)* name, char* value, uint len)
{
    entry.prepRW(Operation.FGETXATTR, fd, name, len, cast(ulong)cast(void*)value);
    entry.xattr_flags = 0;
    return entry;
}

/**
 * Note: Available from Linux 5.19
 */
ref SubmissionEntry prepFsetxattr(return ref SubmissionEntry entry,
    int fd, const(char)* name, const(char)* value, uint len, int flags)
{
    entry.prepRW(Operation.FSETXATTR, fd, name, len, cast(ulong)cast(void*)value);
    entry.xattr_flags = flags;
    return entry;
}

ref SubmissionEntry prepSocket(return ref SubmissionEntry entry,
    int domain, int type, int protocol, uint flags)
{
    entry.prepRW(Operation.SOCKET, domain, null, protocol, type);
    entry.rw_flags = cast(ReadWriteFlags)flags;
    return entry;
}

/**
 * Same as `prepSocket`, but the created socket is installed directly into the fixed file table
 * at `fileIndex` (or `IORING_FILE_INDEX_ALLOC` to let the kernel pick a slot). Mirrors
 * liburing's `io_uring_prep_socket_direct`.
 */
ref SubmissionEntry prepSocketDirect(return ref SubmissionEntry entry,
    int domain, int type, int protocol, uint fileIndex, uint flags) @safe
{
    entry.prepRW(Operation.SOCKET, domain, null, protocol, type);
    entry.rw_flags = cast(ReadWriteFlags)flags;
    entry.file_index = (fileIndex == IORING_FILE_INDEX_ALLOC)
        ? IORING_FILE_INDEX_ALLOC : (fileIndex + 1);
    return entry;
}

/// ditto — variant that always lets the kernel allocate the fixed file slot.
ref SubmissionEntry prepSocketDirectAlloc(return ref SubmissionEntry entry,
    int domain, int type, int protocol, uint flags) @safe
{
    return entry.prepSocketDirect(domain, type, protocol, IORING_FILE_INDEX_ALLOC, flags);
}

/**
 * Prepares zero-copy `send` operation (`IORING_OP_SEND_ZC`).
 *
 * Unlike the regular `send` op, this submits a request that will (when possible) bypass the
 * kernel copy by pinning user pages. Two CQEs are generated per request: the first reports
 * the transfer result (with `CQEFlags.MORE` set), the second is the zero-copy notification
 * (`CQEFlags.NOTIF`) emitted once the kernel is done with the pages and the buffer can be
 * reused. If `IORING_SEND_ZC_REPORT_USAGE` is set in `zc_flags`, the notification's `res`
 * field will contain `IORING_NOTIF_USAGE_ZC_COPIED` when the kernel had to fall back to a
 * copy, or `0` otherwise.
 *
 * Note: Available from Linux 6.0
 */
ref SubmissionEntry prepSendZc(return ref SubmissionEntry entry,
    int sockfd, const(ubyte)[] buf, MsgFlags flags = MsgFlags.NONE, uint zc_flags = 0) @trusted
{
    entry.prepRW(Operation.SEND_ZC, sockfd, cast(void*)buf.ptr, cast(uint)buf.length, 0);
    entry.msg_flags = flags;
    entry.ioprio = cast(ushort)zc_flags;
    return entry;
}

/**
 * Prepares zero-copy `send` operation (`IORING_OP_SEND_ZC`) using a registered buffer.
 *
 * Note: Available from Linux 6.0
 */
ref SubmissionEntry prepSendZcFixed(return ref SubmissionEntry entry,
    int sockfd, const(ubyte)[] buf, MsgFlags flags, uint zc_flags, ushort bufIndex) @trusted
{
    entry.prepSendZc(sockfd, buf, flags, zc_flags);
    entry.ioprio = cast(ushort)(entry.ioprio | IORING_RECVSEND_FIXED_BUF);
    entry.buf_index = bufIndex;
    return entry;
}

/**
 * Prepares zero-copy `sendmsg` operation (`IORING_OP_SENDMSG_ZC`). See `prepSendZc` for the
 * notification semantics.
 *
 * Note: Available from Linux 6.1
 */
ref SubmissionEntry prepSendmsgZc(return ref SubmissionEntry entry, int fd, ref msghdr msg,
    MsgFlags flags = MsgFlags.NONE) @trusted
{
    entry.prepSendMsg(fd, msg, flags);
    entry.opcode = Operation.SENDMSG_ZC;
    return entry;
}

/**
 * Prepares zero-copy `sendmsg` operation (`IORING_OP_SENDMSG_ZC`) using a registered buffer
 * `bufIndex`; the `msg.msg_iov` entries must point into that buffer. Mirrors liburing's
 * `io_uring_prep_sendmsg_zc_fixed`.
 *
 * Note: Available from Linux 6.15
 */
ref SubmissionEntry prepSendmsgZcFixed(return ref SubmissionEntry entry, int fd, ref msghdr msg,
    MsgFlags flags, ushort bufIndex) @trusted
{
    entry.prepSendmsgZc(fd, msg, flags);
    entry.ioprio = cast(ushort)(entry.ioprio | IORING_RECVSEND_FIXED_BUF);
    entry.buf_index = bufIndex;
    return entry;
}

/**
 * Prepares multishot `read` operation (`IORING_OP_READ_MULTISHOT`).
 *
 * Reads are repeated against the same fd using buffers picked from the provided buffer group
 * (`bufGroup`). Each successful CQE will set `CQEFlags.BUFFER` and `CQEFlags.MORE` while the
 * request remains armed. The operation terminates (without `CQEFlags.MORE` set) on EOF, on
 * error, or if no buffer was available (`-ENOBUFS`).
 *
 * Note: Available from Linux 6.7
 */
ref SubmissionEntry prepReadMultishot(return ref SubmissionEntry entry,
    int fd, uint nbytes, long offset, ushort bufGroup) @safe
{
    entry.prepRW(Operation.READ_MULTISHOT, fd, null, nbytes, offset);
    entry.buf_group = bufGroup;
    entry.flags = SubmissionEntryFlags.BUFFER_SELECT;
    return entry;
}

/**
 * Prepares async `waitid(2)` operation (`IORING_OP_WAITID`).
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      idtype = `P_PID`, `P_PGID`, `P_ALL`, or `P_PIDFD`
 *      id     = pid/pgid/pidfd to wait on (ignored for `P_ALL`)
 *      infop  = optional `siginfo_t*` to receive child status (may be `null`)
 *      options = wait options (e.g. `WEXITED | WSTOPPED`)
 *      flags   = currently unused, pass 0
 *
 * Note: Available from Linux 6.7
 */
ref SubmissionEntry prepWaitid(return ref SubmissionEntry entry,
    int idtype, uint id, siginfo_t* infop, int options, uint flags = 0) @trusted
{
    entry.prepRW(Operation.WAITID, cast(int)id, null, cast(uint)idtype, 0);
    entry.waitid_flags = flags;
    entry.file_index = cast(uint)options;
    entry.addr2 = cast(ulong)cast(void*)infop;
    return entry;
}

/**
 * Prepares async futex wait (`IORING_OP_FUTEX_WAIT`). The request completes when the kernel
 * wakes the futex via FUTEX_WAKE or when the request is cancelled.
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      futex = pointer to the futex word (must remain valid until completion)
 *      val   = expected value; the wait fails fast with `-EAGAIN` if `*futex != val`
 *      mask  = bitmask for selective wakes (matches `FUTEX_WAKE` with the same mask). The
 *              value must fit within the size declared by `futex2_flags` — for the common
 *              `FUTEX2_SIZE_U32` case use `FUTEX_BITSET_MATCH_ANY` (`0xFFFFFFFF`); the kernel
 *              rejects masks with bits set above the size with `-EINVAL`.
 *      futex2_flags = `FUTEX2_SIZE_*` plus optional `FUTEX2_PRIVATE` / `FUTEX2_NUMA`.
 *      flags = currently unused, pass 0.
 *
 * Note: Available from Linux 6.7
 */
ref SubmissionEntry prepFutexWait(return ref SubmissionEntry entry,
    const(uint)* futex, ulong val, ulong mask, uint futex2_flags, uint flags = 0) @trusted
{
    entry.prepRW(Operation.FUTEX_WAIT, cast(int)futex2_flags, cast(void*)futex, 0, val);
    entry.futex_flags = flags;
    entry.addr3 = mask;
    return entry;
}

/**
 * Prepares async futex wake (`IORING_OP_FUTEX_WAKE`).
 *
 * Params:
 *      entry = `SubmissionEntry` to prepare
 *      futex = pointer to the futex word
 *      val   = number of waiters to wake
 *      mask  = bitmask to match against waiters. Use `~0UL` to wake any waiter.
 *      futex2_flags = `FUTEX2_SIZE_*` plus optional `FUTEX2_PRIVATE` / `FUTEX2_NUMA`.
 *      flags = currently unused, pass 0.
 *
 * Note: Available from Linux 6.7
 */
ref SubmissionEntry prepFutexWake(return ref SubmissionEntry entry,
    const(uint)* futex, ulong val, ulong mask, uint futex2_flags, uint flags = 0) @trusted
{
    entry.prepRW(Operation.FUTEX_WAKE, cast(int)futex2_flags, cast(void*)futex, 0, val);
    entry.futex_flags = flags;
    entry.addr3 = mask;
    return entry;
}

/**
 * Prepares async vectored futex wait (`IORING_OP_FUTEX_WAITV`). The request completes when
 * any of the `nr_futex` entries is woken.
 *
 * Note: Available from Linux 6.7
 */
ref SubmissionEntry prepFutexWaitv(return ref SubmissionEntry entry,
    const(futex_waitv)* futex, uint nr_futex, uint flags = 0) @trusted
{
    entry.prepRW(Operation.FUTEX_WAITV, 0, cast(void*)futex, nr_futex, 0);
    entry.futex_flags = flags;
    return entry;
}

/**
 * Prepares async `ftruncate(2)` operation (`IORING_OP_FTRUNCATE`). `len` is the desired file
 * length in bytes.
 *
 * Note: Available from Linux 6.9
 */
ref SubmissionEntry prepFtruncate(return ref SubmissionEntry entry, int fd, long len) @safe
{
    entry.prepRW(Operation.FTRUNCATE, fd, null, 0, len);
    return entry;
}

/**
 * Prepares `IORING_OP_FIXED_FD_INSTALL` — promote a registered direct fd into a real fd in
 * the process file table. `fd` is the index into the registered-files table (the SQE is
 * issued with `IOSQE_FIXED_FILE` automatically). On success the new real fd is returned in
 * the CQE's `res` field.
 *
 * `flags` accepts `IORING_FIXED_FD_NO_CLOEXEC` to skip setting `O_CLOEXEC` on the new fd.
 *
 * Note: Available from Linux 6.8
 */
ref SubmissionEntry prepFixedFdInstall(return ref SubmissionEntry entry,
    int fd, uint flags = 0) @safe
{
    entry.prepRW(Operation.FIXED_FD_INSTALL, fd, null, 0, 0);
    entry.flags = cast(SubmissionEntryFlags)(entry.flags | SubmissionEntryFlags.FIXED_FILE);
    entry.install_fd_flags = flags;
    return entry;
}

/**
 * Prepares async `bind(2)` operation (`IORING_OP_BIND`).
 *
 * Note: Available from Linux 6.11
 */
ref SubmissionEntry prepBind(ADDR)(return ref SubmissionEntry entry,
    int fd, ref const(ADDR) addr, uint addrlen) @trusted
{
    entry.prepRW(Operation.BIND, fd, cast(void*)&addr, 0, addrlen);
    return entry;
}

/**
 * Prepares async `listen(2)` operation (`IORING_OP_LISTEN`).
 *
 * Note: Available from Linux 6.11
 */
ref SubmissionEntry prepListen(return ref SubmissionEntry entry, int fd, int backlog) @safe
{
    entry.prepRW(Operation.LISTEN, fd, null, backlog, 0);
    return entry;
}

/**
 * Prepares async `epoll_wait(2)` (`IORING_OP_EPOLL_WAIT`). `events` receives up to
 * `maxEvents` ready events; the CQE's `res` field reports the number of events filled in.
 *
 * Note: Available from Linux 6.15
 */
ref SubmissionEntry prepEpollWait(return ref SubmissionEntry entry,
    int epfd, epoll_event[] events, uint flags = 0) @trusted
{
    assert(events.length && events.length <= int.max, "events buffer length");
    entry.prepRW(Operation.EPOLL_WAIT, epfd, cast(void*)events.ptr, cast(uint)events.length, 0);
    entry.rw_flags = cast(ReadWriteFlags)flags;
    return entry;
}

/**
 * Prepares zero-copy receive (`IORING_OP_RECV_ZC`). The receive uses a pre-registered
 * interface queue (`registerIfq`, available in a later phase) addressed by `ifqIdx`; the
 * kernel fills a provided buffer ring with received packet payloads without copying. Returns
 * one or more CQEs marked with `CQEFlags.MORE` (multishot) or a single CQE without `MORE`
 * (one-shot).
 *
 * Note: Available from Linux 6.15. Requires a configured NIC zerocopy-RX ifq, so this op is
 * functionally testable only on hosts with a supported network interface.
 */
ref SubmissionEntry prepRecvZc(return ref SubmissionEntry entry, int sockfd, uint len,
    MsgFlags flags, uint ifqIdx) @safe
{
    entry.prepRW(Operation.RECV_ZC, sockfd, null, len, 0);
    entry.msg_flags = flags;
    entry.zcrx_ifq_idx = ifqIdx;
    return entry;
}

/**
 * Prepares vectored read against a registered buffer (`IORING_OP_READV_FIXED`). Each iovec
 * must point into the registered buffer identified by `bufIndex`. `rwFlags` accepts the same
 * bits as `preadv2(2)` (e.g. `RWF_HIPRI`, `RWF_NOWAIT`).
 *
 * Note: Available from Linux 6.15
 */
ref SubmissionEntry prepReadvFixed(return ref SubmissionEntry entry,
    int fd, const(iovec)[] iovecs, long offset, ReadWriteFlags rwFlags, ushort bufIndex) @trusted
{
    assert(iovecs.length && iovecs.length <= int.max, "iovecs length");
    entry.prepRW(Operation.READV_FIXED, fd, cast(void*)iovecs.ptr, cast(uint)iovecs.length, offset);
    entry.rw_flags = rwFlags;
    entry.buf_index = bufIndex;
    return entry;
}

/**
 * Prepares vectored write against a registered buffer (`IORING_OP_WRITEV_FIXED`). See
 * `prepReadvFixed` for parameter semantics.
 *
 * Note: Available from Linux 6.15
 */
ref SubmissionEntry prepWritevFixed(return ref SubmissionEntry entry,
    int fd, const(iovec)[] iovecs, long offset, ReadWriteFlags rwFlags, ushort bufIndex) @trusted
{
    assert(iovecs.length && iovecs.length <= int.max, "iovecs length");
    entry.prepRW(Operation.WRITEV_FIXED, fd, cast(void*)iovecs.ptr, cast(uint)iovecs.length, offset);
    entry.rw_flags = rwFlags;
    entry.buf_index = bufIndex;
    return entry;
}

/**
 * Prepares async `pipe2(2)` (`IORING_OP_PIPE`). `fds[0]` will receive the read end, `fds[1]`
 * the write end on completion. `pipeFlags` accepts `O_CLOEXEC`, `O_DIRECT`, `O_NONBLOCK` —
 * same bits as the `flags` argument of `pipe2(2)`.
 *
 * Note: Available from Linux 6.16
 */
ref SubmissionEntry prepPipe(return ref SubmissionEntry entry,
    return ref int[2] fds, int pipeFlags = 0) @trusted
{
    entry.prepRW(Operation.PIPE, 0, cast(void*)fds.ptr, 0, 0);
    entry.pipe_flags = cast(uint)pipeFlags;
    return entry;
}

/**
 * Prepares async `pipe2(2)` writing the fds into the registered files table starting at
 * `fileIndex`. `fileIndex == IORING_FILE_INDEX_ALLOC` asks the kernel to pick two free slots.
 * The two ends land in consecutive table slots; on completion the CQE `res` reports the
 * starting slot.
 *
 * Note: Available from Linux 6.16
 */
ref SubmissionEntry prepPipeDirect(return ref SubmissionEntry entry,
    return ref int[2] fds, uint fileIndex, int pipeFlags = 0) @trusted
{
    entry.prepPipe(fds, pipeFlags);
    // The kernel encodes "alloc" as the special sentinel; otherwise the value is offset by 1
    // so that 0 can still mean "no fixed slot". This mirrors upstream io_uring_prep_pipe_direct.
    entry.file_index = (fileIndex == IORING_FILE_INDEX_ALLOC) ? IORING_FILE_INDEX_ALLOC : (fileIndex + 1);
    return entry;
}

/**
 * Prepares a 128-byte `nop` (`IORING_OP_NOP128`). Only meaningful on rings created with
 * `SetupFlags.SQE128` — exposes the second-half SQE payload for kernels/code that need to
 * exercise the SQE128 layout.
 *
 * Note: Available from Linux 6.19
 */
ref SubmissionEntry prepNop128(return ref SubmissionEntry entry) @safe
{
    entry.prepRW(Operation.NOP128, -1, null, 0, 0);
    return entry;
}

/**
 * Prepares a `uring_cmd` (`IORING_OP_URING_CMD`). `cmdOp` is the sub-command (e.g. one of
 * `SOCKET_URING_OP_*` for socket fds, or a driver-specific value such as
 * `BLOCK_URING_CMD_DISCARD` for block-device fds).
 *
 * The 16-byte command payload should be written into `entry.addr3` etc. by callers (or use
 * a higher-level helper such as `prepCmdSock`). Use `prepUringCmd128` and `SetupFlags.SQE128`
 * for commands needing the 80-byte large-SQE payload.
 *
 * Note: Available from Linux 5.19
 */
ref SubmissionEntry prepUringCmd(return ref SubmissionEntry entry, int fd, uint cmdOp) @safe
{
    entry.opcode = Operation.URING_CMD;
    entry.fd = fd;
    entry.cmd_op = cmdOp;
    entry.__pad1 = 0;
    entry.addr = 0;
    entry.len = 0;
    return entry;
}

/// ditto, but for 128-byte SQEs.
ref SubmissionEntry prepUringCmd128(return ref SubmissionEntry entry, int fd, uint cmdOp) @safe
{
    entry.prepUringCmd(fd, cmdOp);
    entry.opcode = Operation.URING_CMD128;
    return entry;
}

/**
 * Prepares a socket `uring_cmd` (`SOCKET_URING_OP_GETSOCKOPT` / `SOCKET_URING_OP_SETSOCKOPT`,
 * etc.). Mirrors `io_uring_prep_cmd_sock`.
 *
 * Note: Available from Linux 6.7
 */
ref SubmissionEntry prepCmdSock(return ref SubmissionEntry entry, uint cmdOp, int fd,
    uint level, uint optname, scope void* optval, uint optlen) @trusted
{
    entry.prepUringCmd(fd, cmdOp);
    entry.optval = cast(ulong)optval;
    entry.optname = optname;
    entry.optlen = optlen;
    entry.level = level;
    return entry;
}

/**
 * Prepares `SOCKET_URING_OP_GETSOCKNAME` (`peer = 0`) or `SOCKET_URING_OP_GETPEERNAME`
 * (`peer = 1`). The socket name is written to `*sockaddr_len` bytes of `*sockaddr`; on
 * completion `*sockaddr_len` is updated.
 *
 * Note: Available from Linux 6.19
 */
ref SubmissionEntry prepCmdGetsockname(return ref SubmissionEntry entry, int fd,
    sockaddr* sockaddr_, socklen_t* sockaddr_len, int peer) @trusted
{
    entry.prepUringCmd(fd, SOCKET_URING_OP_GETSOCKNAME);
    entry.addr = cast(ulong)sockaddr_;
    entry.addr3 = cast(ulong)sockaddr_len;
    entry.optlen = cast(uint)peer;
    return entry;
}

/**
 * Prepares `BLOCK_URING_CMD_DISCARD` (`IORING_OP_URING_CMD` over a block device fd). Issues
 * an asynchronous discard of `nbytes` bytes starting at `offset`.
 *
 * Note: Available from Linux 6.10
 */
ref SubmissionEntry prepCmdDiscard(return ref SubmissionEntry entry, int fd,
    ulong offset, ulong nbytes) @safe
{
    entry.prepUringCmd(fd, BLOCK_URING_CMD_DISCARD);
    entry.addr = offset;
    entry.addr3 = nbytes;
    return entry;
}

/**
 * Prepares `IORING_OP_MSG_RING` with `IORING_MSG_RING_FLAGS_PASS` so the receiving ring
 * observes the requested `cqeFlags` on the target CQE. Mirrors `io_uring_prep_msg_ring_cqe_flags`.
 *
 * Note: Available from Linux 6.3
 */
ref SubmissionEntry prepMsgRingCqeFlags(return ref SubmissionEntry entry,
    int fd, uint len, ulong data, uint flags, uint cqeFlags) @safe
{
    entry.prepRW(Operation.MSG_RING, fd, null, len, data);
    entry.msg_ring_flags = IORING_MSG_RING_FLAGS_PASS | flags;
    entry.file_index = cqeFlags;
    return entry;
}

/**
 * Prepares a bundled send (`IORING_OP_SEND` with `IORING_RECVSEND_BUNDLE`). A bundle sends as
 * much data as the provided-buffer ring has available in one submission, generating one CQE
 * per buffer consumed; `len` caps the total number of bytes (`0` means unlimited).
 *
 * Mirrors liburing's `io_uring_prep_send_bundle`: the provided-buffer group is not selected
 * here — the caller must set `buf_group` and the `IOSQE_BUFFER_SELECT` flag on the entry.
 *
 * Note: Available from Linux 6.10
 */
ref SubmissionEntry prepSendBundle(return ref SubmissionEntry entry,
    int sockfd, size_t len, MsgFlags flags = MsgFlags.NONE) @safe
{
    // Mirrors liburing's io_uring_prep_send_bundle: a plain SEND with no buffer pointer plus
    // the BUNDLE flag. The provided-buffer group (buf_group + IOSQE_BUFFER_SELECT) is left to
    // the caller, exactly as liburing does.
    entry.prepRW(Operation.SEND, sockfd, null, cast(uint)len, 0);
    entry.msg_flags = flags;
    entry.ioprio = cast(ushort)(entry.ioprio | IORING_RECVSEND_BUNDLE);
    return entry;
}

/**
 * Convenience variant of `prepSendBundle` for the common provided-buffer-ring case. This keeps
 * `prepSendBundle` aligned with liburing while still offering a helper that selects `bufGroup`.
 */
ref SubmissionEntry prepSendBundleSelect(return ref SubmissionEntry entry,
    int sockfd, size_t len, ushort bufGroup, MsgFlags flags = MsgFlags.NONE) @safe
{
    entry.prepSendBundle(sockfd, len, flags);
    entry.flags = cast(SubmissionEntryFlags)(entry.flags | SubmissionEntryFlags.BUFFER_SELECT);
    entry.buf_group = bufGroup;
    return entry;
}

/**
 * Attach a destination address to a previously-prepared `prepSend` SQE — turns it into the
 * equivalent of `sendto(2)`. Useful for `SOCK_DGRAM` sockets.
 *
 * Note: Available from Linux 6.10
 */
ref SubmissionEntry prepSendSetAddr(ADDR)(return ref SubmissionEntry entry,
    ref const ADDR dest, ushort addrLen) @trusted
{
    entry.addr2 = cast(ulong)cast(void*)&dest;
    entry.addr_len = addrLen;
    return entry;
}

private:

// uring cleanup
void dispose(ref Uring uring) @trusted
{
    if (uring.payload is null) return;
    // debug printf("uring(%d): dispose(%d)\n", uring.payload.fd, uring.payload.refs);
    if (--uring.payload.refs == 0)
    {
        import std.traits : hasElaborateDestructor;
        // debug printf("uring(%d): free\n", uring.payload.fd);
        static if (hasElaborateDestructor!UringDesc)
            destroy(*uring.payload); // call possible destructors
        free(cast(void*)uring.payload);
    }
    uring.payload = null;
}

// system fields descriptor
struct UringDesc
{
    nothrow @nogc:

    int fd;
    int enterFd;        // fd (or registered ring index) passed to io_uring_enter(2)
    bool regRing;       // true once registerRingFd() succeeded
    pid_t ownerPid;     // process and thread (ownerToken) whose table holds the index
    ulong owner;
    size_t refs;
    SetupParameters params;
    SubmissionQueue sq;
    CompletionQueue cq;

    bool appMem;        // NO_MMAP: rings and SQEs are in the caller's memory, never unmapped here

    ~this() @trusted
    {
        // the index lives in the owner thread's table: on another thread it would be another
        // ring's, so the ring stays registered there until that thread exits; without an fd
        // (REGISTERED_FD_ONLY) unregistering the index destroys the ring
        if (regRing && onOwnerThread())
        {
            io_uring_rsrc_update up;
            up.offset = cast(uint)enterFd;
            doRegister(RegisterOpCode.UNREGISTER_RING_FDS, &up, 1);
        }
        if (!appMem)
        {
            if (sq.ring) munmap(sq.ring, sq.ringSize);
            if (sq.sqesPtr) munmap(sq.sqesPtr, sq.entries * sq.stride);
            if (cq.ring && cq.ring != sq.ring) munmap(cq.ring, cq.ringSize);
        }
        if (fd >= 0) close(fd);
    }

    // Called when the ring gets an index in the calling thread's table of registered rings.
    void setOwner() @trusted
    {
        owner = ownerToken();
        ownerPid = getpid();
    }

    bool onOwnerThread() const @trusted
    {
        return owner == ownerToken() && ownerPid == getpid();
    }

    // The fd for io_uring_enter(2) on the calling thread, `ENTER_REGISTERED_RING` added to
    // `flags` when it is the registered index. On another thread than the index's owner the
    // real fd, `-EBADF` for a ring without one. Only a thread local read, no syscall (a forked
    // child starts with a new token).
    int enterTarget(ref EnterFlags flags) const @safe
    {
        pragma(inline, true);
        if (_expect(!regRing, true)) return enterFd;
        if (_expect(owner == tlsOwnerToken, true))
        {
            flags |= EnterFlags.ENTER_REGISTERED_RING;
            return enterFd;
        }
        return fd >= 0 ? fd : -EBADF;
    }

    // io_uring_register(2) on this ring: its fd when it has one (also after registerRingFd),
    // else its index on the owner thread. Returns the result or `-errno`.
    int doRegister(RegisterOpCode opcode, const(void)* arg, uint nrArgs) @trusted
    {
        int r;
        if (fd >= 0) r = io_uring_register(fd, opcode, arg, nrArgs);
        else
        {
            if (!onOwnerThread()) return -EBADF;
            r = io_uring_register(enterFd,
                cast(RegisterOpCode)(opcode | RegisterOpCode.REGISTER_USE_REGISTERED_RING), arg, nrArgs);
        }
        return r < 0 ? -errno : r;
    }

    private auto mapRings() @trusted
    {
        sq.ringSize = params.sq_off.array + params.sq_entries * uint.sizeof;
        // CQE32 rings store 32-byte CQEs, so the kernel doubles the cqes area (see the kernel's
        // rings_size() / liburing's cq->ring_sz). CQE_MIXED does NOT double — its 32-byte CQEs
        // each consume two of the regular 16-byte slots.
        immutable cqeSize = (params.flags & SetupFlags.CQE32)
            ? 2 * CompletionEntry.sizeof : CompletionEntry.sizeof;
        cq.ringSize = params.cq_off.cqes + params.cq_entries * cqeSize;

        if (params.features & SetupFeatures.SINGLE_MMAP)
        {
            if (cq.ringSize > sq.ringSize) sq.ringSize = cq.ringSize;
            cq.ringSize = sq.ringSize;
        }

        if (appMem) // the rings (SQ and CQ) are in one region of the caller's memory
            sq.ring = cast(void*)cast(size_t)params.cq_off.user_addr;
        else
            sq.ring = mmap(null, sq.ringSize,
                PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE,
                fd, SetupParameters.SUBMISSION_QUEUE_RING_OFFSET
            );

        if (sq.ring == MAP_FAILED)
        {
            sq.ring = null;
            return -errno;
        }

        if (appMem || (params.features & SetupFeatures.SINGLE_MMAP))
            cq.ring = sq.ring;
        else
        {
            cq.ring = mmap(null, cq.ringSize,
                PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE,
                fd, SetupParameters.COMPLETION_QUEUE_RING_OFFSET
            );

            if (cq.ring == MAP_FAILED)
            {
                cq.ring = null;
                return -errno; // cleanup is done in struct destructors
            }
        }

        uint entries    = *cast(uint*)(sq.ring + params.sq_off.ring_entries);
        sq.khead        = cast(uint*)(sq.ring + params.sq_off.head);
        sq.ktail        = cast(uint*)(sq.ring + params.sq_off.tail);
        sq.localTail    = *sq.ktail;
        sq.ringMask     = *cast(uint*)(sq.ring + params.sq_off.ring_mask);
        sq.kflags       = cast(uint*)(sq.ring + params.sq_off.flags);
        sq.kdropped     = cast(uint*)(sq.ring + params.sq_off.dropped);

        // Indirection array of indexes to the sqes array (head and tail are pointing to this array).
        // As we don't need some fancy mappings, just initialize it with constant indexes and forget about it.
        // That way, head and tail are actually indexes to our sqes array.
        if (!(params.flags & SetupFlags.NO_SQARRAY))
        {
            foreach (i; 0..entries)
            {
                *((cast(uint*)(sq.ring + params.sq_off.array)) + i) = i;
            }
        }

        // Each SQE is 64 bytes by default, or 128 bytes if the ring was created with
        // `IORING_SETUP_SQE128`. The standard SubmissionEntry struct is 64 bytes; in SQE128
        // mode the trailing 64 bytes are reserved for the `cmd[]` payload of URING_CMD128
        // requests and must be addressable via the mmap region.
        sq.stride = (params.flags & SetupFlags.SQE128) ? 128 : 64;
        sq.entries = entries;
        sq.rewind = (params.flags & SetupFlags.SQ_REWIND) != 0;
        sq.sqeMixed = (params.flags & SetupFlags.SQE_MIXED) != 0;

        auto psqes = appMem ? cast(void*)cast(size_t)params.sq_off.user_addr : mmap(
            null, cast(size_t)entries * sq.stride,
            PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE,
            fd, SetupParameters.SUBMISSION_QUEUE_ENTRIES_OFFSET
        );

        if (psqes == MAP_FAILED) return -errno;
        sq.sqesPtr = psqes;

        entries = *cast(uint*)(cq.ring + params.cq_off.ring_entries);
        cq.khead        = cast(uint*)(cq.ring + params.cq_off.head);
        cq.localHead    = *cq.khead;
        cq.ktail        = cast(uint*)(cq.ring + params.cq_off.tail);
        cq.ringMask     = *cast(uint*)(cq.ring + params.cq_off.ring_mask);
        cq.koverflow    = cast(uint*)(cq.ring + params.cq_off.overflow);
        cq.shift        = (params.flags & SetupFlags.CQE32) ? 1 : 0;
        cq.mixed        = (params.flags & SetupFlags.CQE_MIXED) != 0;
        cq.cqes         = (cast(CompletionEntry*)(cq.ring + params.cq_off.cqes))[0..entries << cq.shift];
        cq.kflags       = cast(uint*)(cq.ring + params.cq_off.flags);
        return 0;
    }
}

/// Wraper for `SubmissionEntry` queue
struct SubmissionQueue
{
    nothrow @nogc:

    // mmaped fields
    uint* khead; // controlled by kernel
    uint* ktail; // controlled by us
    uint* kflags; // controlled by kernel (ie IORING_SQ_NEED_WAKEUP)
    uint* kdropped; // counter of invalid submissions (out of bound index)
    uint ringMask; // constant mask used to determine array index from head/tail

    // mmap details (for cleanup)
    void* ring; // pointer to the mmaped region
    size_t ringSize; // size of mmaped memory block

    // Raw SQE storage. The stride is 64 for default rings and 128 for `SetupFlags.SQE128`
    // rings — the kernel always exposes the 64-byte SQE struct at the start of each slot,
    // and (in SQE128 mode) 64 bytes of trailing `cmd[]` payload for `IORING_OP_URING_CMD128`.
    void* sqesPtr;
    uint  entries;
    uint  stride; // bytes per SQE slot (64 or 128)
    bool  rewind;
    bool  sqeMixed;

    uint localTail; // used for batch submission

    uint head() const @safe pure
    {
        return rewind ? 0 : atomicLoad!(MemoryOrder.acq)(*khead);
    }

    uint tail() const @safe pure { return localTail; }

    void flushTail() @safe pure
    {
        pragma(inline, true);
        if (rewind) return;
        // debug printf("SQ updating tail: %d\n", localTail);
        atomicStore!(MemoryOrder.rel)(*ktail, localTail);
    }

    void submitted(int submitted) @safe pure
    {
        pragma(inline, true);
        if (!rewind || submitted <= 0) return;
        if (submitted >= localTail) { localTail = 0; return; }
        // Partial submit on a SQ_REWIND ring: the kernel rewound its head to 0, so the
        // SQEs it didn't consume must be compacted down to slot 0 to survive the next submit.
        immutable rem = localTail - submitted;
        foreach (i; 0 .. rem)
            copySlot(i, cast(uint)submitted + i);
        localTail = rem;
    }

    SubmissionQueueFlags flags() const @safe pure
    {
        return cast(SubmissionQueueFlags)atomicLoad!(MemoryOrder.raw)(*kflags);
    }

    /**
     * `SQPOLL`: does the kernel thread sleep, so that it has to be woken by
     * `EnterFlags.SQ_WAKEUP`? To be called after `flushTail`.
     *
     * The full barrier makes the tail store visible to the kernel before the flags are
     * read. The kernel thread does the same in the opposite order before it sleeps (sets
     * `NEED_WAKEUP`, barrier, reads the tail), so one side always sees the other's store.
     * Without it the wakeup can be lost. Same as `io_uring_smp_mb()` in liburing.
     */
    bool needsWakeup() const @safe
    {
        fullBarrier();
        return (flags & SubmissionQueueFlags.NEED_WAKEUP) != 0;
    }

    bool full() const @safe pure { return entries == length; }

    size_t length() const @safe pure { return tail - head; }

    size_t capacity() const @safe pure { return entries - length; }

    /// Return a ref to the slot at `i & ringMask`. Stride-aware: in SQE128 rings, the slot
    /// covers 128 bytes; the standard SQE fields are in the first 64, the trailing 64 are
    /// accessible via the `cmd[]` zero-length array on `SubmissionEntry`.
    pragma(inline, true)
    ref SubmissionEntry slot(uint i) @system pure return
    {
        // `entry-by-byte-offset` to honour the runtime stride.
        return *cast(SubmissionEntry*)(cast(ubyte*)sqesPtr + cast(size_t)(i & ringMask) * stride);
    }

    ref SubmissionEntry next()() @trusted pure return
    {
        assert(!full, "SumbissionQueue is full");
        return slot(localTail++);
    }

    ref SubmissionEntry next128()() @trusted pure return
    {
        if (!sqeMixed) return next();

        auto idx = reserve128Slot();
        return slot(idx);
    }

    void put()(auto ref SubmissionEntry entry) @trusted pure
    {
        if (sqeMixed && is128Operation(entry.opcode))
        {
            auto idx = reserve128Slot();
            slot(idx) = entry;
            clearSlot(idx + 1); // second half of the 128-byte op must not keep stale payload
        }
        else
        {
            assert(!full, "SumbissionQueue is full");
            auto idx = localTail++;
            slot(idx) = entry;
            clearSlotTail(idx);
        }
    }

    void put(OP)(auto ref OP op)
        if (!is(OP == SubmissionEntry))
    {
        if (sqeMixed)
        {
            // The opcode isn't known until the op is materialised, so stage into a temp and
            // route through the 128-aware put() — a NOP128/URING_CMD128 must get two slots.
            SubmissionEntry e = SubmissionEntry.init;
            () @trusted { e.fill(op); }();
            put(e);
        }
        else
        {
            assert(!full, "SumbissionQueue is full");
            auto idx = localTail++;
            clearSlot(idx);
            () @trusted { slot(idx).fill(op); }();
        }
    }

    private void putWith(alias FN, ARGS...)(auto ref ARGS args)
    {
        import std.traits : Parameters, ParameterStorageClass, ParameterStorageClassTuple;

        static assert(
            Parameters!FN.length >= 1
            && is(Parameters!FN[0] == SubmissionEntry)
            && ParameterStorageClassTuple!FN[0] == ParameterStorageClass.ref_,
            "Alias function must accept at least `ref SubmissionEntry`");

        static assert(
            is(typeof(FN(slot(localTail), args))),
            "Provided function is not callable with " ~ (Parameters!((ref SubmissionEntry e, ARGS args) {})).stringof);

        if (sqeMixed)
        {
            // Stage into a temp: FN may build a 128-byte op, which needs the 128-aware path.
            SubmissionEntry e = SubmissionEntry.init;
            () @trusted { FN(e, args); }();
            put(e);
        }
        else
        {
            assert(!full, "SumbissionQueue is full");
            auto idx = localTail++;
            clearSlot(idx);
            () @trusted { FN(slot(idx), args); }();
        }
    }

    uint dropped() const @safe pure { return atomicLoad!(MemoryOrder.raw)(*kdropped); }

    private uint reserve128Slot() @trusted pure
    {
        assert(sqeMixed, "Ring was not created with SQE_MIXED");

        auto h = head;
        auto t = localTail;
        if (((t + 1) & ringMask) == 0)
        {
            assert((t + 2) - h < entries, "SumbissionQueue does not have room for wrapped SQE128");
            auto pad = &slot(t);
            *pad = SubmissionEntry.init;
            (*pad).opcode = Operation.NOP;
            (*pad).fd = -1;
            (*pad).flags = SubmissionEntryFlags.CQE_SKIP_SUCCESS;
            localTail = t + 1;
            t = localTail;
        }
        else
        {
            assert((t + 1) - h < entries, "SumbissionQueue does not have room for SQE128");
        }

        localTail = t + 2;
        return t;
    }

    private ubyte* slotBytes(uint i) @system pure nothrow @nogc return
    {
        return cast(ubyte*)sqesPtr + cast(size_t)(i & ringMask) * stride;
    }

    // copies the whole runtime slot (`SubmissionEntry` assignment would drop the SQE128 tail)
    private void copySlot(uint dst, uint src) @trusted pure nothrow @nogc
    {
        import core.stdc.string : memcpy;
        auto d = slotBytes(dst);
        auto s = slotBytes(src);
        if (d !is s) memcpy(d, s, stride); // distinct slots never overlap
    }

    private void clearSlot(uint idx) @trusted pure nothrow @nogc
    {
        import core.stdc.string : memset;
        memset(slotBytes(idx), 0, stride);
    }

    // clears the part of an SQE128 slot past the `SubmissionEntry` header
    private void clearSlotTail(uint idx) @trusted pure nothrow @nogc
    {
        import core.stdc.string : memset;
        if (stride > SubmissionEntry.sizeof)
            memset(slotBytes(idx) + SubmissionEntry.sizeof, 0, stride - SubmissionEntry.sizeof);
    }
}

private bool is128Operation(Operation op) @safe pure nothrow @nogc
{
    return op == Operation.NOP128 || op == Operation.URING_CMD128;
}

struct CompletionQueue
{
    nothrow @nogc:

    // mmaped fields
    uint* khead; // controlled by us (increment after entry at head was read)
    uint* ktail; // updated by kernel
    uint* koverflow;
    uint* kflags;
    CompletionEntry[] cqes; // array of entries (fixed length)

    uint ringMask; // constant mask used to determine array index from head/tail
    uint shift; // 1 for CQE32 rings, 0 for 16-byte and CQE_MIXED rings
    bool mixed; // CQE_MIXED ring: head/tail count 16-byte slots, a 32-byte CQE spans two

    // mmap details (for cleanup)
    void* ring;
    size_t ringSize;

    uint localHead; // used for bulk reading

    uint head() const @safe pure { return localHead; }
    uint tail() const @safe pure { return atomicLoad!(MemoryOrder.acq)(*ktail); }

    void flushHead() @safe pure
    {
        pragma(inline, true);
        // debug printf("CQ updating head: %d\n", localHead);
        atomicStore!(MemoryOrder.rel)(*khead, localHead);
    }

    bool empty() const @safe pure { return head == tail; }

    ref CompletionEntry front() @safe pure return
    {
        assert(!empty, "CompletionQueue is empty");
        return cqes[(localHead & ringMask) << shift];
    }

    void popFront() @safe pure
    {
        pragma(inline);
        assert(!empty, "CompletionQueue is empty");
        localHead += cqeSlots(front);
        flushHead();
    }

    size_t length() const @safe pure
    {
        immutable t = tail;
        // On non-mixed rings head/tail already count logical CQEs. On CQE_MIXED rings they
        // count 16-byte slots (a 32-byte CQE spans two), so walk to get the logical count.
        if (!mixed) return t - localHead;
        size_t n;
        for (uint h = localHead; h != t; n++)
            h += cqeSlots(cqes[(h & ringMask) << shift]);
        return n;
    }

    /// Peek at entry by index without consuming (0 = front)
    ref const(CompletionEntry) peekAt(size_t i) const @safe pure return
    {
        assert(i < length, "peekAt index out of range");
        uint h = localHead;
        foreach (_; 0..i)
        {
            auto cqe = &cqes[(h & ringMask) << shift];
            h += cqeSlots(*cqe);
        }
        return cqes[(h & ringMask) << shift];
    }

    uint overflow() const @safe pure { return atomicLoad!(MemoryOrder.raw)(*koverflow); }

    /// Runtime CQ flags - written by the application, shouldn't be modified by the kernel.
    void flags(CQRingFlags flags) @safe pure { atomicStore!(MemoryOrder.raw)(*kflags, flags); }
}

private uint cqeSlots(ref const CompletionEntry cqe) @safe pure nothrow @nogc
{
    return (cqe.flags & CQEFlags.F_32) ? 2 : 1;
}

private size_t systemPageSize() @trusted nothrow @nogc
{
    import core.sys.posix.unistd : sysconf, _SC_PAGESIZE;

    immutable r = sysconf(_SC_PAGESIZE);
    return r > 0 ? cast(size_t)r : 0;
}

private size_t roundUpToPage(size_t value, size_t pageSize) @safe pure nothrow @nogc
{
    if (pageSize == 0 || value > size_t.max - (pageSize - 1)) return 0;
    return ((value + pageSize - 1) / pageSize) * pageSize;
}

// Identity of the calling thread for the indexes in its table of registered rings: 0 until
// the thread needs one, then unique in the process (and together with the pid across fork).
// A forked child starts with 0 again (atfork handler), so inherited rings are entered by fd.
ulong tlsOwnerToken;
shared ulong lastOwnerToken;
private shared bool atforkSet;

// druntime's declaration isn't nothrow @nogc
private extern (C) int pthread_atfork(void function() nothrow @nogc, void function() nothrow @nogc,
    void function() nothrow @nogc) nothrow @nogc;

private extern (C) void during_resetOwnerToken() nothrow @nogc { tlsOwnerToken = 0; }

ulong ownerToken() @trusted nothrow @nogc
{
    if (_expect(tlsOwnerToken == 0, false))
    {
        import core.atomic : atomicOp, cas;
        if (cas(&atforkSet, false, true)) pthread_atfork(null, null, &during_resetOwnerToken);
        tlsOwnerToken = atomicOp!"+="(lastOwnerToken, 1);
    }
    return tlsOwnerToken;
}

// Page rounded sizes of the regions of a NO_MMAP ring.
private struct RingMemLayout
{
    size_t sqesSize;    // SQE array
    size_t ringsSize;   // rings header, CQEs and the SQ index array
}

// Entries normalised and region sizes computed as the kernel's io_uring_create() and
// rings_size() do; the rings header size and alignment from IO_URING_QUERY_SCQ when the
// kernel answers it (Linux 6.19), else the 64 / 64 of all kernels before.
private int ringMemLayout(uint entries, ref const SetupParameters params, out RingMemLayout l)
    @trusted nothrow @nogc
{
    enum uint maxEntries = 32_768;              // IORING_MAX_ENTRIES
    enum uint maxCqEntries = 2 * maxEntries;    // IORING_MAX_CQ_ENTRIES

    static uint roundUpPow2(uint v) @safe pure nothrow @nogc
    {
        uint p = 1;
        while (p < v) p <<= 1;
        return p;
    }

    immutable flags = params.flags;
    immutable pageSize = systemPageSize();
    if (pageSize == 0 || entries == 0) return -EINVAL;
    if (entries > maxEntries)
    {
        if (!(flags & SetupFlags.CLAMP)) return -EINVAL;
        entries = maxEntries;
    }
    immutable sq = roundUpPow2(entries);
    uint cq = 2 * sq;
    if (flags & SetupFlags.CQSIZE)
    {
        cq = params.cq_entries;
        if (cq == 0) return -EINVAL;
        if (cq > maxCqEntries)
        {
            if (!(flags & SetupFlags.CLAMP)) return -EINVAL;
            cq = maxCqEntries;
        }
        cq = roundUpPow2(cq);
        if (cq < sq) return -EINVAL;
    }
    if (((flags & SetupFlags.SQE_MIXED) && sq < 2) || ((flags & SetupFlags.CQE_MIXED) && cq < 2))
        return -EOVERFLOW;

    size_t hdrSize = 64, hdrAlign = 64;
    io_uring_query_scq scq;
    io_uring_query_hdr query;
    query.query_data = cast(ulong)cast(void*)&scq;
    query.query_op = IO_URING_QUERY_SCQ;
    query.size = scq.sizeof;
    if (Uring.registerQuery(query) == 0 && query.result == 0 && scq.hdr_size > 0
        && scq.hdr_size < pageSize && scq.hdr_alignment > 0
        && (scq.hdr_alignment & (scq.hdr_alignment - 1)) == 0 && scq.hdr_alignment < pageSize)
    {
        hdrSize = cast(size_t)scq.hdr_size;
        hdrAlign = cast(size_t)scq.hdr_alignment;
    }

    size_t rings = hdrSize + cast(size_t)cq * CompletionEntry.sizeof;
    if (flags & SetupFlags.CQE32) rings *= 2; // the kernel doubles the header too
    rings = (rings + hdrAlign - 1) & ~(hdrAlign - 1);
    if (!(flags & SetupFlags.NO_SQARRAY)) rings += cast(size_t)sq * uint.sizeof;

    l.sqesSize = roundUpToPage(cast(size_t)sq * ((flags & SetupFlags.SQE128) ? 128 : 64), pageSize);
    l.ringsSize = roundUpToPage(rings, pageSize);
    return 0;
}

// Checks a region of caller memory for a NO_MMAP ring.
private int checkRingMem(const(void)[] region, size_t size) @trusted nothrow @nogc
{
    if (region.ptr is null) return -EFAULT;
    if (cast(size_t)region.ptr % systemPageSize() != 0) return -EINVAL;
    if (region.length < size) return -ENOMEM;
    return 0;
}

// Does the layout the kernel reported for a NO_MMAP ring fit the caller's regions?
private bool ringMemFits(ref const SetupParameters p, const(void)[] sqes, const(void)[] rings)
    @trusted pure nothrow @nogc
{
    immutable sqesLen = sqes.length, ringsLen = rings.length;
    // mapRings takes the addresses from the params: they must be the checked regions
    if (p.sq_off.user_addr != cast(size_t)sqes.ptr || p.cq_off.user_addr != cast(size_t)rings.ptr)
        return false;
    immutable sqeSize = (p.flags & SetupFlags.SQE128) ? 128 : 64;
    immutable cqeSize = (p.flags & SetupFlags.CQE32) ? 32 : 16;
    if (cast(size_t)p.sq_entries * sqeSize > sqesLen) return false;
    if (p.cq_off.cqes + cast(size_t)p.cq_entries * cqeSize > ringsLen) return false;
    if (!(p.flags & SetupFlags.NO_SQARRAY)
        && p.sq_off.array + cast(size_t)p.sq_entries * uint.sizeof > ringsLen) return false;
    immutable uint[12] header = [p.sq_off.head, p.sq_off.tail, p.sq_off.ring_mask,
        p.sq_off.ring_entries, cast(uint)p.sq_off.flags, p.sq_off.dropped, p.cq_off.head, p.cq_off.tail,
        p.cq_off.ring_mask, p.cq_off.ring_entries, p.cq_off.overflow, cast(uint)p.cq_off.flags];
    foreach (off; header)
    {
        if (off + cast(size_t)uint.sizeof > ringsLen) return false;
    }
    return true;
}

// Full (store -> load) memory barrier, `smp_mb()`.
// Not just `core.atomic.atomicFence()`: it is `pure nothrow` and returns nothing, so older
// dmd (seen with 2.091 - 2.098) removes the call with -O -release as one without an effect.
// Must not be `pure` itself.
private void fullBarrier() @trusted nothrow @nogc
{
    version (GNU)
    {
        import gcc.builtins : __atomic_thread_fence;
        __atomic_thread_fence(5); // __ATOMIC_SEQ_CST
    }
    else
    {
        version (DigitalMars)
        {
            version (D_InlineAsm_X86_64) enum asmFence = true;
            else version (D_InlineAsm_X86) enum asmFence = true;
            else enum asmFence = false;
        }
        else enum asmFence = false;

        static if (asmFence) asm nothrow @nogc { mfence; }
        else
        {
            import core.atomic : atomicFence;
            atomicFence(); // ldc: llvm fence instruction, never removed
        }
    }
}

// just a helper to use atomicStore more easily with older compilers
void atomicStore(MemoryOrder ms, T, V)(ref T val, V newVal) @trusted
{
    pragma(inline, true);
    import core.atomic : store = atomicStore;
    static if (__VERSION__ >= 2089) store!ms(val, newVal);
    else store!ms(*(cast(shared T*)&val), newVal);
}

// just a helper to use atomicLoad more easily with older compilers
T atomicLoad(MemoryOrder ms, T)(ref const T val) @trusted
{
    pragma(inline, true);
    import core.atomic : load = atomicLoad;
    static if (__VERSION__ >= 2089) return load!ms(val);
    else return load!ms(*(cast(const shared T*)&val));
}

version (assert)
{
    import std.range.primitives : ElementType, isInputRange, isOutputRange;
    static assert(isInputRange!Uring && is(ElementType!Uring == CompletionEntry));
    static assert(isOutputRange!(Uring, SubmissionEntry));
}

version (LDC)
{
    import ldc.intrinsics : llvm_expect;
    alias _expect = llvm_expect;
}
else
{
    T _expect(T)(T val, T expected_val) if (__traits(isIntegral, T))
    {
        pragma(inline, true);
        return val;
    }
}
