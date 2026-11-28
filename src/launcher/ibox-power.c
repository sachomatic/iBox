// ibox-power: looks at and drives the iPhone's charger through IOKit (iOS 6, root).
//
//   ibox-power dump [word]              registry entries whose class/name contains a
//                                       charger/battery/PMU word, with their properties
//   ibox-power set <class> <key> <int>  IORegistryEntrySetCFProperty on that service
//   ibox-power status                   battery level / charging state
//
// The iOS SDK has no IOKit headers, so the few calls are declared here.
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <sys/stat.h>
#include <fcntl.h>

typedef mach_port_t io_object_t;
typedef io_object_t io_registry_entry_t, io_iterator_t, io_service_t;
typedef char io_name_t[128];
extern const mach_port_t kIOMasterPortDefault;
kern_return_t IORegistryCreateIterator(mach_port_t, const char *plane, uint32_t options, io_iterator_t *);
io_object_t IOIteratorNext(io_iterator_t);
kern_return_t IOObjectRelease(io_object_t);
kern_return_t IOObjectGetClass(io_object_t, io_name_t);
kern_return_t IORegistryEntryGetName(io_registry_entry_t, io_name_t);
kern_return_t IORegistryEntryCreateCFProperties(io_registry_entry_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t);
kern_return_t IORegistryEntrySetCFProperty(io_registry_entry_t, CFStringRef, CFTypeRef);
CFMutableDictionaryRef IOServiceMatching(const char *);
io_service_t IOServiceGetMatchingService(mach_port_t, CFDictionaryRef);

static const char *kWords[] = {"charg", "batter", "pmu", "power", "gasgauge", "smc", NULL};

static int interesting(const char *s, const char *word) {
    if (word) return strcasestr(s, word) != NULL;
    for (int i = 0; kWords[i]; i++) if (strcasestr(s, kWords[i])) return 1;
    return 0;
}

static void printProps(io_registry_entry_t e) {
    CFMutableDictionaryRef props = NULL;
    if (IORegistryEntryCreateCFProperties(e, &props, kCFAllocatorDefault, 0) != KERN_SUCCESS || !props) return;
    CFIndex n = CFDictionaryGetCount(props);
    const void **keys = malloc(sizeof(void *) * n), **vals = malloc(sizeof(void *) * n);
    CFDictionaryGetKeysAndValues(props, keys, vals);
    for (CFIndex i = 0; i < n; i++) {
        char k[256] = "", v[512] = "";
        CFStringGetCString(keys[i], k, sizeof k, kCFStringEncodingUTF8);
        CFStringRef d = CFCopyDescription(vals[i]);
        CFStringGetCString(d, v, sizeof v, kCFStringEncodingUTF8);
        CFRelease(d);
        for (char *p = v; *p; p++) if (*p == '\n') *p = ' ';
        printf("    %s = %s\n", k, v);
    }
    free(keys);
    free(vals);
    CFRelease(props);
}

static int dump(const char *word) {
    io_iterator_t it;
    if (IORegistryCreateIterator(kIOMasterPortDefault, "IOService", 1 /* recursive */, &it) != KERN_SUCCESS) return 1;
    io_object_t e;
    while ((e = IOIteratorNext(it))) {
        io_name_t cls = "", name = "";
        IOObjectGetClass(e, cls);
        IORegistryEntryGetName(e, name);
        if (interesting(cls, word) || interesting(name, word)) {
            printf("%s (%s)\n", cls, name);
            printProps(e);
        }
        IOObjectRelease(e);
    }
    IOObjectRelease(it);
    return 0;
}

static int set(const char *cls, const char *key, long value) {
    io_service_t s = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching(cls));
    if (!s) { fprintf(stderr, "no %s\n", cls); return 1; }
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFNumberRef v = CFNumberCreate(NULL, kCFNumberLongType, &value);
    kern_return_t kr = IORegistryEntrySetCFProperty(s, k, v);
    printf("set %s.%s = %ld -> 0x%x\n", cls, key, value, kr);
    IOObjectRelease(s);
    return kr == KERN_SUCCESS ? 0 : 2;
}

