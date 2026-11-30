#!/bin/bash
#
# Host detection and artifact checks shared by build.sh and release.sh.
#
# Both scripts ask the same two questions - which platform is this machine, and
# is this file really an artifact for the platform it claims - and both used to
# ask them by assuming the answer. This is the file they source for it:
#
#   . "${REPO_ROOT}/scripts/host.sh"
#
# Sourcing sets HOST_PLATFORM (empty when the host is not a name that libs/ and
# toolchains/ use) and defines:
#
#   host_or_die                          fail when this host cannot be built
#   stamp_write <platform> <build_dir>   record what produced <build_dir>
#   verify_artifact <platform> <file>    fail unless <file> is for <platform>
#   sha256_of <file>...                  sha256sum, on hosts that lack it
#
# Nothing here changes the caller's options or working directory, and nothing
# here exits: the callers decide whether a failure is fatal. Both source this
# after `set -u`/`set -eu`, so the functions are written to survive that and to
# return a status instead of tripping over an unset variable.

# libs/ and toolchains/ are named after the platform, not after `uname`: `arm64`
# has to become `aarch64`, `Darwin` has to become `macos`, and Git Bash reports
# `MINGW64_NT-10.0` where the toolchain says `win64`. A host that does not map is
# left empty rather than guessed at - host_or_die turns that into a message and
# cross builds (`./build.sh <platform>`) still work.
_host_kernel="$(uname -s 2>/dev/null || echo unknown)"
_host_machine="$(uname -m 2>/dev/null || echo unknown)"

case "$_host_kernel" in
    Darwin)               HOST_OS=macos ;;
    Linux)                HOST_OS=linux ;;
    MINGW*|MSYS*|CYGWIN*) HOST_OS=win ;;
    *)                    HOST_OS="" ;;
esac

case "$_host_machine" in
    arm64|aarch64)           HOST_ARCH=aarch64 ;;
    x86_64|amd64)            HOST_ARCH=x64 ;;
    i386|i486|i586|i686|x86) HOST_ARCH=i686 ;;
    *)                       HOST_ARCH="" ;;
esac

case "${HOST_OS}:${HOST_ARCH}" in
    macos:aarch64) HOST_PLATFORM=macos-aarch64 ;;
    macos:x64)     HOST_PLATFORM=macos-x64 ;;
    linux:aarch64) HOST_PLATFORM=linux-aarch64 ;;
    linux:x64)     HOST_PLATFORM=linux-x64 ;;
    linux:i686)    HOST_PLATFORM=linux-i686 ;;
    win:x64)       HOST_PLATFORM=win64 ;;
    win:i686)      HOST_PLATFORM=win32 ;;
    *)             HOST_PLATFORM="" ;;
esac

host_or_die() {
    if [ -n "${HOST_PLATFORM:-}" ]; then
        return 0
    fi

    echo "unsupported host: ${_host_kernel}/${_host_machine}" >&2
    echo "supported hosts: macos-aarch64 macos-x64 linux-aarch64 linux-i686 linux-x64 win32 win64" >&2
    echo "cross builds still work: ./build.sh <platform>" >&2
    return 1
}

# Write the stamp build.sh leaves next to a platform's binary. The build.sh
# header explains what it is for: a binary that travelled in build/ to another
# machine was indistinguishable from a local build, so every build now records
# where it came from, what produced it, and whether the tree was clean.
stamp_write() {
    local platform="$1"
    local build_dir="$2"
    local repo_root="${3:-.}"
    local stamp="${build_dir}/BUILD-STAMP"
    local commit state="" compiler cmake_version built

    commit="$(git -C "$repo_root" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    # A dirty tree means the binary cannot be reproduced from the commit that
    # names it, which is exactly the difference between "built here" and "built
    # from something that still lives in an editor". Untracked files are left
    # out: build directories that are not in .gitignore on some branch are not
    # a reason to call every local binary unreproducible.
    if git -C "$repo_root" rev-parse --git-dir >/dev/null 2>&1 &&
       ! git -C "$repo_root" diff-index --quiet HEAD -- 2>/dev/null; then
        state="+dirty"
    fi

    compiler="$("${CC:-cc}" --version 2>/dev/null | head -n 1 || true)"
    [ -n "$compiler" ] || compiler="unknown"
    cmake_version="$(cmake --version 2>/dev/null | head -n 1 || true)"
    [ -n "$cmake_version" ] || cmake_version="unknown"
    built="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"

    if ! {
        echo "platform: ${platform}"
        echo "built:    ${built}"
        echo "host:     ${HOST_PLATFORM:-unknown}"
        echo "commit:   ${commit}${state}"
        echo "compiler: ${compiler}"
        echo "cmake:    ${cmake_version}"
    } > "$stamp" 2>/dev/null; then
        echo "stamp_write: cannot write ${stamp}" >&2
        return 1
    fi
    return 0
}

