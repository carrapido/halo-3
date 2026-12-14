// port/sdk/xam (host code): the guide's own window (guide.h), HALO3_GUIDE_RENDER=window's way of showing it and the
// stand-in while the in-game guide cannot draw (guide_ingame.h). The macOS host (runtime/guide_host_macos.c) has no
// window of its own: the in-game guide always draws it, and guide_host_show reports 0.
#ifndef PORT_XAM_GUIDE_HOST_H
#define PORT_XAM_GUIDE_HOST_H

#ifdef __cplusplus
extern "C" {
#endif

// Shows the window for the guide opening `session` (guide_view::session) over the game window (port_window.h). Returns
// 1 when the window's thread runs, 0 when this host cannot show one (no game window, no display, the window library or
// a thread unavailable; a failure other than no game window is logged): the guide is then operated by controllers.
int guide_host_show(unsigned long session);
// The view changed (guide_revision): the window redraws soon. Any thread; nothing when no window shows.
void guide_host_wake(void);
// Runs entry(argument) on a new detached thread (the guide's work that waits on the network or the clipboard, kept off
// the game's and the window's threads). Returns 1 when it started, 0 when it did not (the caller then runs the work
// itself).
int guide_host_thread_start(void (*entry)(void *argument), void *argument);

void guide_host_footer(char *text, unsigned long capacity, int closes);
int guide_host_navigation_key(int code, int shift);

#ifdef __cplusplus
}
#endif

#endif
