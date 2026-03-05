# zopen-pax2rpm

Convert z/OS Open Tools (zopen) `.pax.Z` packages to RPM format for installation via `rpm` package manager.

## Scripts

### `zopen-pax2rpm.sh`

Converts zopen community `.pax.Z` archives to relocatable RPM packages using `fpm`.

**Features:**
- Fetches package metadata from [`zopen_releases.json`](https://raw.githubusercontent.com/zopencommunity/meta/main/docs/api/zopen_releases.json)
- Resolves and builds runtime dependencies recursively
- Installs to `/usr` hierarchy (bin/lib/include/share + optional altbin)
- Preserves z/OS file tagging (CCSID) via `chtag` in `%post` script
- Creates `etc/profile.d/zopen-<pkg>.sh` to source package environment
- Relocatable via `rpm --prefix` for non-root installations

**Usage:**
```bash
sh zopen-pax2rpm.sh <package-name> [<package-name>...]
```

**Example:**
```bash
sh zopen-pax2rpm.sh xz bzip2
```

**Configuration (environment variables):**
- `ZOPEN_JSON_URL` - URL for zopen_releases.json (default: GitHub meta repo)
- `WORKDIR` - workspace directory (default: `./work`)
- `OUTDIR` - output directory (default: `./build`)
- `FPM_ARCH` - architecture for fpm (default: `s390x`)
- `FPM_MAINTAINER` - maintainer email for RPM metadata

**Output:**
```
./build/zopen-<pkg>-<version>-<release>.zopen.fpm.rpm
```

**Requirements:**
- `curl`, `jq`, `fpm`, `uncompress`, `pax`
- On z/OS: `chtag` for file tagging

### `zopen-init-rpm.sh`

Creates a virtual filesystem package that provides z/OS system dependencies.

**Purpose:**
Satisfies RPM dependencies for standard z/OS paths and libraries without installing files. This prevents RPM from failing when packages require system resources already present on z/OS.

**Provides:**
- Standard shells and utilities: `/bin/sh`, `/bin/env`, `/bin/chtag`
- System directories: `/usr/lpp`, `/usr/include`, `/usr/lib`, `/usr/lib64`
- System libraries: `libz.so`, `libc.so`, `libpthread.so`, `libdl.so`, `libm.so`, `librt.so`, `libcrypt.so`
- Virtual capabilities: `zos-system-headers`, `zos-system-libs`

**Usage:**
```bash
sh zopen-init-rpm.sh
```

**Configuration (environment variables):**
- `OUTDIR` - output directory (default: `./build`)
- `FPM_ARCH` - architecture for fpm (default: `noarch`)
- `FPM_MAINTAINER` - maintainer email for RPM metadata

**Output:**
```
./build/zopen-zos-fs-1.0.0.zopen.fpm.rpm
```

## Installation

1. **Create virtual filesystem package:**
   ```bash
   sh zopen-init-rpm.sh
   <transfer package to destination system>
   rpm -ivh ./build/zopen-zos-fs-*.rpm
   ```

2. **Convert and install zopen packages:**
   ```bash
   sh zopen-pax2rpm.sh bzip2 unzip git ncurses doom-ascii 
   <transfer package(s) to destination system>
   rpm -ivh ./build/zopen-*.rpm
   ```

3. **For non-root installations:**
   ```bash
   rpm -ivh --prefix=/u/myname/opt/zopen ./build/zopen-*.rpm
   ```

## Package Structure

RPMs install to `/usr` (or custom prefix):
```
/usr/
├── bin/              # executables
├── lib/              # libraries
├── include/          # headers
├── share/            # data files
├── altbin/           # alternative binaries (if present)
└── share/zopen/<pkg>/
    ├── .env          # environment variables
    ├── setup.sh      # post-install setup
    └── metadata.json # package metadata
```

Profile integration via `etc/profile.d/zopen-<pkg>.sh` sources package environment automatically.

## Known Limitations

- Dependency resolution needs refinement/fixing!
- File tagging calculations needs tweaking
- Extended attributes not fully implemented (or rather, missing completely!)
- Best suited to run in z/OS environments where ruby is available - off-platform builds 
need additional post% work to ensure tagging/extender-attributes are maintained.

## License
See LICENSE file.

## Package Licenses
See individual package licenses in the [zopen community](https://github.com/zopencommunity).