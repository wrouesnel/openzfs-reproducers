/*
 * mmapw.c -- store a line of text to a file through a shared mapping.
 *
 *   mmapw FILE TEXT
 *
 * Creates or opens FILE, sizes it to one page, maps it MAP_SHARED, copies
 * TEXT and a newline to its start, unmaps and closes it.  Every call must
 * succeed.  There is no msync() or fsync(), as in many programs.
 */
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define	SIZE	4096

static int
die(const char *what)
{
	perror(what);
	return (1);
}

int
main(int argc, char **argv)
{
	if (argc != 3 || strlen(argv[2]) + 2 > SIZE) {
		fprintf(stderr, "usage: mmapw FILE TEXT\n");
		return (2);
	}
	int fd = open(argv[1], O_RDWR | O_CREAT, 0644);
	if (fd < 0)
		return (die("open"));
	if (ftruncate(fd, SIZE) != 0)
		return (die("ftruncate"));
	char *p = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (p == MAP_FAILED)
		return (die("mmap"));
	strcpy(p, argv[2]);
	strcat(p, "\n");
	if (munmap(p, SIZE) != 0)
		return (die("munmap"));
	if (close(fd) != 0)
		return (die("close"));
	return (0);
}
