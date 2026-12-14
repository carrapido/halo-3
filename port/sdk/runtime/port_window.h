#ifndef PORT_RUNTIME_PORT_WINDOW_H
#define PORT_RUNTIME_PORT_WINDOW_H

/*
 * The game's one OS window (HALO3_WINDOW=1), for the renderer to present into (port/sdk/d3d/gpu_device.cpp): an
 * AppKit window with a CAMetalLayer (window_macos.mm). A run with no display still starts (port_window_open fails and
 * the renderer stays offscreen).
 */

#ifdef __cplusplus
extern "C" {
#endif

/* e_gpu_window_system values (port/sdk/d3d/gpu_backend.h) */
#define PORT_WINDOW_SYSTEM_NONE 0
#define PORT_WINDOW_SYSTEM_METAL 7

/* The window system this build opens windows with. */
int port_window_system(void);
/* Opens and shows a window with a client area of width x height, in the window mode halo3.ini asks for (window_mode,
 * HALO3_WINDOW_MODE: port_config.h). Returns 1 on success (the reason for a failure is logged through
 * port_write_error). One window at a time. */
int port_window_open(const char *title, unsigned int width, unsigned int height);
/* Native handles for the Metal surface: no display (NULL) and the window's CAMetalLayer. */
void *port_window_native_display(void);
__UINTPTR_TYPE__ port_window_native_window(void);
/* Current logical/client window dimensions and monotonic revision incremented on resize/mode configures. Any argument
 * may be NULL. */
void port_window_extent(unsigned int *width, unsigned int *height, unsigned long *revision);
/* Handles pending window events without blocking, and puts the window in the mode the settings ask for once the Guide
 * changed it (windowed, borderless, fullscreen). Returns 0 once the user has asked to close the window. */
int port_window_pump(void);
/* The keyboard key (port/sdk/input/kbm_bindings.h e_port_key; k_port_key_none for none) a host key is: a macOS
 * virtual key code (kVK_*) (window_macos.mm). */
int port_window_key_code(__UINTPTR_TYPE__ host_key, __INTPTR_TYPE__ host_flags);
/* Returns 1 when no OS window is open (headless) or when the open OS window is currently active/focused; 0 when unfocused. */
int port_window_is_focused(void);
void port_window_close(void);


#ifdef __cplusplus
}
#endif

#endif /* PORT_RUNTIME_PORT_WINDOW_H */
