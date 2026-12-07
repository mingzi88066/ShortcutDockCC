#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import <objc/message.h>
#import <objc/runtime.h>
#import <sqlite3.h>
#import <os/log.h>
#import <notify.h>

// ─────────────────────────────────────────────────────────────────────────────
// Shortcut Dock CC 1.1.0
//
// A CCSupport Control Center module (a CCUIToggleModule subclass built into
// this bundle). Tapping the tile opens a panel over Control Center that lists
// the user's shortcuts; tapping one runs it with shortcuts://run-shortcut.
//
// What changed in 1.1.0, and why
// ------------------------------
// 1. The settings page is a real, compiled PSListController subclass now
//    (SDRootListController). 1.0.0 built the class at run time inside +load,
//    which left CCSupport with nothing to instantiate in Settings, so the
//    module's row never opened. The class is declared weak-imported so the
//    bundle still loads in a process where Preferences is absent; in Settings
//    Preferences is always loaded (CCSupport itself links it).
// 2. The panel is no longer a window at level 100000. Control Center's own
//    windows sit far above that, so the panel opened *under* Control Center
//    and looked like nothing happened. The panel is now hosted in the window
//    scene that currently holds the topmost window (Control Center's while it
//    is open), at a level just above that window, so it is always visible.
// 3. The shortcut list no longer depends on reaching the Shortcuts database
//    from a sandboxed process: names the user enters in the settings page are
//    merged with whatever the database scan manages to read.
// ─────────────────────────────────────────────────────────────────────────────

#ifndef APELIN_BUILD_ID
#define APELIN_BUILD_ID "dev"
#endif

#define SD_PACKAGE_ID "com.shortcutdock.cc"
#define SD_PACKAGE_ID_NS @"com.shortcutdock.cc"
#define SD_CHANGED_NOTIFICATION "com.shortcutdock.cc/changed"
#define SD_CHANGED_NOTIFICATION_NS @"com.shortcutdock.cc/changed"
#define SD_RELOAD_NOTIFICATION "com.opa334.ccsupport/ReloadProviders"

#pragma mark - Logging

static os_log_t SDLogger(void) {
    static os_log_t logger = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logger = os_log_create(SD_PACKAGE_ID, "ShortcutDockCC");
    });
    return logger;
}

#define SDLog(fmt, ...) os_log_with_type(SDLogger(), OS_LOG_TYPE_DEFAULT, fmt, ##__VA_ARGS__)
#define SDLogErr(fmt, ...) os_log_with_type(SDLogger(), OS_LOG_TYPE_ERROR, fmt, ##__VA_ARGS__)

__attribute__((constructor)) static void SDLoadMarker(void) {
    SDLog("ApelinLoaded " APELIN_BUILD_ID);
    SDLog("bundle loaded in %{public}@", NSProcessInfo.processInfo.processName);
}

#pragma mark - Preferences (weak: absent in SpringBoard without CCSupport)

@class PSSpecifier;

__attribute__((weak_import))
@interface PSListController : UIViewController
- (NSArray *)specifiers;
- (void)reloadSpecifiers;
- (id)readPreferenceValue:(PSSpecifier *)specifier;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
@end

__attribute__((weak_import))
@interface PSSpecifier : NSObject
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                  target:(id)target
                                     set:(SEL)set
                                     get:(SEL)get
                                  detail:(Class)detail
                                    cell:(long)cell
                                    edit:(Class)edit;
+ (instancetype)groupSpecifierWithName:(NSString *)name;
+ (instancetype)emptyGroupSpecifier;
- (void)setProperty:(id)property forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

enum {
    SDPSCellGroup = 0,
    SDPSCellLinkList = 2,
    SDPSCellSwitch = 6,
    SDPSCellEditText = 8,
    SDPSCellButton = 13,
};

static id SDPreference(NSString *key) {
    if (key.length == 0) {
        return nil;
    }
    CFPropertyListRef value =
        CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR(SD_PACKAGE_ID));
    return value ? (__bridge_transfer id)value : nil;
}

static BOOL SDPreferenceBool(NSString *key, BOOL fallback) {
    id value = SDPreference(key);
    return value != nil ? [value boolValue] : fallback;
}

#pragma mark - Shortcut store

static NSTimeInterval const kSDStoreTTL = 60.0;

static NSArray<NSString *> *SDDatabaseCandidates(void) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithArray:@[
        @"/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/private/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/var/jb/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
    ]];

    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSString *groupRoot = @"/var/mobile/Containers/Shared/AppGroup";
    NSArray<NSString *> *groups =
        [fileManager contentsOfDirectoryAtPath:groupRoot error:NULL];
    for (NSString *group in groups) {
        NSString *path = [[groupRoot stringByAppendingPathComponent:group]
            stringByAppendingPathComponent:@"Library/Shortcuts/Shortcuts.sqlite"];
        if ([fileManager fileExistsAtPath:path]) {
            [candidates addObject:path];
        }
    }
    return candidates;
}

static NSArray<NSString *> *SDStringsFromQuery(sqlite3 *db, NSString *sql) {
    NSMutableArray<NSString *> *rows = [NSMutableArray array];
    sqlite3_stmt *statement = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) {
        return rows;
    }
    while (sqlite3_step(statement) == SQLITE_ROW) {
        const unsigned char *text = sqlite3_column_text(statement, 0);
        if (text != NULL) {
            [rows addObject:[NSString stringWithUTF8String:(const char *)text]];
        }
    }
    sqlite3_finalize(statement);
    return rows;
}

