# spec

[SPEC CPU 2017](https://www.spec.org/cpu2017/) v1.0.2, the 43 rate and speed
benchmarks; PACT used all 43. **Licensed: nothing from SPEC is in git.** The
install is on traquina's NAS (`SPEC_DIR`, default
`/mnt/nas/inesc/ist196723/benchmarks/cpu2017`) and is shared, so it is only
read: everything `setup.sh` writes goes under this folder.

| | |
|---|---|
| workloads | 23 rate (`5xx.*_r`) + 20 speed (`6xx.*_s`) |
| inputs | reference (`refrate`, `refspeed`), or `train` with `QUICK=1` (`SPEC_SIZE`); one copy |
| threads | rate: 1; speed: OpenMP where the benchmark has it (`OMP_NUM_THREADS`) |
| binaries | the install's, label `mytest` (SPEC's `Example-gcc-linux-x86.cfg` default; also the label in PACT's own script) |
| setup | `./setup.sh`: `runcpu --action setup --nobuild --output_root out/` with a local copy of the config, for each size in `SPEC_SIZES` (`ref train`), then `run/<benchmark>` (ref) and `run-train/<benchmark>` -> its run dir, with `pact-run.sh` (the command lines from `specinvoke -n`) |

Not built in the install (no `mytest` binary), skipped by `setup.sh`:
`510.parest_r 521.wrf_r 526.blender_r 527.cam4_r 621.wrf_s 627.cam4_s
628.pop2_s` (the Fortran/C++ ones that often fail with recent compilers;
traquina also has no `gfortran`). So 36 of 43 for now.

Built but broken: `520.omnetpp_r` and `620.omnetpp_s` exit 1 at startup, ref
and train alike: `Register_Function() or cMathFunction: attempt to register
function "SPEC_HYPOT" with wrong number of arguments 2, should be 3`. Their
setup is kept, but `list_spec` leaves them out, with the 7 above
(`SPEC_SKIP`), so 34 run.

`runcpu --nobuild` with `--output_root` failed on traquina (2026-11-17) for
every benchmark: it looks for binaries under `out/`, and the config copy has
none of their build hashes. `setup.sh` now copies the binaries into
`out/benchspec/CPU/*/exe/` and sets `verify_binaries = no` in the config copy.
Unverified until rerun: that runcpu then sets up the run directories, and the
`specinvoke -n` output format.

`out/`, `run/`, `run-train/` and `pact-fig2.cfg` are not in git.
