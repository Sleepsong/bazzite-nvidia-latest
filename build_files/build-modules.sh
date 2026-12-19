#!/usr/bin/bash
#
# Builder stage: rebuild the NVIDIA open kernel modules that the base image
# ships, for exactly its kernel and driver version, from the same source stock
# Bazzite uses (patches/stock/), plus the fix in patches/fix/.
#
# Writes:
#   /out/rootfs/...          the rebuilt modules, at the same paths and with the
#                            same compression as the stock ones
#   /out/build-info.env      what was built, for the final stage and CI
#
# Nothing else from this stage reaches the final image.
#
set -euo pipefail

CTX=/ctx
OUT=/out
WORK=/var/tmp/nvidia-build

log() { echo "==> $*"; }
die() {
    echo "::error::$*" >&2
    echo "ERROR: $*" >&2
    exit 1
}
group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

rm -rf "${WORK}"
mkdir -p "${WORK}" "${OUT}"
find "${OUT}" -mindepth 1 -delete
mkdir -p "${OUT}/rootfs"
ARCH="$(rpm -E '%_arch')"

# -----------------------------------------------------------------------------
group "Inspect base image"

mapfile -t KDIRS < <(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n')
((${#KDIRS[@]} == 1)) || die "expected exactly one kernel in /usr/lib/modules, found: ${KDIRS[*]:-none}"
KVER="${KDIRS[0]}"
MODDIR="/usr/lib/modules/${KVER}"
log "Kernel: ${KVER}"

# rpm -q --whatprovides takes a capability name, not "name = version", so list
# every kernel core package and keep the one whose provides name this kernel.
KCORE=""
mapfile -t KCANDIDATES < <(rpm -q --whatprovides kernel-core-uname-r \
    --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' 2> /dev/null || true)
for pkg in "${KCANDIDATES[@]}"; do
    provides="$(rpm -q --provides "${pkg}")"
    if grep -Fxq "kernel-core-uname-r = ${KVER}" <<< "${provides}"; then
        [[ -z "${KCORE}" ]] || die "more than one package provides kernel-core-uname-r = ${KVER}: ${KCORE} ${pkg}"
        KCORE="${pkg}"
    fi
done
[[ -n "${KCORE}" ]] ||
    die "no package provides kernel-core-uname-r = ${KVER} (kernel core packages: ${KCANDIDATES[*]:-none})"
log "Kernel package: ${KCORE} (owner of vmlinuz: $(rpm -qf "${MODDIR}/vmlinuz" 2> /dev/null || echo none))"
rpm -qi "${KCORE}"
KREL="$(rpm -q --qf '%{RELEASE}' "${KCORE}")"
KVENDOR="$(rpm -q --qf '%{VENDOR}' "${KCORE}")"

# ublue-os/akmods picks NVIDIA patches by kernel flavor. The OGC kernel's
# Release is "ogc<N>.<build>.fc<NN>"; a Fedora kernel's is "<NNN>.fc<NN>".
if [[ "${KREL}" == ogc* ]]; then
    FLAVOR=ogc
elif [[ "${KVENDOR}" == "Fedora Project" && "${KREL}" =~ ^[0-9]+\.fc[0-9]+$ ]]; then
    FLAVOR=main
else
    die "unrecognized kernel (Release '${KREL}', Vendor '${KVENDOR}'); add support for it before building"
fi
log "Kernel flavor: ${FLAVOR}"

DRV="$(modinfo -k "${KVER}" -F version nvidia)" || die "the base image has no nvidia module for ${KVER}"
log "NVIDIA kernel module version: ${DRV}"

rpm -qi kmod-nvidia
KMOD_VER="$(rpm -q --qf '%{VERSION}' kmod-nvidia)"
KMOD_REL="$(rpm -q --qf '%{RELEASE}' kmod-nvidia)"
[[ "${KMOD_VER}" == "${DRV}" ]] || die "kmod-nvidia is ${KMOD_VER} but the nvidia module says ${DRV}"
NEG_REL="${KMOD_REL%%.*}"
USER_VER="$(rpm -q --qf '%{VERSION}' nvidia-driver)" || die "nvidia-driver is not installed"
[[ "${USER_VER}" == "${DRV}" ]] || die "userspace nvidia-driver ${USER_VER} does not match the module ${DRV}"
log "kmod-nvidia ${KMOD_VER}-${KMOD_REL}, nvidia-driver ${USER_VER}"

# The modules to replace: exactly what the stock kmod-nvidia package ships.
mapfile -t STOCK_KOS < <(rpm -ql kmod-nvidia |
    sed -E 's#^/lib/modules/#/usr/lib/modules/#' |
    grep -E "^${MODDIR}/.+\.ko(\.xz|\.zst|\.gz)?$" | sort -u)
((${#STOCK_KOS[@]} > 0)) || die "kmod-nvidia lists no modules for ${KVER}"
for ko in "${STOCK_KOS[@]}"; do
    [[ -f "${ko}" ]] || die "kmod-nvidia lists ${ko}, but it is missing"
    log "Stock module: ${ko}"
done
endgroup

# -----------------------------------------------------------------------------
group "Select patch sets"

PATCHSET="${CTX}/patches/stock/${DRV}-${NEG_REL}"
[[ -f "${PATCHSET}/series" && -f "${PATCHSET}/source.env" ]] ||
    die "no vendored stock patch set for nvidia-kmod ${DRV}-${NEG_REL} (patches/stock/${DRV}-${NEG_REL}). Bazzite moved to a new driver: see patches/README.md"
# shellcheck source=/dev/null
source "${PATCHSET}/source.env"
[[ "${NVIDIA_TAG}" == "${DRV}" ]] || die "${PATCHSET}/source.env is for ${NVIDIA_TAG}, not ${DRV}"
log "Stock patch set: patches/stock/${DRV}-${NEG_REL} (negativo17 ${NEGATIVO17_EVR}, ublue-os/akmods ${UBLUE_AKMODS_COMMIT})"

# shellcheck source=/dev/null
source "${CTX}/patches/fix/fix.env"
FIX_PATH="${CTX}/patches/fix/${FIX_FILE}"
echo "${FIX_SHA256}  ${FIX_PATH}" | sha256sum -c - || die "sha256 mismatch for ${FIX_FILE}"
endgroup

# -----------------------------------------------------------------------------
group "Install build dependencies (builder stage only, not shipped)"

rpm -qa --qf '%{NEVRA}\n' | LC_ALL=C sort > "${WORK}/rpms-before"
BUILD_DEPS=(gcc gcc-c++ make binutils elfutils-libelf-devel patch git-core xz zstd kmod jq)
dnf5 -y install --setopt=install_weak_deps=False "${BUILD_DEPS[@]}"
endgroup

# -----------------------------------------------------------------------------
group "Kernel headers (kernel-devel)"

KSRC="/usr/src/kernels/${KVER}"

fetch_kernel_devel_main() {
    local ver="${KVER%%-*}" rel="${KVER#*-}"
    rel="${rel%."${ARCH}"}"
    if dnf5 -y install --setopt=install_weak_deps=False "kernel-devel-${KVER}"; then
        return 0
    fi
    log "kernel-devel-${KVER} is not in the enabled repos; trying Fedora Koji"
    curl -fL --retry 3 -o "${WORK}/kernel-devel-${KVER}.rpm" \
        "https://kojipkgs.fedoraproject.org/packages/kernel/${ver}/${rel}/${ARCH}/kernel-devel-${KVER}.rpm"
    dnf5 -y install --setopt=install_weak_deps=False "${WORK}/kernel-devel-${KVER}.rpm"
}

fetch_kernel_devel_ogc() {
    # The OGC kernel's RPMs are published as an OCI artifact, one layer per
    # RPM, tagged <version>-<release without dist>-<dist>.
    local repo=opengamingcollective/kernel-packages-fedora
    local nvr="${KVER%."${ARCH}"}"
    local tag="${nvr%.fc*}-${nvr##*.}"
    local rpmname="kernel-devel-${KVER}.rpm"
    local token manifest digest
    log "Fetching ${rpmname} from ghcr.io/${repo}:${tag}"
    token="$(curl -fsSL --retry 3 "https://ghcr.io/token?scope=repository:${repo}:pull" | jq -r .token)"
    manifest="$(curl -fsSL --retry 3 -H "Authorization: Bearer ${token}" \
        -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
        "https://ghcr.io/v2/${repo}/manifests/${tag}")"
    digest="$(jq -r --arg t "${rpmname}" \
        '.layers[] | select(.annotations["org.opencontainers.image.title"] == $t) | .digest' <<< "${manifest}")"
    [[ "${digest}" == sha256:* ]] || die "${rpmname} not found in ghcr.io/${repo}:${tag}"
    curl -fsSL --retry 3 -H "Authorization: Bearer ${token}" -o "${WORK}/blob" \
        "https://ghcr.io/v2/${repo}/blobs/${digest}"
    echo "${digest#sha256:}  ${WORK}/blob" | sha256sum -c - || die "digest mismatch for ${rpmname}"
    # A layer is either the RPM itself or a tar that wraps it.
    if tar -tf "${WORK}/blob" > /dev/null 2>&1; then
        mkdir -p "${WORK}/blobx"
        tar -xf "${WORK}/blob" -C "${WORK}/blobx"
        find "${WORK}/blobx" -name "${rpmname}" -exec mv {} "${WORK}/${rpmname}" \;
    else
        mv "${WORK}/blob" "${WORK}/${rpmname}"
    fi
    [[ -f "${WORK}/${rpmname}" ]] || die "could not unpack ${rpmname}"
    dnf5 -y install --setopt=install_weak_deps=False "${WORK}/${rpmname}"
}

if [[ -f "${KSRC}/Makefile" ]]; then
    log "Using the kernel-devel already in the base image: $(rpm -qf "${KSRC}" 2> /dev/null || echo unowned)"
else
    log "${KSRC} is missing; fetching kernel-devel for the ${FLAVOR} kernel"
    "fetch_kernel_devel_${FLAVOR}"
fi
[[ -f "${KSRC}/Makefile" && -f "${KSRC}/.config" && -f "${KSRC}/Module.symvers" ]] ||
    die "${KSRC} is incomplete"
log "kernel-devel package: $(rpm -qf "${KSRC}" 2> /dev/null || echo unowned)"

# Prove the headers belong to the exact kernel that ships: same .config and
# same exported symbol CRCs (which modpost bakes into every module).
[[ -f "${MODDIR}/config" ]] || die "${MODDIR}/config is missing; cannot verify kernel-devel"
cmp "${MODDIR}/config" "${KSRC}/.config" || die "kernel-devel .config differs from the shipped kernel's"
SYMVERS="$(compgen -G "${MODDIR}/symvers*" | head -n1 || true)"
[[ -n "${SYMVERS}" ]] || die "${MODDIR}/symvers* is missing; cannot verify kernel-devel"
case "${SYMVERS}" in
    *.xz) xz -dc "${SYMVERS}" ;;
    *.gz) gzip -dc "${SYMVERS}" ;;
    *.zst) zstd -qdc "${SYMVERS}" ;;
    *) cat "${SYMVERS}" ;;
esac | LC_ALL=C sort > "${WORK}/symvers.shipped"
LC_ALL=C sort "${KSRC}/Module.symvers" > "${WORK}/symvers.devel"
cmp "${WORK}/symvers.shipped" "${WORK}/symvers.devel" ||
    die "kernel-devel Module.symvers differs from the shipped kernel's ${SYMVERS##*/}"
log "kernel-devel matches the shipped kernel (.config and $(wc -l < "${WORK}/symvers.devel") symbol CRCs)"
log "Kernel was built with: $(grep -E '^CONFIG_CC_VERSION_TEXT=' "${KSRC}/.config" | cut -d= -f2-)"
log "Compiler here:         $(gcc --version | head -n1)"
endgroup

group "Packages installed in the builder stage"
rpm -qa --qf '%{NEVRA}\n' | LC_ALL=C sort > "${WORK}/rpms-after"
comm -13 "${WORK}/rpms-before" "${WORK}/rpms-after" | sed 's/^/    + /'
comm -23 "${WORK}/rpms-before" "${WORK}/rpms-after" | sed 's/^/    - /'
endgroup

# -----------------------------------------------------------------------------
group "Fetch NVIDIA source ${DRV}"

SRC="${WORK}/open-gpu-kernel-modules"
git clone -q --depth 1 --branch "${DRV}" https://github.com/NVIDIA/open-gpu-kernel-modules "${SRC}" ||
    die "tag ${DRV} not found in NVIDIA/open-gpu-kernel-modules"
GOT="$(git -C "${SRC}" rev-parse HEAD)"
[[ "${GOT}" == "${NVIDIA_TAG_COMMIT}" ]] ||
    die "tag ${DRV} points to ${GOT}, expected ${NVIDIA_TAG_COMMIT} (patches/stock/${DRV}-${NEG_REL}/source.env)"
log "Tag ${DRV} -> ${GOT}"
endgroup

# -----------------------------------------------------------------------------
group "Apply stock patch set (${FLAVOR} kernel)"

while read -r pflavor mode sha file; do
    [[ -z "${pflavor}" || "${pflavor}" == \#* ]] && continue
    if [[ "${pflavor}" != any && "${pflavor}" != "${FLAVOR}" ]]; then
        log "skip ${file} (only for ${pflavor} kernels)"
        continue
    fi
    echo "${sha}  ${PATCHSET}/${file}" | sha256sum -c --quiet - || die "sha256 mismatch for ${file}"
    log "apply ${file} (${mode})"
    case "${mode}" in
        ublue) patch -d "${SRC}" -p1 -F0 < "${PATCHSET}/${file}" ;;
        rpm) patch -d "${SRC}" -p1 --fuzz=0 --no-backup-if-mismatch -f < "${PATCHSET}/${file}" ;;
        *) die "unknown mode '${mode}' in series" ;;
    esac
done < "${PATCHSET}/series"
endgroup

# -----------------------------------------------------------------------------
group "Apply the fix: ${FIX_NAME}"

if git -C "${SRC}" apply --check "${FIX_PATH}"; then
    git -C "${SRC}" apply "${FIX_PATH}"
    FIX_STATUS=applied
    log "FIX APPLIED: ${FIX_NAME} (${FIX_COMMIT})"
elif git -C "${SRC}" apply -R --check "${FIX_PATH}"; then
    FIX_STATUS=already-present
    echo "::warning::${FIX_NAME} is already in NVIDIA ${DRV}. This image is no longer needed: see 'Exit plan' in README.md"
    log "FIX SKIPPED: already present in ${DRV}. This image is no longer needed."
else
    die "${FIX_NAME} neither applies to ${DRV} nor is already present. Refresh patches/fix/ before building."
fi
git -C "${SRC}" diff --stat
endgroup

# -----------------------------------------------------------------------------
group "Build modules for ${KVER}"

make -C "${SRC}" -j"$(nproc)" modules SYSSRC="${KSRC}" KERNEL_UNAME="${KVER}" 2>&1 |
    tee "${WORK}/make.log"
if grep -E 'modpost: .*undefined!' "${WORK}/make.log"; then
    die "modpost reported undefined symbols"
fi
endgroup

# -----------------------------------------------------------------------------
group "Package and check modules"

STOCK_VERMAGIC="$(modinfo -F vermagic "${STOCK_KOS[0]}")"
[[ "${STOCK_VERMAGIC}" == "${KVER} "* ]] || die "unexpected stock vermagic: ${STOCK_VERMAGIC}"
# Uncompressed size of a module without an appended signature: the stock
# modules carry ublue's signature (struct module_signature, whose last 4 bytes
# are the big-endian signature length, then a 28-byte magic string).
payload_size() {
    local tmp="${WORK}/payload.ko" size sig_len
    case "$1" in
        *.xz) xz -dc "$1" > "${tmp}" ;;
        *.zst) zstd -qdc "$1" > "${tmp}" ;;
        *.gz) gzip -dc "$1" > "${tmp}" ;;
        *) cp "$1" "${tmp}" ;;
    esac
    size="$(stat -c %s "${tmp}")"
    if tail -c 28 "${tmp}" | cmp -s - <(printf '~Module signature appended~\n'); then
        sig_len="$(tail -c 32 "${tmp}" | head -c 4 | od -An -tu4 --endian=big | tr -d ' ')"
        size=$((size - 28 - 12 - sig_len))
    fi
    rm -f "${tmp}"
    echo "${size}"
}