static NSArray<NSString *> *SDColumnsOfTable(sqlite3 *db, NSString *table) {
    NSString *sql = [NSString stringWithFormat:@"PRAGMA table_info('%@')", table];
    NSMutableArray<NSString *> *columns = [NSMutableArray array];
    sqlite3_stmt *statement = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) {
        return columns;
    }
    while (sqlite3_step(statement) == SQLITE_ROW) {
        const unsigned char *name = sqlite3_column_text(statement, 1);
        if (name != NULL) {
            [columns addObject:[NSString stringWithUTF8String:(const char *)name]];
        }
    }
    sqlite3_finalize(statement);
    return columns;
}

static sqlite3 *SDOpenDatabase(NSString *path) {
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db,
                        SQLITE_OPEN_READONLY, NULL) == SQLITE_OK) {
        return db;
    }
    if (db != NULL) {
        sqlite3_close(db);
    }
    return NULL;
}

static NSArray<NSString *> *SDReadNamesFromDatabase(NSString *path) {
    sqlite3 *db = SDOpenDatabase(path);
    if (db == NULL) {
        SDLog("cannot open %{public}@", path);
        return @[];
    }

    NSArray<NSString *> *tables =
        SDStringsFromQuery(db, @"SELECT name FROM sqlite_master WHERE type = 'table'");

    NSMutableArray<NSString *> *ranked = [NSMutableArray array];
    for (NSString *table in tables) {
        NSString *upper = table.uppercaseString;
        if ([upper containsString:@"SHORTCUT"]) {
            [ranked insertObject:table atIndex:0];
        } else if ([upper containsString:@"WORKFLOW"]) {
            [ranked addObject:table];
        }
    }

    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    for (NSString *table in ranked) {
        NSArray<NSString *> *columns = SDColumnsOfTable(db, table);
        if (![columns containsObject:@"ZNAME"]) {
            continue;
        }
        BOOL hasTombstone = [columns containsObject:@"ZTOMBSTONE"];
        NSString *sql = [NSString
            stringWithFormat:@"SELECT DISTINCT ZNAME FROM '%@' WHERE ZNAME IS "
                             @"NOT NULL AND LENGTH(ZNAME) > 0%@",
                             table,
                             hasTombstone
                                 ? @" AND (ZTOMBSTONE IS NULL OR ZTOMBSTONE = 0)"
                                 : @""];
        for (NSString *raw in SDStringsFromQuery(db, sql)) {
            NSString *name = [raw
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (name.length > 0) {
                [names addObject:name];
            }
        }
        if (names.count > 0) {
            break;
        }
    }

    sqlite3_close(db);
    return names.array;
}

static NSArray<NSString *> *SDDatabaseShortcutNames(BOOL forceReload) {
    static NSArray<NSString *> *cache = nil;
    static NSDate *stamp = nil;

    if (!forceReload && cache != nil &&
        [stamp timeIntervalSinceNow] > -kSDStoreTTL) {
        return cache;
    }

    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSString *path in SDDatabaseCandidates()) {
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            continue;
        }
        NSArray<NSString *> *names = SDReadNamesFromDatabase(path);
        if (names.count > 0) {
            SDLog("%lu shortcuts from %{public}@", (unsigned long)names.count, path);
            [result addObjectsFromArray:names];
            break;
        }
    }
    cache = result.copy;
    stamp = [NSDate date];
    return cache;
}

// Names typed into the settings page: one per line (a comma also separates).
static NSArray<NSString *> *SDManualShortcutNames(void) {
    id raw = SDPreference(@"ExtraShortcuts");
    if (![raw isKindOfClass:NSString.class]) {
        return @[];
    }
    NSString *text = (NSString *)raw;
    NSCharacterSet *separators =
        [NSCharacterSet characterSetWithCharactersInString:@",，;；\n\r\t"];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *piece in [text componentsSeparatedByCharactersInSet:separators]) {
        NSString *name = [piece
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length > 0) {
            [names addObject:name];
        }
    }
    return names;
}

