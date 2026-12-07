# wrouesnel/fix-zloop-ztest-timeout-v2-r1205

CI tooling: a hung ztest run hangs zloop for good. In the fork's zloop job
(job 129579983318, seed 6950) a ztest run hung for more than five hours with
no output, until the job's six-hour limit cancelled it, and a cancelled job
uploads no logs. zloop's `-t` only decides whether to start another run, and
ztest's `-T` and its deadman cover only the child's main phase.

The fix adds `zloop -k SECONDS`: a watchdog that, past that time, appends gdb
backtraces of every ztest process (and its zdb) to ztest.out, kills them, and
lets zloop store the run like a crash. `zloop.yml` passes `-k 1800`.

The demo runs each build's own `zloop.sh` (`payload.sh` takes it and
`zloop.yml` from the build's commit) for one iteration with a fixed seed and
the build's own ztest. 20 s into the run it SIGSTOPs every ztest process,
which stands in for the hang. Where the build's `zloop.yml` passes `-k`, the
demo passes `-k 60` (the workflow's 1800 s, scaled down). gdb comes with the
extended base.

- repro (master): no `-k`; zloop is still waiting after 180 s, with nothing
  stored.
- fixed ([fix-zloop-ztest-timeout-v2-r1205](https://github.com/wrouesnel/zfs/tree/fix-zloop-ztest-timeout-v2-r1205)):
  the watchdog prints `*** ztest still running after 60s, killing it`,
  the backtraces go to ztest.out, and zloop stores the run.
