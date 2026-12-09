/*
 * rx exchange A B   renameat2(A, B, RENAME_EXCHANGE)
 * rx whiteout A B   renameat2(A, B, RENAME_WHITEOUT)
 * rx rename A B     renameat2(A, B, 0)  (a plain rename(2))
 * rx fsync PATH     open PATH (a file or a directory) and fsync(2) it
 *
 * The ubuntu24 userland's coreutils (9.4) has no `mv --exchange` and no
 * python, so the demo uses this helper for the syscalls.
 * Exit status: 0 done, 1 the call failed, 2 usage.
 */
#define	_GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>

#ifndef RENAME_EXCHANGE
#define	RENAME_EXCHANGE	(1 << 1)
#endif
#ifndef RENAME_WHITEOUT
#define	RENAME_WHITEOUT	(1 << 2)
#endif

int
main(int argc, char **argv)
{
	unsigned int fl;

	if (argc == 3 && strcmp(argv[1], "fsync") == 0) {
		int fd = open(argv[2], O_RDONLY);
		if (fd < 0 || fsync(fd) != 0) {
			fprintf(stderr, "fsync %s: %s\n", argv[2], strerror(errno));
			return (1);
		}
		close(fd);
		return (0);
	}
	if (argc != 4)
		goto usage;
	if (strcmp(argv[1], "exchange") == 0)
		fl = RENAME_EXCHANGE;
	else if (strcmp(argv[1], "whiteout") == 0)
		fl = RENAME_WHITEOUT;
	else if (strcmp(argv[1], "rename") == 0)
		fl = 0;
	else
		goto usage;
	if (renameat2(AT_FDCWD, argv[2], AT_FDCWD, argv[3], fl) != 0) {
		fprintf(stderr, "renameat2 %s: %s\n", argv[1], strerror(errno));
		return (1);
	}
	return (0);
usage:
	fprintf(stderr, "usage: rx exchange|whiteout|rename A B | rx fsync PATH\n");
	return (2);
}
