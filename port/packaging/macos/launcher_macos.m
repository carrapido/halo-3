// Halo 3 macOS launcher: the bundle's CFBundleExecutable.
//
// Mirrors the Linux Easy Setup flow (port/packaging/launcher_linux.c): turn the user's retail
// Halo 3 ISO (or an extracted disc folder) into the managed files in
// ~/Library/Application Support/Halo3, then exec Contents/MacOS/halo3.
//
//   <data>/disc/                          extracted disc (ISO input only; a folder is used in place)
//   <data>/default.pe                     xex2pe <disc>/default.xex
//   <data>/shaders/halo3_shaders.pack     shaderpack --xenos --xenos-abi 5 --all
//   <data>/setup.ready                    "1\n<disc path>\n" (first line is SETUP_VERSION)
//   <data>/launcher.plist                 { DiscPath, Source, SetupVersion }
//   <data>/setup.log                      tool output
//
// Command line:
//   Halo3Launcher [game args...]                  launch (setup window when needed; hold Option to re-run setup)
//   Halo3Launcher --setup-only <iso-or-dir> [--data <dir>]   headless setup, exit status 0 on success
//   Halo3Launcher --print-launch [--data <dir>]  print the game command/environment instead of launching
// HALO3_TOOLS_DIR overrides where xiso, xex2pe and shaderpack are found (default: Contents/MacOS).
// The game runs on the native Metal renderer only (HALO3_RENDERER=metal, HALO3_RENDERER_FALLBACK=0).

#import <Cocoa/Cocoa.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

extern char **environ;

static NSString *const kSetupVersion = @"1";   // launcher_prepare.h SETUP_VERSION
static NSString *const kXenosAbi = @"5";       // port/shaders/xenos_spirv_abi.h XE_ABI_VERSION
static NSString *const kErrorDomain = @"Halo3Launcher";

// ---------------------------------------------------------------------------------------------
// Paths

static NSString *g_dataDir;      // effective data directory
static BOOL g_dataOverride;      // --data given: forward as HALO3_DATA

static NSString *DefaultDataDir(void) {
    NSString *home = NSHomeDirectory();
    return [home stringByAppendingPathComponent:@"Library/Application Support/Halo3"];
}

static NSString *MacOSDir(void) {
    NSString *exe = [[NSBundle mainBundle] executablePath];
    if (!exe.length) exe = [[NSProcessInfo processInfo].arguments firstObject];
    return [[exe stringByResolvingSymlinksInPath] stringByDeletingLastPathComponent];
}

static NSString *ToolsDir(void) {
    const char *env = getenv("HALO3_TOOLS_DIR");
    if (env && env[0]) return [NSString stringWithUTF8String:env];
    return MacOSDir();
}

static NSString *DataPath(NSString *name) { return [g_dataDir stringByAppendingPathComponent:name]; }
static NSString *PackPath(void) { return DataPath(@"shaders/halo3_shaders.pack"); }

static BOOL FileExists(NSString *path) {
    BOOL dir = NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&dir] && !dir;
}

static BOOL DirExists(NSString *path) {
    BOOL dir = NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&dir] && dir;
}

static unsigned long long FileSize(NSString *path) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return attrs ? [attrs fileSize] : 0;
}

// launcher_linux.c is_valid_disc_dir: default.xex and maps/mainmenu.map.
static BOOL IsValidDiscDir(NSString *dir) {
    return dir.length && DirExists(dir) && FileExists([dir stringByAppendingPathComponent:@"default.xex"]) &&
           FileExists([dir stringByAppendingPathComponent:@"maps/mainmenu.map"]);
}

// A disc folder, or its maps/ subfolder (launcher_linux.c normalize_disc_dir). nil when invalid.
static NSString *NormalizeDiscDir(NSString *path) {
    NSString *dir = [path stringByStandardizingPath];
    if (IsValidDiscDir(dir)) return dir;
    if ([[dir lastPathComponent] caseInsensitiveCompare:@"maps"] == NSOrderedSame) {
        NSString *parent = [dir stringByDeletingLastPathComponent];
        if (IsValidDiscDir(parent)) return parent;
    }
    return nil;
}

