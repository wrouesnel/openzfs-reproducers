#!/usr/bin/env python3
# ftl_nbd.py -- an emulated SSD for openzfs/zfs#14513, served to the kernel's
# nbd driver straight through its ioctls (no nbd-client, no nbdkit).
#
#   ftl_nbd.py serve /dev/nbdN IMAGE MODE LOG    (runs until disconnected)
#   ftl_nbd.py disconnect /dev/nbdN
#
# The disk is IMAGE (a sparse file) with 512-byte logical and physical
# sectors and TRIM (discard granularity 512), like the reporter's drive.
# MODE is what its FTL does with a TRIM (as zfs-bug-hunt's ftl_emul.py):
#   exact  zero exactly the trimmed range (a correct drive)
#   out    zero every 4K page the TRIM touches: a drive with 4K internal
#          pages that drops a whole page on a partial-page TRIM, destroying
#          the live sectors beside the range in its first and last page
#   in     zero only the 4K pages wholly inside the range (safe)
# Every TRIM is logged to LOG: "offset length zeroed_from zeroed_length".
import ctypes, fcntl, os, socket, struct, sys

NBD_SET_SOCK, NBD_SET_BLKSIZE, NBD_DO_IT, NBD_CLEAR_SOCK = 0xab00, 0xab01, 0xab03, 0xab04
NBD_CLEAR_QUE, NBD_SET_SIZE_BLOCKS, NBD_DISCONNECT, NBD_SET_FLAGS = 0xab05, 0xab07, 0xab08, 0xab0a
FLAG_HAS_FLAGS, FLAG_SEND_FLUSH, FLAG_SEND_TRIM = 1, 4, 32
REQ_MAGIC, REPLY_MAGIC = 0x25609513, 0x67446698
CMD_READ, CMD_WRITE, CMD_DISC, CMD_FLUSH, CMD_TRIM = 0, 1, 2, 3, 4
SECTOR, PAGE = 512, 4096
PUNCH = 0x02 | 0x01	# FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]


def recvall(s, n):
    b = bytearray()
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError
        b += c
    return bytes(b)


def serve(dev, image, mode, logpath):
    assert mode in ("exact", "out", "in"), mode
    fd = os.open(image, os.O_RDWR)
    size = os.fstat(fd).st_size
    mine, kern = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    nbd = os.open(dev, os.O_RDWR)
    fcntl.ioctl(nbd, NBD_SET_BLKSIZE, SECTOR)
    fcntl.ioctl(nbd, NBD_SET_SIZE_BLOCKS, size // SECTOR)
    fcntl.ioctl(nbd, NBD_SET_FLAGS, FLAG_HAS_FLAGS | FLAG_SEND_FLUSH | FLAG_SEND_TRIM)
    fcntl.ioctl(nbd, NBD_SET_SOCK, kern.fileno())
    if os.fork() == 0:	# the kernel side: NBD_DO_IT runs the device until disconnect
        mine.close()
        try:
            fcntl.ioctl(nbd, NBD_DO_IT)
        except OSError:
            pass
        for op in (NBD_CLEAR_QUE, NBD_CLEAR_SOCK):
            try:
                fcntl.ioctl(nbd, op)
            except OSError:
                pass
        os._exit(0)
    kern.close()
    log = open(logpath, "a", buffering=1)
    while True:
        try:
            magic, typ, handle, off, length = struct.unpack(">IIQQI", recvall(mine, 28))
        except EOFError:
            break
        assert magic == REQ_MAGIC, hex(magic)
        cmd, err, data = typ & 0xffff, 0, b""
        if cmd == CMD_READ:
            data = os.pread(fd, length, off)
            data += bytes(length - len(data))
        elif cmd == CMD_WRITE:
            os.pwrite(fd, recvall(mine, length), off)
        elif cmd == CMD_FLUSH:
            os.fdatasync(fd)
        elif cmd == CMD_TRIM:
            end = off + length
            if mode == "out":
                lo, hi = off - off % PAGE, min(-(-end // PAGE) * PAGE, size)
            elif mode == "in":
                lo, hi = -(-off // PAGE) * PAGE, end - end % PAGE
            else:
                lo, hi = off, end
            if hi > lo and libc.fallocate(fd, PUNCH, lo, hi - lo) != 0:
                err = ctypes.get_errno()
            log.write("%d %d %d %d\n" % (off, length, lo, max(hi - lo, 0)))
        elif cmd == CMD_DISC:
            break
        else:
            err = 22	# EINVAL
        mine.sendall(struct.pack(">IIQ", REPLY_MAGIC, err, handle) + data)
    os.fsync(fd)
    os.wait()


def disconnect(dev):
    nbd = os.open(dev, os.O_RDWR)
    fcntl.ioctl(nbd, NBD_DISCONNECT)
    try:
        fcntl.ioctl(nbd, NBD_CLEAR_SOCK)
    except OSError:
        pass


if __name__ == "__main__":
    if sys.argv[1] == "serve":
        serve(*sys.argv[2:6])
    elif sys.argv[1] == "disconnect":
        disconnect(sys.argv[2])
    else:
        sys.exit("usage: ftl_nbd.py serve DEV IMAGE MODE LOG | disconnect DEV")
