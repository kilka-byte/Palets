// PLWindowManager.m
// Архитектура: два независимых окна UIKit.
//  - окно оверлея (над панелью): плавающая иконка, блюр, зоны сброса; живёт только пока палец тянет иконку;
//  - окно Split View (под панелью): две живые сцены приложений + разделитель; живёт только пока открыт Split.
// В покое не существует ни одного окна, презентера или таймера: нулевая нагрузка.

#import "PLWindowManager.h"
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Константы

#define PL_SPLIT_LEVEL   (UIWindowLevelNormal + 99)   // ниже окна панели (+100): язычок остаётся доступен
#define PL_OVERLAY_LEVEL (UIWindowLevelNormal + 101)  // выше панели: иконка видна над всем

static const CGFloat kPLGap          = 8;     // тёмный зазор между окнами
static const CGFloat kPLWinCorner    = 20;    // радиус окон (continuous)
static const CGFloat kPLDivW         = 36;    // капсула разделителя
static const CGFloat kPLDivH         = 5;
static const CGFloat kPLDivHitW      = 160;   // зона касания шире капсулы: 5 pt пальцем не попасть
static const CGFloat kPLDivHitH      = 44;
static const CGFloat kPLEdgeCancel   = 36;    // у самого края подсветка пропадает (отмена)
static const CGFloat kPLCloseAt      = 0.85;  // свайп разделителя дальше этой доли закрывает окно
static const CGFloat kPLMinRatio     = 0.04;
static const CGFloat kPLSnapRange    = 0.03;
static const CGFloat kPLFloatScale   = 1.15;  // «приподнятая» иконка под пальцем
static const NSInteger kPLSceneTries = 40;    // ожидание сцены нового приложения: 40 × 0.08 с = 3.2 с
static const CGFloat kPLSnaps[3]     = {0.5, 0.65, 0.35}; // доли высоты верхнего окна

#pragma mark - Утилиты

// Безопасный геттер приватного объекта по имени
static id PLGet(id target, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    return [target respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(target, sel) : nil;
}

// Void-метод без аргументов, если он есть
static void PLCall(id target, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if ([target respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(target, sel);
}

// Генератор создаётся по событию: в покое Taptic Engine не удерживается
static void PLHaptic(UIImpactFeedbackStyle style) {
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:style] impactOccurred];
}

// Bundle id переднего приложения; nil на рабочем столе
static NSString *PLFrontBundleID(void) {
    id app = PLGet(UIApplication.sharedApplication, @"_accessibilityFrontMostApplication");
    NSString *bid = PLGet(app, @"bundleIdentifier");
    return bid.length ? bid : nil;
}

// Сцена приложения в FrontBoard. Сначала быстрый путь через SBApplication, затем перебор FBSceneManager
static id PLSceneForBundleID(NSString *bid) {
    Class ctlCls = objc_getClass("SBApplicationController");
    id ctl = [ctlCls respondsToSelector:@selector(sharedInstance)] ? ((id (*)(id, SEL))objc_msgSend)(ctlCls, @selector(sharedInstance)) : nil;
    SEL by = NSSelectorFromString(@"applicationWithBundleIdentifier:");
    id app = [ctl respondsToSelector:by] ? ((id (*)(id, SEL, id))objc_msgSend)(ctl, by, bid) : nil;
    id main = PLGet(app, @"mainScene");
    if ([main respondsToSelector:@selector(identifier)]) return main;

    Class cls = objc_getClass("FBSceneManager");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return nil;
    id mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
    SEL each = NSSelectorFromString(@"enumerateScenesWithBlock:");
    if (![mgr respondsToSelector:each]) return nil;
    __block id found = nil;
    void (^check)(id, BOOL *) = ^(id scene, BOOL *stop) {
        NSString *sid = PLGet(scene, @"identifier");
        if (![sid containsString:bid]) return;
        if (!found || [sid hasPrefix:@"sceneID:"]) found = scene; // предпочитаем основную сцену приложения
    };
    ((void (*)(id, SEL, id))objc_msgSend)(mgr, each, check);
    return found;
}

// UIScenePresenter: живое отображение сцены внутри нашего вью. Создаётся строго по одному на слот
static id PLCreatePresenter(id scene, NSString *ident) {
    id pm = PLGet(scene, @"uiPresentationManager");
    SEL make = NSSelectorFromString(@"createPresenterWithIdentifier:");
    if (![pm respondsToSelector:make]) return nil;
    id p = ((id (*)(id, SEL, id))objc_msgSend)(pm, make, ident);
    PLCall(p, @"activate");
    return p;
}

static UIView *PLPresenterView(id presenter) {
    id v = PLGet(presenter, @"presentationView");
    return [v isKindOfClass:UIView.class] ? v : nil;
}

// Полное освобождение презентера: без invalidate сцена продолжает рендериться в невидимый слой
static void PLDestroyPresenter(id presenter) {
    if (!presenter) return;
    PLCall(presenter, @"deactivate");
    PLCall(presenter, @"invalidate");
}

// Запуск приложения штатным способом SpringBoard, запасной путь через LaunchServices
static void PLLaunch(NSString *bid) {
    UIApplication *app = UIApplication.sharedApplication;
    SEL sel = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    if ([app respondsToSelector:sel]) {
        ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(app, sel, bid, NO);
        return;
    }
    id ws = PLGet(objc_getClass("LSApplicationWorkspace"), @"defaultWorkspace");
    SEL open = NSSelectorFromString(@"openApplicationWithBundleID:");
    if ([ws respondsToSelector:open]) ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, open, bid);
}

