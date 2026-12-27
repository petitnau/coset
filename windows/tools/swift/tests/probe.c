#include <stdint.h>
#include <stdio.h>

__declspec(dllimport) int32_t swift_probe(void);

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    puts("Windows C calling Swift DLL");
    int status = swift_probe();
    printf("DLL returned %d\n", status);
    return status;
}
