# Running gVisor on Android

Status: **works, rooted and unrooted.** Verified on an Android 13 (API 33) x86_64
emulator, both as `uid 0` and as an ordinary app (`u0_a126`, `CapEff 0`, no user
namespace, app-domain SELinux).

The unrooted case is syscall emulation with the app's own privileges; the rooted case
is a real boundary. See "Not isolation" at the end.

## What works

| | rooted | unrooted (app) |
|---|---|---|
| Debian 12 userland in the sandbox | yes | yes |
| `podman pull` over the network | yes | yes |
| `docker` CLI against `podman system service` | yes | yes |
| `docker run` an image | yes | yes |
| `docker run -v /etc:/hostetc` (bind mount) | yes | yes |
| `dockerd` as the engine | no | no |

`dockerd` starts but cannot unpack layers: its helper re-executes into a chroot and
calls `pivot_root`. Use podman's engine — `podman system service` speaks the Docker
API, so the `docker` CLI is unchanged.

## Why a fork

Android's kernel is built without `CONFIG_USER_NS` and `CONFIG_PID_NS`. `runsc` asks
for both unconditionally while setting up the gofer and the sandbox, and reports the
resulting `EINVAL` as errors that read as broken binaries:

```
failed to open /proc/self/uid_map: no such file or directory
fork/exec /proc/self/exe: invalid argument
```

An unprivileged app also has no capabilities at all (`CapEff 0`), and the app sandbox
adds SELinux and seccomp on top. Every patch below is one of those assumptions made
conditional.

## The patches

### `runsc/container/container.go` — an absent `uid_map` is the identity mapping

A kernel without `CONFIG_USER_NS` does not expose `/proc/self/{uid,gid}_map`. On such
a kernel a process can only be in the initial user namespace, whose mapping *is* the
identity, so `getIdentityMapping` returns that instead of failing. `os.IsNotExist`
only: a permission error is a different problem and still aborts.

### `runsc/specutils/namespace.go` — do not ask for namespaces the kernel lacks

`KernelSupportsNamespace` checks `/proc/self/ns/<name>`, one entry per compiled-in
namespace — the only signal userspace has. `startInNS` skips unsupported namespaces
with a warning, which covers the gofer, the sandbox and any future caller in one
place; `MaybeRunAsRoot` returns a real error instead of a `CLONE_NEWUSER` `EINVAL`.

### `runsc/sandbox/sandbox.go` — the unprivileged caller

* the "unable to run a rootless container without userns" refusal becomes a warning:
  the sandbox starts in the caller's namespaces instead;
* `configureStdios` tolerates `EACCES` alongside `EPERM`/`EROFS` (Android's answer to
  an unprivileged `chown`);
* `--apply-caps` is not passed in non-root mode (it reads
  `/proc/sys/kernel/cap_last_cap`, which Android denies);
* the sandbox's exit status is logged, so a silent death can be told apart from a
  fatal.

### `runsc/cmd/gofer.go` — serve the bundle, not the device root

In non-root mode the gofer cannot `chroot` (`CAP_SYS_CHROOT`) and cannot bind-mount
(`SetupRootFS`), so:

* `SetupRootFS` is skipped, and so is the capability resolution and `chroot`;
* **`mountPath` is `spec.Root.Path`, not `"/"`.** This is the one that matters:
  `"/"` is correct only when the gofer is chrooted, and an un-chrooted gofer resolves
  it to the *device's* root. DirectFS then gets no host FD for the mount point and the
  mount fails with `EINVAL`.

### `runsc/boot/loader.go` — do not install the sandbox seccomp filter

The filter installed by `installSeccompFilters` is a whitelist whose default action is
`SECCOMP_RET_KILL_PROCESS`. In non-root mode the Sentry takes paths the root-mode
policy does not cover (no chroot, no setup-root, no host mounts), so the first syscall
outside the whitelist kills the sandbox with `SIGSYS` **and no log to say why**. There
is no host filesystem to protect in that mode, so the install is skipped.

### `runsc/specutils/specutils.go` and `pkg/sentry/platform/mmap_min_addr.go`

Two probes that are fatal on a device that denies them, and need not be:

* `pidfdIdentity` returns 0 when `fstatfs` on a pidfd is refused — its caller already
  documents "returns 0 on hosts without pidfs";
* `mmap_min_addr` falls back to the kernel default (65536) instead of panicking.

## Running it

Rooted, the ordinary way:

```sh
runsc --platform=ptrace --network=host --ignore-cgroups \
      --root=$STATE run --bundle=$BUNDLE vyz
```

