#pragma once
#ifdef __cplusplus
extern "C" {
#endif
typedef struct CosetSession CosetSession;
CosetSession *coset_session_create(void);
void coset_session_destroy(CosetSession *);
// UTF-8 JSON. Release each returned string with coset_session_release.
char *coset_session_call(CosetSession *, const char *);
void coset_session_release(char *);
#ifdef __cplusplus
}
#endif
