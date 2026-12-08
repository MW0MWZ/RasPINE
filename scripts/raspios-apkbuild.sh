#!/bin/bash
# scripts/raspios-apkbuild.sh
# Create APKBUILD files for Raspberry Pi OS packages

set -e

echo "::group::Creating APKBUILD files"

OUTPUT_DIR="raspios-apk-staging"
APKBUILD_DIR="${OUTPUT_DIR}/apkbuilds"
mkdir -p "$APKBUILD_DIR"

# Use kernel version for ALL packages
if [ -n "$KERNEL_VERSION" ]; then
  # Extract just the numeric version part (e.g., 6.12.34 from 6.12.34+rpt)
  PKG_VERSION=$(echo "$KERNEL_VERSION" | sed 's/+.*//' | sed 's/-.*//')
  FULL_VERSION="$KERNEL_VERSION"
else
  echo "ERROR: KERNEL_VERSION not set!"
  exit 1
fi

echo "Kernel version: $KERNEL_VERSION"
echo "Package version (Alpine-compatible): $PKG_VERSION"

# Function to determine release number by checking existing packages
get_release_number() {
  local package_name=$1
  local package_version=$2
  local release_num=0
  
  echo "  Checking for existing ${package_name}-${package_version} packages..." >&2
  
  # Check if we're in GitHub Actions and can check gh-pages
  if [ -n "$GITHUB_ACTIONS" ] && [ -n "$GITHUB_REPOSITORY" ]; then
    
    # Download and check the APKINDEX from the live repository
    APKINDEX_URL="https://raspine.pistar.uk/v${ALPINE_VERSION}/community/${ARCH}/APKINDEX.tar.gz"
    echo "  Checking live repository at: $APKINDEX_URL" >&2
    
    if wget -q -O /tmp/apkindex_check.tar.gz "$APKINDEX_URL" 2>/dev/null; then
      # Extract and look for our package
      if tar -xzOf /tmp/apkindex_check.tar.gz APKINDEX 2>/dev/null | grep -q "^P:${package_name}$"; then
        # Find all versions of this package
        EXISTING_VERSIONS=$(tar -xzOf /tmp/apkindex_check.tar.gz APKINDEX 2>/dev/null | \
          awk "/^P:${package_name}$/ { found=1; next } /^V:/ && found { print \$0; found=0 }" | \
          sed 's/^V://')
        
        echo "  Found existing versions: $EXISTING_VERSIONS" >&2
        
        # Check if our exact version exists and get highest release number
        for existing in $EXISTING_VERSIONS; do
          if echo "$existing" | grep -q "^${package_version}-r"; then
            existing_release=$(echo "$existing" | sed "s/^${package_version}-r//" | cut -d. -f1)
            if [ "$existing_release" -ge "$release_num" ]; then
              release_num=$((existing_release + 1))
              echo "  Found ${package_name}-${package_version}-r${existing_release}, will use r${release_num}" >&2
            fi
          fi
        done
      fi
      rm -f /tmp/apkindex_check.tar.gz
    else
      echo "  Could not fetch APKINDEX from live repository (may not exist yet)" >&2
    fi
  fi
  
  # Also check what we've already built in this run
  REPO_DIR="repo/v${ALPINE_VERSION}/community/${ARCH}"
  if [ -d "$REPO_DIR" ]; then
    for PKG_FILE in "$REPO_DIR/${package_name}-${package_version}-r"*.apk; do
      [ -f "$PKG_FILE" ] || continue
      CURRENT_RELEASE=$(basename "$PKG_FILE" | sed -n "s/.*-r\([0-9]*\)\.apk/\1/p")
      if [ -n "$CURRENT_RELEASE" ] && [ "$CURRENT_RELEASE" -ge "$release_num" ]; then
        release_num=$((CURRENT_RELEASE + 1))
        echo "  Found ${package_name}-${package_version}-r${CURRENT_RELEASE} in current build, will use r${release_num}" >&2
      fi
    done
  fi
  
  echo "  Final release number: r${release_num}" >&2
  echo "$release_num"
}

