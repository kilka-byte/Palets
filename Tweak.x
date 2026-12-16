// Palets: боковая панель приложений с оконным менеджером. iOS 15.0 – 26.x, rootless, Theos.
// Настройки (домен com.ilka.palets) описываются в paletsprefs/Resources/Root.plist.
// Аварийное отключение: файл PL_OFF_FILE (создаётся сам после 3 неудачных стартов).

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <rootless.h> // ROOT_PATH_NS: префикс джейлбрейка без жёстко вшитого /var/jb
#import "PLWindowManager.h" // оконный менеджер: Drag & Drop, Split View, разделитель
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>

#pragma mark - Константы

// Файлы защиты лежат в /var/mobile (раздел данных), а не внутри jbroot, поэтому без ROOT_PATH
#define PL_OFF_FILE "/var/mobile/Library/Caches/pl_off"
#define PL_GUARD_FILE "/var/mobile/Library/Caches/pl_loading"
#define PL_SUITE @"com.ilka.palets"
#define PL_NOTIFY "com.ilka.palets/prefschanged"
#define PL_LEVEL (UIWindowLevelNormal + 100) // ниже статус-бара и баннеров

// Защита от бутлупа
static const int     kPLMaxFails      = 3;
static const int64_t kPLGuardSeconds  = 20; // сколько SpringBoard должен прожить, чтобы старт считался удачным

// Геометрия: все размеры в одном месте вместо чисел по коду
static const CGFloat kPLHitWidth      = 24;   // зона касания у кромки
static const CGFloat kPLHitPadding    = 12;   // запас зоны касания сверху и снизу от полоски
static const CGFloat kPLCapInset      = 2;    // отступ полоски от кромки
static const CGFloat kPLSafeGap       = 8;    // минимальный зазор полоски до Safe Area
static const CGFloat kPLPanelWidth    = 86;
static const CGFloat kPLPanelWidthBig = 96;   // режим крупных иконок
static const CGFloat kPLPanelMargin   = 12;
static const CGFloat kPLPanelTop      = 10;
static const CGFloat kPLPanelBar      = 52;   // высота нижних кнопок
static const CGFloat kPLRowHeight     = 80;   // ячейка 74 + интервал 6
static const CGFloat kPLRowHeightBig  = 70;   // ячейка 64 + интервал 6, без подписи
static const CGFloat kPLPeek          = 16;   // сдвиг полоски за край перед «выездом»
static const CGFloat kPLCardMaxHeight = 560;
static const CGFloat kPLCardSide      = 16;
static const CGFloat kPLCorner        = 24;
static const CGFloat kPLOpenSlide     = 60;
static const CGFloat kPLCardSlide     = 70;

// Жесты
static const CGFloat kPLOpenSwipe     = 10;
static const CGFloat kPLLargeHomeIcon = 66;   // обычные значки iPhone не шире 64 pt
static const CGFloat kPLCloseSwipe    = 28;
static const CGFloat kPLDragTear      = 24;   // на сколько pt палец должен выйти за границу меню, чтобы иконка «оторвалась»
static const CGFloat kPLDragIconSize  = 60;   // размер иконки под пальцем до увеличения 1.15

// Тёмный вариант иконки (iOS 15–17): светлые иконки затемняются сильнее тёмных
static const CGFloat kPLLightIconLuma = 0.6;
static const CGFloat kPLDimLight      = 0.45;
static const CGFloat kPLDimDark       = 0.18;

typedef NS_ENUM(NSInteger, PLSide)  { PLSideLeft = 0, PLSideRight = 1 };
typedef NS_ENUM(NSInteger, PLTheme) { PLThemeSystem = 0, PLThemeLight = 1, PLThemeDark = 2, PLThemeSchedule = 3 };

#pragma mark - Приватные интерфейсы

@interface SBApplication : NSObject
@property (nonatomic, readonly) NSString *displayName;
@property (nonatomic, readonly) NSString *bundleIdentifier;
@end

@interface SBApplicationController : NSObject
+ (instancetype)sharedInstance;
- (SBApplication *)applicationWithBundleIdentifier:(NSString *)bundleIdentifier;
- (NSArray *)allApplications;
@end

@interface SBWindowScene : UIWindowScene
@end

@interface SBWindowSceneManager : NSObject
@property (nonatomic, readonly) SBWindowScene *activeDisplayWindowScene;
@end

@interface SpringBoard : UIApplication
@property (nonatomic, readonly) SBWindowSceneManager *windowSceneManager;
- (BOOL)launchApplicationWithIdentifier:(NSString *)identifier suspended:(BOOL)suspended;
@end

@interface UIImage (PLPrivate)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleIdentifier format:(int)format scale:(CGFloat)scale;
@end

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end

#pragma mark - Глобальные кэши

static NSArray<NSDictionary *> *gApps;  // список [{id,name}] без иконок; только main thread
static UIUserInterfaceStyle gStyle;     // эффективный стиль твика; 0 = ещё не вычислен
static UIUserInterfaceStyle gForcedStyle; // override темы; Unspecified = системная
static BOOL gSystemTheme;               // тема «Как в системе»: вид значков задаёт рабочий стол
static __weak UIWindow *gPrevKey;       // ключевое окно SpringBoard до открытия клавиатуры

// NSCache сам освобождает память под давлением; лимит ограничивает пик на устройствах с 4 ГБ
static NSCache *PLIcons(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 45; });
    return cache;
}

#pragma mark - Утилиты

// Разбор списка bundle id из настроек (допускаются запятые, пробелы, переводы строк)
static NSArray *PLSplit(NSString *s) {
    NSMutableArray *a = [NSMutableArray array];
    for (NSString *p in [s componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", \n;"]])
        if (p.length) [a addObject:p];
    return a;
}

// Генератор создаётся по событию: в покое Taptic Engine не удерживается
static void PLHaptic(UIImpactFeedbackStyle style) {
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:style] impactOccurred];
}

// Код .lproj для языка системы: у китайского и португальского он не равен префиксу
static NSString *PLLangCode(NSString *lang) {
    NSArray<NSString *> *p = [lang componentsSeparatedByString:@"-"];
    NSString *base = p.firstObject;
    if ([base isEqualToString:@"pt"]) return @"pt-BR";
    if (![base isEqualToString:@"zh"]) return base;
    for (NSString *t in @[@"Hant", @"TW", @"HK", @"MO"])
        if ([p containsObject:t]) return @"zh-Hant";
    return @"zh-Hans";
}

// Локализация из бандла настроек. Язык выбираем сами: SpringBoard не обязан поддерживать be/kk
static NSString *PLLoc(NSString *key, NSString *def) {
    static NSBundle *strings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *base = [NSBundle bundleWithPath:ROOT_PATH_NS(@"/Library/PreferenceBundles/PaletsPrefs.bundle")];
        NSString *code = @"en"; // английский — база
        for (NSString *lang in NSLocale.preferredLanguages) {
            NSString *c = PLLangCode(lang);
            if ([base.localizations containsObject:c] || [c isEqualToString:@"en"]) { code = c; break; }
        }
        NSString *path = [base pathForResource:code ofType:@"lproj"];
        if (path) strings = [NSBundle bundleWithPath:path];
    });
    return strings ? [strings localizedStringForKey:key value:def table:@"Localizable"] : def;
}

// "HH:mm" -> минуты от полуночи; при мусоре в настройке берём значение по умолчанию
static NSInteger PLMinutes(NSString *s, NSInteger fallback) {
    NSArray<NSString *> *p = [s componentsSeparatedByString:@":"];
    if (p.count != 2 || !p[0].length || !p[1].length) return fallback;
    NSInteger h = p[0].integerValue, m = p[1].integerValue;
    return (h >= 0 && h < 24 && m >= 0 && m < 60) ? h * 60 + m : fallback;
}

// Расписание вычисляется по запросу: ни таймеров, ни расхода батареи
static BOOL PLIsDarkBySchedule(NSString *start, NSString *end) {
    NSInteger from = PLMinutes(start, 21 * 60), to = PLMinutes(end, 7 * 60);
    NSDateComponents *c = [NSCalendar.currentCalendar components:NSCalendarUnitHour | NSCalendarUnitMinute fromDate:NSDate.date];
    NSInteger now = c.hour * 60 + c.minute;
    if (from <= to) return now >= from && now < to; // интервал внутри суток (равные значения = всегда светлая)
    return now >= from || now < to;                 // переход через полночь
}

#pragma mark - Материалы (blur / Liquid Glass)

// Класс берётся в рантайме, поэтому SDK 26 для сборки не нужен
static Class PLGlassClass(void) {
    if (@available(iOS 26.0, *)) return NSClassFromString(@"UIGlassEffect");
    return Nil;
}

static UIVisualEffect *PLGlassEffect(void) {
    Class cls = PLGlassClass();
    if (cls) {
        SEL make = NSSelectorFromString(@"effectWithStyle:"); // 0 = regular
        if ([cls respondsToSelector:make]) return ((id (*)(id, SEL, NSInteger))objc_msgSend)(cls, make, 0);
        if ([cls respondsToSelector:@selector(new)]) return [cls new];
    }
    // iOS 15–18: плотный материал, при принудительной теме — её фиксированный вариант
    UIBlurEffectStyle style = UIBlurEffectStyleSystemChromeMaterial;
    if (gForcedStyle == UIUserInterfaceStyleDark) style = UIBlurEffectStyleSystemChromeMaterialDark;
    else if (gForcedStyle == UIUserInterfaceStyleLight) style = UIBlurEffectStyleSystemChromeMaterialLight;
    return [UIBlurEffect effectWithStyle:style];
}

// Блик по контуру. CGColor не следует за темой сам, поэтому цвет разрешается явно
static void PLRim(UIView *v) {
    if (PLGlassClass()) return; // у Liquid Glass блик свой
    UIColor *rim = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
        return [UIColor colorWithWhite:1 alpha:t.userInterfaceStyle == UIUserInterfaceStyleDark ? 0.16 : 0.28];
    }];
    UITraitCollection *tc = [UITraitCollection traitCollectionWithUserInterfaceStyle:gStyle];
    v.layer.borderColor = [rim resolvedColorWithTraitCollection:tc].CGColor;
}

// Форма материала. Стекло игнорирует layer.cornerRadius, ему нужен cornerConfiguration
static void PLStyle(UIVisualEffectView *v, CGFloat r) {
    if (PLGlassClass()) {
        Class radiusCls = NSClassFromString(@"UICornerRadius"), confCls = NSClassFromString(@"UICornerConfiguration");
        SEL fixed = NSSelectorFromString(@"fixedRadius:"), uniform = NSSelectorFromString(@"configurationWithUniformRadius:");
        SEL set = NSSelectorFromString(@"setCornerConfiguration:");
        if ([radiusCls respondsToSelector:fixed] && [confCls respondsToSelector:uniform] && [v respondsToSelector:set]) {
            id radius = ((id (*)(id, SEL, CGFloat))objc_msgSend)(radiusCls, fixed, r);
            id conf = ((id (*)(id, SEL, id))objc_msgSend)(confCls, uniform, radius);
            ((void (*)(id, SEL, id))objc_msgSend)(v, set, conf);
            return; // обводка не нужна: у стекла собственный блик по краю
        }
    }
    v.clipsToBounds = YES;
    v.layer.cornerRadius = r;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.layer.borderWidth = 0.5;
    PLRim(v);
}