// Параметры сцены, которыми приложение узнаёт свой размер (FBSMutableSceneSettings / UIMutableApplicationSceneSettings)
static void PLApplySettings(id m, CGRect frame, UIEdgeInsets insets, BOOL foreground) {
    SEL sf = NSSelectorFromString(@"setFrame:");
    if ([m respondsToSelector:sf]) ((void (*)(id, SEL, CGRect))objc_msgSend)(m, sf, frame);
    SEL sg = NSSelectorFromString(@"setForeground:");
    if ([m respondsToSelector:sg]) ((void (*)(id, SEL, BOOL))objc_msgSend)(m, sg, foreground);
    SEL si = NSSelectorFromString(@"setSafeAreaInsetsPortrait:");
    if ([m respondsToSelector:si]) ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(m, si, insets);
    SEL so = NSSelectorFromString(@"setInterfaceOrientation:"); // Split работает только в портрете
    if ([m respondsToSelector:so]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(m, so, UIInterfaceOrientationPortrait);
}

#pragma mark - Геометрия Split View

typedef struct { CGRect top, gap, bottom; } PLSplitFrames;

// Верхнее окно уходит под вырез (получает safeArea.top), нижнее — под Home Bar (safeArea.bottom).
// ratio — доля верхнего окна от полезной высоты (без safeArea и зазора)
static PLSplitFrames PLSplitLayout(CGSize b, UIEdgeInsets s, CGFloat ratio) {
    CGFloat usable = MAX(1, b.height - s.top - s.bottom - kPLGap);
    PLSplitFrames f;
    f.top = CGRectMake(0, 0, b.width, s.top + usable * ratio);
    f.gap = CGRectMake(0, CGRectGetMaxY(f.top), b.width, kPLGap);
    f.bottom = CGRectMake(0, CGRectGetMaxY(f.gap), b.width, b.height - CGRectGetMaxY(f.gap));
    return f;
}

// Иконка приложения 64×64 для заглушки слота и матовой карточки-щита
static UIImageView *PLIconView(NSString *bid) {
    UIImage *icon = nil;
    if ([UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)])
        icon = ((UIImage *(*)(id, SEL, id, int, CGFloat))objc_msgSend)(UIImage.class, @selector(_applicationIconImageForBundleIdentifier:format:scale:), bid, 2, UIScreen.mainScreen.scale);
    UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
    iv.bounds = CGRectMake(0, 0, 64, 64); iv.layer.cornerRadius = 14.4; iv.layer.cornerCurve = kCACornerCurveContinuous; iv.clipsToBounds = YES;
    iv.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    return iv;
}

#pragma mark - Корневой контроллер окон менеджера

@interface PLWMRootViewController : UIViewController
@end

@implementation PLWMRootViewController
- (void)loadView { UIView *v = [UIView new]; v.backgroundColor = UIColor.clearColor; self.view = v; }
// Контракт UIKit: окна менеджера всегда портретные, координаты не пересчитываются
- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
@end

#pragma mark - PLDropOverlay

// Слой предпросмотра: блюр, текущее приложение (живой презентер), две зоны, плавающая иконка
@interface PLDropOverlay : UIView
@property (nonatomic, assign) PLDropZone zone;
@property (nonatomic, strong, nullable) id frontPresenter;
- (instancetype)initWithFrame:(CGRect)f safe:(UIEdgeInsets)safe frontPresenter:(nullable id)p
                         icon:(nullable UIImage *)icon iconSize:(CGFloat)sz showsZones:(BOOL)zones;
- (void)present;
- (void)moveFloatingTo:(CGPoint)p;
- (void)setZone:(PLDropZone)zone animated:(BOOL)animated;
- (nullable id)takeFrontPresenter;
- (void)dismissDropped:(BOOL)dropped completion:(void (^)(void))done;
- (void)tearDown;
@end

@implementation PLDropOverlay {
    UIVisualEffectView *_backdrop, *_mute;
    UIView *_frontHost, *_topZone, *_bottomZone;
    UIImageView *_floating;
    BOOL _zones;
}

static UIView *PLMakeZone(NSString *symbol) {
    UIView *z = [UIView new];
    z.layer.cornerRadius = 28; z.layer.cornerCurve = kCACornerCurveContinuous;
    z.layer.borderColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.9].CGColor; z.layer.borderWidth = 2;
    z.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.26];
    z.alpha = 0; z.transform = CGAffineTransformMakeScale(0.96, 0.96);
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:34 weight:UIImageSymbolWeightSemibold];
    UIImageView *g = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:c]];
    g.tintColor = UIColor.whiteColor; g.contentMode = UIViewContentModeCenter; g.tag = 1;
    [z addSubview:g];
    return z;
}

