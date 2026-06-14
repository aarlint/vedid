// vedid — virtual EDID override CLI for Apple Silicon macOS.
//
// Applies a non-destructive, RAM-only EDID override to an external display via
// the private IOAVServiceSetVirtualEDIDMode SPI (the same mechanism BetterDisplay
// uses for "Apply Custom EDID"). It NEVER writes the monitor's EEPROM (no I2C),
// so the worst case is reverted by unplug/replug or reboot.
//
// Primary use case: a panel whose EDID reports a physical size with a different
// aspect ratio than its pixel resolution (e.g. a 32:9 ultrawide driven as a 16:9
// pane in Picture-by-Picture). Games that derive their camera aspect from
// CGDisplayScreenSize (League of Legends on Apple Silicon, via Rosetta) then
// render squished. `vedid aspect` rewrites the reported physical size to match
// the pixel aspect and the squish disappears.
//
// Build:  make           (or see the clang line in the Makefile)
// License: MIT

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#include <sys/sysctl.h>
#include <limits.h>
#include <math.h>

// ---- Private SPI (resolved at link time from CoreDisplay/IOKit private frameworks).
//      Validated live on M3 Pro / macOS 26.5.1; see README for provenance. ----
typedef CFTypeRef IOAVServiceRef;
extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef, io_service_t);
extern IOReturn IOAVServiceCopyEDID(IOAVServiceRef, CFDataRef *);
extern IOReturn IOAVServiceSetVirtualEDIDMode(IOAVServiceRef, uint32_t, CFDataRef);
extern CFDictionaryRef CoreDisplay_DisplayCreateInfoDictionary(CGDirectDisplayID);

#pragma mark - EDID helpers

static bool ValidEDID(const uint8_t *b, size_t n) {
    if (n != 128 && n != 256) return false;
    static const uint8_t magic[8] = {0,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0};
    if (memcmp(b, magic, 8) != 0) return false;
    for (size_t off = 0; off < n; off += 128) {
        uint8_t sum = 0;
        for (size_t i = 0; i < 128; i++) sum = (uint8_t)(sum + b[off+i]);
        if (sum != 0) return false;
    }
    if (n == 256 && b[0x7E] != 1) return false;
    return true;
}

static void FixChecksum(uint8_t *e, size_t base) {
    uint8_t sum = 0;
    for (int i = 0; i < 127; i++) sum = (uint8_t)(sum + e[base+i]);
    e[base+127] = (uint8_t)((256 - sum) & 0xFF);
}

// Rewrite one 18-byte detailed-timing descriptor's image size so H/V == ar (keeps V).
static void PatchDTDAspect(uint8_t *e, size_t off, double ar) {
    if (e[off] == 0 && e[off+1] == 0) return;            // monitor descriptor, not a DTD
    int V = ((e[off+14] & 0x0F) << 8) | e[off+13];
    if (V <= 0) return;
    int H = (int)lround(V * ar);
    e[off+12] = H & 0xFF;
    e[off+14] = (uint8_t)(((H >> 8) << 4) | ((V >> 8) & 0x0F));
}

// Patch every physical-size field in the EDID to aspect ratio `ar`. Returns a new NSData.
static NSData *PatchedEDIDForAspect(NSData *factory, double ar) {
    NSMutableData *m = [factory mutableCopy];
    uint8_t *e = m.mutableBytes;
    NSUInteger n = m.length;

    // base block: preferred DTD @54 (+ any further DTDs at 72/90/108 are monitor descs, skipped)
    for (size_t off = 54; off + 18 <= 128; off += 18) PatchDTDAspect(e, off, ar);
    // base "max image size" cm bytes (21=H, 22=V): keep V, set H = round(V*ar)
    if (e[22] > 0) e[21] = (uint8_t)fmin(255, lround(e[22] * ar));
    FixChecksum(e, 0);

    // CTA-861 extension DTDs
    if (n >= 256 && e[128] == 0x02) {
        size_t dstart = 128 + e[130];
        for (size_t off = dstart; off + 18 <= 256 && (e[off] || e[off+1]); off += 18)
            PatchDTDAspect(e, off, ar);
        FixChecksum(e, 128);
    }
    return m;
}

#pragma mark - IOKit / display resolution