// Apple не рекомендует анимировать alpha у стекла: вместо этого анимируется сам effect
static void PLSetShown(UIVisualEffectView *v, BOOL shown) {
    if (PLGlassClass()) {
        v.effect = shown ? PLGlassEffect() : nil;
        v.contentView.alpha = shown ? 1 : 0;
    } else {
        v.alpha = shown ? 1 : 0;
    }
}

#pragma mark - Материал с внешней тенью

// Сам blur обрезается (clipsToBounds), поэтому тень — соседний вью, повторяющий все изменения
@interface PLGlassView : UIVisualEffectView
@end

// Плавное изменение контура внутри UIView-анимации: сами пути UIKit не анимирует
static void PLSetPath(CALayer *layer, NSString *key, CGPathRef path) {
    id old = [layer valueForKey:key];
    [layer setValue:(__bridge id)path forKey:key];
    NSTimeInterval duration = UIView.inheritedAnimationDuration;
    if (!old || duration <= 0) return;
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:key];
    a.fromValue = old;
    a.duration = duration;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [layer addAnimation:a forKey:key];
}

@implementation PLGlassView { UIView *_shadow; CAShapeLayer *_cutout; CGRect _pathBounds; }
- (void)didMoveToSuperview {
    [super didMoveToSuperview];
    if (!self.superview || _shadow || PLGlassClass()) return; // у Liquid Glass тень своя
    _shadow = [UIView new];
    _shadow.userInteractionEnabled = NO;
    _shadow.layer.shadowColor = UIColor.blackColor.CGColor;
    _shadow.layer.shadowOpacity = 0.20;
    _shadow.layer.shadowRadius = 22;
    _shadow.layer.shadowOffset = CGSizeMake(0, 8);
    // Вырез под самим стеклом: иначе blur подхватит тень и помутнеет
    _cutout = [CAShapeLayer layer];
    _cutout.fillRule = kCAFillRuleEvenOdd;
    _shadow.layer.mask = _cutout;
    _pathBounds = CGRectNull;
    UIView *lowest = self; // все тени лежат под всеми стёклами
    for (UIView *v in self.superview.subviews)
        if ([v isKindOfClass:PLGlassView.class]) { lowest = v; break; }
    [self.superview insertSubview:_shadow belowSubview:lowest];
    [self syncShadow];
}
- (void)syncShadow {
    if (!_shadow) return;
    _shadow.bounds = self.bounds;
    _shadow.center = self.center;
    _shadow.transform = self.transform;
    _shadow.alpha = self.effect ? self.alpha : 0;
    _shadow.hidden = self.hidden;
    CGRect b = _shadow.bounds;
    if (CGRectEqualToRect(b, _pathBounds)) return; // путь пересчитывается только при смене размера
    _pathBounds = b;
    UIBezierPath *shape = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:kPLCorner];
    UIBezierPath *outside = [UIBezierPath bezierPathWithRect:CGRectInset(b, -64, -64)];
    [outside appendPath:shape];
    PLSetPath(_shadow.layer, @"shadowPath", shape.CGPath);
    PLSetPath(_cutout, @"path", outside.CGPath);
}
- (void)setFrame:(CGRect)frame { [super setFrame:frame]; [self syncShadow]; }
- (void)setBounds:(CGRect)bounds { [super setBounds:bounds]; [self syncShadow]; }
- (void)setCenter:(CGPoint)center { [super setCenter:center]; [self syncShadow]; }
- (void)setTransform:(CGAffineTransform)transform { [super setTransform:transform]; [self syncShadow]; }
- (void)setAlpha:(CGFloat)alpha { [super setAlpha:alpha]; [self syncShadow]; }
- (void)setHidden:(BOOL)hidden { [super setHidden:hidden]; [self syncShadow]; }
- (void)setEffect:(UIVisualEffect *)effect { [super setEffect:effect]; [self syncShadow]; }
- (void)removeFromSuperview {
    [_shadow removeFromSuperview];
    _shadow = nil; _cutout = nil;
    [super removeFromSuperview];
}
@end

#pragma mark - Иконки

static id PLSharedIconController(void) {
    Class cls = objc_getClass("SBIconController");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
}

// Безопасный вызов геттера приватного объекта по имени
static id PLGet(id target, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    return [target respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(target, sel) : nil;
}

// Модель иконок SpringBoard (nil, если API недоступно)
static id PLIconModel(void) {
    id ic = PLSharedIconController();
    return PLGet(ic, @"model") ?: PLGet(ic, @"iconModel");
}

// Приватный селектор с сигнатурой (icon, объект, options): типы проверяются до вызова
static UIImage *PLStyledIcon(id cache, NSString *name, id icon, id look) {
    SEL sel = NSSelectorFromString(name);
    if (!look || ![cache respondsToSelector:sel]) return nil;
    NSMethodSignature *sig = [cache methodSignatureForSelector:sel];
    if (sig.numberOfArguments != 5 || sig.methodReturnType[0] != '@' || [sig getArgumentTypeAtIndex:3][0] != '@') return nil;
    id r = ((id (*)(id, SEL, id, id, NSUInteger))objc_msgSend)(cache, sel, icon, look, 0);
    return [r isKindOfClass:UIImage.class] ? r : nil;
}

// Вид значков рабочего стола (не путать с темой подложки)
typedef NS_ENUM(NSInteger, PLIconLook) { PLIconLookLight, PLIconLookDark, PLIconLookTinted, PLIconLookOther };

// Свойство берётся у SBIconController, его iconManager или родительских контроллеров
static id PLHomeProperty(NSArray<NSString *> *names) {
    id ic = PLSharedIconController();
    NSMutableArray *owners = [NSMutableArray array];
    if (ic) [owners addObject:ic];
    id mgr = PLGet(ic, @"iconManager");
    if (mgr) [owners addObject:mgr];
    if ([ic isKindOfClass:UIViewController.class])
        for (UIViewController *p = [(UIViewController *)ic parentViewController]; p; p = p.parentViewController) [owners addObject:p];
    for (id owner in owners)
        for (NSString *name in names) {
            id value = PLGet(owner, name);
            if (value) return value;
        }
    return nil;
}

// appearance — уже разрешённый вид (в т.ч. «Авто ночью»), configuration — настройка пользователя
static PLIconLook PLHomeLook(id *appearanceOut, UIColor **tintOut) {
    id look = PLHomeProperty(@[@"effectiveIconImageAppearance", @"currentIconImageAppearance"]);
    id conf = PLHomeProperty(@[@"effectiveIconImageStyleConfiguration", @"currentIconImageStyleConfiguration"]);
    id tint = PLGet(look, @"tintColor") ?: PLGet(conf, @"tintColor");
    *appearanceOut = look;
    *tintOut = [tint isKindOfClass:UIColor.class] ? tint : nil;
    NSString *name = look ? NSStringFromClass([look class]) : (conf ? NSStringFromClass([conf class]) : @"");
    if ([name containsString:@"Tinted"]) return PLIconLookTinted;
    if ([name containsString:@"Clear"]) return PLIconLookOther;
    if ([name containsString:@"WithLightIcons"]) return PLIconLookLight;
    if (!look && [name containsString:@"Automatic"])
        return UIScreen.mainScreen.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? PLIconLookDark : PLIconLookLight;
    if ([name containsString:@"Dark"]) return PLIconLookDark;
    return PLIconLookLight; // неизвестно = светлые (заводской вид), тема подложки не влияет
}

// iOS 18+: картинка из кэша рабочего стола строго в его конфигурации
static UIImage *PLHomeScreenIcon(NSString *bid, PLIconLook look, id appearance, UIColor *tint, UITraitCollection *tc) {
    id model = PLIconModel();
    SEL get = NSSelectorFromString(@"applicationIconForBundleIdentifier:");
    if (![model respondsToSelector:get]) return nil;
    id icon = ((id (*)(id, SEL, id))objc_msgSend)(model, get, bid);
    if (!icon) return nil;
    id ic = PLSharedIconController();
    id mgr = PLGet(ic, @"iconManager");
    NSMutableArray *caches = [NSMutableArray array];
    id c = PLGet(ic, @"homescreenIconImageCache"); if (c) [caches addObject:c];
    c = PLGet(mgr, @"iconImageCache"); if (c) [caches addObject:c];
    c = PLGet(ic, @"tableUIIconImageCache"); if (c) [caches addObject:c]; // последним: картинки мелкие
    // imageForIcon: без вида ненадёжен для светлых (и для тонированных, если можем покрасить сами)
    BOOL plainOK = look == PLIconLookDark || look == PLIconLookOther || (look == PLIconLookTinted && !tint);
    SEL image = NSSelectorFromString(@"imageForIcon:");
    for (id cache in caches) {
        UIImage *styled = PLStyledIcon(cache, @"imageForIcon:imageAppearance:options:", icon, appearance)
            ?: PLStyledIcon(cache, @"imageForIcon:compatibleWithTraitCollection:options:", icon, tc);
        if (styled) return styled;
        if (!plainOK || ![cache respondsToSelector:image]) continue;
        id result = ((id (*)(id, SEL, id))objc_msgSend)(cache, image, icon);
        if ([result isKindOfClass:UIImage.class]) return result;
    }
    return nil;
}

// BOOL-геттер без аргументов или с одним объектом; NO в found, если метода нет
static BOOL PLBool(id target, NSString *name, id arg, BOOL *found) {
    SEL sel = NSSelectorFromString(name);
    *found = [target respondsToSelector:sel];
    if (!*found) return NO;
    if ([name hasSuffix:@":"]) return ((BOOL (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
}

// Состояние «солнца» (методы из дампа iOS 18.2): берётся первый доступный источник
static BOOL PLHomeWallpaperDimmed(void) {
    id ic = PLSharedIconController(), mgr = PLGet(ic, @"iconManager");
    BOOL found = NO;
    BOOL dim = PLBool(mgr, @"currentHomeScreenWallpaperDimState", nil, &found);
    if (found) return dim;
    dim = PLBool(ic, @"isHomeScreenWallpaperDimmedForIconManager:", mgr, &found);
    if (found) return dim;
    Class cls = objc_getClass("SBWallpaperController");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return NO;
    id wallpaper = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
    return PLBool(wallpaper, @"homeScreenWallpaperDimming", nil, &found);
}

// Тёмная ли подложка рабочего стола («солнце» или тёмные значки)
static BOOL PLHomeBackdropDark(void) {
    if (PLHomeWallpaperDimmed()) return YES;
    id appearance = nil;
    UIColor *tint = nil;
    return PLHomeLook(&appearance, &tint) == PLIconLookDark;
}

// Программное тонирование: обесцветить, умножить на оттенок, вернуть исходную альфу
static UIImage *PLTintIcon(UIImage *img, UIColor *tint) {
    CGRect r = (CGRect){CGPointZero, img.size};
    return [[[UIGraphicsImageRenderer alloc] initWithSize:r.size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:r];
        [UIColor.whiteColor setFill]; UIRectFillUsingBlendMode(r, kCGBlendModeSaturation);
        [tint setFill]; UIRectFillUsingBlendMode(r, kCGBlendModeMultiply);
        [img drawInRect:r blendMode:kCGBlendModeDestinationIn alpha:1];
    }];
}

// Средняя яркость: картинка сжимается в 1 пиксель, это дешевле любого фильтра
static CGFloat PLLuma(UIImage *img) {
    uint8_t px[4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!ctx) return 0;
    CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), img.CGImage);
    CGContextRelease(ctx);
    return (0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2]) / 255.0;
}

