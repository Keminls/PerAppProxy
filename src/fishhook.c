// Copyright (c) 2013, Facebook, Inc.
// BSD 3-Clause License. See LICENSE for details.
//
// Minimal, self-contained fishhook. Rebinds __la_symbol_ptr / __nl_symbol_ptr
// entries in already-loaded (and subsequently loaded) Mach-O images.
// No CydiaSubstrate / libhooker / ElleKit dependency.

#import "fishhook.h"

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

#ifdef __LP64__
typedef struct mach_header_64  mach_header_t;
typedef struct segment_command_64 segment_command_t;
typedef struct section_64      section_t;
typedef struct nlist_64        nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT_64
#else
typedef struct mach_header     mach_header_t;
typedef struct segment_command segment_command_t;
typedef struct section         section_t;
typedef struct nlist           nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT
#endif

#ifndef SEG_DATA_CONST
#define SEG_DATA_CONST "__DATA_CONST"
#endif

struct rebindings_entry {
    struct rebinding *rebindings;
    size_t rebindings_nel;
    struct rebindings_entry *next;
};

static struct rebindings_entry *_rebindings_head;

static int prepend_rebindings(struct rebindings_entry **head,
                              struct rebinding rebindings[],
                              size_t nel) {
    struct rebindings_entry *entry = (struct rebindings_entry *)malloc(sizeof(struct rebindings_entry));
    if (!entry) return -1;
    entry->rebindings = (struct rebinding *)malloc(sizeof(struct rebinding) * nel);
    if (!entry->rebindings) {
        free(entry);
        return -1;
    }
    memcpy(entry->rebindings, rebindings, sizeof(struct rebinding) * nel);
    entry->rebindings_nel = nel;
    entry->next = *head;
    *head = entry;
    return 0;
}

/** __DATA_CONST is read-only on modern iOS; use VM_PROT_COPY to get a writable shadow.
 *  This is a plain C file (no ObjC BOOL): returns 1 when writable, 0 when the
 *  caller must skip the section instead of faulting on a read-only page. */