// Database names first, then the manual ones, deduplicated by name.
static NSArray<NSString *> *SDShortcutNames(BOOL forceReload) {
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    [names addObjectsFromArray:SDDatabaseShortcutNames(forceReload)];
    [names addObjectsFromArray:SDManualShortcutNames()];
    return [names.array sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

// The one shortcut the tile runs, chosen in the settings page.
static NSString *SDSelectedShortcut(void) {
    id value = SDPreference(@"SelectedShortcut");
    if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) {
        return (NSString *)value;
    }
    return nil;
}

#pragma mark - Palette

static UIColor *SDHueForName(NSString *name) {
    uint32_t hash = 2166136261u;
    for (NSUInteger index = 0; index < name.length; index++) {
        hash = (hash ^ (uint32_t)[name characterAtIndex:index]) * 16777619u;
    }
    CGFloat hue = (CGFloat)(hash % 360u) / 360.0;
    CGFloat saturation = 0.58 + (CGFloat)((hash >> 7) % 18u) / 100.0;
    return [UIColor colorWithHue:hue saturation:saturation brightness:0.95 alpha:1.0];
}

static UIColor *SDDarker(UIColor *color, CGFloat delta) {
    CGFloat hue = 0.0, saturation = 0.0, brightness = 0.0, alpha = 1.0;
    if (![color getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha]) {
        return color;
    }
    return [UIColor colorWithHue:hue
                      saturation:MIN(1.0, saturation + 0.05)
                      brightness:MAX(0.0, brightness - delta)
                           alpha:alpha];
}

#pragma mark - Running a shortcut

static void SDRunShortcut(NSString *name, id context);

// Set by -setContentModuleContext: when Control Center hands the module its
// context, and what the module uses to launch the shortcut.
static id SDModuleContext = nil;

#pragma mark - Grid cell

static CGFloat const kSDCellHeight = 100.0;
static CGFloat const kSDBubble = 56.0;

@interface SDTileCell : UICollectionViewCell
- (void)bindName:(NSString *)name showCaptions:(BOOL)showCaptions;
@end

@implementation SDTileCell {
    UIView *_bubble;
    CAGradientLayer *_gradient;
    UILabel *_initial;
    UILabel *_caption;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _bubble = [[UIView alloc] initWithFrame:CGRectZero];
        _bubble.userInteractionEnabled = NO;
        _bubble.clipsToBounds = YES;
        _bubble.layer.cornerRadius = kSDBubble * 0.5;
        _bubble.layer.cornerCurve = kCACornerCurveContinuous;

        _gradient = [CAGradientLayer layer];
        _gradient.startPoint = CGPointMake(0.1, 0.0);
        _gradient.endPoint = CGPointMake(0.9, 1.0);
        [_bubble.layer addSublayer:_gradient];

        _initial = [[UILabel alloc] initWithFrame:CGRectZero];
        _initial.font = [UIFont systemFontOfSize:23.0 weight:UIFontWeightBold];
        _initial.textColor = UIColor.whiteColor;
        _initial.textAlignment = NSTextAlignmentCenter;
        [_bubble addSubview:_initial];

        _caption = [[UILabel alloc] initWithFrame:CGRectZero];
        _caption.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        _caption.textColor = UIColor.labelColor;
        _caption.textAlignment = NSTextAlignmentCenter;
        _caption.numberOfLines = 2;
        _caption.lineBreakMode = NSLineBreakByTruncatingTail;

        [self.contentView addSubview:_bubble];
        [self.contentView addSubview:_caption];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.contentView.bounds);
    _bubble.frame = CGRectMake((width - kSDBubble) * 0.5, 0.0, kSDBubble, kSDBubble);
    _gradient.frame = _bubble.bounds;
    _initial.frame = _bubble.bounds;
    _caption.frame = CGRectMake(-2.0, kSDBubble + 6.0, width + 4.0, 32.0);
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.contentView.alpha = 1.0;
    self.contentView.transform = CGAffineTransformIdentity;
}

- (void)bindName:(NSString *)name showCaptions:(BOOL)showCaptions {
    _caption.hidden = !showCaptions;
    _caption.text = name;
    _initial.text = name.length > 0 ? [[name substringToIndex:1] uppercaseString] : @"•";
    UIColor *base = SDHueForName(name);
    _gradient.colors = @[ (id)base.CGColor, (id)SDDarker(base, 0.24).CGColor ];
    _gradient.locations = @[ @0.0, @1.0 ];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.14
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
                       self.contentView.alpha = highlighted ? 0.75 : 1.0;
                       self.contentView.transform =
                           highlighted ? CGAffineTransformMakeScale(0.92, 0.92)
                                       : CGAffineTransformIdentity;
                     }
                     completion:nil];
}

@end

#pragma mark - Panel controller

@interface SDPanelController
    : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, copy) void (^onPick)(NSString *name);
@property (nonatomic, copy) void (^onClose)(void);
- (void)reloadNow;
@end

