// PLWindowManager.m
// Архитектура: два независимых окна UIKit.
//  - окно оверлея (над панелью): плавающая иконка, блюр, зоны сброса; живёт только пока палец тянет иконку;
//  - окно Split View (под панелью): две живые сцены приложений + разделитель; живёт только пока открыт Split.
// В покое не существует ни одного окна, презентера или таймера: нулевая нагрузка.

#import "PLWindowManager.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreMotion/CoreMotion.h>

#pragma mark - Диагностический лог

// /var/mobile/Library/Caches/pl_debug.log, ротация на 100 КБ. Пишется только по событиям, в покое нагрузки нет
static NSString *const kPLLogPath = @"/var/mobile/Library/Caches/pl_debug.log";

void PLDebugLog(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSDate *now = [NSDate date];
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("com.ilka.palets.log", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(q, ^{
        static NSDateFormatter *df;
        if (!df) { df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; }
        NSString *line = [NSString stringWithFormat:@"%@ [PL_LOG] %@\n", [df stringFromDate:now], msg];
        NSFileManager *fm = NSFileManager.defaultManager;
        unsigned long long size = [[fm attributesOfItemAtPath:kPLLogPath error:nil] fileSize];
        if (size > 100 * 1024) { // ротация: старый лог переезжает в .1, предыдущий .1 удаляется
            NSString *old = [kPLLogPath stringByAppendingString:@".1"];
            [fm removeItemAtPath:old error:nil];
            [fm moveItemAtPath:kPLLogPath toPath:old error:nil];
        }
        if (![fm fileExistsAtPath:kPLLogPath]) [fm createFileAtPath:kPLLogPath contents:nil attributes:nil];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:kPLLogPath];
        [h seekToEndOfFile]; [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [h closeFile];
    });
}

#pragma mark - Константы

#define PL_SPLIT_LEVEL   (UIWindowLevelNormal + 0.5)  // выше полноэкранных приложений; уровень не меняется во время показа клавиатуры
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

// Идентификатор сцены без прямого вызова -identifier на id: у CoreMotion (CMRecordedAccelerometerData) есть свойство
// identifier другого типа, и компилятор не может выбрать сигнатуру. Через KVC-подобный геттер двусмысленности нет
static NSString *PLSceneID(id scene) {
    id v = PLGet(scene, @"identifier");
    return [v isKindOfClass:NSString.class] ? v : nil;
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
// suspended = YES оставляет приложение замороженным (fg=0 в логе), поэтому для Split всегда используется suspended = NO
static void PLLaunchEx(NSString *bid, BOOL suspended) {
    UIApplication *app = UIApplication.sharedApplication;
    SEL sel = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    if ([app respondsToSelector:sel]) {
        ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(app, sel, bid, suspended);
        PLDebugLog(@"launch %@ suspended=%d", bid, suspended);
        return;
    }
    id ws = PLGet(objc_getClass("LSApplicationWorkspace"), @"defaultWorkspace");
    SEL open = NSSelectorFromString(@"openApplicationWithBundleID:");
    if ([ws respondsToSelector:open]) ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, open, bid);
    PLDebugLog(@"launch %@ via LSApplicationWorkspace", bid);
}
static void PLLaunch(NSString *bid) { PLLaunchEx(bid, NO); }


// Возвращает передней сцене foreground после отмены перетаскивания: композитинг не должен остаться чёрным
// Все окна SpringBoard, включая внутренние и скрытые (приватный класс-метод UIWindow). Пусто, если селектора нет
static NSArray<UIWindow *> *PLAllWindows(void) {
    SEL sel = NSSelectorFromString(@"allWindowsIncludingInternalWindows:onlyVisibleWindows:");
    if (![UIWindow respondsToSelector:sel]) return @[];
    id all = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(UIWindow.class, sel, YES, NO);
    return [all isKindOfClass:NSArray.class] ? all : @[];
}

// Окно по имени класса: SBMedusaHostedKeyboardWindow (клавиатура), SBStatusBarWindow (часы и индикаторы)
static UIWindow *PLWindowOfClass(NSString *className) {
    for (id w in PLAllWindows()) if ([w isKindOfClass:UIWindow.class] && [NSStringFromClass([w class]) isEqualToString:className]) return w;
    return nil;
}

static void PLNudgeScene(id scene) {
    id m = [[scene settings] mutableCopy];
    if (!m) return;
    SEL sg = NSSelectorFromString(@"setForeground:"), sx = NSSelectorFromString(@"setOccluded:");
    if ([m respondsToSelector:sg]) ((void (*)(id, SEL, BOOL))objc_msgSend)(m, sg, YES);
    if ([m respondsToSelector:sx]) ((void (*)(id, SEL, BOOL))objc_msgSend)(m, sx, NO);
    [scene updateSettings:m withTransitionContext:nil completion:nil];
}

// Параметры сцены, которыми приложение узнаёт свой размер (FBSMutableSceneSettings / UIMutableApplicationSceneSettings)
static void PLApplySettings(id m, CGRect frame, UIEdgeInsets insets, BOOL foreground, UIInterfaceOrientation ori, BOOL keepStatusBar) {
    SEL sf = NSSelectorFromString(@"setFrame:");
    if ([m respondsToSelector:sf]) ((void (*)(id, SEL, CGRect))objc_msgSend)(m, sf, frame);
    SEL sg = NSSelectorFromString(@"setForeground:");
    if ([m respondsToSelector:sg]) ((void (*)(id, SEL, BOOL))objc_msgSend)(m, sg, foreground);
    // Активный статус ввода: сцена не затенена и не деактивирована, иначе клавиатура не привязывается к её полям
    SEL sx = NSSelectorFromString(@"setOccluded:");
    if ([m respondsToSelector:sx]) ((void (*)(id, SEL, BOOL))objc_msgSend)(m, sx, !foreground);
    SEL sd = NSSelectorFromString(@"setDeactivationReasons:");
    if (foreground && [m respondsToSelector:sd]) ((void (*)(id, SEL, NSUInteger))objc_msgSend)(m, sd, (NSUInteger)0);
    // Дополнительные поля, по которым приложение отступает от выреза (только если такие сеттеры есть на этой версии iOS)
    SEL sp = NSSelectorFromString(@"setPeripheryInsets:");
    if ([m respondsToSelector:sp]) ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(m, sp, insets);
    SEL sb = NSSelectorFromString(@"setStatusBarHeight:");
    if ([m respondsToSelector:sb]) ((void (*)(id, SEL, CGFloat))objc_msgSend)(m, sb, insets.top);
    NSString *insetName = ori == UIInterfaceOrientationLandscapeLeft ? @"setSafeAreaInsetsLandscapeLeft:" :
                          ori == UIInterfaceOrientationLandscapeRight ? @"setSafeAreaInsetsLandscapeRight:" : @"setSafeAreaInsetsPortrait:";
    SEL si = NSSelectorFromString(insetName);
    if ([m respondsToSelector:si]) ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(m, si, insets);
    // Приложение не должно прятать часы и индикаторы SpringBoard в портретной раскладке Split (YouTube просит скрыть статус-бар)
    if (keepStatusBar) {
        SEL sh = NSSelectorFromString(@"setStatusBarHidden:");
        if ([m respondsToSelector:sh]) ((void (*)(id, SEL, BOOL))objc_msgSend)(m, sh, NO);
        SEL sf2 = NSSelectorFromString(@"setForcedStatusBarStyle:");
        if ([m respondsToSelector:sf2]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(m, sf2, 1);
    }
    SEL so = NSSelectorFromString(@"setInterfaceOrientation:");
    if ([m respondsToSelector:so]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(m, so, ori);
}

#pragma mark - Геометрия Split View

typedef struct { CGRect top, gap, bottom; } PLSplitFrames;

// Верхнее окно уходит под вырез (получает safeArea.top), нижнее — под Home Bar (safeArea.bottom).
// ratio — доля верхнего окна от полезной высоты (без safeArea и зазора)
static PLSplitFrames PLSplitLayout(CGSize b, UIEdgeInsets s, CGFloat ratio, BOOL landscape) {
    PLSplitFrames f; // top = первое окно (верхнее или левое), bottom = второе (нижнее или правое)
    if (!landscape) {
        CGFloat usable = MAX(1, b.height - s.top - s.bottom - kPLGap);
        f.top = CGRectMake(0, 0, b.width, s.top + usable * ratio);
        f.gap = CGRectMake(0, CGRectGetMaxY(f.top), b.width, kPLGap);
        f.bottom = CGRectMake(0, CGRectGetMaxY(f.gap), b.width, b.height - CGRectGetMaxY(f.gap));
    } else {
        // Сцена получает Portrait и боковые safeArea не применяет, поэтому контейнеры сами начинаются после выреза:
        // левое окно смещено на s.left («чёлка» слева), правое короче на s.right («чёлка» справа). Под вырезом чёрный фон окна Split
        CGFloat usable = MAX(1, b.width - s.left - s.right - kPLGap);
        f.top = CGRectMake(s.left, 0, usable * ratio, b.height);
        f.gap = CGRectMake(CGRectGetMaxX(f.top), 0, kPLGap, b.height);
        f.bottom = CGRectMake(CGRectGetMaxX(f.gap), 0, b.width - s.right - CGRectGetMaxX(f.gap), b.height);
    }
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
@property (nonatomic, assign) UIStatusBarStyle barStyle; // задаёт менеджер по верхнему окну
@end

// Закрытые методы менеджера, которые нужны контроллеру и жестам
@class PLSceneSlot;
@interface PLWindowManager () <UIGestureRecognizerDelegate>
- (void)focusSlot:(PLSceneSlot *)slot;
- (void)rootViewController:(UIViewController *)vc willTransitionToSize:(CGSize)size coordinator:(id<UIViewControllerTransitionCoordinator>)coordinator;
@end

@implementation PLWMRootViewController
- (void)loadView { UIView *v = [UIView new]; v.backgroundColor = UIColor.clearColor; self.view = v; _barStyle = UIStatusBarStyleLightContent; }
// Нативный автоповорот: UIKit сам плавно разворачивает окно, а менеджер перестраивает раскладку внутри анимации
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAllButUpsideDown; }
// Системные часы, индикаторы и Home Bar остаются поверх окон Split View
- (BOOL)prefersStatusBarHidden { return [PLWindowManager shared].splitLandscape; } // портрет: виден, альбом: скрыт
- (UIStatusBarAnimation)preferredStatusBarUpdateAnimation { return UIStatusBarAnimationFade; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; } // вырез всегда чёрный: часы белые
- (BOOL)prefersHomeIndicatorAutoHidden { return NO; }
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [[PLWindowManager shared] rootViewController:self willTransitionToSize:size coordinator:coordinator];
}
@end

#pragma mark - PLDividerView

// Зона касания разделителя: капсула всегда по центру, как бы ни менялись bounds при повороте
@interface PLDividerView : UIView
@property (nonatomic, weak) UIView *cap;
@end
@implementation PLDividerView
- (void)layoutSubviews {
    [super layoutSubviews];
    self.cap.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
}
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
- (void)dismissCancelledWithCompletion:(void (^)(void))done;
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
    // После сброса оверлей плавно (0.22 с) растворяется поверх уже готового Split
    [UIView animateWithDuration:dropped ? 0.22 : 0.28 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        typeof(self) s = weakSelf; if (!s) return;
        s->_floating.transform = CGAffineTransformMakeScale(dropped ? 0.7 : 0.8, dropped ? 0.7 : 0.8);
        s->_floating.center = target; s->_floating.alpha = 0;
        s.alpha = 0;
    } completion:^(BOOL f) { if (done) done(); }];
}

