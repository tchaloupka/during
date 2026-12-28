# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [0.9.0] - 2026-12-28

Definitions synced with Linux 7.4, sparse buffer and file tables, extended buffer updates,
and buffer registration that leaves its state to the kernel.

### Breaking

- `registerFilesUpdate` returns the number of updated files, as its documentation said and as
  `registerRsrcUpdate` does. It used to return 0, so a partial update looked like a success.
  Code that takes the result for success with `== 0`, `!= 0` or `if (r)` must change to
  `r < 0` for an error and compare the number with `fds.length`.

### Added

- `registerBuffersSparse` and `registerFilesSparse` (`IORING_RSRC_REGISTER_SPARSE`, Linux 5.19;
  liburing's `io_uring_register_buffers_sparse` and `io_uring_register_files_sparse`): a
  buffer or file table of empty slots to be filled later.
- `registerBuffersUpdate` (`IORING_RSRC_UPDATE_EXTENDED`, Linux 7.4): updates registered buffers
  with `io_uring_regbuf_desc` descriptors (user memory, dma-buf, or an empty slot), with or
  without tags.
- Definitions synced with Linux 7.4: `SetupFeatures.REGBUF_TYPES`, `io_uring_rsrc_update2.flags`
  (was a private reserved field) with `IORING_RSRC_UPDATE_EXTENDED`, `io_uring_regbuf_desc` and
  `IO_REGBUF_TYPE_EMPTY`, `IO_REGBUF_TYPE_UADDR`, `IO_REGBUF_TYPE_DMABUF`.

### Fixed

- `unregisterBuffers` releases the ring's buffer table however it was made. It used to return
  `-ENXIO` without asking the kernel for a table made by `registerRsrc` or `cloneBuffers`, and
  after an `unregisterBuffers` that failed (for example `-EACCES` with restrictions) although
  the buffers stayed registered.

### Changed

- `Uring` no longer tracks buffer registration, the kernel answers: `registerBuffers` and
  `unregisterBuffers` return its error where they used to return `-EBUSY` or `-ENXIO` before
  the call (`-EACCES` on a ring whose restrictions forbid the call, `-EBADF` for
  `registerBuffers` on another thread than the owner of a `REGISTERED_FD_ONLY` ring), and on
  Linux before 5.13 both wait for the requests in flight even when they then fail.
  `registerBuffers` doesn't keep an allocation for the time of the registration.

## [0.8.1] - 2026-12-18

### Fixed

- Copying an `Uring` that isn't initialized (for example where io_uring isn't
  available) gives another uninitialized `Uring`. It used to fail an assert,
  and dereference null in release builds.
- Structs with an `Uring` member are copyable without a copy constructor of their own: the
  copy constructor of `Uring` is `inout`, as the one the compiler generates for such structs
  needs it to be (it failed with "generating an `inout` copy constructor failed").

## [0.8.0] - 2026-12-18

Rings in memory provided by the caller (`NO_MMAP`), rings without an fd
(`REGISTERED_FD_ONLY`) and the remaining liburing helpers. Includes the fixes released in
0.7.1 and 0.7.2.

### Added