static io_service_t CopyAVServiceForDisplay(CGDirectDisplayID display) {
    if (CGDisplayIsBuiltin(display)) return MACH_PORT_NULL;     // never touch builtin
    CFDictionaryRef info = CoreDisplay_DisplayCreateInfoDictionary(display);
    if (!info) return MACH_PORT_NULL;
    CFStringRef loc = CFDictionaryGetValue(info, CFSTR("IODisplayLocation"));
    char wantPath[1024] = {0};
    if (!loc || !CFStringGetCString(loc, wantPath, sizeof(wantPath), kCFStringEncodingUTF8)) {
        CFRelease(info); return MACH_PORT_NULL;
    }
    CFRetain(loc); CFRelease(info);

    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    io_iterator_t it = IO_OBJECT_NULL;
    if (IORegistryEntryCreateIterator(root, kIOServicePlane,
            kIORegistryIterateRecursively, &it) != KERN_SUCCESS) {
        CFRelease(loc); return MACH_PORT_NULL;
    }
    io_service_t result = MACH_PORT_NULL; bool inSubtree = false; io_service_t s;
    while ((s = IOIteratorNext(it)) != IO_OBJECT_NULL) {
        io_string_t path = {0};
        if (IORegistryEntryGetPath(s, kIOServicePlane, path) == KERN_SUCCESS) {
            if (!inSubtree && strcmp(path, wantPath) == 0) inSubtree = true;
        }
        if (inSubtree) {
            io_name_t name = {0};
            if (IORegistryEntryGetName(s, name) == KERN_SUCCESS &&
                strcmp(name, "DCPAVServiceProxy") == 0) {
                CFTypeRef l = IORegistryEntrySearchCFProperty(s, kIOServicePlane,
                    CFSTR("Location"), kCFAllocatorDefault, kIORegistryIterateRecursively);
                bool external = l && CFGetTypeID(l) == CFStringGetTypeID() &&
                    CFStringCompare((CFStringRef)l, CFSTR("External"), 0) == kCFCompareEqualTo;
                if (l) CFRelease(l);
                if (external) { result = s; break; }
            }
        }
        IOObjectRelease(s);
    }
    IOObjectRelease(it); CFRelease(loc);
    return result;
}

static IOAVServiceRef CreateAVService(CGDirectDisplayID d) {
    io_service_t svc = CopyAVServiceForDisplay(d);
    if (!svc) return NULL;
    IOAVServiceRef av = IOAVServiceCreateWithService(kCFAllocatorDefault, svc);
    IOObjectRelease(svc);
    return av;
}

static NSData *ReadEDID(IOAVServiceRef av) {
    CFDataRef e = NULL;
    if (IOAVServiceCopyEDID(av, &e) != kIOReturnSuccess || !e) return nil;
    return (__bridge_transfer NSData *)e;
}

#pragma mark - display selection

static NSString *DisplayName(CGDirectDisplayID d) {
    CFDictionaryRef info = CoreDisplay_DisplayCreateInfoDictionary(d);
    NSString *name = nil;
    if (info) {
        CFDictionaryRef names = CFDictionaryGetValue(info, CFSTR("DisplayProductName"));
        if (names && CFGetTypeID(names) == CFDictionaryGetTypeID()) {
            CFIndex c = CFDictionaryGetCount(names);
            if (c > 0) {
                const void *vals[c];
                CFDictionaryGetKeysAndValues(names, NULL, vals);
                name = [(__bridge NSString *)vals[0] copy];
            }
        }
        CFRelease(info);
    }
    return name ?: @"(unknown)";
}

