/*
 * dosflags -- demo helper for wrouesnel/fix-ioctl-ro-bind-mount.
 *   dosflags get FILE            print the DOS flags (hex and names)
 *   dosflags set FILE NAME...    add the named flags (hidden, system,
 *                                archive, nodump, offline, sparse) with
 *                                ZFS_IOC_SETDOSFLAGS on an O_RDONLY
 *                                descriptor, as chattr opens files; exit 0
 *                                if the ioctl succeeded, 1 if it failed
 * The ioctl numbers and flags are ZFS's (include/sys/fs/zfs.h), so no ZFS
 * headers are needed.
 */
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define	ZFS_IOC_GETDOSFLAGS	_IOR(0x83, 1, uint64_t)
#define	ZFS_IOC_SETDOSFLAGS	_IOW(0x83, 2, uint64_t)

static const struct { const char *name; uint64_t flag; } names[] = {
	{ "readonly",	0x0000000100000000ull },
	{ "hidden",	0x0000000200000000ull },
	{ "system",	0x0000000400000000ull },
	{ "archive",	0x0000000800000000ull },
	{ "immutable",	0x0000001000000000ull },
	{ "nounlink",	0x0000002000000000ull },
	{ "appendonly",	0x0000004000000000ull },
	{ "nodump",	0x0000008000000000ull },
	{ "reparse",	0x0000080000000000ull },
	{ "offline",	0x0000100000000000ull },
	{ "sparse",	0x0000200000000000ull },
};
#define	NNAMES	(sizeof (names) / sizeof (names[0]))

static void
show(uint64_t f)
{
	int any = 0;

	printf("0x%" PRIx64 " (", f);
	for (size_t i = 0; i < NNAMES; i++)
		if (f & names[i].flag) {
			printf("%s%s", any ? "," : "", names[i].name);
			any = 1;
		}
	printf("%s)\n", any ? "" : "none");
}

int
main(int argc, char **argv)
{
	uint64_t f, add = 0;
	int fd;

	if (argc < 3 || (strcmp(argv[1], "get") != 0 &&
	    strcmp(argv[1], "set") != 0)) {
		fprintf(stderr, "usage: dosflags get FILE | "
		    "dosflags set FILE NAME...\n");
		return (2);
	}
	if ((fd = open(argv[2], O_RDONLY | O_CLOEXEC)) < 0) {
		perror(argv[2]);
		return (2);
	}
	if (ioctl(fd, ZFS_IOC_GETDOSFLAGS, &f) < 0) {
		perror("ZFS_IOC_GETDOSFLAGS");
		return (2);
	}
	if (strcmp(argv[1], "get") == 0) {
		show(f);
		return (0);
	}
	for (int a = 3; a < argc; a++) {
		size_t i;
		for (i = 0; i < NNAMES; i++)
			if (strcmp(argv[a], names[i].name) == 0)
				break;
		if (i == NNAMES) {
			fprintf(stderr, "unknown flag %s\n", argv[a]);
			return (2);
		}
		add |= names[i].flag;
	}
	f |= add;
	if (ioctl(fd, ZFS_IOC_SETDOSFLAGS, &f) < 0) {
		int e = errno;
		printf("ZFS_IOC_SETDOSFLAGS on %s: failed, %s (%s)\n", argv[2],
		    strerror(e), e == EROFS ? "EROFS" : e == EPERM ? "EPERM" :
		    e == EACCES ? "EACCES" : "errno");
		return (1);
	}
	printf("ZFS_IOC_SETDOSFLAGS on %s: succeeded\n", argv[2]);
	return (0);
}
