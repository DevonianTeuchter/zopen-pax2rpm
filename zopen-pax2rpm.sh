#!/bin/sh -x
# shellcheck shell=sh   # POSIX.1 shell to run on standard z/OS (no bash/zsh)
# Convert zopencommunity .pax.Z artifacts to RPMs using fpm for use with rpm
#
# Output:
#   ./build/zopen-<pkg>-<version>-<release>.zopen.fpm.rpm
#
# Notes:
# - Uses zopen_releases.json to determine dependencies (recursively)
# - Installs staged payload into /usr (bin/lib/include/share + optional altbin).
# - If present, copies .env into /usr/share/zopen/<pkg>/.env and creates
#   /etc/profile.d/zopen-<pkg>.sh that sources it.
# - If present, runs setup.sh at %post (via fpm --after-install).
# - For non-root users, the --prefix option of rpm is likely needed to install the
#   packages
#
# Configuration (override via env vars):
#   ZOPEN_JSON_URL  - URL for zopen_releases.json
#   WORKDIR         - workspace directory
#   OUTDIR          - output directory
#   FPM_ARCH        - optional override for fpm -a/--architecture (defaults to noarch)
#   FPM_MAINTAINER   - details of maintainer/packager for fpm-rpm
#
# Usage:
#   sh zopen-pax2rpm.sh xz bzip2
#
# TODOS: - Fix dependency walking!
#        - Fix tagging calculations
#        - If ruby on z/OS, gatekeep chtag processing (not needed if built on z/OS) and
#        - extended attributes (not implemented at all!) - if on z/OS, should just work
#        - Investigate what happens when the install is with uid(0) !
#        - Use cli params rather than envvars
#        - Better logging

set -u

ZOPEN_JSON_URL=${ZOPEN_JSON_URL:-"https://raw.githubusercontent.com/zopencommunity/meta/main/docs/api/zopen_releases.json"}
WORKDIR=${WORKDIR:-"./work"}
OUTDIR=${OUTDIR:-"./build"}
JSON_CACHE="${WORKDIR}/zopen_releases.json"
FPM_ARCH=${FPM_ARCH:-"s390x"}
FPM_MAINTAINER=${FPM_MAINTAINER:-"devonianteuchter"}

# Global variables for queue management (newline-separated)
BUILT_PACKAGES=" " # Note initially set to 'space'
QUEUE_PACKAGES="" # Note initially set to 'space'

log() { printf '%s\n' "$*" >&2; }
chkTool() { command -v "$1" >/dev/null 2>&1 || { log "ERROR: missing tool: $1"; exit 2; }; }

# Check for tools needed at build time - not requirements for target
chkTool curl
chkTool jq
chkTool fpm
chkTool uncompress
chkTool pax


# Parse a single PaxHeaders metadata file
# Input: path to PaxHeaders file
# Output: "<taginfo> <CCSID>" or empty if invalid
parse_paxheader_file() {
  paxheader_file="$1"
  
  if [ ! -f "$paxheader_file" ]; then
    return 1
  fi
  
  # Read file content: <length> ZOS.taginfo=<0|1> <CCSID>
  content="$(cat "$paxheader_file" 2>/dev/null || true)"
  
  if [ -z "$content" ]; then
    return 1
  fi
  
  # Extract taginfo and CCSID using awk 
  result="$(printf '%s' "$content" | awk '
    /ZOS\.taginfo=/ {
      # Match pattern: ZOS.taginfo=<taginfo> <CCSID>
      if (match($0, /ZOS\.taginfo=([01]) ([0-9]+)/, arr)) {
        print arr[1] " " arr[2]
      } else if (match($0, /ZOS\.taginfo=([01])/, arr1) && match($0, /[0-9]+$/, arr2)) {
        # Fallback: separate matches
        print arr1[1] " " arr2[0]
      }
    }
  ')"
  
  if [ -z "$result" ]; then
    return 1
  fi
  
  printf '%s\n' "$result"
}

