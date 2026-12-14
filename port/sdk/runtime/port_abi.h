// port/sdk/runtime/port_abi.h: calling-convention bridge between the game/SDK objects (compiled with
// --target=aarch64-pc-windows-msvc-macho, Windows ARM64 ms_abi) and the macOS host runtime/data/gpu/botnav objects
// (aarch64-apple-darwin, AAPCS64). The game/SDK side (no __APPLE__) already uses the MS ABI.
#ifndef PORT_ABI_H
#define PORT_ABI_H

#if defined(__APPLE__) && defined(__aarch64__)
// AAPCS64 and Windows ARM64 differ at variadic and aggregate call sites.
#define PORT_MS_ABI __attribute__((ms_abi))
#define PORT_SYSV_ABI
#else
#define PORT_MS_ABI
#define PORT_SYSV_ABI
#endif

// Explicit assembler labels bypass the C front end's Mach-O underscore.
#ifdef __APPLE__
#define PORT_ASM_NAME(name) "_" name
#else
#define PORT_ASM_NAME(name) name
#endif

#endif
