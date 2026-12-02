# Running gVisor on Android

Status: **working**, verified on an Android 13 (API 33) x86_64 emulator, run as root.
A Debian 12 rootfs boots as a gVisor sandbox, podman pulls an image and runs it with
a bind mount.

```
host /etc/debian_version = 12.15      ← from `podman run -v /etc:/hostetc:z`
```

## Why a fork

Android's kernel is built without `CONFIG_USER_NS` and `CONFIG_PID_NS`. `runsc` asks
for both unconditionally while setting up the gofer and the sandbox, and reports the
resulting `EINVAL` as errors that read as broken binaries:

```
failed to open /proc/self/uid_map: no such file or directory
fork/exec /proc/self/exe: invalid argument
```

Neither is a gVisor bug in the abstract — they are assumptions that a normal Linux
kernel is present. This branch makes those requests conditional and explicit.

## The patches

### 1. `runsc/container/container.go` — an absent `uid_map` is the identity mapping

A kernel without `CONFIG_USER_NS` does not expose `/proc/self/{uid,gid}_map`. On such
a kernel a process can only be in the initial user namespace, whose mapping *is* the
identity, so `getIdentityMapping` returns that instead of failing. `os.IsNotExist`
only: a permission error is a different problem and still aborts.

### 2. `runsc/specutils/namespace.go` — do not ask for namespaces the kernel lacks

`KernelSupportsNamespace` checks `/proc/self/ns/<name>`, which the kernel populates one
entry per compiled-in namespace — the only signal userspace has. `startInNS` skips
unsupported namespaces with a warning, which covers the gofer, the sandbox and any
future caller in one place. `MaybeRunAsRoot` gets the same guard and returns a real
error instead of a `CLONE_NEWUSER` `EINVAL`.

On Android `/proc/self/ns` holds `cgroup mnt net uts` only.

## What else the device needs (not code)

| Requirement | Why |
|---|---|
| run as **root** | `runsc` refuses a rootless container without a user namespace: `unable to run a rootless container without userns` |
| `--ignore-cgroups` | Android has no `/dev/cpuset/<id>/cpuset.cpus` for runsc to configure |
| a `cgroup` mount at `/sys/fs/cgroup` in the OCI spec | otherwise `dockerd` exits with `Devices cgroup isn't mounted` |
| a full `capabilities` set (incl. `CAP_SYS_ADMIN`, `CAP_SYS_RESOURCE`) | without `CAP_SYS_RESOURCE`, runc cannot raise `NPROC`/`NOFILE` above their maxima and fails with `error setting rlimit type 6: operation not permitted` |
| no `pid` namespace in the spec | it cannot be created; the container shares the app's PID namespace |

## Working invocation

```sh
runsc --platform=ptrace --network=host --ignore-cgroups \
      --root=$STATE run --bundle=$BUNDLE vyz
```

Bundle: Debian rootfs as `root.path`, `process.user = 0:0`, the capability set above,
mounts for `/proc`, `/dev`, `/dev/pts`, `/sys` and `/sys/fs/cgroup`, and namespaces
`mount`, `ipc`, `uts` — no `pid`, no `network`.

## What works, and what does not

| | |
|---|---|
| Debian userland in the sandbox | ✅ `12.15` |
| `docker` / `podman` CLIs | ✅ |
| `dockerd` starting | ✅ vfs driver, cgroupfs v1, API listening |
| `docker pull` | ❌ `failed to register layer: Error creating mount namespace before pivot` — docker's chroot/pivot layer helper |
| `podman pull` | ✅ |
| `podman run -v /etc:/hostetc:z` | ✅ **the bind mount works** |

Docker's *daemon* runs; it cannot unpack image layers, because its layer helper
re-executes into a chroot with `pivot_root`, which the sandbox refuses. podman unpacks
in-process and works end to end.

## Building

```sh
make build TARGETS=runsc
bazel build //runsc/cmd/sentry:gvisor_sentry //runsc/prewarmer:prewarmer_binary \
            //runsc/cmd/netgofer:runsc-netgofer //runsc/cmd/metricserver:runsc-metric-server \
            //runsc/fdparking:fdparking_binary //runsc/procumounter:procumounter_binary
```

`gvisor-bin/` must hold the real sidecars — `gvisor_sentry` is a separate ~35 MB binary,
not a symlink to `runsc`. Symlinking them makes the sandbox print usage and exit.

## Why this cannot be made to work without root

Tried, and measured. The refusal is a *policy check*, so it can be removed:

```
// runsc/container/container.go — when the spec has no user namespace
log.Warningf("no user namespace: running as uid %d without a mapping", unix.Geteuid())
```

Rebuilt with that, run as uid 2000 on the emulator, and the run gets past the check
and stops one step later:

```
running container: creating container: cannot create gofer process:
cannot statfs pidfd: permission denied
```

The cause is not SELinux (no AVC denials) and not a namespace:

```
$ adb shell 'grep CapEff /proc/self/status'     # as an ordinary Android user
CapEff: 0000000000000000
```

An unprivileged Android process has **zero capabilities**. `mount(2)`, `chroot(2)`,
`unshare(2)`, `setuid(2)` and `setrlimit(2)` all gate on them, and they are what a
sandbox uses to stand itself up. Namespaces can be skipped — that is patches 1 and 2 —
but capabilities cannot be faked, and there is no user namespace to bootstrap a set
from because the kernel has none.

So "patch it to return fake namespaces" is the wrong lever: the container's namespaces
are *already* entirely faked by the Sentry, and the host-side ones can only be skipped,
which is done. What remains is a privilege requirement, and it is not a flag.

**Conclusion: root is required on Android.** Unrooted, proot is the only container
mechanism available, and it cannot mount, so it cannot run images.

## Not isolation

Without user namespaces an escape from the sandbox lands at the app's uid. This makes
containers *work* on Android; it does not make them a security boundary.