static BOOL IsIsoPath(NSString *path) {
    return [[path pathExtension] caseInsensitiveCompare:@"iso"] == NSOrderedSame && FileExists(path);
}

// ---------------------------------------------------------------------------------------------
// Setup state

// The disc recorded by a completed setup, or nil when setup.ready is missing or stale.
static NSString *ReadyDiscPath(void) {
    NSString *ready = [NSString stringWithContentsOfFile:DataPath(@"setup.ready") encoding:NSUTF8StringEncoding
                                                   error:nil];
    if (!ready) return nil;
    NSArray<NSString *> *lines = [ready componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    if (![[lines.firstObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
            isEqualToString:kSetupVersion])
        return nil;
    NSString *disc = lines.count > 1 ? lines[1] : nil;
    if (!disc.length) {
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:DataPath(@"launcher.plist")];
        disc = plist[@"DiscPath"];
    }
    if (!IsValidDiscDir(disc)) return nil;
    if (!FileExists(PackPath()) || FileSize(PackPath()) == 0) return nil;
    return disc;
}

// ---------------------------------------------------------------------------------------------
// Tool runner

typedef void (^ProgressBlock)(double fraction, NSString *message);   // fraction in [0,1] or <0 when unknown

@interface ToolResult : NSObject
@property int status;
@property(copy) NSString *tail;   // last lines of combined stdout/stderr
@end
@implementation ToolResult
@end

static NSFileHandle *g_log;

static void LogText(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (g_log && data) [g_log writeData:data];
}

static ToolResult *RunTool(NSString *tool, NSArray<NSString *> *args, ProgressBlock progress, BOOL echo) {
    ToolResult *result = [ToolResult new];
    result.status = -1;
    LogText([NSString stringWithFormat:@"$ %@ %@\n", tool, [args componentsJoinedByString:@" "]]);
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:tool]) {
        result.tail = [NSString stringWithFormat:@"Missing setup tool: %@", tool];
        LogText([result.tail stringByAppendingString:@"\n"]);
        return result;
    }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = args;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        result.tail = [NSString stringWithFormat:@"Could not start %@: %@", tool.lastPathComponent,
                                                 error.localizedDescription];
        LogText([result.tail stringByAppendingString:@"\n"]);
        return result;
    }

    NSMutableArray<NSString *> *tail = [NSMutableArray array];
    NSMutableData *pending = [NSMutableData data];
    NSFileHandle *reader = pipe.fileHandleForReading;
    void (^handleLine)(NSString *) = ^(NSString *line) {
        line = [line stringByReplacingOccurrencesOfString:@"\r" withString:@""];
        if (!line.length) return;
        if ([line hasPrefix:@"PROGRESS "]) {
            NSScanner *scanner = [NSScanner scannerWithString:[line substringFromIndex:9]];
            NSInteger pct = 0;
            if ([scanner scanInteger:&pct]) {
                NSString *msg = [[line substringFromIndex:9 + scanner.scanLocation]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                if (progress) progress(MAX(0, MIN(100, pct)) / 100.0, msg);
            }
            return;
        }
        int cur = 0, tot = 0;
        if ([line hasPrefix:@"["] && sscanf(line.UTF8String, "[%d/%d]", &cur, &tot) == 2 && tot > 0) {
            if (progress) progress((double)cur / tot, line);
            return;
        }
        [tail addObject:line];
        if (tail.count > 12) [tail removeObjectAtIndex:0];
        if (progress) progress(-1, line);
    };
    for (;;) {
        NSData *chunk = [reader availableData];
        if (!chunk.length) break;
        if (g_log) [g_log writeData:chunk];
        if (echo) fwrite(chunk.bytes, 1, chunk.length, stdout), fflush(stdout);
        [pending appendData:chunk];
        const char *bytes = pending.bytes;
        NSUInteger start = 0;
        for (NSUInteger i = 0; i < pending.length; ++i) {
            if (bytes[i] != '\n') continue;
            NSString *line = [[NSString alloc] initWithBytes:bytes + start length:i - start
                                                    encoding:NSUTF8StringEncoding];
            if (line) handleLine(line);
            start = i + 1;
        }
        [pending replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
    }
    if (pending.length) {
        NSString *line = [[NSString alloc] initWithData:pending encoding:NSUTF8StringEncoding];
        if (line) handleLine(line);
    }
    [task waitUntilExit];
    result.status = task.terminationReason == NSTaskTerminationReasonExit ? task.terminationStatus : -1;
    result.tail = [tail componentsJoinedByString:@"\n"];
    LogText([NSString stringWithFormat:@"[exit %d]\n", result.status]);
    return result;
}

// ---------------------------------------------------------------------------------------------
// Setup

static NSError *SetupError(NSString *title, NSString *detail) {
    return [NSError errorWithDomain:kErrorDomain
                               code:1
                           userInfo:@{ NSLocalizedDescriptionKey : title,
                                       NSLocalizedRecoverySuggestionErrorKey : detail ?: @"" }];
}

static NSString *ToolPath(NSString *name) { return [ToolsDir() stringByAppendingPathComponent:name]; }

static BOOL ReplaceItem(NSString *from, NSString *to, NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:to] && ![fm removeItemAtPath:to error:error]) return NO;
    return [fm moveItemAtPath:from toPath:to error:error];
}