# Build firmware package first if it exists
# Shell function shared by the kernel and firmware install scripts: the
# firmware's os_prefix for the running system. With os_prefix set (e.g.
# "slotA/"), the firmware loads kernels, device trees, overlays and
# cmdline.txt from under that prefix, so the install scripts must put them
# there. After a tryboot boot (Pi 4/5) the firmware read tryboot.txt rather
# than config.txt. Prints nothing when os_prefix is unset, in which case
# files go to the root of the boot partition as before.
OS_PREFIX_HELPER=$(cat << 'OS_PREFIX'
boot_os_prefix() {
	fw=/boot/firmware
	cfg="$fw/config.txt"
	# chosen/bootloader/tryboot is a big-endian u32, 1 after a tryboot boot
	if [ -f "$fw/tryboot.txt" ] && \
	   [ "$(od -An -tx1 /proc/device-tree/chosen/bootloader/tryboot 2>/dev/null | tr -d ' \n')" = "00000001" ]; then
		cfg="$fw/tryboot.txt"
	fi
	prefix=$(sed -n 's/^[[:space:]]*os_prefix[[:space:]]*=[[:space:]]*//p' "$cfg" 2>/dev/null | \
		tail -1 | tr -d '\r' | sed 's/[[:space:]]*$//')
	# Only relative prefixes inside the boot partition
	case "$prefix" in
		/*|*..*) prefix="" ;;
	esac
	echo "$prefix"
}
OS_PREFIX
)

# Shell function for the kernel packages' scripts: removes what is left of
# kernels of this variant that apk has taken away. The packages ship their
# module indexes (see package()), but packages built before that did not:
# their indexes were made on the device and belong to no package, so when
# such a kernel is upgraded its /usr/lib/modules/<version> directory stays
# behind holding just them, and busybox's apk trigger fails on it
# ("depmod: can't open 'modules.builtin'", once per kernel). A directory
# holding nothing but those index files (the same names kmod's own apk
# trigger removes) has them removed, and then goes; one holding anything
# else (a module built on the device) is left exactly as it is. apk runs
# post-upgrade after it has removed the old version's files and before the
# triggers, so the trigger then finds no directory. Never fails: tidying an
# old kernel must not stop the new one from being set up.
STALE_MODULES_HELPER=$(cat << 'STALE_MODULES'
remove_stale_modules() {
	variant="$1" keep="$2"
	indexes="modules.alias modules.alias.bin modules.builtin.alias.bin modules.builtin.bin modules.dep modules.dep.bin modules.devname modules.softdep modules.symbols modules.symbols.bin modules.weakdep"
	for moddir in /usr/lib/modules/*-rpi-"$variant" /lib/modules/*-rpi-"$variant"; do
		[ -d "$moddir" ] && [ ! -L "$moddir" ] || continue
		[ "${moddir##*/}" != "$keep" ] || continue
		only_indexes=yes
		for path in "$moddir"/* "$moddir"/.[!.]* "$moddir"/..?*; do
			[ -e "$path" ] || [ -L "$path" ] || continue
			case " $indexes " in
				*" ${path##*/} "*) ;;
				*) only_indexes=no ;;
			esac
		done
		[ "$only_indexes" = yes ] || continue
		for f in $indexes; do
			rm -f "$moddir/$f"
		done
		rmdir "$moddir" 2>/dev/null && \
			echo "Removed the module indexes left from kernel ${moddir##*/}"
	done
	return 0
}
STALE_MODULES
)

if [ -f "${OUTPUT_DIR}/raspios-firmware.tar.gz" ]; then
  # Use kernel version for firmware too
  FIRMWARE_VERSION="$PKG_VERSION"
  
  # Get release number for firmware package
  PKG_RELEASE=$(get_release_number "raspios-firmware" "$FIRMWARE_VERSION")
  
  echo "Creating APKBUILD for raspios-firmware (version ${FIRMWARE_VERSION}-r${PKG_RELEASE})"
  
  # Create package directory
  PKG_DIR="${APKBUILD_DIR}/raspios-firmware"
  mkdir -p "$PKG_DIR"
  
  # Copy the source tarball
  cp "${OUTPUT_DIR}/raspios-firmware.tar.gz" "$PKG_DIR/"
  
  # Check if we have config files to include
  CONFIG_FILES=""
  if [ -f "packages/raspios-firmware/config.txt" ]; then
    echo "  Including config.txt"
    cp "packages/raspios-firmware/config.txt" "$PKG_DIR/"
    CONFIG_FILES="${CONFIG_FILES} config.txt"
  fi
  
  if [ -f "packages/raspios-firmware/cmdline.txt" ]; then
    echo "  Including cmdline.txt"
    cp "packages/raspios-firmware/cmdline.txt" "$PKG_DIR/"
    CONFIG_FILES="${CONFIG_FILES} cmdline.txt"
  fi

  # config.txt/cmdline.txt are per-device boot config and must not be owned
  # by the package — apk overwrites or (when ownership is dropped) removes
  # owned files on upgrade, wiping a downstream/user boot config. They are
  # shipped as defaults under /usr/share and materialised into /boot/firmware
  # by install scriptlets that never clobber an existing config:
  #   - pre-upgrade copies any live /boot/firmware config aside BEFORE apk's
  #     commit removes the previously-owned copies (the one-time transition
  #     where an older package still owned these paths);
  #   - post-install/post-upgrade (identical) restore that preserved copy if
  #     present, else seed the shipped default, else leave the file untouched.

  FIRMWARE_INSTALL_LINE=""
  if [ -n "$CONFIG_FILES" ]; then
    FIRMWARE_INSTALL_LINE='install="raspios-firmware.pre-upgrade raspios-firmware.post-install raspios-firmware.post-upgrade"'

    cat > "${PKG_DIR}/raspios-firmware.pre-upgrade" << 'FW_PREUP'
