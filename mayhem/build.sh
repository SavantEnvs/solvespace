#!/usr/bin/env bash
#
# mayhem/build.sh — build SolveSpace's fuzz harnesses and its own test suite.
#
# Runs inside the commit image as `mayhem` in /mayhem. Re-runnable and air-gapped: the only
# sources not in the checkout are the libdxfrw and mimalloc git submodules, which the Dockerfile
# caches (pinned to the submodule commits) under /opt/toolchains/deps and this script copies into
# the empty submodule directories when they are not checked out. zlib/libpng/freetype/cairo/eigen
# come from apt.
#
#   build-fuzz/   project built with $SANITIZER_FLAGS $DEBUG_FLAGS (ASan+UBSan, DWARF 3); the harnesses
#                 are linked with the solvespace-cli link line, the CLI's object swapped for the harness.
#   build-tests/  project + solvespace-testsuite with the project's normal flags (oracle for test.sh).
# Both directories are covered by upstream's .gitignore (/build*/).
set -euo pipefail

[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${STANDALONE_FUZZ_MAIN:=/opt/mayhem/StandaloneFuzzTargetMain.c}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

SRC="${SRC:-/mayhem}"
cd "$SRC"

# 0) Submodule sources from the in-image cache (no network).
LIBDXFRW_DEP=/opt/toolchains/deps/libdxfrw-8359399ff3eb96aec14fb160c9a5bc4796b60717/src
MIMALLOC_DEP=/opt/toolchains/deps/mimalloc-f81bf1b31af819a31195e08f9546dc80f8931587/src
for pair in "extlib/libdxfrw:$LIBDXFRW_DEP" "extlib/mimalloc:$MIMALLOC_DEP"; do
  dst="${pair%%:*}"; dep="${pair#*:}"
  if [ ! -f "$dst/CMakeLists.txt" ]; then
    [ -d "$dep" ] || { echo "missing cached submodule source $dep" >&2; exit 1; }
    mkdir -p "$dst"
    cp -a "$dep/." "$dst/"
    chmod -R u+w "$dst"
  fi
done

COMMON_CMAKE=(-G Ninja -DENABLE_GUI=OFF -DENABLE_CLI=ON -DENABLE_OPENMP=OFF -DENABLE_LTO=OFF
              -DCMAKE_EXPORT_COMPILE_COMMANDS=ON)

# 1) Sanitized project build (fuzz flavour), with libFuzzer's coverage instrumentation on the project
#    itself (fuzzer-no-link) so the fuzzer sees edges in SolveSpace, not just in the harness.
FUZZ_CFLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS"
case " $LIB_FUZZING_ENGINE " in *-fsanitize=fuzzer*) FUZZ_CFLAGS="$FUZZ_CFLAGS -fsanitize=fuzzer-no-link" ;; esac
# UBSan relaxation (only this one check; ASan and the rest of UBSan stay halting): shift-base.
# libdxfrw's dwgBuffer::getBERawShort16 (extlib/libdxfrw/intern/dwgbuffer.cpp:828) does
# `(char)b << 8` on a signed char, which is UB before C++20 but defined (and identical) from C++20
# on. It fires on most real DWG files (8 of 13 LibreDWG samples), so with it halting the
# import-dwg target never gets past the section map into processDwg.
case " $SANITIZER_FLAGS " in *undefined*) FUZZ_CFLAGS="$FUZZ_CFLAGS -fno-sanitize=shift-base" ;; esac
cmake -S . -B build-fuzz "${COMMON_CMAKE[@]}" -DENABLE_TESTS=OFF \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo \
  -DCMAKE_C_FLAGS="$FUZZ_CFLAGS" \
  -DCMAKE_CXX_FLAGS="$FUZZ_CFLAGS" \
  -DCMAKE_C_FLAGS_RELWITHDEBINFO="-O1 -DNDEBUG" \
  -DCMAKE_CXX_FLAGS_RELWITHDEBINFO="-O1 -DNDEBUG"
cmake --build build-fuzz -j"$MAYHEM_JOBS" --target solvespace-cli

# 2) Harnesses: reuse the CLI's compile flags and link line (resources, cairo, freetype, ...).
python3 - "$SRC" <<'PY' > build-fuzz/harness-flags.txt
import json, shlex, sys
src = sys.argv[1]
for e in json.load(open(f"{src}/build-fuzz/compile_commands.json")):
    if e["file"].endswith("platform/entrycli.cpp"):
        args = e.get("arguments") or shlex.split(e["command"])
        keep, skip = [], False
        for a in args[1:]:
            if skip: skip = False; continue
            if a in ("-o", "-c", "-MF", "-MT"): skip = True; continue
            if a in ("-MD",) or a.endswith("entrycli.cpp"): continue
            keep.append(a)
        print(" ".join(shlex.quote(a) for a in keep))
        break
else:
    sys.exit("entrycli.cpp not in compile_commands.json")
PY
# The CLI's final link command (Ninja runs it from build-fuzz/).
ninja -C build-fuzz -t commands solvespace-cli | tail -n 1 > build-fuzz/cli-link.txt
grep -q 'entrycli.cpp.o' build-fuzz/cli-link.txt || { echo "unexpected CLI link line" >&2; exit 1; }
LINK_ARGS=$(python3 - build-fuzz/cli-link.txt <<'PY2'
import shlex, sys
line = open(sys.argv[1]).read().strip()
line = next(p for p in line.split(" && ") if "entrycli.cpp.o" in p)
args = shlex.split(line)
out, skip = [], False
for a in args[1:]:
    if skip: skip = False; continue
    if a == "-o": skip = True; continue
    if a.endswith("entrycli.cpp.o"): continue
    out.append(a)
print(" ".join(shlex.quote(a) for a in out))
PY2
)
HFLAGS=$(cat build-fuzz/harness-flags.txt)

$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o build-fuzz/standalone_main.o
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o build-fuzz/lsan_off.o

declare -A MODES=([slvs_export_dxf]=1 [slvs_export_mesh]=2 [slvs_export_step]=3 [import_dxf]=4 [import_dwg]=5
                [slvs_thumbnail]=6 [slvs_regenerate]=7)
for name in "${!MODES[@]}"; do
  obj="$SRC/build-fuzz/fuzz_${name}.o"
  eval "$CXX $HFLAGS $SANITIZER_FLAGS $DEBUG_FLAGS -DFUZZ_MODE=${MODES[$name]} \
        -c \"$SRC/mayhem/fuzz_solvespace.cpp\" -o \"$obj\""
  # Binaries live in build-fuzz/bin next to solvespace-cli so the resource lookup
  # (<exe dir>/../res) finds build-fuzz/res.
  (cd build-fuzz && eval "$CXX $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE \"$obj\" \
        lsan_off.o $LINK_ARGS -o bin/fuzz_${name}")
  (cd build-fuzz && eval "$CXX $SANITIZER_FLAGS $DEBUG_FLAGS \"$obj\" standalone_main.o \
        lsan_off.o $LINK_ARGS -o bin/fuzz_${name}-standalone")
done

# 3) Test suite with the project's normal flags (test.sh only runs it).
cmake -S . -B build-tests "${COMMON_CMAKE[@]}" -DENABLE_TESTS=ON \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS"
cmake --build build-tests -j"$MAYHEM_JOBS" --target solvespace-testsuite solvespace-cli

ls -l build-fuzz/bin/
