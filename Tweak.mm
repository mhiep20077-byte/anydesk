#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>

// ============================================================================
// 1. LOGGING & VERSION-SPECIFIC CONFIG
// ============================================================================

static os_log_t gADHLog = nil;

#define ADHLog(fmt, ...) do { \
    if (!gADHLog) { gADHLog = os_log_create("com.n3on.anydeskhelper", "tweak"); } \
    NSString *_adhMsg = [NSString stringWithFormat:fmt, ##__VA_ARGS__]; \
    os_log(gADHLog, "%{public}@", _adhMsg); \
} while (0)

// Nếu bạn tìm thấy selector nội bộ cụ thể của phiên bản AnyDesk trên máy
// (bằng nút 🔍 Inspector trong tweak, hoặc class-dump / Frida / LLDB),
// điền tên selector vào 2 hằng số dưới đây để gọi trực tiếp ưu tiên số 1:
//   Ví dụ: @"sendMouseWheel:" nhận (CGFloat delta) hoặc @"handleScrollDelta:"
static NSString *const kADCustomScrollSelector = @""; // e.g. @"sendMouseWheel:"
static NSString *const kADCustomKeySelector    = @""; // e.g. @"sendKeyCode:modifiers:pressed:"

// Cấu hình cuộn chuột
static const CGFloat kADScrollStepPixels     = 90.0;  // Độ lớn mỗi nấc cuộn (px)
static const NSTimeInterval kADScrollTickSec = 0.085; // Chu kỳ lặp khi nhấn giữ (~12 ticks/s)

// NSUserDefaults keys
static NSString *const kPrefPosXRatio      = @"ADH_PosXRatio";
static NSString *const kPrefPosYRatio      = @"ADH_PosYRatio";
static NSString *const kPrefCollapsed      = @"ADH_Collapsed";
static NSString *const kPrefMacModifier    = @"ADH_MacModifier";
static NSString *const kPrefInvertScroll   = @"ADH_InvertScroll";
static NSString *const kPrefVerticalLayout = @"ADH_VerticalLayout";
static NSString *const kPrefKeyMode        = @"ADH_KeyMode";
static NSString *const kPrefShotMode       = @"ADH_ShotMode";

// ============================================================================
// 2. SYNTHETIC UIKIT HARDWARE KEYBOARD PROXIES (UIKey / UIPress / UIPressesEvent)
// ============================================================================

@interface ADHKeyProxy : NSObject
@property (nonatomic, copy) NSString *characters;
@property (nonatomic, copy) NSString *charactersIgnoringModifiers;
@property (nonatomic, assign) UIKeyModifierFlags modifierFlags;
@property (nonatomic, assign) UIKeyboardHIDUsage keyCode;
@end

@implementation ADHKeyProxy
- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == [UIKey class]) return YES;
    return [super isKindOfClass:aClass];
}
@end

@interface ADHPressProxy : NSObject
@property (nonatomic, assign) UIPressPhase phase;
@property (nonatomic, assign) UIPressType type;
@property (nonatomic, weak) UIWindow *window;
@property (nonatomic, weak) UIResponder *responder;
@property (nonatomic, assign) CGFloat force;
@property (nonatomic, assign) NSTimeInterval timestamp;
@property (nonatomic, strong) ADHKeyProxy *key;
@property (nonatomic, copy) NSArray<UIGestureRecognizer *> *gestureRecognizers;
@end

@implementation ADHPressProxy
- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == [UIPress class]) return YES;
    return [super isKindOfClass:aClass];
}
@end

@interface ADHPressesEventProxy : NSObject
@property (nonatomic, strong) NSSet<UIPress *> *allPresses;
@property (nonatomic, assign) NSTimeInterval timestamp;
@end

@implementation ADHPressesEventProxy
- (UIEventType)type {
    return UIEventTypePresses;
}
- (UIEventSubtype)subtype {
    return UIEventSubtypeNone;
}
- (NSSet<UIPress *> *)pressesForGestureRecognizer:(UIGestureRecognizer *)gesture {
    return self.allPresses ?: [NSSet set];
}
- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == [UIPressesEvent class] || aClass == [UIEvent class]) return YES;
    return [super isKindOfClass:aClass];
}
@end

// ============================================================================
// 3. REAL UIPanGestureRecognizer OVERRIDE + PROXY FOR ANYDESK handleScroll:
//    Cho phép truyền ĐÚNG pointer self.scrollRecognizer thật vào
//    -[RemoteDeskRenderViewController handleScroll:] để vượt qua mọi check pointer!
// ============================================================================

static BOOL gADScrollOverrideActive = NO;
static __weak UIPanGestureRecognizer *gADScrollOverrideTarget = nil;
static UIGestureRecognizerState gADScrollOverrideState = UIGestureRecognizerStatePossible;
static CGPoint gADScrollOverrideTranslation = {0, 0};
static CGPoint gADScrollOverrideVelocity = {0, 0};
static CGPoint gADScrollOverrideLocation = {0, 0};
static NSUInteger gADScrollOverrideTouches = 2;

@interface ADHScrollPanProxy : NSObject
@property (nonatomic, weak) UIPanGestureRecognizer *realGesture;
@property (nonatomic, weak) UIView *targetView;
@property (nonatomic, assign) UIGestureRecognizerState state;
@property (nonatomic, assign) CGPoint translation;
@property (nonatomic, assign) CGPoint velocity;
@property (nonatomic, assign) CGPoint anchorPoint;
@property (nonatomic, assign) NSUInteger numberOfTouches;
@end

@implementation ADHScrollPanProxy

- (UIView *)view {
    return self.targetView ?: self.realGesture.view;
}

- (CGPoint)translationInView:(UIView *)view {
    return self.translation;
}

- (void)setTranslation:(CGPoint)translation inView:(UIView *)view {
    self.translation = translation;
}

- (CGPoint)velocityInView:(UIView *)view {
    return self.velocity;
}

- (CGPoint)locationInView:(UIView *)view {
    if (view && self.targetView && view != self.targetView) {
        return [self.targetView convertPoint:self.anchorPoint toView:view];
    }
    return self.anchorPoint;
}

- (CGPoint)locationOfTouch:(NSUInteger)touchIndex inView:(UIView *)view {
    CGPoint base = [self locationInView:view];
    CGFloat offset = (touchIndex == 0) ? -22.0 : 22.0;
    return CGPointMake(base.x + offset, base.y);
}

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == [UIPanGestureRecognizer class] || aClass == [UIGestureRecognizer class]) {
        return YES;
    }
    return [super isKindOfClass:aClass];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if (self.realGesture && [self.realGesture respondsToSelector:aSelector]) {
        return self.realGesture;
    }
    return [super forwardingTargetForSelector:aSelector];
}

@end

// ============================================================================
// 4. ANYDESK RUNTIME BRIDGE (DISCOVERY + KEYBOARD + SCROLL DISPATCH)
// ============================================================================

@class ADFloatingPanelView;

static BOOL gADLastScrollHitSubmitMouse = NO;
static short gADLastSubmitMouseWheel = 0;
static BOOL gADHasRealMousePoint = NO;
static CGPoint gADLastRealMousePoint = {0, 0};
static CGPoint gADLastSubmittedScrollPoint = {0, 0};
static BOOL gADDispatchingSyntheticScroll = NO;
static int gADLearnedCtrlCode = 0;
static int gADLearnedCmdCode = 0;
static int gADLastInjectedKeyCode = 0;

@interface ADInputBridge : NSObject
@property (nonatomic, weak) UIResponder *capturedInputResponder;
@property (nonatomic, weak) UIPanGestureRecognizer *capturedScrollPan;
@property (nonatomic, weak) UIViewController *activeRemoteVC;
@property (nonatomic, weak) id capturedKeyboardHelper;
@property (nonatomic, assign) void *capturedDrawingArea;
@property (nonatomic, weak) UIPanGestureRecognizer *activeHoldGesture;
@property (nonatomic, assign) CGPoint activeHoldTranslation;
@property (nonatomic, strong) ADHScrollPanProxy *activeHoldProxy;
@property (nonatomic, assign) BOOL invertScroll;
@property (nonatomic, assign) BOOL useCommandModifier;
@property (nonatomic, assign) NSInteger screenshotMode; // 0 = PrintScreen (Win11 Snipping Tool), 1 = Win+Shift+S, 2 = Win+Shift+R
@property (nonatomic, assign) NSInteger keyDispatchMode; // 0 = KBHelper.injectKeyCode, 1 = KBHelper.processKey, 2 = remoteVC.keyEvent:

+ (instancetype)shared;
- (UIWindow *)anyDeskMainWindow;
- (UIViewController *)findRemoteDeskRenderVC;
- (id)findKeyboardHelperOnVC:(UIViewController *)remoteVC;
- (void *)findDrawingAreaOnVC:(UIViewController *)remoteVC;
- (UIView *)findRemoteCanvasView;
- (UIPanGestureRecognizer *)findAnyDeskScrollGestureOnVC:(UIViewController *)remoteVC outView:(UIView * _Nullable * _Nullable)outView;
- (UIPanGestureRecognizer *)findTwoFingerPanGestureOnCanvas:(UIView * _Nullable * _Nullable)outView;

// Keyboard shortcuts & native remote keyboard toggle
- (void)sendShortcutKeyCode:(UIKeyboardHIDUsage)keyCode
                      input:(NSString *)input
                  modifiers:(UIKeyModifierFlags)modifiers
                 completion:(void (^ _Nullable)(BOOL handled, NSString *route))completion;
- (NSInteger)toggleRemoteKeyboard; // 1 = opened, 0 = hidden, -1 = not in session

// Mouse wheel scroll (single tick & continuous hold)
- (void)sendSingleScrollUp:(BOOL)scrollUp;
- (void)beginContinuousScrollUp:(BOOL)scrollUp;
- (void)stepContinuousScrollUp:(BOOL)scrollUp;
- (void)endContinuousScroll;

// Runtime inspection dump -> os_log + clipboard
- (NSString *)dumpRuntimeHierarchy;
@end

@implementation ADInputBridge

+ (instancetype)shared {
    static ADInputBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[ADInputBridge alloc] init];
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        instance.invertScroll = [ud boolForKey:kPrefInvertScroll];
        instance.useCommandModifier = [ud boolForKey:kPrefMacModifier];
        instance.screenshotMode = ([ud objectForKey:kPrefShotMode] != nil) ? ([ud integerForKey:kPrefShotMode] % 3) : 0;
        instance.keyDispatchMode = ([ud objectForKey:kPrefKeyMode] != nil) ? ([ud integerForKey:kPrefKeyMode] % 3) : 0;
    });
    return instance;
}

#pragma mark - Window & View Discovery

- (UIWindow *)anyDeskMainWindow {
    NSMutableArray<UIWindow *> *candidates = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *win in ws.windows) {
            if (win.hidden || win.alpha <= 0.01) continue;
            if ([NSStringFromClass([win class]) containsString:@"RemoteKeyboard"]) continue;
            [candidates addObject:win];
        }
    }
    for (UIWindow *win in candidates) {
        if (win.isKeyWindow) return win;
    }
    if (candidates.firstObject) return candidates.firstObject;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return UIApplication.sharedApplication.keyWindow ?: UIApplication.sharedApplication.windows.firstObject;
#pragma clang diagnostic pop
}

- (UIViewController *)topViewControllerFrom:(UIViewController *)vc {
    if (!vc) return nil;
    if (vc.presentedViewController) {
        return [self topViewControllerFrom:vc.presentedViewController];
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        return [self topViewControllerFrom:[(UINavigationController *)vc visibleViewController]];
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        return [self topViewControllerFrom:[(UITabBarController *)vc selectedViewController]];
    }
    return vc;
}

- (UIViewController *)findRemoteDeskRenderVC {
    UIWindow *mainWin = [self anyDeskMainWindow];
    UIViewController *topVC = [self topViewControllerFrom:mainWin.rootViewController];
    Class remoteCls = NSClassFromString(@"RemoteDeskRenderViewController");
    if (topVC && remoteCls && [topVC isKindOfClass:remoteCls]) {
        self.activeRemoteVC = topVC;
        return topVC;
    }
    if (topVC && [NSStringFromClass([topVC class]) containsString:@"RemoteDeskRender"]) {
        self.activeRemoteVC = topVC;
        return topVC;
    }
    if (self.activeRemoteVC && self.activeRemoteVC.viewIfLoaded.window) {
        return self.activeRemoteVC;
    }
    return nil;
}

- (id)findKeyboardHelperOnVC:(UIViewController *)remoteVC {
    if (remoteVC) {
        SEL khSel = NSSelectorFromString(@"keyboardHelper");
        if ([remoteVC respondsToSelector:khSel]) {
            id kh = ((id (*)(id, SEL))objc_msgSend)(remoteVC, khSel);
            if (kh) {
                self.capturedKeyboardHelper = kh;
                return kh;
            }
        }
        Ivar iv = class_getInstanceVariable([remoteVC class], "_keyboardHelper");
        if (iv) {
            id val = object_getIvar(remoteVC, iv);
            if (val) {
                self.capturedKeyboardHelper = val;
                return val;
            }
        }
    }
    return self.capturedKeyboardHelper;
}

- (void *)findDrawingAreaOnVC:(UIViewController *)remoteVC {
    // Ưu tiên ĐÚNG ivar drawing_area_ thật của RemoteDeskRenderViewController!
    // (KHÔNG dùng tham số của installRenderView: vì đó là con trỏ khác offset!)
    if (remoteVC) {
        Ivar exactIvar = class_getInstanceVariable([remoteVC class], "drawing_area_");
        if (exactIvar) {
            ptrdiff_t offset = ivar_getOffset(exactIvar);
            void *ptr = *(void * const *)((const uint8_t *)(__bridge const void *)remoteVC + offset);
            if (ptr != NULL) {
                self.capturedDrawingArea = ptr;
                return ptr;
            }
        }
    }
    return self.capturedDrawingArea;
}