#!/bin/sh
# Preserve the live boot config before apk's commit removes any copies that
# a previous package version owned. pre-upgrade runs before that commit, so
# the real /boot/firmware files are still present here.
set -e

PRESERVE_DIR="/var/lib/raspios-firmware/preserve"
FW_DIR="/boot/firmware"

for name in config.txt cmdline.txt; do
	if [ -f "${FW_DIR}/${name}" ]; then
		mkdir -p "${PRESERVE_DIR}"
		cp "${FW_DIR}/${name}" "${PRESERVE_DIR}/${name}"
	fi
done

exit 0
FW_PREUP

    cat > "${PKG_DIR}/raspios-firmware.post-install" << 'FW_POST'
#!/bin/sh
# Materialise the boot config without ever clobbering an existing one:
# restore a preserved copy (transition upgrade), else seed the shipped
# default (fresh install), else leave the existing file untouched.
set -e

DEFAULT_DIR="/usr/share/raspios-firmware"
PRESERVE_DIR="/var/lib/raspios-firmware/preserve"
FW_DIR="/boot/firmware"

materialise() {
	name="$1"
	if [ ! -e "${FW_DIR}/${name}" ]; then
		mkdir -p "${FW_DIR}"
		if [ -f "${PRESERVE_DIR}/${name}" ]; then
			cp "${PRESERVE_DIR}/${name}" "${FW_DIR}/${name}"
			echo "raspios-firmware: restored existing ${name}"
		elif [ -f "${DEFAULT_DIR}/${name}" ]; then
			cp "${DEFAULT_DIR}/${name}" "${FW_DIR}/${name}"
			echo "raspios-firmware: installed default ${name}"
		fi
	fi
	rm -f "${PRESERVE_DIR}/${name}"
	# Convenience symlink /boot/<name> -> firmware/<name> (rootfs side).
	if [ -e "${FW_DIR}/${name}" ] && [ ! -e "/boot/${name}" ] && [ ! -L "/boot/${name}" ]; then
		ln -sf "firmware/${name}" "/boot/${name}"
	fi
}

materialise config.txt
materialise cmdline.txt

rmdir "${PRESERVE_DIR}" 2>/dev/null || true

# With os_prefix set, the firmware reads device trees and overlays from
# under the prefix; apk installs them at the root, so copy them across.
# The overlays directory is swapped in with a rename.
PREFIX=$(boot_os_prefix)
if [ -n "$PREFIX" ]; then
	dest="${FW_DIR}/${PREFIX}"
	mkdir -p "$(dirname "${dest}x")"
	for dtb in "${FW_DIR}"/*.dtb; do
		[ -f "$dtb" ] && cp -f "$dtb" "${dest}${dtb##*/}"
	done
	if [ -d "${FW_DIR}/overlays" ]; then
		rm -rf "${dest}overlays.new" "${dest}overlays.old"
		cp -a "${FW_DIR}/overlays" "${dest}overlays.new"
		[ -d "${dest}overlays" ] && mv "${dest}overlays" "${dest}overlays.old"
		mv "${dest}overlays.new" "${dest}overlays"
		rm -rf "${dest}overlays.old"
	fi
	sync
	echo "raspios-firmware: installed device trees and overlays under ${PREFIX}"
fi