# Find all PaxHeaders.* directories recursively
# Input: package root directory
# Output: newline-separated list of PaxHeaders directory paths
find_paxheaders_dirs() {
  src_top="$1"
  
  if [ ! -d "$src_top" ]; then
    return 1
  fi
  
  # Find all directories matching PaxHeaders.*
  find "$src_top" -type d -name 'PaxHeaders.*' 2>/dev/null || true
}

# Collect tagging metadata from all PaxHeaders directories
# Input: package root directory
# Output: newline-separated records: <relative_path>|<taginfo>|<CCSID>
collect_tagging_metadata() {
  src_top="$1"
  
  if [ ! -d "$src_top" ]; then
    return 1
  fi
  
  log "collect_tagging_metadata: Scanning for PaxHeaders in $src_top"
  
  # Find all PaxHeaders directories
  paxdirs="$(find_paxheaders_dirs "$src_top")"
  
  if [ -z "$paxdirs" ]; then
    log "collect_tagging_metadata: No PaxHeaders directories found"
    return 0
  fi
  
  # Process each PaxHeaders directory
  printf '%s\n' "$paxdirs" | while IFS= read -r paxdir; do
    if [ -z "$paxdir" ]; then
      continue
    fi
    
    log "collect_tagging_metadata: Processing $paxdir"
    
    # Get parent directory (where target files are located)
    parent_dir="$(dirname "$paxdir")"
    
    # Process each file in the PaxHeaders directory
    find "$paxdir" -type f 2>/dev/null | while IFS= read -r metafile; do
      if [ -z "$metafile" ]; then
        continue
      fi
      
      # Get filename (matches target filename)
      filename="$(basename "$metafile")"
      
      # Parse metadata
      metadata="$(parse_paxheader_file "$metafile" || true)"
      
      if [ -z "$metadata" ]; then
        log "collect_tagging_metadata: Warning - invalid metadata in $metafile"
        continue
      fi
      
      # Extract taginfo and CCSID
      taginfo="$(printf '%s' "$metadata" | awk '{print $1}')"
      ccsid="$(printf '%s' "$metadata" | awk '{print $2}')"
      
      # Construct target file path relative to src_top
      target_path="$parent_dir/$filename"
      rel_path="$(printf '%s' "$target_path" | sed "s|^$src_top/||")"
      
      # Output: relative_path|taginfo|CCSID
      printf '%s|%s|%s\n' "$rel_path" "$taginfo" "$ccsid"
    done
  done
}

# Generate chtag commands from metadata
# Input: metadata records from collect_tagging_metadata()
# Input: pkg name for relocated control files
# Output: shell script commands as string
generate_tagging_commands() {
  metadata="$1"
  pkg="$2"
  
  if [ -z "$metadata" ]; then
    return 0
  fi
  
  log "generate_tagging_commands: Generating chtag commands"
  
  # Generate commands for each metadata record
  printf '%s\n' "$metadata" | while IFS='|' read -r rel_path taginfo ccsid; do
    if [ -z "$rel_path" ]; then
      continue
    fi
    
    # Skip binary files (taginfo=0)
    if [ "$taginfo" = "0" ]; then
      continue
    fi
    
    # Adjust paths for control files that are relocated to share/zopen/<pkg>/
    target_path="$rel_path"
    case "$rel_path" in
      .env|.appenv|setup.sh|install_test.sh|.depsenv|README.md|test.status|.buildline|.version|.runtimedeps|.builddeps|.buildtimestamp|metadata.json)
        target_path="share/zopen/${pkg}/${rel_path}"
        ;;
    esac
    
    # Use RPM_INSTALL_PREFIX for relocatable paths
    # When --prefix=/usr is used, files are at $RPM_INSTALL_PREFIX/usr/...
    # Generate chtag command with detailed diagnostics
    cat <<CHTAG_CMD
    if [ -n "\${RPM_INSTALL_PREFIX}" ]; then
      _file="\${RPM_INSTALL_PREFIX}/usr/${target_path}"
    else
      _file="/usr/${target_path}"
    fi
    if [ ! -e "\$_file" ]; then
      echo "Warning: Failed to tag ${rel_path} - file does not exist at \$_file" >&2
    elif [ ! -f "\$_file" ] && [ ! -L "\$_file" ]; then
      echo "Warning: Failed to tag ${rel_path} - not a regular file or symlink: \$_file" >&2
    else
      if ! chtag -tc ${ccsid} "\$_file" 2>/dev/null; then
        _err=\$(chtag -tc ${ccsid} "\$_file" 2>&1 || true)
        echo "Warning: Failed to tag ${rel_path} at \$_file - chtag error: \$_err" >&2
      fi
    fi