// Отмена: исчезают только иконка, зоны и блюр. Живая копия приложения остаётся под ними нетронутой до самого конца,
// поэтому экран не чернеет, пока основная сцена возвращает композитинг
- (void)dismissCancelledWithCompletion:(void (^)(void))done {
    _zone = PLDropZoneNone;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        typeof(self) s = weakSelf; if (!s) return;
        s->_floating.alpha = 0; s->_floating.transform = CGAffineTransformMakeScale(0.85, 0.85);
        s->_topZone.alpha = 0; s->_bottomZone.alpha = 0;
        s->_backdrop.alpha = 0; s->_mute.alpha = 0;
        s->_frontHost.transform = CGAffineTransformIdentity; s->_frontHost.layer.cornerRadius = 0;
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
@property (nonatomic, strong, nullable) UIVisualEffectView *blur; // живёт только на время жеста разделителя
@property (nonatomic, assign) CGSize lastPoke; // размер, который FrontBoard уже получил (для принудительной перерисовки)
@end
@implementation PLSceneSlot
@end

// Контейнер окна: фокус ввода переходит к окну при ЛЮБОМ касании внутри него, ещё до того, как касание
// уйдёт в приложение. Касание не перехватывается: hitTest возвращает то же, что вернул бы super
@interface PLSlotContainerView : UIView
@property (nonatomic, weak) PLSceneSlot *slot;
@end
@implementation PLSlotContainerView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit && event && event.type == UIEventTypeTouches && self.slot) [[PLWindowManager shared] focusSlot:self.slot];
    return hit;
}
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
    UIView *_divider, *_content;     // _content несёт все окна и разделитель; при ручном развороте на нём transform
    UIVisualEffectView *_cap;        // стеклянная капсула разделителя
    UIEdgeInsets _safe, _ins;        // _safe: портретный safeArea окна; _ins: актуальный для текущей раскладки
    UIInterfaceOrientation _ori;     // интерфейсная ориентация устройства
    CGSize _logical;                 // размер раскладки (в альбоме ширина > высоты)
    BOOL _landscape;                 // окно Split сейчас альбомное (по реальным bounds)
    PLSceneSlot *_focusedSlot;       // окно, в которое тапнули последним (владелец клавиатуры)
    CGFloat _kbHeight;
    CGFloat _kbClip;                 // на сколько снизу обрезано окно Split, чтобы открыть клавиатуру InputUI
    NSInteger _shrinkIdx;            // какое окно сейчас уменьшается (блюр)
    CFTimeInterval _unlockGraceUntil; // после разблокировки Split не закрывается: PLFrontBundleID() на миг возвращает nil
    NSUInteger _unlockSeq;           // уникальные идентификаторы презентеров, пересозданных при разблокировке
    // Датчик ориентации: живёт только пока открыт Split и не заблокирован экран
    CMMotionManager *_motion;
    double _lpX, _lpY, _lpZ;         // сглаженный вектор гравитации
    UIInterfaceOrientation _sensorOri;
    CGFloat _ratio, _panStart, _lastSnap;
    BOOL _swapping, _closing, _lockHidden, _draggingDivider;
    UIView *_shield;            // матовая карточка поверх первого окна на время запуска второго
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
    if (self) { _managed = [NSMutableDictionary dictionary]; _lastSnap = -1; _ori = UIInterfaceOrientationPortrait; _sensorOri = UIInterfaceOrientationPortrait; _shrinkIdx = -1; }
    return self;
}
- (UIInterfaceOrientation)sensorOrientation { return _sensorOri; }
- (BOOL)dragActive { return _dragging; }
- (BOOL)splitActive { return _slots.count == 2; }
- (BOOL)hasManagedScenes { return _managed.count > 0; }

#pragma mark Окна