@implementation SDPanelController {
    UIView *_dim;
    UIView *_panel;
    UIVisualEffectView *_blur;
    UILabel *_titleLabel;
    UIButton *_reloadButton;
    UIButton *_closeButton;
    UICollectionView *_grid;
    UICollectionViewFlowLayout *_layout;
    UIView *_emptyBox;
    UILabel *_emptyLabel;
    UIActivityIndicatorView *_spinner;

    NSArray<NSString *> *_names;
    BOOL _loading;
    BOOL _showCaptions;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _names = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    _showCaptions = SDPreferenceBool(@"ShowNames", YES);

    _dim = [[UIView alloc] initWithFrame:CGRectZero];
    _dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    _dim.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closeTapped)];
    [_dim addGestureRecognizer:tap];
    [self.view addSubview:_dim];

    _panel = [[UIView alloc] initWithFrame:CGRectZero];
    _panel.clipsToBounds = YES;
    _panel.layer.cornerRadius = 22.0;
    _panel.layer.cornerCurve = kCACornerCurveContinuous;
    [self.view addSubview:_panel];

    _blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    _blur.clipsToBounds = YES;
    _blur.layer.cornerRadius = 22.0;
    _blur.layer.cornerCurve = kCACornerCurveContinuous;
    [_panel addSubview:_blur];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = @"快捷指令";
    _titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.labelColor;
    [_panel addSubview:_titleLabel];

    _reloadButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_reloadButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"]
                   forState:UIControlStateNormal];
    _reloadButton.tintColor = UIColor.secondaryLabelColor;
    [_reloadButton addTarget:self
                      action:@selector(reloadTapped)
            forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_reloadButton];

    _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
                  forState:UIControlStateNormal];
    _closeButton.tintColor = UIColor.secondaryLabelColor;
    [_closeButton addTarget:self
                     action:@selector(closeTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_closeButton];

    _layout = [[UICollectionViewFlowLayout alloc] init];
    _layout.sectionInset = UIEdgeInsetsZero;

    _grid = [[UICollectionView alloc] initWithFrame:CGRectZero
                               collectionViewLayout:_layout];
    _grid.backgroundColor = UIColor.clearColor;
    _grid.showsVerticalScrollIndicator = NO;
    _grid.alwaysBounceVertical = YES;
    _grid.dataSource = self;
    _grid.delegate = self;
    [_grid registerClass:[SDTileCell class] forCellWithReuseIdentifier:@"SDTileCell"];
    [_panel addSubview:_grid];

    _emptyBox = [[UIView alloc] initWithFrame:CGRectZero];
    _emptyBox.hidden = YES;
    [_panel addSubview:_emptyBox];

    _spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.hidesWhenStopped = YES;
    [_emptyBox addSubview:_spinner];

    _emptyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _emptyLabel.font = [UIFont systemFontOfSize:13.0];
    _emptyLabel.textColor = UIColor.secondaryLabelColor;
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    [_emptyBox addSubview:_emptyLabel];

    [self loadForceReload:NO];
    SDLog("panel ready");
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGRect bounds = self.view.bounds;
    _dim.frame = bounds;

    CGFloat width = MIN(CGRectGetWidth(bounds) - 32.0, 380.0);
    CGFloat height = MIN(CGRectGetHeight(bounds) - 170.0, 500.0);
    if (height < 300.0) {
        height = MAX(240.0, CGRectGetHeight(bounds) - 40.0);
    }
    _panel.frame = CGRectMake((CGRectGetWidth(bounds) - width) * 0.5,
                              (CGRectGetHeight(bounds) - height) * 0.5, width, height);
    _blur.frame = _panel.bounds;

    CGFloat pad = 18.0;
    CGFloat panelWidth = CGRectGetWidth(_panel.bounds);
    _titleLabel.frame = CGRectMake(pad, 14.0, panelWidth - pad * 3.0 - 64.0, 36.0);
    _reloadButton.frame = CGRectMake(panelWidth - pad - 60.0, 17.0, 30.0, 30.0);
    _closeButton.frame = CGRectMake(panelWidth - pad - 30.0, 17.0, 30.0, 30.0);

    CGFloat gridTop = 60.0;
    CGRect gridFrame = CGRectMake(pad, gridTop, panelWidth - pad * 2.0,
                                  MAX(0.0, CGRectGetHeight(_panel.bounds) - gridTop - 12.0));
    _grid.frame = gridFrame;

    CGFloat spacing = 8.0;
    CGFloat columns = 3.0;
    CGFloat itemWidth =
        floor((CGRectGetWidth(gridFrame) - spacing * (columns - 1.0)) / columns);
    if (itemWidth > 0.0) {
        _layout.itemSize = CGSizeMake(itemWidth, kSDCellHeight);
        _layout.minimumInteritemSpacing = spacing;
        _layout.minimumLineSpacing = 4.0;
    }

    _emptyBox.frame = gridFrame;
    _spinner.center = CGPointMake(CGRectGetMidX(_emptyBox.bounds), 22.0);
    _emptyLabel.frame = CGRectMake(12.0, 48.0,
                                   CGRectGetWidth(_emptyBox.bounds) - 24.0, 96.0);
}

#pragma mark Data

- (void)loadForceReload:(BOOL)force {
    if (_loading) {
        return;
    }
    _loading = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      NSArray<NSString *> *names = SDShortcutNames(force);
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_loading = NO;
        [self applyNames:names];
      });
    });
}

- (void)applyNames:(NSArray<NSString *> *)names {
    _names = names ?: @[];
    [_spinner stopAnimating];

    _titleLabel.text = _names.count > 0
        ? [NSString stringWithFormat:@"快捷指令 · %lu", (unsigned long)_names.count]
        : @"快捷指令";

    if (_names.count == 0) {
        _grid.hidden = YES;
        _emptyBox.hidden = NO;
        _emptyLabel.text = @"没读到快捷指令。\n在「设置 › 控制中心 › 快捷指令面板」里\n手动填几个快捷指令的名字，再点右上角刷新。";
    } else {
        _emptyBox.hidden = YES;
        _grid.hidden = NO;
        [_grid reloadData];
    }
}

#pragma mark Actions

- (void)reloadTapped {
    _grid.hidden = YES;
    _emptyBox.hidden = NO;
    _emptyLabel.text = @"正在读取快捷指令…";
    [_spinner startAnimating];
    _loading = NO;
    [self loadForceReload:YES];
    SDLog("panel reload");
}

- (void)reloadNow {
    [self reloadTapped];
}

- (void)closeTapped {
    if (self.onClose) {
        self.onClose();
    }
}

