# wrouesnel/fix-zts-auto-replace-fill-v3

`fault/auto_replace_001_pos` and `_002_pos` fail on every Linux run, before
they test anything. `zts-report.py.in` lists them as known and maybe
failures. Their `fill_fs` writes 800 MiB of random data (4 dirs x 100 files x
512 writes of 4 KiB) into a raidz1 whose smallest device is the 256 MiB
scsi_debug disk, and it fails with ENOSPC.

The image runs both tests as ZTS does, on the extended base (scsi_debug,
udev, ZED). It carries master's `udev/vdev_id` and its `69-vdev.rules`
(`udev/`), because the tests name the scsi_debug disk through a
`vdev_id.conf` alias.

- repro (master's tests): both FAIL at `fill_fs` (no space left on device).
- fixed ([fix-zts-auto-replace-fill-v3](https://github.com/wrouesnel/zfs/tree/fix-zts-auto-replace-fill-v3)):
  `fill_fs` writes 100 MiB, so the tests go on to remove the scsi_debug
  disk and check that ZED's autoreplace takes a new disk in its slot. Both
  PASS, and the branch drops them from zts-report.

-v3 is the 2026-11-07 rebase of -v2. It drops -v2's "run wipefs from PATH"
commit, because master merged the same patch as fe3d21362d (#19648).