// Maps each step's progress into an overall range for the UI.
static ProgressBlock StageProgress(ProgressBlock progress, NSString *label, double lo, double hi) {
    if (!progress) return nil;
    return ^(double fraction, NSString *message) {
        progress(fraction < 0 ? -1 : lo + fraction * (hi - lo),
                 message.length ? [NSString stringWithFormat:@"%@ — %@", label, message] : label);
    };
}

// Hook for the Metal shader-translation step, run after shaderpack produced the Xenos SPIR-V pack.
// Currently a no-op that succeeds; on failure it must set *error and return NO.
static BOOL runMetalShaderStep(NSString *disc, NSString *pe, NSString *spirvPack, ProgressBlock progress, BOOL echo,
                               NSError **error) {
    (void)disc, (void)pe, (void)spirvPack, (void)progress, (void)echo, (void)error;
    return YES;
}

// Returns the disc path recorded in setup.ready, or nil with *error set.
static NSString *PerformSetup(NSString *input, ProgressBlock progress, BOOL echo, NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *fsError = nil;
    if (![fm createDirectoryAtPath:DataPath(@"shaders") withIntermediateDirectories:YES attributes:nil
                             error:&fsError]) {
        *error = SetupError(@"Cannot Create the Data Folder", fsError.localizedDescription);
        return nil;
    }
    g_log = nil;
    NSString *logPath = DataPath(@"setup.log");
    if ([@"" writeToFile:logPath atomically:NO encoding:NSUTF8StringEncoding error:nil])
        g_log = [NSFileHandle fileHandleForWritingAtPath:logPath];
    LogText([NSString stringWithFormat:@"Halo 3 setup: %@\nData: %@\nTools: %@\n", input, g_dataDir, ToolsDir()]);

    // Invalidate the previous setup before touching its files.
    [fm removeItemAtPath:DataPath(@"setup.ready") error:nil];

    NSString *source = [input stringByStandardizingPath];
    NSString *disc = nil;
    BOOL isIso = IsIsoPath(source);
    if (isIso) {
        NSString *tmp = DataPath(@"disc.tmp");
        [fm removeItemAtPath:tmp error:nil];
        if (![fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:&fsError]) {
            *error = SetupError(@"Cannot Create the Disc Folder", fsError.localizedDescription);
            return nil;
        }
        ToolResult *r = RunTool(ToolPath(@"xiso"), @[ @"extract", @"--progress", source, tmp ],
                                StageProgress(progress, @"Extracting Halo 3 ISO", 0.0, 0.55), echo);
        if (r.status != 0 || !IsValidDiscDir(tmp)) {
            *error = SetupError(@"ISO Extraction Failed",
                                r.status != 0 && r.tail.length
                                    ? r.tail
                                    : @"Select a retail Halo 3 Xbox 360 ISO with default.xex and maps/mainmenu.map.");
            return nil;
        }
        disc = DataPath(@"disc");
        if (!ReplaceItem(tmp, disc, &fsError)) {
            *error = SetupError(@"Cannot Publish the Disc Folder", fsError.localizedDescription);
            return nil;
        }
    } else {
        disc = NormalizeDiscDir(source);
        if (!disc) {
            *error = SetupError(@"Invalid Halo 3 Disc",
                                @"Select a Halo 3 ISO, or an extracted disc folder with default.xex and "
                                @"maps/mainmenu.map.");
            return nil;
        }
    }

    double base = isIso ? 0.55 : 0.0;
    NSString *pe = DataPath(@"default.pe"), *peTmp = DataPath(@"default.pe.tmp");
    [fm removeItemAtPath:peTmp error:nil];
    ToolResult *r = RunTool(ToolPath(@"xex2pe"), @[ [disc stringByAppendingPathComponent:@"default.xex"], peTmp ],
                            StageProgress(progress, @"Unpacking default.xex", base, base + 0.03), echo);
    if (r.status != 0 || FileSize(peTmp) == 0 || !ReplaceItem(peTmp, pe, &fsError)) {
        *error = SetupError(@"XEX Unpack Failed", r.status != 0 && r.tail.length
                                                      ? r.tail
                                                      : @"Failed to unpack a valid retail executable. See setup.log.");
        return nil;
    }

    NSString *pack = PackPath(), *packTmp = [pack stringByAppendingString:@".tmp"];
    NSString *manifestTmp = [packTmp stringByAppendingString:@".tsv"];
    [fm removeItemAtPath:packTmp error:nil];
    [fm removeItemAtPath:manifestTmp error:nil];
    NSString *jobs = [NSString stringWithFormat:@"%lu", (unsigned long)MAX(1, [NSProcessInfo processInfo].activeProcessorCount)];
    r = RunTool(ToolPath(@"shaderpack"),
                @[ @"--xenos", @"--xenos-abi", kXenosAbi, @"--all", @"--progress", @"--executable", pe, @"--maps-dir",
                   [disc stringByAppendingPathComponent:@"maps"], @"--out", packTmp, @"-j", jobs ],
                StageProgress(progress, @"Compiling Xbox 360 Shaders", base + 0.03, 0.99), echo);
    if (r.status != 0 || FileSize(packTmp) == 0 || !ReplaceItem(packTmp, pack, &fsError)) {
        *error = SetupError(@"Shader Compilation Failed",
                            r.status != 0 && r.tail.length ? r.tail
                                                           : @"Could not compile Xbox 360 shaders. See setup.log.");
        return nil;
    }
    if (FileExists(manifestTmp)) ReplaceItem(manifestTmp, [pack stringByAppendingString:@".tsv"], nil);

    if (!runMetalShaderStep(disc, pe, pack, progress, echo, error)) return nil;

    NSDictionary *plist = @{ @"DiscPath" : disc, @"Source" : source, @"SetupVersion" : kSetupVersion };
    NSString *ready = [NSString stringWithFormat:@"%@\n%@\n", kSetupVersion, disc];
    if (![plist writeToURL:[NSURL fileURLWithPath:DataPath(@"launcher.plist")] error:&fsError] ||
        ![ready writeToFile:DataPath(@"setup.ready") atomically:YES encoding:NSUTF8StringEncoding error:&fsError]) {
        *error = SetupError(@"Cannot Save the Setup", fsError.localizedDescription);
        return nil;
    }
    LogText(@"Setup complete.\n");
    [g_log closeFile];
    g_log = nil;
    if (progress) progress(1.0, @"Ready to play");
    return disc;
}

