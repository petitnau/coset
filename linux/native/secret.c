#include "CosetPlatform.h"
#include <libsecret/secret.h>

static const SecretSchema schema = {
    .name = "studio.coset.account.v2",
    .flags = SECRET_SCHEMA_NONE,
    .attributes = {{"server", SECRET_SCHEMA_ATTRIBUTE_STRING}, {NULL, 0}},
};

char *coset_secret_read(int *failed) {
    GError *error = NULL;
    char *value = secret_password_lookup_sync(&schema, NULL, &error, "server", "coset.petitnau.com", NULL);
    *failed = (error != NULL);
    g_clear_error(&error);
    return value;
}

void coset_secret_release(char *secret) {
    if (secret)
        secret_password_free(secret);
}

int coset_secret_write(const char *encoded) {
    GError *error = NULL;
    gboolean ok = secret_password_store_sync(&schema, SECRET_COLLECTION_DEFAULT, "Coset account", encoded,
                                             NULL, &error, "server", "coset.petitnau.com", NULL);
    g_clear_error(&error);
    return ok;
}
