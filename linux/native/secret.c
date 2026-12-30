#include "CosetPlatform.h"
#include <libsecret/secret.h>

static const SecretSchema schema = {
    .name = "studio.coset.account.v2",
    .flags = SECRET_SCHEMA_NONE,
    .attributes = {{"server", SECRET_SCHEMA_ATTRIBUTE_STRING}, {NULL, 0}},
};

static const SecretSchema session_schema = {
    .name = "studio.coset.session.v1",
    .flags = SECRET_SCHEMA_NONE,
    .attributes = {{"server", SECRET_SCHEMA_ATTRIBUTE_STRING}, {NULL, 0}},
};

static char *lookup(const SecretSchema *entry, int *failed) {
    GError *error = NULL;
    char *value = secret_password_lookup_sync(entry, NULL, &error, "server", "coset.petitnau.com", NULL);
    *failed = (error != NULL);
    g_clear_error(&error);
    return value;
}

char *coset_secret_read(int *failed) {
    return lookup(&schema, failed);
}
char *coset_session_read(int *failed) {
    return lookup(&session_schema, failed);
}

void coset_secret_release(char *secret) {
    if (secret)
        secret_password_free(secret);
}

static int store(const SecretSchema *entry, const char *label, const char *encoded) {
    GError *error = NULL;
    gboolean ok = secret_password_store_sync(entry, SECRET_COLLECTION_DEFAULT, label, encoded, NULL, &error,
                                             "server", "coset.petitnau.com", NULL);
    g_clear_error(&error);
    return ok;
}

int coset_secret_write(const char *encoded) {
    return store(&schema, "Coset account", encoded);
}
int coset_session_write(const char *encoded) {
    return store(&session_schema, "Coset sign-in", encoded);
}

int coset_session_clear(void) {
    GError *error = NULL;
    secret_password_clear_sync(&session_schema, NULL, &error, "server", "coset.petitnau.com", NULL);
    gboolean ok = error == NULL;
    g_clear_error(&error);
    return ok;
}