CHTAG_CMD
  done
}
mkdir -p "$WORKDIR" "$OUTDIR" "$WORKDIR/extract" "$WORKDIR/stage"

fetch_json() {
  log "fetch_json: Checking for JSON cache at $JSON_CACHE"
  if [ ! -s "$JSON_CACHE" ]; then
    log "fetch_json: Cache not found, fetching from $ZOPEN_JSON_URL"
    curl -fsSL "$ZOPEN_JSON_URL" -o "$JSON_CACHE"
    log "fetch_json: Downloaded successfully"
  else
    log "fetch_json: Using cached JSON"
  fi
}

# Resolve package metadata from JSON:
# - latest release is (currently!) index 0 (array order)
# - asset selected: first ending with ".pax.Z"
# Outputs TSV: url <TAB> version <TAB> release <TAB> runtime_deps
resolve_pkg() {
  pkg="$1"
  log "resolve_pkg: Resolving package '$pkg' from JSON"
  result=$(jq -r --arg pkg "$pkg" '
    .release_data[$pkg][0].assets
    | map(select(.name | endswith(".pax.Z")))
    | .[0]
    | if . == null then empty else [.url, .version, .release, .runtime_dependencies] | @tsv end
  ' "$JSON_CACHE")
  if [ -n "$result" ]; then
    log "resolve_pkg: Found metadata for '$pkg'"
  else
    log "resolve_pkg: No metadata found for '$pkg'"
  fi
  printf '%s\n' "$result"
}

deps_from_line() {
  line="$1"
  # runtime_dependencies is space-separated
  printf '%s' "$line" | awk -F '\t' '{print $4}'
}

download_paxz() {
  url="$1"
  out="$2"
  log "download_paxz: Downloading from $url to $out"
  curl -fL "$url" -o "$out"
  log "download_paxz: Download complete"
}

extract_paxz() {
  paxz="$1"
  dest="$2"
  log "extract_paxz: Extracting $paxz to $dest"
  
  # Convert to absolute path before cd
  paxz_abs="$(cd "$(dirname "$paxz")" && pwd)/$(basename "$paxz")"
  log "extract_paxz: Absolute path: $paxz_abs"
  
  rm -rf "$dest"
  mkdir -p "$dest"
  case $(uname) in
    OS/390) :;;
    *) log "extract_paxz: Warning - unpaxing off-z/OS will lose attributes/tagging" ;;
  esac
  
  log "extract_paxz: Using pax for extraction"
  ( cd "$dest" && pax -rzv -f "$paxz_abs" && echo "exit: $?")
  log "extract_paxz: Extraction complete"
}

