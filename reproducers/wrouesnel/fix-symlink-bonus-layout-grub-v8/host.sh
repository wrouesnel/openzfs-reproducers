# host.sh for wrouesnel/fix-symlink-bonus-layout-grub-v8: runs in the container
# (bash), sourced by the orchestrator (docs/reproducer-format.md).

# zr trigger kernel: put this target's kernel on run disk 1, 64 MiB in, for
# the demo to install in the pool; answers its size
trigger_kernel() {
	local d; d=$(disk_path "$1" 1)
	dd if="$B/vmlinuz" of="$d" bs=1M seek=64 conv=notrunc,fsync status=none || return 1
	ZR_REPLY=$(wc -c <"$B/vmlinuz" | tr -d ' ')
}
# zr trigger grubboot: a second VM boots from run disk 1 (GRUB) and run disk
# 0 (the pool, which the demo has exported), through the BIOS like a real
# machine.  Nothing is written to either.  It runs until the test initrd
# reboots, or until GRUB has given up and waits for a key.  The VM's serial
# console goes on run disk 1, 128 MiB in; answers its size.
trigger_grubboot() {
	local v=$1 out p n; out=$D/grubboot.log n=$((90 * TMULT))
	: >"$out"
	qemu-system-x86_64 -machine "pc,accel=$ACCEL" -cpu "$CPU" -m 768 -nodefaults \
	    -no-user-config -display none -no-reboot -serial "file:$out" \
	    -drive "file=$(disk_path "$v" 1),format=raw,if=virtio,snapshot=on,file.locking=off" \
	    -drive "file=$(disk_path "$v" 0),format=raw,if=virtio,snapshot=on,file.locking=off" \
	    </dev/null >>"$HLOG" 2>&1 5<&- 6<&- &
	p=$!
	while kill -0 $p 2>/dev/null && [ $n -gt 0 ]; do
		grep -aq 'Press any key' "$out" && { sleep 3; break; }
		sleep 1; n=$((n - 1))
	done
	kill $p 2>/dev/null && hlog "grubboot: stopped the VM ($n s left)"
	wait $p 2>/dev/null
	dd if="$out" of="$(disk_path "$v" 1)" bs=1M seek=128 conv=notrunc,fsync status=none || return 1
	ZR_REPLY=$(wc -c <"$out" | tr -d ' ')
}
