// PLWindowManager: перетаскивание иконки из панели, стеклянный Split View и разделитель в стиле iPhone Duo.
// Файл не зависит от Tweak.x: стекло и иконки приходят снаружи через провайдеры.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Приватные интерфейсы FrontBoard

// Только объявление для компилятора: класс живёт в SpringBoard, использовать его как литерал класса нельзя
@interface FBScene : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly) id settings; // FBSSceneSettings; mutableCopy даёт FBSMutableSceneSettings
- (void)updateSettings:(id)settings withTransitionContext:(nullable id)context completion:(nullable id)completion;
@end

typedef NS_ENUM(NSInteger, PLDropZone) { PLDropZoneNone = 0, PLDropZoneTop = 1, PLDropZoneBottom = 2 };

@interface PLWindowManager : NSObject

+ (instancetype)shared;

// Сцена SpringBoard, в которой создаются окна менеджера
@property (nonatomic, weak, nullable) UIWindowScene *windowScene;
// Материал (Liquid Glass / blur) и форма приходят из Tweak.x, чтобы не дублировать код стиля
@property (nonatomic, copy, nullable) UIVisualEffect *(^effectProvider)(void);
@property (nonatomic, copy, nullable) void (^shapeStyler)(UIVisualEffectView *view, CGFloat radius);

@property (nonatomic, readonly) BOOL dragActive;        // палец тянет иконку
@property (nonatomic, readonly) BOOL splitActive;       // на экране два окна
@property (nonatomic, readonly) BOOL hasManagedScenes;  // быстрая проверка для хука FBScene

#pragma mark Drag & Drop (координаты: окно твика = экран, портрет)

- (BOOL)beginDragWithBundleID:(NSString *)bid icon:(nullable UIImage *)icon iconSize:(CGFloat)size atPoint:(CGPoint)point;
- (void)updateDragToPoint:(CGPoint)point;
- (void)endDragAtPoint:(CGPoint)point cancelled:(BOOL)cancelled;
- (void)cancelDrag;

#pragma mark Split View

// Закрыть Split View (блокировка, поворот, возврат на рабочий стол): обе сцены возвращаются в обычный режим
- (void)dismissSplitAnimated:(BOOL)animated;
// Закрыть Split, только если на экране рабочий стол (хук SBIconController не должен ломать тандем при разблокировке)
- (void)dismissSplitIfHome;
// Блокировка/разблокировка: Split прячется и возвращается в том же виде, без закрытия
- (void)handleDeviceLocked:(BOOL)locked;

// Вызывается хуком FBScene.updateSettings: для управляемых сцен принудительно задаёт frame, safeArea и foreground
- (BOOL)adjustSettings:(id)mutableSettings forScene:(id)scene;

@end

NS_ASSUME_NONNULL_END
// PLWindowManager: перетаскивание иконки из панели, стеклянный Split View и разделитель в стиле iPhone Duo.
// Файл не зависит от Tweak.x: стекло и иконки приходят снаружи через провайдеры.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Приватные интерфейсы FrontBoard

// Только объявление для компилятора: класс живёт в SpringBoard, использовать его как литерал класса нельзя
@interface FBScene : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly) id settings; // FBSSceneSettings; mutableCopy даёт FBSMutableSceneSettings
- (void)updateSettings:(id)settings withTransitionContext:(nullable id)context completion:(nullable id)completion;
@end

typedef NS_ENUM(NSInteger, PLDropZone) { PLDropZoneNone = 0, PLDropZoneTop = 1, PLDropZoneBottom = 2 };

@interface PLWindowManager : NSObject

+ (instancetype)shared;

// Сцена SpringBoard, в которой создаются окна менеджера
@property (nonatomic, weak, nullable) UIWindowScene *windowScene;
// Материал (Liquid Glass / blur) и форма приходят из Tweak.x, чтобы не дублировать код стиля
@property (nonatomic, copy, nullable) UIVisualEffect *(^effectProvider)(void);
@property (nonatomic, copy, nullable) void (^shapeStyler)(UIVisualEffectView *view, CGFloat radius);

@property (nonatomic, readonly) BOOL dragActive;        // палец тянет иконку
@property (nonatomic, readonly) BOOL splitActive;       // на экране два окна
@property (nonatomic, readonly) BOOL hasManagedScenes;  // быстрая проверка для хука FBScene

#pragma mark Drag & Drop (координаты: окно твика = экран, портрет)

- (BOOL)beginDragWithBundleID:(NSString *)bid icon:(nullable UIImage *)icon iconSize:(CGFloat)size atPoint:(CGPoint)point;
- (void)updateDragToPoint:(CGPoint)point;
- (void)endDragAtPoint:(CGPoint)point cancelled:(BOOL)cancelled;
- (void)cancelDrag;

#pragma mark Split View

// Закрыть Split View (блокировка, поворот, возврат на рабочий стол): обе сцены возвращаются в обычный режим
- (void)dismissSplitAnimated:(BOOL)animated;

// Вызывается хуком FBScene.updateSettings: для управляемых сцен принудительно задаёт frame, safeArea и foreground
- (BOOL)adjustSettings:(id)mutableSettings forScene:(id)scene;

@end

NS_ASSUME_NONNULL_END
