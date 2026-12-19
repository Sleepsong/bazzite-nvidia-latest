# bazzite-nvidia-latest

Stock [Bazzite](https://bazzite.gg) NVIDIA (open), `ghcr.io/ublue-os/bazzite-nvidia-open:stable`,
with one change: the NVIDIA open kernel modules are rebuilt to include
[NVIDIA/open-gpu-kernel-modules#1542](https://github.com/NVIDIA/open-gpu-kernel-modules/pull/1542),
the fix for the 620-series desktop freeze in
[#1540](https://github.com/NVIDIA/open-gpu-kernel-modules/issues/1540)
(`intermapRegisterDmaMapping: Failed to insert new mapping node`, then a corrupted
`DevMemoryTable` and a `btreeUnlink` fault or a freeze).

This is a **stopgap** until NVIDIA or Bazzite ships the fix. See [Exit plan](#exit-plan).

Image: `ghcr.io/sleepsong/bazzite-nvidia-latest:latest`, rebuilt daily when Bazzite publishes a new `:stable`.

## What is different from stock

Only these files:

| Path | Change |
|---|---|
| `/usr/lib/modules/<kernel>/extra/nvidia/nvidia{,-drm,-modeset,-uvm,-peermem}.ko.xz` | rebuilt with the fix |
| `/usr/lib/modules/<kernel>/modules.*` | refreshed by `depmod` |
| `/usr/lib/modules/<kernel>/initramfs.img` | regenerated with Bazzite's own dracut flags if it contains the NVIDIA modules (Bazzite's does, via `99-nvidia.conf`) |
| `/usr/share/bazzite-nvidia-fix/build-info.env` | new: what was built (kernel, driver, patch sets, fix status) |

The userspace driver, GSP firmware and every package are the stock ones.

## How the build works

`Containerfile` has two stages, both `FROM` the same digest-pinned base image:

1. **builder** (`build_files/build-modules.sh`). Nothing from this stage ships except the finished modules.
   - Reads the kernel, its flavor and the `kmod-nvidia` version and release from the base image. Nothing is hardcoded.
   - Gets the matching kernel headers: the image's own `kernel-devel` if present, otherwise the exact one from the OGC kernel artifact, the Fedora repos or Koji.
   - Proves the headers match the shipped kernel: the same `.config` and the same CRC for every exported symbol.
   - Clones NVIDIA's release tag and checks the commit. Applies the **same patches stock Bazzite builds with** ([patches/README.md](patches/README.md)), then the fix:
     - applies cleanly: applied;
     - already in the source: logged as "no longer needed" and skipped;
     - neither: the build fails.
   - Builds with `make modules` and compresses each module the way the stock one is.
   - Checks every module: version = the shipped driver, `vermagic` = the shipped kernel, the same as stock.
2. **final** (`build_files/build.sh`).
   - Replaces each stock module with the rebuilt one and runs `depmod`. The build fails if a module needs a symbol the kernel doesn't export.
   - Regenerates the initramfs, then checks it holds the rebuilt modules byte for byte.
   - Runs `bootc container lint`.

`.github/workflows/build.yml` runs on push to `main`, by hand and daily at 10:05 UTC. A scheduled run skips the build when neither the base image nor this repository changed. The job summary shows what was built. It also warns when upstream moves:
- ublue's or negativo17's NVIDIA patches changed;
- #1542 merged;
- the fix is already present.

**Secure Boot is off on the target PC, so the modules are not signed.** If you turn Secure Boot on, add module signing first: the kernel won't load these modules otherwise.

## One-time setup

1. **Settings → Actions → General → Workflow permissions → Read and write.**
2. Signing (optional, recommended). On your own machine:
   ```bash
   COSIGN_PASSWORD="" cosign generate-key-pair
   ```
   - Add the **contents of `cosign.key`** as the repository secret **`SIGNING_SECRET`** (Settings → Secrets and variables → Actions).
   - Commit **`cosign.pub`** to the repository root. `cosign.key` is git-ignored: never commit it or paste it anywhere.
   - Without the secret the workflow still builds and pushes, and warns that the image is unsigned.
3. Merge to `main`, or run the workflow by hand: **Actions → Build container image → Run workflow**.
4. After the first successful push: **Your profile → Packages → bazzite-nvidia-latest → Package settings → Change visibility → Public**. Otherwise rpm-ostree needs registry credentials.

## Rollout on the PC

1. Keep the known-good 615 image (`45.20261105`) as a fallback:
   ```bash
   rpm-ostree status
   sudo ostree admin pin <index of the 45.20261105 deployment>
   df -h /sysroot      # each deployment needs about 10 GB
   ```
   If space is tight, unpin the old stock 620 deployment (`sudo ostree admin pin --unpin <index>`): this image replaces it.
2. Rebase and reboot. Unsigned (no `SIGNING_SECRET`), or signed but without the policy below:
   ```bash
   sudo rpm-ostree rebase ostree-unverified-registry:ghcr.io/sleepsong/bazzite-nvidia-latest:latest
   systemctl reboot
   ```
   Signed, after installing `cosign.pub` as a trusted key for this image:
   ```bash
   sudo install -m 0644 cosign.pub /etc/pki/containers/bazzite-nvidia-latest.pub
   sudo tee /etc/containers/registries.d/bazzite-nvidia-latest.yaml << 'EOF'
   docker:
     ghcr.io/sleepsong/bazzite-nvidia-latest:
       use-sigstore-attachments: true
   EOF
   sudo cp /etc/containers/policy.json /etc/containers/policy.json.bak
   jq '.transports.docker["ghcr.io/sleepsong/bazzite-nvidia-latest"] = [{"type": "sigstoreSigned", "keyPath": "/etc/pki/containers/bazzite-nvidia-latest.pub", "signedIdentity": {"type": "matchRepository"}}]' \
     /etc/containers/policy.json.bak | sudo tee /etc/containers/policy.json > /dev/null
   sudo rpm-ostree rebase ostree-image-signed:docker://ghcr.io/sleepsong/bazzite-nvidia-latest:latest
   systemctl reboot
   ```
3. Verify:
   ```bash
   cat /usr/share/bazzite-nvidia-fix/build-info.env    # FIX_STATUS=applied
   cat /proc/driver/nvidia/version                     # the 620.x driver
   modinfo nvidia | grep -E '^(version|signer|vermagic)'
   journalctl -k -b | grep -iE 'nvidia|module verification|taint'
   nvidia-smi
   ```
   - `modinfo` should show **no `signer` line**: stock modules carry the Universal Blue key, the rebuilt ones are unsigned.
   - Expect one `module verification failed: signature and/or required key missing - tainting kernel` line. With Secure Boot off that's harmless.
   - There must be no version-mismatch errors (`API mismatch`, `disagrees about version of symbol`).
4. Stress test: play the games that froze before (Overwatch, Marvel Rivals) until VRAM is nearly full, then run:
   ```bash
   journalctl -k -b | grep -E 'intermap|gpu_vaspace|btree|Oops|BUG:|Xid'
   ```
   **Success**: `Failed to insert new mapping node` lines may still appear, but there's no Oops, no `btreeUnlink` fault and no freeze.
5. If anything goes wrong, pick the pinned 615 entry in the boot menu, or run `sudo rpm-ostree rollback`.

Out of scope: the Vodka `Xid 109 CTX SWITCH TIMEOUT` / `0x887A0005` crash is a separate bug and this image does not change it.

## When the build stops

- **`no vendored stock patch set for nvidia-kmod <ver>-<rel>`**: Bazzite moved to a new driver. Add its patch set with `scripts/new-stock-patchset.sh` ([patches/README.md](patches/README.md)). The last good image stays published meanwhile.
- **The fix neither applies nor is present**: NVIDIA changed `mapping_list.c`. Refresh `patches/fix/` from the PR, or from a backport for that version.
- **`kernel-devel ... differs from the shipped kernel`**: the headers found don't belong to the shipped kernel. Don't work around this: modules built against them could fail to load.

The workflow log of each run lists the kernel package (`rpm -qi`), the `kmod-nvidia` release, every patch applied and every package installed in the builder stage.

## Exit plan

Watch [#1542](https://github.com/NVIDIA/open-gpu-kernel-modules/pull/1542), [#1540](https://github.com/NVIDIA/open-gpu-kernel-modules/issues/1540), NVIDIA's driver release notes and [ublue-os/bazzite#6398](https://github.com/ublue-os/bazzite/issues/6398). The job summary also says when the fix is already in the driver Bazzite ships (`FIX_STATUS=already-present`). Once it is:

```bash
sudo rpm-ostree rebase ostree-image-signed:docker://ghcr.io/ublue-os/bazzite-nvidia-open:stable
```

Then unpin the old deployments, remove the policy files from step 2 if you added them, and archive this repository.

## Everything the build pulls

Container images:
- `ghcr.io/ublue-os/bazzite-nvidia-open:stable`, pinned to its digest for each run (base of both stages);
- `quay.io/coreos/chunkah:latest` (rechunking, from the template).

Packages, builder stage only, not shipped:
- `gcc`, `gcc-c++`, `make`, `binutils`, `elfutils-libelf-devel`, `patch`, `git-core`, `xz`, `zstd`, `kmod`, `jq`, with whatever dependencies dnf resolves. The log prints the exact list.
- `kernel-devel` for the shipped kernel, only if the base image lacks it. It comes from `ghcr.io/opengamingcollective/kernel-packages-fedora` for OGC kernels, or from the Fedora repos or Koji for Fedora kernels.

Source fetched at build time:
- `https://github.com/NVIDIA/open-gpu-kernel-modules` at the driver's release tag, checked against the commit in `patches/stock/*/source.env`.

Vendored in this repository: everything in `patches/` (see [patches/README.md](patches/README.md)).

GitHub Actions, as in the template, pinned by commit:
- `actions/checkout`
- `ublue-os/remove-unwanted-software`
- `extractions/setup-just`
- `docker/login-action`
- `sigstore/cosign-installer`

## Template

This repository was created from [ublue-os/image-template](https://github.com/ublue-os/image-template). Its README covers the Justfile recipes, local builds, disk images (`build-disk.yml`) and Artifact Hub.