// Масштабированная иконка с кэшем по bid, размеру и виду
static UIImage *PLIcon(NSString *bid, CGFloat sz) {
    UIUserInterfaceStyle st = gStyle ?: UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    BOOL modern = NO;
    if (@available(iOS 18.0, *)) modern = YES;
    id appearance = nil;
    UIColor *tint = nil;
    PLIconLook look = modern ? PLHomeLook(&appearance, &tint) : PLIconLookLight;
    // До iOS 18 значки рабочего стола всегда светлые: в «Как в системе» их не темним
    BOOL dark = modern ? look == PLIconLookDark : (!gSystemTheme && st == UIUserInterfaceStyleDark);
    NSString *key = [NSString stringWithFormat:@"%@@%d@%d@%d@%@", bid, (int)sz, (int)look, dark, tint.description ?: @""];
    UIImage *cached = [PLIcons() objectForKey:key];
    if (cached) return cached;

    // Трейты берутся от вида значков, а не от темы подложки
    UITraitCollection *tc = [UITraitCollection traitCollectionWithUserInterfaceStyle:
                             dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight];
    __block UIImage *raw = modern ? PLHomeScreenIcon(bid, look, appearance, tint, tc) : nil;
    if (!raw && [UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) {
        [tc performAsCurrentTraitCollection:^{
            raw = [UIImage _applicationIconImageForBundleIdentifier:bid format:2 scale:UIScreen.mainScreen.scale];
        }];
        if (raw && look == PLIconLookTinted && tint) raw = PLTintIcon(raw, tint);
    }
    if (!raw) return nil;

    BOOL darken = !modern && dark; // до iOS 18 тёмный вариант рисуем сами
    CGFloat dim = darken ? (PLLuma(raw) > kPLLightIconLuma ? kPLDimLight : kPLDimDark) : 0;
    CGRect r = CGRectMake(0, 0, sz, sz);
    UIImage *result = [[[UIGraphicsImageRenderer alloc] initWithSize:r.size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [raw drawInRect:r];
        if (darken) { // SourceAtop сохраняет прозрачные углы
            [[UIColor colorWithWhite:0 alpha:dim] setFill];
            UIRectFillUsingBlendMode(r, kCGBlendModeSourceAtop);
        }
    }];
    [PLIcons() setObject:result forKey:key];
    return result;
}

#pragma mark - Размер значков рабочего стола

typedef struct { CGSize size; CGFloat scale, radius; } PLImageInfo; // раскладка SBIconImageInfo

// Значок из сетки рабочего стола: в Dock и App Library подписей нет никогда, по ним судить нельзя
static BOOL PLIsRootIconView(UIView *v) {
    NSString *loc = PLGet(v, @"location") ?: PLGet(v, @"iconLocation");
    if ([loc isKindOfClass:NSString.class]) return [loc containsString:@"Root"];
    for (UIView *p = v.superview; p; p = p.superview) { // запасная проверка по предкам
        NSString *n = NSStringFromClass(p.class);
        if ([n containsString:@"Dock"] || [n containsString:@"Library"]) return NO;
    }
    return YES;
}

// «Крупные» на iOS 18: подписи отключены или значок не уже kPLLargeHomeIcon
static BOOL PLHomeUsesLargeIcons(void) {
    static BOOL last = NO; // пока значков не видно, сохраняем прошлый ответ
    if (@available(iOS 18.0, *)) {
        if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) return NO;
        id ic = PLSharedIconController();
        NSMutableArray<UIView *> *queue = [NSMutableArray array];
        for (id vc in @[PLGet(PLGet(ic, @"iconManager"), @"rootFolderController") ?: NSNull.null, ic ?: NSNull.null])
            if ([vc isKindOfClass:UIViewController.class] && [vc isViewLoaded]) [queue addObject:[(UIViewController *)vc view]];
        Class iconView = objc_getClass("SBIconView");
        SEL info = NSSelectorFromString(@"iconImageInfo");
        SEL area = NSSelectorFromString(@"allowsLabelArea"), alpha = NSSelectorFromString(@"iconLabelAlpha");
        for (NSUInteger i = 0; i < queue.count && i < 2000; i++) { // обход в ширину с пределом
            UIView *v = queue[i];
            if (!iconView || ![v isKindOfClass:iconView]) { [queue addObjectsFromArray:v.subviews]; continue; }
            if (!PLIsRootIconView(v)) continue;
            CGFloat w = 0;
            if ([v respondsToSelector:info] && [v methodSignatureForSelector:info].methodReturnLength == sizeof(PLImageInfo))
                w = ((PLImageInfo (*)(id, SEL))objc_msgSend)(v, info).size.width;
            if (w > 90) continue; // виджет
            BOOL noLabel = ([v respondsToSelector:area] && !((BOOL (*)(id, SEL))objc_msgSend)(v, area)) ||
                           ([v respondsToSelector:alpha] && ((CGFloat (*)(id, SEL))objc_msgSend)(v, alpha) < 0.05);
            last = noLabel || w >= kPLLargeHomeIcon;
            return last;
        }
    }
    return last;
}

#pragma mark - Список приложений

// Имя из кэша списка, иначе из SpringBoard, в крайнем случае bundle id
static NSString *PLName(NSString *bid) {
    for (NSDictionary *d in gApps) if ([d[@"id"] isEqualToString:bid]) return d[@"name"];
    id a = [[objc_getClass("SBApplicationController") sharedInstance] applicationWithBundleIdentifier:bid];
    NSString *n = [a respondsToSelector:@selector(displayName)] ? [a displayName] : nil;
    return n.length ? n : bid;
}

// Есть ли видимая иконка; если проверить нечем, считаем что есть
static BOOL PLHasIcon(id model, NSString *bid) {
    SEL get = NSSelectorFromString(@"applicationIconForBundleIdentifier:");
    if (![model respondsToSelector:get]) return YES;
    id icon = ((id (*)(id, SEL, id))objc_msgSend)(model, get, bid);
    if (!icon) return NO;
    SEL vis = NSSelectorFromString(@"isIconVisible:");
    if (![model respondsToSelector:vis]) return YES;
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(model, vis, icon);
}

// Сбор через LaunchServices в фоне (не блокирует UI), проверка иконок SpringBoard — в main
static void PLRefreshApps(void (^done)(void)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *bad = @[@"AAUI", @"AirPlay", @"AirDrop", @"Setup", @"Spotlight", @"PreBoard",
                         @"WebSheet", @"Previews", @"PreviewShell", @"Continuity", @"Diagnosis", @"Feedback", @"FieldTest"];
        NSMutableArray *out = [NSMutableArray array];
        id ws = [objc_getClass("LSApplicationWorkspace") defaultWorkspace];
        SEL sel = NSSelectorFromString(@"allInstalledApplications");
        NSArray *all = [ws respondsToSelector:sel] ? ((NSArray *(*)(id, SEL))objc_msgSend)(ws, sel) : @[];
        for (id p in all) {
            @try { // KVC по приватному объекту: исключение не должно уронить SpringBoard
                NSString *b = [p valueForKey:@"applicationIdentifier"], *n = [p valueForKey:@"localizedName"];
                NSArray *tags = [p respondsToSelector:NSSelectorFromString(@"appTags")] ? [p valueForKey:@"appTags"] : nil;
                if (!b.length || !n.length || [tags containsObject:@"hidden"]) continue;
                BOOL skip = NO;
                for (NSString *k in bad)
                    if ([b rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) { skip = YES; break; }
                if (!skip) [out addObject:@{@"id": b, @"name": n}];
            } @catch (...) {}
        }
        [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            id ctl = [objc_getClass("SBApplicationController") sharedInstance];
            id model = PLIconModel();
            NSMutableArray *known = [NSMutableArray array], *shown = [NSMutableArray array];
            for (NSDictionary *d in out) {
                if (![ctl applicationWithBundleIdentifier:d[@"id"]]) continue;
                [known addObject:d];
                if (PLHasIcon(model, d[@"id"])) [shown addObject:d];
            }
            NSArray *res = shown.count ? shown : known;
            if (res.count) gApps = [res copy]; // пустой результат не затирает рабочий список
            if (done) done();
        });
    });
}

#pragma mark - Сцена и ориентация

static UIWindowScene *PLFindScene(void) {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindowScene *s = nil;
    if ([app respondsToSelector:@selector(windowSceneManager)]) {
        id mgr = [(SpringBoard *)app windowSceneManager];
        if ([mgr respondsToSelector:@selector(activeDisplayWindowScene)]) s = (UIWindowScene *)[mgr activeDisplayWindowScene];
    }
    if (!s) for (UIScene *c in app.connectedScenes)
        if ([c isKindOfClass:UIWindowScene.class]) { s = (UIWindowScene *)c; break; }
    return s;
}

// Ориентация сцены переднего приложения (сцены приложений живут в FrontBoard, не в connectedScenes)
static BOOL PLFrontAppLandscape(void) {
    id app = UIApplication.sharedApplication;
    NSString *bid = PLGet(PLGet(app, @"_accessibilityFrontMostApplication"), @"bundleIdentifier");
    if (!bid.length) return NO; // на экране SpringBoard
    Class cls = objc_getClass("FBSceneManager");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return NO;
    id mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
    SEL each = NSSelectorFromString(@"enumerateScenesWithBlock:");
    if (![mgr respondsToSelector:each]) return NO;
    __block BOOL land = NO;
    void (^check)(id, BOOL *) = ^(id scene, BOOL *stop) {
        NSString *sid = PLGet(scene, @"identifier");
        id settings = PLGet(scene, @"settings");
        SEL fg = NSSelectorFromString(@"isForeground"), ori = NSSelectorFromString(@"interfaceOrientation");
        if (![sid containsString:bid] || ![settings respondsToSelector:fg] || ![settings respondsToSelector:ori]) return;
        if ([[PLWindowManager shared] isManagedScene:scene]) return; // Split сам задаёт этим сценам ориентацию
        if (!((BOOL (*)(id, SEL))objc_msgSend)(settings, fg)) return;
        NSInteger o = ((NSInteger (*)(id, SEL))objc_msgSend)(settings, ori);
        if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)o)) { land = YES; *stop = YES; }
    };
    ((void (*)(id, SEL, id))objc_msgSend)(mgr, each, check);
    return land;
}

// Ландшафт по любому из источников
static BOOL PLTrimLandscape(void) {
    PLWindowManager *wm = [PLWindowManager shared];
    if (wm.splitActive) {
        // Сцены Split принудительно держат свою ориентацию, поэтому активная сцена ничего не говорит: решает устройство.
        // Лежит на столе (FaceUp/FaceDown) или неизвестно: остаёмся в текущей раскладке
        UIDeviceOrientation d = UIDevice.currentDevice.orientation;
        if (UIDeviceOrientationIsLandscape(d)) return YES;
        if (d == UIDeviceOrientationPortrait) return NO; // PortraitUpsideDown (iPhone 11 его не поддерживает) считается неопределённым
        return wm.splitLandscape;
    }
    UIApplication *app = UIApplication.sharedApplication;
    SEL s = NSSelectorFromString(@"activeInterfaceOrientation");
    if ([app respondsToSelector:s] &&
        UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)((NSInteger (*)(id, SEL))objc_msgSend)(app, s))) return YES;
    // Активные сцены основного экрана (внешние дисплеи всегда альбомные — их пропускаем)
    for (UIScene *c in app.connectedScenes) {
        if (c.activationState != UISceneActivationStateForegroundActive || ![c isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)c;
        if (ws.screen == UIScreen.mainScreen && UIInterfaceOrientationIsLandscape(ws.interfaceOrientation)) return YES;
    }
    if (PLFrontAppLandscape()) return YES;
    // UIDevice.orientation здесь не используется: на столе и при возврате в портрет он даёт ложный альбом.
    // Только реальная геометрия экрана и активной сцены
    CGSize b = UIScreen.mainScreen.bounds.size;
    return b.width > b.height;
}

