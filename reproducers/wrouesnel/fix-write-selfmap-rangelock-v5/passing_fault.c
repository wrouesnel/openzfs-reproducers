/*
 * passing_fault [-s] FILE LENGTH BAD
 *
 * One pwrite(2) of LENGTH bytes at offset 0 of FILE, whose source can't be
 * read for a moment: the page at BAD fails once, while the file system copies
 * it, and reads normally before and after. Then fsync(2); with -s FILE is
 * opened O_SYNC instead. Linux, root.
 *
 * The source is an mmap(2) of a file in a small FUSE file system that a child
 * process serves, as a file on a network could be. Each 32-byte line of it is
 * "source offset N". Nothing depends on timing:
 *
 *  - When the write has read ahead over its source for the first time (it
 *    does that for up to 32 MiB before it copies), the page at BAD is dropped
 *    from the page cache.
 *  - If the copy then waits for that page, the read fails with EIO. What a
 *    read is for is taken from the kernel stack of the thread that waits.
 *  - Any other read of the page works.
 */
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/fuse.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

#define	MNT	"/tmp/passing_fault"
#define	SRC	2
#define	PAGE	4096
#define	WINDOW	(32UL << 20)

static uint64_t len, bad;
static int fuse;

static void
reply(uint64_t unique, int error, const void *data, size_t n)
{
	struct fuse_out_header h = { .len = sizeof (h) + n, .error = -error,
	    .unique = unique };
	struct iovec iov[2] = { { &h, sizeof (h) }, { (void *)data, n } };

	if (writev(fuse, iov, 2) < 0 && errno != ENOENT)
		warn("reply to the kernel");
}

static void
fill_attr(uint64_t ino, struct fuse_attr *a)
{
	memset(a, 0, sizeof (*a));
	a->ino = ino;
	a->size = ino == SRC ? len : 0;
	a->mode = ino == SRC ? S_IFREG | 0444 : S_IFDIR | 0755;
	a->nlink = 1;
	a->blksize = PAGE;
}

/* does the stack of the thread that waits for this read contain WHAT? */
static int
reader_in(uint32_t tid, const char *what)
{
	char path[64], b[8192];

	snprintf(path, sizeof (path), "/proc/%u/stack", tid);
	FILE *f = fopen(path, "r");
	if (f == NULL)
		err(1, "%s", path);
	size_t n = fread(b, 1, sizeof (b) - 1, f);
	b[n] = 0;
	fclose(f);
	return (strstr(b, what) != NULL);
}

static void
drop_bad(void)
{
	struct fuse_notify_inval_inode_out o = { .ino = SRC, .off = bad,
	    .len = PAGE };
	struct fuse_out_header h = { .len = sizeof (h) + sizeof (o),
	    .error = FUSE_NOTIFY_INVAL_INODE };
	struct iovec iov[2] = { { &h, sizeof (h) }, { &o, sizeof (o) } };

	if (writev(fuse, iov, 2) < 0)
		err(1, "dropping the page");
}

static void
do_read(struct fuse_in_header *in, struct fuse_read_in *r)
{
	static int dropped, failed;
	static char out[1 << 17];
	uint64_t off = r->offset, n = r->size;
	uint64_t window = len < WINDOW ? len : WINDOW;

	if (n > sizeof (out))
		n = sizeof (out);
	if (off >= len)
		n = 0;
	else if (off + n > len)
		n = len - off;
	if (dropped && off <= bad && off + n > bad) {
		if (reader_in(in->pid, "zfs_uiomove")) {
			if (!failed++)
				printf("   source: the copy reads offset %lu: "
				    "fails with EIO\n", (long)bad);
			reply(in->unique, EIO, NULL, 0);
			return;
		}
		printf("   source: offset %lu is read again: works\n",
		    (long)bad);
	}
	if (!dropped && off + n == window && reader_in(in->pid, "fault_in")) {
		dropped = 1;
		drop_bad();
	}
	for (uint64_t i = 0; i < n; i += 32) {
		char line[40];
		snprintf(line, sizeof (line), "source offset %10lu       \n",
		    (long)(off + i));
		memcpy(out + i, line, 32);
	}
	reply(in->unique, 0, out, n);
}