#pragma mark Grid

- (NSInteger)collectionView:(UICollectionView *)collectionView
     numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)_names.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    SDTileCell *tile = (SDTileCell *)[collectionView
        dequeueReusableCellWithReuseIdentifier:@"SDTileCell"
                                  forIndexPath:indexPath];
    [tile bindName:_names[(NSUInteger)indexPath.item] showCaptions:_showCaptions];
    return tile;
}

- (void)collectionView:(UICollectionView *)collectionView
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];
    if ((NSUInteger)indexPath.item >= _names.count) {
        return;
    }
    if (self.onPick) {
        self.onPick(_names[(NSUInteger)indexPath.item]);
    }
}

@end

#pragma mark - Panel window

static UIWindow *SDPanelWindow = nil;
static NSTimeInterval SDLastOpen = 0.0;

static void SDClosePanel(void) {
    if (SDPanelWindow == nil) {
        return;
    }
    SDLog("panel closed");
    UIWindow *window = SDPanelWindow;
    SDPanelWindow = nil;
    window.hidden = YES;
    window.rootViewController = nil;
}

// The panel goes into the scene that holds the topmost window (Control
// Center's while Control Center is open, the home screen otherwise), at a
// level just above it: nothing in that scene can then cover it.
static UIWindowScene *SDPickScene(CGFloat *outLevel) {
    UIWindowScene *bestScene = nil;
    NSInteger bestState = -1;
    CGFloat bestLevel = -1.0;

    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        CGFloat level = 0.0;
        NSMutableString *roots = [NSMutableString string];
        for (UIWindow *window in windowScene.windows) {
            if (window.windowLevel > level) {
                level = window.windowLevel;
            }
            [roots appendFormat:@"%@/%.0f ", NSStringFromClass(window.rootViewController.class),
                                       (double)window.windowLevel];
        }

        NSInteger state = 0;
        switch (windowScene.activationState) {
        case UISceneActivationStateForegroundActive:
            state = 2;
            break;
        case UISceneActivationStateForegroundInactive:
            state = 1;
            break;
        default:
            state = 0;
            break;
        }

        SDLog("scene %{public}@ state=%ld level=%.0f windows=[%{public}@]",
              NSStringFromClass(windowScene.class), (long)state, (double)level, roots);

        if (state > bestState || (state == bestState && level > bestLevel)) {
            bestScene = windowScene;
            bestState = state;
            bestLevel = level;
        }
    }

    if (outLevel != NULL) {
        *outLevel = MAX(bestLevel, 1000.0);
    }
    return bestScene;
}

static void SDOpenPanel(id context) {
    if (SDPanelWindow != nil) {
        SDClosePanel();
        return;
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - SDLastOpen < 0.6) {
        SDLog("panel open ignored (debounce)");
        return;
    }
    SDLastOpen = now;

    CGFloat level = 0.0;
    UIWindowScene *scene = SDPickScene(&level);
    if (scene == nil) {
        SDLogErr("no window scene, cannot show the panel");
        return;
    }

    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.windowLevel = level + 100.0;
    window.frame = scene.coordinateSpace.bounds;
    window.backgroundColor = UIColor.clearColor;

    SDPanelController *panel = [[SDPanelController alloc] init];
    panel.onClose = ^{
      SDClosePanel();
    };
    panel.onPick = ^(NSString *name) {
      SDLog("picked %{public}@", name);
      SDClosePanel();
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), ^{
                       SDRunShortcut(name, context);
                     });
    };

    window.rootViewController = panel;
    window.hidden = NO;

    SDPanelWindow = window;

    SDLog("panel shown: scene=%{public}@ level=%.0f frame=%.0fx%.0f",
          NSStringFromClass(scene.class), (double)window.windowLevel,
          (double)CGRectGetWidth(window.frame), (double)CGRectGetHeight(window.frame));

    panel.view.alpha = 0.0;
    [UIView animateWithDuration:0.2
                     animations:^{
                       panel.view.alpha = 1.0;
                     }];
}

#pragma mark - Running a shortcut

static void SDOpenURLThroughWorkspace(NSURL *url) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (workspaceClass == Nil) {
        return;
    }
    id workspace =
        ((id(*)(id, SEL))objc_msgSend)(workspaceClass,
                                       NSSelectorFromString(@"defaultWorkspace"));
    SEL openSelector = NSSelectorFromString(@"openURL:");
    if (workspace != nil && [workspace respondsToSelector:openSelector]) {
        ((BOOL(*)(id, SEL, id))objc_msgSend)(workspace, openSelector, url);
        SDLog("opened via LSApplicationWorkspace");
    }
}

static void SDRunShortcut(NSString *name, id context) {
    if (name.length == 0) {
        return;
    }
    NSURLComponents *components =
        [NSURLComponents componentsWithString:@"shortcuts://run-shortcut"];
    if (components == nil) {
        return;
    }
    components.queryItems = @[ [NSURLQueryItem queryItemWithName:@"name" value:name] ];
    NSURL *url = components.URL;
    if (url == nil) {
        return;
    }
    SDLog("run %{public}@", name);

    SEL opener = NSSelectorFromString(@"openURL:completionHandler:");
    if (context != nil && [context respondsToSelector:opener]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(context, opener, url, ^(BOOL ok) {
          SDLog("context open ok=%d", (int)ok);
        });
        return;
    }

    UIApplication *app = UIApplication.sharedApplication;
    SEL appOpener = NSSelectorFromString(@"openURL:options:completionHandler:");
    if ([app respondsToSelector:appOpener]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
            app, appOpener, url, @{}, ^(BOOL ok) {
              SDLog("app open ok=%d", (int)ok);
              if (!ok) {
                  SDOpenURLThroughWorkspace(url);
              }
            });
        return;
    }

    SDOpenURLThroughWorkspace(url);
}