// ---------------------------------------------------------------------------------------------
// Launch

static BOOL IsLauncherArg(NSString *arg) {
    return [arg hasPrefix:@"-psn_"] || [arg isEqualToString:@"-NSDocumentRevisionsDebugMode"];
}

// Configures the environment for halo3 and builds its argv (forwarded launcher args).
static NSArray<NSString *> *PrepareLaunch(NSString *disc, NSArray<NSString *> *gameArgs) {
    setenv("HALO3_DISC", disc.fileSystemRepresentation, 1);
    if (g_dataOverride) setenv("HALO3_DATA", g_dataDir.fileSystemRepresentation, 1);
    else unsetenv("HALO3_DATA");
    // macOS uses only the native Metal renderer: no Vulkan loader, no MoltenVK, no fallback.
    setenv("HALO3_RENDERER", "metal", 0);
    setenv("HALO3_RENDERER_FALLBACK", "0", 1);
    NSMutableArray *argv = [NSMutableArray arrayWithObject:[MacOSDir() stringByAppendingPathComponent:@"halo3"]];
    for (NSString *arg in gameArgs)
        if (!IsLauncherArg(arg)) [argv addObject:arg];
    return argv;
}

// Replaces this process with the game. Returns only on failure.
static NSString *ExecGame(NSArray<NSString *> *argv) {
    char **cargv = calloc(argv.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < argv.count; ++i) cargv[i] = strdup([argv[i] fileSystemRepresentation]);
    fflush(NULL);
    execve(cargv[0], cargv, environ);
    NSString *message = [NSString stringWithFormat:@"%s: %s", cargv[0], strerror(errno)];
    for (NSUInteger i = 0; i < argv.count; ++i) free(cargv[i]);
    free(cargv);
    return message;
}

