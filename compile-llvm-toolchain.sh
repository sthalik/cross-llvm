#!/bin/sh
#
# Build a self-contained LLVM/clang toolchain for x86_64-w64-mingw32.
#
#   stage1  native clang+lld built by msys2's clang64, linked -static so it has no
#           libc++.dll / libLLVM.dll dependency.  No LTO: this is the compiler that
#           links everything else, and an LTO link of clang needs upwards of 100 GB.
#           Installed into its own prefix that no later stage overwrites.
#   stage2  the sysroot -- mingw-w64 headers and CRT, compiler-rt, libunwind/libc++abi/
#           libc++, winpthreads, sanitizers.  Built by stage1 into $PREFIX/$TARGET.
#   stage3  the shipped toolchain.  Built by stage1 against stage2.
#
# --lto covers libc++abi and libc++, nothing else.  libunwind is always native,
# for the reason stage_libunwind gives.  compiler-rt forces -fno-lto on itself
# (AddCompilerRT.cmake:179-185).  stage3 is native because each of its 149
# executables statically links all of LLVM.  Under -flto every one of them
# re-optimises it from bitcode, which exhausted 187 GB at 32 concurrent links.
#
# Usage: ./build-toolchain.sh [option...] [stage...]   (--help lists the options)
# Env:   CC and CXX name the bootstrap compiler, clang or gcc; every option
#        also reads $NAME

if (set -o pipefail) 2>/dev/null; then set -o pipefail; fi
set -eu

# A leaked CC/CFLAGS silently changes what autoconf picks up. CC and CXX are
# read first: they name the compiler that builds stage1, before there is one.
bootstrap_cc=${CC:-cc}
bootstrap_cxx=${CXX:-c++}
bootstrap_clang=
unset CC CXX CPP LD AR RANLIB NM STRIP RC CFLAGS CXXFLAGS CPPFLAGS LDFLAGS

##### helpers ################################################################

self=$(basename -- "$0")

die() { printf '%s: %s\n' "$self" "$*" >&2; exit 1; }
log() { printf '\033[1m==> %s\033[22m\n' "$*" >&2; }

# Print the command one argument per line, then run it. 'set -x' is unreadable
# for a forty-argument cmake invocation. The trace goes to stderr so that
# $(run ...) captures only what the command itself printed.
run() {
    local arg i=0
    for arg in "$@"; do
        i=$((i + 1))
        case "$arg" in
            *[!A-Za-z0-9=/:,.@_+-]*) arg="'$arg'" ;;
        esac
        if test $i -eq 1; then
            printf '+ %s' "$arg" >&2
        else
            printf ' \\\n    %s' "$arg" >&2
        fi
    done
    printf '\n' >&2
    "$@"
}

need() {
    local i
    for i in "$@"; do
        command -v -- "$i" >/dev/null 2>&1 || die "missing required program: $i"
    done
}

# cmake needs SeCreateSymbolicLinkPrivilege for LLVM_USE_SYMLINKS and gives up
# quietly without it. Fail now, not at an install step hours away.
check_symlinks() {
    local d=$builddir/.symlink-probe
    rm -rf -- "$d"
    mkdir -p -- "$d"
    : > "$d/real"
    cmake -E create_symlink real "$d/link" 2>/dev/null && test -e "$d/link" ||
        die "cmake cannot create symlinks under $builddir; enable Developer Mode or grant SeCreateSymbolicLinkPrivilege"
    rm -rf -- "$d"
}

# CMake and mingw-w64's configure both want DOS-style paths; MSYS-style ones
# read as relative to the build drive. Off Windows there is nothing to convert.
if command -v -- cygpath >/dev/null 2>&1; then
    winpath() {
        case "$1" in
            [A-Za-z]:*) printf '%s\n' "$1" | tr '\134' '/' ;;
            *) cygpath -m -- "$1" ;;
        esac
    }
    unixpath() { cygpath -u -- "$1"; }
else
    winpath() { printf '%s\n' "$1"; }
    unixpath() { printf '%s\n' "$1"; }
fi

##### command line ###########################################################

cd -- "$(dirname -- "$(realpath -- "$0")")"
basedir=$PWD

stages="stage1 headers crt builtins libunwind libcxx winpthreads tools sanitizers openmp libxml2 lcov stage3 links verify"

# One list drives the getopt spec, the parse and --help: TARGET is --target,
# LLVM_SRC is --llvm-src. FLAGS take no argument and are set to 1.
OPTS="TARGET LLVM_VERSION LLVM_COMMIT PREFIX LLVM_TARGETS LLVM_PROJECTS
MINGW_COMMIT LIBXML2_COMMIT LCOV_COMMIT DEFAULT_MSVCRT DEFAULT_WIN32_WINNT
LTO JOBS LINK_JOBS LLVM_SRC MINGW_SRC LIBXML2_SRC LCOV_SRC"
FLAGS="SYNC KEEP"
# WITH_x takes the autoconf pair --with-x / --without-x, setting 1 or 0.
BOOLS="WITH_LIBXML2"

optname() { printf '%s' "$1" | tr 'A-Z_' 'a-z-'; }
varname() { printf '%s' "${1#--}" | tr 'a-z-' 'A-Z_'; }

# Short options only where the surrounding tools agree on a letter: -j/-h from
# make and ninja, -k reused for KEEP. --prefix and --target stay long-only.
SHORTS="j:JOBS k:KEEP"

shortvar() {
    local kv
    for kv in $SHORTS; do
        if test "${kv%%:*}" = "$1"; then
            printf '%s' "${kv#*:}"
            return 0
        fi
    done
    return 1
}

shortof() {
    local kv
    for kv in $SHORTS; do
        if test "${kv#*:}" = "$1"; then
            printf -- '-%s, ' "${kv%%:*}"
            return 0
        fi
    done
    printf '    '
}

usage() {
    local n v o
    printf 'usage: %s [option...] [stage...]\nstages: %s\n\noptions:\n' \
        "$self" "$stages"
    printf '  -h, --help\n'
    for n in $OPTS; do
        eval "v=\${$n-}"
        printf '  %s--%-22s %s\n' \
            "$(shortof "$n")" "$(optname "$n")=VALUE" "${v:+[$v]}"
    done
    for n in $BOOLS; do
        eval "v=\${$n-}"
        o=$(optname "$n")
        printf '  %s--%-22s %s\n' \
            "$(shortof "$n")" "$o / --${o%%-*}out-${o#*-}" "${v:+[$v]}"
    done
    for n in $FLAGS; do
        eval "v=\${$n-}"
        if test -n "$v"; then
            printf '  %s--%-22s [%s]\n' "$(shortof "$n")" "$(optname "$n")" "$v"
        else
            printf '  %s--%s\n' "$(shortof "$n")" "$(optname "$n")"
        fi
    done
}

# It has to be the util-linux getopt: the BSD one has no --long and does not
# quote what it prints, which would split every path holding a space.
need getopt
# Not $(getopt -T; echo $?): dash applies set -e inside a command substitution
# even when the enclosing command is tested, so the subshell dies before echo.
getopt_rc=0
getopt -T >/dev/null 2>&1 || getopt_rc=$?
test "$getopt_rc" = 4 || die "getopt is not util-linux enhanced getopt"
unset getopt_rc

opt_spec=help
opt_short=h
for opt_n in $OPTS; do opt_spec="$opt_spec,$(optname "$opt_n"):"; done
for opt_n in $FLAGS; do opt_spec="$opt_spec,$(optname "$opt_n")"; done
for opt_n in $BOOLS; do
    opt_o=$(optname "$opt_n")
    opt_spec="$opt_spec,$opt_o,${opt_o%%-*}out-${opt_o#*-}"
done
for opt_n in $SHORTS; do
    case " $FLAGS " in
        *" ${opt_n#*:} "*) opt_short="$opt_short${opt_n%%:*}" ;;
        *) opt_short="$opt_short${opt_n%%:*}:" ;;
    esac