// A tile tap: run the shortcut the settings page currently has selected.
static void SDTileRunSelected(id context) {
    NSString *name = SDSelectedShortcut();
    if (name.length == 0) {
        SDLogErr("tile tapped with no shortcut selected in settings");
        return;
    }
    SDRunShortcut(name, context);
}

#pragma mark - Settings page

// A compiled PSListController subclass: CCSupport instantiates it by the name
// in Info.plist (CCSPreferencesRootListController) once Settings has loaded
// this bundle, so it has to exist as a real class in the binary.

@interface SDRootListController : PSListController
@end

// A button row's action: PSSpecifier has -setButtonAction:; when it does not,
// the string property is what PSListController's plist loader would leave.
static void SDSetButtonAction(PSSpecifier *specifier, SEL action) {
    SEL setter = NSSelectorFromString(@"setButtonAction:");
    if ([specifier respondsToSelector:setter]) {
        ((void (*)(id, SEL, SEL))objc_msgSend)(specifier, setter, action);
        return;
    }
    [specifier setProperty:NSStringFromSelector(action) forKey:@"action"];
}

@implementation SDRootListController {
    NSMutableArray *_rows;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    id value = SDPreference(key);
    if (value != nil) {
        return value;
    }
    return [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) {
        return;
    }
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
    notify_post(SD_CHANGED_NOTIFICATION);
    // CCSupport rebuilds its module list on this name, so a ticked shortcut
    // shows up under Settings > Control Center without a respring.
    notify_post(SD_RELOAD_NOTIFICATION);
    SDLog("setting %{public}@ written", key);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快捷指令面板";
    SDLog("settings page loaded");
}

