# Sourced by run-checks.sh. All binaries, modules and compiler caches are local
# to the checkout. No files in a run's disposable OUT are build inputs.
build_package() {
  # PhotoCullCore links image-core's Rust staticlib; build it first (a cargo
  # no-op when nothing changed). A bare `swift build` on a fresh checkout fails
  # at link time instead: "library 'photocull_image' not found".
  "$ROOT/scripts/build-image-core.sh"
  # Swift Build in Swift 6.4's Command Line Tools rebuilt the app on the
  # second invocation after a clean build. Use SwiftPM's incremental native backend.
  local pm=(--package-path "$ROOT" -c debug --build-system native
    --cache-path "$ROOT/.build/swiftpm-cache"
    --config-path "$ROOT/.build/swiftpm-config"
    --security-path "$ROOT/.build/swiftpm-security")
  swift build "${pm[@]}" "$@"
  PM_BIN="$ROOT/.build/debug"
}

# Stage writes in the same directory tree and replace the destination, never
# open an existing cache file for writing. BSD mv -h also refuses to follow a
# destination symlink to a directory.
publish_check_file() {
  [[ ! -d "$2" || -L "$2" ]] || refuse "Expected check cache file, found directory: $2"
  mv -fh -- "$1" "$2"
}

cache_source() (
  local src=$1 dest=$2 stage
  shift 2
  stage=$(mktemp "${dest%/*}/.source-XXXXXXXX")
  trap 'rm -f -- "$stage"' EXIT
  if [[ $# == 0 ]]; then
    cp -- "$src" "$stage"
  else
    perl -0777 -pe "$1" "$src" > "$stage"
  fi
  if ! cmp -s "$stage" "$dest"; then publish_check_file "$stage" "$dest"; fi
)

init_check_build() {
  local sdk sdk_build target
  sdk=$(xcrun --sdk macosx --show-sdk-path)
  target="$(uname -m)-apple-macosx14.0"
  SWIFTC=$(xcrun --sdk macosx --find swiftc)
  sdk_build=$(xcrun --sdk macosx --show-sdk-build-version)
  TOOLCHAIN=$("$SWIFTC" -version 2>&1)
  TOOLCHAIN="$TOOLCHAIN $sdk_build"
  export CLANG_MODULE_CACHE_PATH="$BUILD/module-cache"
  FLAGS=(-Onone -D DEBUG -swift-version 5 -target "$target" -sdk "$sdk"
    -package-name PhotoCull -module-cache-path "$BUILD/module-cache")
  # Core imports PhotoCullImage (Swift wrapper) over CPhotoCullImage (the C ABI
  # of image-core). Both autolink: the wrapper module by -module-link-name, the
  # C module by its modulemap's `link`, so every check binary that imports Core
  # picks up both archives from these search paths.
  IMAGE="$BUILD/image"
  FLAGS+=(-I "$ROOT/Sources/CPhotoCullImage/include" -I "$IMAGE"
    -L "$IMAGE" -L "$ROOT/.build/image-core/lib")
  # The vendored SQLite amalgamation (Sources/CSQLite): its modulemap here, its
  # own archive here. build_sqlite_module() must run before the first
  # compile_check, which fingerprints the archive key of every -I directory.
  # -lCSQLite is explicit because Sources/CSQLite's modulemap has no `link`
  # directive (that one breaks SwiftPM's Linux link step); see the modulemap.
  CLANG=$(xcrun --sdk macosx --find clang)
  HOST_TARGET="$target"
  SQLITE="$BUILD/sqlite"
  FLAGS+=(-I "$SQLITE" -L "$SQLITE" -lCSQLite)
  # Same defines as Package.swift's cSettings for CSQLite, so check binaries run
  # exactly what the app ships. -Wno-ambiguous-macro matches its unsafeFlags.
  SQLITE_CFLAGS=(-target "$HOST_TARGET" -isysroot "$sdk" -O2 -g0 -Wno-ambiguous-macro
    -DSQLITE_THREADSAFE=1 -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_DQS=0
    -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_LOAD_EXTENSION
    -DSQLITE_DEFAULT_FOREIGN_KEYS=1 -DSQLITE_ENABLE_API_ARMOR)
  CORE="$BUILD/core"
  CORE_SOURCES=("$ROOT"/Sources/PhotoCullCore/*.swift)
  APP_SOURCES=()
  local src
  for src in "$ROOT"/Sources/PhotoCullApp/*.swift; do
    [[ ${src##*/} == PhotoCullApp.swift ]] || APP_SOURCES+=("$src")
  done
}

