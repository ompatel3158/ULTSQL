# UltSQL C/C++ Shared Library (`ultsql.dll` / `libultsql.so` / `libultsql.dylib`)

Exports all 12 synchronous C ABI symbols declared in `ultsql.h`.

> **Architecture note**: Dart 3.12 (`dart compile`) does not yet directly emit C shared libraries (`.dll`/`.so`/`.dylib`). This portable C11 shared library therefore spawns the AOT-compiled `ultsql_ffi_worker` binary (`bin/ultsql_ffi_worker.dart`) over private stdin/stdout pipes — zero TCP ports, zero secrets in process arguments.

## Build & Run

```powershell
# 1. Compile the AOT worker binary
dart compile exe bin/ultsql_ffi_worker.dart -o bindings/cpp/build/ultsql_ffi_worker.exe

# 2. Build the shared library and C test binary
cmake -S bindings/cpp -B bindings/cpp/build
cmake --build bindings/cpp/build

# 3. Run the C ABI test suite
./bindings/cpp/build/test_ultsql_c path/to/plain_db path/to/enc_db
```

Set `ULTSQL_WORKER_PATH` to override worker lookup (defaults to sibling directory of the shared library, then `PATH`).