// Альбомная интерфейсная ориентация для Split View (для портрета вызывается UIInterfaceOrientationPortrait напрямую)
static UIInterfaceOrientation PLLandscapeOrientation(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if ([PLWindowManager shared].splitActive) { // сцены Split несут навязанную ориентацию: верим только устройству
        // Устройство LandscapeLeft («чёлка» слева) = интерфейс LandscapeRight; LandscapeRight («чёлка» справа) = интерфейс LandscapeLeft
        UIDeviceOrientation dv = UIDevice.currentDevice.orientation;
        if (dv == UIDeviceOrientationLandscapeLeft) return UIInterfaceOrientationLandscapeRight;
        if (dv == UIDeviceOrientationLandscapeRight) return UIInterfaceOrientationLandscapeLeft;
    }
    SEL s = NSSelectorFromString(@"activeInterfaceOrientation");
    if ([app respondsToSelector:s]) {
        UIInterfaceOrientation o = (UIInterfaceOrientation)((NSInteger (*)(id, SEL))objc_msgSend)(app, s);
        if (UIInterfaceOrientationIsLandscape(o)) return o;
    }
    for (UIScene *c in app.connectedScenes) {
        if (![c isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)c;
        if (ws.screen == UIScreen.mainScreen && UIInterfaceOrientationIsLandscape(ws.interfaceOrientation)) return ws.interfaceOrientation;
    }
    // Ориентация устройства и интерфейса зеркальны: устройство LandscapeLeft = интерфейс LandscapeRight
    UIDeviceOrientation d = UIDevice.currentDevice.orientation;
    if (d == UIDeviceOrientationLandscapeLeft) return UIInterfaceOrientationLandscapeRight;
    if (d == UIDeviceOrientationLandscapeRight) return UIInterfaceOrientationLandscapeLeft;
    return UIInterfaceOrientationLandscapeRight;
}

#pragma mark - PLWindow

@interface PLWindow : UIWindow
@end

@implementation PLWindow
// Пропускаем касания мимо наших вью в приложения под окном
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

#pragma mark - PLCell

@interface PLCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *icon, *badge;
@property (nonatomic, strong) UILabel *name;
- (void)setBid:(NSString *)bid name:(NSString *)n side:(CGFloat)s mode:(NSInteger)m large:(BOOL)large; // mode: 0 нет, 1 "–", 2 "+", 3 уже добавлено
@end

@implementation PLCell { CGFloat _s; }
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    if (!self) return nil;
    // Иконка со скруглением continuous, как на рабочем столе
    _icon = [UIImageView new]; _icon.clipsToBounds = YES; _icon.layer.cornerCurve = kCACornerCurveContinuous;
    // Подпись в одну строку системным шрифтом
    _name = [UILabel new]; _name.font = [UIFont systemFontOfSize:11];
    _name.textAlignment = NSTextAlignmentCenter; _name.lineBreakMode = NSLineBreakByTruncatingTail; _name.textColor = UIColor.labelColor;
    // Бейдж редактирования
    _badge = [UIImageView new]; _badge.layer.cornerRadius = 10; _badge.clipsToBounds = YES;
    _badge.contentMode = UIViewContentModeCenter; _badge.tintColor = UIColor.whiteColor;
    for (UIView *v in @[_icon, _name, _badge]) [self.contentView addSubview:v];
    return self;
}
- (void)setBid:(NSString *)bid name:(NSString *)n side:(CGFloat)s mode:(NSInteger)m large:(BOOL)large {
    _s = s;
    UIImage *i = PLIcon(bid, s);
    self.icon.image = i;
    self.icon.backgroundColor = i ? UIColor.clearColor : UIColor.systemGray4Color; // заглушка без иконки
    self.icon.layer.cornerRadius = s * 0.225; // пропорция радиуса иконки iOS
    self.name.text = n;
    self.name.hidden = large; // крупные иконки идут без подписей
    self.accessibilityLabel = n; self.isAccessibilityElement = YES; // VoiceOver знает имя и без подписи
    self.badge.hidden = (m == 0 || m == 3);
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold];
    self.badge.image = [UIImage systemImageNamed:(m == 1 ? @"minus" : @"plus") withConfiguration:c];
    self.badge.backgroundColor = m == 1 ? UIColor.systemRedColor : UIColor.systemBlueColor;
    self.contentView.alpha = m == 3 ? 0.4 : 1; // уже добавленные полупрозрачные
    [self setNeedsLayout];
}
// Ручная вёрстка: дешевле Auto Layout при прокрутке
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    _icon.frame = CGRectMake((w - _s) / 2, 0, _s, _s);
    _name.frame = CGRectMake(0, _s + 4, w, 14);
    _badge.frame = CGRectMake(CGRectGetMinX(_icon.frame) - 6, -6, 20, 20);
}
@end

#pragma mark - Интерфейсы контроллеров

@interface PLRootViewController : UIViewController
@end

@interface PLController : NSObject <UICollectionViewDataSource, UICollectionViewDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) PLWindow *window;
@property (nonatomic, strong) UIView *dim, *capShadow, *hit, *capsule;
@property (nonatomic, strong) UIVisualEffectView *panel, *card;
@property (nonatomic, strong) UICollectionView *pinned, *grid;
@property (nonatomic, strong) UISearchTextField *search;
@property (nonatomic, strong) UILabel *cardCaption;
@property (nonatomic, strong) UIButton *editB, *gridB;
@property (nonatomic, assign) PLSide side;
@property (nonatomic, assign) PLTheme theme;
@property (nonatomic, assign) CGFloat verticalPos, stripH, stripW, stripA;
@property (nonatomic, assign) BOOL largeIcons;
@property (nonatomic, assign) BOOL homeLarge; // «Крупные» на рабочем столе
@property (nonatomic, assign) BOOL enabled, opened, closing, editing, cardOn, dragging, reordering, asleep, landscape;
@property (nonatomic, copy) NSString *darkStart, *darkEnd;
@property (nonatomic, copy) NSArray<NSString *> *apps;
@property (nonatomic, copy) NSArray<NSDictionary *> *items;
@property (nonatomic, assign) int tokLock, tokBlank;
@property (nonatomic, copy) NSString *dragBID; // иконка, которую сейчас держит палец
@property (nonatomic, assign) BOOL dragOut;    // палец вышел за границу меню: иконка оторвана
@property (nonatomic, weak) UICollectionView *dragSource;
@property (nonatomic, assign) CGPoint dragStart; // точка начала удержания (для сетки)
@property (nonatomic, strong) id sceneObserver;
+ (instancetype)shared;
- (void)start;
- (void)layout;
- (void)syncStyle;
- (void)orientationChanged;
- (void)syncHomeLayout;
- (void)closePanelAnimated:(BOOL)animated;
@end

#pragma mark - PLRootViewController

@implementation PLRootViewController
- (void)loadView { UIView *v = [UIView new]; v.backgroundColor = UIColor.clearColor; self.view = v; }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; [[PLController shared] layout]; }
// Контракт UIKit: окно твика всегда портретное, поэтому координаты не пересчитываются при повороте
- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
// Срабатывает только без override стиля; основная синхронизация — в openPanel/reload
- (void)traitCollectionDidChange:(UITraitCollection *)prev {
    [super traitCollectionDidChange:prev];
    if (prev.userInterfaceStyle != self.traitCollection.userInterfaceStyle) [[PLController shared] syncStyle];
}
@end

@implementation PLController

#pragma mark - Жизненный цикл

+ (instancetype)shared {
    static PLController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [PLController new]; });
    return c;
}
- (UIView *)root { return self.window.rootViewController.view; }

- (void)start {
    if (self.window) return;
    UIWindowScene *scene = PLFindScene();
    if (!scene) { // сцены ещё нет: ждём событие UIKit, а не опрашиваем по таймеру
        if (self.sceneObserver) return;
        __weak typeof(self) weakSelf = self;
        self.sceneObserver = [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { [weakSelf start]; }];
        return;
    }
    if (self.sceneObserver) { [NSNotificationCenter.defaultCenter removeObserver:self.sceneObserver]; self.sceneObserver = nil; }
    [self loadPrefs];
    self.window = [[PLWindow alloc] initWithWindowScene:scene];
    self.window.windowLevel = PL_LEVEL;
    self.window.backgroundColor = UIColor.clearColor;
    self.window.rootViewController = [PLRootViewController new];
    [self observe];
    [self setupWindowManager];
    self.window.hidden = NO;
    [self build];
    [self syncHomeLayout];
    [self sleepCheck];         // старт мог произойти на заблокированном экране
    [self orientationChanged]; // или в ландшафте
}

// Только подписки на события: в покое код твика не выполняется
- (void)observe {
    __weak typeof(self) weakSelf = self;
    int t = 0;
    notify_register_dispatch(PL_NOTIFY, &t, dispatch_get_main_queue(), ^(int x) { [weakSelf reload]; });
    notify_register_dispatch("com.apple.springboard.lockstate", &t, dispatch_get_main_queue(), ^(int x) { [weakSelf sleepCheck]; });
    self.tokLock = t;
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &t, dispatch_get_main_queue(), ^(int x) { [weakSelf sleepCheck]; });
    self.tokBlank = t;
    // Darwin-уведомления приходят раньше, чем SpringBoard обновит модель: только сбрасываем кэши
    void (^invalidate)(int) = ^(int x) { [PLIcons() removeAllObjects]; }; // список не обнуляем
    notify_register_dispatch("com.apple.mobile.application_installed", &t, dispatch_get_main_queue(), invalidate);
    notify_register_dispatch("com.apple.mobile.application_uninstalled", &t, dispatch_get_main_queue(), invalidate);

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    NSOperationQueue *q = NSOperationQueue.mainQueue;
    // Это уведомление SpringBoard шлёт уже после регистрации приложения, задержка не нужна
    [nc addObserverForName:@"SBInstalledApplicationsDidChangeNotification" object:nil queue:q
                usingBlock:^(NSNotification *n) { [weakSelf appsChanged]; }];
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    for (NSString *name in @[@"SBActiveInterfaceOrientationDidChangeNotification",
                             UIApplicationDidChangeStatusBarOrientationNotification, UIDeviceOrientationDidChangeNotification,
                             UIApplicationDidBecomeActiveNotification]) // страховка возврата полоски
        [nc addObserverForName:name object:nil queue:q usingBlock:^(NSNotification *n) { [weakSelf orientationChanged]; }];
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:q
                usingBlock:^(NSNotification *n) { [PLIcons() removeAllObjects]; }];
    // Смена языка/региона: имена и иконки перестраиваются в фоне
    [nc addObserverForName:NSCurrentLocaleDidChangeNotification object:nil queue:q
                usingBlock:^(NSNotification *n) { [weakSelf appsChanged]; }];
    // Смена вида значков на рабочем столе (тонирование, тёмные)
    for (NSString *name in @[@"SBHIconImageAppearanceDidChangeNotification", @"SBIconImageStyleDidChangeNotification"])
        [nc addObserverForName:name object:nil queue:q usingBlock:^(NSNotification *n) {
            [PLIcons() removeAllObjects];
            [weakSelf syncHomeLayout];
            [weakSelf syncStyle];
            [weakSelf redrawIcons];
        }];
}

#pragma mark - Настройки и тема

