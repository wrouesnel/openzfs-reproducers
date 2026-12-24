/*
 * diorace.c -- write a file record safely, then write it again with O_DIRECT
 * while the buffer changes.
 *
 *   diorace fill FILE RECORDS VERSION     write every record, then fsync()
 *   diorace race FILE RECORD TRIES        see below
 *   diorace which FILE RECORD             which version does the record hold?
 *
 * race: up to TRIES times, write version 2 of the record with write() and
 * fsync(), both of which must succeed.  Then write version 3 with O_DIRECT,
 * while a second thread keeps changing that buffer, as a virtual machine or a
 * program with a busy page does.  Stop at the first O_DIRECT write that fails.
 * exit 0: an O_DIRECT write failed; 3: none did; 1: something else went wrong.
 *
 * A record is 128 KiB of pseudorandom data, which doesn't compress; the first
 * word of each 4 KiB is the version, and the second one is what the thread
 * changes.
 */
#define	_GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define	REC	(128 * 1024)
#define	WORDS	(REC / 8)
#define	PAGEW	(4096 / 8)

static volatile int stop;

static void
make(uint64_t *b, long rec, uint64_t version)
{
	uint64_t x = (rec + 1) * 0x9e3779b97f4a7c15ULL + version;

	for (int i = 0; i < WORDS; i++) {
		x ^= x << 13;
		x ^= x >> 7;
		x ^= x << 17;
		b[i] = x;
	}
	for (int i = 0; i < WORDS; i += PAGEW)
		b[i] = version;
}

static void *
changer(void *arg)
{
	volatile uint64_t *b = arg;
	uint64_t n = 0;

	while (!stop)
		for (int i = 0; i < WORDS; i += PAGEW)
			b[i + 1] = ++n;
	return (NULL);
}

static void
die(const char *what)
{
	fprintf(stderr, "diorace: %s: %s\n", what, strerror(errno));
	exit(1);
}

static void
put(int fd, uint64_t *b, long rec)
{
	if (pwrite(fd, b, REC, rec * REC) != REC)
		die("write");
}

int
main(int argc, char **argv)
{
	uint64_t *b, *c;
	int fd, dfd;

	if (argc < 4 || posix_memalign((void **)&b, 4096, REC) != 0 ||
	    posix_memalign((void **)&c, 4096, REC) != 0) {
		fprintf(stderr, "usage: diorace fill|race|which FILE ...\n");
		return (1);
	}
	fd = open(argv[2], O_RDWR | O_CREAT, 0644);
	if (fd < 0)
		die(argv[2]);

	if (strcmp(argv[1], "fill") == 0 && argc == 5) {
		for (long r = 0; r < atol(argv[3]); r++) {
			make(b, r, atol(argv[4]));
			put(fd, b, r);
		}
		if (fsync(fd) != 0)
			die("fsync");
		return (0);
	}

	long rec = atol(argv[3]);

	if (strcmp(argv[1], "which") == 0) {
		uint64_t v;

		if (pread(fd, b, REC, rec * REC) != REC) {
			printf("read error: %s\n", strerror(errno));
			return (0);
		}
		v = b[0];
		for (int i = 0; i < WORDS; i += PAGEW)
			if (b[i] != v)
				v = UINT64_MAX;
		if (v == 0)
			printf("zeros\n");
		else if (v <= 3)
			printf("version %lu\n", (unsigned long)v);
		else
			printf("mixed\n");
		return (0);
	}
	if (strcmp(argv[1], "race") != 0 || argc != 5)
		return (1);

	long tries = atol(argv[4]);
	pthread_t t;

	dfd = open(argv[2], O_WRONLY | O_DIRECT);
	if (dfd < 0)
		die("open O_DIRECT");
	make(b, rec, 2);
	make(c, rec, 3);
	if (pthread_create(&t, NULL, changer, c) != 0)
		die("pthread_create");
	for (long i = 1; i <= tries; i++) {
		put(fd, b, rec);
		if (fsync(fd) != 0)
			die("fsync");
		if (pwrite(dfd, c, REC, rec * REC) == REC)
			continue;
		int e = errno;
		stop = 1;
		pthread_join(t, NULL);
		printf("attempt %ld: write() and fsync() of version 2 "
		    "succeeded; the O_DIRECT write of version 3 failed: %s\n",
		    i, strerror(e));
		return (0);
	}
	stop = 1;
	pthread_join(t, NULL);
	printf("%ld O_DIRECT writes with a changing buffer, none failed\n",
	    tries);
	return (3);
}
