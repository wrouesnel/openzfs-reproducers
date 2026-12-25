#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""trim_boundary_test.py: does TRIM on this disk clear blocks it wasn't asked to?

THIS ERASES THE DISK (or partition) IT IS GIVEN.

Around every multiple of 16 GiB (counted from the start of the whole disk) it
fills 16 MiB with a known pattern, TRIMs some of it and up to 128 MiB next to
it, writes other blocks at the same time, and then checks every block that was
not trimmed.  It does the same at control places that are not at a multiple of
16 GiB.  ZFS isn't involved, so a lost block here is the disk or the kernel.

  trim_boundary_test.py /dev/nvme1n1              TRIM through the kernel's block layer
  trim_boundary_test.py --passthru /dev/nvme1n1   TRIM commands sent to the disk directly

If the first loses blocks and the second doesn't, the kernel is the suspect.
If both do, it's the disk.  If neither does, that is no proof that the disk is
good: it may need a workload that this test doesn't create.

Needs root and Python 3.6 or later, nothing else.
"""
import argparse
import ctypes
import fcntl
import mmap
import os
import random
import stat
import struct
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

K, M, G = 1 << 10, 1 << 20, 1 << 30
BLK = 4 * K             # the unit that is written, trimmed and checked
HALF = 8 * M            # checked on each side of a place
OUTER = 128 * M         # the longest TRIM, as ZFS has it
TRIM_MIN = 32 * K       # the shortest TRIM, as ZFS has it
MAGIC = 0x5A46535452494D21

BLKDISCARD = 0x1277
BLKSSZGET = 0x1268
BLKGETSIZE64 = 0x80081272
NVME_IOCTL_ID = 0x4E40
NVME_IOCTL_IO_CMD = 0xC0484E43


def pattern(off, gen):
    return struct.pack("<QQ", off ^ MAGIC, gen) * (BLK // 16)


def human(n):
    for unit, size in (("GiB", G), ("MiB", M), ("KiB", K)):
        if n >= size:
            return "%.6g %s" % (n / size, unit)
    return "%d B" % n


class Disk:
    def __init__(self, path, passthru):
        self.path = path
        self.passthru = passthru
        # O_EXCL fails if the disk is mounted or used by a pool, LVM or MD.
        self.fd = os.open(path, os.O_RDWR | os.O_DIRECT | os.O_EXCL)
        st = os.fstat(self.fd)
        if not stat.S_ISBLK(st.st_mode):
            sys.exit("%s is not a block device" % path)
        self.sys = "/sys/dev/block/%d:%d" % (
            os.major(st.st_rdev), os.minor(st.st_rdev))
        self.size = struct.unpack(
            "Q", fcntl.ioctl(self.fd, BLKGETSIZE64, b"\0" * 8))[0]
        self.lba = struct.unpack(
            "i", fcntl.ioctl(self.fd, BLKSSZGET, b"\0" * 4))[0]
        # Where this device starts on the whole disk.
        self.start = 0
        if os.path.exists(self.sys + "/partition"):
            self.start = int(self.attr("start")) * 512
        self.nsid = fcntl.ioctl(self.fd, NVME_IOCTL_ID) if passthru else 0
        self.local = threading.local()

    def attr(self, name):
        for base in (self.sys, self.sys + "/.."):
            try:
                with open(base + "/" + name) as f:
                    return f.read().strip()
            except OSError:
                pass
        return "?"

    def buf(self, size):
        """An aligned buffer for O_DIRECT, one per thread and size."""
        d = self.local.__dict__.setdefault("bufs", {})
        if size not in d:
            d[size] = mmap.mmap(-1, size)
        return d[size]

    # All offsets below are absolute, counted from the start of the whole disk.
    def write(self, off, data):
        b = self.buf(len(data))
        b[:] = data
        if os.pwritev(self.fd, [b], off - self.start) != len(data):
            raise OSError("short write at %d" % off)

    def read(self, off, size):
        b = self.buf(size)
        if os.preadv(self.fd, [b], off - self.start) != size:
            raise OSError("short read at %d" % off)
        return b[:]

    def trim(self, ranges):
        """TRIM a list of (offset, length)."""
        if not self.passthru:
            for off, size in ranges:
                fcntl.ioctl(self.fd, BLKDISCARD,
                            struct.pack("QQ", off - self.start, size))
            return
        for i in range(0, len(ranges), 256):
            part = ranges[i:i + 256]
            data = b"".join(struct.pack("<IIQ", 0, size // self.lba,
                                        off // self.lba) for off, size in part)
            cbuf = ctypes.create_string_buffer(data.ljust(4096, b"\0"), 4096)
            # struct nvme_passthru_cmd: Dataset Management, Deallocate
            cmd = struct.pack("<BBHIIIQQIIIIIIIIII", 0x09, 0, 0, self.nsid,
                              0, 0, 0, ctypes.addressof(cbuf), 0, 4096,
                              len(part) - 1, 4, 0, 0, 0, 0, 60000, 0)
            rc = fcntl.ioctl(self.fd, NVME_IOCTL_IO_CMD, bytearray(cmd))
            if rc != 0:
                raise OSError("Dataset Management failed, NVMe status %#x" % rc)

    def flush(self):
        os.fsync(self.fd)


class Place:
    """16 MiB around one offset, and what each block in it should hold."""

    def __init__(self, off, kind):
        self.off = off
        self.kind = kind
        self.base = off - HALF
        self.n = 2 * HALF // BLK
        self.gen = [0] * self.n         # 0: trimmed, contents don't matter

    def expect(self, i):
        return pattern(self.base + i * BLK, self.gen[i])

    def fill(self, disk, gen):
        self.gen = [gen] * self.n
        step = M // BLK
        for i in range(0, self.n, step):
            disk.write(self.base + i * BLK,
                       b"".join(self.expect(j) for j in range(i, i + step)))

    def plan(self, rng):
        """Ranges to trim.  Marks their blocks as trimmed."""
        way = rng.choice(("before", "after", "both", "holes", "holes"))
        ranges = []
        if way in ("before", "both"):
            # Ends at the boundary, or a little before it.
            end = self.off - rng.choice((0, 0, 1, 4, 16, 64)) * BLK
            size = rng.randrange(TRIM_MIN, OUTER + 1, BLK)
            ranges.append((end - size, size))
        if way in ("after", "both"):
            # Starts a little after the boundary.
            start = self.off + rng.choice((1, 4, 8, 16, 32, 64, 256)) * BLK
            size = rng.randrange(TRIM_MIN, OUTER + 1, BLK)
            ranges.append((start, size))
        if way == "holes":
            # Free space between live blocks, all through the window.
            i = rng.randrange(0, 64)
            while i < self.n:
                size = rng.randrange(TRIM_MIN, rng.choice((64 * K, M)) + 1, BLK)
                size = min(size, (self.n - i) * BLK)
                if size < TRIM_MIN:
                    break
                ranges.append((self.base + i * BLK, size))
                i += size // BLK + rng.randrange(1, rng.choice((4, 64)))
        for off, size in ranges:
            for i in range(max(0, (off - self.base) // BLK),
                           min(self.n, (off + size - self.base) // BLK)):
                self.gen[i] = 0
        return ranges

    def rewrite(self, disk, rng, gen, count):
        """Overwrite blocks that are still in use, while TRIMs are running."""
        live = [i for i in range(self.n) if self.gen[i]]
        near = [i for i in live if abs(i - self.n // 2) < 64]
        for pool in (near, live):
            for i in rng.sample(pool, min(count, len(pool))):
                self.gen[i] = gen
                disk.write(self.base + i * BLK, self.expect(i))

    def refill(self, disk, rng, gen):
        """Reuse trimmed space right after the TRIM, as an allocator would."""
        free = [i for i in range(self.n) if not self.gen[i]]
        for i in rng.sample(free, min(64, len(free))):
            self.gen[i] = gen
            disk.write(self.base + i * BLK, self.expect(i))

    def check(self, disk):
        bad = []
        step = M // BLK
        for i in range(0, self.n, step):
            data = disk.read(self.base + i * BLK, M)
            for j in range(step):
                if not self.gen[i + j]:
                    continue
                got = data[j * BLK:(j + 1) * BLK]
                if got != self.expect(i + j):
                    if not any(got):
                        what = "all zeros"
                    elif got == pattern(self.base + (i + j) * BLK,
                                        struct.unpack("<Q", got[8:16])[0]):
                        what = "older data of this block"
                    else:
                        what = "other data"
                    bad.append((self.base + (i + j) * BLK, what))
        return bad


def one_round(disk, place, seed, rnd):
    rng = random.Random("%s/%d/%d" % (seed, place.off, rnd))
    gen = rnd * 10
    place.fill(disk, gen + 1)
    ranges = place.plan(rng)
    errors = []

    def do_trim():
        try:
            disk.trim(ranges)
        except Exception as e:
            errors.append(e)

    t = threading.Thread(target=do_trim)
    t.start()
    place.rewrite(disk, rng, gen + 2, 32)
    t.join()
    if errors:
        raise errors[0]
    place.refill(disk, rng, gen + 3)
    disk.flush()
    return place.check(disk), sum(s for _, s in ranges)


def places(disk, step, seed):
    """Every multiple of `step`, and as many controls that aren't at one."""
    rng = random.Random(seed)
    room = HALF + OUTER + M
    lo, hi = disk.start + room, disk.start + disk.size - room
    out = []
    for off in range(0, hi + 1, step):
        if off >= lo:
            out.append(Place(off, "boundary"))
        ctl = off + step // 4 + rng.randrange(0, step // 2, BLK)
        if lo <= ctl <= hi:
            out.append(Place(ctl, "control"))
    return out