# Fingerprint compiler arguments and input contents, including module build keys
# for the static libraries. A failed build must not leave a usable cache stamp.
compile_check() (
  local dest=$1 stamp=$1.key arg key previous= dir stage file
  local args=()
  shift
  local inputs=("$ROOT/Package.swift" "$ROOT/image-core/include/photocull_image.h"
    "$ROOT/.build/image-core/lib/libphotocull_image.a")
  if [[ "$dest" != "$IMAGE/libPhotoCullImage.a" && -f "$IMAGE/libPhotoCullImage.a.key" ]]; then
    inputs+=("$IMAGE/libPhotoCullImage.a.key")
  fi
  for arg in "$@"; do
    if [[ "$previous" == -I ]]; then
      inputs+=("$arg"/*.a.key)
    else
      case "$arg" in
        *.swift|*.a) inputs+=("$arg") ;;
      esac
    fi
    previous=$arg
  done
  key=$({
    printf '%s\0' "$SWIFTC" "$TOOLCHAIN" "$dest" "${FLAGS[@]}" "$@"
    /usr/bin/shasum -a 256 "${inputs[@]}"
  } | /usr/bin/shasum -a 256)
  if [[ -f "$dest" && -f "$stamp" && $(<"$stamp") == "$key" ]]; then return; fi
  printf 'Building %s\n' "${dest#"$BUILD/"}"
  dir=${dest%/*}
  mkdir -p -- "$dir"
  stage=$(mktemp -d "$dir/.build-XXXXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  previous=
  for arg in "$@"; do
    if [[ "$previous" == -emit-module-path ]]; then
      args+=("$stage/${arg##*/}")
    else
      args+=("$arg")
    fi
    previous=$arg
  done
  rm -f -- "$stamp"
  "$SWIFTC" "${FLAGS[@]}" "${args[@]}" -o "$stage/${dest##*/}"
  for file in "$stage"/*; do publish_check_file "$file" "$dir/${file##*/}"; done
  printf '%s\n' "$key" > "$stage/key"
  publish_check_file "$stage/key" "$stamp"
)

build_check_module() {
  local dir=$1 name=$2
  shift 2
  # If the module was removed independently of its archive, rebuild both.
  [[ -f "$dir/$name.swiftmodule" ]] || rm -f -- "$dir/lib$name.a.key"
  compile_check "$dir/lib$name.a" -parse-as-library -emit-library -static \
    -emit-module -emit-module-path "$dir/$name.swiftmodule" -module-name "$name" "$@"
}