# Expect exactly one top-level directory after extraction.
find_single_toplevel_dir() {
  dir="$1"
  log "find_single_toplevel_dir: Searching in $dir"
  count=0
  top=""
  for p in "$dir"/*; do
    [ -d "$p" ] || continue
    count=$((count + 1))
    top="$p"
    log "find_single_toplevel_dir: Found directory: $p"
  done
  if [ "$count" -ne 1 ]; then
    log "find_single_toplevel_dir: ERROR - expected exactly 1 top-level directory in $dir, found $count"
    echo "ERROR: expected exactly 1 top-level directory in $dir, found $count" >&2
    exit 3
  fi
  log "find_single_toplevel_dir: Using top-level directory: $top"
  printf '%s\n' "$top"
}

# Initialize buildroot structure
init_buildroot() {
  buildroot="$1"
  pkg="$2"
  log "init_buildroot: Creating buildroot structure for '$pkg'"
  
  usr="$buildroot/usr"
  meta="$usr/share/zopen/$pkg"
  
  rm -rf "$buildroot"
  mkdir -p "$usr" "$meta"
  log "init_buildroot: Created buildroot structure"
}

# Copy altbin directory if present
copy_altbin() {
  src_top="$1"
  usr="$2"
  
  if [ -d "$src_top/altbin" ]; then
    log "copy_altbin: Copying altbin"
    mkdir -p "$usr/altbin"
    cp -a "$src_top/altbin/." "$usr/altbin/"
  fi
}

# Copy standard directories (bin, lib, include, share, man), excluding PaxHeaders
copy_standard_dirs() {
  src_top="$1"
  usr="$2"
  
  for d in bin lib include share man; do
    if [ -d "$src_top/$d" ]; then
      log "copy_standard_dirs: Copying $d directory (excluding PaxHeaders)"
      mkdir -p "$usr/$d"
      
      # Use rsync to exclude PaxHeaders.* directories
      if command -v rsync >/dev/null 2>&1; then
        rsync -a --exclude='PaxHeaders.*' "$src_top/$d/" "$usr/$d/"
      else
        # Fallback: use find and cpio
        ( cd "$src_top/$d" && find . -type f -o -type l | grep -v '/PaxHeaders\.' | cpio -pdm "$usr/$d" 2>/dev/null )
        ( cd "$src_top/$d" && find . -type d | grep -v '/PaxHeaders\.' | grep -v '^\.$' | while IFS= read -r dir; do
          mkdir -p "$usr/$d/$dir"
        done )
      fi
    fi
  done
}

# Copy control files and metadata to metadata directory
copy_control_files() {
  src_top="$1"
  meta="$2"
  
  # List of control/metadata files to copy
  control_files=".env .appenv setup.sh install_test.sh .depsenv README.md test.status .buildline .version .runtimedeps .builddeps .buildtimestamp metadata.json"
  
  for file in $control_files; do
    if [ -f "$src_top/$file" ]; then
      log "copy_control_files: Copying $file"
      cp -a "$src_top/$file" "$meta/$file"
      # Make scripts executable
      case "$file" in
        *.sh) chmod +x "$meta/$file" 2>/dev/null || true ;;
      esac
    fi
  done
}

# Stage payload into buildroot/usr:
# - copy bin/lib/include/share if present
# - copy altbin -> /usr/altbin if present
# - copy .env and setup.sh into /usr/share/zopen/<pkg>/ if present
stage_payload_usr() {
  pkg="$1"
  src_top="$2"
  buildroot="$3"
  log "stage_payload_usr: Staging package '$pkg' from $src_top to $buildroot"

  usr="$buildroot/usr"
  meta="$usr/share/zopen/$pkg"

  init_buildroot "$buildroot" "$pkg"
  copy_altbin "$src_top" "$usr"
  copy_standard_dirs "$src_top" "$usr"
  copy_control_files "$src_top" "$meta"
  
  log "stage_payload_usr: Staging complete"
}

# Create a %post script (fpm --after-install) that:
# 1) tags files with z/OS CCSID metadata (if on z/OS)
# 2) runs setup.sh if present
# 3) installs /etc/profile.d/zopen-<pkg>.sh that sources /usr/share/zopen/<pkg>/.env
make_postinstall_script() {
  pkg="$1"
  script="$2"
  tagging_cmds="$3"
  log "make_postinstall_script: Creating post-install script for '$pkg' at $script"

  cat >"$script" <<EOF
#!/bin/sh
set -eu

# Use RPM_INSTALL_PREFIX if set, otherwise default to /usr
# When --prefix=/usr is used with fpm, files are at \$RPM_INSTALL_PREFIX/usr/...
if [ -n "\${RPM_INSTALL_PREFIX}" ]; then
  PREFIX="\${RPM_INSTALL_PREFIX}/usr"
else
  PREFIX="/usr"
fi

META_DIR="\$PREFIX/share/zopen/${pkg}"
ENV_FILE="\$META_DIR/.env"
SETUP="\$META_DIR/setup.sh"

# Tag files with z/OS CCSID metadata (if on z/OS)
if [ "\$(uname)" = "OS/390" ]; then
  if command -v chtag >/dev/null 2>&1; then
${tagging_cmds}
  fi
fi

# Run setup.sh if present
if [ -x "\$SETUP" ]; then
  "\$SETUP" || true
fi

# Try to create profile.d snippet in system location if we have permissions
# Otherwise, create it in the install prefix
PROFILE_DIR="/etc/profile.d"
if [ -w "/etc" ] || mkdir -p "\$PROFILE_DIR" 2>/dev/null; then
  PROFILE_FILE="\$PROFILE_DIR/zopen-${pkg}.sh"
else
  # Fallback to prefix-based location
  PROFILE_DIR="\$PREFIX/etc/profile.d"
  mkdir -p "\$PROFILE_DIR" 2>/dev/null || true
  PROFILE_FILE="\$PROFILE_DIR/zopen-${pkg}.sh"
  echo "Note: Created profile script at \$PROFILE_FILE (no write access to /etc/profile.d)" >&2
fi

# Create profile snippet that sources the packaged .env (if present)
if [ -n "\$PROFILE_FILE" ]; then
  cat >"\$PROFILE_FILE" <<'EOS'
# Generated by zopen-pax-to-rpm (fpm %post)
# Sources zopen-provided environment, if present.
# Detect install prefix from package files
if [ -d "/usr/share/zopen/${pkg}" ]; then
  PREFIX="/usr"
elif [ -d "/opt/zopen/share/zopen/${pkg}" ]; then
  PREFIX="/opt/zopen"
else
  # Try to find it dynamically
  PREFIX="\$(dirname "\$(dirname "\$(find / -path "*/share/zopen/${pkg}/.env" 2>/dev/null | head -n1)")" 2>/dev/null || echo "/usr")"
