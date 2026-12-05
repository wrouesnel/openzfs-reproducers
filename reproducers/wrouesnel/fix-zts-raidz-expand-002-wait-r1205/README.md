# wrouesnel/fix-zts-raidz-expand-002-wait-r1205

A ZTS flake on slow runners: `raidz/raidz_expand_002_pos` failed with
`pool testpool not expanded` on a fork CI fedora44 runner (job 126335932883)
whose txgs were up to 48 s apart. The test attaches a disk with
`zpool attach -w`, sleeps 5 s and expects the pool to be bigger. `attach -w`
returns when the reflow is done; the new space comes a few txgs later (the
expansion thread reopens the vdev at its new width, and an async config
update adds the metaslabs).

`prep.sh` starts `slow_expand.sh` beside the run: after each expansion
(`zpool wait -t raidz_expand`) every I/O to the pool's leaves is delayed
1000 ms, one at a time (`zinject -D 1000:1`), for 20 s, which stands in for
the slow runner. Its log, printed before the RESULT, shows the size around
the delay.

- repro (master's test): the first attach's expansion completes
  (`expand: expanded raidz...` in the end state), but 5 s later the size is
  unchanged and the test FAILs `pool testpool not expanded`.
- fixed ([fix-zts-raidz-expand-002-wait-r1205](https://github.com/wrouesnel/zfs/tree/fix-zts-raidz-expand-002-wait-r1205)):
  the test polls the size for up to 300 s, logs `pool testpool expanded
  after Ns` (about 30 s under the delay) for each attach, and PASSes.
