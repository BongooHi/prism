// In-player Lyrics Source switcher sheet and undimmed live Liquid Glass Lyrics Timing offset tray.
#import <UIKit/UIKit.h>

// Presents the native sheet for switching providers or running "Search All Sources" on the current track.
void SGRPlayerPresentLyricsSourceSheet(void);

// Presents the compact, undimmed Liquid Glass floating timing tray over the lower player area so
// lyrics stay bright and live-scrolling while adjusting per-track or global timing offsets.
void SGRPlayerPresentLyricsTimingTray(void);
void SGRPlayerDismissLyricsTimingTray(void);