- (UIPanGestureRecognizer *)findAnyDeskScrollGestureOnVC:(UIViewController *)remoteVC outView:(UIView **)outView {
    if (!remoteVC) return nil;

    // 1. Quét ControlsView tìm đúng UIPanGestureRecognizer đang enabled và trỏ vào handleScroll:
    //    (Trên iPhone ưu tiên gesture min=3 hoặc gesture enabled của handleScroll:)
    NSMutableArray<UIView *> *allViews = [NSMutableArray array];
    [self collectViewsIn:remoteVC.view into:allViews];
    UIPanGestureRecognizer *threeFingerMatch = nil;
    UIPanGestureRecognizer *enabledMatch = nil;
    UIPanGestureRecognizer *anyMatch = nil;

    for (UIView *v in allViews) {
        for (UIGestureRecognizer *gr in v.gestureRecognizers) {
            if (![gr isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            NSArray<NSDictionary *> *targets = [self extractTargetsFromGesture:gr];
            for (NSDictionary *d in targets) {
                if ([d[@"action"] isEqualToString:@"handleScroll:"]) {
                    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gr;
                    if (pan.enabled && pan.minimumNumberOfTouches == 3 && !threeFingerMatch) {
                        threeFingerMatch = pan;
                    }
                    if (pan.enabled && !enabledMatch) enabledMatch = pan;
                    if (!anyMatch) anyMatch = pan;
                }
            }
        }
    }

    if (threeFingerMatch) {
        if (outView) *outView = threeFingerMatch.view ?: remoteVC.view;
        return threeFingerMatch;
    }

    SEL scrollRecSel = NSSelectorFromString(@"scrollRecognizer");
    if ([remoteVC respondsToSelector:scrollRecSel]) {
        id rec = ((id (*)(id, SEL))objc_msgSend)(remoteVC, scrollRecSel);
        if ([rec isKindOfClass:[UIPanGestureRecognizer class]]) {
            UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)rec;
            if (pan.enabled) {
                if (outView) *outView = pan.view ?: remoteVC.view;
                return pan;
            }
        }
    }

    UIPanGestureRecognizer *picked = enabledMatch ?: anyMatch;
    if (picked && outView) *outView = picked.view ?: remoteVC.view;
    return picked;
}

- (UIResponder *)findFirstResponderInView:(UIView *)view {
    if (!view) return nil;
    if (view.isFirstResponder) return view;
    for (UIView *sub in view.subviews) {
        UIResponder *r = [self findFirstResponderInView:sub];
        if (r) return r;
    }
    return nil;
}

- (void)collectViewsIn:(UIView *)root into:(NSMutableArray<UIView *> *)outViews {
    if (!root || root.hidden || root.alpha <= 0.01) return;
    if ([NSStringFromClass([root class]) isEqualToString:@"ADFloatingPanelView"]) return;
    [outViews addObject:root];
    for (UIView *sub in root.subviews) {
        [self collectViewsIn:sub into:outViews];
    }
}

- (UIView *)findRemoteCanvasView {
    UIWindow *mainWin = [self anyDeskMainWindow];
    if (!mainWin) return nil;

    NSMutableArray<UIView *> *allViews = [NSMutableArray array];
    [self collectViewsIn:mainWin into:allViews];

    UIView *bestCanvas = nil;
    CGFloat bestScore = -1.0;
    CGSize winSize = mainWin.bounds.size;
    CGFloat winArea = MAX(1.0, winSize.width * winSize.height);

    for (UIView *v in allViews) {
        if (v == mainWin) continue;
        NSString *clsName = NSStringFromClass([v class]);
        NSString *layerCls = NSStringFromClass([v.layer class]);
        CGFloat area = v.bounds.size.width * v.bounds.size.height;
        if (area < winArea * 0.25) continue;

        CGFloat score = area / winArea;

        // Ưu tiên view render Metal / OpenGL / Canvas / Remote của AnyDesk
        if ([layerCls containsString:@"Metal"] || [layerCls containsString:@"EAGL"]) {
            score += 5.0;
        }
        NSString *lower = clsName.lowercaseString;
        if ([lower containsString:@"canvas"] ||
            [lower containsString:@"remote"] ||
            [lower containsString:@"session"] ||
            [lower containsString:@"glk"] ||
            [lower containsString:@"mtk"] ||
            [lower containsString:@"render"] ||
            [lower containsString:@"desktop"] ||
            [lower containsString:@"screen"]) {
            score += 4.0;
        }
        // Cộng điểm nếu view có gắn UIPanGestureRecognizer (thường dùng xử lý chuột/cuộn)
        for (UIGestureRecognizer *gr in v.gestureRecognizers) {
            if ([gr isKindOfClass:[UIPanGestureRecognizer class]]) {
                UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gr;
                score += (pan.minimumNumberOfTouches >= 2 || pan.maximumNumberOfTouches >= 2) ? 3.5 : 1.5;
            }
        }

        if (score > bestScore) {
            bestScore = score;
            bestCanvas = v;
        }
    }
    return bestCanvas ?: mainWin.rootViewController.view;
}

- (UIPanGestureRecognizer *)findTwoFingerPanGestureOnCanvas:(UIView **)outView {
    if (self.capturedScrollPan && self.capturedScrollPan.view && self.capturedScrollPan.view.window) {
        if (outView) *outView = self.capturedScrollPan.view;
        return self.capturedScrollPan;
    }

    UIWindow *mainWin = [self anyDeskMainWindow];
    if (!mainWin) return nil;

    NSMutableArray<UIView *> *allViews = [NSMutableArray array];
    [self collectViewsIn:mainWin into:allViews];

    UIPanGestureRecognizer *exactTwoFinger = nil;
    UIPanGestureRecognizer *multiTouchPan = nil;

    for (UIView *v in allViews) {
        for (UIGestureRecognizer *gr in v.gestureRecognizers) {
            if (!gr.enabled) continue;
            if (![gr isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            // Bỏ qua pan gesture nội bộ của UIScrollView
            if ([v isKindOfClass:[UIScrollView class]] && gr == [(UIScrollView *)v panGestureRecognizer]) {
                continue;
            }
            UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gr;
            if (pan.minimumNumberOfTouches == 2) {
                exactTwoFinger = pan;
                break;
            } else if (pan.maximumNumberOfTouches >= 2 && !multiTouchPan) {
                multiTouchPan = pan;
            }
        }
        if (exactTwoFinger) break;
    }

    UIPanGestureRecognizer *picked = exactTwoFinger ?: multiTouchPan;
    if (picked) {
        self.capturedScrollPan = picked;
        if (outView) *outView = picked.view;
    }
    return picked;
}

#pragma mark - Gesture Target-Action Extraction (Safe ObjC Runtime)

- (NSArray<NSDictionary *> *)extractTargetsFromGesture:(UIGestureRecognizer *)gr {
    if (!gr) return @[];
    NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
    @try {
        Ivar targetsIvar = class_getInstanceVariable([UIGestureRecognizer class], "_targets");
        if (!targetsIvar) return @[];
        id targetsObj = object_getIvar(gr, targetsIvar);
        if (![targetsObj isKindOfClass:[NSArray class]]) return @[];

        for (id targetPair in (NSArray *)targetsObj) {
            Ivar tIvar = class_getInstanceVariable([targetPair class], "_target");
            Ivar aIvar = class_getInstanceVariable([targetPair class], "_action");
            if (!tIvar || !aIvar) continue;

            id target = object_getIvar(targetPair, tIvar);
            // _action là kiểu SEL (pointer-sized); dùng KVC fallback hoặc con trỏ ivar an toàn
            ptrdiff_t offset = ivar_getOffset(aIvar);
            SEL action = *(SEL *)((const uint8_t *)(__bridge const void *)targetPair + offset);

            if (target && action && [target respondsToSelector:action]) {
                [results addObject:@{
                    @"target": target,
                    @"action": NSStringFromSelector(action)
                }];
            }
        }
    } @catch (NSException *ex) {
        ADHLog(@"[WARN] extractTargetsFromGesture exception: %@", ex.reason);
    }
    return results;
}

- (BOOL)invokeGestureTargets:(UIGestureRecognizer *)realGesture withProxy:(ADHScrollPanProxy *)proxy {
    NSArray<NSDictionary *> *targets = [self extractTargetsFromGesture:realGesture];
    if (targets.count == 0) return NO;

    BOOL calledAny = NO;
    for (NSDictionary *entry in targets) {
        id target = entry[@"target"];
        SEL sel = NSSelectorFromString(entry[@"action"]);
        if (!target || !sel || ![target respondsToSelector:sel]) continue;
        @try {
            NSMethodSignature *sig = [target methodSignatureForSelector:sel];
            if (sig.numberOfArguments >= 3) {
                ((void (*)(id, SEL, id))objc_msgSend)(target, sel, (id)proxy);
            } else {
                ((void (*)(id, SEL))objc_msgSend)(target, sel);
            }
            calledAny = YES;
        } @catch (NSException *ex) {
            ADHLog(@"[WARN] invokeGestureTargets error on %@.%@: %@",
                   NSStringFromClass([target class]), entry[@"action"], ex.reason);
        }
    }
    return calledAny;
}

#pragma mark - Mouse Wheel Scroll Dispatch (3-Tier Fallback)

- (BOOL)tryDirectCustomScrollDelta:(CGFloat)deltaY {
    if (kADCustomScrollSelector.length == 0) return NO;
    SEL sel = NSSelectorFromString(kADCustomScrollSelector);
    UIWindow *mainWin = [self anyDeskMainWindow];
    UIResponder *cursor = self.capturedInputResponder
        ?: [self findFirstResponderInView:mainWin]
        ?: [self findRemoteCanvasView];

    while (cursor) {
        if ([cursor respondsToSelector:sel]) {
            ((void (*)(id, SEL, CGFloat))objc_msgSend)(cursor, sel, deltaY);
            return YES;
        }
        cursor = cursor.nextResponder;
    }
    return NO;
}

- (UIScrollView *)findActiveScrollView {
    UIWindow *mainWin = [self anyDeskMainWindow];
    if (!mainWin) return nil;
    NSMutableArray<UIView *> *allViews = [NSMutableArray array];
    [self collectViewsIn:mainWin into:allViews];

    UIScrollView *best = nil;
    CGFloat bestArea = 0;
    for (UIView *v in allViews) {
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            CGFloat area = sv.bounds.size.width * sv.bounds.size.height;
            if (sv.scrollEnabled && area > bestArea) {
                bestArea = area;
                best = sv;
            }
        }
    }
    return best;
}

- (CGFloat)signedDeltaForScrollUp:(BOOL)scrollUp {
    // Mặc định kéo 2 ngón xuống (+Y) = cuộn lên (natural scrolling trên iOS).
    // Có nút đảo chiều ⇅ nếu máy từ xa cần ngược lại.
    CGFloat dir = scrollUp ? 1.0 : -1.0;
    if (self.invertScroll) dir = -dir;
    return dir * kADScrollStepPixels;
}

- (BOOL)dispatchHandleScrollOnVC:(UIViewController *)remoteVC
                         gesture:(UIPanGestureRecognizer *)scrollRec
                           state:(UIGestureRecognizerState)state
                     translation:(CGPoint)translation
                        velocity:(CGPoint)velocity {
    if (!remoteVC || !scrollRec) return NO;
    SEL handleScrollSel = NSSelectorFromString(@"handleScroll:");
    if (![remoteVC respondsToSelector:handleScrollSel]) return NO;

    UIView *v = scrollRec.view ?: remoteVC.view;
    CGPoint center = v ? CGPointMake(CGRectGetMidX(v.bounds), CGRectGetMidY(v.bounds)) : CGPointMake(195, 422);

    gADScrollOverrideTarget = scrollRec;
    gADScrollOverrideState = state;
    gADScrollOverrideTranslation = translation;
    gADScrollOverrideVelocity = velocity;
    gADScrollOverrideLocation = center;
    gADScrollOverrideTouches = MAX((NSUInteger)2, scrollRec.minimumNumberOfTouches);
    gADScrollOverrideActive = YES;

    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(remoteVC, handleScrollSel, scrollRec);
    } @catch (NSException *ex) {
        ADHLog(@"[WARN] handleScroll: exception: %@", ex.reason);
    } @finally {
        gADScrollOverrideActive = NO;
        gADScrollOverrideTarget = nil;
    }
    return YES;
}

- (CGPoint)safeRemoteCenterPointOnVC:(UIViewController *)remoteVC {
    if (!remoteVC) return CGPointMake(195, 422);
    UIView *v = remoteVC.view;
    SEL rvSel = NSSelectorFromString(@"remoteDeskRenderView");
    if ([remoteVC respondsToSelector:rvSel]) {
        UIView *rv = ((id (*)(id, SEL))objc_msgSend)(remoteVC, rvSel);
        if ([rv isKindOfClass:[UIView class]] && rv.bounds.size.width > 10.0 && rv.bounds.size.height > 10.0) {
            return [rv convertPoint:CGPointMake(CGRectGetMidX(rv.bounds), CGRectGetMidY(rv.bounds)) toView:remoteVC.view];
        }
    }
    return v ? CGPointMake(CGRectGetMidX(v.bounds), CGRectGetMidY(v.bounds)) : CGPointMake(195, 422);
}

- (CGPoint)activeRemotePointerPointOnVC:(UIViewController *)remoteVC {
    if (gADHasRealMousePoint) {
        return gADLastRealMousePoint;
    }
    return [self safeRemoteCenterPointOnVC:remoteVC];
}

- (BOOL)dispatchDirectAnyDeskWheelOnVC:(UIViewController *)remoteVC scrollUp:(BOOL)scrollUp {
    if (!remoteVC) return NO;
    short wheelDir = (short)((scrollUp ? 1 : -1) * (self.invertScroll ? -1 : 1));
    short wheelVal = (short)(wheelDir * 30);

    SEL procSel = NSSelectorFromString(@"processScrollToPoint:");
    SEL submitSel = NSSelectorFromString(@"submitMouse:point:wheel:");
    SEL setScrollSel = NSSelectorFromString(@"setScrolling:");
    SEL setStartSel = NSSelectorFromString(@"setStartScrollPoint:");
    SEL setPrevYSel = NSSelectorFromString(@"setPreviousScrollPositionY:");

    gADLastScrollHitSubmitMouse = NO;
    gADDispatchingSyntheticScroll = YES;

    @try {
        // Ưu tiên #1: Nếu đã bắt được đúng tọa độ chuột thật từ submitMouse:point:wheel: của user
        // (nằm gọn trong màn hình PC, không bị dính vùng đen dưới cùng y > 1080) -> bắn thẳng wheel tại đúng điểm đó!
        if (gADHasRealMousePoint && [remoteVC respondsToSelector:submitSel]) {
            ((void (*)(id, SEL, int, CGPoint, short))objc_msgSend)(remoteVC, submitSel, 0, gADLastRealMousePoint, wheelVal);
            ADHLog(@"[SCROLL] Direct submitMouse at realPt=(%.1f,%.1f) wheel=%d",
                   gADLastRealMousePoint.x, gADLastRealMousePoint.y, (int)wheelVal);
            return YES;
        }

        // Ưu tiên #2: Dùng đúng tâm khung remoteDeskRenderView (luôn nằm giữa màn hình PC 1920x1080)
        // với bước nhỏ ±35pt để không bao giờ tràn ra vùng đen ngoài virtual screen!
        CGPoint centerPt = [self safeRemoteCenterPointOnVC:remoteVC];
        CGFloat smallDelta = (CGFloat)wheelDir * 35.0;

        if ([remoteVC respondsToSelector:procSel]) {
            if ([remoteVC respondsToSelector:setScrollSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(remoteVC, setScrollSel, YES);
            }
            if ([remoteVC respondsToSelector:setStartSel]) {
                ((void (*)(id, SEL, CGPoint))objc_msgSend)(remoteVC, setStartSel, centerPt);
            }
            if ([remoteVC respondsToSelector:setPrevYSel]) {
                ((void (*)(id, SEL, double))objc_msgSend)(remoteVC, setPrevYSel, (double)centerPt.y);
            }
            ((void (*)(id, SEL, CGPoint))objc_msgSend)(remoteVC, procSel, CGPointMake(centerPt.x, centerPt.y + smallDelta));
            if ([remoteVC respondsToSelector:setScrollSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(remoteVC, setScrollSel, NO);
            }
        }

        if (!gADLastScrollHitSubmitMouse && [remoteVC respondsToSelector:submitSel]) {
            ((void (*)(id, SEL, int, CGPoint, short))objc_msgSend)(remoteVC, submitSel, 0, centerPt, wheelVal);
            ADHLog(@"[SCROLL] Fallback submitMouse at centerPt=(%.1f,%.1f) wheel=%d",
                   centerPt.x, centerPt.y, (int)wheelVal);
            return YES;
        }
    } @catch (NSException *ex) {
        ADHLog(@"[WARN] dispatchDirectAnyDeskWheelOnVC exception: %@", ex.reason);
    } @finally {
        gADDispatchingSyntheticScroll = NO;
    }

    return gADLastScrollHitSubmitMouse;
}

- (void)sendSingleScrollUp:(BOOL)scrollUp {
    CGFloat deltaY = [self signedDeltaForScrollUp:scrollUp];
    if ([self tryDirectCustomScrollDelta:deltaY]) return;

    UIViewController *remoteVC = [self findRemoteDeskRenderVC];
    if (remoteVC && [self dispatchDirectAnyDeskWheelOnVC:remoteVC scrollUp:scrollUp]) {
        return;
    }

    UIScrollView *sv = [self findActiveScrollView];
    if (sv && sv.contentSize.height > sv.bounds.size.height + 10.0) {
        CGPoint offset = sv.contentOffset;
        CGFloat maxY = MAX(0, sv.contentSize.height - sv.bounds.size.height + sv.adjustedContentInset.bottom);
        offset.y = MAX(-sv.adjustedContentInset.top, MIN(maxY, offset.y - deltaY * 1.5));
        [sv setContentOffset:offset animated:YES];
        return;
    }

    UIKeyboardHIDUsage arrow = scrollUp ? UIKeyboardHIDUsageKeyboardUpArrow : UIKeyboardHIDUsageKeyboardDownArrow;
    [self sendShortcutKeyCode:arrow input:(scrollUp ? UIKeyInputUpArrow : UIKeyInputDownArrow) modifiers:0 completion:nil];
}

- (void)beginContinuousScrollUp:(BOOL)scrollUp {
    [self endContinuousScroll];
    [self sendSingleScrollUp:scrollUp];
}

- (void)stepContinuousScrollUp:(BOOL)scrollUp {
    [self sendSingleScrollUp:scrollUp];
}

- (void)endContinuousScroll {
    self.activeHoldGesture = nil;
    self.activeHoldTranslation = CGPointZero;
    self.activeHoldProxy = nil;
}

#pragma mark - Hardware Keyboard Shortcut Dispatch (Ctrl+C / Ctrl+V / ...)

- (NSArray<UIResponder *> *)buildResponderChain {
    NSMutableArray<UIResponder *> *chain = [NSMutableArray array];
    UIWindow *mainWin = [self anyDeskMainWindow];
    UIResponder *start = self.capturedInputResponder
        ?: [self findFirstResponderInView:mainWin]
        ?: [self findRemoteCanvasView]
        ?: [self topViewControllerFrom:mainWin.rootViewController];

    UIResponder *r = start;
    while (r) {
        if (![chain containsObject:r]) [chain addObject:r];
        r = r.nextResponder;
    }

    UIViewController *topVC = [self topViewControllerFrom:mainWin.rootViewController];
    if (topVC && ![chain containsObject:topVC]) [chain addObject:topVC];
    if (mainWin && ![chain containsObject:mainWin]) [chain addObject:mainWin];
    return chain;
}

- (BOOL)tryInvokeMatchingKeyCommand:(NSString *)input modifiers:(UIKeyModifierFlags)modifiers inChain:(NSArray<UIResponder *> *)chain {
    if (input.length == 0) return NO;
    NSString *lowerInput = input.lowercaseString;

    for (UIResponder *responder in chain) {
        NSArray<UIKeyCommand *> *cmds = responder.keyCommands;
        for (UIKeyCommand *cmd in cmds) {
            if (cmd.modifierFlags == modifiers && [cmd.input.lowercaseString isEqualToString:lowerInput]) {
                SEL action = cmd.action;
                if (action && [responder respondsToSelector:action]) {
                    @try {
                        ((void (*)(id, SEL, id))objc_msgSend)(responder, action, cmd);
                        ADHLog(@"[KEY] Matched UIKeyCommand %@ on %@.%@",
                               input, NSStringFromClass([responder class]), NSStringFromSelector(action));
                        return YES;
                    } @catch (NSException *ex) {
                        ADHLog(@"[WARN] UIKeyCommand invoke failed: %@", ex.reason);
                    }
                }
            }
        }
    }
    return NO;
}

- (UIView *)findBuiltInModifierButtonOnVC:(UIViewController *)remoteVC forFlag:(UIKeyModifierFlags)flag {
    if (!remoteVC) return nil;
    SEL fnSel = NSSelectorFromString(@"adKeyboardFunctionView");
    UIView *fnView = nil;
    if ([remoteVC respondsToSelector:fnSel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(remoteVC, fnSel);
        if ([v isKindOfClass:[UIView class]]) fnView = (UIView *)v;
    }
    if (!fnView) return nil;

    NSMutableArray<UIView *> *subs = [NSMutableArray array];
    [self collectViewsIn:fnView into:subs];
    for (UIView *v in subs) {
        if (![v isKindOfClass:[UIButton class]]) continue;
        UIButton *btn = (UIButton *)v;
        NSString *title = (btn.currentTitle ?: [btn titleForState:UIControlStateNormal] ?: @"").lowercaseString;
        if (flag == UIKeyModifierControl && ([title isEqualToString:@"ctrl"] || [title containsString:@"ctrl"])) {
            return btn;
        }
        if (flag == UIKeyModifierCommand && ([title isEqualToString:@"cmd"] || [title isEqualToString:@"win"] || [title containsString:@"⌘"] || [title containsString:@"win"])) {
            return btn;
        }
        if (flag == UIKeyModifierShift && ([title isEqualToString:@"shift"] || [title containsString:@"shift"] || [title containsString:@"⇧"])) {
            return btn;
        }
        if (flag == UIKeyModifierAlternate && ([title isEqualToString:@"alt"] || [title containsString:@"alt"] || [title containsString:@"opt"] || [title containsString:@"⌥"])) {
            return btn;
        }
    }
    return nil;
}

- (void)sendShortcutKeyCode:(UIKeyboardHIDUsage)keyCode
                      input:(NSString *)input
                  modifiers:(UIKeyModifierFlags)modifiers
                 completion:(void (^)(BOOL handled, NSString *route))completion {
    UIWindow *mainWin = [self anyDeskMainWindow];
    UIViewController *remoteVC = [self findRemoteDeskRenderVC];
    NSArray<UIResponder *> *chain = [self buildResponderChain];

    // Tier 1: Direct AnyDesk selector nếu cấu hình
    if (kADCustomKeySelector.length > 0) {
        SEL sel = NSSelectorFromString(kADCustomKeySelector);
        for (UIResponder *r in chain) {
            if ([r respondsToSelector:sel]) {
                ((void (*)(id, SEL, NSInteger, NSUInteger, BOOL))objc_msgSend)(r, sel, (NSInteger)keyCode, (NSUInteger)modifiers, YES);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    ((void (*)(id, SEL, NSInteger, NSUInteger, BOOL))objc_msgSend)(r, sel, (NSInteger)keyCode, (NSUInteger)modifiers, NO);
                });
                if (completion) completion(YES, @"direct-selector");
                return;
            }
        }
    }

    id kbHelper = [self findKeyboardHelperOnVC:remoteVC];
    void *drawingArea = [self findDrawingAreaOnVC:remoteVC];
    SEL mapSel = NSSelectorFromString(@"mappedKeyCodeFrom:");
    SEL injectSel = NSSelectorFromString(@"injectKeyCode:onDrawingArea:isUp:");
    SEL procKeySel = NSSelectorFromString(@"processKey:isKeyUp:onDrawingArea:");

    // Thu thập danh sách tất cả modifier cần giữ (hỗ trợ tổ hợp nhiều phím như Win+Shift+S / Win+Shift+R / Shift+Enter!)
    NSMutableArray<NSNumber *> *modFlags = [NSMutableArray array];
    NSMutableArray<NSNumber *> *modUsages = [NSMutableArray array];
    if (modifiers & UIKeyModifierControl) {
        [modFlags addObject:@(UIKeyModifierControl)];
        [modUsages addObject:@(UIKeyboardHIDUsageKeyboardLeftControl)];
    }
    if (modifiers & UIKeyModifierCommand) {
        [modFlags addObject:@(UIKeyModifierCommand)];
        [modUsages addObject:@(UIKeyboardHIDUsageKeyboardLeftGUI)];
    }
    if (modifiers & UIKeyModifierShift) {
        [modFlags addObject:@(UIKeyModifierShift)];
        [modUsages addObject:@(UIKeyboardHIDUsageKeyboardLeftShift)];
    }
    if (modifiers & UIKeyModifierAlternate) {
        [modFlags addObject:@(UIKeyModifierAlternate)];
        [modUsages addObject:@(UIKeyboardHIDUsageKeyboardLeftAlt)];
    }
    BOOL hasMod = (modFlags.count > 0);

    // Tier 1B (K:Core): Dùng KeyboardHelper.injectKeyCode + hỗ trợ đa modifier (Ctrl / Win / Shift / Alt)
    // Chỉ chạy Tier 1B khi MỌI modifier trong tổ hợp đều map được mã hoặc có nút thật trong ADKeyboardFunctionView;
    // nếu thiếu bất kỳ modifier nào -> tự rơi xuống Tier 1C (processKey:) để gửi chuẩn phần cứng!
    if (self.keyDispatchMode == 0 && kbHelper && drawingArea != NULL &&
        [kbHelper respondsToSelector:mapSel] &&
        [kbHelper respondsToSelector:injectSel]) {
        int mappedMain = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)keyCode);
        NSMutableArray<NSNumber *> *resolvedCodes = [NSMutableArray array];
        NSMutableArray<id> *resolvedBtns = [NSMutableArray array];
        BOOL allModsResolved = YES;

        for (NSUInteger i = 0; i < modFlags.count; i++) {
            UIKeyModifierFlags f = (UIKeyModifierFlags)modFlags[i].unsignedIntegerValue;
            NSInteger u = modUsages[i].integerValue;
            int code = 0;
            if (f == UIKeyModifierControl && gADLearnedCtrlCode != 0) code = gADLearnedCtrlCode;
            else if (f == UIKeyModifierCommand && gADLearnedCmdCode != 0) code = gADLearnedCmdCode;
            else code = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, u);

            UIView *btn = (code == 0) ? [self findBuiltInModifierButtonOnVC:remoteVC forFlag:f] : nil;
            if (code == 0 && !btn) {
                allModsResolved = NO;
                break;
            }
            [resolvedCodes addObject:@(code)];
            [resolvedBtns addObject:(btn ?: [NSNull null])];
        }

        SEL btnDownSel = NSSelectorFromString(@"keyboardBtnDownAction:");
        SEL btnUpSel   = NSSelectorFromString(@"keyboardBtnAction:");

        if (mappedMain != 0 && (!hasMod || allModsResolved)) {
            @try {
                for (NSUInteger i = 0; i < resolvedCodes.count; i++) {
                    int c = resolvedCodes[i].intValue;
                    id bObj = resolvedBtns[i];
                    if (c != 0) {
                        ((void (*)(id, SEL, int, void *, BOOL))objc_msgSend)(kbHelper, injectSel, c, drawingArea, NO);
                    } else if (bObj != [NSNull null] && remoteVC && [remoteVC respondsToSelector:btnDownSel]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(remoteVC, btnDownSel, bObj);
                    }
                }

                ((void (*)(id, SEL, int, void *, BOOL))objc_msgSend)(kbHelper, injectSel, mappedMain, drawingArea, NO);

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.065 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    @try {
                        ((void (*)(id, SEL, int, void *, BOOL))objc_msgSend)(kbHelper, injectSel, mappedMain, drawingArea, YES);
                        for (NSInteger i = (NSInteger)resolvedCodes.count - 1; i >= 0; i--) {
                            int c = resolvedCodes[(NSUInteger)i].intValue;
                            id bObj = resolvedBtns[(NSUInteger)i];
                            if (c != 0) {
                                ((void (*)(id, SEL, int, void *, BOOL))objc_msgSend)(kbHelper, injectSel, c, drawingArea, YES);
                            } else if (bObj != [NSNull null] && remoteVC && [remoteVC respondsToSelector:btnUpSel]) {
                                ((void (*)(id, SEL, id))objc_msgSend)(remoteVC, btnUpSel, bObj);
                            }
                        }
                    } @catch (NSException *ex) {}
                    if (completion) completion(YES, [NSString stringWithFormat:@"Core %d", mappedMain]);
                });
                return;
            } @catch (NSException *ex) {
                ADHLog(@"[WARN] injectKeyCode exception: %@", ex.reason);
            }
        }
    }

    // Tier 1C (K:Proc hoặc tự động fallback khi có Shift/Win/Ctrl chưa map):
    // Tách nhịp chuẩn phần cứng (Mod DOWN -> 20ms -> Raw Key DOWN -> 70ms -> Raw Key UP -> 20ms -> Mod UP)
    // và ưu tiên gửi raw scan code (injectKeyCode:) / characters="" cho phím chính để Windows KHÔNG bật Start Menu!
    if (self.keyDispatchMode <= 1 && kbHelper && drawingArea != NULL && [kbHelper respondsToSelector:procKeySel]) {
        NSMutableArray<ADHKeyProxy *> *modProxies = [NSMutableArray array];
        UIKeyModifierFlags accumFlags = 0;
        for (NSUInteger i = 0; i < modFlags.count; i++) {
            accumFlags |= (UIKeyModifierFlags)modFlags[i].unsignedIntegerValue;
            ADHKeyProxy *mp = [[ADHKeyProxy alloc] init];
            mp.keyCode = (UIKeyboardHIDUsage)modUsages[i].integerValue;
            mp.modifierFlags = accumFlags;
            mp.characters = @"";
            mp.charactersIgnoringModifiers = @"";
            [modProxies addObject:mp];
        }

        int mappedMainRaw = ([kbHelper respondsToSelector:mapSel] && [kbHelper respondsToSelector:injectSel])
            ? ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)keyCode) : 0;
        BOOL preferRawMain = (mappedMainRaw != 0 && (modifiers & (UIKeyModifierCommand | UIKeyModifierControl | UIKeyModifierAlternate)) != 0);

        ADHKeyProxy *kProxy = [[ADHKeyProxy alloc] init];
        kProxy.keyCode = keyCode;
        kProxy.modifierFlags = modifiers;
        kProxy.characters = input ?: @"";
        kProxy.charactersIgnoringModifiers = input ?: @"";

        @try {
            for (ADHKeyProxy *mp in modProxies) {
                ((void (*)(id, SEL, id, BOOL, void *))objc_msgSend)(kbHelper, procKeySel, (id)mp, NO, drawingArea);
            }

            if (preferRawMain) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.022 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    @try {
                        ((void (*)(id, SEL, int, void *, BOOL))objc_msgSend)(kbHelper, injectSel, mappedMainRaw, drawingArea, NO);
                    } @catch (NSException *ex) {}

                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.070 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        @try {
                            ((void (*)(id, SEL, int, void *, BOOL))objc_msgSend)(kbHelper, injectSel, mappedMainRaw, drawingArea, YES);
                        } @catch (NSException *ex) {}

                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.022 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            @try {
                                for (NSInteger i = (NSInteger)modProxies.count - 1; i >= 0; i--) {
                                    ADHKeyProxy *mp = modProxies[(NSUInteger)i];
                                    ((void (*)(id, SEL, id, BOOL, void *))objc_msgSend)(kbHelper, procKeySel, (id)mp, YES, drawingArea);
                                }
                            } @catch (NSException *ex) {}
                            if (completion) completion(YES, @"Mod+Raw");
                        });
                    });
                });
            } else {
                // Giữ đúng luồng v1.1.0 đã xác nhận hoạt động 100% cho Shift+Enter và các phím thường
                ((void (*)(id, SEL, id, BOOL, void *))objc_msgSend)(kbHelper, procKeySel, (id)kProxy, NO, drawingArea);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.065 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    @try {
                        ((void (*)(id, SEL, id, BOOL, void *))objc_msgSend)(kbHelper, procKeySel, (id)kProxy, YES, drawingArea);
                        for (NSInteger i = (NSInteger)modProxies.count - 1; i >= 0; i--) {
                            ADHKeyProxy *mp = modProxies[(NSUInteger)i];
                            ((void (*)(id, SEL, id, BOOL, void *))objc_msgSend)(kbHelper, procKeySel, (id)mp, YES, drawingArea);
                        }
                    } @catch (NSException *ex) {}
                    if (completion) completion(YES, @"ProcKey");
                });
            }
            return;
        } @catch (NSException *ex) {
            ADHLog(@"[WARN] processKey exception: %@", ex.reason);
        }
    }

    // Tier 2: Gọi thẳng -[RemoteDeskRenderViewController keyEvent:(UIKeyCommand *)]
    SEL keyEventSel = NSSelectorFromString(@"keyEvent:");
    if (remoteVC && [remoteVC respondsToSelector:keyEventSel] && input.length > 0) {
        UIKeyCommand *realCmd = [UIKeyCommand commandWithTitle:@""
                                                         image:nil
                                                        action:keyEventSel
                                                         input:input
                                                 modifierFlags:modifiers
                                                  propertyList:nil];
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(remoteVC, keyEventSel, realCmd);
            ADHLog(@"[KEY] Called RemoteDeskRenderViewController.keyEvent: input='%@' mods=0x%lx",
                   input, (unsigned long)modifiers);
            if (completion) completion(YES, @"keyEvent:");
            return;
        } @catch (NSException *ex) {
            ADHLog(@"[WARN] RemoteDeskRenderViewController.keyEvent: exception: %@", ex.reason);
        }
    }

    // Tier 3 (Chế độ K:Press hoặc fallback): Gửi synthetic UIPress + UIKey thẳng vào RemoteDeskRenderViewController
    UIResponder *targetResponder = remoteVC ?: chain.firstObject;
    if (!targetResponder) {
        ADHLog(@"[KEY] Không tìm thấy RemoteDeskRenderViewController / UIResponder.");
        if (completion) completion(NO, @"no-responder");
        return;
    }

    ADHKeyProxy *keyObj = [[ADHKeyProxy alloc] init];
    keyObj.keyCode = keyCode;
    keyObj.modifierFlags = modifiers;
    keyObj.charactersIgnoringModifiers = input ?: @"";
    keyObj.characters = input ?: @"";

    NSTimeInterval now = CACurrentMediaTime();

    ADHPressProxy *downPress = [[ADHPressProxy alloc] init];
    downPress.phase = UIPressPhaseBegan;
    downPress.type = (UIPressType)0;
    downPress.window = mainWin;
    downPress.responder = targetResponder;
    downPress.force = 1.0;
    downPress.timestamp = now;
    downPress.key = keyObj;
    downPress.gestureRecognizers = @[];

    NSSet<UIPress *> *downSet = [NSSet setWithObject:(UIPress *)downPress];
    ADHPressesEventProxy *downEvent = [[ADHPressesEventProxy alloc] init];
    downEvent.allPresses = downSet;
    downEvent.timestamp = now;

    @try {
        [targetResponder pressesBegan:downSet withEvent:(UIPressesEvent *)downEvent];
    } @catch (NSException *ex) {
        ADHLog(@"[WARN] pressesBegan exception: %@", ex.reason);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.045 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ADHPressProxy *upPress = [[ADHPressProxy alloc] init];
        upPress.phase = UIPressPhaseEnded;
        upPress.type = (UIPressType)0;
        upPress.window = mainWin;
        upPress.responder = targetResponder;
        upPress.force = 0.0;
        upPress.timestamp = CACurrentMediaTime();
        upPress.key = keyObj;
        upPress.gestureRecognizers = @[];

        NSSet<UIPress *> *upSet = [NSSet setWithObject:(UIPress *)upPress];
        ADHPressesEventProxy *upEvent = [[ADHPressesEventProxy alloc] init];
        upEvent.allPresses = upSet;
        upEvent.timestamp = upPress.timestamp;

        @try {
            [targetResponder pressesEnded:upSet withEvent:(UIPressesEvent *)upEvent];
        } @catch (NSException *ex) {
            ADHLog(@"[WARN] pressesEnded exception: %@", ex.reason);
        }

        ADHLog(@"[KEY] Dispatched UIPress keyCode=0x%lx mods=0x%lx -> %@",
               (long)keyCode, (unsigned long)modifiers, NSStringFromClass([targetResponder class]));
        if (completion) completion(YES, @"presses:");
    });
}