done
opt_parsed=$(getopt -o "$opt_short" --long "$opt_spec" -n "$self" -- "$@") || {
    printf 'try: %s --help\n' "$self" >&2
    exit 2
}
eval set -- "$opt_parsed"
unset opt_spec opt_short opt_parsed opt_n opt_o

while :; do
    case "$1" in
        --) shift; break ;;
        -h|--help) HELP=1; shift ;;
        # getopt has already rejected anything not in the spec, and it emits a
        # short option as it was typed rather than as its long name.
        *) opt_v=
           case "$1" in
               --without-*)
                   opt_n=WITH_$(printf '%s' "${1#--without-}" | tr 'a-z-' 'A-Z_')
                   opt_v=0 ;;
               --*) opt_n=$(varname "$1") ;;
               *) opt_n=$(shortvar "${1#-}") ;;
           esac
           case " $FLAGS $BOOLS " in
               *" $opt_n "*) eval "$opt_n=\${opt_v:-1}"; shift ;;
               *) eval "$opt_n=\$2"; shift 2 ;;
           esac ;;
    esac
done
unset opt_n opt_v

##### configuration ##########################################################

: "${TARGET:=x86_64-w64-mingw32}"
: "${LLVM_VERSION:=23.1.1}"
: "${LLVM_COMMIT:=llvmorg-$LLVM_VERSION}"
: "${PREFIX:=d:/dev/llvm-VERSION}"
: "${LLVM_TARGETS:=X86}"
: "${LLVM_PROJECTS:=clang;lld;lldb;polly}"
: "${MINGW_COMMIT:=master}"
: "${LIBXML2_COMMIT:=master}"
: "${LCOV_COMMIT:=v2.5}"
: "${DEFAULT_MSVCRT:=ucrt}"
: "${DEFAULT_WIN32_WINNT:=0x0A00}"
: "${LTO:=OFF}"
: "${WITH_LIBXML2:=1}"
: "${JOBS:=$(nproc 2>/dev/null || echo 4)}"
# One lld can outweigh a whole compile: each of stage3's 149 tools statically
# links all of LLVM.  This only sets a ninja JOB_POOL_LINK, so it changes no
# compile flag and an in-place reconfigure picks it up.
: "${LINK_JOBS:=$((JOBS / 4))}"
case $LINK_JOBS in ''|0|*[!0-9]*) LINK_JOBS=1 ;; esac

#: "${LLVM_SRC:=$basedir/llvm-project-VERSION}"
: "${LLVM_SRC:=$basedir/llvm-project}"
: "${MINGW_SRC:=$basedir/mingw-w64}"
: "${LIBXML2_SRC:=$basedir/libxml2}"
: "${LCOV_SRC:=$basedir/lcov}"

# A trailing literal VERSION becomes the version number, so an explicit
# --prefix or --llvm-src still tracks --llvm-version. A trailing slash opts out.
for opt_n in PREFIX LLVM_SRC; do
    eval "opt_v=\$$opt_n"
    case "$opt_v" in
        *VERSION) eval "$opt_n=\${opt_v%VERSION}\$LLVM_VERSION" ;;
    esac
done
unset opt_n opt_v

if test -n "${HELP:-}"; then
    usage
    exit 0
fi

# LLVM_ENABLE_LTO's vocabulary, mapped to the flag it would pick
# (HandleLLVMOptions.cmake:1430-1465).  The runtimes build does honour
# LLVM_ENABLE_LTO -- runtimes/CMakeLists.txt includes HandleLLVMOptions in the
# same scope as its add_subdirectory -- but HandleLLVMOptions writes embedded
# quotes into CMAKE_C_FLAGS, so libc++ gets the flag by hand.  Checked here and
# not where it is used: stage3 runs last, so a typo would surface hours in.
case $(printf '%s' "$LTO" | tr 'A-Z' 'a-z') in
    off) lto_flag= ;;
    thin) lto_flag=-flto=thin ;;
    full) lto_flag=-flto=full ;;
    on) lto_flag=-flto ;;
    *) die "--lto: expected OFF, ON, Thin or Full, not $LTO" ;;
esac

case "${OS-}" in
    Windows_NT) EXE=.exe ;;
    *) EXE= ;;
esac

# The shell running this script fixes every derived path's dialect: Cygwin
# gives /d/..., busybox-w32 gives D:/.... cmake, ninja and git take either.
# autoconf cannot: a drive colon in $srcdir splits ac_aux_dir_candidates on
# PATH_SEPARATOR, and busybox's uname says Windows_NT, which config.guess has
# no case for. So those stages get a Cygwin shell and its make.
case $basedir in
    [A-Za-z]:*)
        command -v -- cygpath >/dev/null 2>&1 ||
            die "native shell without cygpath; run this under an MSYS2 shell"
        PATHSEP=';'
        SH=$(cygpath -m -- /usr/bin/sh.exe)
        MAKE=$(cygpath -m -- /usr/bin/make.exe)
        ;;
    *)
        PATHSEP=':'
        SH=/bin/sh
        MAKE=make
        ;;
esac

need cmake ninja git sed "$SH" "$MAKE"

# PREFIX is DOS-style because it reaches mingw-w64's configure, which has no
# MSYS layer to convert it. Everything under build/ stays MSYS-style so it can
# go on PATH, where a drive letter would read as a separator; MSYS converts
# those for cmake on the way through.
PREFIX=$(winpath "$PREFIX")
sysroot=$PREFIX/$TARGET
builddir=$basedir/build
stage1=$builddir/stage1-prefix
xml2root=$builddir/libxml2-prefix

check_symlinks

# compiler-rt installs into the stage3 resource dir, which has to be named
# before stage3 exists. Deferred rather than computed here: on a fresh tree
# the checkout that carries the version number has not happened yet.
resolve_resource_dirs() {
    local f=$LLVM_SRC/cmake/Modules/LLVMVersion.cmake
    test -z "${llvm_major:-}" || return 0
    # set( is indented: LLVMVersion.cmake guards it with if(NOT DEFINED ...).
    llvm_major=$(sed -n 's/^[[:space:]]*set(LLVM_VERSION_MAJOR \([0-9][0-9]*\).*/\1/p' "$f")
    case "${llvm_major:-}" in
        [0-9]*) ;;
        *) die "cannot read LLVM_VERSION_MAJOR from $f" ;;
    esac
    # SYNC is off by default, so a stale checkout would otherwise be built into
    # a prefix named after a version it does not contain.
    case "$LLVM_VERSION" in
        "$llvm_major".*) ;;
        *) die "$LLVM_SRC holds LLVM $llvm_major, LLVM_VERSION says $LLVM_VERSION; run with SYNC=1 to move the checkout to $LLVM_COMMIT, or set LLVM_VERSION to match" ;;
    esac
    resource_dir=$PREFIX/lib/clang/$llvm_major
    stage1_resource=$stage1/lib/clang/$llvm_major
}

# Bare tool names keep autoconf from word-splitting a compiler path that has a
# space in it.
PATH="$stage1/bin$PATHSEP$PATH"
export PATH

##### cmake argument composition #############################################
#
# Each preset writes one -D per line.  A stage splices them into its own
# positional parameters:
#
#     argv_begin
#     set -- $(preset_a; preset_b) -DEXTRA=1
#     argv_end
#     run cmake -GNinja -S "$src" -B "$b" "$@"
#
# Only 'set --' has to stay at the call site; a function cannot touch its
# caller's positional parameters.  argv_begin sets IFS to a lone newline so
# fields split on lines rather than on spaces, which is what lets an argument
# hold a path with a space in it, and disables globbing so that a flag like
# -DFOO=*.a survives.  Duplicate -D entries are legal -- cmake takes the last
# one -- so a later preset overrides an earlier one and no key merging is needed.