// powerd assertions: "ChargeInhibit" (stop charging, keep running on the adapter) and
// "DisableInflow" (take no power at all). Held as long as this process lives.
typedef uint32_t IOPMAssertionID;
int IOPMAssertionCreateWithName(CFStringRef type, uint32_t level, CFStringRef name, IOPMAssertionID *out);
int IOPMAssertionRelease(IOPMAssertionID);

static void status(void) {
    io_service_t s = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("IOPMPowerSource"));
    if (!s) s = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AppleD1815PMUPowerSource"));
    CFMutableDictionaryRef p = NULL;
    if (s && IORegistryEntryCreateCFProperties(s, &p, kCFAllocatorDefault, 0) == KERN_SUCCESS && p) {
        int cur = 0, max = 0, amp = 0;
        CFNumberRef n;
        if ((n = CFDictionaryGetValue(p, CFSTR("CurrentCapacity")))) CFNumberGetValue(n, kCFNumberIntType, &cur);
        if ((n = CFDictionaryGetValue(p, CFSTR("MaxCapacity")))) CFNumberGetValue(n, kCFNumberIntType, &max);
        if ((n = CFDictionaryGetValue(p, CFSTR("InstantAmperage")))) CFNumberGetValue(n, kCFNumberIntType, &amp);
        CFBooleanRef charging = CFDictionaryGetValue(p, CFSTR("IsCharging")), ext = CFDictionaryGetValue(p, CFSTR("ExternalConnected"));
        printf("level=%d%% (%d/%d mAh) charging=%d external=%d current=%d mA\n", max ? cur * 100 / max : -1, cur, max,
               charging == kCFBooleanTrue, ext == kCFBooleanTrue, amp);
        CFRelease(p);
    }
    if (s) IOObjectRelease(s);
    fflush(stdout);
}

// Battery care (LaunchDaemon com.ibox.charge, root): holds a ChargeInhibit assertion
// once the battery reaches the upper limit and releases it at the lower one, so a
// phone that lives on its charger sits around the upper limit instead of 100%.
// Limits come from iBox's setting "chargeLimit" ("80-50", "off"); state goes to
// /tmp/ibox-charge for iBox to show.
static int readBattery(int *level, int *external) {
    io_service_t s = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AppleD1815PMUPowerSource"));
    if (!s) s = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("IOPMPowerSource"));
    CFMutableDictionaryRef p = NULL;
    int ok = 0;
    if (s && IORegistryEntryCreateCFProperties(s, &p, kCFAllocatorDefault, 0) == KERN_SUCCESS && p) {
        int cur = 0, max = 0;
        CFNumberRef n;
        if ((n = CFDictionaryGetValue(p, CFSTR("CurrentCapacity")))) CFNumberGetValue(n, kCFNumberIntType, &cur);
        if ((n = CFDictionaryGetValue(p, CFSTR("MaxCapacity")))) CFNumberGetValue(n, kCFNumberIntType, &max);
        *external = CFDictionaryGetValue(p, CFSTR("ExternalConnected")) == kCFBooleanTrue;
        if (max > 0) { *level = cur * 100 / max; ok = 1; }
        CFRelease(p);
    }
    if (s) IOObjectRelease(s);
    return ok;
}

static void readLimits(int *hi, int *lo) {
    *hi = 80; *lo = 50;
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL, CFSTR("/var/mobile/Library/Preferences/com.ibox.tv.plist"), kCFURLPOSIXPathStyle, false);
    CFReadStreamRef st = CFReadStreamCreateWithFile(NULL, url);
    CFRelease(url);
    if (!st || !CFReadStreamOpen(st)) { if (st) CFRelease(st); return; }
    CFPropertyListRef plist = CFPropertyListCreateWithStream(NULL, st, 0, kCFPropertyListImmutable, NULL, NULL);
    CFReadStreamClose(st);
    CFRelease(st);
    if (!plist) return;
    CFDictionaryRef settings = CFGetTypeID(plist) == CFDictionaryGetTypeID() ? CFDictionaryGetValue(plist, CFSTR("ibox.settings")) : NULL;
    CFStringRef v = settings && CFGetTypeID(settings) == CFDictionaryGetTypeID() ? CFDictionaryGetValue(settings, CFSTR("chargeLimit")) : NULL;
    char buf[32] = "";
    if (v && CFGetTypeID(v) == CFStringGetTypeID()) CFStringGetCString(v, buf, sizeof buf, kCFStringEncodingUTF8);
    CFRelease(plist);
    if (!strcasecmp(buf, "off")) { *hi = *lo = 0; return; }
    int h = 0, l = 0;
    if (sscanf(buf, "%d-%d", &h, &l) == 2 && h > l && h <= 100 && l >= 10) { *hi = h; *lo = l; }
}