- (UIWindow *)makeWindowWithLevel:(UIWindowLevel)level {
    UIWindow *w = [[UIWindow alloc] initWithWindowScene:self.windowScene];
    w.windowLevel = level; w.backgroundColor = UIColor.clearColor;
    UIViewController *vc = [PLWMRootViewController new];
    w.rootViewController = vc;
    [vc setNeedsStatusBarAppearanceUpdate];
    [vc setNeedsUpdateOfHomeIndicatorAutoHidden];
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
    PLDebugLog(@"drag begin %@ front=%@ split=%d", bid, _dragFront, self.splitActive);
    id presenter = nil;
    _canSplit = NO;
    if (self.splitActive) {
        _canSplit = YES; // оба окна уже живые, второй презентер не нужен
    } else if (_dragFront.length && ![_dragFront isEqualToString:bid]) {
        // Живая копия переднего приложения: потом она становится одним из окон Split без повторного создания
        id scene = PLSceneForBundleID(_dragFront);
        PLDebugLog(@"drag front scene=%@", PLSceneID(scene));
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

    PLDebugLog(@"drag end zone=%ld cancelled=%d canSplit=%d", (long)z, cancelled, _canSplit);
    if (z == PLDropZoneNone) { // отмена: растворяем только иконку и подсветку, затем возвращаем сцене foreground
        [ov dismissCancelledWithCompletion:^{
            dispose();
            id fs = front ? PLSceneForBundleID(front) : nil;
            if (fs) {
                PLNudgeScene(fs);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ PLNudgeScene(fs); });
            }
        }];
        return;
    }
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
    UIView *root = _content;
    for (PLSceneSlot *s in _slots) [root insertSubview:s.container belowSubview:_divider];
    [self applyLayout];
    // Передняя сцена регистрируется ДО запуска: хук FBScene не даст SpringBoard перевести её в фон
    [self commitLayout];
    [self beginShieldOverSlot:fs]; // карточка до запуска: на старте второго приложения SpringBoard может красить первое чёрным
    // Split непрозрачен с первого кадра: чёрный фон окна закрывает экран ДО PLLaunch, и системный переход SpringBoard идёт строго под ним
    _splitWin.alpha = 1; _splitWin.hidden = NO; _splitWin.backgroundColor = UIColor.blackColor;
    // Начальное состояние анимации: первое окно на весь экран, второе чуть меньше, прозрачно и смещено к зоне сброса, разделителя нет
    CGRect fsFinal = fs.container.frame, nsFinal = ns.container.frame;
    BOOL nsOnTop = zone == PLDropZoneTop;
    fs.container.frame = _content.bounds;
    ns.container.alpha = 0;
    ns.container.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.92, 0.92), CGAffineTransformMakeTranslation(0, nsOnTop ? -80 : 80));
    _divider.alpha = 0;
    PLLaunch(bid); // обычный запуск: процесс и рендер второго приложения стартуют гарантированно, а хук держит первое окно в foreground
    [self awaitSceneForSlot:ns epoch:_epoch tries:kPLSceneTries];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0 options:0 animations:^{
        fs.container.frame = fsFinal;       // первое окно сжимается из полного экрана в свою половину
        ns.container.transform = CGAffineTransformIdentity;
        ns.container.frame = nsFinal;       // второе выезжает со стороны зоны сброса
        ns.container.alpha = 1;
        [weakSelf setDividerAlpha:1];
    } completion:nil];
}

// Замена одного окна при уже открытом Split: лимит двух живых сцен соблюдается (сначала выгрузка, потом создание)
- (void)replaceSlotAtIndex:(NSUInteger)idx withBundleID:(NSString *)bid {
    PLSceneSlot *old = _slots[idx], *other = _slots[1 - idx];
    if ([old.bid isEqualToString:bid] || [other.bid isEqualToString:bid]) return;
    [self releaseSlot:old foreground:NO];
    PLSceneSlot *ns = [self slotForBundleID:bid];
    [self showPlaceholderInSlot:ns];
    _slots[idx] = ns;
    [_content insertSubview:ns.container belowSubview:_divider];
    [self applyLayout];
    [self beginShieldOverSlot:other];
    PLLaunch(bid);
    [self awaitSceneForSlot:ns epoch:_epoch tries:kPLSceneTries];
}

- (PLSceneSlot *)slotForBundleID:(NSString *)bid {
    PLSceneSlot *s = [PLSceneSlot new];
    s.bid = bid;
    PLSlotContainerView *c = [PLSlotContainerView new];
    c.slot = s;
    c.backgroundColor = [UIColor colorWithWhite:0.11 alpha:1];
    c.clipsToBounds = YES; c.layer.cornerRadius = kPLWinCorner; c.layer.cornerCurve = kCACornerCurveContinuous;
    // Лёгкий тап не мешает приложению: нужен только чтобы узнать, какое окно в фокусе ввода
    UITapGestureRecognizer *t = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(slotTapped:)];
    t.cancelsTouchesInView = NO; t.delaysTouchesBegan = NO; t.delaysTouchesEnded = NO; t.delegate = self;
    c.userInteractionEnabled = YES;
    [c addGestureRecognizer:t];
    s.container = c;
    return s;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other { return YES; }

- (void)slotTapped:(UITapGestureRecognizer *)g {
    for (PLSceneSlot *s in _slots) {
        if (s.container != g.view) continue;
        [self focusSlot:s];
        break;
    }
}

// Передача фокуса ввода сцене нажатого окна. На iOS 18 одного UIScenePresenter мало: SpringBoard должен считать сцену
// активной. Вызываем только методы с известной сигнатурой, а все доступные селекторы фокуса пишем в лог
- (void)focusSlot:(PLSceneSlot *)s {
    // Только запоминаем окно в фокусе. Запуск и переключение приложений отсюда убраны: они меняли передний план и закрывали Split
    static CFTimeInterval lastTime; CFTimeInterval now = CACurrentMediaTime();
    if (_focusedSlot == s && now - lastTime < 0.4) return; // hitTest вызывается на каждое касание
    lastTime = now;
    if (_focusedSlot == s) return;
    _focusedSlot = s;
    PLDebugLog(@"tap focus %@ scene=%@", s.bid, PLSceneID(s.scene));
}

// Один раз за сессию: все окна SpringBoard, включая внутренние и скрытые (уровень окна клавиатуры InputUI на iOS 18.2). Только чтение
// Один раз за сессию: все окна SpringBoard с уровнями (только чтение)
- (void)dumpAllWindowsOnce {
    static BOOL done; if (done) return; done = YES;
    for (UIWindow *win in PLAllWindows())
        PLDebugLog(@"allWindows %@ level=%.1f frame=%@ hidden=%d alpha=%.2f", NSStringFromClass(win.class), win.windowLevel, NSStringFromCGRect(win.frame), win.hidden, win.alpha);
}

// SBMedusaHostedKeyboardWindow (level 20, выше Split 0.5, ниже статус-бара 999) в состоянии hidden = 1 клавиатуру не рисует.
// Только hidden/alpha: без makeKeyAndVisible и без приватных методов координатора. Скрытие возвращает исходное состояние
- (void)setMedusaKeyboardWindowVisible:(BOOL)visible {
    UIWindow *kb = PLWindowOfClass(@"SBMedusaHostedKeyboardWindow");
    if (!kb) { if (visible) PLDebugLog(@"SBMedusaHostedKeyboardWindow не найдено"); return; }
    if (visible) { kb.hidden = NO; kb.alpha = 1; PLDebugLog(@"keyboard window показано level=%.1f", kb.windowLevel); }
    else kb.hidden = YES;
}

- (void)keyboardChanged:(NSNotification *)n {
    CGRect end = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    PLDebugLog(@"keyboard frame=%@ focused=%@", NSStringFromCGRect(end), _focusedSlot.bid);
    CGSize screen = UIScreen.mainScreen.bounds.size;
    BOOL visible = CGRectIntersectsRect(end, UIScreen.mainScreen.bounds) && end.size.height > 0;
    CGFloat h = visible ? end.size.height : 0;
    _kbHeight = h;
    if (h > 0) [self dumpAllWindowsOnce];
    if (_splitWin) [self setMedusaKeyboardWindowVisible:h > 0];
    // Клавиатура рисуется окном InputUI под окном Split. Уровень окна не трогаем (-1 уводил Split под приложения), сцены не перестраиваем
    // (sceneSize, sceneInsets и pokeScene: не вызываются, иначе нижнее приложение сжимается и заливается блюром).
    // Вместо этого окно Split обрезается снизу: приложения остаются живыми и полноразмерными, а освободившиеся h pt экрана показывают клавиатуру
    if (!_splitWin || _landscape) return; // в альбоме геометрия клавиатуры другая: не трогаем
    CGFloat clip = MIN(h, screen.height * 0.6);
    if (fabs(clip - _kbClip) < 0.5) return;
    _kbClip = clip;
    NSTimeInterval dur = [n.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (dur <= 0 || dur > 1) dur = 0.25;
    _splitWin.clipsToBounds = YES;
    UIWindow *w = _splitWin;
    CGRect target = CGRectMake(0, 0, screen.width, screen.height - clip);
    [UIView animateWithDuration:dur delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        w.frame = target;
    } completion:nil];
}