IFS_DEFAULT=$IFS
argv_begin() {
    set -f
    IFS='
'
}
argv_end() {
    IFS=$IFS_DEFAULT
    set +f
}

##### presets ################################################################

# Anything LLVM autodetects gets linked as a DLL out of /clang64/lib, and the
# result is no longer self-contained.  build.sh left these alone, which is why
# its lld imported libzstd.dll and zlib1.dll.
preset_no_autodeps() {
    printf '%s\n' \
        -DLLVM_ENABLE_ZLIB=OFF \
        -DLLVM_ENABLE_ZSTD=OFF \
        -DLLVM_ENABLE_CURL=OFF \
        -DLLVM_ENABLE_HTTPLIB=OFF \
        -DLLVM_ENABLE_LIBEDIT=OFF \
        -DLLVM_ENABLE_LIBPFM=OFF \
        -DLLVM_ENABLE_BINDINGS=OFF \
        -DLLVM_ENABLE_LIBXML2=OFF \
        -DLLVM_INCLUDE_TESTS=OFF \
        -DLLVM_INCLUDE_BENCHMARKS=OFF \
        -DLLVM_INCLUDE_EXAMPLES=OFF
}

# All four already default to OFF (llvm/CMakeLists.txt:986-994,
# clang/CMakeLists.txt:355) -- msys2 gets its DLLs by turning them on.  Named
# so a stale cache entry cannot flip them back.
preset_no_dylib() {
    printf '%s\n' \
        -DLLVM_BUILD_LLVM_DYLIB=OFF \
        -DLLVM_LINK_LLVM_DYLIB=OFF \
        -DLLVM_BUILD_LLVM_C_DYLIB=OFF \
        -DCLANG_LINK_CLANG_DYLIB=OFF
}

# -static, not LLVM_STATIC_LINK_CXX_STDLIB: that one emits -static-libstdc++,
# which on mingw covers only the C++ library and leaves libunwind and
# libwinpthread as DLLs (MinGW.cpp:278-284).  -static also puts the default
# libraries inside --start-group, so their order stops mattering.
STATIC_LDFLAGS="-static -rtlib=compiler-rt -unwindlib=libunwind -stdlib=libc++ -fuse-ld=lld"

# CMake splits these values on whitespace itself, so nothing holding a path may
# go in here -- see DEFAULT_SYSROOT in stage_stage1 for the same constraint.
# $1 extra compile flags, $2 extra link flags.
preset_static_link() {
    local cflags="${1:-}" ldflags="$STATIC_LDFLAGS${2:+ $2}"
    printf '%s\n' \
        "-DCMAKE_C_FLAGS=$cflags" \
        "-DCMAKE_CXX_FLAGS=-stdlib=libc++${cflags:+ $cflags}" \
        "-DCMAKE_EXE_LINKER_FLAGS=$ldflags" \
        "-DCMAKE_SHARED_LINKER_FLAGS=$ldflags" \
        "-DCMAKE_MODULE_LINKER_FLAGS=$ldflags"
}

# stage1 is linked by whatever CC and CXX name, which need not be clang.
# -rtlib, -unwindlib, -stdlib and lld are clang spellings; gcc has -static.
preset_bootstrap_link() {
    if test -n "$bootstrap_clang"; then
        printf '%s\n' -DLLVM_USE_LINKER=lld
        preset_static_link
        return 0
    fi
    printf '%s\n' \
        -DCMAKE_C_FLAGS= \
        -DCMAKE_CXX_FLAGS= \
        -DCMAKE_EXE_LINKER_FLAGS=-static \
        -DCMAKE_SHARED_LINKER_FLAGS=-static \
        -DCMAKE_MODULE_LINKER_FLAGS=-static
}

# stage1 driving a build that installs into the sysroot.
preset_target_compiler() {
    printf '%s\n' \
        -DCMAKE_SYSTEM_NAME=Windows \
        -DCMAKE_SYSROOT="$sysroot" \
        -DCMAKE_C_COMPILER="$stage1/bin/clang$EXE" \
        -DCMAKE_CXX_COMPILER="$stage1/bin/clang++$EXE" \
        -DCMAKE_ASM_COMPILER="$stage1/bin/clang$EXE" \
        -DCMAKE_AR="$stage1/bin/llvm-ar$EXE" \
        -DCMAKE_RANLIB="$stage1/bin/llvm-ranlib$EXE" \
        -DCMAKE_RC_COMPILER="$stage1/bin/llvm-rc$EXE" \
        -DCMAKE_C_COMPILER_TARGET="$TARGET" \
        -DCMAKE_CXX_COMPILER_TARGET="$TARGET" \
        -DCMAKE_ASM_COMPILER_TARGET="$TARGET"
}

# Static only. Anything shared here would put libc++.dll straight back.
preset_libunwind_static() {
    printf '%s\n' \
        -DLIBUNWIND_ENABLE_SHARED=OFF \
        -DLIBUNWIND_ENABLE_STATIC=ON \
        -DLIBUNWIND_USE_COMPILER_RT=ON
}

# USE_LLVM_UNWINDER means "build libunwind here too": ON links cxxabi_static
# against an in-tree unwind_static target and hard-errors when libunwind is
# absent from LLVM_ENABLE_RUNTIMES (libcxxabi/CMakeLists.txt:64).  libunwind has
# its own stage, so OFF, which changes linking only -- no compiled code -- and
# the final link gets libunwind from -unwindlib.  GCC_S_LIB is pinned because
# OFF is the branch that would otherwise probe for -lgcc_s.
preset_libcxx_static() {
    printf '%s\n' \
        -DLIBCXXABI_ENABLE_SHARED=OFF \
        -DLIBCXXABI_ENABLE_STATIC=ON \
        -DLIBCXX_ENABLE_SHARED=OFF \
        -DLIBCXX_ENABLE_STATIC=ON \
        -DLIBCXXABI_USE_COMPILER_RT=ON \
        -DLIBCXXABI_USE_LLVM_UNWINDER=OFF \
        -DLIBCXXABI_HAS_GCC_S_LIB=OFF \
        -DLIBCXX_USE_COMPILER_RT=ON \
        -DLIBCXX_CXX_ABI=libcxxabi \
        -DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=ON \
        -DLIBCXX_ENABLE_ABI_LINKER_SCRIPT=OFF \
        -DLIBCXX_HAS_WIN32_THREAD_API=ON \
        -DLIBCXXABI_HAS_WIN32_THREAD_API=ON \
        -DLIBCXX_HAS_PTHREAD_API=OFF \
        -DLIBCXXABI_HAS_PTHREAD_API=OFF \
        -DLIBCXX_INCLUDE_TESTS=OFF \
        -DLIBCXX_INCLUDE_BENCHMARKS=OFF
}

##### runners ################################################################

checkout() {
    local dir=$1 url=$2 commit=$3
    # An interrupted checkout leaves .git, a partial tree and an unborn HEAD.
    # Taking .git alone as done fails much later, inside cmake.
    if test -e "$dir/.git"; then
        if (cd -- "$dir" && git rev-parse --verify -q HEAD >/dev/null); then
            test -n "${SYNC:-}" || return 0
        fi
    else
        mkdir -p -- "$dir"
        (cd -- "$dir" && run git init -q && run git remote add origin "$url")
    fi
    # Detached HEAD from a shallow fetch: check FETCH_HEAD out, never merge it.
    (cd -- "$dir"
     run git fetch --depth 1 origin "$commit"
     run git checkout -f --detach FETCH_HEAD)
}