fi
ENV_FILE="\$PREFIX/share/zopen/${pkg}/.env"
if [ -f "\$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "\$ENV_FILE" || true
fi
EOS
  chmod 0644 "\$PROFILE_FILE" 2>/dev/null || true
fi

exit 0
EOF

  chmod +x "$script" || true
}

# Build dependency flags for fpm
build_dep_flags() {
  deps="$1"
  depflags=""
  
  for d in $deps; do
    # Skip meta package - it's a virtual dependency
    if [ "$d" = "meta" ]; then
      log "build_dep_flags: Skipping meta dependency"
      continue
    fi
    log "build_dep_flags: Adding dependency: zopen-$d"
    depflags="$depflags --depends zopen-$d"
  done
  
  printf '%s' "$depflags"
}

# Execute fpm to build RPM
exec_fpm() {
  pkg="$1"
  version="$2"
  rel="$3"
  out="$4"
  post="$5"
  buildroot="$6"
  depflags="$7"
  maintainer=""
  
  archflag="-a ${FPM_ARCH}"
  log "exec_fpm: Using architecture: $FPM_ARCH"
  uri=$(printf "%s/%sport\n" "http://github.com/zopencommunity" "$pkg")
  log "exec_fpm: Using uri: $uri"
  vendor="zopen community"
  [ -z "${FPM_MAINTAINER}" ] || FPM_MAINTAINER="--maintainer ${FPM_MAINTAINER}"
  log "exec_fpm: Executing fpm command with relocatable prefix via --prefix"
  
  # shellcheck disable=SC2086
  fpm -s dir -t rpm \
    -n "zopen-${pkg}" \
    -v "$version" \
    --iteration "$rel" \
    -p "$out" \
    --after-install "$post" \
    --url "$uri" \
    --vendor "$vendor" \
    --rpm-auto-add-directories \
    --rpm-autoreq \
    --rpm-filter-from-requires '^meta$' \
    --prefix /usr \
    $maintainer \
    -C "$buildroot" \
    $archflag \
    $depflags \
    --rpm-os "zos" \
    .
}

