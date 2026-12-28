module tests.register;

import during;
import tests.base;

import core.stdc.stdlib;
import core.sys.linux.errno;
import core.sys.linux.fcntl;
import core.sys.linux.sys.eventfd;
import core.sys.posix.sys.uio : iovec;
import core.sys.posix.unistd;

import std.algorithm : copy, equal, map;
import std.range : iota;

@("buffers")
unittest
{
    // prepare uring
    Uring io;
    auto res = io.setup(4);
    assert(res >= 0, "Error initializing IO");

    void* ptr;

    // single array
    {
        ptr = malloc(4096);
        assert(ptr);
        scope (exit) free(ptr);

        ubyte[] buffer = (cast(ubyte*)ptr)[0..4096];
        auto r = io.registerBuffers(buffer);
        assert(r == 0);
        r = io.unregisterBuffers();
        assert(r == 0);
    }

    // multidimensional array
    {
        alias BA = ubyte[];
        ubyte[][] mbuffer;
        ptr = malloc(4 * BA.sizeof);
        assert(ptr);
        scope (exit)
        {
            foreach (i; 0..4)
            {
                if (mbuffer[i] !is null) free(&mbuffer[i][0]);
            }
            free(&mbuffer[0]);
        }

        mbuffer = (cast(BA*)ptr)[0..4];
        foreach (i; 0..4)
        {
            ptr = malloc(4096);
            assert(ptr);
            mbuffer[i] = (cast(ubyte*)ptr)[0..4096];
        }

        auto r = io.registerBuffers(mbuffer);
        assert(r == 0);

        // every buffer is registered, not just the first one
        auto zfd = open("/dev/zero", O_RDONLY);
        assert(zfd >= 0, "open /dev/zero");
        scope (exit) close(zfd);
        mbuffer[3][0 .. 16] = 0xAA;
        io.next().prepReadFixed(zfd, 0, mbuffer[3][0 .. 16], 3);
        assert(io.submit(1) == 1);
        assert(io.front.res == 16, "read into the fourth registered buffer");
        io.popFront();
        assert(mbuffer[3][0] == 0 && mbuffer[3][15] == 0);

        r = io.unregisterBuffers();
        assert(r == 0);
    }
}

@("files")
unittest
{
    // prepare uring
    Uring io;
    auto res = io.setup(4);
    assert(res >= 0, "Error initializing IO");

    // prepare some file
    auto fname = getTestFileName!"reg_files";
    ubyte[256] buf;
    iota(0, 256).map!(a => cast(ubyte)a).copy(buf[]);
    auto file = openFile(fname, O_CREAT | O_WRONLY);
    auto wr = write(file, &buf[0], buf.length);
    assert(wr == buf.length);
    close(file);
    scope (exit) unlink(&fname[0]);

    // register file
    file = openFile(fname, O_RDONLY);
    int[] files = (cast(int*)&file)[0..1];
    auto ret = io.registerFiles(files);
    assert(ret == 0);

    // read file
    iovec v;
    v.iov_base = cast(void*)&buf[0];
    v.iov_len = buf.length;
    ret = io.putWith!((ref SubmissionEntry e, ref iovec v)
        {
            e.prepReadv(0, v, 0); // 0 points to the array of registered fds
            e.flags = SubmissionEntryFlags.FIXED_FILE;
        })(v)
        .submit(1);
    assert(ret == 1);
    assert(!io.empty);
    assert(io.front.res == buf.length);
    assert(buf[].equal(iota(0, 256)));
    io.popFront();

    // close and update reg files (5.5)
    close(file);
    files[0] = -1;

    if (checkKernelVersion(5, 5))
    {
        ret = io.registerFilesUpdate(0, files);
        if (ret == -EINVAL)
        {
            version (D_BetterC)
            {
                errmsg = "kernel may not support IORING_REGISTER_FILES_UPDATE";
                return;
            }
            else throw new Exception("kernel may not support IORING_REGISTER_FILES_UPDATE");
        }
        else assert(ret == 1);
    }

    // unregister files
    ret = io.unregisterFiles();
    assert(ret == 0);
}

