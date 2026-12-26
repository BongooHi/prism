#import <dlfcn.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <os/lock.h>
#import <stdio.h>
#import <string.h>
#import "SGRebind.h"
#import "SGLog.h"

#ifndef MH_DYLIB_IN_CACHE
#define MH_DYLIB_IN_CACHE 0x80000000u
#endif

enum {
    kMaxRebinds = 32,
    kMaxImageSummaryLen = 256,
};

typedef struct {
    char symbol[96];
    void *replacement;      // latest replacement in the chain for this symbol
    void *firstOriginal;    // true underlying symbol pointer (slot or dlsym)
    NSUInteger hitCount;
    char images[kMaxImageSummaryLen];
} SGRebindEntry;

static os_unfair_lock sg_rebindLock = OS_UNFAIR_LOCK_INIT;
static SGRebindEntry sg_rebinds[kMaxRebinds];
static size_t sg_rebindCount;
static BOOL sg_addImageRegistered;
static const void *sg_selfImageBase;

static const void *selfImageBase(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info = {0};
        if (dladdr((const void *)&SGRebindImport, &info)) {
            sg_selfImageBase = info.dli_fbase;
        }
    });
    return sg_selfImageBase;
}

static BOOL shouldInspectImage(const struct mach_header_64 *header, const char *imagePath) {
    if (!header || header->magic != MH_MAGIC_64) return NO;
    // Never touch our own tweak dylib (would recurse into ourselves).
    if ((const void *)header == selfImageBase()) return NO;
    // Skip system libraries residing in the dyld shared cache.
    if ((header->flags & MH_DYLIB_IN_CACHE) != 0) return NO;
    if (imagePath && imagePath[0]) {
        if (strncmp(imagePath, "/System/", 8) == 0 ||
            strncmp(imagePath, "/usr/lib/", 9) == 0 ||
            strncmp(imagePath, "/Developer/", 11) == 0 ||
            strncmp(imagePath, "/Library/Apple/", 15) == 0) {
            return NO;
        }
        // Skip our own dylib even if loaded via a different alias path.
        const char *base = strrchr(imagePath, '/');
        base = base ? base + 1 : imagePath;
        if (strstr(base, "spotifyglass") != NULL) return NO;
    }
    // Rebind executables (standalone sideload), dylibs (LiveContainer patched Spotify / frameworks),
    // and bundles, skipping anything else.
    return header->filetype == MH_EXECUTE || header->filetype == MH_DYLIB || header->filetype == MH_BUNDLE;
}