static void
serve(void)
{
	static union {
		struct fuse_in_header h;
		char b[1 << 18];
	} u;
	ssize_t n;

	while ((n = read(fuse, &u, sizeof (u))) > 0 || errno == EINTR ||
	    errno == ENOENT) {
		void *arg = &u.h + 1;

		if (n <= 0)
			continue;
		switch (u.h.opcode) {
		case FUSE_INIT: {
			struct fuse_init_in *i = arg;
			struct fuse_init_out o = { .major = FUSE_KERNEL_VERSION,
			    .minor = FUSE_KERNEL_MINOR_VERSION,
			    .max_write = PAGE, .max_background = 16,
			    .congestion_threshold = 12, .time_gran = 1 };
			if (i->minor < o.minor)
				o.minor = i->minor;
			reply(u.h.unique, 0, &o, sizeof (o));
			break;
		}
		case FUSE_LOOKUP: {
			struct fuse_entry_out o = { .nodeid = SRC,
			    .entry_valid = 1000000, .attr_valid = 1000000 };
			if (strcmp(arg, "src") != 0) {
				reply(u.h.unique, ENOENT, NULL, 0);
				break;
			}
			fill_attr(SRC, &o.attr);
			reply(u.h.unique, 0, &o, sizeof (o));
			break;
		}
		case FUSE_GETATTR: {
			struct fuse_attr_out o = { .attr_valid = 1000000 };
			fill_attr(u.h.nodeid, &o.attr);
			reply(u.h.unique, 0, &o, sizeof (o));
			break;
		}
		case FUSE_OPEN: {
			struct fuse_open_out o = {
			    .open_flags = FOPEN_KEEP_CACHE };
			reply(u.h.unique, 0, &o, sizeof (o));
			break;
		}
		case FUSE_READ:
			do_read(&u.h, arg);
			break;
		case FUSE_FORGET:
		case FUSE_BATCH_FORGET:
		case FUSE_INTERRUPT:
			break;
		case FUSE_RELEASE:
		case FUSE_DESTROY:
			reply(u.h.unique, 0, NULL, 0);
			break;
		default:
			reply(u.h.unique, ENOSYS, NULL, 0);
		}
	}
	_exit(0);
}

int
main(int argc, char **argv)
{
	int osync = argc > 1 && strcmp(argv[1], "-s") == 0;
	char opts[128];

	argv += osync;
	argc -= osync;
	if (argc != 4)
		errx(2, "usage: passing_fault [-s] FILE LENGTH BAD");
	setvbuf(stdout, NULL, _IONBF, 0);
	len = strtoull(argv[2], NULL, 0);
	bad = strtoull(argv[3], NULL, 0);

	(void) umount2(MNT, MNT_DETACH);
	(void) mkdir(MNT, 0755);
	fuse = open("/dev/fuse", O_RDWR);
	if (fuse < 0)
		err(2, "/dev/fuse");
	snprintf(opts, sizeof (opts), "fd=%d,rootmode=40000,user_id=0,"
	    "group_id=0,max_read=%d", fuse, PAGE);
	if (mount("passing_fault", MNT, "fuse", MS_NOSUID | MS_NODEV, opts))
		err(2, "mount");
	pid_t server = fork();
	if (server == 0)
		serve();

	int s = open(MNT "/src", O_RDONLY);
	int fd = open(argv[1], O_WRONLY | (osync ? O_SYNC : 0));
	if (s < 0 || fd < 0)
		err(2, "open");
	char *m = mmap(NULL, len, PROT_READ, MAP_SHARED, s, 0);
	if (m == MAP_FAILED || madvise(m, len, MADV_RANDOM) != 0)
		err(2, "mmap");
	ssize_t n = pwrite(fd, m, len, 0);
	if (n < 0)
		printf("   pwrite(2) of %lu bytes: %s\n", (long)len,
		    strerror(errno));
	else
		printf("   pwrite(2) of %lu bytes returned %zd\n", (long)len,
		    n);
	int f = osync ? 0 : fsync(fd);
	if (!osync)
		printf("   fsync(2) returned %d\n", f);
	munmap(m, len);
	close(s);
	(void) umount2(MNT, MNT_DETACH);
	kill(server, SIGKILL);
	waitpid(server, NULL, 0);
	return (n == (ssize_t)len && f == 0 ? 0 : 1);
}