# configure, build, install.  No done-stamp: ninja is the incremental check,
# and a stamp is what let build.sh skip a stage whose flags had changed.  What
# is recorded instead is the argument vector, because dropping a -D leaves its
# old value sitting in the cache; a changed vector wipes the build directory
# unless KEEP is set.
cmake_stage() {
    local name=$1 src=$2
    shift 2
    local b=$builddir/$name saved=$builddir/.args-$name

    mkdir -p -- "$builddir"
    printf '%s\n' "$@" > "$saved.new"
    if test -f "$b/CMakeCache.txt" && ! cmp -s "$saved.new" "$saved"; then
        if test -n "${KEEP:-}"; then
            log "$name: cmake arguments changed, reconfiguring in place (KEEP is set)"
        else
            log "$name: cmake arguments changed, removing $b"
            rm -rf -- "$b"
        fi
    fi

    run cmake -GNinja -S "$src" -B "$b" "$@"
    mv -f -- "$saved.new" "$saved"
    run cmake --build "$b" -j "$JOBS"
    run cmake --install "$b"
}

# mingw-w64 ships no CMakeLists.txt anywhere in its tree, so headers, CRT and
# winpthreads have to go through autoconf.  These do keep a stamp: re-running
# configure costs minutes and buys nothing.  What the stamp is checked against
# is the configure arguments and the source commit, because a --sync moves the
# checkout without changing an argument and make then reuses objects built from
# the old sources.  That is how a crt2u.o outlived the removal of the symbols
# it imports while the crt2.o beside it was rebuilt, and only -municode links
# ever pull that object.
#
# MSYS sh and make fork heavily; a Cygwin fork failure
# shows up as exit 0xb00 (SIGSEGV << 8).  Recoverable:
# the .done witness means a re-run resumes here.  If it
# recurs, run msys64's rebaseall.
autoconf_stage() {
    local name=$1 src=$2 witness=$3
    shift 3
    local b=$builddir/$name saved=$builddir/.args-$name rev

    mkdir -p -- "$builddir"
    rev=$(git -C "$src" rev-parse HEAD 2>/dev/null) || rev=no-git
    printf '%s\n' "$rev" "$@" > "$saved.new"
    if test -d "$b" && ! cmp -s "$saved.new" "$saved"; then
        if test -n "${KEEP:-}"; then
            # Dropping the stamp alone re-runs configure and make over the
            # objects already there, which is all KEEP promises.
            log "$name: configure arguments or source commit changed, reconfiguring in place (KEEP is set)"
            rm -f -- "$b/.done"
        else
            log "$name: configure arguments or source commit changed, removing $b"
            rm -rf -- "$b"
        fi
    fi
    if test -f "$b/.done" && test -e "$witness"; then
        log "$name: already installed"
        mv -f -- "$saved.new" "$saved"
        return 0
    fi
    mkdir -p -- "$b"
    (cd -- "$b"
     # unixpath: a drive colon in $srcdir splits autoconf's aux-dir search.
     run "$SH" "$(unixpath "$src")/configure" "$@"
     run "$MAKE" -j"$JOBS"
     run "$MAKE" install)
    touch -- "$b/.done"
    mv -f -- "$saved.new" "$saved"
}

##### stages #################################################################

stage_stage1() {
    log "stage1: native clang+lld, statically linked, no LTO"
    need "$bootstrap_cc" "$bootstrap_cxx"
    # __clang__ is the exact predicate for the flags below. A --version grep
    # misses clang-derived compilers whose banner names their own vendor.
    if printf '#ifndef __clang__\n#error no\n#endif\n' |
            "$bootstrap_cc" -E -x c - >/dev/null 2>&1; then
        bootstrap_clang=1
    fi
    log "stage1: bootstrap $bootstrap_cc${bootstrap_clang:+ (clang)}"
    checkout "$LLVM_SRC" https://github.com/llvm/llvm-project "$LLVM_COMMIT"
    resolve_resource_dirs
    # DEFAULT_SYSROOT only here: autoconf word-splits CC, so a spaced sysroot
    # cannot travel inside it. stage3 must stay relocatable and gets none.
    #
    # LLVM_USE_SYMLINKS follows CMAKE_HOST_UNIX: a Windows install copies every
    # alias instead of linking it, starting with three 103 MB clang binaries.
    #
    # Projects are fixed here rather than $LLVM_PROJECTS: stage1 only compiles
    # stage3 and the runtimes, so clangd and lldb would be built and never used.
    argv_begin
    set -- $(preset_no_autodeps; preset_no_dylib; preset_bootstrap_link) \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$stage1" \
        -DCMAKE_C_COMPILER="$bootstrap_cc" \
        -DCMAKE_CXX_COMPILER="$bootstrap_cxx" \
        -DLLVM_ENABLE_PROJECTS="clang;lld" \
        -DLLVM_TARGETS_TO_BUILD="$LLVM_TARGETS" \
        -DLLVM_USE_SYMLINKS=ON \
        -DLLVM_ENABLE_LTO=OFF \
        -DDEFAULT_SYSROOT="$sysroot" \
        -DCLANG_DEFAULT_LINKER=lld \
        -DCLANG_DEFAULT_RTLIB=compiler-rt \
        -DCLANG_DEFAULT_UNWINDLIB=libunwind \
        -DCLANG_DEFAULT_CXX_STDLIB=libc++
    argv_end
    cmake_stage stage1 "$LLVM_SRC/llvm" "$@"

    # Anything autoconf-generated that uses libtool asks clang for
    # -print-prog-name=ld, then looks for a program spelled exactly ld.  lld
    # installs ld.lld and never that name, so the alias goes beside clang,
    # where -print-prog-name finds it and answers with an absolute path.
    # stage_links makes the same alias in $PREFIX/bin, long after stage2.
    bin_link "ld$EXE" "ld.lld$EXE" "$stage1/bin"
}

stage_headers() {
    log "stage2: mingw-w64 headers"
    checkout "$MINGW_SRC" https://github.com/mingw-w64/mingw-w64 "$MINGW_COMMIT"
    # No --host: the headers install no compiled artifact, so asking for one
    # only starts a compiler search. INSTALL="install -C" keeps mtimes stable
    # across a re-run, which stops ninja rebuilding the world.
    autoconf_stage mingw-w64-headers "$MINGW_SRC/mingw-w64-headers" \
        "$sysroot/include/windows.h" \
        --prefix="$sysroot" \
        --enable-idl \
        --with-default-win32-winnt="$DEFAULT_WIN32_WINNT" \
        --with-default-msvcrt="$DEFAULT_MSVCRT" \
        INSTALL="install -C"
}

stage_crt() {
    log "stage2: mingw-w64 CRT"
    test -x "$stage1/bin/clang$EXE" ||
        die "stage1 is not built; a bare CC=clang would resolve elsewhere on PATH"
    # configure uses AC_NO_EXECUTABLES, so this runs before compiler-rt exists.
    # The CRT only produces archives; it never links.
    #
    # CFLAGS, not CPPFLAGS: automake's COMPILE rule puts CPPFLAGS first, so -O3
    # there loses to autoconf's default -O2.  Naming CFLAGS replaces that default
    # outright, hence the repeated -g.  Never -flto here: the CRT's objects are
    # linked raw into every binary, and a bitcode crt2.o breaks every link.
    autoconf_stage mingw-w64-crt "$MINGW_SRC/mingw-w64-crt" \
        "$sysroot/lib/libmingw32.a" \
        --host="$TARGET" \
        --prefix="$sysroot" \
        --with-sysroot="$sysroot" \
        --disable-lib32 --enable-lib64 \
        --with-default-msvcrt="$DEFAULT_MSVCRT" \
        --enable-silent-rules \
        --disable-dependency-tracking \
        CFLAGS="-g -O3" \
        CC="clang --target=$TARGET" \
        AR=llvm-ar RANLIB=llvm-ranlib DLLTOOL=llvm-dlltool RC=llvm-windres

    # The driver appends -lssp -lssp_nonshared under -fstack-protector whether
    # or not mingw-w64 built them. Empty archives turn a link error into a no-op.
    local i
    for i in libssp libssp_nonshared; do
        test -f "$sysroot/lib/$i.a" || run llvm-ar rcs "$sysroot/lib/$i.a"
    done
}

