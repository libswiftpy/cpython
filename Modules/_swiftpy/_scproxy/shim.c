#include "Cscproxy.h"
#include <TargetConditionals.h>

// urllib.request imports it on macOS only; SystemConfiguration's proxy API is
// macOS-only too, and a target cannot drop a source per platform.
#if TARGET_OS_OSX
#include "../../_scproxy.c"
void *CscproxyInitializer0(void) { return (void *)PyInit__scproxy; }
#else
void *CscproxyInitializer0(void) { return 0; }
#endif