@("registerFilesUpdate returns the number of updated files")
unittest
{
    if (!checkKernelVersion(5, 5)) return; // IORING_REGISTER_FILES_UPDATE

    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");

    immutable zero = open("/dev/zero", O_RDONLY);
    assert(zero >= 0);
    scope (exit) close(zero);

    int[2] upd;
    upd[0] = zero;
    upd[1] = zero;
    assert(io.registerFilesUpdate(0, upd[]) == -ENXIO, "no file table");

    int[3] files;
    files[0] = -1;
    files[1] = -1;
    files[2] = -1;
    assert(io.registerFiles(files[]) == 0);

    assert(io.registerFilesUpdate(1, upd[]) == 2, "slots 1 and 2");
    assert(io.registerFilesUpdate(2, upd[]) == -EINVAL, "out of the table");

    // the kernel stops at the first descriptor it refuses
    upd[1] = int.max;
    assert(io.registerFilesUpdate(0, upd[]) == 1, "partial update");
    upd[0] = int.max;
    assert(io.registerFilesUpdate(1, upd[]) == -EBADF, "nothing updated");

    // slot 0 holds the file
    ubyte[16] buf = 0xff;
    iovec v;
    v.iov_base = cast(void*)&buf[0];
    v.iov_len = buf.length;
    immutable ret = io.putWith!((ref SubmissionEntry e, ref iovec v)
        {
            e.prepReadv(0, v, 0);
            e.flags = SubmissionEntryFlags.FIXED_FILE;
        })(v)
        .submit(1);
    assert(ret == 1);
    assert(io.front.res == buf.length);
    io.popFront();
    foreach (b; buf) assert(b == 0);

    // entries that clear or skip a slot count as well
    if (checkKernelVersion(5, 12))
    {
        upd[0] = IORING_REGISTER_FILES_SKIP;
        upd[1] = -1;
        assert(io.registerFilesUpdate(0, upd[]) == 2, "skip and clear");
    }
    assert(io.unregisterFiles() == 0);
}

@("eventfd")
unittest
{
    // prepare uring
    Uring io;
    auto res = io.setup(4);
    assert(res >= 0, "Error initializing IO");

    // prepare event fd
    auto evt = eventfd(0, EFD_NONBLOCK);
    assert(evt != -1, "eventfd()");

    // register it
    long ret = io.registerEventFD(evt);
    assert(ret == 0);

    // check that reading from eventfd would block now
    ulong evtData;
    ret = read(evt, &evtData, 8);
    assert(ret == -1);
    assert(errno == EAGAIN);

    // post some op to io_uring
    ret = io.putWith!((ref SubmissionEntry e) => e.prepNop()).submit(1);
    assert(ret == 1);

    // check that event has triggered
    ret = read(evt, &evtData, 8);
    assert(ret == 8);
    assert(!io.empty);

    // and unregister it
    ret = io.unregisterEventFD();
    assert(ret == 0);
}

@("eventfd async")
unittest
{
    if (!checkKernelVersion(5, 6)) return;

    Uring io;
    auto res = io.setup(4);
    assert(res >= 0, "Error initializing IO");

    auto evt = eventfd(0, EFD_NONBLOCK);
    assert(evt != -1, "eventfd()");
    scope (exit) close(evt);

    auto ret = io.registerEventFDAsync(evt);
    assert(ret == 0);
    ret = io.unregisterEventFD();
    assert(ret == 0);
}

@("query opcodes")
unittest
{
    if (!checkKernelVersion(6, 18)) return;

    io_uring_query_opcode op;
    io_uring_query_hdr hdr;
    hdr.query_data = cast(ulong)cast(void*)&op;
    hdr.query_op = IO_URING_QUERY_OPCODES;
    hdr.size = op.sizeof;

    auto ret = Uring.registerQuery(hdr);
    assert(ret == 0);
    assert(hdr.result == 0);
    assert(op.nr_request_opcodes > 0);
}

@("zcrx ctrl without ifq")
unittest
{
    Uring io;
    auto res = io.setup(4);
    assert(res >= 0, "Error initializing IO");

    // no zcrx ifq is registered, so there is nothing to control (-ENXIO on current kernels,
    // -EINVAL on kernels without the opcode)
    zcrx_ctrl ctrl;
    ctrl.op = ZCRX_CTRL_FLUSH_RQ;
    auto ret = io.registerZcrxCtrl(ctrl);
    assert(ret < 0);
}

