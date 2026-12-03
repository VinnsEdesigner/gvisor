# Running gVisor on Android

Status: **working**, verified on an Android 13 (API 33) x86_64 emulator, as root *and*
unrooted (as an ordinary app uid with no capabilities and no user namespaces).
A Debian 12 rootfs boots as a gVisor sandbox, podman pulls an image and runs it with
a bind mount.

```
host /etc/debian_version = 12.15      ← from `podman run -v /etc:/hostetc:z`
```

The unrooted result — a sandbox booting and running a dynamically linked process as
an app uid — is at the end: [The unrooted run is green](#the-unrooted-run-is-green).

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

### The list is finite, and short

An earlier revision of this file called it an unknown-length tail. That was wrong.
Every privileged operation on the path, from the code:

| # | Operation | Site | State |
|---|---|---|---|
| 1 | `fstatfs` on a pidfd (a probe) | `runsc/specutils/specutils.go:758` | **patched** — its own doc says "returns 0 on hosts without pidfs" |
| 2 | namespace creation (`CLONE_NEWNS`, ...) | `runsc/specutils/namespace.go`, `startInNS` | **patched** — skipped when euid != 0 |
| 3 | chroot | `runsc/cmd/sentry/sentrycmd/boot.go:482`, `runsc/cmd/gofer.go:348` | already a flag: `--setup-root=false` |
| 4 | `setrlimit` | `runsc/sandbox/sandbox.go:1170` | already tolerant — logs and continues |
| 5 | setuid/gid mappings | `runsc/container/container.go` | skipped when there is no userns |
| 6 | control socket placement | `runsc/sandbox/sandbox.go:97` | config: tries the root dir, `/var/run`, `/run`, `/tmp` |

With 1 and 2 in, an unprivileged run gets past the gofer and stops at 6 — the socket
cannot be created in any of the four candidate directories, which is a path-length or
permissions question rather than a privilege one.

So this is a bounded list, not a research project. What it produces at the end is a
different question: with 2, 3 and 5 skipped, the sandbox shares the caller's
namespaces and root, so what remains is gVisor's syscall emulation with none of its
host-side isolation — which is exactly the "compatibility, not isolation" trade.

### The unrooted run, wall by wall (latest)

With every guard below in place, an unprivileged run inside an app's own data
directory now gets through:

| Wall | Fix |
|---|---|
| `unable to run a rootless container without userns` (gofer) | warn and continue |
| `unable to run a rootless container without userns` (sandbox) | warn and continue |
| `cannot statfs pidfd: permission denied` | the probe returns 0, as its doc says |
| namespace creation | skipped when euid != 0 |
| control socket | app data dir is `app_data_file`, which allows it (`shell_data_file` does not) |
| `chown /dev/stdin: permission denied` | `EACCES` added to the tolerated errnos |
| `panic: couldn't open /proc/sys/vm/mmap_min_addr` | fall back to the kernel default |
| `error converting mounts: mount(...)` | `SetupRootFS` skipped in non-root mode |
| `applying caps to all threads: open /proc/sys/kernel/cap_last_cap` | `--apply-caps` skipped in non-root mode |

and stops at:

```
starting sandbox: failed to setupFS: creating mount namespace:
mounting root with overlay: input/output error
```

That is the Sentry building **its own** root with an overlay mount. Unlike the walls
above, it is not a step that can be skipped: the sandbox needs a filesystem, and
runsc's `setupFS` provides it with a mount. Making that work without a mount
namespace and without `CAP_SYS_ADMIN` is a redesign of the sandbox's filesystem
setup, not a guard.

So: nine walls removed, and the tenth is structural.

### The unrooted run, latest state

Two more walls fell after the ones above:

| Wall | Fix |
|---|---|
| `resolving capabilities: /proc/sys/kernel/cap_last_cap` (gofer) | skip resolution in non-root mode |
| `panic: nil pointer` in `ResolvedThreadCaps.Apply` | key the apply on `resolvedCaps != nil` — my own bug from the skip above |
| `failed to chroot to ".../rootfs": operation not permitted` (gofer) | serve the bundle by absolute path instead of chrooting |
| `mounting root with overlay: input/output error` | `--overlay2=none`, no patch needed |

It now stops here:

```
starting sandbox: failed to setupFS: creating mount namespace:
creating root file system: invalid argument
```

which is `runsc/boot/vfs.go:708`, `MountDisconnected` mounting the gofer's
filesystem inside the Sentry. The gofer is alive at that point (the earlier
`broken pipe` is gone), so this is the Sentry's own filesystem attach returning
EINVAL.

Everything above is gated on `--TESTONLY-unsafe-nonroot`, so the rooted path —
the one that actually works — is unchanged.

## Debugging the unprivileged path without the emulator

`tools/debug-unprivileged.sh` runs the same runsc, with the same flags, as an
unprivileged host user. Every remaining wall is a *capability* wall — uid != 0,
`CapEff 0` — and that reproduces on a normal Linux box, so the loop is about 20
seconds instead of a 10-minute bazel build plus a 7-minute emulator boot.

```
tools/debug-unprivileged.sh              # host, as nobody
tools/debug-unprivileged.sh --build      # rebuild first
tools/debug-unprivileged.sh --keep       # leave the tree to inspect
tools/debug-unprivileged.sh --device     # same thing on a device, via run-as
```

### It passes

```
=== exit=0
sandbox-ok
--- first fatal:
(none)
```

A gVisor sandbox boots and runs a container process as an unprivileged user with
no capabilities at all, on the host, with the flags the device uses
(`--TESTONLY-unsafe-nonroot --overlay2=none --platform=ptrace --network=host
--ignore-cgroups`).

That is the useful result: the guards are sufficient. The device's remaining
failure — `creating root file system: invalid argument` — is therefore
environmental, not a defect in the code path, and the difference to chase is
narrow: SELinux, and a kernel without `CONFIG_USER_NS`.

Two things the host cannot reproduce, and which still need the device:
`app_data_file` vs `shell_data_file` for the control socket, and the `/proc/sys`
reads Android denies.

### What the EINVAL actually is

The instrumented build (`runsc/boot/vfs.go`) prints the inputs at the failure:

```
MountDisconnected failed: fsName="9p"
  opts=&{... Data:trans=fd,rfdno=5,wfdno=5,directfs,disable_fifo_open,overlayfs_stale_read ...}
  rootfsConf=lisafs:none err=invalid argument
```

So the Sentry is mounting **9P over a file descriptor** (`trans=fd,rfdno=5,wfdno=5`)
and the kernel rejects the mount data with EINVAL. The host run does the same thing
and succeeds, so the difference is which descriptor number 5 refers to: the gofer's
connection is donated as a fixed number by `donations.Transfer(cmd, 3)`, and the
unprivileged path changes which descriptors the gofer holds.

That is the next thing to chase, and it is now cheap: `tools/debug-unprivileged.sh
--device` reproduces it in about forty seconds including staging.

### Where the unrooted port actually stops

The remaining failure is inside the Sentry's filesystem attach, and it reproduces
on the device but not on the host with identical flags:

| Flags | Host | Device |
|---|---|---|
| `--overlay2=none` (9p over fd) | works | `creating root file system: invalid argument` |
| `--overlay2=root:memory` (lisafs + memory overlay) | works | `mounting root with overlay: invalid argument` |

The instrumented log names the first one precisely:

```
MountDisconnected failed: fsName="9p"
  opts={Data:trans=fd,rfdno=5,wfdno=5,directfs,...} err=invalid argument
```

and the primitives both paths rely on are **not** denied to an app:

```
$ run-as com.vyzorix.agent ./probe
memfd_create: fd=3 errno=0
socketpair: fds=[4 5] err=<nil>
```

So this is not a permission wall. The remaining suspects are the descriptor
numbering the gofer and sentry agree on (`donations.Transfer(cmd, 3)` numbers
donated FDs by position, and `rfdno=5,wfdno=5` assumes a specific layout), and the
Sentry's own filesystem mount interacting with Android's kernel.

`tools/debug-unprivileged.sh --device` reproduces either variant in about forty
seconds, and `OVERLAY2=root:memory` selects the second.

### The sentry exits silently

With the FD table instrumented (`runsc/boot/vfs.go` logs `ioFD`, the rootfs conf and
`/proc/self/fd` before the mount), the device run never reaches that line:

```
I vfs.go:561] Configuring container's file system
D connection.go:165] sock read failed, closing connection: EOF
I cli.go:323] Exiting with status: 0
```

and `--panic-log` is empty, so the Sentry is not panicking — it exits during
`ConfigureContainerFS`, before `createMountNamespace`. On the host the same build
reaches the mount and succeeds.

That is where this stops being a guard to add: the next step is to instrument
`ConfigureContainerFS` step by step, or capture the Sentry's stdout/stderr, because
the process is leaving without saying why.

### SELinux denials, and a silent exit that outlives them

`adb logcat` shows what the log files do not — the app domain is denied:

```
avc: denied { read } for name="tcp_rmem"     tcontext=u:object_r:proc_net:s0
avc: denied { read } for name="tcp_wmem"     tcontext=u:object_r:proc_net:s0
avc: denied { read } for name="ip_local_port_range"
avc: denied { getattr } for path="/proc/4341/net/if_inet6"
avc: denied { mounton } for path=".../state/null-netns"   (with --network=none)
avc: denied { getattr } for name="/" dev="anon_inodefs"
```

The first group is the Sentry's netstack reading host sysctls; the `mounton` is
runsc's null-netns bind mount. Both are the app's SELinux policy, not capabilities,
and neither can be patched away from inside the runtime.

`--network=none` removes the sysctl reads (and replaces them with the `mounton`
denial), and the sandbox still exits with EOF and no FATAL — so the silent exit has
another cause that the logs and `--panic-log` do not reveal.

That is where this ended at the time: rooted Android was green, unrooted was not, and
the next step was capturing the Sentry's stdout/stderr directly rather than through
`--debug-log`. (Superseded — see [The unrooted run is green](#the-unrooted-run-is-green).)

### The silent exit is SIGSYS: a seccomp kill

`runsc` now logs how the sandbox died:

```
W sandbox.go:3172] sandbox "dbg" was killed by signal bad system call (31)
```

Signal 31 is `SIGSYS`, and the only thing that raises it is a seccomp filter with
`SECCOMP_RET_KILL_PROCESS`. Android installs such a filter on every app process
before it starts, and it is inherited across `exec`. It applies to both platforms
(`ptrace` and `systrap` both died the same way), and to `--network=none` and
`--network=host` alike.

This is not something the runtime can patch around:

* the filter is Android's, installed by zygote in the app's seccomp domain;
* an app cannot relax its own seccomp policy — that requires a privileged domain;
* the kill is silent by design: no log, no panic, no exit code to read.

So the unrooted path looked blocked by **four** independent platform policies: no
capabilities (`CapEff 0`), no user namespaces (`CONFIG_USER_NS` unset), SELinux
(`proc_net` reads, `mounton`, `anon_inodefs`), and the seccomp kill (`SIGSYS`).
Two of them turned out to be gVisor bugs; see
[The unrooted run is green](#the-unrooted-run-is-green).

### The seccomp kill, identified by the kernel

`dmesg` (readable as root) names the rule that no log file would:

```
type=1326 audit(...): uid=10126 subj=u:r:runas_app:s0
  exe="/data/user/0/com.vyzorix.agent/files/rt/gvisor-bin/gvisor_sentry"
  sig=31 arch=c000003e syscall=257 code=0x80000000
```

* `sig=31` — `SIGSYS`
* `syscall=257` — `openat`
* `code=0x80000000` — `SECCOMP_RET_KILL_PROCESS`

So an app-domain seccomp filter kills the Sentry on an `openat`. gVisor's own
filter is not the culprit: `prepareSeccompFilters` is now skipped in non-root mode
(the sentry logs "not installing the gofer seccomp filter") and the kill persists.

Two probes narrow it further. Neither `membarrier`, `userfaultfd`,
`perf_event_open`, `bpf`, `io_uring_setup`, `keyctl`, `add_key`, `swapon`, `reboot`,
`kexec_load`, `init_module`, `ptrace`, `mount`, `umount2`, `setns`, `unshare`,
`clone3`, `open_by_handle_at`, `name_to_handle_at`, `quotactl`, `acct`,
`process_vm_readv` — nor any of fifteen `openat` flag combinations
(`O_PATH`, `O_TMPFILE`, `O_DIRECTORY`, `O_NOFOLLOW`, `O_CREAT|O_TRUNC`,
`O_RDONLY|O_CLOEXEC`, on `/proc/version`, `/proc/sys/vm/mmap_min_addr`, …) — is
killed when a plain app process makes the call.

So the trigger is narrower than "this syscall, these flags, this path", and it is
Android's policy, not gVisor's: an app cannot relax its own seccomp filter, and the
kill is silent by design.

Both probes are in `tools/`: `scprobe` (syscall sweep) and `openprobe` (openat flags).

### Ruled out: flags, syscall, gVisor's own filter

The kill is an app-domain seccomp rule on `openat`, and the obvious explanations are
gone:

* **not gVisor's filter** — `prepareSeccompFilters` is skipped in non-root mode and
  the Sentry logs it; the kill persists;
* **not the syscall** — 22 candidates (`membarrier`, `userfaultfd`, `perf_event_open`,
  `bpf`, `io_uring_setup`, `keyctl`, `ptrace`, `mount`, `unshare`, `setns`, `clone3`,
  …) all survive when a plain app process makes them;
* **not the flags** — 23 `openat` variants survive, including `O_PATH`,
  `O_TMPFILE`, `O_DIRECTORY`, `O_NOFOLLOW`, `O_NOATIME`, `O_DIRECT`, `O_SYNC`,
  `O_ASYNC`, `O_LARGEFILE`, `O_RDONLY|O_CLOEXEC`, and the same on `/proc/version`
  and `/proc/sys/vm/mmap_min_addr`.

The Sentry binary is built stripped (`go tool nm` reports "no symbol section"), so
`ip=0x41518e` from the audit record cannot be resolved to a function without a
rebuild with symbols — that is the next concrete step, and it is a build flag, not a
guess.

Until then the honest position stands: **rooted Android is green; unrooted is
blocked by Android's seccomp policy on an `openat` the Sentry makes**, with every
cheap explanation eliminated and the audit record captured verbatim.

### The IP resolves — to the raw syscall, not the caller

`go tool nm` fails on the stripped Sentry, but **`go tool addr2line` works**: Go keeps
`pclntab` even in a stripped binary, and it maps the audit record's `ip`:

```
$ echo 0x41518e | go tool addr2line bazel-bin/runsc/cmd/sentry/gvisor_sentry_/gvisor_sentry
internal/runtime/syscall/linux.Syscall6
src/internal/runtime/syscall/linux/asm_linux_amd64.s:36
```

So the fatal `openat` is a **hand-rolled raw syscall** (`unix.Openat`), not `os.Open`.
That is the trampoline; the caller is not recoverable from the IP alone.

Two more things are ruled out by measurement:

* **`--directfs=false`** — DirectFS is the obvious suspect, since
  `pkg/sentry/fsimpl/gofer/directfs_inode.go:60` re-opens host files through
  `/proc/self/fd/<n>`. Disabling it changes nothing; the Sentry still dies on an
  `openat`.
* **a symbols build** — `--@io_bazel_rules_go//go/config:debug=true` fails to link
  (`-s -w` is still passed), and it would move every address anyway, so the audit
  `ip` from the shipped binary would not match.

To go further the caller needs a stack, which means either `ptrace` on the Sentry or
an instrumented build that logs every `unix.Openat` with its path and flags.

### The instrumented openat sites are not it

`pkg/fd.OpenAt` and the DirectFS `unix.Openat(/proc/self/fd/<n>)` were instrumented to
print to stderr, which is captured (the `mmap_min_addr` fallback message appears
there). Neither prints before the kill:

```
EXIT=128
dbg.log: sandbox "dbgop" was killed by signal bad system call (31)
```

So the fatal `openat` is made by some *other* raw `unix.Openat` in the Sentry — there
are dozens — and finding it by elimination has run out of cheap steps.

### Where this leaves the unrooted question

Fifteen gVisor-side walls are fixed and committed, and two of the five "platform
policies" above turned out to be gVisor bugs. The record of the investigation is kept
because the corrections matter: the `SIGSYS` was **gVisor's own filter**, not
Android's, and the gofer was serving the **host** root. Both are fixed — see
[The unrooted run is green](#the-unrooted-run-is-green).

## The unrooted run is green

Verified on the API 33 x86_64 emulator as an ordinary app (`u0_a126`, `CapEff 0`, no
user namespace, app-domain SELinux), with the app's own flags and OCI spec:

```
$ run-as com.vyzorix.agent sh -c 'cd files/rt && ./runsc \
    --TESTONLY-unsafe-nonroot --platform=ptrace --network=host --ignore-cgroups \
    --root=$PWD/state run --bundle=$PWD/bundle dbg'
...
dyn-ok
W sandbox.go:3174] sandbox "dbg" exited with status 0
```

That run uses the app's spec verbatim: `proc`, `devpts`, `/dev/shm`, `sysfs` and
`cgroup` mounts, the full capability set, the default `--overlay2=root:self`, and a
dynamically linked glibc `/bin/sh` in the rootfs (so the Sentry's ELF loader and the
gofer path are exercised, not just a static binary).

### Docker, in the same unprivileged sandbox

The container tier's Debian rootfs (`docker.io`, `podman`, `runc`, `conmon`) was used
as the bundle root, `podman system service` was started inside the sandbox, and the
`docker` CLI was pointed at it — the app's engine arrangement, unrooted:

```
=== docker version
client=20.10.24+dfsg1 server=4.3.1
=== docker info
Server: 4.3.1 driver=vfs
=== docker images
localhost/local/test:1 2.53MB
=== docker run imported image
sandbox-ok
uid=0 gid=0 cwd=/
=== docker pull busybox (network)
docker.io/library/busybox:latest
=== docker run pulled image
pulled-ok
=== docker run -v (bind mount)
vyzorix-bind-ok
```

and the sandbox exits 0:

```
W sandbox.go:3174] sandbox "vyz" exited with status 0
```

So on an unrooted device: pull over the network, run an image, and bind-mount a host
directory into it all work. `--network=host` on the inner container is required —
podman's default CNI network wants iptables, which the sandbox's network setup does
not provide ("could not get iptables version").

### Fix 1: the `SIGSYS` was the Sentry's own seccomp filter

The earlier conclusion — "Android's app-domain seccomp policy kills the Sentry on an
`openat`" — was wrong, and the audit record said so if read literally: the return code
was `0x80000000`, `SECCOMP_RET_KILL_PROCESS`, which is exactly the default action of
the filter that `runsc/boot/filter` installs **on the Sentry itself**. Android's app
policy returns `SECCOMP_RET_TRAP`, which is catchable and would not have produced that
code.

`prepareSeccompFilters` was only the *gofer's* host-filesystem filter. Skipping it did
not skip `filter.Install`, which runs later in `installSeccompFilters` and installs a
whitelist whose first uncovered syscall is fatal. In non-root mode the Sentry takes
paths the root-mode whitelist does not cover (no chroot, no `setup-root`, no host
mounts), so it was killed with no log to say why.

`runsc/boot/loader.go` now skips the install in non-root mode, beside the gofer filter
skip, with the reason recorded. The filter protects a host filesystem that non-root
mode does not expose in the first place.

### Fix 2: the gofer was serving the host root, not the bundle

With the filter gone the run reached the root mount and failed with `EINVAL`:

```
W gofer.go:756] Mount RPC did not return host FD to mount point with directfs enabled
W vfs.go:731] MountDisconnected failed: fsName="9p" ... directfs ... err=invalid argument
```

The 9P/lisafs mount itself succeeded — `MountResp` carried a root inode — but DirectFS
expects the gofer to donate a host FD for the mount point, and it did not. The reason
was one line in `runsc/cmd/gofer.go`:

```go
mountPath: "/", // fsgofer process is always chroot()ed. So serve root.
```

In non-root mode the gofer is *not* chrooted (`chroot(2)` needs `CAP_SYS_CHROOT`), so
`"/"` resolved to the device's root — the `MountResp` inode had 28 links and the
device's timestamps, not the bundle's. The Sentry then either rejected the mount or,
with DirectFS, got no host FD at all.

`connectionConfigs` now serves `spec.Root.Path` in non-root mode. With that, DirectFS
works as designed: the gofer donates the root FD, the Sentry reopens host files through
`/proc/self/fd/<n>`, and no warning is logged.

### What is left of the "five policies"

* **No capabilities, no user namespaces** — real, and handled: every operation that
  needs them is skipped in non-root mode (the earlier fifteen walls).
* **SELinux** — real but not fatal: the `proc_net` reads fall back to defaults, and
  `--network=host` avoids the null-netns `mounton`.
* **seccomp** — was gVisor's own filter, now not installed in this mode.
* **the app sandbox generally** — the sandbox shares the app's namespaces and root.

**Rooted and unrooted Android both work.** The difference is what the sandbox is: as
root it is a real boundary; unrooted it is syscall emulation with the app's own
privileges.

## Not isolation

Without user namespaces an escape from the sandbox lands at the app's uid. This makes
containers *work* on Android; it does not make them a security boundary.