exit 0
FW_POST

    # Insert the os_prefix helper after the shebang/comment header
    awk -v helper="$OS_PREFIX_HELPER" 'NR == 1 { print; print ""; print helper; next } { print }' \
      "${PKG_DIR}/raspios-firmware.post-install" > "${PKG_DIR}/raspios-firmware.post-install.tmp"
    mv "${PKG_DIR}/raspios-firmware.post-install.tmp" "${PKG_DIR}/raspios-firmware.post-install"

    cp "${PKG_DIR}/raspios-firmware.post-install" \
       "${PKG_DIR}/raspios-firmware.post-upgrade"
    chmod +x "${PKG_DIR}/raspios-firmware.pre-upgrade" \
             "${PKG_DIR}/raspios-firmware.post-install" \
             "${PKG_DIR}/raspios-firmware.post-upgrade"
  fi

  # Create APKBUILD - NO DEPENDENCIES
  cat > "${PKG_DIR}/APKBUILD" << 'APKBUILD_HEADER'
# Maintainer: Andy Taylor <andy@mw0mwz.co.uk>
# Auto-generated by RasPINE build system
APKBUILD_HEADER
  
  cat >> "${PKG_DIR}/APKBUILD" << EOF
pkgname=raspios-firmware
pkgver=${FIRMWARE_VERSION}
pkgrel=${PKG_RELEASE}
pkgdesc="Raspberry Pi firmware and boot files from Raspberry Pi OS ${FULL_VERSION}"
url="https://www.raspberrypi.org/"
arch="${ARCH}"
license="custom"
depends=""
provides="raspberry-pi-firmware"
replaces="raspberry-pi-firmware"
makedepends=""
subpackages=""
source="raspios-firmware.tar.gz${CONFIG_FILES}"
${FIRMWARE_INSTALL_LINE}
options="!check !strip !tracedeps !fhs"

unpack() {
	cd "\$srcdir"
	tar -xzf raspios-firmware.tar.gz
}

build() {
	# Nothing to build, just repackaging
	return 0
}

package() {
	cd "\$srcdir"
	
	# Ensure pkgdir exists
	mkdir -p "\$pkgdir"
	
	# Copy all files from the extracted directory to pkgdir
	if [ -d "raspios-firmware" ]; then
		cd "raspios-firmware"
		# Copy directory structure  
		find . -type d -exec mkdir -p "\$pkgdir/{}" \;
		# Copy files
		find . -type f -exec cp -a {} "\$pkgdir/{}" \;
		# Copy symlinks
		find . -type l -exec cp -a {} "\$pkgdir/{}" \;
		cd "\$srcdir"
	fi
	
	# config.txt / cmdline.txt must NOT be owned by the package — apk would
	# overwrite a downstream/user boot config on every upgrade. Drop any
	# copies carried in the firmware tarball, and ship our defaults under
	# /usr/share for the install scriptlets to place only when missing.
	rm -f "\$pkgdir/boot/firmware/config.txt" "\$pkgdir/boot/firmware/cmdline.txt"
	rm -f "\$pkgdir/boot/config.txt" "\$pkgdir/boot/cmdline.txt"

	if [ -f "\$srcdir/config.txt" ]; then
		install -Dm644 "\$srcdir/config.txt" "\$pkgdir/usr/share/raspios-firmware/config.txt"
	fi

	if [ -f "\$srcdir/cmdline.txt" ]; then
		install -Dm644 "\$srcdir/cmdline.txt" "\$pkgdir/usr/share/raspios-firmware/cmdline.txt"
	fi
	
	# Ensure at least an empty package is created
	mkdir -p "\$pkgdir/usr/share/doc/raspios-firmware"
	cat > "\$pkgdir/usr/share/doc/raspios-firmware/README" << README
Raspberry Pi firmware from Raspberry Pi OS
Kernel Version: ${FULL_VERSION}
Package Version: ${FIRMWARE_VERSION}-r${PKG_RELEASE}
Build Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')
README
}
EOF
  
  # Generate checksums
  cd "$PKG_DIR"
  
  # Generate checksum for the tarball
  CHECKSUM_TAR=$(sha512sum raspios-firmware.tar.gz | cut -d' ' -f1)
  
  # Generate checksums for config files if they exist
  CHECKSUMS="${CHECKSUM_TAR}  raspios-firmware.tar.gz"
  
  if [ -f "config.txt" ]; then
    CHECKSUM_CONFIG=$(sha512sum config.txt | cut -d' ' -f1)
    CHECKSUMS="${CHECKSUMS}
