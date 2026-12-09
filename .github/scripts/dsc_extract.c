// usage: dsc_extract <dsc_extractor.bundle> <dyld_shared_cache_arm64e> <outdir>
#include <dlfcn.h>
#include <stdio.h>
typedef int (*extract_fn)(const char*, const char*, void (^)(unsigned, unsigned));
int main(int argc, char** argv) {
    if (argc != 4) { fprintf(stderr, "usage: %s bundle cache outdir\n", argv[0]); return 2; }
    void* h = dlopen(argv[1], RTLD_LAZY);
    if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    extract_fn f = (extract_fn)dlsym(h, "dyld_shared_cache_extract_dylibs_progress");
    if (!f) { fprintf(stderr, "dlsym: %s\n", dlerror()); return 1; }
    int rc = f(argv[2], argv[3], ^(unsigned c, unsigned t) { if (c % 500 == 0) fprintf(stderr, "%u/%u\n", c, t); });
    fprintf(stderr, "result %d\n", rc);
    return rc;
}