// ---------------------------------------------------------------------------------------------
// UI

@interface LauncherDelegate : NSObject <NSApplicationDelegate, NSOpenSavePanelDelegate, NSWindowDelegate>
@property(strong) NSArray<NSString *> *gameArgs;
@property(strong) NSWindow *window;
@property(strong) NSTextField *status;
@property(strong) NSProgressIndicator *bar;
@property(strong) NSTextView *log;
@property(strong) NSButton *chooseButton;
@property(strong) NSButton *playButton;
@property BOOL busy;
@end

@implementation LauncherDelegate

- (void)buildMenu {
    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new];
    [bar addItem:appItem];
    NSMenu *app = [[NSMenu alloc] initWithTitle:@"Halo 3"];
    [app addItemWithTitle:@"Run Setup Again…" action:@selector(chooseDisc:) keyEquivalent:@"r"].target = self;
    [app addItem:[NSMenuItem separatorItem]];
    [app addItemWithTitle:@"Quit Halo 3" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = app;
    [NSApp setMainMenu:bar];
}

- (NSTextField *)label:(NSString *)text frame:(NSRect)frame font:(NSFont *)font {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    label.font = font;
    label.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.window.contentView addSubview:label];
    return label;
}

- (void)buildWindow {
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 330)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                        NSWindowStyleMaskMiniaturizable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"Halo 3 Setup";
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    [self label:@"Halo 3 — First-Time Setup" frame:NSMakeRect(20, 285, 520, 26)
           font:[NSFont boldSystemFontOfSize:18]];
    NSTextField *info = [self label:@"Select your Halo 3 Xbox 360 ISO or an extracted disc folder (with default.xex). "
                                    @"The game files stay on this Mac in ~/Library/Application Support/Halo3."
                              frame:NSMakeRect(20, 240, 520, 40)
                               font:[NSFont systemFontOfSize:12]];
    info.lineBreakMode = NSLineBreakByWordWrapping;
    info.maximumNumberOfLines = 3;

    self.status = [self label:@"" frame:NSMakeRect(20, 212, 520, 20) font:[NSFont systemFontOfSize:12]];
    self.bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 192, 520, 16)];
    self.bar.indeterminate = NO;
    self.bar.minValue = 0;
    self.bar.maxValue = 1;
    [self.window.contentView addSubview:self.bar];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 60, 520, 124)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    self.log = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 520, 124)];
    self.log.editable = NO;
    self.log.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];
    self.log.autoresizingMask = NSViewWidthSizable;
    scroll.documentView = self.log;
    [self.window.contentView addSubview:scroll];

    self.chooseButton = [NSButton buttonWithTitle:@"Select Halo 3 ISO or Disc Folder…" target:self
                                           action:@selector(chooseDisc:)];
    self.chooseButton.frame = NSMakeRect(20, 16, 280, 32);
    self.chooseButton.keyEquivalent = @"\r";
    [self.window.contentView addSubview:self.chooseButton];
    self.playButton = [NSButton buttonWithTitle:@"Play" target:self action:@selector(play:)];
    self.playButton.frame = NSMakeRect(440, 16, 100, 32);
    [self.window.contentView addSubview:self.playButton];
    [self refreshButtons];
    [self.window center];
}