stage_builtins() {
    log "stage2: compiler-rt builtins"
    resolve_resource_dirs
    argv_begin
    set -- $(preset_target_compiler) \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$stage1_resource" \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DLLVM_ENABLE_RUNTIMES=compiler-rt \
        -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
        -DCOMPILER_RT_USE_BUILTINS_LIBRARY=ON \
        -DCOMPILER_RT_BUILD_BUILTINS=ON \
        -DCOMPILER_RT_EXCLUDE_ATOMIC_BUILTIN=OFF \
        -DCOMPILER_RT_BUILD_SANITIZERS=OFF \
        -DCOMPILER_RT_BUILD_PROFILE=OFF \
        -DCOMPILER_RT_BUILD_LIBFUZZER=OFF \
        -DCOMPILER_RT_BUILD_MEMPROF=OFF \
        -DCOMPILER_RT_BUILD_ORC=OFF \
        -DCOMPILER_RT_BUILD_XRAY=OFF \
        -DCOMPILER_RT_BUILD_GWP_ASAN=OFF
    argv_end
    cmake_stage compiler-rt-builtins "$LLVM_SRC/runtimes" "$@"
    # Two homes: stage1 needs the builtins to link stage3, and the shipped
    # toolchain needs its own copy in a resource dir that does not exist yet.
    run cmake --install "$builddir/compiler-rt-builtins" --prefix "$resource_dir"
}

stage_libunwind() {
    log "stage2: libunwind"
    # Its own stage so that -flto can never reach it. Compiled to bitcode, the
    # LTO pass infers nounwind on _Unwind_RaiseException and a release build
    # then terminates instead of entering a catch block -- silently, and only
    # when inlining happens to line up. -fno-lto rather than merely omitting
    # -flto, so a flag inherited from elsewhere cannot turn it back on.
    argv_begin
    set -- $(preset_target_compiler; preset_libunwind_static) \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$sysroot" \
        -DCMAKE_C_COMPILER_WORKS=TRUE \
        -DCMAKE_CXX_COMPILER_WORKS=TRUE \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DCMAKE_C_FLAGS=-fno-lto \
        -DCMAKE_CXX_FLAGS=-fno-lto \
        -DCMAKE_ASM_FLAGS=-fno-lto \
        -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF \
        -DLLVM_ENABLE_RUNTIMES=libunwind
    argv_end
    cmake_stage libunwind "$LLVM_SRC/runtimes" "$@"
}

stage_libcxx() {
    local cflags cxxflags
    log "stage2: libc++abi and libc++, LTO=$LTO"
    # libunwind is already installed in the sysroot; libcxxabi picks up its
    # headers from there and never links against it, both being static.
    #
    # Bitcode is safe here only because libunwind is not bitcode.  With no
    # nounwind visible on _Unwind_RaiseException there is nothing for
    # FunctionAttrs to propagate into __cxa_throw.
    #
    # UCRT's printf has no 80-bit long double, so %Lf prints 0.000000.  _mingw.h
    # would auto-enable the mingw replacements for C++11 and up, but that clause
    # is vetoed by __MSVCRT_VERSION__ >= 0xE00 (_mingw.h:445-450).  to_string and
    # operator<< are compiled here, so a caller cannot fix it from outside.
    #
    # No -fwhole-program-vtables.  It implies -fsplit-lto-unit, which is a
    # module flag lld refuses to mix, so a plain -flto=thin link against a
    # libc++ built with it dies on "inconsistent LTO Unit splitting".  The
    # consumer would have to pass the flag too, and stage_verify proves it by
    # failing.  -fforce-emit-vtables only feeds it, so it goes as well.
    #
    # No linker flags here.  Both ENABLE_SHARED are off, so the stage archives
    # objects and never links; --lto-O3, --gc-sections and --icf=all are for
    # whoever links libc++.a, and that is where they take effect.
    #
    # -fdenormal-fp-math=dynamic: libc++ is LTO bitcode inlined into the
    # consumer at link time, and the inliner rejects a callee whose denormal
    # mode differs unless the callee is dynamic, accepted under any caller
    # mode (Attributes.cpp:2565-2597).  Consumers build IEEE or preserve-sign.
    cflags="$lto_flag -D__USE_MINGW_ANSI_STDIO=1 -fmerge-all-constants -fdenormal-fp-math=dynamic"
    cxxflags=$cflags
    argv_begin
    set -- $(preset_target_compiler; preset_libcxx_static) \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$sysroot" \
        -DCMAKE_C_COMPILER_WORKS=TRUE \
        -DCMAKE_CXX_COMPILER_WORKS=TRUE \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DCMAKE_C_FLAGS="$cflags" \
        -DCMAKE_CXX_FLAGS="$cxxflags" \
        -DCMAKE_ASM_FLAGS="$lto_flag" \
        -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF \
        -DLLVM_ENABLE_RUNTIMES="libcxxabi;libcxx" \
        -DLIBCXX_INSTALL_MODULES=ON \
        -DLIBCXX_INSTALL_MODULES_DIR="$PREFIX/share/libc++/v1"
    argv_end
    cmake_stage libcxx "$LLVM_SRC/runtimes" "$@"
}

stage_winpthreads() {
    log "stage2: winpthreads"
    test -x "$stage1/bin/clang$EXE" ||
        die "stage1 is not built; a bare CC=clang would resolve elsewhere on PATH"
    autoconf_stage winpthreads "$MINGW_SRC/mingw-w64-libraries/winpthreads" \
        "$sysroot/lib/libwinpthread.a" \
        --host="$TARGET" \
        --prefix="$sysroot" \
        --libdir="$sysroot/lib" \
        --enable-static --disable-shared \
        --enable-silent-rules \
        --disable-dependency-tracking \
        CFLAGS="-g -O3" \
        CC="clang --target=$TARGET" \
        AR=llvm-ar RANLIB=llvm-ranlib DLLTOOL=llvm-dlltool RC=llvm-windres
}

# gendef and widl are host tools, not target libraries, so they install into
# $PREFIX/bin.  Still built with --host=$TARGET: the alternative compiler here
# is MSYS gcc, whose output would carry a msys-2.0.dll dependency.
stage_tools() {
    log "stage2: mingw-w64 gendef and widl"
    test -x "$stage1/bin/clang$EXE" ||
        die "stage1 is not built; a bare CC=clang would resolve elsewhere on PATH"
    checkout "$MINGW_SRC" https://github.com/mingw-w64/mingw-w64 "$MINGW_COMMIT"

    autoconf_stage gendef "$MINGW_SRC/mingw-w64-tools/gendef" \
        "$PREFIX/bin/gendef$EXE" \
        --host="$TARGET" \
        --prefix="$PREFIX" \
        --enable-silent-rules \
        --disable-dependency-tracking \
        CFLAGS="-g -O3" \
        CC="clang --target=$TARGET" \
        AR=llvm-ar RANLIB=llvm-ranlib DLLTOOL=llvm-dlltool RC=llvm-windres

    # --target is what renames it to $TARGET-widl: AC_CANONICAL_TARGET sets
    # program_prefix from target_alias, and only when --target was given.
    #
    # No --with-widl-includedir.  Its default is <prefix>/<target>/include,
    # which is the sysroot, and widl re-derives that path from its own location
    # at run time (tools.h:820), so the prefix stays movable.
    autoconf_stage widl "$MINGW_SRC/mingw-w64-tools/widl" \
        "$PREFIX/bin/$TARGET-widl$EXE" \
        --host="$TARGET" \
        --target="$TARGET" \
        --prefix="$PREFIX" \
        --enable-silent-rules \
        --disable-dependency-tracking \
        CFLAGS="-g -O3" \
        CC="clang --target=$TARGET" \
        AR=llvm-ar RANLIB=llvm-ranlib DLLTOOL=llvm-dlltool RC=llvm-windres

    bin_link "widl$EXE" "$TARGET-widl$EXE"
}