- (void)loadPrefs {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:PL_SUITE];
    id v;
    v = [d objectForKey:@"enabled"]; self.enabled = v ? [v boolValue] : YES;
    self.largeIcons = [d boolForKey:@"largeIcons"]; // по умолчанию NO
    NSInteger theme = [d integerForKey:@"theme"];
    self.theme = (theme >= PLThemeSystem && theme <= PLThemeSchedule) ? (PLTheme)theme : PLThemeSystem;
    gSystemTheme = self.theme == PLThemeSystem;
    self.darkStart = [d stringForKey:@"darkStart"] ?: @"21:00";
    self.darkEnd = [d stringForKey:@"darkEnd"] ?: @"07:00";
    v = [d objectForKey:@"side"]; self.side = (v && [v integerValue] == PLSideLeft) ? PLSideLeft : PLSideRight;
    // Значения ограничиваются: plist могли отредактировать вручную
    v = [d objectForKey:@"verticalPos"]; self.verticalPos = v ? MIN(1, MAX(0, [v doubleValue])) : 0.5;
    self.apps = PLSplit([d stringForKey:@"apps"] ?: @"com.apple.mobilesafari,com.apple.camera,com.apple.mobilenotes,com.apple.calculator,com.apple.MobileSMS");
    v = [d objectForKey:@"stripHeight"]; self.stripH = v ? MIN(140, MAX(40, [v doubleValue])) : 68;
    v = [d objectForKey:@"stripWidth"]; self.stripW = v ? MIN(14, MAX(4, [v doubleValue])) : 4.5;
    v = [d objectForKey:@"stripAlpha"]; self.stripA = v ? MIN(1, MAX(0.2, [v doubleValue])) : 0.55;
}
// Сохраняем только то, что меняется жестами внутри SpringBoard
- (void)save {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:PL_SUITE];
    [d setObject:[self.apps componentsJoinedByString:@","] forKey:@"apps"];
    [d setInteger:self.side forKey:@"side"];
    [d setDouble:self.verticalPos forKey:@"verticalPos"];
}
- (UIUserInterfaceStyle)effectiveStyle {
    switch (self.theme) {
        case PLThemeLight: return UIUserInterfaceStyleLight;
        case PLThemeDark: return UIUserInterfaceStyleDark;
        case PLThemeSchedule:
            return PLIsDarkBySchedule(self.darkStart, self.darkEnd) ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
        case PLThemeSystem: break;
    }
    // «Как в системе»: затемнённый рабочий стол важнее светлой темы iPhone
    if (@available(iOS 18.0, *)) {
        if (PLHomeBackdropDark()) return UIUserInterfaceStyleDark;
    }
    return UIScreen.mainScreen.traitCollection.userInterfaceStyle;
}
- (void)applyTheme {
    gStyle = [self effectiveStyle]; // до override: колбэк UIKit увидит уже новое значение
    // «Как в системе» — без override, тогда UIKit сам присылает traitCollectionDidChange:
    // Без override только когда «Как в системе» совпала с темой iPhone
    BOOL follow = self.theme == PLThemeSystem && gStyle == UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    UIUserInterfaceStyle forced = follow ? UIUserInterfaceStyleUnspecified : gStyle;
    gForcedStyle = forced;
    if (self.window.overrideUserInterfaceStyle != forced) self.window.overrideUserInterfaceStyle = forced;
    // Дублируем на материалы и пересоздаём effect (скрытое стекло с nil не трогаем)
    for (UIVisualEffectView *v in @[self.panel ?: (id)NSNull.null, self.card ?: (id)NSNull.null]) {
        if (![v isKindOfClass:UIVisualEffectView.class]) continue;
        v.overrideUserInterfaceStyle = forced;
        if (v.effect) v.effect = PLGlassEffect();
        PLRim(v);
    }
}
// Перерисовка видимых ячеек кроссфейдом: картинки рендерятся синхронно, пустых кадров нет
- (void)redrawIcons {
    for (UICollectionView *cv in @[self.pinned ?: (id)NSNull.null, self.grid ?: (id)NSNull.null]) {
        if (![cv isKindOfClass:UICollectionView.class]) continue;
        [UIView transitionWithView:cv duration:0.2
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                        animations:^{ [cv reloadData]; } completion:nil];
    }
}
// Кэш не сбрасываем: стиль входит в ключ. applyTheme вызывается всегда, чтобы снять старый override
- (void)syncStyle {
    if (!self.window) return;
    UIUserInterfaceStyle old = gStyle;
    [self applyTheme];
    if (gStyle != old) [self redrawIcons];
}
// Изменение настроек из Preferences, без респринга
- (void)reload {
    [self loadPrefs];
    [self syncHomeLayout];
    [self syncStyle];
    [self applyState];
    [self collapseNow];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.3 animations:^{ [weakSelf layout]; }];
}

#pragma mark - Состояние и поворот

// Экран погас или устройство заблокировано: UI полностью спит
- (void)sleepCheck {
    uint64_t locked = 0, blanked = 0;
    notify_get_state(self.tokLock, &locked);
    notify_get_state(self.tokBlank, &blanked);
    self.asleep = (locked != 0 || blanked != 0);
    [self applyState];
    if (!self.asleep) [self syncStyle]; // пробуждение: полоска получает актуальную тему без таймеров
}
- (void)applyState {
    BOOL visible = self.enabled && !self.asleep && !self.landscape;
    self.window.hidden = !visible;
    if (!visible) [self collapseNow];
    // Блокировка и поворот Split не закрывают. Закрывает только выключение твика; в альбоме прячется лишь полоска Palets
    if (!self.enabled) [[PLWindowManager shared] dismissSplitAnimated:NO];
    else [[PLWindowManager shared] handleDeviceLocked:self.asleep];
}
// Размер значков рабочего стола изменился — перестраиваем открытое меню
- (void)syncHomeLayout {
    BOOL large = PLHomeUsesLargeIcons();
    if (self.homeLarge == large) return;
    self.homeLarge = large;
    ((UICollectionViewFlowLayout *)self.pinned.collectionViewLayout).itemSize =
        [self isEffectiveLargeIcons] ? CGSizeMake(80, 64) : CGSizeMake(70, 74);
    [self.pinned.collectionViewLayout invalidateLayout];
    [self layout]; // панель и карточка; itemSize сетки считает layoutCard
    [self.pinned reloadData]; // новый размер картинок и подписи
    [self.grid reloadData];
}
// Полоска Palets не должна пропадать после переворота и при возврате на рабочий стол
- (void)restoreStrip {
    if (!self.window) return;
    self.landscape = NO;
    self.window.hidden = !self.enabled;
    if (!self.opened && !self.closing) {
        self.capsule.alpha = self.capShadow.alpha = self.stripA;
        self.capsule.transform = self.capShadow.transform = CGAffineTransformIdentity;
    }
    [self layoutCapsule];
    PLDebugLog(@"restoreStrip hidden=%d alpha=%.2f", self.window.hidden, self.capsule.alpha);
}
- (void)orientationChanged {
    if (!self.window) return;
    BOOL trim = PLTrimLandscape();
    PLDebugLog(@"orientationChanged deviceOri=%ld screenBounds=%@ trim=%d split=%d", (long)UIDevice.currentDevice.orientation,
               NSStringFromCGSize(UIScreen.mainScreen.bounds.size), trim, [PLWindowManager shared].splitActive);
    if (trim) { // ландшафт: мгновенно сворачиваемся и прячем окно
        [self collapseNow];
        [[PLWindowManager shared] updateForOrientation:PLLandscapeOrientation()]; // Split разворачивается на лево/право, а не закрывается
        self.landscape = YES;
        self.window.hidden = YES;
        return;
    }
    [[PLWindowManager shared] updateForOrientation:UIInterfaceOrientationPortrait];
    // Портрет: состояние восстанавливается всегда, анимация — только если были скрыты
    BOOL comeback = self.landscape || self.window.hidden;
    BOOL visible = self.enabled && !self.asleep;
    self.landscape = NO;
    UIView *root = [self root];
    __weak typeof(self) weakSelf = self;
    [UIView performWithoutAnimation:^{
        if (comeback) root.alpha = 0;
        [weakSelf layoutCapsule];
        if (comeback && !weakSelf.opened) {
            CGFloat tx = weakSelf.side == PLSideLeft ? -kPLPeek : kPLPeek;
            weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformMakeTranslation(tx, 0);
        }
        weakSelf.window.hidden = !visible;
    }];
    if (!comeback || !visible) { root.alpha = 1; return; }
    // Мягкий выезд из-за края
    [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0.4
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformIdentity;
        root.alpha = 1;
    } completion:nil];
}

#pragma mark - Построение полоски

- (void)build {
    UIView *root = [self root];
    // Затемнение под панелью: тап или свайп закрывает
    self.dim = [[UIView alloc] initWithFrame:root.bounds];
    self.dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.12]; self.dim.alpha = 0; self.dim.hidden = YES;
    [self.dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dimTapped)]];
    [self.dim addGestureRecognizer:[self backPan]];
    [root addSubview:self.dim];
    // Тень отдельным слоем: у капсулы включён clipsToBounds
    self.capShadow = [UIView new];
    self.capShadow.userInteractionEnabled = NO;
    self.capShadow.layer.shadowColor = UIColor.blackColor.CGColor; self.capShadow.layer.shadowOpacity = 0.12;
    self.capShadow.layer.shadowOffset = CGSizeMake(0, 1); self.capShadow.layer.shadowRadius = 2;
    [root addSubview:self.capShadow];
    // Плоский вью без блюра: нулевая нагрузка на GPU в покое
    self.capsule = [UIView new];
    self.capsule.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.32]; // динамический цвет следует теме
    self.capsule.layer.cornerCurve = kCACornerCurveContinuous;
    self.capsule.clipsToBounds = YES; self.capsule.userInteractionEnabled = NO;
    [root addSubview:self.capsule];
    // Прозрачная зона касания шире полоски
    self.hit = [UIView new]; self.hit.backgroundColor = UIColor.clearColor;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(capDrag:)];
    lp.minimumPressDuration = 0.35;
    UITapGestureRecognizer *tp = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(capTap)];
    [tp requireGestureRecognizerToFail:lp];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(capPan:)];
    pan.delegate = self; pan.cancelsTouchesInView = YES; // направление проверяется до начала жеста
    for (UIGestureRecognizer *g in @[lp, tp, pan]) [self.hit addGestureRecognizer:g];
    [root addSubview:self.hit];
    [self applyTheme];
    [self layout];
}

#pragma mark - Геометрия