- (instancetype)initWithFrame:(CGRect)f safe:(UIEdgeInsets)s frontPresenter:(id)p
                         icon:(UIImage *)icon iconSize:(CGFloat)sz showsZones:(BOOL)zones {
    self = [super initWithFrame:f];
    if (!self) return nil;
    self.userInteractionEnabled = NO; // жест целиком принадлежит окну панели
    _zones = zones; _frontPresenter = p;
    CGSize b = f.size;

    // Нижний слой: блюр реального приложения (виден там, где копия приложения сдвинулась)
    _backdrop = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _backdrop.frame = self.bounds; _backdrop.alpha = 0;
    [self addSubview:_backdrop];

    // Живая копия текущего приложения: двигается и приглушается, пока палец над зоной
    _frontHost = [[UIView alloc] initWithFrame:self.bounds];
    _frontHost.clipsToBounds = YES; _frontHost.layer.cornerCurve = kCACornerCurveContinuous;
    UIView *pv = PLPresenterView(p);
    if (pv) { pv.frame = _frontHost.bounds; [_frontHost addSubview:pv]; }
    _mute = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    _mute.frame = _frontHost.bounds; _mute.alpha = 0;
    [_frontHost addSubview:_mute];
    [self addSubview:_frontHost];

    if (zones) {
        _topZone = PLMakeZone(@"rectangle.tophalf.inset.filled");
        _bottomZone = PLMakeZone(@"rectangle.bottomhalf.inset.filled");
        _topZone.frame = CGRectMake(12, s.top + 8, b.width - 24, b.height / 2 - s.top - 12);
        _bottomZone.frame = CGRectMake(12, b.height / 2 + 4, b.width - 24, b.height / 2 - s.bottom - 12);
        for (UIView *z in @[_topZone, _bottomZone]) {
            [self addSubview:z];
            [z viewWithTag:1].frame = z.bounds;
        }
    }

    // Иконка под пальцем: мягкая тень, shadowPath без offscreen-рендера
    _floating = [[UIImageView alloc] initWithImage:icon];
    _floating.bounds = CGRectMake(0, 0, sz, sz);
    _floating.backgroundColor = icon ? UIColor.clearColor : UIColor.systemGray4Color;
    _floating.layer.cornerRadius = sz * 0.225; _floating.layer.cornerCurve = kCACornerCurveContinuous;
    _floating.layer.shadowColor = UIColor.blackColor.CGColor; _floating.layer.shadowOpacity = 0.35;
    _floating.layer.shadowRadius = 12; _floating.layer.shadowOffset = CGSizeMake(0, 8);
    _floating.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_floating.bounds cornerRadius:sz * 0.225].CGPath;
    [self addSubview:_floating];
    return self;
}

- (void)present {
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.3 animations:^{ weakSelf.backdrop.alpha = 1; }];
    [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.62 initialSpringVelocity:0 options:0 animations:^{
        weakSelf.floating.transform = CGAffineTransformMakeScale(kPLFloatScale, kPLFloatScale);
    } completion:nil];
}
- (UIVisualEffectView *)backdrop { return _backdrop; }
- (UIImageView *)floating { return _floating; }

- (void)moveFloatingTo:(CGPoint)p { _floating.center = p; }

- (void)setZone:(PLDropZone)zone animated:(BOOL)animated {
    if (zone == _zone) return;
    _zone = zone;
    CGFloat h = self.bounds.size.height;
    CGAffineTransform t = CGAffineTransformIdentity;
    // Приложение уходит от зоны: над верхней — вниз, над нижней — вверх
    if (zone == PLDropZoneTop) t = CGAffineTransformConcat(CGAffineTransformMakeScale(0.9, 0.9), CGAffineTransformMakeTranslation(0, h * 0.24));
    if (zone == PLDropZoneBottom) t = CGAffineTransformConcat(CGAffineTransformMakeScale(0.9, 0.9), CGAffineTransformMakeTranslation(0, -h * 0.24));
    __weak typeof(self) weakSelf = self;
    void (^apply)(void) = ^{
        typeof(self) s = weakSelf; if (!s) return;
        s->_frontHost.transform = t;
        s->_frontHost.layer.cornerRadius = zone == PLDropZoneNone ? 0 : kPLWinCorner;
        s->_mute.alpha = zone == PLDropZoneNone ? 0 : 1;
        BOOL top = zone == PLDropZoneTop, bottom = zone == PLDropZoneBottom;
        s->_topZone.alpha = top ? 1 : 0; s->_topZone.transform = top ? CGAffineTransformIdentity : CGAffineTransformMakeScale(0.96, 0.96);
        s->_bottomZone.alpha = bottom ? 1 : 0; s->_bottomZone.transform = bottom ? CGAffineTransformIdentity : CGAffineTransformMakeScale(0.96, 0.96);
    };
    if (!animated) { apply(); return; }
    [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:apply completion:nil];
}
- (void)setZone:(PLDropZone)zone { [self setZone:zone animated:YES]; }

// Презентер уходит в Split View, оверлей больше им не владеет
- (id)takeFrontPresenter {
    id p = _frontPresenter; _frontPresenter = nil;
    [PLPresenterView(p) removeFromSuperview];
    return p;
}

- (void)dismissDropped:(BOOL)dropped completion:(void (^)(void))done {
    CGPoint target = _floating.center;
    if (dropped) target = CGPointMake(CGRectGetMidX(self.bounds), _zone == PLDropZoneTop ? self.bounds.size.height * 0.25 : self.bounds.size.height * 0.75);
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        typeof(self) s = weakSelf; if (!s) return;
        s->_floating.transform = CGAffineTransformMakeScale(dropped ? 0.7 : 0.8, dropped ? 0.7 : 0.8);
        s->_floating.center = target; s->_floating.alpha = 0;
        s.alpha = 0;
    } completion:^(BOOL f) { if (done) done(); }];
}

- (void)tearDown {
    PLDestroyPresenter(_frontPresenter); _frontPresenter = nil;
    [self removeFromSuperview];
}
@end

#pragma mark - Слот Split View

@interface PLSceneSlot : NSObject
@property (nonatomic, copy) NSString *bid;
@property (nonatomic, strong, nullable) id scene, presenter;
@property (nonatomic, strong) UIView *container;
@property (nonatomic, strong, nullable) UIView *presView;
@property (nonatomic, strong, nullable) UIImageView *placeholder;
@property (nonatomic, assign) CGSize sceneSize;
@property (nonatomic, assign) UIEdgeInsets sceneInsets;
@property (nonatomic, assign) CGSize lastPoke; // размер, который FrontBoard уже получил (для принудительной перерисовки)
@end
@implementation PLSceneSlot
@end