// selector: numeric displayID | "VENDOR:PRODUCT" hex | "external" | name substring
static CGDirectDisplayID ResolveDisplay(NSString *sel) {
    CGDirectDisplayID ids[16]; uint32_t n = 0;
    CGGetOnlineDisplayList(16, ids, &n);
    if (!sel || sel.length == 0 || [sel isEqualToString:@"external"]) {
        for (uint32_t i = 0; i < n; i++) if (!CGDisplayIsBuiltin(ids[i])) return ids[i];
        return 0;
    }
    if ([sel rangeOfString:@":"].location != NSNotFound) {
        NSArray *p = [sel componentsSeparatedByString:@":"];
        uint32_t v = (uint32_t)strtoul([p[0] UTF8String], NULL, 16);
        uint32_t pr = (uint32_t)strtoul([p[1] UTF8String], NULL, 16);
        for (uint32_t i = 0; i < n; i++)
            if (CGDisplayVendorNumber(ids[i]) == v && CGDisplayModelNumber(ids[i]) == pr) return ids[i];
        return 0;
    }
    BOOL numeric = [sel rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
    if (numeric) {
        CGDirectDisplayID want = (CGDirectDisplayID)sel.intValue;
        for (uint32_t i = 0; i < n; i++) if (ids[i] == want) return ids[i];
        return 0;
    }
    for (uint32_t i = 0; i < n; i++)
        if ([DisplayName(ids[i]) rangeOfString:sel options:NSCaseInsensitiveSearch].location != NSNotFound)
            return ids[i];
    return 0;
}

static double PixelAspect(CGDirectDisplayID d) {
    size_t w = CGDisplayPixelsWide(d), h = CGDisplayPixelsHigh(d);
    return h ? (double)w / (double)h : 0;
}

// CGDisplayScreenSize briefly returns 0 during the post-apply reconfigure; settle.
static CGSize WaitSize(CGDirectDisplayID d) {
    for (int i = 0; i < 20; i++) {
        CGSize s = CGDisplayScreenSize(d);
        if (s.width > 0 && s.height > 0) return s;
        usleep(80000);
    }
    return CGDisplayScreenSize(d);
}

#pragma mark - commands

static int cmd_list(void) {
    CGDirectDisplayID ids[16]; uint32_t n = 0;
    CGGetOnlineDisplayList(16, ids, &n);
    printf("%-5s %-26s %-10s %-13s %-16s %s\n", "ID", "NAME", "VEND:PROD", "PIXELS(AR)", "PHYS mm(AR)", "NOTE");
    for (uint32_t i = 0; i < n; i++) {
        CGDirectDisplayID d = ids[i];
        CGSize ph = CGDisplayScreenSize(d);
        double pxAR = PixelAspect(d), phAR = ph.height ? ph.width/ph.height : 0;
        char px[32], pm[40];
        snprintf(px, sizeof px, "%zux%zu(%.2f)", CGDisplayPixelsWide(d), CGDisplayPixelsHigh(d), pxAR);
        snprintf(pm, sizeof pm, "%.0fx%.0f(%.2f)", ph.width, ph.height, phAR);
        const char *note = CGDisplayIsBuiltin(d) ? "builtin"
            : (fabs(pxAR - phAR) > 0.05 ? "ASPECT MISMATCH -> squish risk" : "ok");
        printf("%-5u %-26s %04x:%04x  %-13s %-16s %s\n", d,
               [DisplayName(d) UTF8String], CGDisplayVendorNumber(d), CGDisplayModelNumber(d),
               px, pm, note);
    }
    return 0;
}

static int cmd_dump(CGDirectDisplayID d, NSString *out) {
    IOAVServiceRef av = CreateAVService(d);
    if (!av) { fprintf(stderr, "vedid: no AV service for display %u\n", d); return 1; }
    NSData *e = ReadEDID(av); CFRelease(av);
    if (!e) { fprintf(stderr, "vedid: EDID read failed\n"); return 1; }
    if (out) { [e writeToFile:out atomically:YES]; fprintf(stderr, "wrote %lu bytes -> %s\n", (unsigned long)e.length, out.UTF8String); }
    else printf("%s\n", [[e base64EncodedStringWithOptions:0] UTF8String]);
    return 0;
}

static int applyData(CGDirectDisplayID d, NSData *edid) {
    if (!ValidEDID(edid.bytes, edid.length)) { fprintf(stderr, "vedid: invalid EDID (len=%lu)\n", (unsigned long)edid.length); return 1; }
    IOAVServiceRef av = CreateAVService(d);
    if (!av) { fprintf(stderr, "vedid: no AV service for display %u\n", d); return 1; }
    IOReturn r = IOAVServiceSetVirtualEDIDMode(av, 1, (__bridge CFDataRef)edid);
    CFRelease(av);
    if (r != kIOReturnSuccess) { fprintf(stderr, "vedid: apply failed rc=0x%x\n", r); return 1; }
    return 0;
}

static int cmd_apply(CGDirectDisplayID d, NSString *file) {
    NSData *e = [NSData dataWithContentsOfFile:file];
    if (!e) { fprintf(stderr, "vedid: cannot read %s\n", file.UTF8String); return 1; }
    int rc = applyData(d, e);
    if (rc == 0) { CGSize s = WaitSize(d); fprintf(stderr, "applied; physMM now %.0fx%.0f\n", s.width, s.height); }
    return rc;
}

static int cmd_aspect(CGDirectDisplayID d, double ar) {
    IOAVServiceRef av = CreateAVService(d);
    if (!av) { fprintf(stderr, "vedid: no AV service for display %u\n", d); return 1; }
    NSData *factory = ReadEDID(av);
    if (!factory) { CFRelease(av); fprintf(stderr, "vedid: EDID read failed\n"); return 1; }
    if (ar <= 0) ar = PixelAspect(d);                          // default: match pixels
    NSData *patched = PatchedEDIDForAspect(factory, ar);
    IOReturn r = IOAVServiceSetVirtualEDIDMode(av, 1, (__bridge CFDataRef)patched);
    CFRelease(av);
    if (r != kIOReturnSuccess) { fprintf(stderr, "vedid: apply failed rc=0x%x\n", r); return 1; }
    CGSize s = WaitSize(d);
    fprintf(stderr, "applied aspect %.3f; physMM now %.0fx%.0f (AR %.3f)\n", ar, s.width, s.height, s.height?s.width/s.height:0);
    return 0;
}

static int cmd_reset(CGDirectDisplayID d) {
    IOAVServiceRef av = CreateAVService(d);
    if (!av) { fprintf(stderr, "vedid: no AV service for display %u\n", d); return 1; }
    IOReturn r = IOAVServiceSetVirtualEDIDMode(av, 0, NULL);
    CFRelease(av);
    if (r != kIOReturnSuccess) { fprintf(stderr, "vedid: reset failed rc=0x%x\n", r); return 1; }
    fprintf(stderr, "reset to factory EDID\n");
    return 0;
}

static char gExe[PATH_MAX];   // absolute path of this binary (for LaunchAgent program path)

// ---- watch: persist the override across sleep/replug (override is RAM-only) ----
static uint32_t gVendor, gProduct; static double gAspect; static NSData *gEDIDFile;
static CFRunLoopTimerRef gTimer;

static double TargetARFor(CGDirectDisplayID d) { return gAspect > 0 ? gAspect : PixelAspect(d); }

static void Reapply(void) {
    CGDirectDisplayID ids[16]; uint32_t n = 0; CGGetOnlineDisplayList(16, ids, &n);
    for (uint32_t i = 0; i < n; i++) {
        if (CGDisplayVendorNumber(ids[i]) != gVendor || CGDisplayModelNumber(ids[i]) != gProduct) continue;
        CGSize s = CGDisplayScreenSize(ids[i]);
        if (s.height <= 0) continue;                       // mid-reconfigure; a later event will catch it
        double ar = s.width / s.height, target = TargetARFor(ids[i]);
        if (fabs(ar - target) <= 0.05) continue;           // already correct -> skip (breaks self-trigger loop)
        if (gEDIDFile) applyData(ids[i], gEDIDFile);
        else cmd_aspect(ids[i], gAspect);
        fprintf(stderr, "[watch] reapplied to display %u (was AR %.3f, target %.3f)\n", ids[i], ar, target);
    }
}
static void TimerCB(CFRunLoopTimerRef t, void *i) { Reapply(); }
static void ReconfigCB(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *ctx) {
    // A virtual-EDID drop shows up as a reconnect (Add), a mode change (SetMode), or a
    // desktop-shape change. React to all three; the anti-loop guard in Reapply() makes
    // the apply-induced reconfigure a no-op so we don't thrash.
    CGDisplayChangeSummaryFlags care = kCGDisplayAddFlag | kCGDisplaySetModeFlag | kCGDisplayDesktopShapeChangedFlag;
    if (!(flags & care)) return;
    if (gTimer) { CFRunLoopTimerInvalidate(gTimer); CFRelease(gTimer); gTimer = NULL; }
    // debounce + post-connect settle delay (framebuffer not ready immediately)
    gTimer = CFRunLoopTimerCreate(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent()+1.5, 0,0,0, TimerCB, NULL);
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), gTimer, kCFRunLoopCommonModes);
}

