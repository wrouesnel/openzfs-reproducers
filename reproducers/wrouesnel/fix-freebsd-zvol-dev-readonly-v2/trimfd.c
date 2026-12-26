/*
 * trimfd.c: trim (DIOCGDELETE) the first 1 MiB of the device that is open as standard input, however it was opened:
 *	trimfd </dev/zvol/pool/vol
 * trim(8) always opens the device for writing.
 */
#include <sys/types.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <err.h>
#include <stdio.h>

int
main(void)
{
	off_t arg[2] = { 0, 1024 * 1024 };

	if (ioctl(0, DIOCGDELETE, arg) != 0)
		err(1, "DIOCGDELETE");
	return (0);
}