${CHECKSUM_CONFIG}  config.txt"
  fi
  
  if [ -f "cmdline.txt" ]; then
    CHECKSUM_CMDLINE=$(sha512sum cmdline.txt | cut -d' ' -f1)
    CHECKSUMS="${CHECKSUMS}
${CHECKSUM_CMDLINE}  cmdline.txt"
  fi
  
  # Add checksums to APKBUILD
  echo "" >> APKBUILD
  echo "sha512sums=\"${CHECKSUMS}\"" >> APKBUILD
  
  cd - > /dev/null
  
  echo "Created APKBUILD for raspios-firmware (version ${FIRMWARE_VERSION}-r${PKG_RELEASE})"
fi

# Create APKBUILD for each kernel variant
for variant in $VARIANTS; do
  if [ -f "${OUTPUT_DIR}/raspios-kernel-${variant}.tar.gz" ]; then
    
    # Get release number for this kernel variant
    PKG_RELEASE=$(get_release_number "raspios-kernel-${variant}" "$PKG_VERSION")
    
    echo "Creating APKBUILD for raspios-kernel-${variant} (version ${PKG_VERSION}-r${PKG_RELEASE})"
    
    # Create a proper package directory structure
    PKG_DIR="${APKBUILD_DIR}/raspios-kernel-${variant}"
    mkdir -p "$PKG_DIR"
    
    # Copy the source tarball
    cp "${OUTPUT_DIR}/raspios-kernel-${variant}.tar.gz" "$PKG_DIR/"
    
    # Determine the kernel filename suffix based on variant
    case "$variant" in
      v6)
        KERNEL_SUFFIX=""
        INITRAMFS_SUFFIX=""
        ;;
      v7)
        KERNEL_SUFFIX="7"
        INITRAMFS_SUFFIX="7"
        ;;
      v7l)
        KERNEL_SUFFIX="7l"
        INITRAMFS_SUFFIX="7l"
        ;;
      v8)
        KERNEL_SUFFIX="8"
        INITRAMFS_SUFFIX="8"
        ;;
      2712)
        KERNEL_SUFFIX="_2712"
        INITRAMFS_SUFFIX="_2712"
        ;;
      *)
        KERNEL_SUFFIX=""
        INITRAMFS_SUFFIX=""
        ;;
    esac
    
    # Create post-install script
    cat > "${PKG_DIR}/raspios-kernel-${variant}.post-install" << 'POST_INSTALL_HEADER'
#!/bin/sh
set -e

POST_INSTALL_HEADER
    printf '%s\n\n' "$OS_PREFIX_HELPER" >> "${PKG_DIR}/raspios-kernel-${variant}.post-install"
    printf '%s\n\n' "$STALE_MODULES_HELPER" >> "${PKG_DIR}/raspios-kernel-${variant}.post-install"

    cat >> "${PKG_DIR}/raspios-kernel-${variant}.post-install" << POST_INSTALL_BODY
KERNEL_BASE="${FULL_VERSION}"
KERNEL_VARIANT="${variant}"

