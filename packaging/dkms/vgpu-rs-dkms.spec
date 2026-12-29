%global debug_package %{nil}
%global __strip /bin/true
%define _build_id_links none

Name:           vgpu-rs-dkms
Version:        %{rpm_version}
Release:        %{rpm_release}
Summary:        Experimental Verus-verified NVIDIA VFIO-mdev vGPU DKMS driver
License:        MIT and GPL-2.0-only
URL:            https://github.com/luke/open-iov-rs
Source0:        vgpu_rs-%{dkms_version}.tar.gz
Source1:        vgpu_rs-dkms.conf

# Prebuilt vgpu_rs_rust.o_shipped is an architecture-specific kernel relocatable
# object (not a userspace ELF), so disable automatic userspace ELF dependency scanning.
AutoReqProv:    no
Requires:       dkms
Requires:       gcc
Requires:       make
Requires:       kernel-devel

%description
Out-of-tree Linux VFIO-mdev kernel module (vgpu_rs.ko) with a prebuilt
Verus/Kani-verified panic-never Rust isolation core for NVIDIA Turing,
Ampere, Ada Lovelace, Blackwell, and DGX Spark GB10 GPUs.

Installs a modprobe blacklist at /usr/lib/modprobe.d/vgpu_rs-dkms.conf
so the module is only loaded explicitly with bdf=<BDF> hazard_ack=1 boot_gsp=1.

%prep
%setup -q -n vgpu_rs-%{dkms_version}

%build
# Kernel module is compiled on the target host by DKMS during install / kernel upgrades.

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}/usr/src/vgpu_rs-%{dkms_version}
cp -a . %{buildroot}/usr/src/vgpu_rs-%{dkms_version}/
install -D -m 0644 %{SOURCE1} %{buildroot}/usr/lib/modprobe.d/vgpu_rs-dkms.conf
mkdir -p %{buildroot}/usr/sbin
ln -s /usr/src/vgpu_rs-%{dkms_version}/scripts/vgpu-rs-ctl.sh %{buildroot}/usr/sbin/vgpu-rs-ctl

%post
if command -v dkms >/dev/null 2>&1; then
  dkms add -m vgpu_rs -v %{dkms_version} --rpm_safe_upgrade 2>/dev/null || true
  if [ -d "/lib/modules/$(uname -r)/build" ]; then
    dkms build -m vgpu_rs -v %{dkms_version} -k "$(uname -r)"
    dkms install -m vgpu_rs -v %{dkms_version} -k "$(uname -r)" --force
  fi
fi

%preun
if [ "$1" = "0" ] || [ "$1" = "1" ]; then
  if command -v dkms >/dev/null 2>&1; then
    dkms remove -m vgpu_rs -v %{dkms_version} --all --rpm_safe_upgrade 2>/dev/null || true
  fi
fi

%files
%defattr(-,root,root,-)
/usr/src/vgpu_rs-%{dkms_version}
/usr/lib/modprobe.d/vgpu_rs-dkms.conf
/usr/sbin/vgpu-rs-ctl
