#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>

typedef uint32_t CGSConnectionID;
typedef uint32_t CGSWindowID;

static CGSConnectionID (*pCGSMainConnectionID)(void);
static int (*pCGSNewWindow)(CGSConnectionID, int, uint32_t *const *, uint32_t *const *, int, int, CGSWindowID *);

int main() {
    void *h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    if (!h) return 1;
    pCGSMainConnectionID = dlsym(h, "CGSMainConnectionID");
    pCGSNewWindow = dlsym(h, "CGSNewWindow");
    CGSConnectionID conn = pCGSMainConnectionID();
    int flavors[] = {0, 1, 2, 3, 6, 20, 102};
    for (unsigned fi = 0; fi < sizeof(flavors)/sizeof(int); fi++) {
        CGSWindowID win = 0;
        const uint32_t *capA = NULL, *capB = NULL;
        int rc = pCGSNewWindow(conn, flavors[fi], &capA, &capB, 400, 300, &win);
        printf("flavor=%d rc=%d win=%u capA=%p capB=%p\n", flavors[fi], rc, win, (void*)capA, (void*)capB);
    }
    return 0;
}
