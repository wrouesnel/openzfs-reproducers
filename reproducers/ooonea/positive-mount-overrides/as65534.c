#include <sys/types.h>
#include <grp.h>
#include <stdio.h>
#include <unistd.h>

/* Run a program as uid and gid 65534. */
int
main(int argc, char **argv)
{
	gid_t gid = 65534;

	if (argc < 2)
		return (2);
	if (setgroups(1, &gid) != 0 || setgid(gid) != 0 || setuid(65534) != 0) {
		perror("as65534");
		return (2);
	}
	(void) execv(argv[1], argv + 1);
	perror(argv[1]);
	return (126);
}