stage_sanitizers() {
    local dll base
    log "stage2: compiler-rt sanitizers, profile and fuzzer"
    resolve_resource_dirs
    # -S runtimes, not -S llvm with ENABLE_PROJECTS=clang: build.sh rebuilt the
    # whole compiler here just to reach compiler-rt.
    # COMPILER_RT_SANITIZERS_TO_BUILD stays unset so this builds everything the
    # target supports; the list build.sh pinned happened to leave asan out.
    #
    # libc++.a holds cxa_exception.cpp.obj but no unwind objects, and the asan
    # DLL links -nodefaultlibs, so the driver never supplies -lunwind. It goes in
    # SANITIZER_COMMON_LINK_LIBS, not COMPILER_RT_UNWINDER_LINK_LIBS: only the
    # former lands after -lc++ (asan/CMakeLists.txt:206-209).
    argv_begin
    set -- $(preset_target_compiler) \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$stage1_resource" \
        -DCMAKE_C_COMPILER_WORKS=TRUE \
        -DCMAKE_CXX_COMPILER_WORKS=TRUE \
        -DLLVM_ENABLE_RUNTIMES=compiler-rt \
        -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
        -DCOMPILER_RT_USE_BUILTINS_LIBRARY=ON \
        -DCOMPILER_RT_BUILD_BUILTINS=OFF \
        -DCOMPILER_RT_BUILD_XRAY=OFF \
        -DSANITIZER_CXX_ABI=libc++ \
        -DSANITIZER_COMMON_LINK_LIBS=unwind
    argv_end
    cmake_stage compiler-rt-sanitizers "$LLVM_SRC/runtimes" "$@"
    run cmake --install "$builddir/compiler-rt-sanitizers" --prefix "$resource_dir"

    # asan ships a DLL, and the resource dir is on no DLL search path, so an
    # -fsanitize=address binary cannot start.  llvm-mingw moves it to the sysroot
    # and copies it to bin; one relative link keeps a single copy and leaves the
    # prefix movable.  It will not survive being zipped.
    #
    # ln, not cmake -E create_symlink.  cmake stores the target string verbatim,
    # and a relative reparse point holding forward slashes is unreadable to every
    # native process, the loader included.  ln normalises the separators, under
    # busybox as well.  The target has to exist when the link is made, or the
    # file/directory flag is guessed and the result dangles.
    mkdir -p -- "$PREFIX/bin"
    for dll in "$resource_dir"/lib/windows/*.dll; do
        test -f "$dll" || continue
        base=${dll##*/}
        rm -f -- "$PREFIX/bin/$base"
        run ln -s -- "../lib/clang/$llvm_major/lib/windows/$base" "$PREFIX/bin/$base"
        test -e "$PREFIX/bin/$base" || die "dangling link: $PREFIX/bin/$base"
    done
}

stage_openmp() {
    log "stage2: libomp"
    # The one shared library in the toolchain, and not a choice: WIN32 with
    # LIBOMP_ENABLE_SHARED off is a FATAL_ERROR (runtime/CMakeLists.txt:344).
    #
    # openmp/runtime enables ASM_MASM under WIN32, so CMake goes looking for
    # ml64.exe. llvm-ml stands in, but assembles as ml unless told -m64.
    local masmflags=
    case "$TARGET" in
        x86_64-*) masmflags=-m64 ;;
    esac
    argv_begin
    set -- $(preset_target_compiler) \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$sysroot" \
        -DCMAKE_C_COMPILER_WORKS=TRUE \
        -DCMAKE_CXX_COMPILER_WORKS=TRUE \
        -DCMAKE_ASM_MASM_COMPILER="$stage1/bin/llvm-ml$EXE" \
        -DLLVM_ENABLE_RUNTIMES=openmp \
        -DLIBOMP_ASMFLAGS="$masmflags"
    argv_end
    cmake_stage openmp "$LLVM_SRC/runtimes" "$@"

    # libomp installs into $sysroot/bin, which is on no DLL search path, so an
    # -fopenmp binary exits 127 before main.  Same problem and same remedy as the
    # asan DLL in stage_sanitizers.
    mkdir -p -- "$PREFIX/bin"
    for dll in "$sysroot"/bin/*.dll; do
        test -f "$dll" || continue
        base=${dll##*/}
        rm -f -- "$PREFIX/bin/$base"
        run ln -s -- "../$TARGET/bin/$base" "$PREFIX/bin/$base"
        test -e "$PREFIX/bin/$base" || die "dangling link: $PREFIX/bin/$base"
    done
}

# Every LLDB_ENABLE_* defaults to Auto, so a build that can see /clang64 links
# liblldb against its DLLs and the prefix stops being relocatable.
preset_lldb() {
    case ";$LLVM_PROJECTS;" in *";lldb;"*) ;; *) return 0 ;; esac
    if test "$WITH_LIBXML2" = 1; then
        printf '%s\n' -DLLDB_ENABLE_LIBXML2=ON
    else
        printf '%s\n' -DLLDB_ENABLE_LIBXML2=OFF
    fi
    printf '%s\n' \
        -DLLDB_ENABLE_PYTHON=OFF \
        -DLLDB_ENABLE_LUA=OFF \
        -DLLDB_ENABLE_LIBEDIT=OFF \
        -DLLDB_ENABLE_CURSES=OFF \
        -DLLDB_ENABLE_LZMA=OFF \
        -DLLDB_INCLUDE_TESTS=OFF
}
# Emitted only when libxml2 was built. Must follow preset_no_autodeps, which
# turns LLVM_ENABLE_LIBXML2 off; cmake keeps the last -D for a key.
preset_libxml2() {
    test "$WITH_LIBXML2" = 1 || return 0
    printf '%s\n' \
        -DLLVM_ENABLE_LIBXML2=FORCE_ON \
        -DCLANG_ENABLE_LIBXML2=ON \
        -DLIBXML2_INCLUDE_DIR="$xml2root/include/libxml2" \
        -DLIBXML2_LIBRARY="$xml2root/lib/libxml2.a"
}

stage_libxml2() {
    if test "$WITH_LIBXML2" != 1; then
        log "libxml2: skipped, WITH_LIBXML2=$WITH_LIBXML2"
        return 0
    fi
    log "stage2: libxml2, static"
    checkout "$LIBXML2_SRC" https://github.com/GNOME/libxml2 "$LIBXML2_COMMIT"
    argv_begin
    set -- $(preset_target_compiler) \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$xml2root" \
        -DCMAKE_C_COMPILER_WORKS=TRUE \
        -DCMAKE_CXX_COMPILER_WORKS=TRUE \
        -DBUILD_SHARED_LIBS=OFF \
        -DLIBXML2_WITH_ICONV=OFF \
        -DLIBXML2_WITH_LZMA=OFF \
        -DLIBXML2_WITH_ZLIB=OFF \
        -DLIBXML2_WITH_PYTHON=OFF \
        -DLIBXML2_WITH_PROGRAMS=OFF \
        -DLIBXML2_WITH_TESTS=OFF
    argv_end
    cmake_stage libxml2 "$LIBXML2_SRC" "$@"
}

