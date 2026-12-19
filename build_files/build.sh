#!/bin/bash
#
# Final stage: stock Bazzite NVIDIA (open), with its NVIDIA kernel modules
# replaced by the ones the builder stage rebuilt (see build-modules.sh).
# Nothing else is changed.
#
set -euo pipefail

BUILD=/run/nvidia-build # bind mount of the builder stage's /out
INFO_DIR=/usr/share/bazzite-nvidia-fix

log() { echo "==> $*"; }
die() {
    echo "::error::$*" >&2
    echo "ERROR: $*" >&2
    exit 1
}

# Copy the contents of system_files/ of the git repo to / (empty by default).
(cd /ctx/system_files && find . -type f ! -name .gitkeep -exec cp -av --parents {} / \;)

[[ -f "${BUILD}/build-info.env" ]] || die "builder output is missing"
# shellcheck source=/dev/null
source "${BUILD}/build-info.env"

MODDIR="/usr/lib/modules/${KERNEL}"
[[ -d "${MODDIR}" ]] || die "kernel ${KERNEL} from the builder stage is not in this image"
[[ "$(modinfo -k "${KERNEL}" -F version nvidia)" == "${NVIDIA_VERSION}" ]] ||
    die "this image's nvidia module is not ${NVIDIA_VERSION}: builder and final stage use different bases"

### Replace the stock modules
echo "::group::Install rebuilt NVIDIA modules"
# shellcheck disable=SC2153 # MODULES comes from build-info.env
read -r -a modules <<< "${MODULES}"
for ko in "${modules[@]}"; do
    new="${BUILD}/rootfs${ko}"
    [[ -f "${ko}" ]] || die "stock module ${ko} is missing"
    [[ -f "${new}" ]] || die "rebuilt module ${new} is missing"
    install -m "$(stat -c %a "${ko}")" -o root -g root "${new}" "${ko}"
    cmp "${new}" "${ko}" || die "copy of ${ko} failed"
    log "replaced ${ko} ($(modinfo -F version "${ko}"))"
done
echo "::endgroup::"

### Module dependency data
echo "::group::depmod"
depmod -a "${KERNEL}"
if [[ -f "${MODDIR}/System.map" ]]; then
    # Report any symbol the new modules need that nothing provides.
    depmod -n -e -F "${MODDIR}/System.map" "${KERNEL}" 2> "/tmp/depmod-check.log" > /dev/null || true
    if grep -E '/nvidia[^/]*\.ko.*needs unknown symbol' /tmp/depmod-check.log; then
        die "rebuilt NVIDIA modules need symbols the kernel does not provide"
    fi
fi
echo "::endgroup::"

### Initramfs
# Bazzite's nvidia images load the NVIDIA modules from the initramfs
# (/usr/lib/dracut/dracut.conf.d/99-nvidia.conf). If they are in it, rebuild
# it, or the old unpatched modules would load at boot.
INITRAMFS="${MODDIR}/initramfs.img"
[[ -f "${INITRAMFS}" ]] || die "${INITRAMFS} is missing"

# Paths in the initramfs of any copy of the given stock module (any compression).
initrd_copies() { # <initramfs> <stock module path>
    local name
    name="$(basename "$2")"
    name="${name%%.ko*}"
    lsinitrd "$1" | grep -oE "(usr/)?lib/modules/[^ ]*/${name}\.ko(\.xz|\.zst|\.gz)?$" || true
}

echo "::group::Initramfs"
in_initrd=()
for ko in "${modules[@]}"; do
    [[ -n "$(initrd_copies "${INITRAMFS}" "${ko}")" ]] && in_initrd+=("${ko}")
done
if ((${#in_initrd[@]} > 0)); then
    log "The initramfs contains the stock NVIDIA modules (${#in_initrd[@]}); regenerating it"

    # Same steps and flags as Bazzite's build_files/build-initramfs.sh
    # (ublue-os/bazzite@e191c05455bc): reproducible, no-hostonly, fido2, with
    # build-specific os-release fields kept out of the image.
    OS_RELEASE=/usr/lib/os-release
    TMP_OS_RELEASE="$(mktemp --tmpdir os-release-XXXXXXXXXX)"
    cp "${OS_RELEASE}" "${TMP_OS_RELEASE}"
    sed -Ei -e '/^((OSTREE_)?(IMAGE_)?VERSION|PRETTY_NAME|BUILD_ID|BOOTLOADER_NAME|IMAGE_ID)=/d' "${OS_RELEASE}"
    DRACUT_NO_XATTR=1 /usr/bin/dracut \
        --no-hostonly \
        --kver "${KERNEL}" \
        --reproducible \
        -v \
        --add fido2 \
        -f "${INITRAMFS}"
    cp "${TMP_OS_RELEASE}" "${OS_RELEASE}"
    rm "${TMP_OS_RELEASE}"
    chmod 0600 "${INITRAMFS}"

    # Every module that was in the initramfs must be there again, byte for
    # byte the rebuilt one, and no other copy of it may be left.
    for ko in "${in_initrd[@]}"; do
        mapfile -t copies < <(initrd_copies "${INITRAMFS}" "${ko}")
        [[ "${copies[*]}" == "${ko#/}" ]] ||
            die "initramfs has '${copies[*]:-nothing}' for ${ko}, expected exactly ${ko#/}"
        [[ "$(lsinitrd -f "${ko#/}" "${INITRAMFS}" | sha256sum)" == "$(sha256sum < "${ko}")" ]] ||
            die "initramfs copy of ${ko} is not the rebuilt module"
        log "initramfs has the rebuilt $(basename "${ko}")"
    done
else
    if grep -qs nvidia /usr/lib/dracut/dracut.conf.d/*nvidia*.conf; then
        echo "::warning::dracut is configured for NVIDIA, but the initramfs has none of the stock modules"
    fi
    log "The initramfs has no NVIDIA modules; leaving it as it is"
fi
echo "::endgroup::"

### Record what was built (read by CI and by `cat` on the installed system)
mkdir -p "${INFO_DIR}"
install -m 0644 "${BUILD}/build-info.env" "${INFO_DIR}/build-info.env"
cat "${INFO_DIR}/build-info.env"