static int cmd_watch(NSString *sel, double ar, NSString *edidFile) {
    CGDirectDisplayID d = ResolveDisplay(sel);
    if (!d) { fprintf(stderr, "vedid: display not found: %s\n", sel.UTF8String); return 1; }
    gVendor = CGDisplayVendorNumber(d); gProduct = CGDisplayModelNumber(d); gAspect = ar;
    if (edidFile) gEDIDFile = [NSData dataWithContentsOfFile:edidFile];
    Reapply();                                                  // apply now
    CGDisplayRegisterReconfigurationCallback(ReconfigCB, NULL);
    fprintf(stderr, "[watch] watching %04x:%04x — reapply on reconnect/wake\n", gVendor, gProduct);
    CFRunLoopRun();
    return 0;
}

static int cmd_install_agent(NSString *sel, double ar, const char *exePath) {
    NSString *label = @"dev.arlint.vedid";
    NSString *home = NSHomeDirectory();
    NSString *plistPath = [NSString stringWithFormat:@"%@/Library/LaunchAgents/%@.plist", home, label];
    NSMutableArray *args = [@[ [NSString stringWithUTF8String:exePath], @"watch", @"--display", sel ] mutableCopy];
    if (ar > 0) { [args addObject:@"--ratio"]; [args addObject:[NSString stringWithFormat:@"%g", ar]]; }
    NSDictionary *plist = @{
        @"Label": label,
        @"ProgramArguments": args,
        @"RunAtLoad": @YES,
        @"KeepAlive": @YES,
        @"LimitLoadToSessionType": @"Aqua",
        @"ProcessType": @"Interactive",
    };
    [[NSFileManager defaultManager] createDirectoryAtPath:[plistPath stringByDeletingLastPathComponent]
        withIntermediateDirectories:YES attributes:nil error:nil];
    if (![plist writeToFile:plistPath atomically:YES]) { fprintf(stderr, "vedid: cannot write %s\n", plistPath.UTF8String); return 1; }
    fprintf(stderr, "wrote %s\n", plistPath.UTF8String);
    NSString *gui = [NSString stringWithFormat:@"gui/%u", getuid()];
    system([[NSString stringWithFormat:@"launchctl bootout %@/%@ 2>/dev/null; launchctl bootstrap %@ '%@' && launchctl kickstart -k %@/%@",
             gui, label, gui, plistPath, gui, label] UTF8String]);
    fprintf(stderr, "loaded LaunchAgent %s (re-applies on login/reconnect)\n", label.UTF8String);
    return 0;
}