- (NSArray *)specifiers {
    // Rebuilt on every call: the cached names arrive from the daemon while
    // Settings is already running.

    NSMutableArray *rows = [NSMutableArray array];
    if (NSClassFromString(@"PSSpecifier") == Nil) {
        SDLogErr("Preferences framework absent: settings page has no rows");
        _rows = rows;
        return _rows;
    }
    SEL getter = @selector(readPreferenceValue:);
    SEL setter = @selector(setPreferenceValue:specifier:);

    PSSpecifier *intro =
        [PSSpecifier groupSpecifierWithName:@"怎么用"];
    [intro setProperty:@"点控制中心里的「快捷指令面板」磁贴，面板会盖在控制中心上面，列出下面这份名单。点任意一个就跑它。"
                 forKey:@"footerText"];
    [rows addObject:intro];

    PSSpecifier *showNames = [PSSpecifier preferenceSpecifierNamed:@"显示快捷指令名称"
                                                            target:self
                                                               set:setter
                                                               get:getter
                                                            detail:Nil
                                                              cell:SDPSCellSwitch
                                                              edit:Nil];
    [showNames setProperty:@"ShowNames" forKey:@"key"];
    [showNames setProperty:@"ShowNames" forKey:@"id"];
    [showNames setProperty:@YES forKey:@"default"];
    [showNames setProperty:SD_PACKAGE_ID_NS forKey:@"defaults"];
    [showNames setProperty:SD_CHANGED_NOTIFICATION_NS forKey:@"PostNotification"];
    [rows addObject:showNames];

    PSSpecifier *haptics = [PSSpecifier preferenceSpecifierNamed:@"点按震动反馈"
                                                          target:self
                                                             set:setter
                                                             get:getter
                                                          detail:Nil
                                                            cell:SDPSCellSwitch
                                                            edit:Nil];
    [haptics setProperty:@"Haptics" forKey:@"key"];
    [haptics setProperty:@"Haptics" forKey:@"id"];
    [haptics setProperty:@YES forKey:@"default"];
    [haptics setProperty:SD_PACKAGE_ID_NS forKey:@"defaults"];
    [haptics setProperty:SD_CHANGED_NOTIFICATION_NS forKey:@"PostNotification"];
    [rows addObject:haptics];

    // The names come from the preferences domain: the provider bundle, which
    // runs inside SpringBoard, is the only part of this package that can read
    // the Shortcuts database, and it writes them here (KnownShortcuts).
    id knownValue = SDPreference(@"KnownShortcuts");
    NSArray<NSString *> *knownNames =
        [knownValue isKindOfClass:NSArray.class] ? (NSArray<NSString *> *)knownValue : @[];

    NSString *status;
    if (knownNames.count > 0) {
        NSUInteger enabled = 0;
        for (NSString *name in knownNames) {
            if (SDPreferenceBool([NSString stringWithFormat:@"Select:%@", name], NO)) {
                enabled++;
            }
        }
        status = [NSString stringWithFormat:@"共 %lu 个快捷指令，已勾选 %lu 个。"
                                            @"控制中心的磁贴点一下就会运行选中的那一条。",
                                            (unsigned long)knownNames.count, (unsigned long)enabled];
    } else {
        status = @"还没读到快捷指令名单。先打开一次控制中心（让 SpringBoard 读一次库），"
                 @"再回到这里点「刷新名单」。";
    }
    PSSpecifier *statusGroup = [PSSpecifier groupSpecifierWithName:@"快捷指令"];
    [statusGroup setProperty:status forKey:@"footerText"];
    [rows addObject:statusGroup];

    PSSpecifier *listGroup = [PSSpecifier groupSpecifierWithName:@"磁贴运行的快捷指令"];
    [listGroup setProperty:@"选一条；控制中心那个磁贴点一下就直接运行它。"
                      forKey:@"footerText"];
    [rows addObject:listGroup];

    if (knownNames.count > 0) {
        PSSpecifier *choice = [PSSpecifier preferenceSpecifierNamed:@"当前快捷指令"
                                                             target:self
                                                                set:setter
                                                                get:getter
                                                             detail:Nil
                                                               cell:SDPSCellLinkList
                                                               edit:Nil];
        [choice setProperty:@"SelectedShortcut" forKey:@"key"];
        [choice setProperty:@"SelectedShortcut" forKey:@"id"];
        [choice setProperty:knownNames.firstObject forKey:@"default"];
        [choice setProperty:SD_PACKAGE_ID_NS forKey:@"defaults"];
        [choice setProperty:knownNames forKey:@"values"];
        [choice setProperty:knownNames forKey:@"titles"];
        [choice setProperty:@YES forKey:@"enabled"];
        [rows addObject:choice];
    }

    [rows addObject:[PSSpecifier emptyGroupSpecifier]];

    PSSpecifier *preview = [PSSpecifier preferenceSpecifierNamed:@"预览面板"
                                                          target:self
                                                             set:NULL
                                                             get:NULL
                                                          detail:Nil
                                                            cell:SDPSCellButton
                                                            edit:Nil];
    [preview setProperty:@"previewTapped" forKey:@"id"];
    [preview setProperty:@YES forKey:@"enabled"];
    SDSetButtonAction(preview, @selector(previewTapped));
    [rows addObject:preview];

    PSSpecifier *reload = [PSSpecifier preferenceSpecifierNamed:@"刷新名单"
                                                         target:self
                                                            set:NULL
                                                            get:NULL
                                                         detail:Nil
                                                           cell:SDPSCellButton
                                                           edit:Nil];
    [reload setProperty:@"reloadTapped" forKey:@"id"];
    [reload setProperty:@YES forKey:@"enabled"];
    SDSetButtonAction(reload, @selector(reloadTapped));
    [rows addObject:reload];

    PSSpecifier *openApp = [PSSpecifier preferenceSpecifierNamed:@"打开「快捷指令」App"
                                                          target:self
                                                             set:NULL
                                                             get:NULL
                                                          detail:Nil
                                                            cell:SDPSCellButton
                                                            edit:Nil];
    [openApp setProperty:@"openShortcutsTapped" forKey:@"id"];
    [openApp setProperty:@YES forKey:@"enabled"];
    SDSetButtonAction(openApp, @selector(openShortcutsTapped));
    [rows addObject:openApp];

    _rows = rows;
    SDLog("specifiers built: rows=%lu known=%lu", (unsigned long)rows.count,
          (unsigned long)knownNames.count);
    // Visible to `icli prefs read com.shortcutdock.cc` even when the log is
    // gone, so the settings side can be checked without a live listener.
    NSString *debug = [NSString stringWithFormat:@"rows=%lu known=%lu",
                                                 (unsigned long)rows.count,
                                                 (unsigned long)knownNames.count];
    CFPreferencesSetAppValue(CFSTR("SettingsDebug"), (__bridge CFPropertyListRef)debug,
                             CFSTR(SD_PACKAGE_ID));
    CFPreferencesAppSynchronize(CFSTR(SD_PACKAGE_ID));
    return _rows;
}

- (void)previewTapped {
    SDLog("settings preview tapped");
    SDOpenPanel(nil);
}

- (void)reloadTapped {
    SDLog("settings reload tapped");
    // Ask the daemon to read the database again, then rebuild the rows.
    notify_post("com.shortcutdock.cc/rescan");
    _rows = nil;
    [self reloadSpecifiers];
}

- (void)openShortcutsTapped {
    UIApplication *app = UIApplication.sharedApplication;
    NSURL *url = [NSURL URLWithString:@"shortcuts://"];
    if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:url options:@{} completionHandler:nil];
    }
}

@end

#pragma mark - Tile content (a real control inside the tile)

@interface SDTileButtonController : UIViewController
@end