def main():
    ap = argparse.ArgumentParser(
        description="Check whether TRIM clears blocks it wasn't asked to. "
        "ERASES the disk.")
    ap.add_argument("disk")
    ap.add_argument("--passthru", action="store_true",
                    help="send NVMe TRIM commands directly, not through the block layer")
    ap.add_argument("--rounds", type=int, default=20)
    ap.add_argument("--jobs", type=int, default=8, help="places tested at once")
    ap.add_argument("--step", type=int, default=16, metavar="GiB",
                    help="test at every multiple of this (default 16)")
    ap.add_argument("--seed", default="1")
    ap.add_argument("--erase", metavar="DISK",
                    help="skip the question; must repeat the disk's name")
    a = ap.parse_args()

    try:
        disk = Disk(a.disk, a.passthru)
    except OSError as e:
        sys.exit("can't open %s for exclusive use: %s\n"
                 "Is it mounted, or part of a pool?" % (a.disk, e.strerror))
    todo = places(disk, a.step * G, a.seed)
    nb = sum(p.kind == "boundary" for p in todo)
    if not nb:
        sys.exit("no multiple of %d GiB fits on %s" % (a.step, a.disk))

    print("disk:      %s, %s, starts at %s, %d byte sectors" % (
        a.disk, human(disk.size), human(disk.start), disk.lba))
    print("model:     %s, firmware %s" % (
        disk.attr("device/model"), disk.attr("device/firmware_rev")))
    print("kernel:    %s" % os.uname().release)
    print("discard:   granularity %s, max %s, hardware max %s" % tuple(
        disk.attr("queue/discard_" + x)
        for x in ("granularity", "max_bytes", "max_hw_bytes")))
    print("TRIM:      %s" % ("NVMe commands sent directly" if a.passthru
                             else "through the block layer"))
    print("places:    %d at a multiple of %d GiB, %d controls; %d rounds, seed %s" % (
        nb, a.step, len(todo) - nb, a.rounds, a.seed))
    if not a.passthru and disk.attr("queue/discard_max_bytes") == "0":
        sys.exit("this disk doesn't support TRIM")

    if a.erase != a.disk:
        print("\nTHIS ERASES %s. Type its name to go on:" % a.disk, end=" ", flush=True)
        if sys.stdin.readline().strip() != a.disk:
            sys.exit("not confirmed, nothing written")

    t0, trimmed = time.time(), 0
    lost = {"boundary": {}, "control": {}}

    def note(place, bad, when):
        for off, what in bad:
            if off in lost[place.kind]:
                continue
            lost[place.kind][off] = what
            if len(lost[place.kind]) <= 40:
                print("LOST  %s: offset %d, %s %+d KiB: %s" % (
                    when, off, human(place.off), (off - place.off) // K, what),
                    flush=True)

    with ThreadPoolExecutor(a.jobs) as ex:
        for rnd in range(1, a.rounds + 1):
            jobs = [(p, ex.submit(one_round, disk, p, a.seed, rnd)) for p in todo]
            for p, j in jobs:
                bad, n = j.result()
                trimmed += n
                note(p, bad, "round %d" % rnd)
            print("round %d of %d: %s trimmed, %d s" % (
                rnd, a.rounds, human(trimmed), time.time() - t0), flush=True)
        # What the last round left must still be there after a while.
        time.sleep(10)
        for p, bad in zip(todo, ex.map(lambda p: p.check(disk), todo)):
            note(p, bad, "last check")

    b, c = len(lost["boundary"]), len(lost["control"])
    print("\nblocks lost: %d at a multiple of %d GiB, %d at the controls" % (b, a.step, c))
    if b or c:
        print("RESULT BUG: blocks that were never trimmed lost their data")
        return 1
    print("RESULT OK: no block lost (this doesn't prove that the disk is good)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
