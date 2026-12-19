# Patches

The build rebuilds the NVIDIA open kernel modules from the **same source stock
Bazzite uses**, then adds one fix. Every file here is pinned by sha256 and
checked before it's applied.

```
patches/
├── fix/                         the one change this image makes
│   ├── fix.env                  PR number, upstream commit, sha256
│   └── pr1542-4e49e2a-….patch   NVIDIA/open-gpu-kernel-modules PR #1542
└── stock/<version>-<release>/   source of the stock kmod-nvidia, per nvidia-kmod release
    ├── source.env               NVIDIA tag + commit, negativo17 and ublue commits
    ├── series                   apply order, kernel flavor, mode, sha256
    ├── ublue-ogc/               ublue-os/akmods build_files/nvidia/patches/ogc/
    └── negativo17/              Patch0..N of negativo17's nvidia-kmod.spec
```

## Why there's a stock patch set

Bazzite's `kmod-nvidia` is built by ublue-os/akmods from negativo17's
`akmod-nvidia`. That's NVIDIA's release tag plus negativo17's patches (Thunderbolt
eGPU link speed, DP CEC, Bigscreen Beyond), plus ublue's own patches for the
`ogc` kernel (including a Linux 7.3 fix for runtime D3). Building from the bare
NVIDIA tag would silently drop all of them.

`620.85.02-2` was checked like this:

- `negativo17/` applied to tag `620.85.02` gives exactly the tree of
  `scaronni/open-gpu-kernel-modules@699118f8`, the commit negativo17's last patch points to.
- `ublue-ogc/` files are byte-identical to ublue-os/akmods (same git blob ids).
- The whole stack applies with fuzz 0 in ublue's order, the fix applies on top,
  and the patched `src/nvidia` and `src/nvidia-modeset` compile.

## When Bazzite moves to a new driver

The build stops with `no vendored stock patch set for nvidia-kmod <ver>-<rel>`.
Your last published image stays as it is. To add the new set:

1. Find the negativo17/nvidia-kmod commit whose spec has that `Version` and
   `Release` (https://github.com/negativo17/nvidia-kmod/commits/master).
2. Run `scripts/new-stock-patchset.sh <that commit>`. It also tells you whether
   the fix still applies, or is already present upstream.
3. Read every new patch, then commit the directory.

If the fix is reported as already present, the driver now includes it: see
"Exit plan" in the top-level README.
