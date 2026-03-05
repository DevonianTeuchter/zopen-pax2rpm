#!/bin/sh -x
# Create a minimal filesystem package that provides standard z/OS paths.
# This satisfies RPM dependencies without actually installing anything.
#
# Provides virtual capabilities for:
#   - Standard shell and system binaries (/bin/sh, /usr/bin/sh)
#   - z/OS system directories (/usr/lpp, /usr/include, /usr/lib)
#   - z/OS system libraries (libz, libc, etc.)
#   - z/OS include paths
#
# Configuration (override via env vars):
#   OUTDIR          - output directory
#   FPM_ARCH        - optional override for fpm -a/--architecture (defaults to noarch)
#   FPM_MAINTAINER  - details of maintainer/packager for fpm-rpm

set -eu

VERSION=1.0.0
OUTDIR=${OUTDIR:-"./build"}
FPM_ARCH=${FPM_ARCH:-"noarch"}
FPM_MAINTAINER=${FPM_MAINTAINER:-"devonianteuchter@gmail.com"}
mkdir -p "$OUTDIR"

# Prepare fpm flags
archflag="-a ${FPM_ARCH}"
maintainer=""
[ -z "${FPM_MAINTAINER}" ] || maintainer="--maintainer ${FPM_MAINTAINER}"

# Create the RPM that provides standard z/OS filesystem paths and capabilities
# shellcheck disable=SC2086
fpm -s empty -t rpm \
  -n "zos-filesystem" \
  -v "$VERSION" \
  --iteration "1.zopen.fpm" \
  -p "$OUTDIR/zopen-zos-fs-$VERSION.zopen.fpm.rpm" \
  --provides "/bin/sh" \
  --provides "/bin/env" \
  --provides "/bin/chtag" \
  --provides "/usr/lpp" \
  --provides "/usr/include" \
  --provides "/usr/lib" \
  --provides "/usr/lib64" \
  --provides "/usr/local/include" \
  --provides "/usr/local/lib" \
  --provides "libz.so" \
  --provides "libc.so" \
  --provides "libpthread.so" \
  --provides "libdl.so" \
  --provides "libm.so" \
  --provides "librt.so" \
  --provides "libcrypt.so" \
  --provides "zos-system-headers" \
  --provides "zos-system-libs" \
  --description "Virtual package providing z/OS filesystem and system library dependencies.
Satisfies RPM 'requires' for standard z/OS paths, system headers, and shared libraries
that are part of the base z/OS system and not managed by RPM." \
  --url "https://github.com/zopencommunity" \
  --vendor "zopen community" \
  --rpm-os "zos" \
  $archflag \
  $maintainer

echo "Created: $OUTDIR/zos-filesystem-$VERSION.zopen.fpm.rpm"