static int ppp_make_writable(section_t *section, intptr_t slide) {
    vm_address_t addr = (vm_address_t)((uintptr_t)slide + section->addr);
    vm_size_t size = (vm_size_t)section->size;
    if (size == 0) return 1;
    size_t pageSize = (size_t)getpagesize();
    vm_address_t page = addr & ~(vm_address_t)(pageSize - 1);
    vm_size_t len = (vm_size_t)(((addr + size) - page + pageSize - 1) & ~(size_t)(pageSize - 1));
    // If this fails we must NOT touch bindings[i]: writing a read-only
    // __DATA_CONST page is a guaranteed SIGBUS on hardened apps.
    return vm_protect(mach_task_self(), page, len, FALSE,
                      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS ? 1 : 0;
}

static void perform_rebinding_with_section(struct rebindings_entry *rebindings,
                                           section_t *section,
                                           intptr_t slide,
                                           nlist_t *symtab,
                                           char *strtab,
                                           uint32_t *indirect_symtab) {
    const uint32_t *indices = indirect_symtab + section->reserved1;
    void **bindings = (void **)((uintptr_t)slide + section->addr);
    uint32_t count = (uint32_t)(section->size / sizeof(void *));

    for (uint32_t i = 0; i < count; i++) {
        uint32_t symtabIndex = indices[i];
        if (symtabIndex == INDIRECT_SYMBOL_ABS ||
            symtabIndex == INDIRECT_SYMBOL_LOCAL ||
            symtabIndex == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) {
            continue;
        }
        uint32_t strtabOffset = symtab[symtabIndex].n_un.n_strx;
        char *symbolName = strtab + strtabOffset;
        // C symbols carry a leading underscore in the string table.
        if (strnlen(symbolName, 2) < 2) continue;

        struct rebindings_entry *cur = rebindings;
        while (cur) {
            for (size_t j = 0; j < cur->rebindings_nel; j++) {
                if (cur->rebindings[j].name &&
                    strcmp(&symbolName[1], cur->rebindings[j].name) == 0) {
                    /* Idempotent replay.
                     *
                     * ppp_rebind_symbols() is called once per module. On the
                     * second call fishhook walks every already-patched image
                     * again with the WHOLE rebinding chain. The original
                     * implementation updated `replaced` whenever it differed
                     * from the current binding, which on replay means:
                     *   replaced = orig, bindings[i] = our_hook  -> overwrite
                     *   replaced = our_hook
                     * Any fallback to the "original" then recurses forever and
                     * crashes the host app at launch. Save the real original
                     * exactly once (when `replaced` is still NULL) and leave
                     * already-patched bindings alone. */
                    void *replacement = cur->rebindings[j].replacement;
                    if (cur->rebindings[j].replaced != NULL &&
                        *(cur->rebindings[j].replaced) == NULL) {
                        *(cur->rebindings[j].replaced) = bindings[i];
                    }
                    if (bindings[i] != replacement) {
                        bindings[i] = replacement;
                    }
                    goto symbol_loop;
                }
            }
            cur = cur->next;
        }
    symbol_loop:;
    }
}

static void rebind_symbols_for_image(struct rebindings_entry *rebindings,
                                     const struct mach_header *header,
                                     intptr_t slide) {
    Dl_info info;
    if (dladdr(header, &info) == 0) return;

    segment_command_t *curSegCmd = NULL;
    segment_command_t *linkeditSegment = NULL;
    struct symtab_command *symtabCmd = NULL;
    struct dysymtab_command *dysymtabCmd = NULL;

    uintptr_t cur = (uintptr_t)header + sizeof(mach_header_t);
    for (uint32_t i = 0; i < header->ncmds; i++, cur += curSegCmd->cmdsize) {
        curSegCmd = (segment_command_t *)cur;
        if (curSegCmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
            if (strcmp(curSegCmd->segname, SEG_LINKEDIT) == 0) {
                linkeditSegment = curSegCmd;
            }
        } else if (curSegCmd->cmd == LC_SYMTAB) {
            symtabCmd = (struct symtab_command *)curSegCmd;
        } else if (curSegCmd->cmd == LC_DYSYMTAB) {
            dysymtabCmd = (struct dysymtab_command *)curSegCmd;
        }
    }
    if (!linkeditSegment || !symtabCmd || !dysymtabCmd) return;

    uintptr_t linkeditBase = (uintptr_t)slide + linkeditSegment->vmaddr - linkeditSegment->fileoff;
    nlist_t *symtab = (nlist_t *)(linkeditBase + symtabCmd->symoff);
    char *strtab = (char *)(linkeditBase + symtabCmd->stroff);
    uint32_t *indirectSymtab = (uint32_t *)(linkeditBase + dysymtabCmd->indirectsymoff);

    cur = (uintptr_t)header + sizeof(mach_header_t);
    for (uint32_t i = 0; i < header->ncmds; i++, cur += curSegCmd->cmdsize) {
        curSegCmd = (segment_command_t *)cur;
        if (curSegCmd->cmd != LC_SEGMENT_ARCH_DEPENDENT) continue;
        if (strcmp(curSegCmd->segname, SEG_DATA) != 0 &&
            strcmp(curSegCmd->segname, SEG_DATA_CONST) != 0) continue;

        for (uint32_t j = 0; j < curSegCmd->nsects; j++) {
            section_t *sect = (section_t *)(cur + sizeof(segment_command_t)) + j;
            uint32_t type = sect->flags & SECTION_TYPE;
            if (type == S_LAZY_SYMBOL_POINTERS || type == S_NON_LAZY_SYMBOL_POINTERS) {
                if (!ppp_make_writable(sect, slide)) continue;
                perform_rebinding_with_section(rebindings, sect, slide,
                                               symtab, strtab, indirectSymtab);
            }
        }
    }
}

static void _rebind_symbols_for_image(const struct mach_header *header, intptr_t slide) {
    rebind_symbols_for_image(_rebindings_head, header, slide);
}

int ppp_rebind_symbols(struct rebinding rebindings[], size_t rebindings_nel) {
    int retval = prepend_rebindings(&_rebindings_head, rebindings, rebindings_nel);
    if (retval < 0) return retval;

    if (!_rebindings_head->next) {
        // dyld invokes the add-image callback for already loaded images as well.
        _dyld_register_func_for_add_image(_rebind_symbols_for_image);
    } else {
        uint32_t count = _dyld_image_count();
        for (uint32_t i = 0; i < count; i++) {
            _rebind_symbols_for_image(_dyld_get_image_header(i),
                                      _dyld_get_image_vmaddr_slide(i));
        }
    }
    return retval;
}
