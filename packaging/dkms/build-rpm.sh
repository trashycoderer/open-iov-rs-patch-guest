#!/usr/bin/env bash
# Build an architecture-specific Fedora/RHEL/Rocky/AlmaLinux DKMS .rpm package for vgpu_rs.
# Usage: build-rpm.sh --version <VER> --arch <x86_64|aarch64> --rust-obj <PATH> --out <DIR>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

VER=""
ARCH=""
RUST_OBJ=""
OUT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)  VER="${2:-}"; shift 2 ;;
    --arch)     ARCH="${2:-}"; shift 2 ;;
    --rust-obj) RUST_OBJ="${2:-}"; shift 2 ;;
    --out)      OUT_DIR="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 --version <VER> --arch <x86_64|aarch64> --rust-obj <PATH> --out <DIR>"
      exit 0
      ;;
    *)
      echo "ERROR: unknown option '$1'" >&2
      exit 2
      ;;
  esac
done

[[ -n "${VER}" && -n "${ARCH}" && -n "${RUST_OBJ}" && -n "${OUT_DIR}" ]] || {
  echo "ERROR: --version, --arch, --rust-obj, and --out are required" >&2
  exit 2
}

if [[ ! "${VER}" =~ ^[0-9][0-9A-Za-z.+-]*$ ]]; then
  echo "ERROR: invalid version '${VER}'" >&2
  exit 2
fi

case "${ARCH}" in
  x86_64|aarch64) RPM_ARCH="${ARCH}" ;;
  amd64)          RPM_ARCH="x86_64" ;;
  arm64)          RPM_ARCH="aarch64" ;;
  *)
    echo "ERROR: unsupported arch '${ARCH}' (expected x86_64 or aarch64)" >&2
    exit 2
    ;;
esac

# Split semver pre-release (e.g. 0.8.0-alpha.2 -> Version 0.8.0, Release 0.1.alpha.2)
# so RPM version ordering places pre-releases strictly before 0.8.0-1.
if [[ "${VER}" == *-* ]]; then
  RPM_VER="${VER%%-*}"
  PRE_TAG="${VER#*-}"
  PRE_TAG="${PRE_TAG//-/.}"
  RPM_REL="0.1.${PRE_TAG}"
else
  RPM_VER="${VER}"
  RPM_REL="1"
fi

command -v rpmbuild >/dev/null 2>&1 || {
  echo "ERROR: rpmbuild not found in PATH" >&2
  exit 1
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

TOPDIR="${WORK}/rpmbuild"
mkdir -p "${TOPDIR}"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

STAGED="${WORK}/vgpu_rs-${VER}"
bash "${SCRIPT_DIR}/stage-sources.sh" "${REPO_ROOT}" "${VER}" "${RUST_OBJ}" "${STAGED}"
tar -C "${WORK}" -czf "${TOPDIR}/SOURCES/vgpu_rs-${VER}.tar.gz" "vgpu_rs-${VER}"
cp "${SCRIPT_DIR}/vgpu_rs-dkms.conf" "${TOPDIR}/SOURCES/vgpu_rs-dkms.conf"
cp "${SCRIPT_DIR}/vgpu-rs-dkms.spec" "${TOPDIR}/SPECS/vgpu-rs-dkms.spec"

rpmbuild \
  --define "_topdir ${TOPDIR}" \
  --define "dkms_version ${VER}" \
  --define "rpm_version ${RPM_VER}" \
  --define "rpm_release ${RPM_REL}" \
  --target "${RPM_ARCH}" \
  -bb "${TOPDIR}/SPECS/vgpu-rs-dkms.spec"

mkdir -p "${OUT_DIR}"
RPM_FILE="$(find "${TOPDIR}/RPMS" -type f -name '*.rpm' | head -n 1)"
[[ -n "${RPM_FILE}" && -f "${RPM_FILE}" ]] || {
  echo "ERROR: rpmbuild did not emit an .rpm file" >&2
  exit 1
}
DEST_RPM="${OUT_DIR}/vgpu-rs-dkms-${RPM_VER}-${RPM_REL}.${RPM_ARCH}.rpm"
cp "${RPM_FILE}" "${DEST_RPM}"
echo "Built ${DEST_RPM}"