static int cmd_uninstall_agent(void) {
    NSString *label = @"dev.arlint.vedid";
    NSString *plistPath = [NSString stringWithFormat:@"%@/Library/LaunchAgents/%@.plist", NSHomeDirectory(), label];
    system([[NSString stringWithFormat:@"launchctl bootout gui/%u/%@ 2>/dev/null", getuid(), label] UTF8String]);
    [[NSFileManager defaultManager] removeItemAtPath:plistPath error:nil];
    fprintf(stderr, "removed LaunchAgent %s\n", label.UTF8String);
    return 0;
}

#pragma mark - menu bar app

static NSString *VP(CGDirectDisplayID d) {
    return [NSString stringWithFormat:@"%04x:%04x", CGDisplayVendorNumber(d), CGDisplayModelNumber(d)];
}

@interface VMController : NSObject <NSMenuDelegate>
@property(strong) NSStatusItem *item;
@property(strong) NSUserDefaults *def;
@property(strong) NSMutableSet<NSString *> *managed;   // vendor:product the menu keeps fixed
- (void)reapplyAll;
@end

static VMController *gCtrl;

static void MenuReconfigCB(CGDirectDisplayID d, CGDisplayChangeSummaryFlags f, void *c) {
    CGDisplayChangeSummaryFlags care = kCGDisplayAddFlag | kCGDisplaySetModeFlag | kCGDisplayDesktopShapeChangedFlag;
    if (!(f & care) || !gCtrl) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:gCtrl selector:@selector(reapplyAll) object:nil];
    [gCtrl performSelector:@selector(reapplyAll) withObject:nil afterDelay:1.5];   // debounce + settle
}

@implementation VMController
- (instancetype)init {
    if ((self = [super init])) {
        _def = [[NSUserDefaults alloc] initWithSuiteName:@"dev.arlint.vedid"];
        _managed = [NSMutableSet setWithArray:([_def arrayForKey:@"managed"] ?: @[])];
    }
    return self;
}
- (void)save { [_def setObject:_managed.allObjects forKey:@"managed"]; }

