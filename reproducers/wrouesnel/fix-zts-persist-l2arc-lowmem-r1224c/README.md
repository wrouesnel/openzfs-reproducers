# wrouesnel/fix-zts-persist-l2arc-lowmem-r1224c

A ZTS flake on memory-starved runners: `l2arc/persist_l2arc_001_pos` failed
on a fork CI freebsd14-4r runner (job 128407001720) with `test 267 -eq 250`,
and dmesg said "System running low on memory, aborting L2ARC rebuild". The
test exports and imports its pool and expects the L2ARC rebuild to restore
every log block the cache device lists. The rebuild gives up as soon as the
ARC reports low memory; if it stops at its first block, `l2_size` stays 0
and `arcstat_quiescence` waits until the test is KILLED.

`prep.sh` starts `low_memory.sh` beside the run: from the test's export on,
`zfs_arc_sys_free` is set to all of the VM's memory for 25 s (then restored
to the value in effect), so the ARC reports memory as short. Its log shows
`memory_available_bytes` and the `l2_rebuild_*` counters around it.

- repro (master's test): the import comes at once, the rebuild aborts for
  low memory, and the test hangs until it is KILLED at 600 s.
- fixed ([fix-zts-persist-l2arc-lowmem-r1224c](https://github.com/wrouesnel/zfs/tree/fix-zts-persist-l2arc-lowmem-r1224c)):
  the test waits for `memory_available_bytes` to pass 64 MiB before the
  import, the rebuild restores every log block, and it PASSes. (If the
  rebuild still stops for low memory, it now FAILs at once, naming
  `l2_rebuild_lowmem`.) The fix changes 002, 004, 005 and
  `l2arc_arcstats_pos` the same way; the helpers are in `l2arc.kshlib`.

This replaces `fix-zts-persist-l2arc-lowmem-r1205`, the version with the
helpers in `l2arc.cfg`.