static const char *imageBaseName(const char *path) {
    if (!path || !path[0]) return "?";
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

static const char *filetypeTag(uint32_t filetype) {
    switch (filetype) {
        case MH_EXECUTE: return "EXEC";
        case MH_DYLIB: return "DYLIB";
        case MH_BUNDLE: return "BUNDLE";
        default: return "IMG";
    }
}

static void recordImageHitLocked(SGRebindEntry *entry, const char *path, uint32_t filetype) {
    entry->hitCount++;
    char tag[96];
    snprintf(tag, sizeof(tag), "%s(%s)", imageBaseName(path), filetypeTag(filetype));
    if (strstr(entry->images, tag) != NULL) return;
    size_t cur = strlen(entry->images);
    if (cur + strlen(tag) + 3 >= sizeof(entry->images)) return;
    if (cur > 0) {
        strncat(entry->images, ", ", sizeof(entry->images) - cur - 1);
        cur = strlen(entry->images);
    }
    strncat(entry->images, tag, sizeof(entry->images) - cur - 1);
}

// Writes one pointer, making its page writable first; a page dyld made read-only after binding
// (__DATA_CONST, __AUTH_CONST) tries direct RW first and falls back to COW copy before restoring RO.
static BOOL writeSlot(void **slot, void *value, BOOL readOnly) {
    vm_size_t page = vm_page_size;
    vm_address_t start = (vm_address_t)slot & ~(page - 1);
    BOOL changedProtection = NO;
    if (readOnly) {
        kern_return_t result = vm_protect(mach_task_self(), start, page, FALSE, VM_PROT_READ | VM_PROT_WRITE);
        if (result != KERN_SUCCESS) {
            result = vm_protect(mach_task_self(), start, page, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
        }
        if (result != KERN_SUCCESS) {
            SGLog(@"rebind: vm_protect failed (%d)", result);
            return NO;
        }
        changedProtection = YES;
    }
    *slot = value;
    if (changedProtection) vm_protect(mach_task_self(), start, page, FALSE, VM_PROT_READ);
    return YES;
}

// Rebinds `symbol` inside a single 64-bit Mach-O image. Returns number of slots updated.
static NSUInteger rebindInImage(const struct mach_header_64 *header, intptr_t slide,
                                const char *symbol, void *replacement, void **firstHeld) {
    if (!header || header->magic != MH_MAGIC_64 || !symbol || !replacement) return 0;

    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const struct load_command *command = (const struct load_command *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, command = (const struct load_command *)((const char *)command + command->cmdsize)) {
        if (command->cmd == LC_SEGMENT_64 && strcmp(((const struct segment_command_64 *)command)->segname, SEG_LINKEDIT) == 0) {
            linkedit = (const struct segment_command_64 *)command;
        } else if (command->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)command;
        } else if (command->cmd == LC_DYSYMTAB) {
            dysymtab = (const struct dysymtab_command *)command;
        }
    }
    if (!linkedit || !symtab || !dysymtab || !dysymtab->nindirectsyms) return 0;

    uintptr_t base = (uintptr_t)slide + (uintptr_t)(linkedit->vmaddr - linkedit->fileoff);
    const struct nlist_64 *symbols = (const struct nlist_64 *)(base + symtab->symoff);
    const char *strings = (const char *)(base + symtab->stroff);
    const uint32_t *indirect = (const uint32_t *)(base + dysymtab->indirectsymoff);

    uint32_t wanted = UINT32_MAX;
    for (uint32_t i = dysymtab->iundefsym; i < dysymtab->iundefsym + dysymtab->nundefsym && i < symtab->nsyms; i++) {
        uint32_t offset = symbols[i].n_un.n_strx;
        if (offset >= symtab->strsize) continue;
        const char *name = strings + offset;
        if (name[0] == '_' && strcmp(name + 1, symbol) == 0) {
            wanted = i;
            break;
        }
    }
    if (wanted == UINT32_MAX) return 0;

    NSUInteger hits = 0;
    command = (const struct load_command *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, command = (const struct load_command *)((const char *)command + command->cmdsize)) {
        if (command->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
        BOOL readOnly = strcmp(segment->segname, "__DATA_CONST") == 0 || strcmp(segment->segname, "__AUTH_CONST") == 0;
        const struct section_64 *section = (const struct section_64 *)(segment + 1);
        for (uint32_t s = 0; s < segment->nsects; s++, section++) {
            uint32_t type = section->flags & SECTION_TYPE;
            if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS) continue;
            void **slots = (void **)((uintptr_t)slide + section->addr);
            uint64_t count = section->size / sizeof(void *);
            for (uint64_t k = 0; k < count; k++) {
                uint64_t entry = (uint64_t)section->reserved1 + k;
                if (entry >= dysymtab->nindirectsyms || indirect[entry] != wanted) continue;
                if (slots[k] == replacement) continue;
                void *held = slots[k];
                if (!writeSlot(&slots[k], replacement, readOnly)) continue;
                if (firstHeld && !*firstHeld) *firstHeld = held;
                hits++;
            }
        }
    }
    return hits;
}

static void onImageAdded(const struct mach_header *mh, intptr_t slide) {
    if (!mh || mh->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *header = (const struct mach_header_64 *)mh;
    Dl_info info = {0};
    const char *path = dladdr((const void *)mh, &info) ? info.dli_fname : NULL;
    if (!shouldInspectImage(header, path)) return;

    os_unfair_lock_lock(&sg_rebindLock);
    for (size_t i = 0; i < sg_rebindCount; i++) {
        SGRebindEntry *e = &sg_rebinds[i];
        void *held = NULL;
        NSUInteger hits = rebindInImage(header, slide, e->symbol, e->replacement, &held);
        if (hits > 0) {
            if (!e->firstOriginal && held) e->firstOriginal = held;
            recordImageHitLocked(e, path, header->filetype);
            SGLog(@"rebind: dynamically rebound %s in %s (%s)", e->symbol, imageBaseName(path), filetypeTag(header->filetype));
        }
    }
    os_unfair_lock_unlock(&sg_rebindLock);
}

BOOL SGRebindImport(const char *symbol, void *replacement, void **original) {
    if (!symbol || !symbol[0] || !replacement) return NO;

    os_unfair_lock_lock(&sg_rebindLock);

    // Find existing entry for this symbol (chaining multiple hooks on the same C symbol cleanly).
    SGRebindEntry *entry = NULL;
    void *chainedTarget = NULL;
    for (size_t i = 0; i < sg_rebindCount; i++) {
        if (strcmp(sg_rebinds[i].symbol, symbol) == 0) {
            entry = &sg_rebinds[i];
            chainedTarget = entry->replacement;
            entry->replacement = replacement;
            break;
        }
    }
    if (!entry) {
        if (sg_rebindCount < kMaxRebinds) {
            entry = &sg_rebinds[sg_rebindCount++];
            memset(entry, 0, sizeof(*entry));
            strlcpy(entry->symbol, symbol, sizeof(entry->symbol));
            entry->replacement = replacement;
        }
    }

    void *firstHeld = NULL;
    NSUInteger totalHits = 0;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; i++) {
        const struct mach_header *mh = _dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        const struct mach_header_64 *header = (const struct mach_header_64 *)mh;
        const char *path = _dyld_get_image_name(i);
        if (!shouldInspectImage(header, path)) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        NSUInteger hits = rebindInImage(header, slide, symbol, replacement, &firstHeld);
        if (hits > 0) {
            totalHits += hits;
            if (entry) recordImageHitLocked(entry, path, header->filetype);
        }
    }

    // Resolve *original cleanly:
    //   1) If another module already hooked this symbol, chain onto its replacement.
    //   2) Else use the real pointer read from the first rebound GOT slot.
    //   3) Else fall back to dlsym(RTLD_DEFAULT, symbol) so a guest binary dlopen'd later by
    //      LiveContainer still chains to the true AudioToolbox function without ever calling NULL.
    void *resolvedOriginal = chainedTarget ?: firstHeld;
    if (!resolvedOriginal) {
        resolvedOriginal = dlsym(RTLD_DEFAULT, symbol);
    }
    if (entry && !entry->firstOriginal && resolvedOriginal && !chainedTarget) {
        entry->firstOriginal = resolvedOriginal;
    }
    if (original && resolvedOriginal) {
        *original = resolvedOriginal;
    }

    BOOL needRegisterAddImage = !sg_addImageRegistered;
    if (needRegisterAddImage) sg_addImageRegistered = YES;

    NSString *summary = entry && entry->images[0] ? @(entry->images) : @"armed(dynamic)";
    os_unfair_lock_unlock(&sg_rebindLock);

    if (needRegisterAddImage) {
        _dyld_register_func_for_add_image(onImageAdded);
    }

    SGLog(@"rebind: %s -> %lu slot(s) [%@], orig=%p", symbol, (unsigned long)totalHits, summary, resolvedOriginal);
    return totalHits > 0 || resolvedOriginal != NULL;
}

NSUInteger SGRebindHitCount(const char *symbol) {
    if (!symbol || !symbol[0]) return 0;
    NSUInteger count = 0;
    os_unfair_lock_lock(&sg_rebindLock);
    for (size_t i = 0; i < sg_rebindCount; i++) {
        if (strcmp(sg_rebinds[i].symbol, symbol) == 0) {
            count = sg_rebinds[i].hitCount;
            break;
        }
    }
    os_unfair_lock_unlock(&sg_rebindLock);
    return count;
}

NSString *SGRebindImageSummary(const char *symbol) {
    if (!symbol || !symbol[0]) return @"none";
    NSString *out = nil;
    os_unfair_lock_lock(&sg_rebindLock);
    for (size_t i = 0; i < sg_rebindCount; i++) {
        if (strcmp(sg_rebinds[i].symbol, symbol) == 0) {
            out = sg_rebinds[i].images[0] ? @(sg_rebinds[i].images) : @"armed (waiting for image)";
            break;
        }
    }
    os_unfair_lock_unlock(&sg_rebindLock);
    return out ?: @"not registered";
}