// В «Как в системе» размер диктует рабочий стол, иначе — тумблер
- (BOOL)isEffectiveLargeIcons { return self.theme == PLThemeSystem ? self.homeLarge : self.largeIcons; }
- (CGFloat)panelWidth { return [self isEffectiveLargeIcons] ? kPLPanelWidthBig : kPLPanelWidth; }
// Зона касания вдоль края, по вертикали в пределах Safe Area
- (CGRect)hitFrame {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat h = self.stripH + 2 * kPLHitPadding;
    CGFloat top = s.top + kPLSafeGap, usable = (b.height - s.bottom - kPLSafeGap) - top - h;
    CGFloat y = top + MIN(1, MAX(0, self.verticalPos)) * usable;
    return CGRectMake(self.side == PLSideLeft ? 0 : b.width - kPLHitWidth, y, kPLHitWidth, h);
}
// Видимый язычок внутри зоны касания
- (CGRect)capsuleFrame {
    CGSize b = [self root].bounds.size; CGRect h = [self hitFrame];
    CGFloat x = self.side == PLSideLeft ? kPLCapInset : b.width - kPLCapInset - self.stripW;
    return CGRectMake(x, h.origin.y + kPLHitPadding, self.stripW, self.stripH);
}
- (CGFloat)panelHeight {
    UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat avail = [self root].bounds.size.height - s.top - s.bottom - 2 * kPLPanelMargin;
    return MIN(avail, kPLPanelTop + MAX(1, self.apps.count) * ([self isEffectiveLargeIcons] ? kPLRowHeightBig : kPLRowHeight) + kPLPanelBar);
}
// Панель центрируется по полоске и не выходит за Safe Area
- (CGRect)panelFrame {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat h = [self panelHeight], cy = CGRectGetMidY([self capsuleFrame]);
    CGFloat y = MAX(s.top + kPLPanelMargin, MIN(cy - h / 2, b.height - s.bottom - kPLPanelMargin - h));
    CGFloat x = self.side == PLSideLeft ? s.left + kPLPanelMargin : b.width - s.right - kPLPanelMargin - [self panelWidth];
    return CGRectMake(x, y, [self panelWidth], h);
}
// Карточка рядом с панелью, не перекрывая её
- (CGRect)cardFrame {
    CGSize b = [self root].bounds.size; UIEdgeInsets s = self.window.safeAreaInsets; CGRect p = [self panelFrame];
    CGFloat h = MIN(b.height - s.top - s.bottom - 2 * kPLPanelMargin, kPLCardMaxHeight);
    CGFloat x = self.side == PLSideLeft ? CGRectGetMaxX(p) + kPLSafeGap : kPLCardSide;
    CGFloat w = self.side == PLSideLeft ? b.width - kPLCardSide - x : CGRectGetMinX(p) - kPLSafeGap - kPLCardSide;
    CGFloat y = MAX(s.top + kPLPanelMargin, MIN(CGRectGetMidY(p) - h / 2, b.height - s.bottom - kPLPanelMargin - h));
    return CGRectMake(x, y, w, h);
}
- (void)layoutCapsule {
    if (self.dragging || !self.capsule) return;
    CGRect f = [self capsuleFrame], h = [self hitFrame];
    __weak typeof(self) weakSelf = self;
    [UIView performWithoutAnimation:^{ // полоска не «плавает» при перестроениях SpringBoard
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        weakSelf.hit.frame = h;
        weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformIdentity;
        weakSelf.capShadow.frame = weakSelf.capsule.frame = f;
        weakSelf.capsule.layer.cornerRadius = f.size.width / 2;
        // shadowPath избавляет от offscreen-рендера тени
        weakSelf.capShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:weakSelf.capShadow.bounds cornerRadius:f.size.width / 2].CGPath;
        [CATransaction commit];
    }];
    if (!self.opened && !self.closing) self.capsule.alpha = self.capShadow.alpha = self.stripA;
}
- (void)layout {
    if (![self root] || !self.capsule) return;
    BOOL land = PLTrimLandscape();
    if (land || self.landscape) { [self orientationChanged]; return; } // единая точка смены ориентации
    [self layoutCapsule];
    if (self.opened) { self.panel.frame = [self panelFrame]; [self layoutPanelContents]; }
    if (self.cardOn) [self layoutCard];
}

#pragma mark - Жесты полоски

- (void)capTap { [self openPanel]; }
// Свайп от края внутрь открывает панель
- (void)capPan:(UIPanGestureRecognizer *)g {
    if ((g.state != UIGestureRecognizerStateBegan && g.state != UIGestureRecognizerStateChanged) || self.dragging) return;
    CGFloat tx = [g translationInView:g.view].x;
    if ((self.side == PLSideLeft ? tx : -tx) >= kPLOpenSwipe) { g.enabled = NO; g.enabled = YES; [self openPanel]; }
}
// Долгое удержание: перенос полоски к любому краю
- (void)capDrag:(UILongPressGestureRecognizer *)g {
    UIView *root = [self root]; CGPoint p = [g locationInView:root];
    CGSize b = root.bounds.size; UIEdgeInsets s = self.window.safeAreaInsets;
    CGFloat h = self.stripH + 2 * kPLHitPadding;
    __weak typeof(self) weakSelf = self;
    if (g.state == UIGestureRecognizerStateBegan) {
        self.dragging = YES; PLHaptic(UIImpactFeedbackStyleMedium);
        [UIView animateWithDuration:0.2 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0 options:0 animations:^{
            weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformMakeScale(1.6, 1.12);
            weakSelf.capsule.alpha = weakSelf.capShadow.alpha = 0.9;
        } completion:nil];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat cx = MIN(b.width - kPLHitWidth / 2, MAX(kPLHitWidth / 2, p.x));
        CGFloat cy = MIN(b.height - s.bottom - kPLSafeGap - h / 2, MAX(s.top + kPLSafeGap + h / 2, p.y));
        self.hit.center = self.capsule.center = self.capShadow.center = CGPointMake(cx, cy);
    } else { // отпустили: прилипаем к ближайшему краю и сохраняем
        CGPoint c = self.hit.center;
        self.side = c.x < b.width / 2 ? PLSideLeft : PLSideRight;
        CGFloat top = s.top + kPLSafeGap, usable = (b.height - s.bottom - kPLSafeGap) - top - h;
        self.verticalPos = MIN(1, MAX(0, (c.y - h / 2 - top) / usable));
        self.dragging = NO; [self save];
        [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.3 options:0 animations:^{
            CGRect f = [weakSelf capsuleFrame], hf = [weakSelf hitFrame];
            weakSelf.capsule.transform = weakSelf.capShadow.transform = CGAffineTransformIdentity;
            weakSelf.capsule.center = weakSelf.capShadow.center = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
            weakSelf.hit.center = CGPointMake(CGRectGetMidX(hf), CGRectGetMidY(hf));
            weakSelf.capsule.alpha = weakSelf.capShadow.alpha = weakSelf.stripA;
        } completion:^(BOOL x) { [weakSelf layoutCapsule]; }];
    }
}

#pragma mark - Панель

// Создаётся только на время показа
- (void)buildPanel {
    if (self.panel) return;
    self.panel = [[PLGlassView alloc] initWithEffect:PLGlassEffect()];
    self.panel.overrideUserInterfaceStyle = self.window.overrideUserInterfaceStyle;
    PLStyle(self.panel, kPLCorner); self.panel.hidden = YES;
    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.itemSize = [self isEffectiveLargeIcons] ? CGSizeMake(80, 64) : CGSizeMake(70, 74); fl.minimumLineSpacing = 6; fl.sectionInset = UIEdgeInsetsMake(4, 8, 4, 8);
    self.pinned = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:fl];
    self.pinned.backgroundColor = UIColor.clearColor; self.pinned.showsVerticalScrollIndicator = NO;
    self.pinned.dataSource = self; self.pinned.delegate = self;
    [self.pinned registerClass:PLCell.class forCellWithReuseIdentifier:@"c"];
    // Перестановка иконок в режиме редактирования
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(reorder:)];
    lp.minimumPressDuration = 0.25; lp.name = @"pl.reorder"; lp.delegate = self;
    [self.pinned addGestureRecognizer:lp];
    [self attachDragTo:self.pinned duration:0.3];
    // Кнопки «редактировать» и «все приложения»
    self.editB = [UIButton buttonWithType:UIButtonTypeSystem]; self.editB.clipsToBounds = YES;
    [self.editB addTarget:self action:@selector(toggleEdit) forControlEvents:UIControlEventTouchUpInside];
    self.gridB = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    [self.gridB setImage:[UIImage systemImageNamed:@"square.grid.2x2" withConfiguration:c] forState:UIControlStateNormal];
    [self.gridB addTarget:self action:@selector(toggleCard) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *v in @[self.pinned, self.editB, self.gridB]) [self.panel.contentView addSubview:v];
    [self.panel addGestureRecognizer:[self backPan]];
    [[self root] addSubview:self.panel];
}
- (void)refreshButtons {
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold];
    [self.editB setImage:[UIImage systemImageNamed:self.editing ? @"checkmark" : @"pencil" withConfiguration:c] forState:UIControlStateNormal];
    self.editB.tintColor = self.editing ? UIColor.whiteColor : UIColor.secondaryLabelColor;
    self.editB.backgroundColor = self.editing ? UIColor.systemBlueColor : UIColor.clearColor;
    self.gridB.hidden = self.editing;
    self.gridB.tintColor = self.cardOn ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
    [self layoutPanelContents];
}
- (void)layoutPanelContents {
    if (!self.panel) return;
    CGFloat w = [self panelWidth]; CGSize sz = [self panelFrame].size;
    CGFloat cy = sz.height - kPLPanelBar / 2, s = self.editing ? 24 : 32, ph = MAX(0, sz.height - kPLPanelTop - kPLPanelBar);
    // bounds/center вместо frame: безопасно при активном transform
    self.pinned.bounds = CGRectMake(0, 0, w, ph); self.pinned.center = CGPointMake(w / 2, kPLPanelTop + ph / 2);
    self.editB.bounds = CGRectMake(0, 0, s, s); self.editB.layer.cornerRadius = s / 2;
    self.editB.center = CGPointMake(self.editing ? w / 2 : w / 2 + 17, cy);
    self.gridB.bounds = CGRectMake(0, 0, 32, 32); self.gridB.center = CGPointMake(w / 2 - 17, cy);
}
- (void)resizePanel {
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.25 animations:^{
        weakSelf.panel.frame = [weakSelf panelFrame];
        [weakSelf layoutPanelContents];
    }];
}
// Выгрузка из памяти: в покое остаётся только полоска
- (void)unloadPanel {
    [self.panel removeFromSuperview];
    self.pinned.dataSource = nil; self.pinned.delegate = nil;
    self.panel = nil; self.pinned = nil; self.editB = nil; self.gridB = nil;
}

#pragma mark - Открытие и закрытие