# Find the exact kernel version from the modules directory
if [ -d /lib/modules ]; then
    for moddir in /lib/modules/*; do
        if [ -d "\$moddir" ]; then
            dirname=\$(basename "\$moddir")
            if echo "\$dirname" | grep -q "^\${KERNEL_BASE}.*-rpi-\${KERNEL_VARIANT}"; then
                KERNEL_VERSION="\$dirname"
                echo "Found kernel modules for version: \${KERNEL_VERSION}"
                break
            fi
        fi
    done
fi
if [ -z "\${KERNEL_VERSION}" ]; then
    KERNEL_VERSION="\${KERNEL_BASE}-rpi-\${KERNEL_VARIANT}"
fi

# Run depmod if kmod is available
if [ -x /sbin/depmod ] && [ -d "/lib/modules/\${KERNEL_VERSION}" ]; then
    depmod -a "\${KERNEL_VERSION}" 2>/dev/null || true
fi

# Copy kernel image to boot partition, under the firmware's os_prefix
# when one is set
echo "Configuring Raspberry Pi kernel ${variant} version \${KERNEL_VERSION}..."
KERNEL_IMG="/boot/firmware/\$(boot_os_prefix)kernel${KERNEL_SUFFIX}.img"
mkdir -p "\$(dirname "\${KERNEL_IMG}")"
if [ -f "/boot/vmlinuz-\${KERNEL_VERSION}" ]; then
    cp -f "/boot/vmlinuz-\${KERNEL_VERSION}" "\${KERNEL_IMG}"
elif [ -f "/boot/vmlinuz-\${KERNEL_BASE}-rpi-${variant}" ]; then
    cp -f "/boot/vmlinuz-\${KERNEL_BASE}-rpi-${variant}" "\${KERNEL_IMG}"
elif [ -f "/boot/vmlinuz-\${KERNEL_BASE}" ]; then
    cp -f "/boot/vmlinuz-\${KERNEL_BASE}" "\${KERNEL_IMG}"
elif [ -f "/boot/vmlinuz" ]; then
    cp -f "/boot/vmlinuz" "\${KERNEL_IMG}"
fi
echo "Installed \${KERNEL_IMG}"
echo "Raspberry Pi kernel ${variant} configured."

# What is left of the kernel this one replaced (see remove_stale_modules)
remove_stale_modules "${variant}" "\${KERNEL_VERSION}" || true

# Kernel --force-overwrite clobbers regulatory.db from wireless-regdb.
# Reinstall it so WiFi doesn't fall back to passive-only scanning.
apk fix wireless-regdb 2>/dev/null || true
POST_INSTALL_BODY

    chmod +x "${PKG_DIR}/raspios-kernel-${variant}.post-install"

    # Create post-upgrade script — must be identical to post-install.
    # apk runs post-install only on fresh install and post-upgrade only on
    # upgrade, so the upgrade path needs the same work: copy the new kernel
    # image to /boot/firmware/kernelN.img and re-run depmod. Without this,
    # `apk upgrade` refreshes the modules and firmware but leaves the old
    # kernel image booting against deleted modules (no display, no WiFi).
    cp "${PKG_DIR}/raspios-kernel-${variant}.post-install" \
       "${PKG_DIR}/raspios-kernel-${variant}.post-upgrade"
    chmod +x "${PKG_DIR}/raspios-kernel-${variant}.post-upgrade"
    
    # Create the APKBUILD - ONLY DEPENDS ON MKINITFS
    cat > "${PKG_DIR}/APKBUILD" << 'APKBUILD_HEADER'
# Maintainer: Andy Taylor <andy@mw0mwz.co.uk>
# Auto-generated by RasPINE build system
APKBUILD_HEADER
    
    cat >> "${PKG_DIR}/APKBUILD" << EOF
pkgname=raspios-kernel-${variant}
pkgver=${PKG_VERSION}
pkgrel=${PKG_RELEASE}
pkgdesc="Raspberry Pi OS kernel ${FULL_VERSION} for RPi ${variant}"
url="https://www.raspberrypi.org/"
arch="${ARCH}"
license="GPL-2.0"
depends=""
provides="linux-kernel"
makedepends="kmod"
subpackages=""
source="raspios-kernel-${variant}.tar.gz"
install="\$pkgname.post-install \$pkgname.post-upgrade"
options="!check !strip !tracedeps !fhs"

unpack() {
	cd "\$srcdir"
	tar -xzf raspios-kernel-${variant}.tar.gz
}

build() {
	# Nothing to build, just repackaging
	return 0
}

package() {
	cd "\$srcdir"
	
	# Ensure pkgdir exists
	mkdir -p "\$pkgdir"
	
	# Copy all files from the extracted directory to pkgdir
	if [ -d "raspios-kernel-${variant}" ]; then
		cd "raspios-kernel-${variant}"
		# Copy directory structure
		find . -type d -exec mkdir -p "\$pkgdir/{}" \;
		# Copy files
		find . -type f -exec cp -a {} "\$pkgdir/{}" \;
		# Copy symlinks - but skip circular ones
		find . -type l | while read link; do
			target=\$(readlink "\$link")
			linkname=\$(basename "\$link")
			# Skip circular symlinks
			if [ "\$target" != "." ] && [ "\$target" != "\$linkname" ] && [ "\$linkname" != "boot" ]; then
				cp -a "\$link" "\$pkgdir/\$link"
			fi
		done
	fi
	
	# The module indexes (modules.dep, modules.alias, ...) are made here, so
	# they ship in the package: apk owns them, and removes them with the
	# kernel's modules when the kernel is upgraded or removed. Made on the
	# device instead, they belonged to no package, so each kernel upgrade
	# left the old /usr/lib/modules/<version> directory behind, holding just
	# them, and busybox's apk trigger failed on it ("depmod: can't open
	# 'modules.builtin'"). kmod's depmod writes every index file busybox's
	# or kmod's depmod would write on the device.
	found=0
	for moddir in "\$pkgdir"/usr/lib/modules/*; do
		[ -d "\$moddir/kernel" ] || continue
		kver=\${moddir##*/}
		depmod -b "\$pkgdir" -m /usr/lib/modules "\$kver"
		for f in modules.dep modules.alias modules.symbols modules.dep.bin; do
			[ -s "\$moddir/\$f" ] || { echo "depmod made no \$f for \$kver" >&2; return 1; }
		done
		found=\$((found + 1))
	done
	[ "\$found" -gt 0 ] || { echo "no kernel modules under /usr/lib/modules" >&2; return 1; }

	# Ensure at least an empty package is created
	mkdir -p "\$pkgdir/usr/share/doc/raspios-kernel-${variant}"
	cat > "\$pkgdir/usr/share/doc/raspios-kernel-${variant}/README" << README