- (void)refreshButtons {
    self.chooseButton.enabled = !self.busy;
    self.playButton.enabled = !self.busy && ReadyDiscPath() != nil;
    self.status.stringValue = self.busy ? self.status.stringValue
                                        : (ReadyDiscPath() ? @"Setup complete. Press Play, or choose another disc."
                                                           : @"Setup required.");
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [self buildMenu];
    [self buildWindow];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }

- (BOOL)windowShouldClose:(NSWindow *)window { return !self.busy; }

- (BOOL)panel:(id)sender shouldEnableURL:(NSURL *)url {
    NSNumber *isDir = nil;
    [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
    return isDir.boolValue || [url.pathExtension caseInsensitiveCompare:@"iso"] == NSOrderedSame;
}

- (void)chooseDisc:(id)sender {
    if (self.busy) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Select Halo 3 ISO or disc folder";
    panel.message = @"Select a Halo 3 .iso file, or a folder containing default.xex.";
    panel.prompt = @"Select";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.delegate = self;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse response) {
                      if (response != NSModalResponseOK || !panel.URL) return;
                      NSString *path = panel.URL.path;
                      if (!IsIsoPath(path) && !NormalizeDiscDir(path)) {
                          [self showError:SetupError(@"Invalid Halo 3 Disc",
                                                     @"Select a Halo 3 .iso file, or an extracted disc folder that "
                                                     @"contains default.xex and maps/mainmenu.map.")];
                          return;
                      }
                      [self runSetup:path];
                  }];
}

- (void)appendLog:(NSString *)line {
    NSDictionary *attrs = @{ NSFontAttributeName : self.log.font ?: [NSFont systemFontOfSize:10],
                             NSForegroundColorAttributeName : [NSColor textColor] };
    [self.log.textStorage appendAttributedString:[[NSAttributedString alloc]
                                                     initWithString:[line stringByAppendingString:@"\n"]
                                                         attributes:attrs]];
    if (self.log.textStorage.length > 200000)
        [self.log.textStorage deleteCharactersInRange:NSMakeRange(0, self.log.textStorage.length - 100000)];
    [self.log scrollToEndOfDocument:nil];
}

- (void)runSetup:(NSString *)path {
    self.busy = YES;
    self.status.stringValue = @"Preparing…";
    self.bar.doubleValue = 0;
    [self refreshButtons];
    [self appendLog:[NSString stringWithFormat:@"Source: %@", path]];
    ProgressBlock progress = ^(double fraction, NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraction >= 0) {
                self.bar.doubleValue = fraction;
                self.status.stringValue = message;
            } else {
                [self appendLog:message];
            }
        });
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSString *disc = PerformSetup(path, progress, NO, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (!disc) {
                self.bar.doubleValue = 0;
                [self refreshButtons];
                [self showError:error];
                return;
            }
            self.bar.doubleValue = 1;
            [self appendLog:@"Setup complete."];
            [self refreshButtons];
            [self play:nil];
        });
    });
}