// Пока сцена нового приложения не создана, слот показывает его иконку
- (UIImageView *)iconViewForBundleID:(NSString *)bid { return PLIconView(bid); }
- (void)showPlaceholderInSlot:(PLSceneSlot *)s {
    UIImageView *iv = [self iconViewForBundleID:s.bid];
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
        PLDebugLog(@"scene ready %@ id=%@ tries_left=%ld", s.bid, PLSceneID(scene), (long)n);
        s.scene = scene; s.presenter = pres; s.presView = pv;
        pv.alpha = 0; [s.container insertSubview:pv atIndex:0];
        [self commitLayout]; // регистрирует сцену и задаёт размер её половины; foreground = YES, occluded = NO
        [self wakeFirstAfterEmbed];
        [UIView animateWithDuration:0.25 animations:^{ pv.alpha = 1; s.placeholder.alpha = 0; }
                         completion:^(BOOL f) { [s.placeholder removeFromSuperview]; s.placeholder = nil; }];
        return;
    }
    PLDestroyPresenter(pres);
    if (n <= 0) {
        PLDebugLog(@"scene timeout %@: закрываем Split", s.bid);
        [self dismissSplitAnimated:YES];
        return; // сцена не появилась: выходим, приложение осталось на весь экран
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf awaitSceneForSlot:s epoch:ep tries:n - 1];
    });
}

- (void)scheduleWake:(PLSceneSlot *)s after:(NSTimeInterval)delay {
    NSUInteger ep = _epoch;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) me = weakSelf;
        if (!me || me->_epoch != ep || ![me->_slots containsObject:s]) return;
        [me wakeSlot:s];
    });
}

#pragma mark Окно Split View и разделитель

- (void)buildSplitWindow {
    _epoch++;
    _splitWin = [self makeWindowWithLevel:PL_SPLIT_LEVEL];
    _splitWin.backgroundColor = UIColor.blackColor; // тёмный зазор между окнами и фон под ними
    _splitWin.clipsToBounds = YES;
    _splitWin.alpha = 0; // становится видимым в dropBundleID, когда в обоих контейнерах уже стоят щиты с иконками
    _splitWin.hidden = NO;
    [_splitWin.rootViewController setNeedsStatusBarAppearanceUpdate];
    [_splitWin layoutIfNeeded];
    _safe = _splitWin.safeAreaInsets;
    _kbHeight = 0; _focusedSlot = nil;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardChanged:)
                                                 name:UIKeyboardWillChangeFrameNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardChanged:)
                                                 name:UIKeyboardDidShowNotification object:nil];
    UIView *root = _splitWin.rootViewController.view;
    _content = [[UIView alloc] initWithFrame:root.bounds];
    _content.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:_content];

    // Зона касания шире капсулы; внутри стеклянная капсула 36×5 (в альбоме 5×36), размеры задаёт applyLayout
    _divider = [[PLDividerView alloc] initWithFrame:CGRectMake(0, 0, kPLDivHitW, kPLDivHitH)];
    _divider.backgroundColor = UIColor.clearColor;
    UIVisualEffect *fx = self.effectProvider ? self.effectProvider() : [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _cap = [[UIVisualEffectView alloc] initWithEffect:fx];
    _cap.userInteractionEnabled = NO;
    _cap.autoresizingMask = UIViewAutoresizingNone; // размеры капсулы задаёт только applyLayout, иначе при повороте она растягивается
    _divider.autoresizingMask = UIViewAutoresizingNone;
    _cap.contentView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.28];
    if (self.shapeStyler) self.shapeStyler(_cap, kPLDivH / 2);
    else { _cap.clipsToBounds = YES; _cap.layer.cornerRadius = kPLDivH / 2; _cap.layer.cornerCurve = kCACornerCurveContinuous; }
    [_divider addSubview:_cap];
    ((PLDividerView *)_divider).cap = _cap;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dividerPan:)];
    UITapGestureRecognizer *dt = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dividerDoubleTap:)];
    dt.numberOfTapsRequired = 2;
    [_divider addGestureRecognizer:pan]; [_divider addGestureRecognizer:dt];
    [_content addSubview:_divider];
    [self refreshMetrics];
    [self startMotion];
}

#pragma mark Датчик ориентации (CoreMotion)

// Гибрид: если гироскоп есть и реально отвечает, берём вектор гравитации из CMDeviceMotion; если он неисправен
// (rotationRate всегда ровно 0, как на тестовом iPhone 11), переходим на акселерометр с программным фильтром низких частот
- (void)startMotion {
    if (_motion) return;
    _motion = [CMMotionManager new];
    _lpX = 0; _lpY = -1; _lpZ = 0;
    _sensorOri = UIInterfaceOrientationIsLandscape(_ori) ? _ori : UIInterfaceOrientationPortrait;
    // CMDeviceMotion не используется: на iPhone 11 с неисправным гироскопом он отдаёт застывший шум и не фиксирует поворот.
    // Только чистый акселерометр с программным фильтром низких частот по осям x и y
    [self startAccelerometerFallback];
}

- (void)startAccelerometerFallback {
    CMMotionManager *mm = _motion;
    if (!mm) return;
    if (!mm.accelerometerAvailable) { PLDebugLog(@"motion: акселерометр недоступен"); return; }
    mm.accelerometerUpdateInterval = 0.1;
    __weak typeof(self) weakSelf = self;
    [mm startAccelerometerUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMAccelerometerData *d, NSError *err) {
        if (d) [weakSelf feedGravityX:d.acceleration.x y:d.acceleration.y z:d.acceleration.z];
    }];
    PLDebugLog(@"motion: только акселерометр с фильтром");
}

- (void)stopMotion {
    [_motion stopAccelerometerUpdates];
    _motion = nil;
}

// Для портрета y ≈ -1, для устройства LandscapeLeft x ≈ -1, для LandscapeRight x ≈ +1 (и для акселерометра, и для gravity)
- (void)feedGravityX:(double)x y:(double)y z:(double)z {
    const double a = 0.2; // low-pass
    _lpX += a * (x - _lpX); _lpY += a * (y - _lpY); _lpZ += a * (z - _lpZ);
    if (fabs(_lpZ) > 0.85) return; // лежит экраном вверх/вниз: ориентацию не меняем
    UIInterfaceOrientation n = _sensorOri;
    // Гистерезис: переключаемся только при уверенном наклоне > 0.65 g и преобладании оси
    if (_lpY < -0.65 && fabs(_lpY) > fabs(_lpX)) n = UIInterfaceOrientationPortrait; // перевёрнутый портрет не поддерживается
    else if (_lpX < -0.65 && fabs(_lpX) > fabs(_lpY)) n = UIInterfaceOrientationLandscapeRight; // устройство LandscapeLeft = интерфейс LandscapeRight
    else if (_lpX > 0.65 && fabs(_lpX) > fabs(_lpY)) n = UIInterfaceOrientationLandscapeLeft;
    if (n == _sensorOri) return;
    _sensorOri = n;
    PLDebugLog(@"motion: ориентация %ld (g=%.2f %.2f %.2f)", (long)n, _lpX, _lpY, _lpZ);
    if (self.onSensorOrientationChange) self.onSensorOrientationChange();
    // Привязка к реальным bounds окна (в SpringBoard UIScreen.bounds всегда портретный, поэтому берём окно Split):
    // если UIKit уже развернул окно, раскладка подтягивается сразу
    CGSize wb = _splitWin.bounds.size;
    if (_splitWin && _slots.count == 2 && (wb.width > wb.height) != _landscape) { [self refreshMetrics]; [self applyLayout]; [self commitLayout]; }
}

#pragma mark Ориентация

