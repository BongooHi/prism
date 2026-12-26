// Live Resource Monitor (Diagnostics tab + Shrinkable Floating PiP, OFF by default).
//
// Zero-overhead guarantee: when SGKeyResourceMonitorEnabled is OFF (the default), no timers,
// Mach thread/task samplers, CADisplayLinks, or overlay windows run.
#import <UIKit/UIKit.h>

#define SGKeyResourceMonitorEnabled     @"spotifyglass.diagnostics.resourceMonitor.enabled"
#define SGKeyResourceMonitorPiPEnabled  @"spotifyglass.diagnostics.resourceMonitor.pip"
#define SGKeyResourceMonitorPiPExpanded @"spotifyglass.diagnostics.resourceMonitor.pipExpanded"
#define SGKeyResourceMonitorPiPCorner   @"spotifyglass.diagnostics.resourceMonitor.pipCorner"

extern NSNotificationName const SGResourceMonitorStateDidChangeNotification;

BOOL SGResourceMonitorEnabled(void);
void SGSetResourceMonitorEnabled(BOOL on);

BOOL SGResourceMonitorPiPEnabled(void);
void SGSetResourceMonitorPiPEnabled(BOOL on);

NSString *SGResourceMonitorSummary(void);
UIViewController *SGResourceMonitorPage(void);