- (CGAffineTransform)hiddenTransform:(CGFloat)scale slide:(CGFloat)slide {
    CGFloat tx = self.side == PLSideLeft ? -slide : slide;
    return CGAffineTransformConcat(CGAffineTransformMakeScale(scale, scale), CGAffineTransformMakeTranslation(tx, 0));
}
- (void)openPanel {
    if (self.opened || !self.enabled || self.landscape) return;
    self.opened = YES; self.closing = NO;
    if (@available(iOS 18.0, *)) [PLIcons() removeAllObjects]; // вид системных иконок мог измениться
    [self syncStyle]; // смена расписания/системной темы учитывается здесь
    [self pruneApps];
    [self syncHomeLayout]; // до построения панели
    [self buildPanel];
    [self.pinned reloadData];
    [self refreshButtons];
    self.panel.hidden = NO; self.dim.hidden = NO; self.hit.hidden = YES;
    self.panel.transform = CGAffineTransformIdentity;
    self.panel.frame = [self panelFrame]; // сразу финальный frame, анимируется только transform
    [self layoutPanelContents];
    PLSetShown(self.panel, NO);
    self.panel.transform = [self hiddenTransform:0.90 slide:kPLOpenSlide];
    PLHaptic(UIImpactFeedbackStyleLight);
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.15 animations:^{ weakSelf.capsule.alpha = weakSelf.capShadow.alpha = 0; }];
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0.35
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        weakSelf.panel.transform = CGAffineTransformIdentity;
        PLSetShown(weakSelf.panel, YES);
        weakSelf.dim.alpha = 1;
    } completion:nil];
}
- (void)closePanelAnimated:(BOOL)animated {
    if (!self.opened) return;
    self.opened = NO; self.closing = YES; self.editing = NO; // closing держит полоску невидимой, пока панель уходит
    [self hideCard];
    __weak typeof(self) weakSelf = self;
    void (^finish)(BOOL) = ^(BOOL f) {
        if (weakSelf.opened) return; // успели открыть снова
        [weakSelf unloadPanel];
        weakSelf.dim.hidden = YES; weakSelf.dim.alpha = 0; weakSelf.closing = NO; weakSelf.hit.hidden = NO;
        weakSelf.capsule.alpha = weakSelf.capShadow.alpha = weakSelf.stripA;
    };
    if (!animated) { [self unloadCard]; finish(YES); return; }
    self.capsule.alpha = self.capShadow.alpha = 0;
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.92 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        weakSelf.panel.transform = [weakSelf hiddenTransform:0.90 slide:kPLOpenSlide];
        PLSetShown(weakSelf.panel, NO);
        weakSelf.dim.alpha = 0;
    } completion:finish];
    // Полоска проявляется на месте под конец ухода панели (задержка — часть анимации, не таймер)
    [UIView animateWithDuration:0.18 delay:0.14 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        weakSelf.capsule.alpha = weakSelf.capShadow.alpha = weakSelf.stripA;
    } completion:nil];
}
// Мгновенное сворачивание: блокировка, поворот, настройки
- (void)collapseNow {
    [[PLWindowManager shared] cancelDrag]; // no-op, если палец уже отпущен
    self.dragBID = nil; self.dragOut = NO; self.dim.userInteractionEnabled = YES;
    self.opened = NO; self.closing = NO; self.editing = NO; self.cardOn = NO;
    [self unloadCard]; [self unloadPanel];
    self.dim.hidden = YES; self.dim.alpha = 0; self.hit.hidden = NO;
    self.capsule.alpha = self.capShadow.alpha = self.stripA;
}
- (void)dimTapped { [self closePanelAnimated:YES]; }

#pragma mark - Закрытие свайпом

- (UIPanGestureRecognizer *)backPan {
    UIPanGestureRecognizer *p = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(swipeBack:)];
    p.delegate = self;
    return p;
}
// capPan: горизонтально внутрь экрана; backPan: горизонтально к краю
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if ([g.name isEqualToString:@"pl.drag"]) return !self.editing && !self.reordering; // в режиме редактирования иконки только переставляются
    if ([g.name isEqualToString:@"pl.reorder"]) return self.editing;
    if (![g isKindOfClass:UIPanGestureRecognizer.class]) return YES;
    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:g.view];
    if (g.view == self.hit) {
        BOOL inward = self.side == PLSideLeft ? v.x > 0 : v.x < 0;
        return inward && fabs(v.x) > fabs(v.y); // вертикальное движение — сразу NO
    }
    if (self.editing || self.reordering) return NO;
    BOOL toEdge = self.side == PLSideLeft ? v.x < 0 : v.x > 0;
    return toEdge && fabs(v.x) > fabs(v.y) * 1.5;
}
// Жесты полоски ни с кем не делят касание
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    return a.view != self.hit && b.view != self.hit;
}
- (void)swipeBack:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged || !self.opened) return;
    CGFloat tx = [g translationInView:g.view].x;
    if (self.side == PLSideLeft ? tx < -kPLCloseSwipe : tx > kPLCloseSwipe) {
        g.enabled = NO; g.enabled = YES; // отменяем жест, чтобы не сработал повторно
        [self closePanelAnimated:YES];
    }
}

#pragma mark - Карточка «Все приложения»

- (void)toggleCard { self.cardOn ? [self hideCard] : [self showCard]; [self refreshButtons]; }
- (void)toggleEdit {
    if (self.editing) { self.editing = NO; [self save]; [self hideCard]; } // ✓ сохраняет и закрывает карточку
    else { self.editing = YES; [self showCard]; }
    [self refreshButtons];
    [self.pinned reloadData];
    [self.grid reloadData];
}
- (void)buildCard {
    self.card = [[PLGlassView alloc] initWithEffect:PLGlassEffect()];
    self.card.overrideUserInterfaceStyle = self.window.overrideUserInterfaceStyle;
    PLStyle(self.card, kPLCorner);
    // Системное поле поиска
    UISearchTextField *tf = [UISearchTextField new];
    tf.placeholder = PLLoc(@"SEARCH_APPS", @"Search Apps"); tf.font = [UIFont systemFontOfSize:15];
    tf.returnKeyType = UIReturnKeySearch;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.delegate = self;
    [tf addTarget:self action:@selector(searchChanged) forControlEvents:UIControlEventEditingChanged];
    self.search = tf;
    // Заголовок секции
    self.cardCaption = [UILabel new];
    self.cardCaption.text = PLLoc(@"ALL_APPS", @"All Apps");
    self.cardCaption.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    self.cardCaption.textColor = UIColor.secondaryLabelColor;
    // Сетка приложений
    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.minimumLineSpacing = 14; fl.minimumInteritemSpacing = 0; fl.sectionInset = UIEdgeInsetsMake(0, 10, 12, 10);
    self.grid = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:fl];
    self.grid.backgroundColor = UIColor.clearColor; self.grid.dataSource = self; self.grid.delegate = self;
    self.grid.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.grid registerClass:PLCell.class forCellWithReuseIdentifier:@"c"];
    [self attachDragTo:self.grid duration:0.22]; // в сетке реагируем быстрее
    for (UIView *v in @[tf, self.cardCaption, self.grid]) [self.card.contentView addSubview:v];
    [[self root] addSubview:self.card];
    [self refreshItems]; // сразу из кэша
    __weak typeof(self) weakSelf = self;
    PLRefreshApps(^{ [weakSelf refreshItems]; [weakSelf.grid reloadData]; }); // затем актуальный список
}
- (void)layoutCard {
    if (!self.card) return;
    CGRect cf = [self cardFrame];
    self.card.bounds = CGRectMake(0, 0, cf.size.width, cf.size.height); // безопасно при transform
    self.card.center = CGPointMake(CGRectGetMidX(cf), CGRectGetMidY(cf));
    CGFloat w = cf.size.width, y = 12;
    self.search.frame = CGRectMake(12, y, w - 24, 36); y += 48;
    self.cardCaption.frame = CGRectMake(14, y, w - 28, 16); y += 20;
    UICollectionViewFlowLayout *fl = (UICollectionViewFlowLayout *)self.grid.collectionViewLayout;
    fl.itemSize = CGSizeMake(floor((w - 20) / 3), [self isEffectiveLargeIcons] ? 70 : 78); // 3 колонки
    [fl invalidateLayout];
    self.grid.frame = CGRectMake(0, y, w, cf.size.height - y);
}
- (void)showCard {
    if (self.cardOn || !self.opened) return;
    self.cardOn = YES;
    [self unloadCard]; // прежняя карточка могла ещё доигрывать закрытие
    [self buildCard];
    [self layoutCard];
    PLSetShown(self.card, NO);
    self.card.transform = [self hiddenTransform:0.92 slide:kPLCardSlide];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0.35 options:0 animations:^{
        PLSetShown(weakSelf.card, YES);
        weakSelf.card.transform = CGAffineTransformIdentity;
    } completion:nil];
}
- (void)hideCard {
    if (!self.cardOn) return;
    self.cardOn = NO;
    [self endSearch];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.32 delay:0
                        options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        PLSetShown(weakSelf.card, NO);
        weakSelf.card.transform = [weakSelf hiddenTransform:0.92 slide:kPLCardSlide];
    } completion:^(BOOL f) { if (!weakSelf.cardOn) [weakSelf unloadCard]; }];
}
- (void)unloadCard {
    [self endSearch];
    [self.card removeFromSuperview];
    self.card = nil; self.grid = nil; self.search = nil; self.items = nil; self.cardCaption = nil;
}

#pragma mark - Поиск и клавиатура

// Очистить поиск, спрятать клавиатуру, вернуть фокус SpringBoard
- (void)endSearch {
    self.search.text = nil;
    [self.search resignFirstResponder];
    [[self root] endEditing:YES];
    if (self.window.isKeyWindow) { [self.window resignKeyWindow]; [gPrevKey makeKeyWindow]; }
    gPrevKey = nil;
}
- (void)refreshItems {
    NSString *q = self.search.text ?: @"";
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in gApps) {
        if (q.length && [d[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location == NSNotFound) continue;
        [out addObject:d];
    }
    self.items = out;
}
- (void)searchChanged { [self refreshItems]; [self.grid reloadData]; }
// Окно твика становится ключевым только на время ввода, иначе клавиатура не появится
- (void)textFieldDidBeginEditing:(UITextField *)tf {
    for (UIWindow *w in self.window.windowScene.windows) if (w.isKeyWindow && w != self.window) gPrevKey = w;
    [self.window makeKeyWindow];
}
- (BOOL)textFieldShouldReturn:(UITextField *)tf { [tf resignFirstResponder]; return YES; }

#pragma mark - Установка, удаление и запуск приложений

// Убираем из панели удалённые приложения
- (void)pruneApps {
    id ctl = [objc_getClass("SBApplicationController") sharedInstance];
    if (![ctl respondsToSelector:@selector(allApplications)] || ![ctl allApplications].count) return; // не готово
    NSMutableArray *m = [NSMutableArray array];
    for (NSString *b in self.apps) if ([ctl applicationWithBundleIdentifier:b]) [m addObject:b];
    if (m.count == self.apps.count) return;
    self.apps = m;
    [self save];
}
- (void)appsChanged {
    [PLIcons() removeAllObjects];
    __weak typeof(self) weakSelf = self;
    PLRefreshApps(^{
        [weakSelf pruneApps];
        [weakSelf.pinned reloadData];
        if (weakSelf.opened) [weakSelf resizePanel];
        if (weakSelf.cardOn) { [weakSelf refreshItems]; [weakSelf.grid reloadData]; }
    });
}
- (void)launch:(NSString *)bid {
    [self closePanelAnimated:YES];
    SpringBoard *sb = (SpringBoard *)UIApplication.sharedApplication;
    if ([sb respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) {
        [sb launchApplicationWithIdentifier:bid suspended:NO];
    } else { // запасной путь через LaunchServices
        id ws = [objc_getClass("LSApplicationWorkspace") defaultWorkspace];
        if ([ws respondsToSelector:@selector(openApplicationWithBundleID:)]) [ws openApplicationWithBundleID:bid];
    }
}

#pragma mark - Коллекции

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)s {
    return cv == self.pinned ? self.apps.count : self.items.count;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)i {
    PLCell *c = [cv dequeueReusableCellWithReuseIdentifier:@"c" forIndexPath:i];
    if (cv == self.pinned) {
        NSString *b = self.apps[i.item];
        [c setBid:b name:PLName(b) side:([self isEffectiveLargeIcons] ? 60 : 52) mode:self.editing ? 1 : 0 large:[self isEffectiveLargeIcons]];
    } else {
        NSDictionary *d = self.items[i.item];
        BOOL added = [self.apps containsObject:d[@"id"]];
        [c setBid:d[@"id"] name:d[@"name"] side:([self isEffectiveLargeIcons] ? 66 : 56) mode:self.editing ? (added ? 3 : 2) : 0 large:[self isEffectiveLargeIcons]];
    }
    return c;
}
- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)i {
    if (cv == self.pinned) {
        if (!self.editing) { [self launch:self.apps[i.item]]; return; }
        NSMutableArray *m = [self.apps mutableCopy]; [m removeObjectAtIndex:i.item]; // удаление по "–"
        self.apps = m; [self save];
        [cv deleteItemsAtIndexPaths:@[i]]; [self resizePanel]; [self.grid reloadData];
    } else {
        NSString *bid = self.items[i.item][@"id"];
        if (!self.editing) { [self launch:bid]; return; }
        if ([self.apps containsObject:bid]) return;
        self.apps = [self.apps arrayByAddingObject:bid]; [self save]; // добавление по "+"
        [self.pinned reloadData]; [self resizePanel]; [cv reloadItemsAtIndexPaths:@[i]];
    }
}
- (BOOL)collectionView:(UICollectionView *)cv canMoveItemAtIndexPath:(NSIndexPath *)i { return cv == self.pinned && self.editing; }
- (void)collectionView:(UICollectionView *)cv moveItemAtIndexPath:(NSIndexPath *)a toIndexPath:(NSIndexPath *)b {
    NSMutableArray *m = [self.apps mutableCopy];
    NSString *x = m[a.item];
    [m removeObjectAtIndex:a.item];
    [m insertObject:x atIndex:b.item];
    self.apps = m; [self save];
}
// Интерактивное перетаскивание средствами UICollectionView
- (void)reorder:(UILongPressGestureRecognizer *)g {
    if (!self.editing) return;
    UICollectionView *cv = self.pinned;
    CGPoint p = [g locationInView:cv];
    if (g.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *ip = [cv indexPathForItemAtPoint:p];
        if (ip) self.reordering = [cv beginInteractiveMovementForItemAtIndexPath:ip];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (self.reordering) [cv updateInteractiveMovementTargetPosition:p];
    } else {
        if (self.reordering) g.state == UIGestureRecognizerStateEnded ? [cv endInteractiveMovement] : [cv cancelInteractiveMovement];
        self.reordering = NO;
    }
}
#pragma mark - Перетаскивание иконки на экран