- (NSInteger)toggleRemoteKeyboard {
    UIViewController *remoteVC = [self findRemoteDeskRenderVC];
    if (!remoteVC) return -1;

    BOOL focused = NO;
    SEL focusSel = NSSelectorFromString(@"isKeyboardFocused");
    if ([remoteVC respondsToSelector:focusSel]) {
        focused = ((BOOL (*)(id, SEL))objc_msgSend)(remoteVC, focusSel);
    }
    UIResponder *kbInput = nil;
    SEL kbInSel = NSSelectorFromString(@"keyboardInput");
    if ([remoteVC respondsToSelector:kbInSel]) {
        id obj = ((id (*)(id, SEL))objc_msgSend)(remoteVC, kbInSel);
        if ([obj isKindOfClass:[UIResponder class]]) {
            kbInput = (UIResponder *)obj;
            if (kbInput.isFirstResponder) focused = YES;
        }
    }

    @try {
        if (focused) {
            SEL hideSel = NSSelectorFromString(@"hideKeyboard");
            if ([remoteVC respondsToSelector:hideSel]) {
                ((void (*)(id, SEL))objc_msgSend)(remoteVC, hideSel);
            }
            if (kbInput && kbInput.isFirstResponder) {
                [kbInput resignFirstResponder];
            }
            return 0;
        } else {
            SEL showSel = NSSelectorFromString(@"showKeyboard");
            SEL menuSel = NSSelectorFromString(@"menuKeyboardPressed");
            if ([remoteVC respondsToSelector:showSel]) {
                ((void (*)(id, SEL))objc_msgSend)(remoteVC, showSel);
            } else if ([remoteVC respondsToSelector:menuSel]) {
                ((void (*)(id, SEL))objc_msgSend)(remoteVC, menuSel);
            }
            if (kbInput && !kbInput.isFirstResponder) {
                [kbInput becomeFirstResponder];
            }
            return 1;
        }
    } @catch (NSException *ex) {
        ADHLog(@"[WARN] toggleRemoteKeyboard exception: %@", ex.reason);
    }
    return -1;
}