- `setupMem` (`IORING_SETUP_NO_MMAP`, Linux 6.5; liburing's `io_uring_queue_init_mem`):
  a ring in memory provided by the caller, in one buffer (returns the bytes used, so more
  rings can follow) or in separate regions for the SQEs and the rings, and `ringMemSize`,
  the bytes needed for given entries and setup parameters. The memory is never unmapped
  by `during`; `resizeRings` returns `-EINVAL` for such rings.
- `setupMem` and `ringMemSize` take `SetupFlags.REGISTERED_FD_ONLY`
  (`IORING_SETUP_REGISTERED_FD_ONLY`, Linux 6.5): a ring without an fd, only an index in the
  calling thread's table of registered rings, used by every enter and register call. Such a
  ring is bound to that thread (`-EBADF` on others, unusable in forked children) and released
  with its last copy on that thread (best effort: not under registration restrictions that
  forbid it, nor when the last copy is destroyed elsewhere; then it lives until that thread
  exits), `fd()` returns -1, `registerRingFd` returns `-EEXIST`, `unregisterRingFd` `-EINVAL`,
  and `cloneBuffers` passes it as a source by its index (`IORING_REGISTER_SRC_REGISTERED`).
  `setup` still rejects the flag.
- `SubmissionQueueRingOffsets.user_addr` and `CompletionQueueRingOffsets.user_addr`
  (Linux 6.5, `resv2` before): the addresses of the SQE array and of the rings memory used
  with `SetupFlags.NO_MMAP`. `setup()` rejects `NO_MMAP`, `setupMem` sets them.
- `AT_FDCWD` variants of the path helpers, as in liburing: `prepOpen`, `prepOpenDirect`,
  `prepUnlink`, `prepRename`, `prepMkdir` and `prepSymlink`.
- `prepSendmsgZcFixed` (Linux 6.15): zero-copy `sendmsg` from a registered buffer.
- `Uring.registerEventFDAsync` (`IORING_REGISTER_EVENTFD_ASYNC`) and
  `Uring.registerZcrxCtrl` (`IORING_REGISTER_ZCRX_CTRL`).
- Ring-less static `Uring.registerQuery` (`IORING_REGISTER_QUERY`) and
  `Uring.registerBpfFilterTask` (`IORING_REGISTER_BPF_FILTER` for the calling task).

### Fixed

- A ring registered with `registerRingFd` and never unregistered stayed alive after its last
  `Uring` copy was gone, and its index stayed taken (`-EBUSY` once the thread's 16 are used
  up): the destructor unregisters it now (best effort: not when registration restrictions
  forbid it). The index belongs to the thread that registered it: on other threads and in
  forked children the ring is entered through its fd, `unregisterRingFd` returns `-EBADF`
  and destroying the last copy leaves the index registered until that thread exits.
- "From Linux" notes of about 70 definitions and helpers (mostly those added in 0.6.0 for
  Linux 6.0 and newer) corrected to the first release whose uapi headers have the symbol;
  each was checked in the headers of the neighbouring release tags. Comments only.

### Build

- CI builds and tests on AArch64 too; two tests assumed 4K pages and a kernel newer than
  6.18.

## [0.7.2] - 2026-12-18

### Fixed

- A failed `setup` left a zeroed ring attached to the `Uring`: its destructor closed fd 0
  and a second `setup` on the same `Uring` failed its assert. Nothing is attached after a
  failure now and only a ring fd the call really got is closed.
- `registerClock` and `registerFileAllocRange` always failed with `-EINVAL`: they passed
  `nr_args = 1` where the kernel requires 0.
- `registerIOWQAffinity` passed the number of `cpu_set_t` elements instead of the size of the
  mask in bytes, so the kernel saw only CPUs 0 - 7.
- `registerBuffers(ubyte[][])` registered only the first buffer (`nr_args = 1`), and a failed
  `registerBuffers` kept its bookkeeping, so the next call returned `-EBUSY`.
- `Probe.error` was always `-1` when the probe failed; it is the `-errno` of the call now.
- The tests did not compile on AArch64 (`SYS_uname` had no number for it).

## [0.7.1] - 2026-12-18

### Fixed

- `SQPOLL`: `submit`, `submitAndWait` and `submitAndWaitReg` read `IORING_SQ_NEED_WAKEUP`
  without a full memory barrier after the SQ tail store, so a wakeup of the kernel thread
  could be lost: the submitted requests stayed in the ring until the next submit and a
  wait for their completions could block. (#27)
- `submitAndWait(want, args)` (and `submit(want, args)`) dropped `args` when there was
  nothing to submit, so the wait ignored the signal mask and the timeout. (#31)
- `submitAndWaitMinTimeout` only waited: pending SQEs weren't submitted. It returns the
  number of submitted entries now (was 0), like `submitAndWait`. (#32)
- A signal mask never worked: `io_uring_enter` and `submitAndWaitMinTimeout` passed
  `sigset_t.sizeof` (the libc type, 128 bytes) as its size, which the kernel rejects with
  `-EINVAL`, and after a submit the call then returned without waiting. The kernel's size
  is used now, `KERNEL_SIGSET_SIZE` (also the value for `sigmask_sz` of
  `io_uring_getevents_arg` and `io_uring_reg_wait`).
- `io_uring_enter` with a `null` `io_uring_getevents_arg` set `IORING_ENTER_EXT_ARG` and
  failed with `-EFAULT`; it is a wait without arguments now.
- `prepOpenatDirect`, `prepOpenat2Direct` and `prepAcceptDirect` with
  `IORING_FILE_INDEX_ALLOC`: the index overflowed to 0, so the request silently became a
  non-direct one returning a regular file descriptor.

## [0.7.0] - 2026-12-17

Brings the uapi mirror up to Linux 7.3.

### Added

- `SubmissionEntry.attr_ptr` / `attr_type_mask` (Linux 6.14), so `IORING_RW_ATTR_FLAG_PI`
  with `io_uring_attr_pi` can actually be attached to a read/write request.
- `linux/io_uring/query.h`: `io_uring_query_hdr`, `io_uring_query_opcode`,
  `io_uring_query_zcrx`, `io_uring_query_scq`, `io_uring_query_zcrx_event` and the
  `IO_URING_QUERY_*` selectors for `RegisterOpCode.REGISTER_QUERY`.
- `io_uring_bpf_ctx`, the context seen by `REGISTER_BPF_FILTER` filters (socket, open and
  connect data).
- zcrx events (Linux 7.2): `ZCRX_FEATURE_EVENT`, `ZCRX_EVENT_*`, `zcrx_stats`,
  `zcrx_event_desc`, `io_uring_zcrx_ifq_reg.event_desc`, `ZCRX_CTRL_ARM_EVENT` with
  `zcrx_ctrl_arm_event`.
- zcrx dynamic area provisioning (Linux 7.3): `ZCRX_CTRL_ADD_AREA` with
  `zcrx_ctrl_add_area`.

### Fixed

- Docs: `IORING_REGISTER_QUERY` is available from Linux 6.18 and the read/write attribute
  fields from 6.14.

### Build

- `scripts/uapi-drift.py` lists what the latest released kernel's `io_uring` uapi headers
  and liburing's helpers define and `during` doesn't mirror (empty output = in sync).
- CI: LDC 1.24 replaced by 1.41 (older LDC releases no longer start on the GitHub runner
  image); a failing job doesn't cancel the rest of the matrix.

### Tests

- The `registerWaitReg` non-page-aligned test no longer depends on where a stack array
  happens to land.

[0.9.0]: https://github.com/tchaloupka/during/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/tchaloupka/during/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/tchaloupka/during/compare/v0.7.2...v0.8.0
[0.7.2]: https://github.com/tchaloupka/during/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/tchaloupka/during/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/tchaloupka/during/compare/v0.6.0...v0.7.0

## [0.6.0] - 2026-10-09

### Fixed

- `prepCancel` didn't compile: `uint` flags weren't cast to `CancelFlags`.
  (#19)
- `Uring.registerRsrc` / `registerRsrcUpdate` didn't compile (C-style
  `sizeof(x)`). `registerRsrcUpdate` now returns the number of updated
  resources, like liburing.
- `SQ_REWIND` compaction copied only the 64-byte `SubmissionEntry` header,
  dropping the trailing payload of SQE128 slots. Whole slots are copied now.
- `putWith` and `put(custom op)` didn't clear a reused SQE slot as
  documented, so stale fields (flags, personality, addresses) could leak into
  the new request. On SQE128 rings `put(entry)` clears the slot tail, and on
  `SQE_MIXED` rings 128-byte ops clear their second slot.

### Added

- `prepSendBundleSelect`: `prepSendBundle` plus `IOSQE_BUFFER_SELECT` and
  `buf_group` for the common provided-buffer-ring case.
- `WaitRegRegion` / `allocWaitRegRegion`: mmap-backed, page-aligned storage
  for `Uring.registerWaitReg`.

### Changed

- `Uring.registerWaitReg` returns `-EINVAL` without a syscall when the ring
  isn't `R_DISABLED` or the slice isn't page-aligned (the kernel would reject
  it the same way).

### Build

- `make test` and Meson now run all test modules (previously about half).
  `make DC=ldc2` works, and Makefile artifacts go to `build/` as with dub.
- Meson project version follows the library version.

### Tests

- Every templated helper is now instantiated by a test — templates aren't
  compiled until used, so `prepCancel` and `registerRsrc*` could stay broken
  unnoticed.
- betterC tests build with DMD 2.098 (no `_memset32` dependency).

[0.6.0]: https://github.com/tchaloupka/during/compare/v0.5.0...v0.6.0

## [0.5.0] - 2026-05-19

Brings the binding up to liburing 2.9 / Linux 7.1-rc4 parity (from 0.4.0 ≈ Linux
5.19): new opcodes, register opcodes, setup flags and feature bits, the
variable-stride ring storage paths, and liburing 2.9 helper parity.

### Fixed

- `SubmissionQueue` now allocates the SQE region with the correct stride
  (64 B for default rings, 128 B for `SetupFlags.SQE128` rings). Previously
  the mmap was hardcoded at `entries * 64`, which left an SQE128 ring's
  trailing `cmd[]` payload outside the mapped region — NOP128 and
  URING_CMD128 were unusable. `SubmissionQueue.sqes` (typed slice) is
  replaced internally by a `void*` + `entries` + `stride` trio with a
  `slot(uint)` ref accessor; the put / putWith hot path is unchanged at
  the call site.
- `io_uring_buf_reg` layout corrected for kernel 6.12+ (`pad` → `flags`,
  added `min_left`); `IOU_PBUF_RING_MMAP` / `_INC` flags added.
- CQE32 rings sized the cqes mmap for 16-byte CQEs, so `CQE32 | NO_SQARRAY`
  rings read past the mapping.
- Waits passing an `io_uring_getevents_arg` never set `IORING_ENTER_EXT_ARG`,
  so `submitAndWaitMinTimeout` and friends were rejected by the kernel.
- `submitAndWaitReg` used the wrong `EXT_ARG_REG` enter ABI;
  `registerWaitReg` passed a non-page-aligned region size.
- `CompletionQueue.length` counted 16-byte slots instead of logical CQEs on
  `CQE_MIXED` rings.
- `put` / `putWith` built 128-byte ops in a single slot on `SQE_MIXED` rings.
- `SQ_REWIND`: a partial submit dropped the unsubmitted SQEs.
- `prepSendBundle` crashed on an empty buffer slice; realigned to liburing's
  `io_uring_prep_send_bundle` signature (now takes a `len` argument).

### Added

- Linux 6.0+ ops: `Operation.SEND_ZC`, `SENDMSG_ZC`, `READ_MULTISHOT`, `WAITID`
  and the matching prep helpers `prepSendZc`, `prepSendZcFixed`, `prepSendmsgZc`,
  `prepReadMultishot`, `prepWaitid`.
- `CQEFlags.NOTIF`, `BUF_MORE`, `SKIP` and the
  `IORING_NOTIF_USAGE_ZC_COPIED` constant for zero-copy notification CQEs.
- `SubmissionEntry.waitid_flags` union member.
- Linux 6.7 futex ops: `Operation.FUTEX_WAIT`, `FUTEX_WAKE`, `FUTEX_WAITV` and
  prep helpers `prepFutexWait`, `prepFutexWake`, `prepFutexWaitv`. New
  `futex_waitv` struct and `FUTEX2_SIZE_*` / `FUTEX2_PRIVATE` / `FUTEX2_NUMA`
  constants. `SubmissionEntry.futex_flags` union member.
- Linux 6.0 register opcodes: `RegisterOpCode.REGISTER_SYNC_CANCEL`,
  `REGISTER_FILE_ALLOC_RANGE` with `Uring.registerSyncCancel` and
  `Uring.registerFileAllocRange` wrappers. Backing structs
  `io_uring_sync_cancel_reg` and `io_uring_file_index_range`.
- Linux 6.7 ops: `Operation.FIXED_FD_INSTALL`, `FTRUNCATE` and prep helpers
  `prepFixedFdInstall`, `prepFtruncate`. New `IORING_FIXED_FD_NO_CLOEXEC`
  flag and `SubmissionEntry.install_fd_flags` union member.
- Linux 6.11 socket lifecycle ops: `Operation.BIND`, `LISTEN` with
  `prepBind` and `prepListen` helpers.
- Linux 6.13 ops: `Operation.RECV_ZC`, `EPOLL_WAIT` with `prepRecvZc` and
  `prepEpollWait` helpers. New `SubmissionEntry.zcrx_ifq_idx` union member
  for addressing the zerocopy-RX ifq.
- Linux 6.8+ register opcodes: `REGISTER_PBUF_STATUS`, `REGISTER_NAPI`,
  `UNREGISTER_NAPI` with `Uring.bufRingStatus`, `Uring.registerNapi`,
  `Uring.unregisterNapi` wrappers and backing structs `io_uring_buf_status`,
  `io_uring_napi`.
- Linux 6.13 ops: `Operation.READV_FIXED`, `WRITEV_FIXED` with `prepReadvFixed`
  and `prepWritevFixed` helpers.
- Linux 6.14 op: `Operation.PIPE` with `prepPipe` and `prepPipeDirect`.
- Linux 6.16 ops: `Operation.NOP128`, `URING_CMD128` with `prepNop128`,
  `prepUringCmd`, `prepUringCmd128`. Note: a functional NOP128 test is gated
  on a follow-up fix to the SQE storage path (currently mmaps 64 B/SQE
  regardless of `SetupFlags.SQE128`).
- Generic `uring_cmd` helpers: `prepCmdSock`, `prepCmdGetsockname`,
  `prepCmdDiscard` and `SOCKET_URING_OP_*` / `BLOCK_URING_CMD_DISCARD`
  subcommand constants.
- Bundle helpers: `prepSendBundle`, `prepSendSetAddr` and the
  `IORING_RECVSEND_BUNDLE` flag (Linux 6.10).
- `prepMsgRingCqeFlags` and the `IORING_MSG_RING_FLAGS_PASS` flag for
  message-ring CQE flag passthrough (Linux 6.3).
- Extended `SubmissionEntry` unions to expose `uring_cmd_flags`, `nop_flags`,
  `pipe_flags`, `optlen`, `addr_len`, `optval`, and the
  `level`/`optname` overlay required by socket `uring_cmd` ops.
- Bumped the `Probe` capacity from 64 to 128 ops to make room for the new
  opcodes.
- Linux 6.10+ register opcodes: `RegisterOpCode.REGISTER_CLOCK`,
  `REGISTER_CLONE_BUFFERS`, `REGISTER_SEND_MSG_RING`, `REGISTER_ZCRX_IFQ`
  (6.11), `REGISTER_RESIZE_RINGS` (6.12), `REGISTER_MEM_REGION` (6.13),
  `REGISTER_QUERY` (6.15), `REGISTER_BPF_FILTER` (6.16) with backing structs
  `io_uring_clock_register`, `io_uring_clone_buffers`,
  `io_uring_region_desc`, `io_uring_mem_region_reg`,
  `io_uring_zcrx_offsets`, `io_uring_zcrx_ifq_reg`, `io_uring_reg_wait`.
- `Uring` register/wait wrappers: `registerClock`, `cloneBuffers`,
  `cloneBuffersOffset`, `resizeRings`, `registerMemRegion`,
  `registerWaitReg`, `submitAndWaitReg`, `submitAndWaitMinTimeout`,
  `sendMsgRingSync` (static — does not need an initialized `Uring`),
  `registerIfq`, `registerBpfFilter`.
- `EnterFlags.EXT_ARG_REG` (Linux 6.13) and the
  `IORING_REGISTER_SRC_REGISTERED` / `IORING_REGISTER_DST_REPLACE` /
  `IORING_MEM_REGION_TYPE_USER` / `IORING_MEM_REGION_REG_WAIT_ARG` flag
  constants.
- Setup flags: `SetupFlags.SINGLE_ISSUER` (6.0), `DEFER_TASKRUN` (6.1),
  `NO_MMAP` (6.5), `REGISTERED_FD_ONLY` (6.5), `NO_SQARRAY` (6.6),
  `HYBRID_IOPOLL` (6.13), `CQE_MIXED` / `SQE_MIXED` / `SQ_REWIND` (6.18).
- Feature bits: `SetupFeatures.REG_REG_RING` (6.3), `RECVSEND_BUNDLE` (6.10),
  `MIN_TIMEOUT` (6.13), `RW_ATTR` (6.13), `NO_IOWAIT` (6.16).
- `FUTEX_BITSET_MATCH_ANY` constant and `FUTEX2_MPOL` (kernel 6.18).
- Examples: `examples/zerocopy_echo` (TCP echo over `SEND_ZC`, asserts the
  send + notification two-CQE pattern) and `examples/futex_pingpong` (two
  threads, io_uring `FUTEX_WAIT` woken via legacy `futex(2)` wake).
- Linux 7.1-rc4 catch-up: `SubmissionEntry.write_stream`, `CQEFlags.F_32` /
  `F_TSTAMP_HW` plus `IORING_TIMESTAMP_HW_SHIFT` / `TYPE_SHIFT`,
  `TimeoutFlags.MULTISHOT` / `IMMEDIATE_ARG`, `PollFlags.ADD_LEVEL`,
  `CancelFlags.CANCEL_FD_FIXED` / `CANCEL_USERDATA` / `CANCEL_OP`,
  `IORING_ACCEPT_DONTWAIT` / `_POLL_FIRST`, `IORING_SEND_VECTORIZED`,
  `IORING_MSG_RING_CQE_SKIP`, `IORING_URING_CMD_FIXED` / `_MULTISHOT` /
  `_MASK`, the `IORING_NOP_*` flags, `IORING_RW_ATTR_FLAG_PI`,
  `EnterFlags.ABS_TIMER` / `NO_IOWAIT`, `RegisterOpCode.REGISTER_ZCRX_CTRL`,
  `SetupParameters.PROVIDED_BUFFER_RING_OFFSET` / `_SHIFT` / `MMAP_MASK`.
- ZCRX scaffolding (`io_uring_zcrx_*`, `IORING_ZCRX_AREA_*`), the `io_timespec`
  struct, and the `io_uring_napi` `opcode` / `op_param` fields with the
  `IO_URING_NAPI_*` op and tracking-strategy constants.
- Completed the `io_uring.h` uapi mirror to v7.1-rc4: `io_uring_attr_pi`,
  `io_uring_task_restriction`, `io_uring_rsrc_*` / `io_uring_files_update` /
  `io_uring_recvmsg_out` structs, the zcrx control API, `IORING_MSG_DATA` /
  `MSG_SEND_FD`, `IORING_REGISTER_USE_REGISTERED_RING`, `IORING_REG_WAIT_TS`.
- liburing 2.9 helper parity: `prepReadv2` / `prepWritev2`,
  `prepMultishotAccept` / `prepMultishotAcceptDirect`, `prepRecvMultishot`,
  `prepRecvmsgMultishot`, `prepPollMultishot`, `prepCancelFd`,
  `prepFadvise64` / `prepMadvise64`, `prepSocketDirect` /
  `prepSocketDirectAlloc`, `prepMsgRingFd` / `prepMsgRingFdAlloc`, and the
  `registerPersonality`, `registerBufRing`, `registerRingFd` wrappers.

### Tests

- `tests.api nop inject_result drives custom cqe.res` — sets
  `IORING_NOP_INJECT_RESULT` + `sqe.len` and asserts the value surfaces in
  `cqe.res`. Kernel-gated on 6.13.
- `tests.timeout timeout multishot fires repeatedly` — counts three CQEs
  from a single `MULTISHOT` timeout and asserts only the last lacks
  `CQEFlags.MORE`. Kernel-gated on 6.4.
- `tests.timeout timeout immediate_arg accepts inline nanoseconds` — builds
  a TIMEOUT SQE by hand with `IMMEDIATE_ARG`, puts the duration in
  `sqe.addr`, asserts `-ETIME`. Kernel-gated on 6.18.
- `tests.poll poll add_level on pre-readable eventfd` — arms a level-
  triggered poll on a pre-readable eventfd, asserts the SQE is accepted
  and completes. Kernel-gated on 6.0.
- Regression tests for the new helpers and for every fix listed above. The
  suite builds and passes on LDC 1.21+ (DMD frontend 2.091+) and in betterC.

[0.5.0]: https://github.com/tchaloupka/during/compare/v0.4.0...v0.5.0

## [0.4.0]

### Added

- `Uring.peekAt(size_t i)` and `CompletionQueue.peekAt(size_t i)` — peek at a
  pending CQE by index without consuming it (useful for diagnostics).
- New `setup()` overload accepting a full `SetupParameters` value so callers
  can configure all io_uring setup fields, not only `SetupFlags`. (#11)
- `SetupFlags.SUBMIT_ALL` — keep submitting the rest of a batch even when
  one entry errors out (Linux 5.18).
- `SetupFlags.COOP_TASKRUN` — disable forced inter-processor interrupts on
  completion, deferring delivery to the next kernel/user transition
  (Linux 5.19).
- Linux 5.18 API sync: new ops, struct fields, and feature flags.
- Linux 5.19 API sync: large io_uring surface update — additional
  `Operation` values, `SubmissionEntry` fields, register opcodes, and
  helper wrappers in `package.d`.
- Optional Meson build alongside the existing dub configuration.

### Changed

- `setup(ref Uring, uint, ref SetupParameters)` is now
  `setup(ref Uring, uint, ref const SetupParameters)`. Source-compatible for
  all existing callers, but the mangled symbol changes — code linked
  against 0.3.0 will need a rebuild.

### Fixed

- GDC and other newer-frontend compilers no longer reject struct field
  access from `@safe` code with `cannot access @system field` — the
  module-level `@system:` was scoped down to only the syscall wrappers.
  Fixes the build failure reported in #15 against 0.3.0.
- `prepWritev` template instantiation issues with newer compilers.
- Compatibility fixes for newer DMD/LDC frontends and updated example
  dependencies. (#14)
- `popFront` now reliably advances the completion queue. (#9)
- Kernel version check correctly handles major versions above 5. (#8)
- LDC betterC workaround in the Meson build.
- Echo server example uses `SO_REUSEPORT` instead of `SO_REUSEADDR`.

[0.4.0]: https://github.com/tchaloupka/during/compare/v0.3.0...v0.4.0