#pragma mark - PLWindowManager

@implementation PLWindowManager {
    // Drag
    UIWindow *_overlayWin;
    PLDropOverlay *_overlay;
    BOOL _dragging, _canSplit;
    NSString *_dragBID, *_dragFront;
    // Split
    UIWindow *_splitWin;
    NSMutableArray<PLSceneSlot *> *_slots;          // [0] верхний, [1] нижний; всегда не больше двух
    NSMutableDictionary<NSString *, PLSceneSlot *> *_managed; // sceneID -> слот (для хука FBScene)
    UIView *_divider;
    UIEdgeInsets _safe;
    CGFloat _ratio, _panStart, _lastSnap;
    BOOL _swapping, _closing, _lockHidden;
    UIView *_shield;            // матовая карточка поверх первого окна на время запуска второго
    NSUInteger _wakeSeq;        // уникальные идентификаторы пересозданных презентеров
    BOOL _microShift;           // на время одной отправки настроек frame сужается на 0.5 pt
    PLSceneSlot *_shieldSlot;
    NSUInteger _epoch; // инвалидирует отложенные ожидания сцены при закрытии Split
}

+ (instancetype)shared {
    static PLWindowManager *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [PLWindowManager new]; });
    return m;
}
- (instancetype)init {
    self = [super init];
    if (self) { _managed = [NSMutableDictionary dictionary]; _lastSnap = -1; }
    return self;
}
- (BOOL)dragActive { return _dragging; }
- (BOOL)splitActive { return _slots.count == 2; }
- (BOOL)hasManagedScenes { return _managed.count > 0; }

#pragma mark Окна

- (UIWindow *)makeWindowWithLevel:(UIWindowLevel)level {
    UIWindow *w = [[UIWindow alloc] initWithWindowScene:self.windowScene];
    w.windowLevel = level; w.backgroundColor = UIColor.clearColor;
    w.rootViewController = [PLWMRootViewController new];
    return w;
}

#pragma mark Drag & Drop

- (PLDropZone)zoneForPoint:(CGPoint)p size:(CGSize)b {
    if (p.x < kPLEdgeCancel || p.x > b.width - kPLEdgeCancel) return PLDropZoneNone; // у края = отмена
    return p.y < b.height / 2 ? PLDropZoneTop : PLDropZoneBottom;
}

- (BOOL)beginDragWithBundleID:(NSString *)bid icon:(UIImage *)icon iconSize:(CGFloat)size atPoint:(CGPoint)p {
    if (_dragging || !self.windowScene) return NO;
    _dragging = YES; _dragBID = [bid copy];
    _dragFront = PLFrontBundleID();
    id presenter = nil;
    _canSplit = NO;
    if (self.splitActive) {
        _canSplit = YES; // оба окна уже живые, второй презентер не нужен
    } else if (_dragFront.length && ![_dragFront isEqualToString:bid]) {
        // Живая копия переднего приложения: потом она становится одним из окон Split без повторного создания
        id scene = PLSceneForBundleID(_dragFront);
        presenter = scene ? PLCreatePresenter(scene, [@"com.ilka.palets.drag." stringByAppendingString:_dragFront]) : nil;
        _canSplit = presenter != nil;
    }
    _overlayWin = [self makeWindowWithLevel:PL_OVERLAY_LEVEL];
    _overlayWin.userInteractionEnabled = NO;
    _overlayWin.hidden = NO;
    [_overlayWin layoutIfNeeded];
    UIEdgeInsets safe = _overlayWin.safeAreaInsets;
    _overlay = [[PLDropOverlay alloc] initWithFrame:_overlayWin.bounds safe:safe frontPresenter:presenter
                                               icon:icon iconSize:size showsZones:_canSplit];
    [_overlayWin.rootViewController.view addSubview:_overlay];
    [_overlay moveFloatingTo:p];
    [_overlay present];
    PLHaptic(UIImpactFeedbackStyleMedium);
    return YES;
}

- (void)updateDragToPoint:(CGPoint)p {
    if (!_dragging || !_overlay) return;
    [_overlay moveFloatingTo:p];
    if (!_canSplit) return;
    PLDropZone z = [self zoneForPoint:p size:_overlay.bounds.size];
    if (z != _overlay.zone) { [_overlay setZone:z animated:YES]; if (z != PLDropZoneNone) PLHaptic(UIImpactFeedbackStyleLight); }
}

- (void)endDragAtPoint:(CGPoint)p cancelled:(BOOL)cancelled {
    if (!_dragging) return;
    _dragging = NO;
    PLDropOverlay *ov = _overlay; UIWindow *ow = _overlayWin;
    _overlay = nil; _overlayWin = nil;
    NSString *bid = _dragBID, *front = _dragFront; _dragBID = nil; _dragFront = nil;
    PLDropZone z = cancelled ? PLDropZoneNone : [self zoneForPoint:p size:ov.bounds.size];
    void (^dispose)(void) = ^{ [ov tearDown]; ow.hidden = YES; };

    if (z == PLDropZoneNone) { [ov dismissDropped:NO completion:dispose]; return; } // отмена: презентер выгружается в tearDown
    if (!_canSplit) { // рабочий стол или встраивание недоступно: стандартный запуск на весь экран
        PLLaunch(bid);
        [ov dismissDropped:NO completion:dispose];
        return;
    }
    PLHaptic(UIImpactFeedbackStyleRigid);
    [self dropBundleID:bid zone:z frontBundleID:front presenter:[ov takeFrontPresenter]];
    [ov dismissDropped:YES completion:dispose];
}