#pragma mark - Built-in Runtime Hierarchy & Gesture Inspector

- (void)appendMethodsOfClass:(Class)cls into:(NSMutableString *)out limit:(int)limit {
    if (!cls) return;
    unsigned int mCount = 0;
    Method *methods = class_copyMethodList(cls, &mCount);
    [out appendFormat:@"  Methods of %@ (%u):\n", NSStringFromClass(cls), mCount];
    int printed = 0;
    if (methods) {
        for (unsigned int i = 0; i < mCount && printed < limit; i++) {
            const char *selName = sel_getName(method_getName(methods[i]));
            const char *enc = method_getTypeEncoding(methods[i]) ?: "";
            [out appendFormat:@"    - %s [%s]\n", selName, enc];
            printed++;
        }
        free(methods);
    }
}

- (NSString *)dumpRuntimeHierarchy {
    NSMutableString *out = [NSMutableString stringWithString:@"===== [AnyDeskHelper v1.1.2 Inspector] =====\n"];
    UIWindow *mainWin = [self anyDeskMainWindow];
    UIViewController *topVC = [self topViewControllerFrom:mainWin.rootViewController];
    UIViewController *remoteVC = [self findRemoteDeskRenderVC];
    id kbHelper = [self findKeyboardHelperOnVC:remoteVC];
    void *drawingArea = [self findDrawingAreaOnVC:remoteVC];

    [out appendFormat:@"BundleID      : %@\n", NSBundle.mainBundle.bundleIdentifier];
    [out appendFormat:@"TopVC         : %@\n", NSStringFromClass([topVC class])];
    [out appendFormat:@"KBHelper      : %@ (%p)\n", NSStringFromClass([kbHelper class]), kbHelper];
    [out appendFormat:@"drawing_area_ : %p\n", drawingArea];
    [out appendFormat:@"lastWheel     : %d (hitSubmit=%d) wheelPt=(%.1f,%.1f)\n",
     (int)gADLastSubmitMouseWheel, gADLastScrollHitSubmitMouse, gADLastSubmittedScrollPoint.x, gADLastSubmittedScrollPoint.y];
    [out appendFormat:@"lastRealMouse : has=%d pt=(%.1f,%.1f)\n",
     gADHasRealMousePoint, gADLastRealMousePoint.x, gADLastRealMousePoint.y];
    [out appendFormat:@"lastKeyCode   : %d (learnedCtrl=%d learnedCmd=%d)\n", gADLastInjectedKeyCode, gADLearnedCtrlCode, gADLearnedCmdCode];

    if (remoteVC) {
        BOOL leftOk = [remoteVC respondsToSelector:NSSelectorFromString(@"leftInputAllowed")]
            ? ((BOOL (*)(id, SEL))objc_msgSend)(remoteVC, NSSelectorFromString(@"leftInputAllowed")) : NO;
        int tMode = [remoteVC respondsToSelector:NSSelectorFromString(@"touchMode")]
            ? ((int (*)(id, SEL))objc_msgSend)(remoteVC, NSSelectorFromString(@"touchMode")) : -1;
        CGPoint tp = [self activeRemotePointerPointOnVC:remoteVC];
        [out appendFormat:@"SessionState  : leftInputAllowed=%d touchMode=%d ptr=(%.1f,%.1f)\n", leftOk, tMode, tp.x, tp.y];

        // Dump ADKeyboardFunctionView buttons (để biết chính xác tên & tag nút Ctrl/Cmd của AnyDesk!)
        SEL fnSel = NSSelectorFromString(@"adKeyboardFunctionView");
        if ([remoteVC respondsToSelector:fnSel]) {
            UIView *fnV = ((id (*)(id, SEL))objc_msgSend)(remoteVC, fnSel);
            if ([fnV isKindOfClass:[UIView class]]) {
                [out appendString:@"\n--- ADKeyboardFunctionView Buttons ---\n"];
                NSMutableArray<UIView *> *subs = [NSMutableArray array];
                [self collectViewsIn:fnV into:subs];
                for (UIView *sv in subs) {
                    if ([sv isKindOfClass:[UIButton class]]) {
                        UIButton *b = (UIButton *)sv;
                        [out appendFormat:@"  %@ tag=%ld title='%@'\n",
                         NSStringFromClass([b class]), (long)b.tag, b.currentTitle ?: [b titleForState:UIControlStateNormal] ?: @""];
                    }
                }
            }
        }
    }

    if (kbHelper && [kbHelper respondsToSelector:NSSelectorFromString(@"mappedKeyCodeFrom:")]) {
        SEL mapSel = NSSelectorFromString(@"mappedKeyCodeFrom:");
        int mCtrl  = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardLeftControl);
        int mCmd   = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardLeftGUI);
        int mShift = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardLeftShift);
        int mC     = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardC);
        int mV     = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardV);
        int mS     = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardS);
        int mR     = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardR);
        int mPrt   = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardPrintScreen);
        int mEsc   = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardEscape);
        int mEnt   = ((int (*)(id, SEL, NSInteger))objc_msgSend)(kbHelper, mapSel, (NSInteger)UIKeyboardHIDUsageKeyboardReturnOrEnter);
        [out appendFormat:@"mappedKeyCode : Ctrl=%d Cmd=%d Shift=%d C=%d V=%d S=%d R=%d PrtSc=%d Esc=%d Enter=%d\n", mCtrl, mCmd, mShift, mC, mV, mS, mR, mPrt, mEsc, mEnt];
    }

    // Dump ALL ivars of RemoteDeskRenderViewController
    if (remoteVC) {
        [out appendString:@"\n--- Ivars of RemoteDeskRenderViewController ---\n"];
        unsigned int ivCount = 0;
        Ivar *ivars = class_copyIvarList([remoteVC class], &ivCount);
        if (ivars) {
            for (unsigned int i = 0; i < ivCount; i++) {
                const char *n = ivar_getName(ivars[i]) ?: "";
                const char *t = ivar_getTypeEncoding(ivars[i]) ?: "";
                NSString *extra = @"";
                if (t[0] == '@') {
                    id val = object_getIvar(remoteVC, ivars[i]);
                    extra = val ? [NSString stringWithFormat:@" = %@", NSStringFromClass([val class])] : @" = nil";
                } else if (t[0] == '^') {
                    ptrdiff_t off = ivar_getOffset(ivars[i]);
                    void *p = *(void * const *)((const uint8_t *)(__bridge const void *)remoteVC + off);
                    extra = [NSString stringWithFormat:@" = %p", p];
                }
                [out appendFormat:@"  %s [%s]%@\n", n, t, extra];
            }
            free(ivars);
        }

        // Dump scroll/mouse/wheel/key/input/touch/pan/gesture methods across ALL 346 methods of RemoteDeskRenderViewController!
        [out appendString:@"\n--- Filtered Input/Scroll/Mouse/Key Methods of RemoteDeskRenderViewController ---\n"];
        unsigned int mCount = 0;
        Method *methods = class_copyMethodList([remoteVC class], &mCount);
        if (methods) {
            for (unsigned int i = 0; i < mCount; i++) {
                const char *selName = sel_getName(method_getName(methods[i]));
                const char *enc = method_getTypeEncoding(methods[i]) ?: "";
                NSString *low = [[NSString stringWithUTF8String:selName] lowercaseString];
                if ([low containsString:@"scroll"] || [low containsString:@"wheel"] ||
                    [low containsString:@"mouse"] || [low containsString:@"key"] ||
                    [low containsString:@"input"] || [low containsString:@"pan"] ||
                    [low containsString:@"touch"] || [low containsString:@"draw"] ||
                    [low containsString:@"render"] || [low containsString:@"inject"] ||
                    [low containsString:@"button"] || [low containsString:@"press"] ||
                    [low containsString:@"send"] || [low containsString:@"gesture"] ||
                    [low containsString:@"frontend"] || [low containsString:@"helper"]) {
                    [out appendFormat:@"  - %s [%s]\n", selName, enc];
                }
            }
            free(methods);
        }

        // Dump exact state of handleScroll: gestures on ControlsView
        [out appendString:@"\n--- handleScroll: Gestures Detail ---\n"];
        NSMutableArray<UIView *> *allViews = [NSMutableArray array];
        [self collectViewsIn:remoteVC.view into:allViews];
        for (UIView *v in allViews) {
            for (UIGestureRecognizer *gr in v.gestureRecognizers) {
                if (![gr isKindOfClass:[UIPanGestureRecognizer class]]) continue;
                UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gr;
                NSArray<NSDictionary *> *targets = [self extractTargetsFromGesture:gr];
                NSMutableArray<NSString *> *acts = [NSMutableArray array];
                for (NSDictionary *d in targets) [acts addObject:d[@"action"]];
                [out appendFormat:@"  %p on %@ enabled=%d min=%lu max=%lu scrollMask=%ld acts=[%@]\n",
                 pan, NSStringFromClass([v class]), pan.enabled,
                 (unsigned long)pan.minimumNumberOfTouches, (unsigned long)pan.maximumNumberOfTouches,
                 (long)pan.allowedScrollTypesMask, [acts componentsJoinedByString:@","]];
            }
        }
    }

    [out appendString:@"=============================================\n"];
    ADHLog(@"%@", out);
    return out;
}