@("bpf filter task rejects invalid payload")
unittest
{
    // Must not install a working filter: it would stay on the test process for the rest of
    // the run. A zeroed payload has cmd_type 0 (not IO_URING_BPF_CMD_FILTER) and filter_len 0,
    // both rejected with -EINVAL; without no_new_privs or CAP_SYS_ADMIN the kernel refuses with
    // -EACCES first, and kernels without the opcode return -EINVAL.
    io_uring_bpf bpf;
    auto ret = Uring.registerBpfFilterTask(bpf);
    assert(ret < 0);
}

@("probe")
@safe unittest
{
    if (!checkKernelVersion(5, 6)) return;

    {
        auto prob = probe();
        assert(prob);
        assert(prob.error == 0);
        assert(prob.isSupported(Operation.RECV));
    }

    {
        // prepare uring
        Uring io;
        auto res = io.setup(4);
        assert(res >= 0, "Error initializing IO");

        auto prob = io.probe();
        assert(prob);
        assert(prob.error == 0);
        assert(prob.isSupported(Operation.RECV));
    }
}

// `bufRingStatus` on a non-existent buffer group must report an error rather than crashing.
// This validates the io_uring_register plumbing and the `io_uring_buf_status` struct layout
// without requiring a live buf ring.
@("bufRingStatus on missing group returns error")
unittest
{
    if (!checkKernelVersion(6, 8)) return;

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    io_uring_buf_status status;
    status.buf_group = 0xFEED;          // unlikely to exist
    auto r = io.bufRingStatus(status);
    assert(r < 0, "expected an error result for missing buf group");
}

// NAPI register/unregister round-trip. Many environments accept the registration even
// without a configured NAPI-capable NIC — the call is per-ring, not per-interface — so we
// assert success OR a kernel that returns -EINVAL for an unsupported configuration.
@("registerNapi round-trip")
unittest
{
    if (!checkKernelVersion(6, 9)) return;

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    io_uring_napi napi;
    napi.busy_poll_to = 50;             // 50us
    napi.prefer_busy_poll = 1;

    auto rr = io.registerNapi(napi);
    if (rr == -EINVAL || rr == -EOPNOTSUPP)
        return;
    assert(rr == 0, "registerNapi");

    io_uring_napi out_;
    auto ur = io.unregisterNapi(out_);
    assert(ur == 0, "unregisterNapi");
}

// Probe-only check for RECV_ZC: confirm the opcode value matches upstream so users with a
// supported NIC can submit it. The op needs `register_ifq` (Phase 6) to be functionally
// testable, so we don't drive an SQE here.
@("recv_zc opcode enumeration")
@safe unittest
{
    static assert(Operation.RECV_ZC == 58);
}

// cloneBuffers across two rings: register a buffer in `src`, clone to `dst`, then read
// through `dst` using a fixed-buffer read to prove the buffer is accessible via dst's
// buf_index.
@("cloneBuffers shares registered buffer with destination ring")
unittest
{
    if (!checkKernelVersion(6, 12)) return; // IORING_REGISTER_CLONE_BUFFERS

    Uring src;
    auto rs = src.setup();
    assert(rs >= 0, "src setup");
    Uring dst;
    auto rd = dst.setup();
    assert(rd >= 0, "dst setup");

    // Register a 128-byte buffer in src.
    ubyte[128] buf;
    foreach (i, ref b; buf) b = cast(ubyte)i;
    auto rr = src.registerBuffers(buf[]);
    assert(rr == 0, "src registerBuffers");

    // Clone it into dst.
    auto cr = dst.cloneBuffers(src);
    if (cr == -EINVAL || cr == -EOPNOTSUPP) return; // kernel without clone_buffers
    assert(cr == 0, "cloneBuffers");

    // Use the cloned buffer for a fixed read via dst.
    auto fname = getTestFileName!"clone_buffers_test";
    auto fd = open(&fname[0], O_CREAT | O_RDWR, 0x1a4);
    assert(fd >= 0);
    scope (exit) { close(fd); unlink(&fname[0]); }
    ubyte[16] payload = [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16];
    auto w = write(fd, &payload[0], payload.length);
    assert(w == payload.length);
    auto lr = lseek(fd, 0, 0);
    assert(lr == 0);

    // Zero the buffer in src's address space (it's shared with dst by clone), then read
    // through dst using the cloned buf_index=0.
    buf[] = 0;
    dst.putWith!(
        (ref SubmissionEntry e, int f, ubyte[] b)
        {
            e.prepReadFixed(f, 0, b, 0);
            e.user_data = 1;
        })(fd, buf[0..payload.length]);
    auto sret = dst.submit(1);
    assert(sret == 1);
    dst.wait(1);
    auto cqe = dst.front;
    scope (exit) dst.popFront();
    assert(cqe.res == cast(int)payload.length, "fixed read via cloned buffer");
    assert(buf[0..payload.length] == payload[]);
}