static void take(IOPMAssertionID *id, CFStringRef type) {
    if (!*id && IOPMAssertionCreateWithName(type, 255, CFSTR("iBox battery care"), id) != 0) *id = 0;
}

static void drop(IOPMAssertionID *id) {
    if (*id) { IOPMAssertionRelease(*id); *id = 0; }
}

// Above the limit (on the charger): run from the battery ("DisableInflow") down to it.
// At the limit: stop charging but run from the charger ("ChargeInhibit"), so the battery
// stays put. At the lower limit (after time unplugged): charge again.
static int limitLoop(void) {
    IOPMAssertionID inhibit = 0, inflow = 0;
    for (;;) {
        int hi, lo, level = -1, external = 0;
        readLimits(&hi, &lo);
        int known = readBattery(&level, &external);
        if (!hi || !known) {
            drop(&inflow);                      // never keep draining blind
            if (!hi) drop(&inhibit);
        } else if (!external) {
            drop(&inflow);                      // nothing to hold back; keep the paused/charging decision
        } else if (level > hi + 2) {
            take(&inhibit, CFSTR("ChargeInhibit"));
            take(&inflow, CFSTR("DisableInflow"));
        } else if (level >= hi) {
            take(&inhibit, CFSTR("ChargeInhibit"));
            drop(&inflow);
        } else if (level <= lo) {
            drop(&inflow);
            drop(&inhibit);
        } else {
            drop(&inflow);                      // between the limits: keep whatever it was doing
        }
        // /tmp is world-writable: create the temporary file fresh, without following links.
        unlink("/tmp/ibox-charge.tmp");
        int fd = open("/tmp/ibox-charge.tmp", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644);
        FILE *f = fd >= 0 ? fdopen(fd, "w") : NULL;
        if (f) {
            fprintf(f, "paused=%d draining=%d level=%d high=%d low=%d external=%d\n", inhibit != 0, inflow != 0, level, hi, lo, external);
            fchmod(fd, 0644);
            fclose(f);
            rename("/tmp/ibox-charge.tmp", "/tmp/ibox-charge");
        }
        sleep(30);
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2 && !strcmp(argv[1], "status")) { status(); return 0; }
    if (argc >= 2 && !strcmp(argv[1], "limit")) return limitLoop();
    if (argc >= 4 && !strcmp(argv[1], "assert")) {  // ibox-power assert <ChargeInhibit|DisableInflow> <seconds>
        IOPMAssertionID a = 0;
        CFStringRef type = CFStringCreateWithCString(NULL, argv[2], kCFStringEncodingUTF8);
        int r = IOPMAssertionCreateWithName(type, 255, CFSTR("iBox battery care"), &a);
        printf("assertion %s -> 0x%x (id %u)\n", argv[2], r, a);
        status();
        for (int i = 0, n = atoi(argv[3]); i < n; i += 5) { sleep(5); status(); }
        if (r == 0) IOPMAssertionRelease(a);
        return r == 0 ? 0 : 2;
    }
    if (argc >= 2 && !strcmp(argv[1], "dump")) return dump(argc >= 3 ? argv[2] : NULL);
    if (argc >= 5 && !strcmp(argv[1], "set")) return set(argv[2], argv[3], strtol(argv[4], NULL, 0));
    fprintf(stderr, "usage: ibox-power dump [word] | set <class> <key> <int>\n");
    return 1;
}