@end

// ============================================================================
// 5. FLOATING COMPACT DOCK + FREE-DRAG 360° + COLLAPSIBLE PILL (v1.0.8)
// ============================================================================

@interface ADFloatingPanelView : UIView
@property (nonatomic, assign) BOOL collapsed;
@property (nonatomic, assign) BOOL verticalLayout;
@property (nonatomic, assign) BOOL settingsExpanded;
@property (nonatomic, copy) void (^onPositionChanged)(BOOL saveNow);
- (void)showFeedbackText:(NSString *)text;
- (CGSize)preferredPanelSize;
@end

@interface ADFloatingPanelView ()
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIButton *collapsedButton;
@property (nonatomic, strong) UIStackView *expandedStack;
@property (nonatomic, strong) UIView *settingsContainer;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *layoutBtn;
@property (nonatomic, strong) UIButton *settingsBtn;
@property (nonatomic, strong) UIButton *modToggleBtn;
@property (nonatomic, strong) UIButton *shotModeBtn;
@property (nonatomic, strong) UIButton *invertBtn;
@property (nonatomic, strong) UIButton *keyModeBtn;
@property (nonatomic, strong) UIButton *btnCopy;
@property (nonatomic, strong) UIButton *btnPaste;
@property (nonatomic, strong) UIButton *btnShot;
@property (nonatomic, strong) UIButton *btnKeyboard;
@property (nonatomic, strong) UIButton *btnCut;
@property (nonatomic, strong) UIButton *btnUndo;
@property (nonatomic, strong) UIButton *btnAll;
@property (nonatomic, strong) NSTimer *scrollHoldTimer;
@property (nonatomic, assign) BOOL holdingScrollUp;
@property (nonatomic, assign) NSUInteger feedbackToken;
@property (nonatomic, strong) UIImpactFeedbackGenerator *haptic;
@end

@implementation ADFloatingPanelView

- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 0, 326, 106)];
    if (self) {
        self.clipsToBounds = YES;
        self.layer.cornerRadius = 15.0;
        self.layer.borderWidth = 0.8;
        self.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.20] CGColor];
        self.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.11 alpha:0.86];
        self.layer.zPosition = 99999.0;
        self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];

        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
        self.blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
        self.blurView.frame = self.bounds;
        self.blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:self.blurView];

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _verticalLayout = [ud boolForKey:kPrefVerticalLayout];
        _settingsExpanded = NO;

        [self buildCollapsedUI];

        self.expandedStack = [[UIStackView alloc] init];
        self.expandedStack.axis = UILayoutConstraintAxisVertical;
        self.expandedStack.spacing = 5.0;
        self.expandedStack.translatesAutoresizingMaskIntoConstraints = NO;
        [self.blurView.contentView addSubview:self.expandedStack];

        NSLayoutConstraint *topC = [self.expandedStack.topAnchor constraintEqualToAnchor:self.blurView.contentView.topAnchor constant:6];
        NSLayoutConstraint *leadC = [self.expandedStack.leadingAnchor constraintEqualToAnchor:self.blurView.contentView.leadingAnchor constant:7];
        NSLayoutConstraint *trailC = [self.expandedStack.trailingAnchor constraintEqualToAnchor:self.blurView.contentView.trailingAnchor constant:-7];
        NSLayoutConstraint *botC = [self.expandedStack.bottomAnchor constraintEqualToAnchor:self.blurView.contentView.bottomAnchor constant:-6];
        trailC.priority = UILayoutPriorityDefaultHigh;
        botC.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[topC, leadC, trailC, botC]];

        [self rebuildExpandedUI];

        UITapGestureRecognizer *expandTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleCollapsedTap:)];
        expandTap.cancelsTouchesInView = NO;
        [self addGestureRecognizer:expandTap];

        UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
        drag.delaysTouchesBegan = NO;
        drag.cancelsTouchesInView = YES;
        [self addGestureRecognizer:drag];

        BOOL savedCollapsed = [ud boolForKey:kPrefCollapsed];
        [self setCollapsed:savedCollapsed animated:NO];
    }
    return self;
}

- (CGSize)preferredPanelSize {
    if (self.collapsed) {
        return CGSizeMake(44, 44);
    }
    if (self.verticalLayout) {
        return CGSizeMake(114, self.settingsExpanded ? 354 : 266);
    }
    return CGSizeMake(348, self.settingsExpanded ? 137 : 106);
}

- (void)buildCollapsedUI {
    self.collapsedButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.collapsedButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.collapsedButton.tintColor = [UIColor whiteColor];
    [self.collapsedButton setTitle:@"⌨" forState:UIControlStateNormal];
    [self.collapsedButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.collapsedButton.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    self.collapsedButton.userInteractionEnabled = NO;
    [self.blurView.contentView addSubview:self.collapsedButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.collapsedButton.topAnchor constraintEqualToAnchor:self.blurView.contentView.topAnchor],
        [self.collapsedButton.bottomAnchor constraintEqualToAnchor:self.blurView.contentView.bottomAnchor],
        [self.collapsedButton.leadingAnchor constraintEqualToAnchor:self.blurView.contentView.leadingAnchor],
        [self.collapsedButton.trailingAnchor constraintEqualToAnchor:self.blurView.contentView.trailingAnchor]
    ]];
}

- (void)handleCollapsedTap:(UITapGestureRecognizer *)gr {
    if (self.collapsed && gr.state == UIGestureRecognizerStateEnded) {
        [self toggleCollapseTapped];
    }
}

