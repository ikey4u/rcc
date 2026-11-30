#include "probe.h"
#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#elif defined(_WIN32)
__declspec(dllimport) int rcc_dll_value(void);
#endif

int rcc_cmake_probe(void);
int32_t rcc_probe(void) {
#if defined(__APPLE__)
    if (CFStringGetLength(CFSTR("rcc")) != 3) return -1;
#elif defined(_WIN32)
    if (rcc_dll_value() != 7) return -1;
#endif
    return rcc_cmake_probe() + RCC_PKG_OFFSET;
}
