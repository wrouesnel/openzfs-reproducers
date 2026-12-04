/*
 * mmapw FILE SIZE CHAR: open FILE (created if missing), make it SIZE bytes
 * if it is shorter, fill it with CHAR through a MAP_SHARED mapping, then
 * munmap and close.  No msync, no fsync: the data lives only in dirty
 * page-cache pages until writeback.
 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
	struct stat st;
	size_t sz;
	char *p;
	int fd;

	if (argc != 4) {
		fprintf(stderr, "usage: mmapw FILE SIZE CHAR\n");
		return (2);
	}
	sz = strtoull(argv[2], NULL, 0);
	if ((fd = open(argv[1], O_RDWR | O_CREAT, 0644)) < 0 ||
	    fstat(fd, &st) != 0) {
		perror(argv[1]);
		return (1);
	}
	if ((size_t)st.st_size < sz && ftruncate(fd, sz) != 0) {
		perror("ftruncate");
		return (1);
	}
	p = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (p == MAP_FAILED) {
		perror("mmap");
		return (1);
	}
	memset(p, argv[3][0], sz);
	if (munmap(p, sz) != 0 || close(fd) != 0) {
		perror("munmap/close");
		return (1);
	}
	return (0);
}
