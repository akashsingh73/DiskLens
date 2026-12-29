#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $(uname -s) != Linux ]]; then
    echo "Run this build on Linux." >&2
    exit 1
fi

export CC="${CC:-clang}" CXX="${CXX:-clang++}"
swift test
swift build -c release --static-swift-stdlib
scanner="$(swift build -c release --show-bin-path)/disklens-scan"
desktop=.build/desktop
cmake -S Portable/Desktop -B "$desktop" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_TESTING=ON -DDISKLENS_SCANNER="$scanner"
cmake --build "$desktop" --parallel 3
ctest --test-dir "$desktop" --output-on-failure

name="DiskLens-linux-$(uname -m)"
dest=".build/dist/$name"
cmake --install "$desktop" --prefix "$PWD/$dest"
cp LICENSE Portable/README.md "$dest/"
cp Library/README.md "$dest/Library.md"
strip "$dest/DiskLens" "$dest/disklens-scan"
files=("$name/DiskLens" "$name/disklens-scan" "$name/README.md" "$name/Library.md" "$name/LICENSE" "$name/Inter-NOTICE.txt")
for item in disklens-cloud Cloud-NOTICES.txt; do
    if [[ -f "$dest/$item" ]]; then files+=("$name/$item"); fi
done
tar -czf "$dest.tar.gz" -C .build/dist "${files[@]}"
echo "Built $dest.tar.gz"
