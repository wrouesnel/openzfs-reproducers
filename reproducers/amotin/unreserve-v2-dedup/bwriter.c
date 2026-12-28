/*
 * bwriter DIR JOBS FILE_MIB SECONDS BLOCK: JOBS processes, each doing
 * buffered pwrite()s of BLOCK bytes at random BLOCK-aligned offsets of
 * DIR/wN (FILE_MIB MiB), for SECONDS seconds.  Every block written is
 * unique, so with dedup=on every overwrite frees one deduplicated block.
 * Prints the MiB written, the writes that took >= 100 ms and >= 1 s, and
 * the longest one.
 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double
now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (ts.tv_sec + ts.tv_nsec / 1e9);
}

int
main(int argc, char **argv)
{
	if (argc != 6) {
		fprintf(stderr,
		    "usage: bwriter DIR JOBS FILE_MIB SECONDS BLOCK\n");
		return (2);
	}
	int jobs = atoi(argv[2]);
	double secs = atof(argv[4]);
	size_t bs = strtoul(argv[5], NULL, 0);
	long long blocks = atoll(argv[3]) * 1048576 / bs;
	int pfd[2];
	if (pipe(pfd) != 0)
		return (2);
	for (int j = 0; j < jobs; j++) {
		if (fork() != 0)
			continue;
		char path[4096], *buf = malloc(bs);
		snprintf(path, sizeof (path), "%s/w%d", argv[1], j);
		int fd = open(path, O_WRONLY | O_CREAT, 0644);
		if (fd < 0 || buf == NULL) {
			perror(path);
			_exit(1);
		}
		unsigned int seed = getpid();
		for (size_t i = 0; i < bs; i++)
			buf[i] = rand_r(&seed);
		double end = now() + secs, maxlat = 0;
		long long n = 0, n100 = 0, n1000 = 0;
		while (now() < end) {
			off_t off = (off_t)(rand_r(&seed) % blocks) * bs;
			/* unique in every 4K, so also for smaller records */
			for (size_t i = 0; i < bs; i += 4096) {
				long long id[3] = { n, getpid(), i };
				memcpy(buf + i, id, sizeof (id));
			}
			double a = now();
			if (pwrite(fd, buf, bs, off) != (ssize_t)bs) {
				perror("pwrite");
				_exit(1);
			}
			double l = now() - a;
			if (l > maxlat)
				maxlat = l;
			n100 += l >= 0.1;
			n1000 += l >= 1;
			n++;
		}
		close(fd);
		double r[5] = { n * (double)bs, maxlat, n, n100, n1000 };
		if (write(pfd[1], r, sizeof (r)) != sizeof (r))
			_exit(1);
		_exit(0);
	}
	close(pfd[1]);
	double t[5] = { 0 }, r[5];
	while (read(pfd[0], r, sizeof (r)) == sizeof (r)) {
		for (int i = 0; i < 5; i++)
			if (i != 1)
				t[i] += r[i];
		if (r[1] > t[1])
			t[1] = r[1];
	}
	int st, rc = 0;
	while (wait(&st) > 0)
		if (!WIFEXITED(st) || WEXITSTATUS(st) != 0)
			rc = 1;
	printf("writers: %d jobs, %.0f MiB in %.0f s (%.1f MiB/s), %.0f writes,"
	    " %.0f took >= 100 ms, %.0f >= 1 s, longest %.3f s\n",
	    jobs, t[0] / 1048576, secs, t[0] / 1048576 / secs, t[2], t[3],
	    t[4], t[1]);
	return (rc);
}