Unrooted, add the non-root mode (this is what the app does):

```sh
runsc --TESTONLY-unsafe-nonroot --platform=ptrace --network=host --ignore-cgroups \
      --root=$STATE run --bundle=$BUNDLE vyz
```

Requirements that are configuration, not code:

| Requirement | Why |
|---|---|
| `--ignore-cgroups` | Android has no `/dev/cpuset/<id>/cpuset.cpus` |
| a `cgroup` mount at `/sys/fs/cgroup` in the spec | `dockerd` exits with "Devices cgroup isn't mounted" |
| the full capability set, `CAP_SYS_RESOURCE` included | runc raises `NPROC`/`NOFILE` at start; without it "error setting rlimit type 6" |
| no `pid` namespace in the spec | it cannot be created; the container shares the app's |
| `--network=host` on the inner container | podman's default CNI network wants iptables |

## Verification

Both runs end the same way, with the sandbox exiting cleanly:

```
W sandbox.go:3174] sandbox "vyz" exited with status 0
```

**Rooted** — the container tier's Debian rootfs, `podman system service` on
`/var/run/docker.sock`, the `docker` CLI against it:

```
docker info    Server: 4.3.1 driver=vfs
docker run -v  12.15
```

**Unrooted**, independently re-verified on the API 33 emulator as `u0_a126`
(`CapEff 0`, no user namespace, app-domain SELinux), rootfs extracted by the app into
its own data dir:

```
$ run-as com.vyzorix.agent sh -c 'cd files/rt && ./runsc \
    --TESTONLY-unsafe-nonroot --platform=ptrace --network=host --ignore-cgroups \
    --root=$PWD/state run --bundle=$PWD/bundle vyz'
sandbox-ok
uid=0(root) gid=0(root) groups=0(root)
W sandbox.go:3174] sandbox "vyz" exited with status 0
```

and the same run with docker:

```
--- docker info:
Server: 4.3.1 driver=vfs
--- docker run -v:
12.15
W sandbox.go:3174] sandbox "vyzd2" exited with status 0
```

That last line is `docker run --rm --network=host -v /etc:/hostetc busybox cat
/hostetc/debian_version` — a bind mount performed by gVisor, on an unrooted device.

### What the app has to do for this

* **extract the rootfs itself.** A tree unpacked by another uid cannot be read by the
  app (Android's `tar` also fails to create hardlinks in app storage, which only
  affects `perl`-style multi-link files); extracting as the app gives the right
  ownership and labels.
* **write `/etc/resolv.conf` in the rootfs.** `podman pull` resolves through it, and
  the shipped file points at `[::1]`.
* **`--network=host` on the inner container** — podman's default CNI network wants
  iptables.

## Debugging tools

`tools/debug-unprivileged.sh` runs the same `runsc` with the same flags as an
unprivileged host user — the same capability walls reproduce on a normal Linux box, so
the loop is ~20 s instead of a bazel build plus an emulator boot. `--device` runs it on
an attached device inside the app data dir via `run-as`; `OVERLAY2=` picks the
filesystem variant.

Two probes answer "does Android kill this syscall?" in seconds:
`tools/scprobe.go.txt` (a syscall sweep) and `tools/openprobe.go.txt` (`openat` flags).

Two things worth knowing before debugging this again:

* **`go tool nm` fails on the shipped Sentry** ("no symbol section") but
  **`go tool addr2line` works** — Go keeps `pclntab` in a stripped binary:
  `echo 0x41518e | go tool addr2line …/gvisor_sentry`.
* **`dmesg` as root names seccomp kills** with the syscall number and return code
  (`type=1326 … sig=31 syscall=257 code=0x80000000`). No log file does.

## Two conclusions that were wrong, recorded so they are not re-derived

* *"Android's app-domain seccomp policy kills the Sentry on an `openat`."* No. The
  return code `0x80000000` is `SECCOMP_RET_KILL_PROCESS`, which is the default of
  **gVisor's own** filter; Android's app policy uses `SECCOMP_RET_TRAP`, which is
  catchable. The fix is to skip `installSeccompFilters`, not to avoid an `openat`.
* *"The unrooted path is blocked by the platform."* No. It was blocked by two
  gVisor-side assumptions: the sandbox seccomp filter, and the gofer serving `"/"` as
  its mount root.

## Not isolation

Without user namespaces an escape from the sandbox lands at the app's uid. This makes
containers *work* on Android; unrooted it is not a security boundary. Rooted, it is.
