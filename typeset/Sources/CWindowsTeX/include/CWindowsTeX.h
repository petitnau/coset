#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/// Installed TeX Live, never selected relative to the document or working directory.
char *_Nullable coset_tex_root(void);
char *_Nullable coset_tex_cache(void);
/// Copy a completed scratch job to a new sibling in the process temporary directory.
int coset_tex_copy_scratch(const char *_Nonnull source, const char *_Nonnull destination);
void coset_tex_free(char *_Nullable path);
/// Convert a SyncTeX name from the Windows code page to UTF-8. For a known
/// UTF-8 project name, project it onto that code page first. The result is
/// only for comparing names in memory. Never open a file by this spelling.
char *_Nullable coset_tex_synctex_name(const char *_Nonnull name, int project_name);
int coset_tex_on_battery(void);
/// File count while preparing the private runtime, or -1 otherwise.
int coset_tex_preparation(void);
/// Called once on application exit, after closing the editor sessions.
void coset_tex_shutdown(void);
/// Bound a zlib read to an existing regular file, opened without following links.
int coset_tex_fd(const char *_Nonnull path);
void coset_tex_close(int fd);
/// Hard ceiling for an ordinary PDF pass that continues to produce output.
enum { COSET_TEX_DOCUMENT_LIMIT_MS = 90000 };
/// A suspended, isolated child enters its job before its first instruction.
/// The request is a list of NUL-terminated UTF-8 argument strings. Mode 0
/// runs an ordinary job, 1 uses the private format, 2 parks a page preview.
/// Quiet time resets on output. The absolute limit never does.
void *_Nullable coset_tex_start(int bibtex, const char *_Nonnull working_directory,
                              const uint8_t *_Nonnull arguments, size_t count,
                              int preview, uint32_t quiet_ms, uint32_t limit_ms, uint32_t *_Nonnull error);
/// Write to the private file reserved before launch and signal a single
/// newline on the child's standard input. No document text enters the pipe.
int coset_tex_finish_page(void *_Nonnull job, const uint8_t *_Nonnull data, size_t count);
int coset_tex_wait(void *_Nonnull job, uint32_t milliseconds);
enum { COSET_TEX_QUIET = -2, COSET_TEX_LIMIT = -3 };
int coset_tex_status(void *_Nonnull job, const char *_Nullable *_Nonnull log, size_t *_Nonnull size);
void coset_tex_cancel(void *_Nonnull job);
void coset_tex_destroy(void *_Nonnull job);
#ifdef __cplusplus
}
#endif
