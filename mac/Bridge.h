#ifndef COSET_CORE_H
#define COSET_CORE_H
#include <stddef.h>
char * _Nonnull coset_digest(const unsigned char * _Nullable, size_t);
// A single OPAQUE exchange, kept out of the editor's JSON action interface.
// Request is borrowed. Release each proof with coset_release.
typedef struct CosetPassword CosetPassword;
CosetPassword * _Nullable coset_password_start(int, const char * _Nonnull,
    const unsigned char * _Nonnull, size_t);
const char * _Nonnull coset_password_request(const CosetPassword * _Nonnull);
char * _Nullable coset_password_finish(CosetPassword * _Nonnull, const char * _Nonnull,
    const char * _Nonnull, unsigned char * _Nonnull);
void coset_password_destroy(CosetPassword * _Nullable);
typedef struct CosetReplica CosetReplica;
CosetReplica * _Nonnull coset_create(void);
void coset_destroy(CosetReplica * _Nullable);
char * _Nonnull coset_call(CosetReplica * _Nonnull, const char * _Nonnull);
void coset_release(char * _Nullable);
#ifdef __APPLE__
#include <stdbool.h>
typedef struct CosetQueue CosetQueue;
bool coset_reviewer_action(const char * _Nonnull);
CosetQueue * _Nonnull coset_queue_create(void);
void coset_queue_destroy(CosetQueue * _Nullable);
char * _Nonnull coset_queue_call(CosetQueue * _Nonnull, const char * _Nonnull);
void coset_session_release(char * _Nullable);
#endif
#endif