- (UIButton *)makeKeyButton:(NSString *)title color:(UIColor *)bgColor font:(UIFont *)font action:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = font ?: [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.72;
    btn.backgroundColor = bgColor ?: [UIColor colorWithWhite:1.0 alpha:0.14];
    btn.layer.cornerRadius = 8.0;
    [btn addTarget:self action:@selector(btnTouchDownVisual:) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(btnTouchUpVisual:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    if (sel) {
        [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    }
    return btn;
}

- (void)btnTouchDownVisual:(UIButton *)btn {
    btn.alpha = 0.65;
}

- (void)btnTouchUpVisual:(UIButton *)btn {
    btn.alpha = 1.0;
}

- (UIButton *)makeMiniHeaderBtn:(NSString *)title action:(SEL)sel {
    UIButton *btn = [self makeKeyButton:title
                                  color:[UIColor colorWithWhite:1.0 alpha:0.12]
                                   font:[UIFont systemFontOfSize:12 weight:UIFontWeightBold]
                                 action:sel];
    btn.layer.cornerRadius = 6.0;
    [btn.widthAnchor constraintEqualToConstant:24].active = YES;
    return btn;
}

- (UIStackView *)makeRowWithViews:(NSArray<UIView *> *)views height:(CGFloat)height spacing:(CGFloat)spacing {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionFillEqually;
    row.spacing = spacing;
    [row.heightAnchor constraintEqualToConstant:height].active = YES;
    return row;
}

- (NSString *)modPrefix {
    return [ADInputBridge shared].useCommandModifier ? @"⌘" : @"^";
}

- (NSString *)currentKeyModeTitle {
    NSArray<NSString *> *titles = @[@"K:Core", @"K:Proc", @"K:Cmd"];
    NSInteger m = [ADInputBridge shared].keyDispatchMode;
    return titles[(m >= 0 && m < 3) ? m : 0];
}

- (NSString *)currentShotModeTitle {
    NSArray<NSString *> *titles = @[@"📷PrtSc", @"📷W⇧S", @"📷W⇧R"];
    NSInteger m = [ADInputBridge shared].screenshotMode;
    return titles[(m >= 0 && m < 3) ? m : 0];
}

- (void)refreshShortcutLabels {
    NSString *p = [self modPrefix];
    if (self.verticalLayout) {
        [self.btnCopy setTitle:[NSString stringWithFormat:@"%@C", p] forState:UIControlStateNormal];
        [self.btnPaste setTitle:[NSString stringWithFormat:@"%@V", p] forState:UIControlStateNormal];
    } else {
        [self.btnCopy setTitle:@"Copy" forState:UIControlStateNormal];
        [self.btnPaste setTitle:@"Paste" forState:UIControlStateNormal];
    }
    [self.btnCut setTitle:[NSString stringWithFormat:@"%@X", p] forState:UIControlStateNormal];
    [self.btnUndo setTitle:[NSString stringWithFormat:@"%@Z", p] forState:UIControlStateNormal];
    [self.btnAll setTitle:[NSString stringWithFormat:@"%@A", p] forState:UIControlStateNormal];
    [self.modToggleBtn setTitle:([ADInputBridge shared].useCommandModifier ? @"⌘ Mac" : @"⌃ Win") forState:UIControlStateNormal];
    [self.shotModeBtn setTitle:[self currentShotModeTitle] forState:UIControlStateNormal];
    [self.invertBtn setTitle:([ADInputBridge shared].invertScroll ? @"⇅ Đảo" : @"⇅ Cuộn") forState:UIControlStateNormal];
    [self.keyModeBtn setTitle:[self currentKeyModeTitle] forState:UIControlStateNormal];
}

- (void)rebuildExpandedUI {
    for (UIView *v in [self.expandedStack.arrangedSubviews copy]) {
        [self.expandedStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    UIColor *blueBg   = [UIColor colorWithRed:0.08 green:0.49 blue:0.88 alpha:0.78];
    UIColor *greenBg  = [UIColor colorWithRed:0.14 green:0.56 blue:0.36 alpha:0.74];
    UIColor *amberBg  = [UIColor colorWithRed:0.86 green:0.50 blue:0.10 alpha:0.78];
    UIColor *tealBg   = [UIColor colorWithRed:0.06 green:0.58 blue:0.64 alpha:0.80];
    UIColor *indigoBg = [UIColor colorWithRed:0.36 green:0.34 blue:0.78 alpha:0.72];
    UIColor *keyBg    = [UIColor colorWithWhite:1.0 alpha:0.13];
    UIColor *utilBg   = [UIColor colorWithWhite:1.0 alpha:0.10];

    // 1. Slim Drag Grip + Mini Controls Header (kéo thả tự do 360°)
    UILabel *gripLbl = [[UILabel alloc] init];
    gripLbl.text = @"⠿";
    gripLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    gripLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    [gripLbl setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = self.verticalLayout ? @"" : @"Kéo tự do";
    self.statusLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    self.layoutBtn = [self makeMiniHeaderBtn:(self.verticalLayout ? @"⇔" : @"⇕") action:@selector(toggleLayoutMode)];
    self.settingsBtn = [self makeMiniHeaderBtn:@"⚙" action:@selector(toggleSettingsDrawer)];
    self.settingsBtn.backgroundColor = self.settingsExpanded
        ? [UIColor colorWithRed:0.15 green:0.52 blue:0.95 alpha:0.65]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
    UIButton *collapseBtn = [self makeMiniHeaderBtn:@"−" action:@selector(toggleCollapseTapped)];

    NSMutableArray<UIView *> *hdrItems = [NSMutableArray arrayWithObject:gripLbl];
    if (!self.verticalLayout) {
        [hdrItems addObject:self.statusLabel];
    } else {
        UIView *spacer = [[UIView alloc] init];
        [hdrItems addObject:spacer];
    }
    [hdrItems addObjectsFromArray:@[self.layoutBtn, self.settingsBtn, collapseBtn]];

    UIStackView *headerRow = [[UIStackView alloc] initWithArrangedSubviews:hdrItems];
    headerRow.axis = UILayoutConstraintAxisHorizontal;
    headerRow.spacing = self.verticalLayout ? 3.0 : 5.0;
    [headerRow.heightAnchor constraintEqualToConstant:21].active = YES;
    [self.expandedStack addArrangedSubview:headerRow];

    // 2. Main Keys
    UIButton *scrollUpBtn = [self makeKeyButton:@"▲" color:blueBg font:[UIFont systemFontOfSize:16 weight:UIFontWeightBold] action:nil];
    UIButton *scrollDownBtn = [self makeKeyButton:@"▼" color:blueBg font:[UIFont systemFontOfSize:16 weight:UIFontWeightBold] action:nil];
    [self wireScrollHoldButton:scrollUpBtn isUp:YES];
    [self wireScrollHoldButton:scrollDownBtn isUp:NO];

    self.btnCopy     = [self makeKeyButton:@"Copy"  color:greenBg font:[UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold] action:@selector(tapCopy)];
    self.btnPaste    = [self makeKeyButton:@"Paste" color:greenBg font:[UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold] action:@selector(tapPaste)];
    self.btnShot     = [self makeKeyButton:@"📷"    color:amberBg font:[UIFont systemFontOfSize:16 weight:UIFontWeightSemibold] action:@selector(tapScreenshot)];
    self.btnKeyboard = [self makeKeyButton:@"⌨"     color:tealBg  font:[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold] action:@selector(tapKeyboardToggle)];
    UILongPressGestureRecognizer *shotHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressScreenshot:)];
    shotHold.minimumPressDuration = 0.45;
    [self.btnShot addGestureRecognizer:shotHold];

    UIFont *subFont = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    self.btnCut   = [self makeKeyButton:@"^X"  color:keyBg font:subFont action:@selector(tapCut)];
    self.btnUndo  = [self makeKeyButton:@"^Z"  color:keyBg font:subFont action:@selector(tapUndo)];
    self.btnAll   = [self makeKeyButton:@"^A"  color:keyBg font:subFont action:@selector(tapSelectAll)];
    UIButton *btnTab        = [self makeKeyButton:@"Tab" color:keyBg font:subFont action:@selector(tapTab)];
    UIButton *btnEsc        = [self makeKeyButton:@"Esc" color:keyBg font:subFont action:@selector(tapEsc)];
    UIButton *btnShiftEnter = [self makeKeyButton:@"⇧↵"  color:indigoBg font:[UIFont systemFontOfSize:13 weight:UIFontWeightBold] action:@selector(tapShiftEnter)];
    UIButton *btnEnter      = [self makeKeyButton:@"↵"   color:keyBg font:[UIFont systemFontOfSize:14 weight:UIFontWeightBold] action:@selector(tapEnter)];

    if (!self.verticalLayout) {
        // Horizontal Compact Dock: 2 hàng siêu gọn (6 nút chính + 7 phím tắt)
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[scrollUpBtn, scrollDownBtn, self.btnCopy, self.btnPaste, self.btnShot, self.btnKeyboard] height:35 spacing:4.0]];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[self.btnCut, self.btnUndo, self.btnAll, btnTab, btnEsc, btnShiftEnter, btnEnter] height:28 spacing:4.0]];
    } else {
        // Vertical Compact Strip
        self.btnCopy.titleLabel.font = [UIFont monospacedSystemFontOfSize:12.5 weight:UIFontWeightBold];
        self.btnPaste.titleLabel.font = [UIFont monospacedSystemFontOfSize:12.5 weight:UIFontWeightBold];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[scrollUpBtn, scrollDownBtn] height:34 spacing:5.0]];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[self.btnCopy, self.btnPaste] height:30 spacing:5.0]];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[self.btnKeyboard, self.btnShot] height:28 spacing:5.0]];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[self.btnCut, self.btnUndo] height:26 spacing:5.0]];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[self.btnAll, btnEsc] height:26 spacing:5.0]];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[btnTab, btnShiftEnter] height:26 spacing:5.0]];
        [self.expandedStack addArrangedSubview:[self makeRowWithViews:@[btnEnter] height:26 spacing:5.0]];
    }

    // 3. Collapsible Settings Drawer (ẩn mặc định để nút chính gọn gàng, bấm ⚙ để mở)
    UIFont *uFont = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    self.modToggleBtn = [self makeKeyButton:@"⌃ Win" color:utilBg font:uFont action:@selector(toggleModifierMode)];
    self.shotModeBtn  = [self makeKeyButton:[self currentShotModeTitle] color:utilBg font:uFont action:@selector(toggleScreenshotMode)];
    self.invertBtn    = [self makeKeyButton:@"⇅ Cuộn" color:utilBg font:uFont action:@selector(toggleInvertScroll)];
    self.keyModeBtn   = [self makeKeyButton:[self currentKeyModeTitle] color:utilBg font:[UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightSemibold] action:@selector(toggleKeyMode)];
    UIButton *inspectBtn = [self makeKeyButton:@"🔍" color:utilBg font:[UIFont systemFontOfSize:12] action:@selector(tapInspect)];

    UIStackView *drawer = [[UIStackView alloc] init];
    drawer.axis = UILayoutConstraintAxisVertical;
    drawer.spacing = 4.0;
    if (!self.verticalLayout) {
        [drawer addArrangedSubview:[self makeRowWithViews:@[self.modToggleBtn, self.shotModeBtn, self.invertBtn, self.keyModeBtn, inspectBtn] height:25 spacing:4.0]];
    } else {
        [drawer addArrangedSubview:[self makeRowWithViews:@[self.modToggleBtn, self.shotModeBtn] height:24 spacing:4.0]];
        [drawer addArrangedSubview:[self makeRowWithViews:@[self.invertBtn, self.keyModeBtn] height:24 spacing:4.0]];
        [drawer addArrangedSubview:[self makeRowWithViews:@[inspectBtn] height:24 spacing:4.0]];
    }
    drawer.hidden = !self.settingsExpanded;
    self.settingsContainer = drawer;
    [self.expandedStack addArrangedSubview:drawer];

    [self refreshShortcutLabels];
}

- (void)showFeedbackText:(NSString *)text {
    if (self.verticalLayout || !self.statusLabel) return;
    self.feedbackToken++;
    NSUInteger token = self.feedbackToken;
    self.statusLabel.text = text;
    self.statusLabel.textColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.65 alpha:1.0];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.feedbackToken != token) return;
        s.statusLabel.text = @"Kéo tự do";
        s.statusLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    });
}

- (void)applySizeAnimated:(BOOL)animated savePosition:(BOOL)savePos {
    CGSize targetSize = [self preferredPanelSize];
    CGFloat targetRadius = self.collapsed ? 22.0 : 15.0;
    CGFloat targetAlpha = self.collapsed ? 0.85 : 0.96;

    self.collapsedButton.hidden = !self.collapsed;
    self.expandedStack.hidden = self.collapsed;
    if (self.collapsed) {
        [self.blurView.contentView bringSubviewToFront:self.collapsedButton];
    }
    self.layer.borderWidth = self.collapsed ? 1.2 : 0.8;
    self.layer.borderColor = self.collapsed
        ? [[UIColor colorWithRed:0.20 green:0.65 blue:1.0 alpha:0.85] CGColor]
        : [[UIColor colorWithWhite:1.0 alpha:0.20] CGColor];

    void (^apply)(void) = ^{
        CGPoint oldCenter = self.center;
        CGRect f = self.frame;
        f.size = targetSize;
        self.frame = f;
        if (oldCenter.x > 1.0 || oldCenter.y > 1.0) {
            self.center = oldCenter;
        }
        self.layer.cornerRadius = targetRadius;
        self.alpha = targetAlpha;
        [self layoutIfNeeded];
        if (self.onPositionChanged) self.onPositionChanged(savePos);
    };

    if (animated) {
        [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0.6 options:UIViewAnimationOptionCurveEaseInOut animations:apply completion:nil];
    } else {
        apply();
    }
}

#pragma mark - Scroll Hold Wiring