MODULES=()
for stock in "${STOCK_KOS[@]}"; do
    base="$(basename "${stock}")"
    name="${base%%.ko*}"
    ext="${base#"${name}".ko}"
    [[ -f "${SRC}/kernel-open/${name}.ko" ]] || die "no rebuilt module for stock ${base}"
    # Stock kmod-nvidia installs the modules executable, so rpmbuild's
    # brp-strip runs "strip -g" on them. Do the same: debug info would make
    # each module several times larger, and the initramfs with it.
    built="${WORK}/stripped/${name}.ko"
    mkdir -p "${WORK}/stripped"
    cp "${SRC}/kernel-open/${name}.ko" "${built}"
    strip --strip-debug "${built}"
    dest="${OUT}/rootfs${stock}"
    mkdir -p "$(dirname "${dest}")"
    case "${ext}" in
        # As ublue-os/akmods compresses after signing ("xz -C crc32", default
        # preset). -T1 keeps the output independent of the runner's CPU count.
        .xz) xz --check=crc32 -T1 -c "${built}" > "${dest}" ;;
        .zst) zstd -q -T0 -c "${built}" > "${dest}" ;;
        .gz) gzip -9 -n -c "${built}" > "${dest}" ;;
        "") cp "${built}" "${dest}" ;;
        *) die "unexpected module suffix on ${base}" ;;
    esac

    # CI checks: right driver version, built for exactly this kernel.
    version="$(modinfo -F version "${dest}")"
    vermagic="$(modinfo -F vermagic "${dest}")"
    [[ "${version}" == "${DRV}" ]] || die "${base}: version ${version}, expected ${DRV}"
    [[ "${vermagic}" == "${KVER} "* ]] || die "${base}: vermagic '${vermagic}' does not start with ${KVER}"
    [[ "${vermagic}" == "${STOCK_VERMAGIC}" ]] ||
        die "${base}: vermagic '${vermagic}' differs from stock '${STOCK_VERMAGIC}'"
    signer="$(modinfo -F signer "${dest}" || true)"
    stock_payload="$(payload_size "${stock}")"
    payload="$(payload_size "${dest}")"
    log "${base}: version ${version}; vermagic ${vermagic}; signer ${signer:-none (Secure Boot is off on the target)}"
    log "${base}: $(stat -c %s "${stock}") -> $(stat -c %s "${dest}") bytes on disk; ${stock_payload} -> ${payload} bytes uncompressed, without signature"
    # The fix changes a few lines, so the module should stay close to stock.
    if ((payload * 4 > stock_payload * 5 || payload * 5 < stock_payload * 4)); then
        echo "::warning::${base} is ${payload} bytes uncompressed; stock is ${stock_payload}. Check how it was built and stripped."
    fi
    MODULES+=("${stock}")
done

if [[ "${FIX_STATUS}" == applied ]]; then
    grep -q 'bDevMemoryTableNodeInserted' "${SRC}/src/nvidia/src/kernel/rmapi/mapping_list.c" ||
        die "fix reported applied, but mapping_list.c does not contain it"
fi

cat > "${OUT}/build-info.env" << EOF
KERNEL=${KVER}
KERNEL_PACKAGE=${KCORE}
KERNEL_FLAVOR=${FLAVOR}
NVIDIA_VERSION=${DRV}
STOCK_KMOD=kmod-nvidia-${KMOD_VER}-${KMOD_REL}
STOCK_PATCHSET=patches/stock/${DRV}-${NEG_REL}
NVIDIA_TAG_COMMIT=${NVIDIA_TAG_COMMIT}
NEGATIVO17_SPEC_COMMIT=${NEGATIVO17_SPEC_COMMIT}
UBLUE_AKMODS_COMMIT=${UBLUE_AKMODS_COMMIT}
FIX="${FIX_NAME}"
FIX_COMMIT=${FIX_COMMIT}
FIX_STATUS=${FIX_STATUS}
MODULES="${MODULES[*]}"
EOF
cat "${OUT}/build-info.env"
endgroup

rm -rf "${WORK}"