# --- artifact checks ---------------------------------------------------------
#
# `file` is not everywhere (Git Bash ships without it) and its wording changes
# between releases, so the format is read from the bytes instead. `-j`/`-N` are
# POSIX od and hold on macOS, Linux and MSYS.
_host_u8() {
    od -An -v -t u1 -j "$2" -N 1 "$1" 2>/dev/null | tr -d ' \n'
}

_host_u16le() {
    local b1 b2
    read -r b1 b2 <<< "$(od -An -v -t u1 -j "$2" -N 2 "$1" 2>/dev/null)" || true
    echo $(( ${b1:-0} + ${b2:-0} * 256 ))
}

_host_u16be() {
    local b1 b2
    read -r b1 b2 <<< "$(od -An -v -t u1 -j "$2" -N 2 "$1" 2>/dev/null)" || true
    echo $(( ${b1:-0} * 256 + ${b2:-0} ))
}

_host_u32le() {
    local b1 b2 b3 b4
    read -r b1 b2 b3 b4 <<< "$(od -An -v -t u1 -j "$2" -N 4 "$1" 2>/dev/null)" || true
    echo $(( ${b1:-0} + ${b2:-0} * 256 + ${b3:-0} * 65536 + ${b4:-0} * 16777216 ))
}

_host_u32be() {
    local b1 b2 b3 b4
    read -r b1 b2 b3 b4 <<< "$(od -An -v -t u1 -j "$2" -N 4 "$1" 2>/dev/null)" || true
    echo $(( ${b1:-0} * 16777216 + ${b2:-0} * 65536 + ${b3:-0} * 256 + ${b4:-0} ))
}

# Sets _HOST_FORMAT (elf, macho, pe, or empty when it is none of them) and
# _HOST_ARCH (x64, aarch64, i686, or empty when the header does not say - a
# universal Mach-O contains several architectures and names none of them).
_host_inspect() {
    local file="$1"
    local magic

    _HOST_FORMAT=""
    _HOST_ARCH=""
    magic="$(od -An -v -t x1 -N 4 "$file" 2>/dev/null | tr -d ' \n')"

    case "$magic" in
        7f454c46)
            _HOST_FORMAT=elf
            _host_inspect_elf "$file"
            ;;
        cffaedfe|cefaedfe)
            _HOST_FORMAT=macho
            _host_inspect_macho "$file" le
            ;;
        feedfacf|feedface)
            _HOST_FORMAT=macho
            _host_inspect_macho "$file" be
            ;;
        cafebabe|bebafeca)
            # Universal binary: Mach-O for more than one machine. Java class
            # files open with the same magic, so the architecture count is
            # checked as well - a class file's version number lands there and
            # is far too large to be a count.
            local nfat
            nfat="$(_host_u32be "$file" 4)"
            if [ "$nfat" -ge 1 ] && [ "$nfat" -le 20 ]; then
                _HOST_FORMAT=macho
            fi
            ;;
        4d5a*)
            _host_inspect_pe "$file"
            ;;
    esac
}

_host_inspect_elf() {
    local file="$1"
    local data machine

    # e_machine is written in the file's own byte order. Every engine in libs/
    # is little-endian; a big-endian one is left unnamed rather than misread.
    data="$(_host_u8 "$file" 5)"
    [ "$data" = "1" ] || return 0

    machine="$(_host_u16le "$file" 18)"
    case "$machine" in
        3)   _HOST_ARCH=i686 ;;      # EM_386
        62)  _HOST_ARCH=x64 ;;       # EM_X86_64
        183) _HOST_ARCH=aarch64 ;;   # EM_AARCH64
    esac
    return 0
}