- (NSString *)loginPlist { return [NSString stringWithFormat:@"%@/Library/LaunchAgents/dev.arlint.vedid.menu.plist", NSHomeDirectory()]; }
- (BOOL)loginInstalled { return [[NSFileManager defaultManager] fileExistsAtPath:[self loginPlist]]; }
- (void)toggleLogin:(id)s {
    NSString *p = [self loginPlist];
    if ([self loginInstalled]) {
        system([[NSString stringWithFormat:@"launchctl bootout gui/%u/dev.arlint.vedid.menu 2>/dev/null", getuid()] UTF8String]);
        [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
    } else {
        NSDictionary *pl = @{ @"Label": @"dev.arlint.vedid.menu",
            @"ProgramArguments": @[ [NSString stringWithUTF8String:gExe], @"menu" ],
            @"RunAtLoad": @YES, @"KeepAlive": @YES, @"LimitLoadToSessionType": @"Aqua" };
        [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:nil];
        [pl writeToFile:p atomically:YES];   // takes effect next login (this instance already runs)
    }
}

- (void)reapplyAll {
    CGDirectDisplayID ids[16]; uint32_t n = 0; CGGetOnlineDisplayList(16, ids, &n);
    for (uint32_t i = 0; i < n; i++) {
        if (CGDisplayIsBuiltin(ids[i]) || ![_managed containsObject:VP(ids[i])]) continue;
        CGSize s = CGDisplayScreenSize(ids[i]); if (s.height <= 0) continue;
        double ar = s.width / s.height, target = PixelAspect(ids[i]);
        if (fabs(ar - target) <= 0.05) continue;            // already correct -> skip
        cmd_aspect(ids[i], 0);
    }
}

- (void)setup {
    _item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *img = nil;
    if (@available(macOS 11.0, *))
        img = [NSImage imageWithSystemSymbolName:@"rectangle.on.rectangle.angled" accessibilityDescription:@"vedid"];
    if (img) { img.template = YES; _item.button.image = img; } else _item.button.title = @"▣";
    NSMenu *m = [[NSMenu alloc] init]; m.delegate = self; _item.menu = m;
    CGDisplayRegisterReconfigurationCallback(MenuReconfigCB, NULL);
    [self reapplyAll];
}

- (void)menuNeedsUpdate:(NSMenu *)m {
    [m removeAllItems];
    NSMenuItem *hdr = [m addItemWithTitle:@"vedid — virtual EDID" action:nil keyEquivalent:@""]; hdr.enabled = NO;
    [m addItem:[NSMenuItem separatorItem]];
    CGDirectDisplayID ids[16]; uint32_t n = 0; CGGetOnlineDisplayList(16, ids, &n); int ext = 0;
    for (uint32_t i = 0; i < n; i++) {
        if (CGDisplayIsBuiltin(ids[i])) continue;
        ext++;
        CGSize s = CGDisplayScreenSize(ids[i]);
        double phAR = s.height ? s.width/s.height : 0, pxAR = PixelAspect(ids[i]);
        BOOL ok = fabs(phAR - pxAR) <= 0.05;
        NSString *t = [NSString stringWithFormat:@"%@  —  %@", DisplayName(ids[i]), ok ? @"aspect ok" : @"MISMATCH (squished)"];
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:t action:@selector(toggleDisplay:) keyEquivalent:@""];
        it.target = self; it.tag = (NSInteger)ids[i];
        it.state = [_managed containsObject:VP(ids[i])] ? NSControlStateValueOn : NSControlStateValueOff;
        [m addItem:it];
    }
    if (ext == 0) { NSMenuItem *no = [m addItemWithTitle:@"No external display" action:nil keyEquivalent:@""]; no.enabled = NO; }
    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem *login = [[NSMenuItem alloc] initWithTitle:@"Start at login" action:@selector(toggleLogin:) keyEquivalent:@""];
    login.target = self; login.state = [self loginInstalled] ? NSControlStateValueOn : NSControlStateValueOff;
    [m addItem:login];
    NSMenuItem *q = [[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(quit:) keyEquivalent:@"q"]; q.target = self;
    [m addItem:q];
}

- (void)toggleDisplay:(NSMenuItem *)s {
    CGDirectDisplayID d = (CGDirectDisplayID)s.tag; NSString *k = VP(d);
    if ([_managed containsObject:k]) { [_managed removeObject:k]; cmd_reset(d); }
    else { [_managed addObject:k]; cmd_aspect(d, 0); }
    [self save];
}
- (void)quit:(id)s { [NSApp terminate:nil]; }
@end

static int cmd_menu(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];   // menu-bar only, no Dock icon
        gCtrl = [[VMController alloc] init];
        [gCtrl setup];
        [NSApp run];
    }
    return 0;
}