// `IO_URING_QUERY_OPCODES` needs no ring, so it checks the `io_uring_query_*` layouts against
// the running kernel. There's no `Uring` helper for queries yet, hence the raw syscall.
@("query structs match the kernel (IORING_REGISTER_QUERY)")
unittest
{
    if (!checkKernelVersion(6, 18)) return;

    io_uring_query_opcode data;
    io_uring_query_hdr hdr;
    hdr.query_op = IO_URING_QUERY_OPCODES;
    hdr.query_data = cast(ulong)cast(void*)&data;
    hdr.size = cast(uint)data.sizeof;

    immutable r = () @trusted {
        return syscall(SYS_io_uring_register, -1, cast(uint)RegisterOpCode.REGISTER_QUERY, &hdr, 0);
    }();
    if (r < 0) return; // query not available (e.g. io_uring disabled or restricted)

    assert(hdr.result == 0, "query failed");
    assert(hdr.size <= data.sizeof);
    assert(data.nr_request_opcodes > Operation.PIPE, "nr_request_opcodes"); // last one of 6.18
    assert(data.nr_register_opcodes > RegisterOpCode.REGISTER_QUERY, "nr_register_opcodes");
    assert(data.nr_query_opcodes > IO_URING_QUERY_OPCODES, "nr_query_opcodes");
    assert(data.feature_flags & SetupFeatures.NODROP, "feature_flags");
    assert(data.ring_setup_flags & SetupFlags.SQPOLL, "ring_setup_flags");
    assert(data.enter_flags & EnterFlags.GETEVENTS, "enter_flags");
    assert(data.sqe_flags & SubmissionEntryFlags.IO_LINK, "sqe_flags");
}

// Extended buffer updates (`registerBuffersUpdate`, Linux 7.4). Kernels without
// `IORING_FEAT_REGBUF_TYPES` have a reserved field in place of `io_uring_rsrc_update2.flags`
// and must refuse the call.
@("registerBuffersUpdate: needs IORING_FEAT_REGBUF_TYPES")
unittest
{
    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    if (io.params.features & SetupFeatures.REGBUF_TYPES) return;
    if (io.registerBuffersSparse(2) < 0) return; // no sparse buffer tables (before Linux 5.19)

    ubyte[4096] buf;
    io_uring_regbuf_desc[2] descs;
    descs[0] = uaddrDesc(buf[]);
    assert(io.registerBuffersUpdate(0, descs[]) == -EINVAL);
}

@("registerBuffersUpdate: user memory and empty descriptors")
unittest
{
    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    if (!(io.params.features & SetupFeatures.REGBUF_TYPES)) return;

    ubyte[4096] buf;
    io_uring_regbuf_desc[2] descs;
    descs[0] = uaddrDesc(buf[]);
    assert(io.registerBuffersUpdate(0, descs[]) == -ENXIO, "no buffer table");

    assert(io.registerBuffersSparse(4) == 0, "sparse buffer table");
    assert(io.registerBuffersUpdate(1, descs[]) == 2, "update of slots 1 and 2");

    auto fname = getTestFileName!"buffers_update_test";
    auto fd = open(&fname[0], O_CREAT | O_RDWR, 0x1a4);
    assert(fd >= 0);
    scope (exit) { close(fd); unlink(&fname[0]); }
    ubyte[16] payload = [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16];
    assert(write(fd, &payload[0], payload.length) == payload.length);

    assert(readFixed(io, fd, buf[0..payload.length], 1) == payload.length, "read into slot 1");
    assert(buf[0..payload.length] == payload[]);
    assert(readFixed(io, fd, buf[0..payload.length], 2) == -EFAULT, "slot 2 is empty");

    // the kernel stops at the first descriptor it refuses
    descs[1].type = 0xff;
    assert(io.registerBuffersUpdate(2, descs[]) == 1, "partial update");
    buf[] = 0;
    assert(readFixed(io, fd, buf[0..payload.length], 2) == payload.length, "read into slot 2");
    assert(buf[0..payload.length] == payload[]);

    // an empty descriptor removes the buffer
    io_uring_regbuf_desc[1] empty;
    assert(io.registerBuffersUpdate(1, empty[]) == 1, "clear slot 1");
    assert(readFixed(io, fd, buf[0..payload.length], 1) == -EFAULT, "slot 1 is empty");
}

