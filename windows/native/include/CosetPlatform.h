#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
#include "../../../mac/Bridge.h"

// Strings and opaque handles belong to this DLL and are released on the same side of the ABI.
char *_Nullable coset_windows_path(int kind);
void coset_string_free(char *_Nullable text);
int coset_directory_identity(const char *_Nonnull path, uint64_t *_Nonnull volume,
                             uint64_t *_Nonnull index, uint64_t *_Nonnull created);
int coset_place_new(const char *_Nonnull source, const char *_Nonnull destination);
void *_Nullable coset_secret_lock(void);
void coset_secret_unlock(void *_Nullable lock);
char *_Nullable coset_secret_read(int *_Nonnull failed);
void coset_secret_release(char *_Nullable secret);
int coset_secret_write(const char *_Nonnull encoded);
char *_Nullable coset_session_read(int *_Nonnull failed);
int coset_session_write(const char *_Nonnull encoded);
int coset_session_clear(void);

// Pin the directory chain and exclude project folders by volume + file id.
// Code 1 is an occupied filename, 2 is a project ancestor. All other errors are generic.
int coset_recovery_write(const char *_Nonnull path, const uint64_t *_Nullable excluded,
                         size_t pairs, const uint8_t *_Nullable bytes, size_t count);
int coset_recovery_read(const char *_Nonnull path, uint8_t *_Nonnull bytes, size_t capacity);
int coset_recovered_copy(const char *_Nonnull root, const char *_Nullable name,
                          const uint8_t *_Nullable bytes, size_t count);
void *_Nullable coset_spell_open(const char *_Nullable language);
void coset_spell_close(void *_Nonnull spelling);
char *_Nullable coset_spell_words(void *_Nonnull spelling, const char *_Nullable word);
int coset_spell_error(void *_Nonnull spelling, const char *_Nonnull word);
int coset_spell_learn(void *_Nonnull spelling, const char *_Nonnull word);
#ifdef __cplusplus
}
#endif