static void usage(void) {
    fprintf(stderr,
"vedid — virtual EDID override for Apple Silicon (non-destructive, RAM-only)\n\n"
"USAGE:\n"
"  vedid list\n"
"  vedid menu                                     menu-bar app: per-display fix/reset, start-at-login\n"
"  vedid aspect  [--display SEL] [--ratio W:H]   patch reported physical aspect (default: match pixels)\n"
"  vedid apply   [--display SEL] --edid FILE      apply a raw EDID file (128/256 bytes)\n"
"  vedid dump    [--display SEL] [--out FILE]      print/save current EDID (base64 to stdout)\n"
"  vedid reset   [--display SEL]                   restore factory EDID\n"
"  vedid watch   [--display SEL] [--ratio W:H] [--edid FILE]   daemon: re-apply on reconnect/wake\n"
"  vedid install-agent [--display SEL] [--ratio W:H]           persist via LaunchAgent\n"
"  vedid uninstall-agent\n\n"
"SEL: displayID | VENDOR:PRODUCT (hex) | substring of name | 'external' (default)\n\n"
"EXAMPLE (fix a 32:9 panel reporting wrong size to a 16:9 PBP pane):\n"
"  vedid aspect --ratio 16:9        # or just: vedid aspect  (auto-matches pixel aspect)\n"
"  vedid install-agent --ratio 16:9 # make it survive sleep/replug/login\n");
}

static NSString *opt(NSArray *a, NSString *flag) {
    NSUInteger i = [a indexOfObject:flag];
    return (i != NSNotFound && i+1 < a.count) ? a[i+1] : nil;
}
static double parseRatio(NSString *s) {
    if (!s) return 0;
    NSArray *p = [s componentsSeparatedByString:@":"];
    if (p.count == 2) { double h = [p[1] doubleValue]; return h ? [p[0] doubleValue]/h : 0; }
    return [s doubleValue];                                    // also accept a bare decimal
}

int main(int argc, char **argv) {
    int translated = 0; size_t sz = sizeof(translated);
    if (sysctlbyname("sysctl.proc_translated", &translated, &sz, NULL, 0) == 0 && translated == 1) {
        fprintf(stderr, "vedid: must run native arm64, not under Rosetta.\n"); return 2;
    }
    if (!realpath(argv[0], gExe)) strncpy(gExe, argv[0], sizeof(gExe)-1);
    @autoreleasepool {
        NSMutableArray *a = [NSMutableArray array];
        for (int i = 1; i < argc; i++) [a addObject:[NSString stringWithUTF8String:argv[i]]];
        if (a.count == 0) { usage(); return 1; }
        NSString *cmd = a[0];
        NSString *sel = opt(a, @"--display");
        double ar = parseRatio(opt(a, @"--ratio"));

        if ([cmd isEqualToString:@"list"])  return cmd_list();
        if ([cmd isEqualToString:@"menu"])  return cmd_menu();
        if ([cmd isEqualToString:@"watch"]) return cmd_watch(sel, ar, opt(a, @"--edid"));
        if ([cmd isEqualToString:@"install-agent"]) {
            char real[PATH_MAX]; realpath(argv[0], real);
            return cmd_install_agent(sel ?: @"external", ar, real);
        }
        if ([cmd isEqualToString:@"uninstall-agent"]) return cmd_uninstall_agent();

        CGDirectDisplayID d = ResolveDisplay(sel);
        if (!d) { fprintf(stderr, "vedid: display not found (sel=%s)\n", sel ? sel.UTF8String : "external"); return 1; }
        if ([cmd isEqualToString:@"dump"])   return cmd_dump(d, opt(a, @"--out"));
        if ([cmd isEqualToString:@"apply"])  { NSString *f = opt(a,@"--edid"); if(!f){usage();return 1;} return cmd_apply(d, f); }
        if ([cmd isEqualToString:@"aspect"]) return cmd_aspect(d, ar);
        if ([cmd isEqualToString:@"reset"])  return cmd_reset(d);
        usage(); return 1;
    }
}