- (void)cancelDrag {
    if (!_dragging) return;
    [self endDragAtPoint:CGPointZero cancelled:YES];
}

#pragma mark Открытие Split View

- (void)dropBundleID:(NSString *)bid zone:(PLDropZone)zone frontBundleID:(NSString *)front presenter:(id)presenter {
    if (self.splitActive) { [self replaceSlotAtIndex:zone == PLDropZoneTop ? 0 : 1 withBundleID:bid]; return; }
    id frontScene = front ? PLSceneForBundleID(front) : nil;
    if (!frontScene || !presenter) { // встроить нечего: обычный запуск
        PLDestroyPresenter(presenter); PLLaunch(bid); return;
    }
    [self buildSplitWindow];
    PLSceneSlot *fs = [self slotForBundleID:front];
    fs.scene = frontScene; fs.presenter = presenter; fs.presView = PLPresenterView(presenter);
    if (fs.presView) [fs.container addSubview:fs.presView];
    PLSceneSlot *ns = [self slotForBundleID:bid];
    [self showPlaceholderInSlot:ns];
    _slots = [(zone == PLDropZoneTop ? @[ns, fs] : @[fs, ns]) mutableCopy];
    _ratio = 0.5; _lastSnap = -1; _closing = NO;
    UIView *root = _splitWin.rootViewController.view;
    for (PLSceneSlot *s in _slots) [root insertSubview:s.container belowSubview:_divider];
    [self applyLayout];
    // Передняя сцена регистрируется ДО запуска: хук FBScene не даст SpringBoard перевести её в фон
    [self commitLayout];
    [self beginShieldOverSlot:fs]; // снимок до запуска: SpringBoard на старте второго приложения красит первое чёрным
    PLLaunch(bid);
    [self awaitSceneForSlot:ns epoch:_epoch tries:kPLSceneTries];
    _splitWin.alpha = 0;
    [UIView animateWithDuration:0.28 animations:^{ self->_splitWin.alpha = 1; }];
}

// Замена одного окна при уже открытом Split: лимит двух живых сцен соблюдается (сначала выгрузка, потом создание)
- (void)replaceSlotAtIndex:(NSUInteger)idx withBundleID:(NSString *)bid {
    PLSceneSlot *old = _slots[idx], *other = _slots[1 - idx];
    if ([old.bid isEqualToString:bid] || [other.bid isEqualToString:bid]) return;
    [self releaseSlot:old foreground:NO];
    PLSceneSlot *ns = [self slotForBundleID:bid];
    [self showPlaceholderInSlot:ns];
    _slots[idx] = ns;
    [_splitWin.rootViewController.view insertSubview:ns.container belowSubview:_divider];
    [self applyLayout];
    [self beginShieldOverSlot:other];
    PLLaunch(bid);
    [self awaitSceneForSlot:ns epoch:_epoch tries:kPLSceneTries];
}

- (PLSceneSlot *)slotForBundleID:(NSString *)bid {
    PLSceneSlot *s = [PLSceneSlot new];
    s.bid = bid;
    UIView *c = [UIView new];
    c.backgroundColor = [UIColor colorWithWhite:0.11 alpha:1];
    c.clipsToBounds = YES; c.layer.cornerRadius = kPLWinCorner; c.layer.cornerCurve = kCACornerCurveContinuous;
    s.container = c;
    return s;
}

// Пока сцена нового приложения не создана, слот показывает его иконку
- (void)showPlaceholderInSlot:(PLSceneSlot *)s {
    UIImageView *iv = PLIconView(s.bid);
    s.placeholder = iv;
    [s.container addSubview:iv];
}

// Ожидание сцены: запуск приложения асинхронный, события создания сцены у нас нет.
// Единственная короткоживущая отложенная операция (максимум ~3 с, отменяется через epoch)
- (void)awaitSceneForSlot:(PLSceneSlot *)s epoch:(NSUInteger)ep tries:(NSInteger)n {
    if (ep != _epoch || ![_slots containsObject:s]) return;
    id scene = PLSceneForBundleID(s.bid);
    id pres = scene ? PLCreatePresenter(scene, [@"com.ilka.palets.split." stringByAppendingString:s.bid]) : nil;
    UIView *pv = PLPresenterView(pres);
    if (pv) {
        s.scene = scene; s.presenter = pres; s.presView = pv;
        pv.alpha = 0; [s.container insertSubview:pv atIndex:0];
        [self commitLayout]; // регистрирует сцену и задаёт размер её половины
        [self wakeFirstAfterEmbed];
        [UIView animateWithDuration:0.25 animations:^{ pv.alpha = 1; s.placeholder.alpha = 0; }
                         completion:^(BOOL f) { [s.placeholder removeFromSuperview]; s.placeholder = nil; }];
        return;
    }
    PLDestroyPresenter(pres);
    if (n <= 0) { [self dismissSplitAnimated:YES]; return; } // сцена не появилась: выходим, приложение осталось на весь экран
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf awaitSceneForSlot:s epoch:ep tries:n - 1];
    });
}

#pragma mark Окно Split View и разделитель

