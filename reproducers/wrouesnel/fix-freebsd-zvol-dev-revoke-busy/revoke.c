/* revoke FILE: call revoke(2) on it */
#include <err.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
	if (argc != 2)
		errx(1, "usage: revoke file");
	if (revoke(argv[1]) != 0)
		err(1, "revoke");
	return (0);
}