build_rpm() {
  pkg="$1"
  version="$2"
  rel="$3"
  deps="$4"
  buildroot="$5"
  src_top="$6"
  log "build_rpm: Building RPM for '$pkg' version $version release $rel"


  #TODO: Move tagging and hide behind platform gate
  # Collect tagging metadata and generate commands
  log "build_rpm: Collecting tagging metadata from $src_top"
  metadata="$(collect_tagging_metadata "$src_top" || true)"
  tagging_cmds=""
  if [ -n "$metadata" ]; then
    tagging_cmds="$(generate_tagging_commands "$metadata" "$pkg" || true)"
    log "build_rpm: Generated tagging commands"
  else
    log "build_rpm: No tagging metadata found"
  fi
  
  post="${WORKDIR}/postinstall-${pkg}.sh"
  make_postinstall_script "$pkg" "$post" "$tagging_cmds"
  depflags="$(build_dep_flags "$deps")"
  
  out="${OUTDIR}/zopen-${pkg}-${version}-${rel}.zopen.fpm.rpm"
  exec_fpm "$pkg" "$version" "${rel}.zopen.fpm" "$out" "$post" "$buildroot" "$depflags"

  log "build_rpm: Built successfully: $out"
}

# Parse metadata TSV line into components
parse_metadata() {
  metadata="$1"
  url="$(printf '%s' "$metadata" | awk -F '\t' '{print $1}')"
  version="$(printf '%s' "$metadata" | awk -F '\t' '{print $2}')"
  release="$(printf '%s' "$metadata" | awk -F '\t' '{print $3}')"
  deps="$(deps_from_line "$metadata")"
  
  printf '%s\t%s\t%s\t%s\n' "$url" "$version" "$release" "$deps"
}

# Get package metadata or exit on failure
get_package_metadata() {
  pkg="$1"
  
  fetch_json
  metadata="$(resolve_pkg "$pkg" || true)"
  
  if [ -z "$metadata" ]; then
    log "get_package_metadata: ERROR - could not resolve .pax.Z asset for '$pkg'"
    echo "ERROR: could not resolve a .pax.Z asset for package '$pkg'" >&2
    exit 4
  fi
  
  printf '%s\n' "$metadata"
}

# Download and extract package
download_and_extract() {
  pkg="$1"
  url="$2"
  
  paxz="${WORKDIR}/${pkg}.pax.Z"
  extract_dir="${WORKDIR}/extract/${pkg}"
  
  log "download_and_extract: Downloading $pkg from $url"
  download_paxz "$url" "$paxz"
  
  log "download_and_extract: Extracting $paxz"
  extract_paxz "$paxz" "$extract_dir"
  
  log "download_and_extract: Finding top lievel dir for '$extract_dir'"
  find_single_toplevel_dir "$extract_dir"
}

# Process a single package: resolve metadata, build it
process_package() {
  pkg="$1"
  log "process_package: Processing '$pkg'"
  
  metadata="$(get_package_metadata "$pkg")"
  parsed="$(parse_metadata "$metadata")"
  
  url="$(printf '%s' "$parsed" | awk -F '\t' '{print $1}')"
  version="$(printf '%s' "$parsed" | awk -F '\t' '{print $2}')"
  release="$(printf '%s' "$parsed" | awk -F '\t' '{print $3}')"
  deps="$(printf '%s' "$parsed" | awk -F '\t' '{print $4}')"
  
  log "process_package: Resolved '$pkg' - version: $version, release: $release, deps: $deps"
  
  topdir="$(download_and_extract "$pkg" "$url")"
  stage_dir="${WORKDIR}/stage/${pkg}"
  
  log "process_package: Staging $pkg into /usr payload"
  stage_payload_usr "$pkg" "$topdir" "$stage_dir"
  
  log "process_package: Building RPM for $pkg"
  build_rpm "$pkg" "$version" "$release" "$deps" "$stage_dir" "$topdir"
  BUILT_PACKAGES="${BUILT_PACKAGES}${pkg}
"
  log "process_package: Completed build for $pkg"
}

