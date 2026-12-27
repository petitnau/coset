#pragma once
#include <cstdint>

// The typesetter owns the input buffer until close(). The preview and
// verification passes never share a mutable PDF document.
namespace PdfCheck {
void *open(const void *bytes, intptr_t size, int32_t *count);
int32_t samePage(void *left, void *right, int32_t index);
void close(void *document);
} // namespace PdfCheck