@("registerBuffersUpdate: tags")
unittest
{
    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    if (!(io.params.features & SetupFeatures.REGBUF_TYPES)) return;
    assert(io.registerBuffersSparse(2) == 0, "sparse buffer table");

    ubyte[4096] buf;
    io_uring_regbuf_desc[1] desc;
    ulong[1] tag = [0xbeef];

    assert(io.registerBuffersUpdate(0, desc[], tag[]) == -EINVAL, "tag of an empty descriptor");

    desc[0] = uaddrDesc(buf[]);
    assert(io.registerBuffersUpdate(0, desc[], tag[]) == 1, "tagged buffer");
    assert(io.empty, "no CQE while the buffer is registered");

    // the tag comes back in a CQE once the buffer is gone
    io_uring_regbuf_desc[1] empty;
    assert(io.registerBuffersUpdate(0, empty[]) == 1, "clear slot 0");
    assert(io.wait(1) >= 0);
    assert(io.front.user_data == 0xbeef && io.front.res == 0, "tag CQE");
    io.popFront();
}

@("registerBuffersUpdate: table of registerBuffers")
unittest
{
    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    if (!(io.params.features & SetupFeatures.REGBUF_TYPES)) return;

    ubyte[4096] buf, other;
    assert(io.registerBuffers(buf[]) == 0);
    io_uring_regbuf_desc[1] desc;
    desc[0] = uaddrDesc(other[]);
    assert(io.registerBuffersUpdate(0, desc[]) == 1);
    assert(io.unregisterBuffers() == 0);
}

// `unregisterBuffers` releases the buffer table however it was made, and the kernel is the one
// to say whether there is one.
@("unregisterBuffers: table of registerRsrc")
unittest
{
    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    assert(io.unregisterBuffers() == -ENXIO, "no table yet");
    if (!checkKernelVersion(5, 13)) return; // IORING_REGISTER_BUFFERS2

    ubyte[4096] buf;
    iovec[1] iov;
    iov[0].iov_base = &buf[0];
    iov[0].iov_len = buf.length;
    ulong[1] tags;
    assert(io.registerRsrc(RegisterOpCode.REGISTER_BUFFERS2, iov[], tags[]) == 0, "registerRsrc");

    assert(io.registerBuffers(buf[]) == -EBUSY, "there is a table already");
    assert(io.unregisterBuffers() == 0);
    assert(io.unregisterBuffers() == -ENXIO, "nothing left");
    assert(io.registerBuffers(buf[]) == 0, "a new table");
    assert(io.unregisterBuffers() == 0);
}

@("unregisterBuffers: sparse table")
unittest
{
    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    if (io.registerBuffersSparse(2) < 0) return; // no sparse buffer tables (before Linux 5.19)

    ubyte[4096] buf;
    assert(io.registerBuffers(buf[]) == -EBUSY, "there is a table already");
    assert(io.unregisterBuffers() == 0);
    assert(io.registerBuffers(buf[]) == 0, "a new table");
}

@("unregisterBuffers: cloned table")
unittest
{
    if (!checkKernelVersion(6, 12)) return; // IORING_REGISTER_CLONE_BUFFERS

    Uring src, dst;
    assert(src.setup(4) >= 0 && dst.setup(4) >= 0, "Error initializing IO");

    ubyte[4096] buf;
    assert(src.registerBuffers(buf[]) == 0);
    immutable cr = dst.cloneBuffers(src);
    if (cr == -EINVAL || cr == -EOPNOTSUPP) return; // kernel without clone_buffers
    assert(cr == 0, "cloneBuffers");
    assert(dst.unregisterBuffers() == 0, "the clone");

    // the source keeps its table
    immutable fd = payloadFile();
    scope (exit) close(fd);
    assert(readFixed(src, fd, buf[0..payload.length], 0) == payload.length);
    assert(buf[0..payload.length] == payload[]);
    assert(src.unregisterBuffers() == 0);
}