Raspberry Pi OS kernel for ${variant}
Kernel Version: ${FULL_VERSION}
Package Version: ${PKG_VERSION}-r${PKG_RELEASE}
Build Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')

For best results, also install raspios-firmware package.
README
}
EOF
    
    # Generate checksums
    cd "$PKG_DIR"
    sha512sum raspios-kernel-${variant}.tar.gz > checksums
    CHECKSUM=$(cat checksums | cut -d' ' -f1)
    
    # Add checksums to APKBUILD
    echo "" >> APKBUILD
    echo "sha512sums=\"${CHECKSUM}  raspios-kernel-${variant}.tar.gz\"" >> APKBUILD
    
    cd - > /dev/null
    
    echo "Created APKBUILD for raspios-kernel-${variant} (version ${PKG_VERSION}-r${PKG_RELEASE})"
  fi
done

# Create APKBUILD for bootloader (if exists)
if [ -f "${OUTPUT_DIR}/raspios-bootloader.tar.gz" ]; then
  # Use kernel version for bootloader too
  BOOTLOADER_VERSION="$PKG_VERSION"
  
  # Get release number for bootloader package
  PKG_RELEASE=$(get_release_number "raspios-bootloader" "$BOOTLOADER_VERSION")
  
  echo "Creating APKBUILD for raspios-bootloader (version ${BOOTLOADER_VERSION}-r${PKG_RELEASE})"
  
  # Create package directory
  PKG_DIR="${APKBUILD_DIR}/raspios-bootloader"
  mkdir -p "$PKG_DIR"
  
  # Copy the source tarball
  cp "${OUTPUT_DIR}/raspios-bootloader.tar.gz" "$PKG_DIR/"
  
  # Create APKBUILD - NO DEPENDENCIES
  cat > "${PKG_DIR}/APKBUILD" << 'APKBUILD_HEADER'
# Maintainer: Andy Taylor <andy@mw0mwz.co.uk>
# Auto-generated by RasPINE build system
APKBUILD_HEADER
  
  cat >> "${PKG_DIR}/APKBUILD" << EOF
pkgname=raspios-bootloader
pkgver=${BOOTLOADER_VERSION}
pkgrel=${PKG_RELEASE}
pkgdesc="Raspberry Pi bootloader from Raspberry Pi OS ${FULL_VERSION}"
url="https://www.raspberrypi.org/"
arch="${ARCH}"
license="custom"
depends=""
makedepends=""
subpackages=""
source="raspios-bootloader.tar.gz"
options="!check !strip !tracedeps !fhs"

unpack() {
	cd "\$srcdir"
	tar -xzf raspios-bootloader.tar.gz
}

build() {
	# Nothing to build, just repackaging
	return 0
}

package() {
	cd "\$srcdir"
	
	# Ensure pkgdir exists
	mkdir -p "\$pkgdir"
	
	# Copy all files from the extracted directory to pkgdir
	if [ -d "raspios-bootloader" ]; then
		cd "raspios-bootloader"
		# Copy directory structure
		find . -type d -exec mkdir -p "\$pkgdir/{}" \;
		# Copy files
		find . -type f -exec cp -a {} "\$pkgdir/{}" \;
		# Copy symlinks
		find . -type l -exec cp -a {} "\$pkgdir/{}" \;
	fi
	
	# Ensure at least an empty package is created
	mkdir -p "\$pkgdir/usr/share/doc/raspios-bootloader"
	cat > "\$pkgdir/usr/share/doc/raspios-bootloader/README" << README
Raspberry Pi bootloader from Raspberry Pi OS
Kernel Version: ${FULL_VERSION}
Package Version: ${BOOTLOADER_VERSION}-r${PKG_RELEASE}
Build Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')
README
}
EOF
  
  # Generate checksums
  cd "$PKG_DIR"
  sha512sum raspios-bootloader.tar.gz > checksums
  CHECKSUM=$(cat checksums | cut -d' ' -f1)
  
  # Add checksums to APKBUILD
  echo "" >> APKBUILD
  echo "sha512sums=\"${CHECKSUM}  raspios-bootloader.tar.gz\"" >> APKBUILD
  
  cd - > /dev/null
  
  echo "Created APKBUILD for raspios-bootloader (version ${BOOTLOADER_VERSION}-r${PKG_RELEASE})"