- (void)buildSplitWindow {
    _epoch++;
    _splitWin = [self makeWindowWithLevel:PL_SPLIT_LEVEL];
    _splitWin.backgroundColor = UIColor.blackColor; // тёмный зазор между окнами и фон под ними
    _splitWin.hidden = NO;
    [_splitWin layoutIfNeeded];
    _safe = _splitWin.safeAreaInsets;
    UIView *root = _splitWin.rootViewController.view;

    // Зона касания шире капсулы; внутри — стеклянная капсула 36×5
    _divider = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kPLDivHitW, kPLDivHitH)];
    _divider.backgroundColor = UIColor.clearColor;
    UIVisualEffect *fx = self.effectProvider ? self.effectProvider() : [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *cap = [[UIVisualEffectView alloc] initWithEffect:fx];
    cap.frame = CGRectMake((kPLDivHitW - kPLDivW) / 2, (kPLDivHitH - kPLDivH) / 2, kPLDivW, kPLDivH);
    cap.userInteractionEnabled = NO;
    cap.contentView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.28];
    if (self.shapeStyler) self.shapeStyler(cap, kPLDivH / 2);
    else { cap.clipsToBounds = YES; cap.layer.cornerRadius = kPLDivH / 2; cap.layer.cornerCurve = kCACornerCurveContinuous; }
    [_divider addSubview:cap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dividerPan:)];
    UITapGestureRecognizer *dt = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dividerDoubleTap:)];
    dt.numberOfTapsRequired = 2;
    [_divider addGestureRecognizer:pan]; [_divider addGestureRecognizer:dt];
    [root addSubview:_divider];
}

// Внешние края окон плоские (у статус-бара и Home Bar нет чёрных углов), скруглён только край у разделителя
- (void)applyCorners {
    if (_slots.count != 2) return;
    _slots[0].container.layer.maskedCorners = kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner; // верхнее: нижние углы
    _slots[1].container.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner; // нижнее: верхние углы
}

// Раскладка без анимации: вызывается и во время жеста
- (void)applyLayout {
    if (!_splitWin || _slots.count != 2) return;
    CGSize b = _splitWin.rootViewController.view.bounds.size;
    PLSplitFrames f = PLSplitLayout(b, _safe, _ratio);
    PLSceneSlot *t = _slots[0], *bm = _slots[1];
    [self applyCorners];
    t.container.transform = bm.container.transform = CGAffineTransformIdentity;
    t.container.frame = f.top; bm.container.frame = f.bottom;
    _divider.center = CGPointMake(b.width / 2, CGRectGetMidY(f.gap));
    [self anchorSlot:t atTop:YES]; [self anchorSlot:bm atTop:NO];
}

// Пока размер сцены не передан приложению, её картинка прижата к «своему» краю окна и просто обрезается:
// верхнее окно — по верху, нижнее — по низу. Это дешевле, чем пересчитывать интерфейс приложения на каждом кадре жеста
- (void)anchorSlot:(PLSceneSlot *)s atTop:(BOOL)top {
    UIView *v = s.presView; if (!v) return;
    CGSize sz = CGSizeEqualToSize(s.sceneSize, CGSizeZero) ? s.container.bounds.size : s.sceneSize;
    v.frame = CGRectMake(0, top ? 0 : s.container.bounds.size.height - sz.height, sz.width, sz.height);
    s.placeholder.center = CGPointMake(CGRectGetMidX(s.container.bounds), CGRectGetMidY(s.container.bounds));
}

// Фиксация раскладки: размеры и safeArea уходят в FBSMutableSceneSettings обеих сцен
- (void)commitLayout {
    for (NSUInteger i = 0; i < _slots.count; i++) {
        PLSceneSlot *s = _slots[i];
        s.sceneSize = s.container.bounds.size;
        s.sceneInsets = i == 0 ? UIEdgeInsetsMake(_safe.top, 0, 0, 0) : UIEdgeInsetsMake(0, 0, _safe.bottom, 0);
        [self anchorSlot:s atTop:i == 0];
        if (!s.scene) continue;
        NSString *sid = [s.scene identifier];
        if (sid) _managed[sid] = s;
        [self pokeScene:s];
    }
}

- (void)pokeScene:(PLSceneSlot *)s {
    if (!s.scene) return;
    void (^send)(void) = ^{
        id m = [[s.scene settings] mutableCopy];
        if (!m) return;
        [self adjustSettings:m forScene:s.scene]; // хук FBScene применяет то же самое, поэтому микро-сдвиг задаётся флагом
        [s.scene updateSettings:m withTransitionContext:nil completion:nil];
    };
    // FrontBoard отбрасывает updateSettings: без изменения frame, и процесс не перерисовывается.
    // Если размер не менялся, сначала отправляем frame на 0.5 pt уже, затем точный
    if (CGSizeEqualToSize(s.lastPoke, s.sceneSize)) { _microShift = YES; send(); _microShift = NO; }
    send();
    s.lastPoke = s.sceneSize;
}

// Хук FBScene прогоняет через этот метод каждое обновление настроек управляемой сцены,
// поэтому SpringBoard не может вернуть ей полный экран или отправить её в фон
- (BOOL)adjustSettings:(id)m forScene:(id)scene {
    PLSceneSlot *s = _managed[[scene identifier]];
    if (!s) return NO;
    PLApplySettings(m, CGRectMake(0, 0, s.sceneSize.width - (_microShift ? 0.5 : 0), s.sceneSize.height), s.sceneInsets, !_lockHidden); // при блокировке foreground не форсируем
    return YES;
}