// Размер раскладки, safeArea и поворот _content. Если окно развернулось штатно (bounds стали альбомными),
// всё делает UIKit; если SpringBoard оставил окно портретным, разворачиваем _content сами
- (void)refreshMetrics {
    if (!_splitWin || !_content) return;
    if (_kbClip > 0 && _splitWin.bounds.size.width > _splitWin.bounds.size.height) { _kbClip = 0; } // повернули в альбом: обрезка не нужна
    CGSize wb = _splitWin.bounds.size;
    if (_kbClip > 0 && wb.width < wb.height) wb.height += _kbClip; // окно обрезано под клавиатуру: раскладка считается по полному экрану
    // Окно разворачивает сам UIKit (на iOS 18.2 подтверждено логом: winBounds = 896×414). Единственный источник истины
    // это реальные bounds окна; никаких собственных поворотов, трансформаций и пересчёта осей
    _content.transform = CGAffineTransformIdentity;
    _content.frame = CGRectMake(0, 0, wb.width, wb.height); // всегда полный размер, окно лишь обрезает его снизу
    _landscape = wb.width > wb.height;
    _logical = wb;
    if (_landscape) {
        UIInterfaceOrientation o = _splitWin.windowScene.interfaceOrientation;
        if (UIInterfaceOrientationIsLandscape(o)) _ori = o;
        else if (!UIInterfaceOrientationIsLandscape(_ori)) _ori = UIInterfaceOrientationLandscapeRight;
        // UIKit отдаёт симметричные боковые отступы (48 + 48); реальная «чёлка» только с одной стороны:
        // LandscapeRight: чёлка слева (left = 48, right = 0), LandscapeLeft: чёлка справа (left = 0, right = 48)
        UIEdgeInsets wi = _splitWin.safeAreaInsets;
        CGFloat side = MAX(wi.left, wi.right);
        BOOL notchLeft = _ori == UIInterfaceOrientationLandscapeRight;
        _ins = UIEdgeInsetsMake(0, notchLeft ? side : 0, wi.bottom, notchLeft ? 0 : side);
    } else {
        _ori = UIInterfaceOrientationPortrait;
        _ins = _safe;
        [_splitWin.rootViewController setNeedsStatusBarAppearanceUpdate]; // возврат в портрет: часы возвращаются, светлый стиль подтверждается
    }
    PLDebugLog(@"metrics ori=%ld winBounds=%@ landscape=%d ins=%@", (long)_ori, NSStringFromCGSize(wb), _landscape, NSStringFromUIEdgeInsets(_ins));
    // Часы и индикаторы прячутся в альбоме и возвращаются в портрете
    UIViewController *rvc = _splitWin.rootViewController;
    [UIView animateWithDuration:0.25 animations:^{ [rvc setNeedsStatusBarAppearanceUpdate]; }];
}

- (CGSize)logicalSizeOf:(UIView *)c { return c.bounds.size; }

// Окно Split уже развёрнуто UIKit/SpringBoard (winBounds = 896×414), а UIScenePresenter сам доворачивает картинку сцены под её
// interfaceOrientation. Если сказать сцене «альбом», доворот применяется второй раз и приложение лежит на боку (скриншоты).
// Поэтому сцене всегда передаётся Portrait, а альбомная геометрия задаётся только frame и safe area в осях окна.
// Если на устройстве картинка окажется повёрнутой наоборот, поставь 1: сцена тогда следует ориентации окна
#define PL_SCENE_FOLLOWS_WINDOW 0
- (UIInterfaceOrientation)sceneOrientation {
#if PL_SCENE_FOLLOWS_WINDOW
    if (!_landscape) return UIInterfaceOrientationPortrait;
    return UIInterfaceOrientationIsLandscape(_ori) ? _ori : UIInterfaceOrientationLandscapeRight;
#else
    return UIInterfaceOrientationPortrait;
#endif
}
// Настоящая ориентация устройства: именно в неё сцена возвращается при закрытии Split, чтобы приложение стало обычным
- (UIInterfaceOrientation)realOrientation {
    if (!_landscape) return UIInterfaceOrientationPortrait;
    return UIInterfaceOrientationIsLandscape(_ori) ? _ori : UIInterfaceOrientationLandscapeRight;
}

// Вызывается из Tweak.x при любой смене ориентации. Окно портретное: разворачиваем раскладку с анимацией сами
- (void)updateForOrientation:(UIInterfaceOrientation)ori {
    // Разворот ведёт UIKit: willTransitionToSize перестраивает раскладку по реальным bounds окна.
    // Перевёрнутый портрет не поддерживается (iPhone 11) и игнорируется
    if (ori == UIInterfaceOrientationPortraitUpsideDown) return;
    PLDebugLog(@"updateForOrientation hint=%ld split=%d", (long)ori, _slots.count == 2);
    if (!_splitWin || _slots.count != 2) return;
    // Подстраховка: если окно уже сменило bounds, а координатор не успел отработать
    CGSize wb = _splitWin.bounds.size;
    if ((wb.width > wb.height) != _landscape) { [self refreshMetrics]; [self applyLayout]; [self commitLayout]; }
}

// Штатный разворот окна: перестройка внутри анимации координатора, 60 FPS
- (void)rootViewController:(UIViewController *)vc willTransitionToSize:(CGSize)size coordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    if (!_splitWin || vc != _splitWin.rootViewController || _slots.count != 2) return;
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        typeof(self) s = weakSelf; if (!s) return;
        if (s->_splitWin.windowScene.interfaceOrientation == UIInterfaceOrientationPortraitUpsideDown) return; // не поддерживается
        [s refreshMetrics]; [s applyLayout]; [s commitLayout];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        typeof(self) s = weakSelf; if (!s) return;
        [s refreshMetrics]; [s applyLayout]; // финальная фиксация после поворота: капсула и окна строго по новым bounds
    }];
}

// Скругление только у разделителя; внешние края плоские. Параметры подтверждаются при каждой раскладке
- (void)applyCorners {
    if (_slots.count != 2) return;
    for (PLSceneSlot *s in _slots) {
        s.container.clipsToBounds = YES;
        s.container.layer.cornerRadius = kPLWinCorner;
        s.container.layer.cornerCurve = kCACornerCurveContinuous;
    }
    CACornerMask top = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner, bottom = kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    CACornerMask left = kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner, right = kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner;
    // Первое окно (верхнее/левое) скруглено со всех четырёх сторон, второе только по краю у разделителя
    CACornerMask all = top | bottom;
    (void)right;
    _slots[0].container.layer.maskedCorners = all;
    _slots[1].container.layer.maskedCorners = _landscape ? left : top;
}

// Длина полезной оси (без safeArea и зазора)
- (CGFloat)usableLength {
    return _landscape ? MAX(1, _logical.width - _ins.left - _ins.right - kPLGap)
                      : MAX(1, _logical.height - _ins.top - _ins.bottom - kPLGap);
}

// Раскладка без анимации: вызывается и во время жеста
- (void)applyLayout {
    if (!_splitWin || _slots.count != 2) return;
    [self ensureStatusBarWindowVisible]; // портрет: часы не должны пропадать, когда сверху открыто приложение со скрытым статус-баром
    // Статус-бар: в портрете виден, в альбоме скрыт (setNeedsStatusBarAppearanceUpdate при смене состояния)
    static BOOL lastHidden; BOOL hiddenNow = _landscape;
    if (hiddenNow != lastHidden) { lastHidden = hiddenNow; UIViewController *rvc = _splitWin.rootViewController; [UIView animateWithDuration:0.25 animations:^{ [rvc setNeedsStatusBarAppearanceUpdate]; }]; }
    PLSplitFrames f = PLSplitLayout(_logical, _ins, _ratio, _landscape);
    PLSceneSlot *t = _slots[0], *bm = _slots[1];
    [self applyCorners];
    t.container.transform = bm.container.transform = CGAffineTransformIdentity;
    t.container.frame = f.top; bm.container.frame = f.bottom;
    // Разделитель: горизонтальный 36×5 в портрете, вертикальный 5×36 в альбоме
    CGFloat dw = _landscape ? kPLDivH : kPLDivW, dh = _landscape ? kPLDivW : kPLDivH;
    _divider.bounds = CGRectMake(0, 0, _landscape ? kPLDivHitH : kPLDivHitW, _landscape ? kPLDivHitW : kPLDivHitH);
    _divider.center = CGPointMake(CGRectGetMidX(f.gap), CGRectGetMidY(f.gap));
    // Жёстко: 36×5 в портрете, 5×36 в альбоме; без трансформаций и авторазмера
    _cap.autoresizingMask = UIViewAutoresizingNone;
    _cap.transform = CGAffineTransformIdentity;
    _cap.bounds = CGRectMake(0, 0, dw, dh);  // размер капсулы задаётся bounds, положение только center
    _cap.center = CGPointMake(_divider.bounds.size.width * 0.5, _divider.bounds.size.height * 0.5);
    [_divider setNeedsLayout];
    [self anchorSlot:t atStart:YES]; [self anchorSlot:bm atStart:NO];
    // Вне перетягивания и смены окон картинка сцены ровно заполняет свой слот (при перетягивании её намеренно не трогаем: она только обрезается)
    if (!_draggingDivider && !_swapping) {
        for (PLSceneSlot *s in _slots) if (s.presView && CGSizeEqualToSize(s.sceneSize, s.container.bounds.size)) s.presView.frame = s.container.bounds;
    }
}