# lcov is pure perl; it reads llvm-cov's lcov-format export.  Upstream's own
# install target wants Sphinx, rejects a d:/-style prefix, and bakes absolute
# paths, so the files are placed by hand.
stage_lcov() {
    local i missing=
    log "stage2: lcov and genhtml"
    need perl install
    checkout "$LCOV_SRC" https://github.com/linux-test-project/lcov "$LCOV_COMMIT"

    # lcovutil.pm loads all three unconditionally, so a missing one is a load
    # failure in genhtml rather than a lost feature.  The installed shebang is
    # 'env perl', so probe the perl that PATH resolves to.
    for i in Capture::Tiny DateTime Devel::StackTrace; do
        perl -M"$i" -e '' >/dev/null 2>&1 || missing="$missing $i"
    done
    test -z "$missing" || die "$(command -v perl) lacks perl modules:$missing
  pacman -S perl-Capture-Tiny
  cpan DateTime Devel::StackTrace   # DateTime is XS, needs a compiler"

    mkdir -p -- "$PREFIX/bin" "$PREFIX/lib/lcov" "$PREFIX/etc"
    # Rewriting 'use lib' beats fix.pl --fixlibdir, which drops FindBin and
    # hardcodes the path, pinning the prefix.
    for i in lcov genhtml geninfo genpng gendesc llvm2lcov perl2lcov; do
        sed -e '1s|^#!.*|#!/usr/bin/env perl|' \
            -e 's|FindBin::RealBin/\.\./lib"|FindBin::RealBin/../lib/lcov"|' \
            "$LCOV_SRC/bin/$i" > "$PREFIX/bin/$i"
        chmod 755 -- "$PREFIX/bin/$i"
        grep -q 'FindBin::RealBin/\.\./lib/lcov"' "$PREFIX/bin/$i" ||
            die "lcov: 'use lib' rewrite did not match in bin/$i"
    done
    for i in py2lcov xml2lcov xml2lcovutil.py; do
        run install -m 755 -- "$LCOV_SRC/bin/$i" "$PREFIX/bin/$i"
    done
    run install -m 644 -- "$LCOV_SRC/lib/lcovutil.pm" "$PREFIX/lib/lcov/lcovutil.pm"
    run install -m 644 -- "$LCOV_SRC/lcovrc" "$PREFIX/etc/lcovrc"

    # lcovutil.pm:115 assigns $VERSION from a backtick call to get_version.sh,
    # in the install directory, on every load.  That script is bash-only and
    # asks git describe, which a --depth 1 tag fetch cannot answer, so the
    # values come from $LCOV_COMMIT instead: an exact tag minus its v, and
    # upstream's own fallback for the release word.
    run perl "$LCOV_SRC/bin/fix.pl" \
        --version "${LCOV_COMMIT#v}" --release beta \
        --fixver --exec "$PREFIX/lib/lcov/lcovutil.pm"
    grep -q '^our \$VERSION *= *"' "$PREFIX/lib/lcov/lcovutil.pm" ||
        die "lcov: --fixver did not rewrite \$VERSION in lcovutil.pm"
}

stage_stage3() {
    log "stage3: final toolchain"
    resolve_resource_dirs
    local cflags= ldflags=
    if test "$WITH_LIBXML2" = 1; then
        cflags=-DLIBXML_STATIC
        ldflags=-lbcrypt
    fi
    # No DEFAULT_SYSROOT: findClangRelativeSysroot (MinGW.cpp:475) probes
    # <clang-bin>/../<arch>-w64-mingw32, which is where stage2 installed.
    # Baking the path in would only make the prefix unmovable.
    argv_begin
    set -- $(preset_no_autodeps; preset_no_dylib; preset_libxml2; preset_lldb; \
             preset_static_link "$cflags" "$ldflags") \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_SYSROOT="$sysroot" \
        -DCMAKE_C_COMPILER="$stage1/bin/clang$EXE" \
        -DCMAKE_CXX_COMPILER="$stage1/bin/clang++$EXE" \
        -DCMAKE_AR="$stage1/bin/llvm-ar$EXE" \
        -DCMAKE_RANLIB="$stage1/bin/llvm-ranlib$EXE" \
        -DCMAKE_RC_COMPILER="$stage1/bin/llvm-rc$EXE" \
        -DCMAKE_C_COMPILER_TARGET="$TARGET" \
        -DCMAKE_CXX_COMPILER_TARGET="$TARGET" \
        -DLLVM_ENABLE_PROJECTS="$LLVM_PROJECTS" \
        -DLLVM_TARGETS_TO_BUILD="$LLVM_TARGETS" \
        -DLLVM_DEFAULT_TARGET_TRIPLE="$TARGET" \
        -DLLVM_USE_LINKER=lld \
        -DLLVM_PARALLEL_LINK_JOBS="$LINK_JOBS" \
        -DLLVM_USE_SYMLINKS=ON \
        -DLLVM_ENABLE_LTO=OFF \
        -DCLANG_DEFAULT_LINKER=lld \
        -DCLANG_DEFAULT_RTLIB=compiler-rt \
        -DCLANG_DEFAULT_UNWINDLIB=libunwind \
        -DCLANG_DEFAULT_CXX_STDLIB=libc++
    argv_end
    cmake_stage llvm "$LLVM_SRC/llvm" "$@"
}

##### verification ###########################################################

# Anything importing a DLL outside this set is not self-contained. WINHTTP is
# expected: the debuginfod-capable tools link it.
SYSTEM_DLLS="kernel32.dll ntdll.dll advapi32.dll user32.dll ole32.dll
oleaut32.dll shell32.dll version.dll ws2_32.dll dbghelp.dll psapi.dll
iphlpapi.dll crypt32.dll secur32.dll bcrypt.dll rpcrt4.dll gdi32.dll
comdlg32.dll winmm.dll imm32.dll setupapi.dll msvcrt.dll winhttp.dll"

scan_imports() (
    readobj=$1/bin/llvm-readobj$EXE
    test -x "$readobj" || die "no llvm-readobj in $1/bin"
    cd -- "$1/bin"
    own=$(ls *.dll 2>/dev/null | tr 'A-Z' 'a-z' | tr '\n' ' ')
    sys=$(printf '%s' "$SYSTEM_DLLS" | tr '\n' ' ')
    bad=0
    for f in *.exe *.dll; do
        test -f "$f" || continue
        foreign=
        for d in $("$readobj" --coff-imports "$f" | sed -n 's/^  Name: //p' | sort -u); do
            l=$(printf '%s' "$d" | tr 'A-Z' 'a-z')
            case "$l" in api-ms-win-*) continue ;; esac
            case " $sys " in *" $l "*) continue ;; esac
            case " $own " in *" $l "*) continue ;; esac
            foreign="$foreign $d"
        done
        if test -n "$foreign"; then
            printf 'foreign import: %s:%s\n' "$f" "$foreign" >&2
            bad=1
        fi
    done
    test $bad -eq 0
    echo \* > "$1/.rsync-exclude"
)

# Bitcode members open with the BC magic, native COFF ones do not.  The member
# has to be named: libunwind.a also holds two .S objects, which stay native
# under -flto whatever the flags were and would answer the question wrong.
# An upstream rename dies here rather than turning the check into a no-op.
member_is_bitcode() {
    local ar=$PREFIX/bin/llvm-ar$EXE m
    m=$("$ar" t "$1" | grep -- "$2" | sed -n 1p) || die "$1 has no member matching $2"
    test "$("$ar" p "$1" "$m" | head -c 2)" = BC
}