@implementation SDTileButtonController {
    UIView *_plate;
    UIImageView *_icon;
    UILabel *_caption;
    UIButton *_hit;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    _plate = [[UIView alloc] initWithFrame:CGRectZero];
    _plate.userInteractionEnabled = NO;
    _plate.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _plate.layer.cornerRadius = 16.0;
    _plate.layer.cornerCurve = kCACornerCurveContinuous;
    [self.view addSubview:_plate];

    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:27.0
                                                        weight:UIImageSymbolWeightSemibold];
    UIImage *glyph = [UIImage systemImageNamed:@"bolt.fill" withConfiguration:configuration];
    _icon = [[UIImageView alloc]
        initWithImage:[glyph imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    _icon.tintColor = UIColor.whiteColor;
    _icon.userInteractionEnabled = NO;
    [self.view addSubview:_icon];

    _caption = [[UILabel alloc] initWithFrame:CGRectZero];
    _caption.text = @"快捷指令";
    _caption.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    _caption.textColor = [UIColor colorWithWhite:1.0 alpha:0.9];
    _caption.textAlignment = NSTextAlignmentCenter;
    _caption.userInteractionEnabled = NO;
    [self.view addSubview:_caption];

    _hit = [UIButton buttonWithType:UIButtonTypeCustom];
    _hit.backgroundColor = UIColor.clearColor;
    _hit.adjustsImageWhenHighlighted = NO;
    [_hit addTarget:self
             action:@selector(tapped)
   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_hit];

    SDLog("tile ready");
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGRect bounds = self.view.bounds;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = CGRectGetHeight(bounds);
    CGFloat side = MIN(width, height);

    _hit.frame = bounds;
    _plate.frame = bounds;
    _plate.layer.cornerRadius = side * 0.30;

    BOOL compact = side < 82.0;
    CGFloat iconSide = compact ? side * 0.40 : MIN(30.0, side * 0.28);
    CGFloat centerY = compact ? height * 0.5 : height * 0.42;
    _icon.frame = CGRectMake((width - iconSide) * 0.5, centerY - iconSide * 0.5,
                             iconSide, iconSide);

    _caption.hidden = compact;
    _caption.frame = CGRectMake(0.0, CGRectGetMaxY(_icon.frame) + 3.0, width, 13.0);
}

- (BOOL)isSelected {
    return NO;
}

- (void)tapped {
    SDLog("tile control tapped");
    if (SDPreferenceBool(@"Haptics", YES)) {
        UIImpactFeedbackGenerator *generator =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [generator impactOccurred];
    }
    SDTileRunSelected(SDModuleContext);
}

@end

#pragma mark - Module

// The module class is built at run time on top of ControlCenterUIKit's
// CCUIToggleModule. A compiled subclass would leave a strong undefined
// reference to that class in this binary, and the bundle then fails to load in
// every process without ControlCenterUIKit — Settings, which is exactly where
// CCSupport instantiates our settings page.

@interface CCUIToggleModule : NSObject
@end

static SDTileButtonController *SDModuleTileController = nil;

static BOOL SDModuleIsSelected(id self, SEL _cmd) {
    return NO;
}

static void SDModuleSetSelected(id self, SEL _cmd, BOOL selected) {
    SDLog("toggle tapped (selected=%d)", (int)selected);
    if (SDPreferenceBool(@"Haptics", YES)) {
        UIImpactFeedbackGenerator *generator =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [generator impactOccurred];
    }
    SDOpenPanel(SDModuleContext);
}

static id SDModuleContentViewController(id self, SEL _cmd) {
    if (SDModuleTileController == nil) {
        SDModuleTileController = [[SDTileButtonController alloc] init];
        SDLog("tile controller created");
    }
    return SDModuleTileController;
}

static void SDModuleSetContext(id self, SEL _cmd, id context) {
    SDModuleContext = context;
    SDLog("module context: %{public}@", NSStringFromClass([context class]));
}

static UIImage *SDModuleIconGlyph(id self, SEL _cmd) {
    UIImage *glyph = [UIImage imageNamed:@"Icon"
                                inBundle:[NSBundle bundleForClass:[SDTileButtonController class]]
           compatibleWithTraitCollection:nil];
    if (glyph == nil) {
        glyph = [UIImage systemImageNamed:@"bolt.fill"];
    }
    return [glyph imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIColor *SDModuleSelectedColor(id self, SEL _cmd) {
    return [UIColor colorWithRed:1.0 green:0.45 blue:0.35 alpha:1.0];
}

__attribute__((constructor)) static void SDRegisterModuleClass(void) {
    if (objc_getClass("ShortcutDockCC") != Nil) {
        return;
    }
    Class base = NSClassFromString(@"CCUIToggleModule");
    if (base == Nil) {
        SDLogErr("CCUIToggleModule unavailable; module class not created");
        return;
    }
    Class cls = objc_allocateClassPair(base, "ShortcutDockCC", 0);
    if (cls == Nil) {
        SDLogErr("objc_allocateClassPair failed");
        return;
    }
    class_addMethod(cls, @selector(isSelected), (IMP)SDModuleIsSelected, "B@:");
    class_addMethod(cls, @selector(setSelected:), (IMP)SDModuleSetSelected, "v@:B");
    class_addMethod(cls, @selector(contentViewController), (IMP)SDModuleContentViewController, "@@:");
    class_addMethod(cls, @selector(setContentModuleContext:), (IMP)SDModuleSetContext, "v@:@");
    class_addMethod(cls, @selector(iconGlyph), (IMP)SDModuleIconGlyph, "@@:");
    class_addMethod(cls, @selector(selectedColor), (IMP)SDModuleSelectedColor, "@@:");
    objc_registerClassPair(cls);
    SDLog("module class registered");
}