// Пока размер сцены не передан приложению, её картинка прижата к «своему» краю окна и просто обрезается:
// первое окно по началу оси (верх или лево), второе по концу (низ или право)
- (void)anchorSlot:(PLSceneSlot *)s atStart:(BOOL)start {
    [self anchorSlot:s atStart:start logicalSize:[self logicalSizeOf:s.container]];
}

// Картинка сцены прижата к «своему» краю окна (первое окно к началу оси, второе к концу) и обрезается.
// Рамка считается в логических осях и переводится в физические; presView всегда принимает касания
- (void)anchorSlot:(PLSceneSlot *)s atStart:(BOOL)start logicalSize:(CGSize)cs {
    UIView *v = s.presView;
    if (v) {
        CGSize sz = CGSizeEqualToSize(s.sceneSize, CGSizeZero) ? cs : s.sceneSize;
        (void)start; // оба окна начинаются от своего начала координат: содержимое нижнего/правого окна идёт сразу от линии разделителя без пустоты
        CGPoint o = CGPointZero;
        v.autoresizingMask = UIViewAutoresizingNone; // картинка не пересчитывается контейнером: при движении разделителя её только обрезает край
        v.contentMode = UIViewContentModeTopLeft;
        v.frame = CGRectMake(o.x, o.y, sz.width, sz.height);
        v.userInteractionEnabled = YES;
    }
    s.placeholder.center = CGPointMake(CGRectGetMidX(s.container.bounds), CGRectGetMidY(s.container.bounds));
}

// safeArea окна с учётом клавиатуры: её высота уходит в нижний inset окна в фокусе
- (UIEdgeInsets)insetsForIndex:(NSUInteger)i {
    UIEdgeInsets e;
    if (!_landscape) e = i == 0 ? UIEdgeInsetsMake(_ins.top, 0, 0, 0) : UIEdgeInsetsMake(0, 0, _ins.bottom, 0);
    else e = UIEdgeInsetsMake(0, 0, _ins.bottom, 0); // боковые отступы уже учтены положением контейнеров
    return e; // высота клавиатуры сюда не добавляется: она ломала вёрстку нижнего окна
}

// Фиксация раскладки: размеры и safeArea уходят в FBSMutableSceneSettings обеих сцен
- (void)commitLayout {
    for (NSUInteger i = 0; i < _slots.count; i++) {
        PLSceneSlot *s = _slots[i];
        s.sceneSize = [self logicalSizeOf:s.container];
        s.sceneInsets = [self insetsForIndex:i];
        [self anchorSlot:s atStart:i == 0];
        if (!s.scene) continue;
        NSString *sid = PLSceneID(s.scene);
        if (sid) _managed[sid] = s;
        [self pokeScene:s];
    }
    [self refreshStatusBarStyle];
}

// Стиль статус-бара по верхнему окну: приложение само сообщает, нужен ли светлый текст (тёмный фон)
// В портрете SBStatusBarWindow всегда видим: даже если верхнее приложение просит скрыть статус-бар. Троттлинг 0.5 с, чтобы не
// перебирать все окна на каждом кадре жеста
- (void)ensureStatusBarWindowVisible {
    if (_landscape || !_splitWin) return;
    static CFTimeInterval last; CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 0.5) return;
    last = now;
    UIWindow *sb = PLWindowOfClass(@"SBStatusBarWindow");
    if (sb && (sb.hidden || sb.alpha < 1)) { sb.hidden = NO; sb.alpha = 1; PLDebugLog(@"statusBarWindow возвращён"); }
}

- (void)refreshStatusBarStyle {
    if (_slots.count != 2 || !_splitWin) return;
    // Зона выреза iPhone 11 всегда чёрная (фон окна Split), поэтому в портрете часы и индикаторы всегда белые.
    // Стиль приложения (clientSettings.statusBarStyle) не учитывается: DarkContent давал чёрное на чёрном. В альбоме статус-бар скрыт
    PLWMRootViewController *vc = (PLWMRootViewController *)_splitWin.rootViewController;
    if (vc.barStyle != UIStatusBarStyleLightContent) { vc.barStyle = UIStatusBarStyleLightContent; [vc setNeedsStatusBarAppearanceUpdate]; }
    [self ensureStatusBarWindowVisible];
}

// Внешние края окон плоские (у статус-бара и Home Bar нет чёрных углов), скруглён только край у разделителя

// Раскладка без анимации: вызывается и во время жеста

// Пока размер сцены не передан приложению, её картинка прижата к «своему» краю окна и просто обрезается:
// верхнее окно — по верху, нижнее — по низу. Это дешевле, чем пересчитывать интерфейс приложения на каждом кадре жеста

// Фиксация раскладки: размеры и safeArea уходят в FBSMutableSceneSettings обеих сцен

- (void)pokeScene:(PLSceneSlot *)s {
    if (!s.scene) return;
    id m = [[s.scene settings] mutableCopy];
    if (!m) return;
    [self adjustSettings:m forScene:s.scene]; // хук FBScene применяет то же самое
    [s.scene updateSettings:m withTransitionContext:nil completion:nil];
    s.lastPoke = s.sceneSize;
}

// Хук FBScene прогоняет через этот метод каждое обновление настроек управляемой сцены,
// поэтому SpringBoard не может вернуть ей полный экран или отправить её в фон
- (BOOL)isManagedScene:(id)scene { return _managed[PLSceneID(scene)] != nil; }
- (BOOL)splitLandscape { return _landscape && _slots.count == 2; }

- (BOOL)adjustSettings:(id)m forScene:(id)scene {
    PLSceneSlot *s = _managed[PLSceneID(scene)];
    if (!s) return NO;
    // Что пытался выставить SpringBoard (фон / затенение): в лог только при расхождении
    SEL gf = NSSelectorFromString(@"isForeground"), go = NSSelectorFromString(@"isOccluded");
    if ([m respondsToSelector:gf] && [m respondsToSelector:go]) {
        BOOL fg = ((BOOL (*)(id, SEL))objc_msgSend)(m, gf), oc = ((BOOL (*)(id, SEL))objc_msgSend)(m, go);
        if ((!fg || oc) && !_lockHidden) PLDebugLog(@"intercept %@ fg=%d occ=%d -> force fg=1 occ=0", s.bid, fg, oc);
    }
    PLApplySettings(m, CGRectMake(0, 0, s.sceneSize.width, s.sceneSize.height), s.sceneInsets, !_lockHidden, [self sceneOrientation], !_landscape); // при блокировке foreground не форсируем
    return YES;
}

// Сцена возвращается в обычный режим: полный экран, указанное состояние foreground, презентер уничтожен
- (void)releaseSlot:(PLSceneSlot *)s foreground:(BOOL)fg {
    id scene = s.scene;
    if (scene) {
        NSString *sid = PLSceneID(scene);
        if (sid) [_managed removeObjectForKey:sid]; // removeObjectForKey:nil бросает исключение
        id m = [[scene settings] mutableCopy];
        if (m) {
            CGSize full = _landscape ? _logical : UIScreen.mainScreen.bounds.size; // сцена возвращается в размер текущей ориентации
            PLApplySettings(m, CGRectMake(0, 0, full.width, full.height), _ins, fg, [self realOrientation], NO);
            [scene updateSettings:m withTransitionContext:nil completion:nil];
        }
    }
    if (_focusedSlot == s) _focusedSlot = nil;
    [s.blur removeFromSuperview]; s.blur = nil;
    PLDestroyPresenter(s.presenter);
    [s.presView removeFromSuperview];
    [s.container removeFromSuperview];
    s.presenter = nil; s.scene = nil; s.presView = nil; s.placeholder = nil;
}

#pragma mark Жесты разделителя