- (void)wireScrollHoldButton:(UIButton *)btn isUp:(BOOL)isUp {
    btn.tag = isUp ? 1 : 2;
    [btn addTarget:self action:@selector(scrollTouchDown:) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(scrollTouchEnd:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
}

- (void)scrollTouchDown:(UIButton *)sender {
    [self.haptic impactOccurred];
    BOOL isUp = (sender.tag == 1);
    self.holdingScrollUp = isUp;
    [self showFeedbackText:isUp ? @"▲ Cuộn lên" : @"▼ Cuộn xuống"];
    [[ADInputBridge shared] beginContinuousScrollUp:isUp];

    [self.scrollHoldTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.scrollHoldTimer = [NSTimer scheduledTimerWithTimeInterval:kADScrollTickSec repeats:YES block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { [timer invalidate]; return; }
        [[ADInputBridge shared] stepContinuousScrollUp:strongSelf.holdingScrollUp];
    }];
}

- (void)scrollTouchEnd:(UIButton *)sender {
    [self.scrollHoldTimer invalidate];
    self.scrollHoldTimer = nil;
    [[ADInputBridge shared] endContinuousScroll];
}

#pragma mark - Shortcut Actions

- (UIKeyModifierFlags)activePrimaryModifier {
    return [ADInputBridge shared].useCommandModifier ? UIKeyModifierCommand : UIKeyModifierControl;
}

- (void)sendKey:(UIKeyboardHIDUsage)code input:(NSString *)ch mods:(UIKeyModifierFlags)mods label:(NSString *)label {
    [self.haptic impactOccurred];
    __weak typeof(self) weakSelf = self;
    [[ADInputBridge shared] sendShortcutKeyCode:code input:ch modifiers:mods completion:^(BOOL handled, NSString *route) {
        NSString *msg = handled ? [NSString stringWithFormat:@"✓ %@", label] : @"Chưa vào phiên";
        [weakSelf showFeedbackText:msg];
    }];
}

- (void)tapCopy      { [self sendKey:UIKeyboardHIDUsageKeyboardC input:@"c" mods:[self activePrimaryModifier] label:@"Copy"]; }
- (void)tapPaste     { [self sendKey:UIKeyboardHIDUsageKeyboardV input:@"v" mods:[self activePrimaryModifier] label:@"Paste"]; }
- (void)tapCut       { [self sendKey:UIKeyboardHIDUsageKeyboardX input:@"x" mods:[self activePrimaryModifier] label:@"Cut"]; }
- (void)tapUndo      { [self sendKey:UIKeyboardHIDUsageKeyboardZ input:@"z" mods:[self activePrimaryModifier] label:@"Undo"]; }
- (void)tapSelectAll { [self sendKey:UIKeyboardHIDUsageKeyboardA input:@"a" mods:[self activePrimaryModifier] label:@"Select All"]; }
- (void)tapEsc        { [self sendKey:UIKeyboardHIDUsageKeyboardEscape input:UIKeyInputEscape mods:0 label:@"Esc"]; }
- (void)tapTab        { [self sendKey:UIKeyboardHIDUsageKeyboardTab input:@"\t" mods:0 label:@"Tab"]; }
- (void)tapEnter      { [self sendKey:UIKeyboardHIDUsageKeyboardReturnOrEnter input:@"\r" mods:0 label:@"Enter"]; }
- (void)tapShiftEnter { [self sendKey:UIKeyboardHIDUsageKeyboardReturnOrEnter input:@"\r" mods:UIKeyModifierShift label:@"⇧↵ Xuống dòng"]; }

- (void)fireScreenshotMode:(NSInteger)mode {
    if ([ADInputBridge shared].useCommandModifier) {
        // macOS: Cmd+Shift+4 (chụp vùng) / Cmd+Shift+5 (chụp & quay)
        UIKeyModifierFlags mods = UIKeyModifierCommand | UIKeyModifierShift;
        if (mode == 2) {
            [self sendKey:UIKeyboardHIDUsageKeyboard5 input:@"5" mods:mods label:@"📷 ⌘⇧5"];
        } else {
            [self sendKey:UIKeyboardHIDUsageKeyboard4 input:@"4" mods:mods label:@"📷 ⌘⇧4"];
        }
        return;
    }

    // Windows 11:
    //   mode 0 = PrintScreen (mở thẳng Snipping Tool chụp ảnh — KHÔNG dùng phím Win nên không bao giờ bật Start Menu!)
    //   mode 1 = Win+Shift+S (tách nhịp raw scan code — chụp ảnh Snipping Tool)
    //   mode 2 = Win+Shift+R (tách nhịp raw scan code — quay màn hình)
    if (mode == 0) {
        [self sendKey:UIKeyboardHIDUsageKeyboardPrintScreen input:@"" mods:0 label:@"📷 PrintScreen"];
    } else if (mode == 1) {
        [self sendKey:UIKeyboardHIDUsageKeyboardS input:@"" mods:(UIKeyModifierCommand | UIKeyModifierShift) label:@"📷 Win⇧S"];
    } else {
        [self sendKey:UIKeyboardHIDUsageKeyboardR input:@"" mods:(UIKeyModifierCommand | UIKeyModifierShift) label:@"📷 Win⇧R"];
    }
}

- (void)tapScreenshot {
    [self fireScreenshotMode:[ADInputBridge shared].screenshotMode];
}

- (void)longPressScreenshot:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        NSInteger alt = ([ADInputBridge shared].screenshotMode == 0) ? 1 : 0;
        [self fireScreenshotMode:alt];
    }
}

- (void)toggleScreenshotMode {
    [self.haptic impactOccurred];
    ADInputBridge *b = [ADInputBridge shared];
    b.screenshotMode = (b.screenshotMode + 1) % 3;
    [[NSUserDefaults standardUserDefaults] setInteger:b.screenshotMode forKey:kPrefShotMode];
    [self refreshShortcutLabels];
    NSArray<NSString *> *msgs = @[@"📷: PrintScreen", @"📷: Win+Shift+S", @"📷: Win+Shift+R"];
    [self showFeedbackText:msgs[b.screenshotMode]];
}

- (void)tapKeyboardToggle {
    [self.haptic impactOccurred];
    NSInteger res = [[ADInputBridge shared] toggleRemoteKeyboard];
    if (res == 1) {
        [self showFeedbackText:@"⌨ Mở bàn phím"];
    } else if (res == 0) {
        [self showFeedbackText:@"⌨ Ẩn bàn phím"];
    } else {
        [self showFeedbackText:@"Chưa vào phiên"];
    }
}

- (void)toggleLayoutMode {
    [self.haptic impactOccurred];
    self.verticalLayout = !self.verticalLayout;
    [[NSUserDefaults standardUserDefaults] setBool:self.verticalLayout forKey:kPrefVerticalLayout];
    [self rebuildExpandedUI];
    [self applySizeAnimated:YES savePosition:YES];
}

- (void)toggleSettingsDrawer {
    [self.haptic impactOccurred];
    self.settingsExpanded = !self.settingsExpanded;
    self.settingsContainer.hidden = !self.settingsExpanded;
    self.settingsBtn.backgroundColor = self.settingsExpanded
        ? [UIColor colorWithRed:0.15 green:0.52 blue:0.95 alpha:0.65]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
    [self applySizeAnimated:YES savePosition:NO];
}

- (void)toggleModifierMode {
    [self.haptic impactOccurred];
    ADInputBridge *b = [ADInputBridge shared];
    b.useCommandModifier = !b.useCommandModifier;
    [[NSUserDefaults standardUserDefaults] setBool:b.useCommandModifier forKey:kPrefMacModifier];
    [self refreshShortcutLabels];
    [self showFeedbackText:b.useCommandModifier ? @"⌘ Mac Mode" : @"⌃ Win Mode"];
}

- (void)toggleInvertScroll {
    [self.haptic impactOccurred];
    ADInputBridge *b = [ADInputBridge shared];
    b.invertScroll = !b.invertScroll;
    [[NSUserDefaults standardUserDefaults] setBool:b.invertScroll forKey:kPrefInvertScroll];
    [self refreshShortcutLabels];
    [self showFeedbackText:b.invertScroll ? @"⇅ Đảo cuộn" : @"⇅ Cuộn chuẩn"];
}

- (void)toggleKeyMode {
    [self.haptic impactOccurred];
    ADInputBridge *b = [ADInputBridge shared];
    b.keyDispatchMode = (b.keyDispatchMode + 1) % 3;
    [[NSUserDefaults standardUserDefaults] setInteger:b.keyDispatchMode forKey:kPrefKeyMode];
    [self refreshShortcutLabels];
    NSArray<NSString *> *toasts = @[@"Mode: Core", @"Mode: Proc", @"Mode: Cmd"];
    [self showFeedbackText:toasts[b.keyDispatchMode]];
}

- (void)tapInspect {
    [self.haptic impactOccurred];
    NSString *report = [[ADInputBridge shared] dumpRuntimeHierarchy];
    UIPasteboard.generalPasteboard.string = report ?: @"";
    [self showFeedbackText:@"✓ Copied Log"];

    UIWindow *win = [[ADInputBridge shared] anyDeskMainWindow];
    UIViewController *topVC = win.rootViewController;
    while (topVC.presentedViewController) {
        topVC = topVC.presentedViewController;
    }
    if (topVC) {
        NSString *preview = report.length > 900 ? [[report substringToIndex:900] stringByAppendingString:@"\n...(đã copy bản đầy đủ)..."] : report;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"AnyDesk Inspector (Đã copy)"
                                                                       message:preview
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleCancel handler:nil]];
        [topVC presentViewController:alert animated:YES completion:nil];
    }
}

#pragma mark - Collapse / Expand & Free 360° Dragging

- (void)toggleCollapseTapped {
    [self.haptic impactOccurred];
    [self setCollapsed:!self.collapsed animated:YES];
}

- (void)setCollapsed:(BOOL)collapsed animated:(BOOL)animated {
    _collapsed = collapsed;
    [[NSUserDefaults standardUserDefaults] setBool:collapsed forKey:kPrefCollapsed];
    [self applySizeAnimated:animated savePosition:NO];
}

- (void)handleDrag:(UIPanGestureRecognizer *)gr {
    UIView *container = self.superview;
    if (!container) return;

    if (gr.state == UIGestureRecognizerStateBegan) {
        [self scrollTouchEnd:nil];
        self.alpha = 1.0;
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGPoint delta = [gr translationInView:container];
        CGPoint c = self.center;
        c.x += delta.x;
        c.y += delta.y;
        self.center = c;
        [gr setTranslation:CGPointZero inView:container];
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            if (self.onPositionChanged) self.onPositionChanged(YES);
            self.alpha = self.collapsed ? 0.72 : 0.96;
        } completion:nil];
    }
}

@end

// ============================================================================
// 6. DIRECT KEY-WINDOW OVERLAY MANAGER (FREE POSITIONING ANYWHERE ON SCREEN)
// ============================================================================

static ADFloatingPanelView *gPanelView = nil;
static BOOL gPanelPositioned = NO;
static CGSize gLastWindowSize = {0, 0};
static CGFloat gKeyboardVisibleHeight = 0.0;

static void ADHSnapPanelInWindow(UIWindow *win, BOOL restoreSaved) {
    if (!gPanelView || !win) return;
    CGRect bounds = win.bounds;
    if (bounds.size.width < 120.0 || bounds.size.height < 120.0) return;

    BOOL rotated = (gLastWindowSize.width > 0 &&
                    (fabs(bounds.size.width - gLastWindowSize.width) > 2.0 ||
                     fabs(bounds.size.height - gLastWindowSize.height) > 2.0));
    gLastWindowSize = bounds.size;

    UIEdgeInsets safe = win.safeAreaInsets;
    CGFloat margin = 6.0;
    CGRect f = gPanelView.frame;

    CGFloat effectiveBottom = MAX(safe.bottom, gKeyboardVisibleHeight);
    CGFloat minX = safe.left + margin;
    CGFloat maxX = MAX(minX, bounds.size.width - safe.right - f.size.width - margin);
    CGFloat minY = safe.top + margin;
    CGFloat maxY = MAX(minY, bounds.size.height - effectiveBottom - f.size.height - margin);

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat x = 0;
    CGFloat y = 0;

    if (restoreSaved || !gPanelPositioned || rotated) {
        // Mặc định: căn giữa ngang (0.50) và nằm gọn ở dải đen bên dưới màn hình PC (0.90)
        CGFloat xRatio = ([ud objectForKey:kPrefPosXRatio] != nil) ? [ud doubleForKey:kPrefPosXRatio] : 0.50;
        CGFloat yRatio = ([ud objectForKey:kPrefPosYRatio] != nil) ? [ud doubleForKey:kPrefPosYRatio] : 0.90;
        CGFloat fullMaxY = MAX(minY, bounds.size.height - safe.bottom - f.size.height - margin);
        x = minX + (maxX - minX) * MAX(0.0, MIN(1.0, xRatio));
        y = minY + (fullMaxY - minY) * MAX(0.0, MIN(1.0, yRatio));
        y = MAX(minY, MIN(maxY, y));
        gPanelPositioned = YES;
    } else {
        // Giữ nguyên đúng chỗ user vừa thả tay (không ép dính mép trái/phải!), tự tránh bàn phím iOS nếu đang mở
        x = MAX(minX, MIN(maxX, f.origin.x));
        y = MAX(minY, MIN(maxY, f.origin.y));
    }

    gPanelView.frame = CGRectMake(x, y, f.size.width, f.size.height);
}

