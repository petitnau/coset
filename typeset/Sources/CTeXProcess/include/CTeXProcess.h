#pragma once

int coset_tex_start(const char *_Nonnull runner, const char *_Nonnull folder, const char *_Nonnull mode,
                    const char *_Nonnull job, int input, int output, int errorOutput,
                    const char *_Nonnull focus, const char *_Nonnull offset, int anchor,
                    int *_Nonnull identity);
int coset_tex_status(int identity);