- (void)dividerPan:(UIPanGestureRecognizer *)g {
    if (_swapping || _closing || _slots.count != 2) return;
    CGFloat usable = [self usableLength];
    if (g.state == UIGestureRecognizerStateBegan) {
        _panStart = _ratio; _lastSnap = -1; _shrinkIdx = -1; _draggingDivider = YES;
        [self beginBlurs]; // оба окна продолжают живой рендер; блюр создаётся только на время жеста
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:_content]; // в координатах _content: верно и при ручном развороте
        CGFloat d = _landscape ? t.x : t.y; // смещение вдоль оси раскладки
        CGFloat r = MIN(1 - kPLMinRatio, MAX(kPLMinRatio, _panStart + d / usable));
        // Магнитная фиксация 50/50, 65/35, 35/65 с откликом Taptic Engine при «залипании»
        CGFloat hit = -1;
        for (int i = 0; i < 3; i++) if (fabs(r - kPLSnaps[i]) < kPLSnapRange) { hit = kPLSnaps[i]; break; }
        if (hit >= 0) { r = hit; if (hit != _lastSnap) PLHaptic(UIImpactFeedbackStyleLight); }
        _lastSnap = hit;
        _ratio = r;
        [self applyLayout];
        // Блюр по направлению пальца (а не по смещению от старта): вверх/влево уменьшается первое окно, вниз/вправо второе.
        // В зоне |v| <= 30 pt/с остаётся прежний выбор, поэтому при развороте пальца блюр не перескакивает
        CGPoint vel = [g velocityInView:_content];
        CGFloat v = _landscape ? vel.x : vel.y;
        NSInteger idx = v < -30 ? 0 : (v > 30 ? 1 : _shrinkIdx);
        if (idx >= 0 && idx != _shrinkIdx) { _shrinkIdx = idx; [self setShrinkingIndex:idx]; }
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _draggingDivider = NO;
        [self endBlurs];
        if (_ratio > kPLCloseAt) [self closeSlotAtIndex:1];       // до упора вниз/вправо: закрывается второе окно
        else if (_ratio < 1 - kPLCloseAt) [self closeSlotAtIndex:0];
        else [self commitLayout];                                  // размеры уходят в сцены один раз, а не каждый кадр
    }
}

// Лёгкий нативный блюр с иконкой на сужаемом окне. Весь объект существует только между Began и Ended
- (void)beginBlurs {
    for (PLSceneSlot *s in _slots) {
        if (s.blur) continue;
        UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        v.frame = s.container.bounds; v.alpha = 0; v.userInteractionEnabled = NO;
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UIImageView *iv = [self iconViewForBundleID:s.bid];
        iv.center = CGPointMake(CGRectGetMidX(v.bounds), CGRectGetMidY(v.bounds));
        [v.contentView addSubview:iv];
        [s.container addSubview:v];
        s.blur = v;
    }
}
- (void)setShrinkingIndex:(NSInteger)idx {
    PLSceneSlot *shrinking = _slots[idx], *growing = _slots[1 - idx];
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        shrinking.blur.alpha = 1; growing.blur.alpha = 0; // расширяемое окно остаётся чистым
    } completion:nil];
}
- (void)endBlurs {
    _shrinkIdx = -1;
    for (PLSceneSlot *s in _slots) {
        UIVisualEffectView *v = s.blur; s.blur = nil;
        if (!v) continue;
        [UIView animateWithDuration:0.2 animations:^{ v.alpha = 0; } completion:^(BOOL f) { [v removeFromSuperview]; }]; // после жеста в памяти ничего не остаётся
    }
}

// Двойной тап: окна меняются местами пружиной iPhone Duo. Окно сохраняет свой размер (ratio зеркалится)
- (void)dividerDoubleTap:(UITapGestureRecognizer *)g {
    if (_swapping || _closing || _slots.count != 2) return;
    _swapping = YES;
    PLHaptic(UIImpactFeedbackStyleMedium);
    PLSceneSlot *a = _slots[0], *b = _slots[1];
    CGFloat newRatio = 1 - _ratio;
    PLSplitFrames nf = PLSplitLayout(_logical, _ins, newRatio, _landscape);
    CGRect pTop = nf.top, pBottom = nf.bottom, pGap = nf.gap;

    // Сначала новая раскладка уходит в сцены: приложения перестраиваются под конечные размеры ДО анимации,
    // поэтому в конце жеста ничего не пересчитывается и скачка нет
    _slots = [@[b, a] mutableCopy]; _ratio = newRatio;
    [self applyCorners]; // окна поменялись местами: плоские и скруглённые края тоже
    b.sceneSize = nf.top.size;    b.sceneInsets = [self insetsForIndex:0];
    a.sceneSize = nf.bottom.size; a.sceneInsets = [self insetsForIndex:1];
    [self anchorSlot:b atStart:YES logicalSize:nf.top.size]; // картинка сразу в конечном размере, контейнер её лишь обрезает
    [self anchorSlot:a atStart:NO logicalSize:nf.bottom.size];
    [self pokeScene:b]; [self pokeScene:a]; // не commitLayout: он взял бы размеры из ещё не анимированных контейнеров
    [self refreshStatusBarStyle];

    [_content bringSubviewToFront:a.container];
    [_content bringSubviewToFront:_divider];
    __weak typeof(self) weakSelf = self;
    // Только center и bounds: ни transform, ни frame, поэтому пружина не борется сама с собой
    [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0 options:0 animations:^{
        a.container.bounds = CGRectMake(0, 0, pBottom.size.width, pBottom.size.height);
        a.container.center = CGPointMake(CGRectGetMidX(pBottom), CGRectGetMidY(pBottom));
        b.container.bounds = CGRectMake(0, 0, pTop.size.width, pTop.size.height);
        b.container.center = CGPointMake(CGRectGetMidX(pTop), CGRectGetMidY(pTop));
        [weakSelf setDividerCenter:CGPointMake(CGRectGetMidX(pGap), CGRectGetMidY(pGap))];
    } completion:^(BOOL f) {
        typeof(self) s = weakSelf; if (!s) return;
        s->_swapping = NO;
        // Явно подтверждаем итог: каждое окно заполняет свой слот, сцены получают актуальные настройки без ожидания касания
        [s applyLayout];
        for (PLSceneSlot *sl in s->_slots) {
            sl.sceneSize = sl.container.bounds.size;
            sl.presView.frame = sl.container.bounds;
            [s pokeScene:sl];
        }
    }];
}
- (void)setDividerCenter:(CGPoint)c { _divider.center = c; }

#pragma mark Блокировка экрана и «пробуждение» окон

// Блокировка не закрывает Split: окно прячется, презентеры отдыхают, раскладка и пропорции сохраняются
- (void)handleDeviceLocked:(BOOL)locked {
    if (!_splitWin) return;
    if (locked) {
        if (_lockHidden) return;
        _lockHidden = YES; // с этого момента хук не удерживает сцены в foreground
        for (PLSceneSlot *s in _slots) PLCall(s.presenter, @"deactivate");
        [self stopMotion]; // датчик не работает при заблокированном экране
        _splitWin.hidden = YES;
        return;
    }
    if (!_lockHidden) return;
    _lockHidden = NO;
    _unlockGraceUntil = CACurrentMediaTime() + 1.2; // защитное окно для dismissSplitIfHome
    _splitWin.hidden = NO;
    [self startMotion];
    // Разблокировка: оба окна сразу закрыты матовыми карточками, но презентеры восстанавливаются по очереди (0 и 0.18 с):
    // на 4 ГБ ОЗУ одновременный рендер двух тяжёлых сцен в один кадр приводил к jetsam и вылету YouTube
    NSArray<PLSceneSlot *> *slots = [_slots copy];
    NSUInteger ep = _epoch;
    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < slots.count; i++) {
        PLSceneSlot *sl = slots[i];
        UIView *card = [self addShieldCardToSlot:sl];
        NSTimeInterval delay = i * 0.18;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) me = weakSelf;
            if (me && me->_epoch == ep && [me->_slots containsObject:sl]) [me restoreSlotAfterUnlock:sl];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((delay + 0.30) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.2 animations:^{ card.alpha = 0; } completion:^(BOOL f) { [card removeFromSuperview]; }];
        });
    }
}

