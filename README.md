# gVisor for Vyzorix

**This is a fork of [gVisor](https://github.com/google/gvisor), not upstream.** It
exists for one reason: to run the `runsc` runtime on Android, so that the Vyzorix
agent can run docker and podman images inside its own sandbox — on a device, with no
`adb` shell, no root requirement in the unrooted configuration, and no host mounts.

The container's own userland is Debian. `podman system service` speaks the Docker
API, so the `docker` CLI works unchanged. A bind mount inside the sandbox is
performed by gVisor, not by the device:

```
$ docker run --rm -v /etc:/hostetc busybox cat /hostetc/debian_version
12.15
```

Full details, the patch list and the reproduction steps are in
[`ANDROID.md`](ANDROID.md).

---

## WARNING: there is no security isolation guarantee in this build

**Do not run untrusted code in this sandbox.** This fork trades isolation for
compatibility, deliberately and incompletely. Upstream gVisor's isolation claims do
not describe this build, and the differences are not subtle.

### Why

Android's kernel is built without the namespaces a container runtime is designed
around, and an unprivileged Android app has no capabilities at all. Both facts are
load-bearing for gVisor's isolation model, and neither can be worked around from
inside the runtime — so the fork removes or reduces the layers that depend on them.

| Layer upstream relies on | In this fork | Consequence |
|---|---|---|
| **User namespace** (`CONFIG_USER_NS`) | Not available; the sandbox runs in the app's user namespace, as the app's uid (root, if run as root) | A process that escapes the Sentry's syscall emulation lands with the *caller's* privileges. There is no second, stronger wall behind the Sentry. |
| **PID namespace** (`CONFIG_PID_NS`) | Not available; the sandbox shares the caller's PID namespace | Process isolation, signal delivery and reaping are shared with the app. A container can see and signal the app's processes. |
| **Sandbox seccomp filter** | Not installed in non-root mode | That filter is a whitelist whose default action is `SECCOMP_RET_KILL_PROCESS`; it bounds which host syscalls the Sentry may make. Without it the Sentry is limited only by Android's own app seccomp policy and SELinux. |
| **`chroot` in the gofer** (`CAP_SYS_CHROOT`) | Skipped; the gofer serves the bundle by absolute path | The "the gofer can only see the container root" property is no longer enforced by chroot. |
| **Mount namespace and host mounts** | `SetupRootFS` is skipped; nothing is bind-mounted or overlaid on the host | The container's filesystem is the Sentry's virtual one. Isolation between the container and the host filesystem rests on the gofer's own policy, not on mounts. |
| **Host settings read from `/proc`** | Some reads are denied and fall back to defaults | The sandbox's view of the host (e.g. `mmap_min_addr`) is partly assumed rather than measured. |

### What is left, and what it is worth

The **syscall-emulation boundary is real**: a container's processes do not call the
host kernel directly — the Sentry does, in userspace. That is genuine protection
against kernel exploits and it is why the container works at all.

But the layers that normally sit *around* that boundary — the privilege drop, the
PID and mount separation, the syscall whitelist, the chroot — are absent or reduced.
So:

* **Unrooted:** an escape lands as the app. The remaining walls are the app's own
  sandbox (uid, SELinux, Android's seccomp policy) — that is, you get approximately
  the security you had before installing gVisor, plus syscall emulation on top.
* **Rooted:** an escape lands as root. The boundary is the Sentry alone; there is no
  privilege drop behind it.

### Use it for

Development, testing container images, and running tooling on a device you control.

### Do not use it for

Running untrusted or multi-tenant code, or any workload where a container escape
reaching the host app's data would matter.

---

## Current state

Verified on an Android 13 (API 33) x86_64 emulator, both as `uid 0` and as an ordinary
app (`u0_a126`, `CapEff 0`, no user namespace, app-domain SELinux).

| | rooted | unrooted (app) |
|---|---|---|
| Debian 12 userland in the sandbox | yes | yes |
| `podman pull` over the network | yes | yes |
| `docker` CLI against `podman system service` | yes | yes |
| `docker run` an image | yes | yes |
| `docker run -v /etc:/hostetc` (bind mount) | yes | yes |
| `dockerd` as the engine | no | no |

`dockerd` starts but cannot unpack image layers: its helper re-executes into a chroot
and calls `pivot_root`. podman unpacks in-process and works end to end, and its
`system service` exposes the Docker API — so the `docker` CLI is unaffected.

## What this fork changes

Seven patches, each one an upstream assumption made conditional. Nothing in the
Sentry's syscall implementations is modified.

| File | Change |
|---|---|
| `runsc/container/container.go` | an absent `/proc/self/{uid,gid}_map` is the identity mapping, not an error; the rootless refusal becomes a warning |
| `runsc/specutils/namespace.go` | `KernelSupportsNamespace` via `/proc/self/ns/<name>`; unsupported namespaces are skipped; `MaybeRunAsRoot` returns a real error instead of a `CLONE_NEWUSER` `EINVAL` |
| `runsc/sandbox/sandbox.go` | rootless refusal relaxed; `EACCES` tolerated on stdio `chown`; `--apply-caps` and `--setup-root` skipped without `CAP_SYS_ADMIN`; the sandbox's exit status is logged |
| `runsc/cmd/gofer.go` | in non-root mode: `SetupRootFS` skipped, capability resolution skipped, `chroot` skipped, and the served mount root is `spec.Root.Path` rather than `/` |
| `runsc/boot/loader.go` | the sandbox seccomp filter is not installed in non-root mode — its whitelist kills with `SIGSYS` on the paths that mode takes |
| `runsc/specutils/specutils.go` | the pidfd probe returns 0 when `fstatfs` is refused, as its own contract says |
| `pkg/sentry/platform/mmap_min_addr.go` | falls back to the kernel default instead of panicking when the value cannot be read |

`ANDROID.md` explains each one, what failed without it, and how it was measured.

## Building

```sh
make build TARGETS=runsc
bazel build //runsc/cmd/sentry:gvisor_sentry //runsc/prewarmer:prewarmer_binary \
            //runsc/cmd/netgofer:runsc-netgofer //runsc/cmd/metricserver:runsc-metric-server \
            //runsc/fdparking:fdparking_binary //runsc/procumounter:procumounter_binary
```

`gvisor-bin/` must hold the real sidecars — `gvisor_sentry` is a separate ~35 MB
binary, not a symlink to `runsc`. Symlinking it makes the sandbox print usage and
exit.

`tools/debug-unprivileged.sh` reproduces the unprivileged path on a Linux host in
about twenty seconds, and on an attached device with `--device`.

---

## Upstream gVisor

Everything below is the upstream README, kept for reference. The isolation guarantees
it describes are gVisor's own and **do not apply to the Android configuration this
fork adds** — see the notice above.

## What is gVisor?

**gVisor** provides a strong layer of isolation between running applications and
the host operating system. It is an application kernel that implements a
[Linux-like interface][linux]. Unlike Linux, it is written in a memory-safe
language (Go) and runs in userspace.

gVisor includes an [Open Container Initiative (OCI)][oci] runtime called `runsc`
that makes it easy to work with existing container tooling. The `runsc` runtime
integrates with Docker and Kubernetes, making it simple to run sandboxed
containers.

## What **isn't** gVisor?

*   gVisor is **not a syscall filter** (e.g. `seccomp-bpf`), nor a wrapper over
    Linux isolation primitives (e.g. `firejail`, AppArmor, etc.).
*   gVisor is also **not a VM** in the everyday sense of the term (e.g.
    VirtualBox, QEMU).

**gVisor takes a distinct third approach**, providing many security benefits of
VMs while maintaining the lower resource footprint, fast startup, and
flexibility of regular userspace applications.

## Why does gVisor exist?

Containers are not a [**sandbox**][sandbox]. While containers have
revolutionized how we develop, package, and deploy applications, using them to
run untrusted or potentially malicious code without additional isolation is not
a good idea. While using a single, shared kernel allows for efficiency and
performance gains, it also means that container escape is possible with a single
vulnerability.

gVisor is an application kernel for containers. It limits the host kernel
surface accessible to the application while still giving the application access
to all the features it expects. Unlike most kernels, gVisor does not assume or
require a fixed set of physical resources; instead, it leverages existing host
kernel functionality and runs as a normal process. In other words, gVisor
implements Linux by way of Linux.

gVisor should not be confused with technologies and tools to harden containers
against external threats, provide additional integrity checks, or limit the
scope of access for a service. One should always be careful about what data is
made available to a container.

## Documentation

User documentation and technical architecture, including quick start guides, can
be found at [gvisor.dev][gvisor-dev].

## Installing from source

gVisor builds on x86_64 and ARM64. Other architectures may become available in
the future.

For the purposes of these instructions, [bazel][bazel] and other build
dependencies are wrapped in a build container. It is possible to use
[bazel][bazel] directly, or type `make help` for standard targets.

### Requirements

Make sure the following dependencies are installed:

*   Linux 5.6+
*   [Docker version 17.09.0 or greater][docker]

### Building

Build a release tarball containing `runsc`, the `containerd-shim-runsc-v1`
containerd shim, and a few sidecar binaries that `runsc` expects to find in a
`gvisor-bin/` directory next to itself, then extract it to `/usr/local/bin`:

```sh
make release-tarball DESTINATION=bin/
sudo tar -C /usr/local/bin -xf bin/gvisor.tar.bz2
```

To build specific libraries or binaries, you can specify the target:

```sh
make build TARGETS="//pkg/tcpip:tcpip"
```

### Building directly with Bazel (without Docker)

Using Bazel directly isn't recommended due to the extra overhead, but in order
to get started:

-   Look at the [build dockerfile](images/default/Dockerfile) for the canonical
    list of needed dependencies.
-   Install and use [bazelisk][bazelisk]. Otherwise, make sure your bazel
    version matches the one listed in the [.bazelversion](.bazelversion) file.

After setting up dependencies, using Bazel is similar to the Makefile:

```sh
bazel build -c opt //debian:gvisor-release-tar-bz2
```

### Testing

To run standard test suites, you can use:

```sh
make unit-tests
make tests
```

To run specific tests, you can specify the target:

```sh
# Makefile
make test TARGETS="//runsc:version_test"
# Bazel
bazel test //runsc:version_test
```

### Mac OS

Some packages support running tests directly on macOS. Install Bazelisk with
Homebrew to select the version pinned by the repository:

```sh
brew install bazelisk

# You can then run the tests, e.g.:
bazelisk test --macos_sdk_version=$(xcrun --show-sdk-version) -- //tools/nogo/... //tools/check{aligned,const,escape,linkname,locks,unsafe}/...
```

### Using `go get`

This project uses [bazel][bazel] to build and manage dependencies. A synthetic
`go` branch is maintained that is compatible with standard `go` tooling for
convenience. This is useful for external packages and libraries that depend on
gVisor subpackages (e.g. userspace networking via Netstack) to import gVisor Go
code into their Go projects.

Select this branch explicitly with the `go` branch query. `@latest` resolves
`master`, which requires Bazel and is not compatible with standard Go tooling:

```sh
go get gvisor.dev/gvisor/pkg/tcpip/transport/tcp@go
```

**NOTE**: **`runsc` builds from this branch are not supported**. gVisor and
`runsc` require several binaries (some of which are not even written in Go) in
order to function. The `go` branch is supported in a best effort capacity, and
direct development on this branch is not supported. Development should occur on
the `master` branch, which is then reflected into the `go` branch.

## Community & Governance

See [GOVERNANCE.md](GOVERNANCE.md) for project governance information. gVisor
follows the CNCF Code of Conduct. See [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

See [ADOPTERS.md](ADOPTERS.md) for a list of known production users and
adopters.

Join us on the [CNCF Slack][cncf-slack] workspace: use [#gvisor][slack-gvisor]
for questions and discussion, and [#gvisor-dev][slack-gvisor-dev] for
development and contribution. Before you can join the channels, you must be a
member of the CNCF Slack workspace:

1.  Get an invitation from the self-service page at
    [slack.cncf.io][cncf-slack-invite].
2.  Accept the invitation that you get in your email.
3.  Join the [#gvisor][slack-gvisor] and [#gvisor-dev][slack-gvisor-dev]
    channels.

The [gvisor-users mailing list][gvisor-users-list] and
[gvisor-dev mailing list][gvisor-dev-list] are also good starting points for
questions and discussion.

## Security Policy

See [SECURITY.md](SECURITY.md).

## Releases

See [Releases](g3doc/release.md).

## Contributing

See [Contributing.md](CONTRIBUTING.md).

[bazel]: https://bazel.build
[cncf-slack]: https://cloud-native.slack.com
[cncf-slack-invite]: https://slack.cncf.io/
[docker]: https://www.docker.com
[gvisor-users-list]: https://groups.google.com/forum/#!forum/gvisor-users
[gvisor-dev]: https://gvisor.dev
[gvisor-dev-list]: https://groups.google.com/forum/#!forum/gvisor-dev
[linux]: https://en.wikipedia.org/wiki/Linux_kernel_interfaces
[oci]: https://www.opencontainers.org
[sandbox]: https://en.wikipedia.org/wiki/Sandbox_(computer_security)
[slack-gvisor]: https://cloud-native.slack.com/archives/C0CCKLKSN31
[slack-gvisor-dev]: https://cloud-native.slack.com/archives/C0CCZ4S4V62
[bazelisk]: https://github.com/bazelbuild/bazelisk
