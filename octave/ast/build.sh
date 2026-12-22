#!/bin/sh
# Build ast_json.oct and the libnofold.so LD_PRELOAD shim.
set -e
cd "$(dirname "$0")"
mkoctfile -std=c++20 ast_json.cc -ldl
INC=$(mkoctfile -p INCFLAGS)
CXXFLAGS=$(mkoctfile -p ALL_CXXFLAGS)
LIBDIR=$(mkoctfile -p OCTLIBDIR)
g++ -std=c++20 -shared -fPIC $CXXFLAGS $INC nofold.cc -o libnofold.so -L"$LIBDIR" -loctinterp -loctave
rm -f ast_json.o