_host_inspect_macho() {
    local file="$1"
    local endian="$2"
    local cputype

    if [ "$endian" = "le" ]; then
        cputype="$(_host_u32le "$file" 4)"
    else
        cputype="$(_host_u32be "$file" 4)"
    fi

    case "$cputype" in
        16777228) _HOST_ARCH=aarch64 ;;   # CPU_TYPE_ARM64 | CPU_ARCH_ABI64
        16777223) _HOST_ARCH=x64 ;;       # CPU_TYPE_X86_64
        7)        _HOST_ARCH=i686 ;;      # CPU_TYPE_X86
    esac
    return 0
}

_host_inspect_pe() {
    local file="$1"
    local lfanew signature machine

    # A file can start with MZ and have no PE header - a DOS stub, not a DLL.
    lfanew="$(_host_u32le "$file" 60)"
    signature="$(od -An -v -t x1 -j "$lfanew" -N 4 "$file" 2>/dev/null | tr -d ' \n')"
    [ "$signature" = "50450000" ] || return 0
    _HOST_FORMAT=pe

    machine="$(_host_u16le "$file" $((lfanew + 4)))"
    case "$machine" in
        332)   _HOST_ARCH=i686 ;;      # IMAGE_FILE_MACHINE_I386
        34404) _HOST_ARCH=x64 ;;       # IMAGE_FILE_MACHINE_AMD64
        43620) _HOST_ARCH=aarch64 ;;   # IMAGE_FILE_MACHINE_ARM64
    esac
    return 0
}

# release.sh publishes libs/<platform>/librosemarylib.*, and the engine is
# embedded as a byte array (cmake/bin2c.cmake) so a wrong-architecture copy does
# not fail the link: it builds, then cannot disassemble anything. Checking the
# header here names the file that is wrong.
verify_artifact() {
    local platform="$1"
    local file="$2"
    local want_format want_arch

    case "$platform" in
        android-arm64-v8a) want_format=elf;   want_arch=aarch64 ;;
        linux-aarch64)     want_format=elf;   want_arch=aarch64 ;;
        linux-i686)        want_format=elf;   want_arch=i686 ;;
        linux-x64)         want_format=elf;   want_arch=x64 ;;
        macos-aarch64)     want_format=macho; want_arch=aarch64 ;;
        macos-x64)         want_format=macho; want_arch=x64 ;;
        win32)             want_format=pe;    want_arch=i686 ;;
        win64)             want_format=pe;    want_arch=x64 ;;
        *)
            echo "verify_artifact: unknown platform '${platform}'" >&2
            return 1
            ;;
    esac

    if [ ! -f "$file" ]; then
        echo "verify_artifact: ${platform}: no such file: ${file}" >&2
        return 1
    fi
    if [ ! -s "$file" ]; then
        echo "verify_artifact: ${platform}: empty file: ${file}" >&2
        return 1
    fi

    _host_inspect "$file"

    if [ -z "$_HOST_FORMAT" ]; then
        echo "verify_artifact: ${platform}: not a shared library: ${file}" >&2
        return 1
    fi
    if [ "$_HOST_FORMAT" != "$want_format" ]; then
        echo "verify_artifact: ${platform}: ${file} is ${_HOST_FORMAT}, not ${want_format}" >&2
        return 1
    fi
    # An empty architecture means a universal Mach-O, which is acceptable. Any
    # other mismatch is the right format for the wrong machine.
    if [ -n "$_HOST_ARCH" ] && [ "$_HOST_ARCH" != "$want_arch" ]; then
        echo "verify_artifact: ${platform}: ${file} is built for ${_HOST_ARCH}, not ${want_arch}" >&2
        return 1
    fi
    return 0
}

# Linux has sha256sum, macOS only has shasum. release.sh writes SHA256SUMS with
# this and the output has to be the same shape on both.
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$@"
    else
        echo "sha256_of: neither sha256sum nor shasum found" >&2
        return 1
    fi
}