static void ADHSavePanelPosition(UIWindow *win) {
    if (!gPanelView || !win) return;
    CGRect bounds = win.bounds;
    if (bounds.size.width < 120.0 || bounds.size.height < 120.0) return;

    UIEdgeInsets safe = win.safeAreaInsets;
    CGFloat margin = 6.0;
    CGRect f = gPanelView.frame;

    CGFloat minX = safe.left + margin;
    CGFloat maxX = MAX(minX, bounds.size.width - safe.right - f.size.width - margin);
    CGFloat minY = safe.top + margin;
    CGFloat maxY = MAX(minY, bounds.size.height - safe.bottom - f.size.height - margin);

    CGFloat x = MAX(minX, MIN(maxX, f.origin.x));
    CGFloat y = MAX(minY, MIN(maxY, f.origin.y));
    gPanelView.frame = CGRectMake(x, y, f.size.width, f.size.height);

    CGFloat xRatio = (maxX > minX) ? ((x - minX) / (maxX - minX)) : 0.50;
    CGFloat yRatio = (maxY > minY) ? ((y - minY) / (maxY - minY)) : 0.90;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:xRatio forKey:kPrefPosXRatio];
    [ud setDouble:yRatio forKey:kPrefPosYRatio];
}

static void ADHAttachFloatingPanelIfNeeded(void) {
    UIWindow *win = [[ADInputBridge shared] anyDeskMainWindow];
    if (!win) return;

    if (!gPanelView) {
        gPanelView = [[ADFloatingPanelView alloc] init];
        gPanelView.onPositionChanged = ^(BOOL saveNow) {
            UIWindow *w = (UIWindow *)gPanelView.superview;
            if ([w isKindOfClass:[UIWindow class]]) {
                if (saveNow) {
                    ADHSavePanelPosition(w);
                } else {
                    ADHSnapPanelInWindow(w, NO);
                }
            }
        };
    }

    if (gPanelView.superview != win) {
        [gPanelView removeFromSuperview];
        [win addSubview:gPanelView];
        ADHSnapPanelInWindow(win, YES);
        ADHLog(@"[INIT] ADFloatingPanelView attached directly to %@ (%@)",
               NSStringFromClass([win class]), NSStringFromCGRect(win.bounds));
    } else if (!gPanelPositioned) {
        ADHSnapPanelInWindow(win, YES);
    }

    [win bringSubviewToFront:gPanelView];
}

// ============================================================================
// 7. PURE OBJC RUNTIME SWIZZLING (ZERO CydiaSubstrate / libsubstrate DEPENDENCY)
//    Đảm bảo dyld load 100% trên mọi biến thể Dopamine RootHide / Bootstrap / TrollFools
// ============================================================================

static void ADHSwizzle(Class cls, SEL origSel, SEL swizSel) {
    if (!cls) return;
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizMethod = class_getInstanceMethod(cls, swizSel);
    if (!swizMethod) return;
    if (class_addMethod(cls, origSel, method_getImplementation(swizMethod), method_getTypeEncoding(swizMethod))) {
        if (origMethod) {
            class_replaceMethod(cls, swizSel, method_getImplementation(origMethod), method_getTypeEncoding(origMethod));
        }
    } else if (origMethod) {
        method_exchangeImplementations(origMethod, swizMethod);
    }
}

@interface UIWindow (ADHOverlay)
- (void)adh_makeKeyAndVisible;
- (void)adh_didAddSubview:(UIView *)subview;
- (void)adh_layoutSubviews;
@end

@implementation UIWindow (ADHOverlay)

- (void)adh_makeKeyAndVisible {
    [self adh_makeKeyAndVisible];
    if (self.windowLevel == UIWindowLevelNormal) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ADHAttachFloatingPanelIfNeeded();
        });
    }
}

- (void)adh_didAddSubview:(UIView *)subview {
    [self adh_didAddSubview:subview];
    if (gPanelView && gPanelView.superview == self && subview != gPanelView) {
        [self bringSubviewToFront:gPanelView];
    }
}

- (void)adh_layoutSubviews {
    [self adh_layoutSubviews];
    if (gPanelView && gPanelView.superview == self) {
        ADHSnapPanelInWindow(self, !gPanelPositioned);
        [self bringSubviewToFront:gPanelView];
    }
}

@end

@interface UIViewController (ADHOverlay)
- (void)adh_viewDidAppear:(BOOL)animated;
@end

@implementation UIViewController (ADHOverlay)

- (void)adh_viewDidAppear:(BOOL)animated {
    [self adh_viewDidAppear:animated];
    dispatch_async(dispatch_get_main_queue(), ^{
        ADHAttachFloatingPanelIfNeeded();
    });
}

@end

@interface UIResponder (ADHInputCapture)
- (void)adh_pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event;
@end

@implementation UIResponder (ADHInputCapture)

- (void)adh_pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (![event isKindOfClass:[ADHPressesEventProxy class]]) {
        [ADInputBridge shared].capturedInputResponder = self;
    }
    [self adh_pressesBegan:presses withEvent:event];
}

@end

@interface UIPanGestureRecognizer (ADHScrollCapture)
- (void)adh_setMinimumNumberOfTouches:(NSUInteger)minTouches;
- (UIGestureRecognizerState)adh_state;
- (CGPoint)adh_translationInView:(UIView *)view;
- (void)adh_setTranslation:(CGPoint)translation inView:(UIView *)view;
- (CGPoint)adh_velocityInView:(UIView *)view;
- (CGPoint)adh_locationInView:(UIView *)view;
- (CGPoint)adh_locationOfTouch:(NSUInteger)touchIndex inView:(UIView *)view;
- (NSUInteger)adh_numberOfTouches;
@end

@implementation UIPanGestureRecognizer (ADHScrollCapture)

- (void)adh_setMinimumNumberOfTouches:(NSUInteger)minTouches {
    [self adh_setMinimumNumberOfTouches:minTouches];
    if (minTouches == 2 && ![self.view isKindOfClass:[UIScrollView class]]) {
        [ADInputBridge shared].capturedScrollPan = self;
    }
}

- (UIGestureRecognizerState)adh_state {
    if (gADScrollOverrideActive && self == gADScrollOverrideTarget) {
        return gADScrollOverrideState;
    }
    return [self adh_state];
}

- (CGPoint)adh_translationInView:(UIView *)view {
    if (gADScrollOverrideActive && self == gADScrollOverrideTarget) {
        return gADScrollOverrideTranslation;
    }
    return [self adh_translationInView:view];
}

- (void)adh_setTranslation:(CGPoint)translation inView:(UIView *)view {
    if (gADScrollOverrideActive && self == gADScrollOverrideTarget) {
        gADScrollOverrideTranslation = translation;
        return;
    }
    [self adh_setTranslation:translation inView:view];
}

- (CGPoint)adh_velocityInView:(UIView *)view {
    if (gADScrollOverrideActive && self == gADScrollOverrideTarget) {
        return gADScrollOverrideVelocity;
    }
    return [self adh_velocityInView:view];
}

- (CGPoint)adh_locationInView:(UIView *)view {
    if (gADScrollOverrideActive && self == gADScrollOverrideTarget) {
        return gADScrollOverrideLocation;
    }
    return [self adh_locationInView:view];
}

- (CGPoint)adh_locationOfTouch:(NSUInteger)touchIndex inView:(UIView *)view {
    if (gADScrollOverrideActive && self == gADScrollOverrideTarget) {
        CGFloat dx = (touchIndex == 0) ? -22.0 : (touchIndex == 1 ? 22.0 : 0.0);
        return CGPointMake(gADScrollOverrideLocation.x + dx, gADScrollOverrideLocation.y);
    }
    return [self adh_locationOfTouch:touchIndex inView:view];
}

- (NSUInteger)adh_numberOfTouches {
    if (gADScrollOverrideActive && self == gADScrollOverrideTarget) {
        return gADScrollOverrideTouches;
    }
    return [self adh_numberOfTouches];
}

@end

// Hook runtime vào RemoteDeskRenderViewController.submitMouse:point:wheel: để theo dõi tọa độ chuột thật + wheel
static void (*gOrigSubmitMouse)(id, SEL, int, CGPoint, short) = NULL;
static void ADH_submitMouse(id self, SEL _cmd, int buttons, CGPoint point, short wheel) {
    if (!gADDispatchingSyntheticScroll && wheel == 0 && (point.x > 1.0 || point.y > 1.0)) {
        gADLastRealMousePoint = point;
        gADHasRealMousePoint = YES;
    }
    if (wheel != 0) {
        gADLastScrollHitSubmitMouse = YES;
        gADLastSubmitMouseWheel = wheel;
        gADLastSubmittedScrollPoint = point;
    }
    if (gOrigSubmitMouse) gOrigSubmitMouse(self, _cmd, buttons, point, wheel);
}

static void (*gOrigInjectKeyCode)(id, SEL, int, void *, BOOL) = NULL;
static void ADH_injectKeyCode(id self, SEL _cmd, int code, void *area, BOOL isUp) {
    [ADInputBridge shared].capturedKeyboardHelper = self;
    if (area != NULL) [ADInputBridge shared].capturedDrawingArea = area;
    if (!isUp && code != 0) {
        gADLastInjectedKeyCode = code;
    }
    if (gOrigInjectKeyCode) gOrigInjectKeyCode(self, _cmd, code, area, isUp);
}

static void ADHInstallAnyDeskClassHooks(void) {
    Class remoteCls = NSClassFromString(@"RemoteDeskRenderViewController");
    if (remoteCls) {
        SEL sel = NSSelectorFromString(@"submitMouse:point:wheel:");
        Method m = class_getInstanceMethod(remoteCls, sel);
        if (m && !gOrigSubmitMouse) {
            gOrigSubmitMouse = (void (*)(id, SEL, int, CGPoint, short))method_setImplementation(m, (IMP)ADH_submitMouse);
        }
    }
    Class kbCls = NSClassFromString(@"KeyboardHelper");
    if (kbCls) {
        SEL sel = NSSelectorFromString(@"injectKeyCode:onDrawingArea:isUp:");
        Method m = class_getInstanceMethod(kbCls, sel);
        if (m && !gOrigInjectKeyCode) {
            gOrigInjectKeyCode = (void (*)(id, SEL, int, void *, BOOL))method_setImplementation(m, (IMP)ADH_injectKeyCode);
        }
    }
}

static NSTimer *gAttachWatchdogTimer = nil;

static void ADHStartWatchdogTimer(void) {
    if (gAttachWatchdogTimer) return;
    gAttachWatchdogTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        if (!gPanelView || !gPanelView.window || gPanelView.hidden) {
            ADHAttachFloatingPanelIfNeeded();
        } else if (gPanelView.superview) {
            [gPanelView.superview bringSubviewToFront:gPanelView];
        }
    }];
}

__attribute__((constructor))
static void ADHConstructor(void) {
    @autoreleasepool {
        NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSString *procName = NSProcessInfo.processInfo.processName ?: @"";

        BOOL isAnyDesk =
            [bundleID.lowercaseString containsString:@"anydesk"] ||
            [procName.lowercaseString containsString:@"anydesk"];

        if (!isAnyDesk) {
            return;
        }

        ADHLog(@"[CTOR] AnyDeskHelper (zero-substrate) loaded in bundle=%@ process=%@ pid=%d",
               bundleID, procName, NSProcessInfo.processInfo.processIdentifier);

        ADHSwizzle([UIWindow class], @selector(makeKeyAndVisible), @selector(adh_makeKeyAndVisible));
        ADHSwizzle([UIWindow class], @selector(didAddSubview:), @selector(adh_didAddSubview:));
        ADHSwizzle([UIWindow class], @selector(layoutSubviews), @selector(adh_layoutSubviews));
        ADHSwizzle([UIViewController class], @selector(viewDidAppear:), @selector(adh_viewDidAppear:));
        ADHSwizzle([UIResponder class], @selector(pressesBegan:withEvent:), @selector(adh_pressesBegan:withEvent:));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(setMinimumNumberOfTouches:), @selector(adh_setMinimumNumberOfTouches:));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(state), @selector(adh_state));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(translationInView:), @selector(adh_translationInView:));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(setTranslation:inView:), @selector(adh_setTranslation:inView:));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(velocityInView:), @selector(adh_velocityInView:));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(locationInView:), @selector(adh_locationInView:));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(locationOfTouch:inView:), @selector(adh_locationOfTouch:inView:));
        ADHSwizzle([UIPanGestureRecognizer class], @selector(numberOfTouches), @selector(adh_numberOfTouches));
        ADHInstallAnyDeskClassHooks();

        dispatch_async(dispatch_get_main_queue(), ^{
            ADHStartWatchdogTimer();
            ADHAttachFloatingPanelIfNeeded();
        });

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            ADHStartWatchdogTimer();
            ADHAttachFloatingPanelIfNeeded();
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            ADHAttachFloatingPanelIfNeeded();
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillShowNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            CGRect kbFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
            NSTimeInterval dur = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
            if (dur <= 0.0) dur = 0.25;
            gKeyboardVisibleHeight = kbFrame.size.height;
            UIWindow *win = (UIWindow *)gPanelView.superview;
            if ([win isKindOfClass:[UIWindow class]]) {
                [UIView animateWithDuration:dur animations:^{
                    ADHSnapPanelInWindow(win, NO);
                }];
                [win bringSubviewToFront:gPanelView];
            }
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillHideNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            NSTimeInterval dur = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
            if (dur <= 0.0) dur = 0.25;
            gKeyboardVisibleHeight = 0.0;
            UIWindow *win = (UIWindow *)gPanelView.superview;
            if ([win isKindOfClass:[UIWindow class]]) {
                [UIView animateWithDuration:dur animations:^{
                    ADHSnapPanelInWindow(win, YES);
                }];
            }
        }];
    }
}