fi

# Create headers-common package if exists
if [ -f "${OUTPUT_DIR}/raspios-kernel-headers-common.tar.gz" ]; then
  # Use kernel version for headers too
  HEADERS_VERSION="$PKG_VERSION"
  
  # Get release number for headers package
  PKG_RELEASE=$(get_release_number "raspios-kernel-headers-common" "$HEADERS_VERSION")
  
  echo "Creating APKBUILD for raspios-kernel-headers-common (version ${HEADERS_VERSION}-r${PKG_RELEASE})"
  
  # Create package directory
  PKG_DIR="${APKBUILD_DIR}/raspios-kernel-headers-common"
  mkdir -p "$PKG_DIR"
  
  # Copy the source tarball
  cp "${OUTPUT_DIR}/raspios-kernel-headers-common.tar.gz" "$PKG_DIR/"
  
  # Create APKBUILD - NO DEPENDENCIES
  cat > "${PKG_DIR}/APKBUILD" << 'APKBUILD_HEADER'
# Maintainer: Andy Taylor <andy@mw0mwz.co.uk>
# Auto-generated by RasPINE build system
APKBUILD_HEADER
  
  cat >> "${PKG_DIR}/APKBUILD" << EOF
pkgname=raspios-kernel-headers-common
pkgver=${HEADERS_VERSION}
pkgrel=${PKG_RELEASE}
pkgdesc="Common kernel headers from Raspberry Pi OS ${FULL_VERSION}"
url="https://www.raspberrypi.org/"
arch="${ARCH}"
license="GPL-2.0"
depends=""
makedepends=""
subpackages=""
source="raspios-kernel-headers-common.tar.gz"
options="!check !strip !tracedeps !fhs"

unpack() {
	cd "\$srcdir"
	tar -xzf raspios-kernel-headers-common.tar.gz
}

build() {
	# Nothing to build, just repackaging
	return 0
}

package() {
	cd "\$srcdir"
	
	# Ensure pkgdir exists
	mkdir -p "\$pkgdir"
	
	# Copy all files from the extracted directory to pkgdir
	if [ -d "raspios-kernel-headers-common" ]; then
		cd "raspios-kernel-headers-common"
		# Copy directory structure
		find . -type d -exec mkdir -p "\$pkgdir/{}" \;
		# Copy files
		find . -type f -exec cp -a {} "\$pkgdir/{}" \;
		# Copy symlinks
		find . -type l -exec cp -a {} "\$pkgdir/{}" \;
	fi
	
	# Ensure at least an empty package is created
	mkdir -p "\$pkgdir/usr/share/doc/raspios-kernel-headers-common"
	cat > "\$pkgdir/usr/share/doc/raspios-kernel-headers-common/README" << README
Common kernel headers from Raspberry Pi OS
Kernel Version: ${FULL_VERSION}
Package Version: ${HEADERS_VERSION}-r${PKG_RELEASE}
Build Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')
README
}
EOF
  
  # Generate checksums
  cd "$PKG_DIR"
  sha512sum raspios-kernel-headers-common.tar.gz > checksums
  CHECKSUM=$(cat checksums | cut -d' ' -f1)
  
  # Add checksums to APKBUILD
  echo "" >> APKBUILD
  echo "sha512sums=\"${CHECKSUM}  raspios-kernel-headers-common.tar.gz\"" >> APKBUILD
  
  cd - > /dev/null
  
  echo "Created APKBUILD for raspios-kernel-headers-common (version ${HEADERS_VERSION}-r${PKG_RELEASE})"
fi

echo ""
echo "Summary:"
echo "  Package version: ${PKG_VERSION}"
echo "  Kernel version: ${FULL_VERSION}"
echo "  APKBUILDs created in: ${APKBUILD_DIR}"
echo "  Dependencies removed: Packages are now independent"

echo "::endgroup::"