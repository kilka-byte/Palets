#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <CoreFoundation/CoreFoundation.h>

@interface EPRootListController : PSListController
@end

@implementation EPRootListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        [self updateLargeIconsCell:NO]; // начальное состояние тумблера
    }
    return _specifiers;
}
// «Как в системе»: размер берётся с рабочего стола, тумблер серый
- (void)updateLargeIconsCell:(BOOL)animated {
    PSSpecifier *theme = nil, *large = nil;
    for (PSSpecifier *s in _specifiers) { // массив ещё может быть не привязан к таблице
        NSString *ident = [s propertyForKey:@"id"];
        if ([ident isEqualToString:@"THEME_CELL"]) theme = s;
        else if ([ident isEqualToString:@"LARGE_ICONS_CELL"]) large = s;
    }
    if (!theme || !large) return;
    [large setProperty:@([[self readPreferenceValue:theme] integerValue] != 0) forKey:@"enabled"];
    if (animated) [self reloadSpecifier:large animated:YES];
}
// Сначала запись настройки, потом обновление зависимой ячейки
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    if ([[specifier propertyForKey:@"id"] isEqualToString:@"THEME_CELL"]) [self updateLargeIconsCell:YES];
}
// Значения ползунков с двумя знаками (0.55, 4.50) ужимаются, а не обрезаются
- (void)fitLabelsIn:(UIView *)view slider:(BOOL)inSlider {
    inSlider = inSlider || [view isKindOfClass:UISlider.class];
    if (inSlider && [view isKindOfClass:UILabel.class]) { // своя подпись PSSlider
        ((UILabel *)view).adjustsFontSizeToFitWidth = YES;
        ((UILabel *)view).minimumScaleFactor = 0.7;
    }
    for (UIView *sub in view.subviews) [self fitLabelsIn:sub slider:inSlider];
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    if ([cell isKindOfClass:NSClassFromString(@"PSSliderTableCell")]) {
        cell.detailTextLabel.adjustsFontSizeToFitWidth = YES;
        cell.detailTextLabel.minimumScaleFactor = 0.7;
        [cell layoutIfNeeded]; // подпись значения может создаваться при вёрстке
        [self fitLabelsIn:cell slider:NO];
    }
    return cell;
}
// Сброс позиции полоски: правый край, центр Safe Area
- (void)resetPosition {
    CFStringRef d = CFSTR("com.ilya.edgepanel");
    CFPreferencesSetAppValue(CFSTR("side"), (__bridge CFPropertyListRef)@1, d);
    CFPreferencesSetAppValue(CFSTR("verticalPos"), (__bridge CFPropertyListRef)@0.5, d);
    CFPreferencesAppSynchronize(d);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.ilya.edgepanel/prefschanged"), NULL, NULL, YES);
}
@end
