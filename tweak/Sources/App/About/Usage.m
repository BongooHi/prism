// Prism queries GitHub Releases directly and does not transmit install telemetry.
// Stub accessors remain so update-check callers stay minimal and cleanly linked.
#import "Core/SGCore.h"
#import "About.h"

BOOL SGUsageOwed(void) {
    return NO;
}

void SGUsageNoteAsked(void) {
}

NSData *SGUsageBody(void) {
    return nil;
}