// Сцена возвращается в обычный режим: полный экран, указанное состояние foreground, презентер уничтожен
- (void)releaseSlot:(PLSceneSlot *)s foreground:(BOOL)fg {
    id scene = s.scene;
    if (scene) {
        [_managed removeObjectForKey:[scene identifier]];
        id m = [[scene settings] mutableCopy];
        if (m) {
            CGSize full = UIScreen.mainScreen.bounds.size;
            PLApplySettings(m, CGRectMake(0, 0, full.width, full.height), _safe, fg);
            [scene updateSettings:m withTransitionContext:nil completion:nil];
        }
    }
    PLDestroyPresenter(s.presenter);
    [s.presView removeFromSuperview];
    [s.container removeFromSuperview];
    s.presenter = nil; s.scene = nil; s.presView = nil; s.placeholder = nil;
}

#pragma mark Жесты разделителя

- (void)dividerPan:(UIPanGestureRecognizer *)g {
    if (_swapping || _closing || _slots.count != 2) return;
    CGSize b = _splitWin.rootViewController.view.bounds.size;
    CGFloat usable = MAX(1, b.height - _safe.top - _safe.bottom - kPLGap);
    if (g.state == UIGestureRecognizerStateBegan) {
        _panStart = _ratio; _lastSnap = -1;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat r = MIN(1 - kPLMinRatio, MAX(kPLMinRatio, _panStart + [g translationInView:g.view.superview].y / usable));
        // Магнитная фиксация 50/50, 65/35, 35/65 с откликом Taptic Engine при «залипании»
        CGFloat hit = -1;
        for (int i = 0; i < 3; i++) if (fabs(r - kPLSnaps[i]) < kPLSnapRange) { hit = kPLSnaps[i]; break; }
        if (hit >= 0) { r = hit; if (hit != _lastSnap) PLHaptic(UIImpactFeedbackStyleLight); }
        _lastSnap = hit;
        _ratio = r;
        [self applyLayout];
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        if (_ratio > kPLCloseAt) [self closeSlotAtIndex:1];       // свайп вниз до упора: закрывается нижнее
        else if (_ratio < 1 - kPLCloseAt) [self closeSlotAtIndex:0];
        else [self commitLayout];                                  // размеры уходят в сцены один раз, а не каждый кадр
    }
}

// Двойной тап: окна меняются местами пружиной iPhone Duo. Окно сохраняет свой размер (ratio зеркалится)
- (void)dividerDoubleTap:(UITapGestureRecognizer *)g {
    if (_swapping || _closing || _slots.count != 2) return;
    _swapping = YES;
    PLHaptic(UIImpactFeedbackStyleMedium);
    PLSceneSlot *a = _slots[0], *b = _slots[1];
    CGFloat newRatio = 1 - _ratio;
    UIView *root = _splitWin.rootViewController.view;
    PLSplitFrames nf = PLSplitLayout(root.bounds.size, _safe, newRatio);

    // Сначала новая раскладка уходит в сцены: приложения перестраиваются под конечные размеры ДО анимации,
    // поэтому в конце жеста ничего не пересчитывается и скачка нет
    _slots = [@[b, a] mutableCopy]; _ratio = newRatio;
    [self applyCorners]; // окна поменялись местами: плоские и скруглённые края тоже
    b.sceneSize = nf.top.size;    b.sceneInsets = UIEdgeInsetsMake(_safe.top, 0, 0, 0);
    a.sceneSize = nf.bottom.size; a.sceneInsets = UIEdgeInsetsMake(0, 0, _safe.bottom, 0);
    b.presView.frame = CGRectMake(0, 0, b.sceneSize.width, b.sceneSize.height); // картинка сразу в конечном размере, контейнер её лишь обрезает
    a.presView.frame = CGRectMake(0, 0, a.sceneSize.width, a.sceneSize.height);
    [self pokeScene:b]; [self pokeScene:a]; // не commitLayout: он взял бы размеры из ещё не анимированных контейнеров

    [root bringSubviewToFront:a.container];
    [root bringSubviewToFront:_divider];
    __weak typeof(self) weakSelf = self;
    // Только center и bounds: ни transform, ни frame, поэтому пружина не борется сама с собой
    [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0 options:0 animations:^{
        a.container.bounds = CGRectMake(0, 0, nf.bottom.size.width, nf.bottom.size.height);
        a.container.center = CGPointMake(CGRectGetMidX(nf.bottom), CGRectGetMidY(nf.bottom));
        b.container.bounds = CGRectMake(0, 0, nf.top.size.width, nf.top.size.height);
        b.container.center = CGPointMake(CGRectGetMidX(nf.top), CGRectGetMidY(nf.top));
        [weakSelf setDividerCenterY:CGRectGetMidY(nf.gap)];
    } completion:^(BOOL f) {
        typeof(self) s = weakSelf; if (s) s->_swapping = NO; // раскладка и сцены уже в конечном состоянии
    }];
}
- (void)setDividerCenterY:(CGFloat)y { _divider.center = CGPointMake(_divider.center.x, y); }

#pragma mark Блокировка экрана и «пробуждение» окон

// Блокировка не закрывает Split: окно прячется, презентеры отдыхают, раскладка и пропорции сохраняются
- (void)handleDeviceLocked:(BOOL)locked {
    if (!_splitWin) return;
    if (locked) {
        if (_lockHidden) return;
        _lockHidden = YES; // с этого момента хук не удерживает сцены в foreground
        for (PLSceneSlot *s in _slots) PLCall(s.presenter, @"deactivate");
        _splitWin.hidden = YES;
        return;
    }
    if (!_lockHidden) return;
    _lockHidden = NO;
    _splitWin.hidden = NO;
    for (PLSceneSlot *s in _slots) {
        PLCall(s.presenter, @"activate");
        if (s.scene) [self pokeScene:s]; // foreground = YES и текущий frame каждой половины
    }
}

