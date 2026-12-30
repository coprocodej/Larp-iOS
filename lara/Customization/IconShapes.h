#import "IconShapeArtwork.h"

static uint64_t ish_key(RemoteCall *proc) { return remote_sel(proc, "com.lumid.larp.iconShapes.v1"); }

static BOOL ish_restore(IGDiagnosticBridge *bridge, uint64_t app) {
    uint64_t state = RemoteArbCall(bridge.proc, objc_getAssociatedObject, app, ish_key(bridge.proc));
    if (!state) return YES;
    uint64_t entries = ig_diag_value(bridge, state, "entries");
    uint64_t count = [bridge send:entries selector:"count" a:0 b:0 c:0];
    if (count > 2048) return NO;
    for (uint64_t index = 0; index < count && !bridge.failed; index++) {
        uint64_t entry = [bridge send:entries selector:"objectAtIndex:" a:index b:0 c:0];
        uint64_t layer = ig_diag_value(bridge, entry, "layer");
        uint64_t owned = ig_diag_value(bridge, entry, "mask");
        uint64_t current = [bridge readOnMain:layer selector:"mask" argument:0];
        // Preserve any mask another customization installed afterwards.
        if (current == owned) [bridge readOnMain:layer selector:"setMask:" argument:ig_diag_value(bridge, entry, "original")];
    }
    if (bridge.failed) return NO;
    RemoteArbCall(bridge.proc, objc_setAssociatedObject, app, ish_key(bridge.proc), 0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

NSString *lara_icon_shapes(RemoteCall *proc, bool enabled, int shape) {
    if (!proc) return @"Icon shapes: RemoteCall is not ready.";
    if (enabled && (shape < 0 || shape > 3)) return @"Icon shapes: unsupported shape.";
    IGDiagnosticBridge *bridge = [IGDiagnosticBridge new];
    bridge.proc = proc;
    bridge.selectors = [NSMutableDictionary dictionary];
    uint64_t pool = ig_msg(proc, ig_msg(proc, remote_getClass(proc, "NSAutoreleasePool"), "alloc", 0, 0), "init", 0, 0);
    bridge.operations = ig_msg(proc, ig_msg(proc, remote_getClass(proc, "NSMutableArray"), "alloc", 0, 0), "init", 0, 0);
    uint64_t app = 0;
    BOOL installing = NO;
    @try {
        app = [bridge readOnMain:remote_getClass(proc, "UIApplication") selector:"sharedApplication" argument:0];
        if (!app || !ish_restore(bridge, app)) return @"Icon shapes: could not restore the previous session.";
        if (!enabled) return @"Original icon shapes restored.";
        uint64_t iconViewClass = remote_getClass(proc, "SBIconView");
        if (!iconViewClass) return @"Icon shapes: native icon views are unavailable.";
        uint64_t rootLocation = ig_string(proc, "SBIconLocationRoot");
        uint64_t widgetsLocation = ig_string(proc, "SBIconLocationRootWithWidgets");
        uint64_t dockLocation = ig_string(proc, "SBIconLocationDock");
        CGImageRef artwork = LarpCreateIconShapeMask(shape, 256);
        if (!artwork) return @"Icon shapes: mask drawing failed.";
        uint64_t image = fc_png_image(bridge, artwork, nil), contents = 0;
        CGImageRelease(artwork);
        if (!image || !gr_call(bridge, image, "CGImage", @[], &contents, sizeof(contents)) || !contents) return @"Icon shapes: mask image loading failed.";
        uint64_t state = ig_msg(proc, remote_getClass(proc, "NSMutableDictionary"), "dictionary", 0, 0);
        uint64_t entries = gt_array(bridge);
        ig_put(proc, state, "entries", entries);
        ig_put(proc, state, "image", image);
        RemoteArbCall(proc, objc_setAssociatedObject, app, ish_key(proc), state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        installing = YES;
        uint64_t windows = [bridge readOnMain:app selector:"windows" argument:0];
        uint64_t count = [bridge send:windows selector:"count" a:0 b:0 c:0];
        uint64_t queue[16384];
        unsigned head = 0, tail = 0, applied = 0, homeApplied = 0, dockApplied = 0;
        if (count > 64) return @"Icon shapes: unexpected window count.";
        for (uint64_t index = 0; index < count; index++) queue[tail++] = [bridge send:windows selector:"objectAtIndex:" a:index b:0 c:0];
        NSMutableSet<NSNumber *> *visited = [NSMutableSet set];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:90];
        while (head < tail && !bridge.failed && deadline.timeIntervalSinceNow > 0) {
            uint64_t view = queue[head++];
            if (!view || [visited containsObject:@(view)]) continue;
            [visited addObject:@(view)];
            if ([bridge send:view selector:"isKindOfClass:" a:iconViewClass b:0 c:0]) {
                uint64_t location = [bridge readOnMain:view selector:"location" argument:0];
                BOOL isDock = location && [bridge send:location selector:"isEqualToString:" a:dockLocation b:0 c:0];
                BOOL isHome = location && ([bridge send:location selector:"isEqualToString:" a:rootLocation b:0 c:0] ||
                                           [bridge send:location selector:"isEqualToString:" a:widgetsLocation b:0 c:0]);
                if (!isHome && !isDock) goto next_icon_view;
                uint64_t imageContainer = [bridge readOnMain:view selector:"imageContainerView" argument:0];
                if (!imageContainer) goto next_icon_view;
                CGRect bounds = CGRectZero;
                if (!gr_call(bridge, imageContainer, "bounds", @[], &bounds, sizeof(bounds))) return @"Icon shapes: icon geometry unavailable.";
                if (isfinite(bounds.size.width) && isfinite(bounds.size.height) &&
                    bounds.size.width >= 8 && bounds.size.height >= 8 &&
                    bounds.size.width <= 256 && bounds.size.height <= 256) {
                    uint64_t layer = [bridge readOnMain:imageContainer selector:"layer" argument:0];
                    uint64_t mask = gr_new(bridge, "CALayer", "init", @[]);
                    if (!layer || !mask || !gr_call(bridge, mask, "setFrame:", @[GR_ARG(bounds)], NULL, 0)) return @"Icon shapes: could not create the mask layer.";
                    [bridge readOnMain:mask selector:"setContents:" argument:contents];
                    uint64_t entry = ig_msg(proc, remote_getClass(proc, "NSMutableDictionary"), "dictionary", 0, 0);
                    uint64_t original = [bridge readOnMain:layer selector:"mask" argument:0];
                    ig_put(proc, entry, "layer", layer);
                    ig_put(proc, entry, "mask", mask);
                    if (original) ig_put(proc, entry, "original", original);
                    [bridge send:entries selector:"addObject:" a:entry b:0 c:0];
                    [bridge readOnMain:layer selector:"setMask:" argument:mask];
                    if ([bridge readOnMain:layer selector:"mask" argument:0] != mask || bridge.failed) return @"Icon shapes: the native view rejected its mask.";
                    if (isHome) homeApplied++;
                    if (isDock) dockApplied++;
                    if (++applied >= 2048) return @"Icon shapes: icon limit reached.";
                }
            }
        next_icon_view:
            uint64_t children = [bridge readOnMain:view selector:"subviews" argument:0];
            count = [bridge send:children selector:"count" a:0 b:0 c:0];
            if (count > 1024 || tail + count > 16384) return @"Icon shapes: SpringBoard hierarchy limit reached.";
            for (uint64_t index = 0; index < count; index++) queue[tail++] = [bridge send:children selector:"objectAtIndex:" a:index b:0 c:0];
        }
        if (bridge.failed || head < tail) return @"Icon shapes: inspection timed out; original masks restored.";
        if (!applied) return @"Icon shapes: no Home Screen or Dock icon containers were ready.";
        ig_release(proc, rootLocation);
        ig_release(proc, widgetsLocation);
        ig_release(proc, dockLocation);
        installing = NO;
        NSString *name = shape == 0 ? @"Circle" : (shape == 1 ? @"Heart" : (shape == 2 ? @"Triple Drop" : @"Finansiki"));
        return [NSString stringWithFormat:@"%@ mask applied to %u Home Screen icons (%u Home, %u Dock).", name, applied, homeApplied, dockApplied];
    } @finally {
        if (installing) { bridge.failed = NO; ish_restore(bridge, app); }
        ig_msg(proc, pool, "drain", 0, 0);
        if (bridge.operations) [bridge send:bridge.operations selector:"performSelectorOnMainThread:withObject:waitUntilDone:" a:remote_sel(proc, "release") b:0 c:1];
    }
}