# Add package to processing queue if not already there or if processed
nq() {
  _ep_pkg="$1"
  case "${BUILT_PACKAGES}" in
    "* ${_ep_pkg} *") log "nq: Package '$_ep_pkg' already processed"; return 0 ;;
    *) :;;
  esac
  case "${QUEUE_PACKAGES}" in
    "* ${_ep_pkg} *") log "nq: Package '$_ep_pkg' already queued"; return 0 ;;
    *) :;;
  esac
  log "nq: Queue is now: ${QUEUE_PACKAGES}"
  if [ -z "${QUEUE_PACKAGES}"]; then
    QUEUE_PACKAGES="${_ep_pkg}"
  else
    QUEUE_PACKAGES=$(printf "%s\n%s" "${QUEUE_PACKAGES}" "${_ep_pkg}")
  fi
  log "nq: Added '$_ep_pkg' to queue"
}

# Dequeue next package from queue
# shellcheck disable=SC2154
dq() {
  _dq_head="$(printf '%s' "$QUEUE_PACKAGES" | head -n 1)"
  QUEUE_PACKAGES="$(printf '%s' "$QUEUE_PACKAGES" | tail -n +2)"
}

# Check if package already built
is_package_built() {
  pkg="$1"
  case "${BUILT_PACKAGES}" in
    *"${pkg}
"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Process queue item
process_queue_item() {
  current_pkg="$1"
  
  log "process_queue_item: Processing package '$current_pkg' from queue"
  
  if is_package_built "$current_pkg"; then
    log "process_queue_item: Package '$current_pkg' already built, skipping"
    return 0
  fi
  
  fetch_json
  metadata="$(resolve_pkg "$current_pkg" || true)"
  if [ -z "$metadata" ]; then
    log "process_queue_item: ERROR - could not resolve '$current_pkg'"
    echo "ERROR: could not resolve a .pax.Z asset for package '$current_pkg'" >&2
    exit 4
  fi
  
  deps="$(deps_from_line "$metadata")"
  
  if [ -n "$deps" ]; then
    log "process_queue_item: Package '$current_pkg' has dependencies: $deps"
    for dep in $deps; do
      [ "$dep" = "meta" ] && log "Skipping meta dependency" && continue
      nq "$dep"
    done
  else
    log "process_queue_item: Package '$current_pkg' has no dependencies"
  fi
  process_package "$current_pkg"
}


is_blank() {
  case $1 in
    *[!"$IFS"]*) return 1 ;;  # not blank [something other than $IFS]
    *)           return 0 ;;  # blank (empty or only $IFS chars)
  esac
}


# Build packages
build_packages() {
  while ! is_blank "$QUEUE_PACKAGES"; do
    dq QUEUE_PACKAGES
    current_pkg="$(printf '%s' "$_dq_head" | tr -d ' ')"
    process_queue_item "$current_pkg"
  done
  
  log "build_package: All packages processed"
}

usage() {
  echo "Usage: $0 <package-name>" >&2
  echo "Example: $0 xz" >&2
  exit 2
}

log "Script started with args: $*"
[ $# -ge 1 ] || usage
log "Enqueuing package(s) for processing..."
for p in "$@"; do
  nq "$p"
done
log "Starting build for packages"
build_packages
log "Main: Returned from build_package for package: $1"
log "Script completed successfully"
