#pragma once
#include "../../../mac/Bridge.h"
#include <stdint.h>
int coset_directory_stamp(const char *_Nonnull path, uint64_t device, uint64_t inode,
                          uint64_t *_Nonnull birth);
// The memory returned by lookup is owned by libsecret. Always release it, including on failure.
char *_Nullable coset_secret_read(int *_Nonnull failed);
void coset_secret_release(char *_Nullable secret);
int coset_secret_write(const char *_Nonnull encoded);
char *_Nullable coset_session_read(int *_Nonnull failed);
int coset_session_write(const char *_Nonnull encoded);
int coset_session_clear(void);
int coset_place_new(const char *_Nonnull source, const char *_Nonnull destination);
