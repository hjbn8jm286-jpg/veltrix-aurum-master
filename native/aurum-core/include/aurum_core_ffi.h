#ifndef AURUM_CORE_FFI_H
#define AURUM_CORE_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AurumEngineHandle AurumEngineHandle;

/// Returns a newly allocated UTF-8 version string (caller must free with `aurum_string_free`).
char *aurum_core_version(void);

/// Opens or initializes an encrypted AURUM IV core state file at `state_path` protected by `passphrase`.
/// Returns NULL on error (details in optional `err_out`, caller must free with `aurum_string_free`).
AurumEngineHandle *aurum_engine_open(
    const char *state_path,
    const char *passphrase,
    const char *display_name,
    const char *device_label,
    char **err_out
);

/// Invokes a JSON-encoded command `{ "op": "...", "args": { ... } }` on `handle`.
/// Always returns a newly allocated JSON response string `{ "ok": true|false, ... }`.
/// Caller MUST free the returned pointer using `aurum_string_free`.
char *aurum_engine_invoke_json(
    AurumEngineHandle *handle,
    const char *request_json
);

/// Closes and zeroizes the handle safely. Passing NULL is a no-op.
void aurum_engine_close(AurumEngineHandle *handle);

/// Frees any C string allocated by `aurum_core_*` or `aurum_engine_*`. Passing NULL is a no-op.
void aurum_string_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* AURUM_CORE_FFI_H */