// На рабочем столе нет переднего приложения; при разблокировке SpringBoard может на миг показать его заново
- (void)dismissSplitIfHome {
    if (!_splitWin || _lockHidden || PLFrontBundleID()) return;
    [self dismissSplitAnimated:NO];
}

// Принудительное пробуждение сцены: деактивация и активация презентера + свежие настройки foreground и frame
- (void)wakeSlot:(PLSceneSlot *)s {
    if (!s.scene) return;
    // SpringBoard отвязал старый презентер от композитинга: создаём новый с уникальным id и только потом убираем старый
    id fresh = PLCreatePresenter(s.scene, [NSString stringWithFormat:@"com.ilka.palets.slot.%lu", (unsigned long)(++_wakeSeq)]);
    UIView *fv = PLPresenterView(fresh);
    if (fv) {
        UIView *old = s.presView;
        [s.container insertSubview:fv atIndex:0]; // под карточкой-щитом
        PLDestroyPresenter(s.presenter);
        [old removeFromSuperview];
        s.presenter = fresh; s.presView = fv;
        NSUInteger idx = [_slots indexOfObject:s];
        if (idx != NSNotFound) [self anchorSlot:s atTop:idx == 0];
    } else {
        PLDestroyPresenter(fresh); // не вышло: остаётся прежний презентер
    }
    [self pokeScene:s];
}

// Мгновенный снимок первого окна держится поверх, пока SpringBoard переключает передний план на второе приложение
- (void)beginShieldOverSlot:(PLSceneSlot *)first {
    [_shield removeFromSuperview];
    // snapshotViewAfterScreenUpdates: на слое чужого процесса в iOS 18 возвращает пустоту, поэтому вместо снимка матовая карточка с иконкой
    UIView *card = [[UIView alloc] initWithFrame:first.container.bounds];
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    card.backgroundColor = [UIColor colorWithWhite:0.14 alpha:1];
    UIImageView *iv = PLIconView(first.bid);
    iv.center = CGPointMake(CGRectGetMidX(card.bounds), CGRectGetMidY(card.bounds));
    [card addSubview:iv];
    [first.container addSubview:card]; // внутри контейнера: следует за его размером при любой раскладке
    _shield = card; _shieldSlot = first;
}

// Вторая сцена встроена: будим первую сразу, через 0.08 и 0.3 с, затем растворяем снимок
- (void)wakeFirstAfterEmbed {
    PLSceneSlot *first = _shieldSlot; UIView *shield = _shield;
    if (!first || !shield) return;
    _shield = nil; _shieldSlot = nil;
    NSUInteger ep = _epoch;
    __weak typeof(self) weakSelf = self;
    void (^wake)(void) = ^{ typeof(self) s = weakSelf; if (s && s->_epoch == ep) [s wakeSlot:first]; };
    wake(); // сразу после встраивания второй сцены
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), wake);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        wake();
        [UIView animateWithDuration:0.25 animations:^{ shield.alpha = 0; } completion:^(BOOL f) { [shield removeFromSuperview]; }];
    });
}

#pragma mark Закрытие окон

// Выдавленное окно уходит, оставшееся разворачивается на весь экран
- (void)closeSlotAtIndex:(NSUInteger)idx {
    if (_closing || _slots.count != 2) return;
    _closing = YES;
    PLSceneSlot *dead = _slots[idx], *alive = _slots[1 - idx];
    PLHaptic(UIImpactFeedbackStyleMedium);
    CGSize b = _splitWin.rootViewController.view.bounds.size;
    alive.sceneSize = b; alive.sceneInsets = _safe; // приложение перестраивается под весь экран параллельно анимации
    [self pokeScene:alive];
    alive.presView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.95 initialSpringVelocity:0 options:0 animations:^{
        alive.container.frame = CGRectMake(0, 0, b.width, b.height);
        alive.container.layer.cornerRadius = 0;
        dead.container.alpha = 0;
        dead.container.transform = CGAffineTransformMakeTranslation(0, idx == 1 ? 60 : -60);
        [weakSelf setDividerAlpha:0];
    } completion:^(BOOL f) {
        typeof(self) s = weakSelf; if (!s) return;
        [s releaseSlot:dead foreground:NO];
        PLLaunch(alive.bid); // SpringBoard делает выжившее приложение штатным передним
        [s teardownAnimated:YES];
    }];
}
- (void)setDividerAlpha:(CGFloat)a { _divider.alpha = a; }

- (void)dismissSplitAnimated:(BOOL)animated {
    if (!_splitWin) return;
    for (PLSceneSlot *s in [_slots copy]) [self releaseSlot:s foreground:NO];
    [self teardownAnimated:animated];
}

// Полная выгрузка: после этого от Split не остаётся ни окон, ни вью, ни презентеров
- (void)teardownAnimated:(BOOL)animated {
    _epoch++;
    [_shield removeFromSuperview]; _shield = nil; _shieldSlot = nil; _lockHidden = NO;
    UIWindow *w = _splitWin;
    NSArray<PLSceneSlot *> *left = [_slots copy];
    _splitWin = nil; _divider = nil; _slots = nil; _swapping = NO; _closing = NO;
    void (^finish)(void) = ^{
        for (PLSceneSlot *s in left) { PLDestroyPresenter(s.presenter); [s.presView removeFromSuperview]; }
        w.hidden = YES;
    };
    if (!animated) { finish(); [_managed removeAllObjects]; return; }
    [_managed removeAllObjects]; // с этого момента хук не вмешивается в настройки
    [UIView animateWithDuration:0.25 animations:^{ w.alpha = 0; } completion:^(BOOL f) { finish(); }];
}

@end
