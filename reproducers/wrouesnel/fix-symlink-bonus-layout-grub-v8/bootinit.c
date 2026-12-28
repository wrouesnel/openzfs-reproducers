/* init of the test initrd: say that the kernel runs, then power off */
#include <fcntl.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <unistd.h>

int
main(void)
{
	static const char msg[] = "\nBOOTED: the kernel that GRUB loaded from ZFS is running\n";
	int fd;

	mount("devtmpfs", "/dev", "devtmpfs", 0, "");
	fd = open("/dev/ttyS0", O_WRONLY);
	if (fd >= 0) {
		(void) write(fd, msg, sizeof (msg) - 1);
		sleep(1);
	}
	reboot(RB_AUTOBOOT);
	for (;;)
		pause();
}