@("registerBuffers: second registration and the caller's arrays")
unittest
{
    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    immutable fd = payloadFile();
    scope (exit) close(fd);

    ubyte[4096] a, b;
    ubyte[][2] bufs = [a[], b[]];
    assert(io.registerBuffers(bufs[]) == 0);
    assert(io.registerBuffers(bufs[]) == -EBUSY);
    assert(io.registerBuffers(a[]) == -EBUSY);

    // the table is the first one and needs neither the slices nor anything else of the caller
    bufs[0] = null;
    bufs[1] = null;
    assert(readFixed(io, fd, b[0..payload.length], 1) == payload.length);
    assert(b[0..payload.length] == payload[]);

    assert(io.unregisterBuffers() == 0);
    assert(io.registerBuffers(a[]) == 0);
    assert(io.registerBuffers(a[]) == -EBUSY);
    assert(readFixed(io, fd, a[0..payload.length], 0) == payload.length);
    assert(io.unregisterBuffers() == 0);
    assert(io.unregisterBuffers() == -ENXIO);

    // the buffers must outlive the call, which nothing checks
    static assert(!__traits(compiles, () @safe { Uring u; ubyte[] x; u.registerBuffers(x); }));
    static assert(!__traits(compiles, () @safe { Uring u; ubyte[][] x; u.registerBuffers(x); }));
    static assert(__traits(compiles, () @system { Uring u; ubyte[] x; u.registerBuffers(x); }));
    static assert(__traits(compiles, () @system { Uring u; ubyte[][] x; u.registerBuffers(x); }));
}

// A failed `unregisterBuffers` leaves the table registered and says the same the next time.
@("unregisterBuffers: refused by restrictions")
unittest
{
    if (!checkKernelVersion(5, 10)) return; // IORING_REGISTER_RESTRICTIONS

    Uring io;
    assert(io.setup(4, SetupFlags.R_DISABLED) >= 0, "Error initializing IO");
    ubyte[4096] buf;
    assert(io.registerBuffers(buf[]) == 0);

    io_uring_restriction res;
    res.opcode = RestrictionOp.IORING_RESTRICTION_REGISTER_OP;
    res.register_op = RegisterOpCode.REGISTER_BUFFERS; // and nothing else
    assert(io.registerRestrictions(res) == 0, "registerRestrictions");
    assert(io.enableRings() == 0, "enableRings");

    assert(io.unregisterBuffers() == -EACCES);
    assert(io.unregisterBuffers() == -EACCES);
    assert(io.registerBuffers(buf[]) == -EBUSY, "the table is still there");
}

@("registerBuffersSparse")
unittest
{
    if (!checkKernelVersion(5, 19)) return; // IORING_RSRC_REGISTER_SPARSE

    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    immutable fd = payloadFile();
    scope (exit) close(fd);

    () @safe {
        assert(io.registerBuffersSparse(0) == -EINVAL, "no slots");
        assert(io.registerBuffersSparse(2) == 0);
        assert(io.registerBuffersSparse(2) == -EBUSY, "there is a table already");
    }();

    ubyte[4096] buf;
    assert(readFixed(io, fd, buf[0..payload.length], 1) == -EFAULT, "slot 1 is empty");

    iovec[1] iov;
    iov[0].iov_base = &buf[0];
    iov[0].iov_len = buf.length;
    ulong[1] tags;
    assert(io.registerRsrcUpdate(RegisterOpCode.REGISTER_BUFFERS_UPDATE, 1, iov[], tags[]) == 1);
    assert(readFixed(io, fd, buf[0..payload.length], 1) == payload.length, "read into slot 1");
    assert(buf[0..payload.length] == payload[]);

    assert(io.unregisterBuffers() == 0);
    assert(io.registerBuffersSparse(1) == 0, "a new table");
}