# The vendored SQLite amalgamation as a check module every Core build can
# import: one C source, one archive, and our modulemap next to it. A subshell
# (like compile_check) so the cleanup trap's `stage` stays in scope.
build_sqlite_module() (
  local dir="$SQLITE" dest="$SQLITE/libCSQLite.a" key stage
  mkdir -p -- "$dir"
  cache_source "$ROOT/Sources/CSQLite/include/sqlite3.h" "$dir/sqlite3.h"
  cache_source "$ROOT/Sources/CSQLite/include/module.modulemap" "$dir/module.modulemap"
  key=$({
    printf '%s\0' "$CLANG" "${SQLITE_CFLAGS[@]}" "$dest"
    /usr/bin/shasum -a 256 "$ROOT/Sources/CSQLite/sqlite3.c" \
      "$dir/sqlite3.h" "$dir/module.modulemap"
  } | /usr/bin/shasum -a 256)
  if [[ -f "$dest" && -f "$dest.key" && $(<"$dest.key") == "$key" ]]; then return; fi
  printf 'Building %s\n' "${dest#"$BUILD/"}"
  stage=$(mktemp -d "$dir/.build-XXXXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  rm -f -- "$dest.key"
  "$CLANG" "${SQLITE_CFLAGS[@]}" -c "$ROOT/Sources/CSQLite/sqlite3.c" -o "$stage/sqlite3.o"
  /usr/bin/libtool -static -o "$stage/libCSQLite.a" "$stage/sqlite3.o"
  publish_check_file "$stage/libCSQLite.a" "$dest"
  printf '%s\n' "$key" > "$stage/key"
  publish_check_file "$stage/key" "$dest.key"
)

# The Swift wrapper over image-core, as a check module every Core build can
# import. The Rust staticlib itself comes from scripts/build-image-core.sh.
build_image_module() {
  build_check_module "$IMAGE" PhotoCullImage -module-link-name PhotoCullImage \
    "$ROOT"/Sources/PhotoCullImage/*.swift
}

build_regular_checks() {
  local check name app_built=false app="$BUILD/app" tests="$ROOT/Tests" harness="$ROOT/Sources/PhotoCullTests"
  build_sqlite_module
  build_image_module
  build_check_module "$CORE" PhotoCullCore "${CORE_SOURCES[@]}"
  for check in "$@"; do
    case "$check" in
      core) ;; # Uses the SwiftPM product.
      edit-rendering|image-loading|navigation|finalize-operation|app-library)
        # All ordinary app checks link one module of real app sources, with no
        # application entry point. Fixture checks can't use this module: their
        # shadows must be compiled in the same module as the code they guard.
        if ! $app_built; then
          build_check_module "$app" PhotoCullAppChecks -enable-testing -I "$CORE" "${APP_SOURCES[@]}"
          app_built=true
        fi
        case "$check" in
          edit-rendering) name=EditRenderingChecks ;;
          image-loading) name=ImageLoadingChecks ;;
          navigation) name=NavigationChecks ;;
          finalize-operation) name=FinalizeOperationChecks ;;
          app-library) name=AppLibraryChecks ;;
        esac
        # The store-backed stand-in for the Host client every app check builds
        # its AppState with (the harness compiles App sources against Core only).
        compile_check "$BUILD/$name" -parse-as-library -I "$CORE" -I "$app" \
          "$tests/App/$name.swift" "$tests/App/TestLibraryClient.swift" \
          "$app/libPhotoCullAppChecks.a" "$CORE/libPhotoCullCore.a" ;;
      finalize-core)
        compile_check "$BUILD/FinalizeCoreChecks" -I "$CORE" \
          "$tests/Core/FinalizePlanningChecks.swift" "$tests/Core/FinalizeFailureChecks.swift" \
          "$tests/Core/FinalizeCoreMain.swift" "$CORE/libPhotoCullCore.a" ;;
      finalize-descriptors)
        # Test-local native syscall forwarding/reuse, not substitute constructors.
        compile_check "$BUILD/FinalizeDescriptorChecks" -D FINALIZE_DESCRIPTOR_CHECKS \
          "$ROOT/Sources/PhotoCullCore/Session.swift" "$ROOT/Sources/PhotoCullCore/FinalizeSafety.swift" \
          "$tests/Core/FinalizeFailureChecks.swift" ;;
      ingest-collectors)
        # swiftc requires main.swift for the collector's existing top-level entry point.
        mkdir -p "$BUILD/ingest"
        cache_source "$tests/Core/IngestCollectorChecks.swift" "$BUILD/ingest/main.swift"
        compile_check "$BUILD/IngestCollectorChecks" -I "$CORE" \
          "$harness/Harness.swift" "$BUILD/ingest/main.swift" "$CORE/libPhotoCullCore.a" ;;
    esac
  done
}

build_fixture_checks() {
  local fixture="$BUILD/fixture" test="$ROOT/Tests/App/FixtureStartupChecks.swift"
  local kind dest variant_core src
  local variant_app=()
  local test_client="$ROOT/Tests/App/TestLibraryClient.swift"
  build_sqlite_module
  build_image_module
  # The generator has no application sources.
  compile_check "$fixture/generator" -parse-as-library \
    "${CORE_SOURCES[@]}" "$ROOT/Tests/Manual/ManualFinalizeFixture.swift"
  # Compile actual Core plus a test-local lstat forwarding seam (ownership spoofing).
  build_check_module "$fixture/core" PhotoCullCore -D FIXTURE_CORE_CHECKS "${CORE_SOURCES[@]}" "$test"
  compile_check "$fixture/startup" -I "$fixture/core" \
    "${APP_SOURCES[@]}" "$test" "$test_client" "$fixture/core/libPhotoCullCore.a"
  # Each negative control also compiles AppState in the same module as the
  # shadows. Mutate only copies in the build cache, never the checkout sources.
  for kind in format identity guard preferences; do
    dest="$fixture/negative-$kind"
    mkdir -p "$dest/core" "$dest/app"
    variant_core="$fixture/core"
    variant_app=("${APP_SOURCES[@]}")
    case "$kind" in
      format)
        cache_source "$ROOT/Sources/PhotoCullCore/Config.swift" "$dest/core/Config.swift" \
          's/text == cfg\.toTOML\(\),/true,/ or die "format seam missing"'
        local sources=()
        for src in "${CORE_SOURCES[@]}"; do
          if [[ ${src##*/} == Config.swift ]]; then src="$dest/core/Config.swift"; fi
          sources+=("$src")
        done
        variant_core="$dest/core"
        build_check_module "$variant_core" PhotoCullCore -D FIXTURE_CORE_CHECKS "${sources[@]}" "$test" ;;
      identity|guard|preferences)
        local file=AppState.swift mutation
        case "$kind" in
          identity) file=StartupConfiguration.swift
            mutation='s/UUID\(uuidString: String\(id\.dropFirst\(fixtureIdentifierPrefix\.count\)\)\) != nil/true/ or die "identity seam missing"' ;;
          guard) mutation='s/guard !fixtureMode else \{ toastMessage\("Unavailable in disposable fixture mode"\); return false \}/\/\/ Negative control: ordinary I\/O guard removed/ or die "guard seam missing"' ;;
          preferences) mutation='s/if initializeAppearance && !fixtureMode \{/if initializeAppearance {/ or die "preference seam missing"' ;;
        esac
        cache_source "$ROOT/Sources/PhotoCullApp/$file" "$dest/app/$file" "$mutation"
        variant_app=()
        for src in "${APP_SOURCES[@]}"; do
          if [[ ${src##*/} == "$file" ]]; then src="$dest/app/$file"; fi
          variant_app+=("$src")
        done ;;
    esac
    compile_check "$dest/checks" -I "$variant_core" \
      "${variant_app[@]}" "$test" "$test_client" "$variant_core/libPhotoCullCore.a"
  done
}
