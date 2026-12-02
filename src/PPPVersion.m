#import "PPPVersion.h"

/*
 * The CI build writes build/PPPBuildInfo.h (via `make`) before compiling.
 * A local build without that file falls back to the development constants,
 * so the project always compiles standalone.
 */
#if __has_include("PPPBuildInfo.h")
#include "PPPBuildInfo.h"
#else
#define PPP_BUILD_VERSION @"0.2.0-dev"
#define PPP_BUILD_ID      @"local"
#define PPP_BUILD_VERSION_C "0.2.0-dev"
#define PPP_BUILD_ID_C      "local"
#endif

NSString *PPPVersionString(void)     { return PPP_BUILD_VERSION; }
NSString *PPPBuildString(void)       { return PPP_BUILD_ID; }
NSString *PPPFullVersionString(void) { return [NSString stringWithFormat:@"%@+%@", PPP_BUILD_VERSION, PPP_BUILD_ID]; }

const char *PPPVersionCString(void) {
    return "PerAppProxy/" PPP_BUILD_VERSION_C "+" PPP_BUILD_ID_C;
}