@("registerFilesSparse")
unittest
{
    if (!checkKernelVersion(5, 19)) return; // IORING_RSRC_REGISTER_SPARSE

    Uring io;
    assert(io.setup(4) >= 0, "Error initializing IO");
    immutable fd = payloadFile();
    scope (exit) close(fd);

    () @safe {
        assert(io.registerFilesSparse(0) == -EINVAL, "no slots");
        assert(io.registerFilesSparse(2) == 0);
        assert(io.registerFilesSparse(2) == -EBUSY, "there is a table already");
    }();

    // a read from the fixed file in slot 1
    static int readSlot(ref Uring io, ubyte[] buf)
    {
        iovec v;
        v.iov_base = cast(void*)&buf[0];
        v.iov_len = buf.length;
        io.putWith!((ref SubmissionEntry e, ref iovec v)
            {
                e.prepReadv(1, v, 0);
                e.flags = SubmissionEntryFlags.FIXED_FILE;
            })(v);
        assert(io.submit(1) == 1);
        assert(io.wait(1) >= 0);
        immutable res = io.front.res;
        io.popFront();
        return res;
    }

    ubyte[16] buf;
    assert(readSlot(io, buf[]) == -EBADF, "slot 1 is empty");

    int[1] fds;
    fds[0] = fd;
    assert(io.registerFilesUpdate(1, fds[]) == 1);
    assert(readSlot(io, buf[]) == payload.length, "read from slot 1");
    assert(buf[] == payload[]);

    assert(io.unregisterFiles() == 0);
    assert(io.registerFilesSparse(1) == 0, "a new table");
}

@("SQE attribute fields overlay addr3")
unittest
{
    io_uring_attr_pi pi;
    SubmissionEntry sqe;
    sqe.attr_ptr = cast(ulong)cast(void*)&pi;
    sqe.attr_type_mask = IORING_RW_ATTR_FLAG_PI;
    assert(sqe.addr3 == sqe.attr_ptr);
    sqe.clear();
    assert(sqe.attr_ptr == 0 && sqe.attr_type_mask == 0);
}

private:

io_uring_regbuf_desc uaddrDesc(ubyte[] buf)
{
    io_uring_regbuf_desc desc;
    desc.type = IO_REGBUF_TYPE_UADDR;
    desc.uaddr = cast(ulong)cast(void*)buf.ptr;
    desc.size = buf.length;
    return desc;
}

immutable ubyte[16] payload = [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16];

// an open file holding `payload`, already unlinked
int payloadFile()
{
    auto fname = getTestFileName!"buffers_test";
    immutable fd = open(&fname[0], O_CREAT | O_RDWR, 0x1a4);
    assert(fd >= 0);
    unlink(&fname[0]);
    assert(write(fd, &payload[0], payload.length) == payload.length);
    return fd;
}

// result of a `READ_FIXED` from the start of the file
int readFixed(ref Uring io, int fd, ubyte[] buf, ushort bufIndex)
{
    io.putWith!((ref SubmissionEntry e, int f, ubyte[] b, ushort idx) { e.prepReadFixed(f, 0, b, idx); })
        (fd, buf, bufIndex);
    assert(io.submit(1) == 1);
    assert(io.wait(1) >= 0);
    immutable res = io.front.res;
    io.popFront();
    return res;
}

extern (C) int syscall(int sysno, ...) nothrow @nogc;
enum SYS_io_uring_register = 427;

private extern (C) int sched_getaffinity(int pid, size_t cpusetsize, void* mask) nothrow @nogc;

// The mask size goes to the kernel in bytes (not checked here: seeing the difference needs the
// affinity of an io-wq worker).
@("registerIOWQAffinity / unregisterIOWQAffinity")
unittest
{
    if (!checkKernelVersion(5, 14)) return; // IORING_REGISTER_IOWQ_AFF

    import core.sys.linux.sched : cpu_set_t;

    Uring io;
    auto res = io.setup();
    assert(res >= 0, "Error initializing IO");

    cpu_set_t[1] allowed;
    assert(sched_getaffinity(0, cpu_set_t.sizeof, &allowed[0]) == 0, "sched_getaffinity");
    assert(io.registerIOWQAffinity(allowed[]) == 0, "registerIOWQAffinity");

    assert(io.unregisterIOWQAffinity() == 0, "unregisterIOWQAffinity");
}