- (void)showError:(NSError *)error {
    [self appendLog:[NSString stringWithFormat:@"Error: %@", error.localizedDescription]];
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleCritical;
    alert.messageText = error.localizedDescription;
    NSString *detail = error.localizedRecoverySuggestion ?: @"";
    alert.informativeText = [NSString stringWithFormat:@"%@\n\nLog: %@", detail, DataPath(@"setup.log")];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)play:(id)sender {
    NSString *disc = ReadyDiscPath();
    if (!disc) return;
    [self.window orderOut:nil];
    NSString *failure = ExecGame(PrepareLaunch(disc, self.gameArgs));
    [self.window makeKeyAndOrderFront:nil];
    [self showError:SetupError(@"Could Not Start Halo 3", failure)];
}

@end

// ---------------------------------------------------------------------------------------------

static int Usage(void) {
    fprintf(stderr, "usage: Halo3Launcher [game args...]\n"
                    "       Halo3Launcher --setup-only <iso-or-disc-dir> [--data <dir>]\n"
                    "       Halo3Launcher --print-launch [--data <dir>] [game args...]\n");
    return 2;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSArray<NSString *> *all = [NSProcessInfo processInfo].arguments;
        NSString *setupInput = nil;
        BOOL setupOnly = NO, printLaunch = NO;
        NSMutableArray<NSString *> *gameArgs = [NSMutableArray array];
        g_dataDir = DefaultDataDir();
        for (NSUInteger i = 1; i < all.count; ++i) {
            NSString *arg = all[i];
            if ([arg isEqualToString:@"--setup-only"]) {
                if (++i >= all.count) return Usage();
                setupOnly = YES;
                setupInput = all[i];
            } else if ([arg isEqualToString:@"--data"]) {
                if (++i >= all.count) return Usage();
                g_dataDir = [all[i] stringByStandardizingPath];
                g_dataOverride = YES;
            } else if ([arg isEqualToString:@"--print-launch"]) {
                printLaunch = YES;
            } else {
                [gameArgs addObject:arg];
            }
        }

        if (setupOnly) {
            NSError *error = nil;
            NSString *disc = PerformSetup(setupInput, nil, YES, &error);
            if (!disc) {
                fprintf(stderr, "Halo3Launcher: %s\n%s\n", error.localizedDescription.UTF8String,
                        error.localizedRecoverySuggestion.UTF8String ?: "");
                return 1;
            }
            printf("Halo3Launcher: setup complete (disc %s, data %s)\n", disc.UTF8String, g_dataDir.UTF8String);
            return 0;
        }

        BOOL forceSetup = ([NSEvent modifierFlags] & NSEventModifierFlagOption) != 0;
        NSString *disc = forceSetup ? nil : ReadyDiscPath();
        if (printLaunch) {
            if (!disc) {
                fprintf(stderr, "Halo3Launcher: setup required (no valid %s)\n", DataPath(@"setup.ready").UTF8String);
                return 1;
            }
            NSArray<NSString *> *cmd = PrepareLaunch(disc, gameArgs);
            const char *keys[] = { "HALO3_DISC", "HALO3_DATA", "HALO3_RENDERER", "HALO3_RENDERER_FALLBACK" };
            for (size_t k = 0; k < sizeof(keys) / sizeof(keys[0]); ++k)
                printf("%s=%s\n", keys[k], getenv(keys[k]) ?: "(unset)");
            printf("exec %s\n", [cmd componentsJoinedByString:@" "].UTF8String);
            return 0;
        }
        if (disc) {
            NSString *failure = ExecGame(PrepareLaunch(disc, gameArgs));
            fprintf(stderr, "Halo3Launcher: could not start the game: %s\n", failure.UTF8String);
            // Fall through to the setup window so the user sees the problem.
        }

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        LauncherDelegate *delegate = [LauncherDelegate new];
        delegate.gameArgs = gameArgs;
        NSApp.delegate = delegate;
        [NSApp run];
        (void)argc;
        (void)argv;
    }
    return 0;
}