stage_verify() {
    local t=$builddir/verify rd u clean tmp built_lto a
    # env -i so that neither msys2 nor an older prefix can satisfy an import
    # that the new toolchain should have satisfied itself. The native branch
    # needs DOS paths and ';', since a busybox driver cannot exec /d/... at all.
    #
    # TMP has to be handed through: env -i drops it, GetTempPath then falls back
    # to the Windows directory, and clang dies with "unable to make temporary
    # file". A DOS path, because the process reading it is native.
    case $PATHSEP in
        ';') u=$PREFIX
             clean="PATH=$u/bin;C:/Windows/System32;C:/Windows" ;;
        *)   u=$(unixpath "$PREFIX")
             clean="PATH=$u/bin:/c/Windows/System32:/c/Windows" ;;
    esac
    tmp="TMP=$(winpath "$t")"

    log "verify: imports"
    scan_imports "$PREFIX" || die "$PREFIX is not self-contained"

    log "verify: resource dir"
    rd=$("$PREFIX/bin/clang$EXE" -print-resource-dir)
    test -d "$rd" || die "resource dir $rd does not exist"
    test -f "$rd/lib/windows/libclang_rt.builtins-x86_64.a" ||
        die "no builtins in $rd/lib/windows"

    log "verify: archive formats"
    if member_is_bitcode "$sysroot/lib/libunwind.a" Unwind-seh; then
        die "libunwind.a is bitcode; a catch under LTO will terminate"
    fi
    # What libc++ was actually built with, not what --lto says on this run:
    # verify is its own stage and defaulting to OFF condemns a healthy sysroot.
    built_lto=$lto_flag
    if test -f "$builddir/.args-libcxx"; then
        case $(sed -n 's/^-DCMAKE_CXX_FLAGS=//p' "$builddir/.args-libcxx") in
            *-flto*) built_lto=-flto ;;
            *) built_lto= ;;
        esac
    fi
    for a in libc++.a libc++abi.a; do
        if test -n "$built_lto"; then
            member_is_bitcode "$sysroot/lib/$a" exception ||
                die "$a is native COFF though libcxx was built with LTO"
        elif member_is_bitcode "$sysroot/lib/$a" exception; then
            die "$a is bitcode though libcxx was built without LTO"
        fi
    done
    # compiler-rt forces -fno-lto on itself (AddCompilerRT.cmake), so bitcode
    # here means the flag leaked in and every non-LTO link would break.
    if member_is_bitcode "$rd/lib/windows/libclang_rt.builtins-x86_64.a" .; then
        die "libclang_rt.builtins-x86_64.a is bitcode; non-LTO links will fail"
    fi

    log "verify: compile and run"
    rm -rf -- "$t"
    mkdir -p -- "$t"
    # Exceptions, threads and iostreams, because a hello-world that only calls
    # WriteFile passes even with a broken libc++.
    cat > "$t/t.cpp" <<'CXX'
#include <iostream>
#include <stdexcept>
#include <thread>
#include <vector>

static int worker(int n)
{
    if (n < 0)
        throw std::runtime_error("negative");
    return n * 2;
}

int main()
{
    std::vector<std::thread> ts;
    std::vector<int> out(4);
    for (int i = 0; i < 4; ++i)
        ts.emplace_back([i, &out] { out[i] = worker(i); });
    for (auto& t : ts)
        t.join();
    int sum = 0;
    for (int i : out)
        sum += i;
    try {
        (void)worker(-1);
    } catch (const std::runtime_error& e) {
        std::cout << "ok " << sum << " " << e.what() << std::endl;
        return 0;
    }
    std::cout << "no throw" << std::endl;
    return 1;
}
CXX
    # -municode swaps crt2u.o in for crt2.o.  Nothing else here links that
    # object and it carries its own copy of the startup code, so a CRT whose
    # objects come from more than one source revision goes unnoticed until a
    # user program uses wmain.
    cat > "$t/tw.cpp" <<'CXX'
#include <cstdio>
#include <stdexcept>

int wmain(int, wchar_t**)
{
    try {
        throw std::runtime_error("negative");
    } catch (const std::runtime_error& e) {
        std::printf("ok %s\n", e.what());
        return 0;
    }
    return 1;
}
CXX
    (cd -- "$t"
     run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' \
         "$u/bin/clang++$EXE" -std=c++20 -O2 t.cpp -o t.exe
     test "$(run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' ./t.exe)" = "ok 12 negative" ||
         die "the test program did not produce the expected output"

     # Run whether or not the toolchain itself was built with LTO: what is
     # under test is user code merged with runtime bitcode, which is the only
     # configuration where a nounwind leaking out of libunwind would show up.
     for lto in -flto=full -flto=thin; do
         run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' \
             "$u/bin/clang++$EXE" -std=c++20 -O2 "$lto" t.cpp -o t-lto.exe
         out=$(run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' ./t-lto.exe) ||
             die "the test program died under $lto"
         test "$out" = "ok 12 negative" || die "wrong output under $lto: $out"
     done

     run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' \
         "$u/bin/clang++$EXE" -std=c++20 -O2 -municode tw.cpp -o tw.exe
     test "$(run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' ./tw.exe)" = "ok negative" ||
         die "the -municode test program did not produce the expected output"

     run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' \
         "$u/bin/clang++$EXE" -std=c++20 -g -fsanitize=address,undefined t.cpp -o t-asan.exe
     run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' ./t-asan.exe

     run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' \
         "$u/bin/clang++$EXE" -std=c++20 -O1 -fprofile-instr-generate -fcoverage-mapping \
         t.cpp -o t-cov.exe
     run env -i "$clean" "$tmp" SYSTEMROOT='C:\Windows' LLVM_PROFILE_FILE=t.profraw ./t-cov.exe
     test -f t.profraw || die "no profile written")
}


# One link, target named relative to $PREFIX/bin so the prefix stays movable.
# ln rather than cmake -E create_symlink, for the reason stage_sanitizers gives.
bin_link() {
    local d=${3:-$PREFIX/bin}
    test -e "$d/$2" || die "cannot link $1: $d/$2 is missing"
    if test -f "$d/$1" && test ! -L "$d/$1"; then
        die "$d/$1 is a real file; refusing to replace it with a link"
    fi
    rm -f -- "$d/$1"
    run ln -s -- "$2" "$d/$1"
    test -e "$d/$1" || die "dangling link: $d/$1"
}

stage_links() {
    log "stage3: driver and binutils aliases"
    # clang reads its own argv[0]: a name ending in c++, g++ or clang++ selects
    # C++, and a <triple>- prefix selects the target.  llvm-mingw compiles
    # wrappers/clang-target-wrapper.c to do this; with LLVM_DEFAULT_TARGET_TRIPLE
    # already baked into stage3 a plain symlink is enough, verified for both the
    # prefixed and the bare names.
    #
    # LLVM installs clang, clang++, clang-cl and clang-cpp itself.  Everything
    # here is a name it does not know about.
    local n p
    test -x "$PREFIX/bin/clang$EXE" || die "no clang in $PREFIX/bin; run stage3 first"

    for n in cc c99 c11 c++ gcc g++ as; do
        bin_link "$n$EXE" "clang$EXE"
        bin_link "$TARGET-$n$EXE" "clang$EXE"
    done
    bin_link "$TARGET-clang$EXE" "clang$EXE"
    bin_link "$TARGET-clang++$EXE" "clang$EXE"
    bin_link "$TARGET-clang-scan-deps$EXE" "clang-scan-deps$EXE"

    # GNU binutils names.  llvm-ar reads argv[0] and acts as ranlib when called
    # through the ranlib name, so each alias points at its own llvm-* tool
    # rather than at one dispatcher.
    for p in addr2line:llvm-addr2line ar:llvm-ar c++filt:llvm-cxxfilt \
             dlltool:llvm-dlltool nm:llvm-nm objcopy:llvm-objcopy \
             objdump:llvm-objdump ranlib:llvm-ranlib readelf:llvm-readelf \
             size:llvm-size strings:llvm-strings strip:llvm-strip \
             windres:llvm-windres ld:ld.lld; do
        bin_link "${p%%:*}$EXE" "${p#*:}$EXE"
        bin_link "$TARGET-${p%%:*}$EXE" "${p#*:}$EXE"
    done
    # Some build systems look for the tool under its llvm- name with the target
    # prefix in front.
    bin_link "$TARGET-llvm-ar$EXE" "llvm-ar$EXE"
    bin_link "$TARGET-llvm-ranlib$EXE" "llvm-ranlib$EXE"
}
##### dispatch ###############################################################

if test $# -eq 0; then
    set -- $stages
fi
for s in "$@"; do
    case " $stages " in
        *" $s "*) ;;
        *) die "unknown stage $s; known: $stages" ;;
    esac
done

log "prefix  $PREFIX"
log "sysroot $sysroot"
log "stage1  $stage1"
log "build   $builddir"
log "llvm    $LLVM_SRC, $LLVM_VERSION"

for s in "$@"; do
    "stage_$s"
done

log "done"
