#!/usr/bin/env bash
#
# Report how this build relates to upstream, as a Markdown summary on stdout
# plus GitHub Actions warnings. It never fails the build: the build's own
# checks already stop on anything that would make the image wrong. These are
# the signals that the patch sets need a look, or that the image is no longer
# needed.
#
# Usage: scripts/check-upstream.sh <build-info.env>     (needs gh, authenticated)
#
set -euo pipefail

INFO="${1:?usage: $0 <build-info.env>}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "${INFO}"

warn() {
    echo "::warning::$*" >&2
    echo "- :warning: $*"
}
note() { echo "- $*"; }

echo "### Build"
note "Kernel \`${KERNEL}\` (${KERNEL_FLAVOR}), NVIDIA \`${NVIDIA_VERSION}\`, stock \`${STOCK_KMOD}\`"
note "Stock patch set: \`${STOCK_PATCHSET}\`"
case "${FIX_STATUS}" in
    applied) note "${FIX}: **applied** (\`${FIX_COMMIT:0:12}\`)" ;;
    already-present) warn "${FIX} is already in NVIDIA ${NVIDIA_VERSION}: this image is no longer needed (README: Exit plan)" ;;
    *) warn "unexpected FIX_STATUS '${FIX_STATUS}'" ;;
esac

echo
echo "### Upstream"

# ublue-os/akmods: are its NVIDIA patches for this kernel flavor still the ones
# vendored here? If not, the next Bazzite build may ship different modules.
local_patches="$(
    shopt -s nullglob
    for f in "${REPO_ROOT}/${STOCK_PATCHSET}/ublue-${KERNEL_FLAVOR}"/*.patch; do
        echo "$(git hash-object "${f}") $(basename "${f}")"
    done | sort
)"
if upstream_json="$(gh api "repos/ublue-os/akmods/contents/build_files/nvidia/patches/${KERNEL_FLAVOR}" 2>&1)"; then
    upstream_patches="$(jq -r '.[] | select(.name | endswith(".patch")) | "\(.sha) \(.name)"' <<< "${upstream_json}" | sort)"
elif grep -q 'Not Found' <<< "${upstream_json}"; then
    upstream_patches=""
else
    upstream_patches="unknown"
fi
if [[ "${upstream_patches}" == unknown ]]; then
    warn "could not read ublue-os/akmods NVIDIA patches: ${upstream_json}"
elif [[ "${upstream_patches}" == "${local_patches}" ]]; then
    note "ublue-os/akmods NVIDIA patches for ${KERNEL_FLAVOR} kernels: unchanged from the vendored set"
else
    warn "ublue-os/akmods NVIDIA patches for ${KERNEL_FLAVOR} kernels differ from ${STOCK_PATCHSET}. Once Bazzite stable ships them, regenerate the set (patches/README.md)."
fi

# negativo17: which nvidia-kmod release is current?
if spec="$(gh api repos/negativo17/nvidia-kmod/contents/nvidia-kmod.spec --jq .content 2> /dev/null | base64 -d)"; then
    neg_ver="$(awk '$1 == "Version:" { print $2; exit }' <<< "${spec}")"
    neg_rel="$(awk '$1 == "Release:" { sub(/%.*/, "", $2); print $2; exit }' <<< "${spec}")"
    if [[ "${STOCK_PATCHSET}" == "patches/stock/${neg_ver}-${neg_rel}" ]]; then
        note "negativo17 nvidia-kmod: ${neg_ver}-${neg_rel}, same as this build"
    else
        note "negativo17 nvidia-kmod: ${neg_ver}-${neg_rel} (this build: ${STOCK_PATCHSET##*/}); add that set before Bazzite stable moves to it"
    fi
else
    warn "could not read negativo17/nvidia-kmod.spec"
fi

# The fix itself.
if pr="$(gh api repos/NVIDIA/open-gpu-kernel-modules/pulls/1542 --jq '"\(.state) \(.merged) \(.merged_at // "")"' 2> /dev/null)"; then
    read -r state merged merged_at <<< "${pr}"
    if [[ "${merged}" == true ]]; then
        warn "NVIDIA/open-gpu-kernel-modules#1542 was merged ${merged_at}. Watch for a driver release that contains it."
    else
        note "NVIDIA/open-gpu-kernel-modules#1542: ${state}, not merged"
    fi
else
    warn "could not read NVIDIA/open-gpu-kernel-modules#1542"
fi
