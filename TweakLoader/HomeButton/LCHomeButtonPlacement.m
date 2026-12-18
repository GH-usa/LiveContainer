#import "LCHomeButtonPlacement.h"
#import "LCHomeButtonView.h"
#import "../../LiveContainer/utils.h"

// Where the place is saved: the app group's defaults, the one
// store the host and every guest process share (2.0.0.9). The
// host's standard defaults were a different copy per container,
// so the desktop, SideStore and other apps each rested the
// button somewhere else. The standard copy stays as the
// downgrade fallback and the migration source.
static NSString * const LCHomeButtonPlacementKey = @"ZCHomeButtonPlacement";
// How far the resting area stops short of the screen's bottom,
// published by the host from its dock geometry so guests compute
// the identical area.
static NSString * const LCHomeButtonBottomClearanceKey = @"ZCHomeButtonBottomClearance";
// How many times closer to the top or bottom than to a side a point must be
// for the button to rest against the top or bottom.
static const CGFloat LCHomeButtonSidePreference = 3;
// The first place on an iPhone: how far down the right edge the button rests.
static const CGFloat LCHomeButtonFirstFraction = 0.62;

@implementation LCHomeButtonPlacement

- (instancetype)initWithEdge:(LCHomeButtonEdge)edge fraction:(CGFloat)fraction {
    self = [super init];
    if (self) {
        _edge = edge;
        _fraction = isfinite(fraction) ? MIN(MAX(fraction, 0), 1) : 0.5;
    }
    return self;
}

+ (instancetype)savedPlacement {
    NSDictionary *saved = [NSUserDefaults.lcSharedDefaults dictionaryForKey:LCHomeButtonPlacementKey];
    if (!saved) {
        saved = [NSUserDefaults.lcUserDefaults dictionaryForKey:LCHomeButtonPlacementKey];
        if (saved) {
            [NSUserDefaults.lcSharedDefaults setObject:saved forKey:LCHomeButtonPlacementKey];
        }
    }
    NSNumber *edge = saved[@"edge"];
    NSNumber *fraction = saved[@"fraction"];
    if ([edge isKindOfClass:NSNumber.class] && [fraction isKindOfClass:NSNumber.class] &&
        edge.integerValue >= LCHomeButtonEdgeLeft && edge.integerValue <= LCHomeButtonEdgeBottom) {
        return [[self alloc] initWithEdge:edge.integerValue fraction:fraction.doubleValue];
    }
    return nil;
}

// The bottom clearance the host published, or the safe-area
// fallback when the host hasn't run yet.
+ (CGFloat)bottomClearanceWithSafeBottom:(CGFloat)safeBottom {
    NSNumber *clearance = [NSUserDefaults.lcSharedDefaults objectForKey:LCHomeButtonBottomClearanceKey];
    if ([clearance isKindOfClass:NSNumber.class] && clearance.doubleValue > 0) {
        return clearance.doubleValue;
    }
    return safeBottom + LCHomeButtonView.diameter / 2 + 6;
}

+ (instancetype)firstPlacementForInterfaceOrientation:(UIInterfaceOrientation)orientation {
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        return [[self alloc] initWithEdge:LCHomeButtonEdgeRight fraction:LCHomeButtonFirstFraction];
    }
    // In landscape left, as UIKit names it, the iPad's Home button is on the
    // left of the screen.
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            return [[self alloc] initWithEdge:LCHomeButtonEdgeLeft fraction:0.5];
        case UIInterfaceOrientationLandscapeRight:
            return [[self alloc] initWithEdge:LCHomeButtonEdgeRight fraction:0.5];
        case UIInterfaceOrientationPortraitUpsideDown:
            return [[self alloc] initWithEdge:LCHomeButtonEdgeTop fraction:0.5];
        default:
            return [[self alloc] initWithEdge:LCHomeButtonEdgeBottom fraction:0.5];
    }
}

+ (instancetype)placementNearestToPoint:(CGPoint)point inArea:(CGRect)area {
    CGFloat x = MIN(MAX(point.x, CGRectGetMinX(area)), CGRectGetMaxX(area));
    CGFloat y = MIN(MAX(point.y, CGRectGetMinY(area)), CGRectGetMaxY(area));
    CGFloat alongSide = CGRectGetHeight(area) > 0 ? (y - CGRectGetMinY(area)) / CGRectGetHeight(area) : 0.5;
    CGFloat alongTop = CGRectGetWidth(area) > 0 ? (x - CGRectGetMinX(area)) / CGRectGetWidth(area) : 0.5;

    CGFloat toLeft = x - CGRectGetMinX(area);
    CGFloat toRight = CGRectGetMaxX(area) - x;
    CGFloat toTop = (y - CGRectGetMinY(area)) * LCHomeButtonSidePreference;
    CGFloat toBottom = (CGRectGetMaxY(area) - y) * LCHomeButtonSidePreference;
    CGFloat nearest = MIN(MIN(toLeft, toRight), MIN(toTop, toBottom));

    if (nearest == toLeft) {
        return [[self alloc] initWithEdge:LCHomeButtonEdgeLeft fraction:alongSide];
    } else if (nearest == toRight) {
        return [[self alloc] initWithEdge:LCHomeButtonEdgeRight fraction:alongSide];
    } else if (nearest == toTop) {
        return [[self alloc] initWithEdge:LCHomeButtonEdgeTop fraction:alongTop];
    }
    return [[self alloc] initWithEdge:LCHomeButtonEdgeBottom fraction:alongTop];
}

- (CGPoint)centerInArea:(CGRect)area {
    CGFloat x = CGRectGetMinX(area) + CGRectGetWidth(area) * self.fraction;
    CGFloat y = CGRectGetMinY(area) + CGRectGetHeight(area) * self.fraction;
    switch (self.edge) {
        case LCHomeButtonEdgeLeft:
            return CGPointMake(CGRectGetMinX(area), y);
        case LCHomeButtonEdgeTop:
            return CGPointMake(x, CGRectGetMinY(area));
        case LCHomeButtonEdgeBottom:
            return CGPointMake(x, CGRectGetMaxY(area));
        case LCHomeButtonEdgeRight:
        default:
            return CGPointMake(CGRectGetMaxX(area), y);
    }
}

- (void)save {
    NSDictionary *placement = @{@"edge": @(self.edge), @"fraction": @(self.fraction)};
    [NSUserDefaults.lcSharedDefaults setObject:placement forKey:LCHomeButtonPlacementKey];
    // The standard copy stays as the downgrade fallback.
    [NSUserDefaults.lcUserDefaults setObject:placement forKey:LCHomeButtonPlacementKey];
}

@end
