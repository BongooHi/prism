// Hooks a C function imported by Spotify's binary and any loaded guest/app images (including
// dynamically loaded MH_DYLIB guest executables under LiveContainer and embedded frameworks),
// by pointing their GOT / lazy symbol pointer slots at a replacement. System frameworks in the
// dyld shared cache and this tweak's own dylib are skipped.
//
// Threading: safe to call from %ctor or later; newly loaded images are rebound automatically via
// _dyld_register_func_for_add_image.
#import <Foundation/Foundation.h>

// Registers a rebinding for `symbol` (without the leading underscore) across all currently loaded
// and future non-system dyld images. `original` receives the previous hook in the chain (if already
// registered by another module), the first rebound slot's pointer, or dlsym(RTLD_DEFAULT, symbol).
// Returns YES when at least one slot was rebound or when the hook was armed for dynamic images.
BOOL SGRebindImport(const char *symbol, void *replacement, void **original);

// Diagnostic helpers: how many GOT/lazy slots have been rebound for `symbol` so far, and a short
// summary of the image basenames rebound (e.g. "Spotify (MH_DYLIB)").
NSUInteger SGRebindHitCount(const char *symbol);
NSString *SGRebindImageSummary(const char *symbol);