// Одно окно после сна: если система выгрузила приложение из памяти, Split не закрывается, а приложение мягко
// перезапускается в тот же слот (заглушка с иконкой, затем обычное ожидание сцены); иначе пересоздаётся презентер
- (void)restoreSlotAfterUnlock:(PLSceneSlot *)s {
    id scene = PLSceneForBundleID(s.bid);
    if (scene) { s.scene = scene; [self recreatePresenterForSlot:s]; return; }
    PLDebugLog(@"unlock: сцена %@ выгружена, перезапуск", s.bid);
    id old = s.scene;
    if (old) { NSString *sid = PLSceneID(old); if (sid) [_managed removeObjectForKey:sid]; }
    PLDestroyPresenter(s.presenter);
    [s.presView removeFromSuperview];
    s.presenter = nil; s.presView = nil; s.scene = nil;
    if (!s.placeholder) [self showPlaceholderInSlot:s];
    s.placeholder.alpha = 1;
    // Пауза 0.4 с: экран блокировки ещё стабилизируется, и запуск тяжёлого приложения на пике пробуждения jetsam убивает на 4 ГБ ОЗУ
    NSUInteger ep = _epoch;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) me = weakSelf;
        if (!me || me->_epoch != ep || ![me->_slots containsObject:s]) return;
        PLLaunch(s.bid);
        [me awaitSceneForSlot:s epoch:ep tries:kPLSceneTries];
    });
}

// На рабочем столе нет переднего приложения; при разблокировке SpringBoard может на миг показать его заново
- (void)dismissSplitIfHome {
    if (!_splitWin || _lockHidden || PLFrontBundleID()) return;
    if (_kbHeight > 0 || _kbClip > 0) return; // пока открыта клавиатура, Split не закрываем
    if (CACurrentMediaTime() < _unlockGraceUntil) return; // сразу после разблокировки передний план на миг пуст, Split не закрываем
    [self dismissSplitAnimated:NO];
}

// Новый презентер с уникальным id вместо оставшегося от сна: старый после блокировки теряет привязку к буферу экрана.
// Сначала создаётся и вставляется новый, потом уничтожается старый
- (void)recreatePresenterForSlot:(PLSceneSlot *)s {
    if (!s.scene) return;
    id fresh = PLCreatePresenter(s.scene, [NSString stringWithFormat:@"com.ilka.palets.unlock.%lu", (unsigned long)(++_unlockSeq)]);
    UIView *fv = PLPresenterView(fresh);
    if (!fv) { PLDestroyPresenter(fresh); return; }
    UIView *old = s.presView;
    [s.container insertSubview:fv atIndex:0]; // под карточкой-щитом
    PLDestroyPresenter(s.presenter);
    [old removeFromSuperview];
    s.presenter = fresh; s.presView = fv;
    NSUInteger idx = [_slots indexOfObject:s];
    if (idx != NSNotFound) [self anchorSlot:s atStart:idx == 0];
    PLDebugLog(@"unlock: презентер %@ пересоздан", s.bid);
    [self pokeScene:s];
}

// Принудительное пробуждение сцены: деактивация и активация презентера + свежие настройки foreground и frame
- (void)wakeSlot:(PLSceneSlot *)s {
    if (!s.scene) return;
    PLDebugLog(@"wakeSlot %@ scene=%@", s.bid, PLSceneID(s.scene));
    // Презентер НЕ пересоздаётся: уничтожение отвязывает живой IOSurface, и до первого нового кадра окно было бы чёрным.
    // Остаётся один стабильный презентер на слот; обновляются только активация и настройки сцены
    PLCall(s.presenter, @"activate");
    [self pokeScene:s];
}

// Мгновенный снимок первого окна держится поверх, пока SpringBoard переключает передний план на второе приложение
// Матовая карточка с иконкой приложения внутри контейнера слота: следует за его размером при любой раскладке
- (UIView *)addShieldCardToSlot:(PLSceneSlot *)s {
    UIView *card = [[UIView alloc] initWithFrame:s.container.bounds];
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    card.backgroundColor = [UIColor colorWithWhite:0.14 alpha:1];
    UIImageView *iv = [self iconViewForBundleID:s.bid];
    iv.center = CGPointMake(CGRectGetMidX(card.bounds), CGRectGetMidY(card.bounds));
    [card addSubview:iv];
    [s.container addSubview:card];
    return card;
}

// snapshotViewAfterScreenUpdates: на слое чужого процесса в iOS 18 возвращает пустоту, поэтому щит это карточка с иконкой
- (void)beginShieldOverSlot:(PLSceneSlot *)first {
    [_shield removeFromSuperview];
    _shield = [self addShieldCardToSlot:first]; _shieldSlot = first;
}

// Вторая сцена встроена: будим первую сразу, через 0.08 и 0.3 с, затем растворяем снимок
- (void)wakeFirstAfterEmbed {
    PLSceneSlot *first = _shieldSlot; UIView *shield = _shield;
    if (!first || !shield) return;
    _shield = nil; _shieldSlot = nil;
    // Никаких повторных wakeSlot: серия пробуждений заставляла окна дёргаться и мерцать. Карточка просто растворяется
    NSUInteger ep = _epoch;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) s = weakSelf;
        if (!s || s->_epoch != ep) { [shield removeFromSuperview]; return; }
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
    PLDebugLog(@"close slot %lu alive=%@ dead=%@", (unsigned long)idx, alive.bid, dead.bid);
    CGSize full = _content.bounds.size; // 100% окна
    alive.sceneSize = _logical; alive.sceneInsets = _ins; // приложение перестраивается под весь экран параллельно анимации
    [self pokeScene:alive];
    alive.presView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // Смещение уходящего окна по оси раскладки
    CGFloat dir = idx == 1 ? 60 : -60;
    CGAffineTransform away = _landscape ? CGAffineTransformMakeTranslation(dir, 0) : CGAffineTransformMakeTranslation(0, dir);
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.95 initialSpringVelocity:0 options:0 animations:^{
        alive.container.frame = CGRectMake(0, 0, full.width, full.height);
        alive.container.layer.cornerRadius = 0;
        dead.container.alpha = 0;
        dead.container.transform = away;
        [weakSelf setDividerAlpha:0];
    } completion:^(BOOL f) {
        typeof(self) s = weakSelf; if (!s) return;
        [s releaseSlot:dead foreground:NO];
        PLLaunch(alive.bid); // SpringBoard делает выжившее приложение штатным передним
        // Окно Split держится ещё 0.35 с, пока системный переход не выведет приложение на передний план, и только потом растворяется
        NSUInteger ep = s->_epoch;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) me = weakSelf;
            if (me && me->_epoch == ep) [me teardownAnimated:YES];
        });
    }];
}
- (void)setDividerAlpha:(CGFloat)a { _divider.alpha = a; }
- (BOOL)landscapeFlag { return _landscape; }

- (void)dismissSplitAnimated:(BOOL)animated {
    if (!_splitWin) return;
    for (PLSceneSlot *s in [_slots copy]) [self releaseSlot:s foreground:NO];
    [self teardownAnimated:animated];
}

// Полная выгрузка: после этого от Split не остаётся ни окон, ни вью, ни презентеров
- (void)teardownAnimated:(BOOL)animated {
    _epoch++;
    [_shield removeFromSuperview]; _shield = nil; _shieldSlot = nil; _lockHidden = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillChangeFrameNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardDidShowNotification object:nil];
    [self stopMotion];
    for (PLSceneSlot *sl in _slots) { [sl.blur removeFromSuperview]; sl.blur = nil; }
    _focusedSlot = nil; _kbHeight = 0; _kbClip = 0; _shrinkIdx = -1;
    UIWindow *w = _splitWin;
    NSArray<PLSceneSlot *> *left = [_slots copy];
    _splitWin = nil; _divider = nil; _cap = nil; _content = nil; _slots = nil; _swapping = NO; _closing = NO;
    void (^finish)(void) = ^{
        for (PLSceneSlot *s in left) { PLDestroyPresenter(s.presenter); [s.presView removeFromSuperview]; }
        w.hidden = YES;
    };
    if (!animated) { finish(); [_managed removeAllObjects]; return; }
    [_managed removeAllObjects]; // с этого момента хук не вмешивается в настройки
    [UIView animateWithDuration:0.2 animations:^{ w.alpha = 0; } completion:^(BOOL f) { finish(); }];
}

@end
