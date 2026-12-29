#include <stdio.h>
#include <unistd.h>

/* Print the effective uid. */
int
main(void)
{
	(void) printf("%u\n", (unsigned)geteuid());
	return (0);
}