// Менеджеру нужны стекло и форма из этого файла: свой код стиля он не дублирует
- (void)setupWindowManager {
    PLWindowManager *wm = [PLWindowManager shared];
    wm.windowScene = self.window.windowScene;
    wm.effectProvider = ^UIVisualEffect *{ return PLGlassEffect(); };
    wm.shapeStyler = ^(UIVisualEffectView *v, CGFloat r) { PLStyle(v, r); };
}
- (void)attachDragTo:(UICollectionView *)cv duration:(NSTimeInterval)duration {
    UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(iconDrag:)];
    g.minimumPressDuration = duration; g.allowableMovement = 12; g.name = @"pl.drag"; g.delegate = self;
    [cv addGestureRecognizer:g];
}
// Расстояние от точки до меню (панель + карточка); 0 внутри
- (CGFloat)distanceFromMenu:(CGPoint)p {
    CGRect r = self.panel.frame;
    if (self.cardOn && self.card) r = CGRectUnion(r, self.card.frame);
    CGFloat dx = MAX(MAX(CGRectGetMinX(r) - p.x, p.x - CGRectGetMaxX(r)), 0);
    CGFloat dy = MAX(MAX(CGRectGetMinY(r) - p.y, p.y - CGRectGetMaxY(r)), 0);
    return hypot(dx, dy);
}
// Удержание и вынос иконки за меню: до выхода жест ничего не рисует, после — всё делает PLWindowManager
- (void)iconDrag:(UILongPressGestureRecognizer *)g {
    UICollectionView *cv = (UICollectionView *)g.view;
    CGPoint p = [g locationInView:[self root]];
    if (g.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *ip = [cv indexPathForItemAtPoint:[g locationInView:cv]];
        if (!ip || self.editing) { g.enabled = NO; g.enabled = YES; return; }
        self.dragBID = cv == self.pinned ? self.apps[ip.item] : self.items[ip.item][@"id"];
        self.dragSource = cv; self.dragOut = NO; self.dragStart = p;
        cv.scrollEnabled = NO; // палец не должен листать список под собой
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (!self.dragBID) return;
        if (self.dragOut) { [[PLWindowManager shared] updateDragToPoint:p]; return; }
        // Панель: выход за границу меню > 24 pt. Сетка занимает почти весь экран, поэтому там считаем сдвиг от точки нажатия > 20 pt
        BOOL isGrid = cv == self.grid;
        if (isGrid ? hypot(p.x - self.dragStart.x, p.y - self.dragStart.y) <= 20 : [self distanceFromMenu:p] <= kPLDragTear) return;
        if (isGrid) { cv.panGestureRecognizer.enabled = NO; cv.panGestureRecognizer.enabled = YES; } // обрываем уже начатую прокрутку
        self.dragOut = [[PLWindowManager shared] beginDragWithBundleID:self.dragBID icon:PLIcon(self.dragBID, kPLDragIconSize)
                                                              iconSize:kPLDragIconSize atPoint:p];
        if (self.dragOut) [self retractMenuForDrag];
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled || g.state == UIGestureRecognizerStateFailed) {
        cv.scrollEnabled = YES;
        BOOL out = self.dragOut;
        self.dragBID = nil; self.dragOut = NO;
        if (!out) return;
        [[PLWindowManager shared] endDragAtPoint:p cancelled:g.state != UIGestureRecognizerStateEnded];
        [self collapseNow]; // теперь меню можно выгрузить: жест уже завершён
    }
}
// Панель и карточка уезжают за край, но остаются в иерархии: иначе UIKit отменит жест, который их держит
- (void)retractMenuForDrag {
    self.dim.userInteractionEnabled = NO;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.9 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        typeof(self) s = weakSelf; if (!s) return;
        s.panel.transform = [s hiddenTransform:0.90 slide:kPLOpenSlide]; PLSetShown(s.panel, NO);
        if (s.card) { s.card.transform = [s hiddenTransform:0.92 slide:kPLCardSlide]; PLSetShown(s.card, NO); }
        s.dim.alpha = 0;
    } completion:nil];
}
@end

#pragma mark - Хуки и защита от бутлупа

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ // следующий проход runloop: SpringBoard закончил свою инициализацию
        [[PLController shared] start];
        PLRefreshApps(nil); // разовый прогрев списка
        // Единственная отложенная операция: «прожил N секунд» нельзя узнать из события
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kPLGuardSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            unlink(PL_GUARD_FILE);
        });
    });
}
%end

// Возврат на рабочий стол: перепроверяем ориентацию, чтобы полоска не «зависла» скрытой
%hook SBIconController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [[PLController shared] orientationChanged];
    // На рабочем столе экран всегда портретный: полоска возвращается принудительно, затем контрольно ещё раз
    [[PLController shared] restoreStrip];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [[PLController shared] restoreStrip]; });
    [[PLController shared] syncStyle];
    [[PLController shared] syncHomeLayout];
    [[PLWindowManager shared] dismissSplitIfHome]; // только если это действительно рабочий стол
}
%end

// Свайп вверх за Home Bar сворачивает открытую панель
static void PLHomeBarPulled(void) {
    PLController *c = [PLController shared];
    if (c.opened) [c closePanelAnimated:YES];
    [[PLWindowManager shared] dismissSplitAnimated:YES]; // жест «домой» из Split
}

%group PLHomeBarGesture // сигнатура с andGesture:
%hook SBFluidSwitcherGestureManager
- (void)grabberTongueBeganPulling:(id)tongue withDistance:(double)distance andVelocity:(double)velocity andGesture:(id)gesture {
    PLHomeBarPulled();
    %orig;
}
%end
%end

%group PLHomeBarPlain // старая сигнатура без жеста
%hook SBFluidSwitcherGestureManager
- (void)grabberTongueBeganPulling:(id)tongue withDistance:(double)distance andVelocity:(double)velocity {
    PLHomeBarPulled();
    %orig;
}
%end
%end

// Нажатие «солнца»: подложка перекрашивается сразу, без переоткрытия панели
%group PLWallpaperSun
%hook SBHIconManager
- (void)toggleHomeScreenWallpaperDim:(id)sender {
    %orig;
    [[PLController shared] syncStyle];
}
%end
%end

// Управляемые сцены Split View: SpringBoard постоянно шлёт им «полный экран» и «в фон».
// Хук подменяет frame, safeArea и foreground. Вне Split hasManagedScenes == NO и хук ничего не делает
%group PLSceneGuard
%hook FBScene
- (void)updateSettings:(id)settings withTransitionContext:(id)context completion:(id)completion {
    PLWindowManager *wm = [PLWindowManager shared];
    if (wm.hasManagedScenes) {
        id mutableSettings = [settings mutableCopy];
        if (mutableSettings && [wm adjustSettings:mutableSettings forScene:self]) {
            %orig(mutableSettings, context, completion);
            return;
        }
    }
    %orig;
}
%end
%end

// iOS 18.2: часть обновлений сцены идёт блоком, а не готовым объектом настроек. Оборачиваем блок и применяем наши параметры после него
%group PLSceneGuardBlock
%hook FBScene
- (void)updateSettingsWithBlock:(id)block {
    PLWindowManager *wm = [PLWindowManager shared];
    if (block && wm.hasManagedScenes && [wm isManagedScene:self]) {
        void (^orig)(id) = block;
        id wrapped = [^(id settings) {
            orig(settings);
            [wm adjustSettings:settings forScene:self];
        } copy];
        %orig(wrapped);
        return;
    }
    %orig;
}
%end
%end

%ctor {
    if (access(PL_OFF_FILE, F_OK) == 0) return; // твик отключён защитой
    int fails = 0;
    FILE *f = fopen(PL_GUARD_FILE, "r");
    if (f) { if (fscanf(f, "%d", &fails) != 1) fails = 1; fclose(f); }
    if (fails >= kPLMaxFails) {
        unlink(PL_GUARD_FILE);
        int fd = open(PL_OFF_FILE, O_CREAT | O_WRONLY, 0644);
        if (fd >= 0) close(fd);
        return;
    }
    f = fopen(PL_GUARD_FILE, "w"); // счётчик пишется до установки хуков
    if (f) { fprintf(f, "%d", fails + 1); fclose(f); }
    %init;
    // Приватный API FrontBoard: хук ставится, только если сигнатура на этой версии iOS совпала
    Class fb = objc_getClass("FBScene");
    if (fb && class_getInstanceMethod(fb, NSSelectorFromString(@"updateSettings:withTransitionContext:completion:"))) {
        %init(PLSceneGuard);
        PLDebugLog(@"hook FBScene updateSettings:withTransitionContext:completion: установлен");
    }
    if (fb && class_getInstanceMethod(fb, NSSelectorFromString(@"updateSettingsWithBlock:"))) {
        %init(PLSceneGuardBlock);
        PLDebugLog(@"hook FBScene updateSettingsWithBlock: установлен");
    }
    // «Солнце» есть только на iOS 18+: хук ставится, если метод существует
    Class im = objc_getClass("SBHIconManager");
    if (im && class_getInstanceMethod(im, NSSelectorFromString(@"toggleHomeScreenWallpaperDim:"))) {
        %init(PLWallpaperSun);
    }
    // Приватный API: хук ставится, только если класс и метод существуют
    Class gm = objc_getClass("SBFluidSwitcherGestureManager");
    if (gm && class_getInstanceMethod(gm, NSSelectorFromString(@"grabberTongueBeganPulling:withDistance:andVelocity:andGesture:"))) {
        %init(PLHomeBarGesture);
    } else if (gm && class_getInstanceMethod(gm, NSSelectorFromString(@"grabberTongueBeganPulling:withDistance:andVelocity:"))) {
        %init(PLHomeBarPlain);
    }
}
