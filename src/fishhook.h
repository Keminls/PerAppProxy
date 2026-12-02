// Copyright (c) 2013, Facebook, Inc.
// BSD 3-Clause License. See LICENSE for details.
//
// Self-contained symbol rebinding for Mach-O lazy/non-lazy symbol pointers.
// Bundled so the injected dylib has NO dependency on CydiaSubstrate / ElleKit.

#ifndef fishhook_h
#define fishhook_h

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

struct rebinding {
    const char *name;       // symbol to rebind
    void *replacement;      // new implementation
    void **replaced;        // out: original implementation
};

/* Prefixed on purpose: LiveContainer links its own copy of fishhook. A plain
 * `rebind_symbols` exported by this dylib can collide with the host's copy
 * (flat namespace / dlsym lookups). Combined with -fvisibility=hidden in the
 * Makefile, the prefix keeps our rebinder completely private. */
int ppp_rebind_symbols(struct rebinding rebindings[], size_t rebindings_nel);

#ifdef __cplusplus
}
#endif

#endif /* fishhook_h */
