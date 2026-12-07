#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import <objc/message.h>
#import <objc/runtime.h>
#import <sqlite3.h>

// ─────────────────────────────────────────────────────────────────────────────
// Shortcut Dock CC 1.0.0
//
// Why this version exists
// ----------------------
// The first version called -presentViewController: on SpringBoard's root from
// inside Control Center. On iOS 16/17 that silently does nothing in many
// builds: Control Center is itself a presented cover sheet, and presenting over
// a cover sheet from a bundle that is not a first-party module is refused.
// No error, no crash — the tap just dies.
//
// This version stops asking. The panel is raised in its own high-level window,
// so nothing in Control Center can refuse it, hide it, or dismiss it.
// If the process has no window scene at all, it falls back to a plain
// addSubview on the controller that owns the tile.
//
// The tile is also clickable through two independent paths:
//   • the CCUIToggleModule tap callback (-setSelected:), and
//   • a real UIButton inside our own content view controller.
// Either one opens the panel, so a change in CCSupport internals cannot make
// the module inert again.
// ─────────────────────────────────────────────────────────────────────────────

#define SDLog(fmt, ...) NSLog(@"[ShortcutDockCC] " fmt, ##__VA_ARGS__)

static CGFloat const kSDExpandedHeight = 360.0;
static CGFloat const kSDExpandedMinWidth = 200.0;

@class SDTileController;

static void SDPresentShortcutPanel(UIViewController *from, id context);
static void SDRunShortcut(NSString *name, id context);

static __weak id SDModuleContext = nil;

#pragma mark - Shortcut store

static NSTimeInterval const kSDStoreTTL = 60.0;

static NSArray<NSString *> *SDDatabaseCandidates(void) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithArray:@[
        @"/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/private/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/var/jb/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
    ]];

    NSFileManager *fileManager = NSFileManager.defaultManager;
    if (![fileManager fileExistsAtPath:candidates.firstObject]) {
        NSString *groupRoot = @"/var/mobile/Containers/Shared/AppGroup";
        NSArray<NSString *> *groups =
            [fileManager contentsOfDirectoryAtPath:groupRoot error:NULL];
        for (NSString *group in groups) {
            NSString *path = [[groupRoot stringByAppendingPathComponent:group]
                stringByAppendingPathComponent:
                    @"Library/Shortcuts/Shortcuts.sqlite"];
            if ([fileManager fileExistsAtPath:path]) {
                [candidates addObject:path];
            }
        }
    }
    return candidates;
}

static NSArray<NSString *> *SDStringsFromQuery(sqlite3 *db, NSString *sql) {
    NSMutableArray<NSString *> *rows = [NSMutableArray array];
    sqlite3_stmt *statement = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) !=
        SQLITE_OK) {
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
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) !=
        SQLITE_OK) {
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
        db = NULL;
    }
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db,
                        SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK) {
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
        SDLog(@"cannot open %@", path);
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
    return [names.array
        sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

static NSArray<NSString *> *SDShortcutNames(BOOL forceReload) {
    static NSArray<NSString *> *cache = nil;
    static NSDate *stamp = nil;

    if (!forceReload && cache != nil &&
        [stamp timeIntervalSinceNow] > -kSDStoreTTL) {
        return cache;
    }

    NSArray<NSString *> *result = @[];
    for (NSString *path in SDDatabaseCandidates()) {
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            continue;
        }
        NSArray<NSString *> *names = SDReadNamesFromDatabase(path);
        if (names.count > 0) {
            SDLog(@"%lu shortcuts from %@", (unsigned long)names.count, path);
            result = names;
            break;
        }
    }
    cache = result;
    stamp = [NSDate date];
    return result;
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

#pragma mark - Grid cell

static CGFloat const kSDCellHeight = 100.0;
static CGFloat const kSDBubble = 56.0;

@interface SDTileCell : UICollectionViewCell
- (void)bindName:(NSString *)name;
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

- (void)bindName:(NSString *)name {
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

#pragma mark - Panel content controller

@interface SDTileController
    : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, copy) void (^onRun)(NSString *name);
- (void)applyExpanded:(BOOL)expanded;
- (void)reloadNow;
@end

@implementation SDTileController {
    BOOL _expanded;

    UIImageView *_glyphView;

    UIView *_panel;
    UIVisualEffectView *_blur;
    UILabel *_titleLabel;
    UIButton *_reloadButton;
    UICollectionView *_grid;
    UICollectionViewFlowLayout *_layout;
    UIView *_emptyBox;
    UILabel *_emptyLabel;
    UIActivityIndicatorView *_spinner;

    NSArray<NSString *> *_names;
    BOOL _loading;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _names = @[];
    }
    return self;
}

#pragma mark Build

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    UIImage *glyph = [UIImage imageNamed:@"Icon"
                                inBundle:[NSBundle bundleForClass:[self class]]
           compatibleWithTraitCollection:nil];
    if (glyph == nil) {
        glyph = [UIImage systemImageNamed:@"bolt.fill"];
    }
    _glyphView = [[UIImageView alloc]
        initWithImage:[glyph imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    _glyphView.contentMode = UIViewContentModeScaleAspectFit;
    _glyphView.tintColor = UIColor.labelColor;
    [self.view addSubview:_glyphView];

    _panel = [[UIView alloc] initWithFrame:CGRectZero];
    _panel.clipsToBounds = YES;
    _panel.layer.cornerRadius = 22.0;
    _panel.layer.cornerCurve = kCACornerCurveContinuous;
    _panel.hidden = YES;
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
    SDLog(@"panel controller ready");
}

- (void)applyExpanded:(BOOL)expanded {
    if (_expanded == expanded) {
        return;
    }
    _expanded = expanded;
    _glyphView.hidden = expanded;
    _panel.hidden = !expanded;
    if (expanded && _names.count == 0 && !_loading) {
        [self loadForceReload:NO];
    }
    [self.view setNeedsLayout];
}

- (void)reloadNow {
    [self reloadTapped];
}

#pragma mark Layout

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    BOOL wide = CGRectGetWidth(self.view.bounds) > kSDExpandedMinWidth;
    if (wide != _expanded) {
        [self applyExpanded:wide];
    }
    [self layoutChrome];
}

- (void)layoutChrome {
    CGRect bounds = self.view.bounds;

    if (!_expanded) {
        CGFloat side = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds)) * 0.56;
        _glyphView.frame = CGRectMake((CGRectGetWidth(bounds) - side) * 0.5,
                                      (CGRectGetHeight(bounds) - side) * 0.5,
                                      side, side);
        return;
    }

    _panel.frame = bounds;
    _blur.frame = _panel.bounds;

    CGFloat pad = 18.0;
    _titleLabel.frame = CGRectMake(pad, 14.0,
                                   CGRectGetWidth(bounds) - pad * 2.0 - 40.0, 36.0);
    _reloadButton.frame = CGRectMake(CGRectGetWidth(bounds) - pad - 30.0,
                                     17.0, 30.0, 30.0);

    CGFloat gridTop = 60.0;
    CGRect gridFrame = CGRectMake(pad, gridTop,
                                  CGRectGetWidth(bounds) - pad * 2.0,
                                  MAX(0.0, CGRectGetHeight(bounds) - gridTop - 12.0));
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
                                   CGRectGetWidth(_emptyBox.bounds) - 24.0, 64.0);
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
        _emptyLabel.text = @"没读到快捷指令。\n先去「快捷指令」里建一个，再点右上角刷新。";
    } else {
        _emptyBox.hidden = YES;
        _grid.hidden = NO;
        [_grid reloadData];
    }
    [self.view setNeedsLayout];
}

#pragma mark Actions

- (void)reloadTapped {
    _grid.hidden = YES;
    _emptyBox.hidden = NO;
    _emptyLabel.text = @"正在读取快捷指令…";
    [_spinner startAnimating];
    _loading = NO;
    [self loadForceReload:YES];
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
    [tile bindName:_names[(NSUInteger)indexPath.item]];
    return tile;
}

- (void)collectionView:(UICollectionView *)collectionView
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];
    if ((NSUInteger)indexPath.item >= _names.count) {
        return;
    }
    if (self.onRun) {
        self.onRun(_names[(NSUInteger)indexPath.item]);
    }
}

@end

#pragma mark - Overlay host

// Shown by being added as a child of whatever controller owns the Control
// Center window. No presentation, no transition, no window scene.
static __weak UIViewController *SDCurrentPanelHost = nil;
static UIWindow *SDOverlayWindow = nil;

@interface SDPanelHost : UIViewController
@property (nonatomic, assign) BOOL asWindowRoot;
- (void)closePanel;
@end

@implementation SDPanelHost

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
}

- (void)closePanel {
    SDLog(@"panel closed");
    SDCurrentPanelHost = nil;

    if (self.asWindowRoot) {
        UIWindow *window = SDOverlayWindow;
        SDOverlayWindow = nil;
        window.hidden = YES;
        window.rootViewController = nil;
        return;
    }

    [self willMoveToParentViewController:nil];
    [self.view removeFromSuperview];
    [self removeFromParentViewController];
}

@end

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
        SDLog(@"opened via LSApplicationWorkspace");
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
    SDLog(@"run: %@", name);

    SEL opener = NSSelectorFromString(@"openURL:completionHandler:");
    if (context != nil && [context respondsToSelector:opener]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(context, opener, url, ^(BOOL ok) {
          SDLog(@"context open ok=%d", ok);
        });
        return;
    }

    UIApplication *app = UIApplication.sharedApplication;
    SEL appOpener = NSSelectorFromString(@"openURL:options:completionHandler:");
    if ([app respondsToSelector:appOpener]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
            app, appOpener, url, @{}, ^(BOOL ok) {
              SDLog(@"app open ok=%d", ok);
              if (!ok) {
                  SDOpenURLThroughWorkspace(url);
              }
            });
        return;
    }

    SDOpenURLThroughWorkspace(url);
}

#pragma mark - Presenting the panel

static void SDPresentShortcutPanel(UIViewController *from, id context) {
    if (SDCurrentPanelHost != nil) {
        SDLog(@"panel already on screen");
        return;
    }

    UIView *anchor = from.view;
    UIWindow *window = anchor.window;
    if (window == nil) {
        window = UIApplication.sharedApplication.keyWindow;
    }
    for (UIWindow *candidate in UIApplication.sharedApplication.windows) {
        if (candidate.isKeyWindow) {
            window = candidate;
            break;
        }
    }

    UIViewController *root = window.rootViewController;
    if (root == nil) {
        root = from;
    }
    if (root == nil) {
        SDLog(@"no host controller, giving up");
        return;
    }

    SDPanelHost *host = [[SDPanelHost alloc] init];
    SDCurrentPanelHost = host;

    // ── build the content ───────────────────────────────────────────────────
    [host loadViewIfNeeded];
    CGRect windowBounds = window.bounds;
    if (CGRectGetWidth(windowBounds) < 1.0) {
        windowBounds = UIScreen.mainScreen.bounds;
    }
    host.view.frame = windowBounds;
    host.view.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIView *dim = [[UIView alloc] initWithFrame:host.view.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    dim.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UITapGestureRecognizer *dimTap =
        [[UITapGestureRecognizer alloc] initWithTarget:host
                                                action:@selector(closePanel)];
    [dim addGestureRecognizer:dimTap];
    [host.view addSubview:dim];

    CGFloat width = MIN(CGRectGetWidth(host.view.bounds) - 32.0, 360.0);
    CGFloat height = MIN(CGRectGetHeight(host.view.bounds) - 150.0, 470.0);
    if (height < 260.0) {
        height = MAX(220.0, CGRectGetHeight(host.view.bounds) - 30.0);
    }
    CGRect cardRect =
        CGRectMake((CGRectGetWidth(host.view.bounds) - width) * 0.5,
                   (CGRectGetHeight(host.view.bounds) - height) * 0.5, width, height);

    SDTileController *panel = [[SDTileController alloc] init];
    __weak SDPanelHost *weakHost = host;
    panel.onRun = ^(NSString *name) {
      SDLog(@"chosen: %@", name);
      [weakHost closePanel];
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                   (int64_t)(0.20 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), ^{
                       SDRunShortcut(name, context);
                     });
    };
    [host addChildViewController:panel];
    panel.view.frame = cardRect;
    panel.view.autoresizingMask =
        UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin |
        UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    [host.view addSubview:panel.view];
    [panel didMoveToParentViewController:host];
    [panel.view layoutIfNeeded];
    [panel applyExpanded:YES];
    [panel.view layoutIfNeeded];

    // Explicit close button, so closing never depends on the backdrop.
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
           forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    close.frame = CGRectMake(CGRectGetMaxX(cardRect) - 34.0,
                             CGRectGetMinY(cardRect) - 38.0, 32.0, 32.0);
    close.autoresizingMask =
        UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    [close addTarget:host
              action:@selector(closePanel)
    forControlEvents:UIControlEventTouchUpInside];
    [host.view addSubview:close];

    // ── attach: private window, pinned above Control Center ─────────────────
    // A new UIWindow at a very high level is the one surface neither Control
    // Center nor SpringBoard can put behind anything. It also survives Control
    // Center collapsing, which a child view controller would not.
    UIWindow *overlay = nil;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = window.windowScene;
        if (scene == nil) {
            for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
                if ([candidate isKindOfClass:[UIWindowScene class]] &&
                    candidate.activationState == UISceneActivationStateForegroundActive) {
                    scene = (UIWindowScene *)candidate;
                    break;
                }
            }
        }
        if (scene != nil) {
            overlay = [[UIWindow alloc] initWithWindowScene:scene];
        }
    }

    BOOL attached = NO;
    if (overlay != nil) {
        overlay.frame = windowBounds;
        overlay.windowLevel = 100000.0;
        overlay.backgroundColor = UIColor.clearColor;
        host.asWindowRoot = YES;
        overlay.rootViewController = host;
        overlay.hidden = NO;
        SDOverlayWindow = overlay;
        attached = YES;
        SDLog(@"panel in private window level=%.0f scene=%@",
              (double)overlay.windowLevel,
              NSStringFromClass(overlay.windowScene.class));
    }

    if (!attached) {
        // No window scene available (very old host): fall back to a child of
        // the controller that owns the tile. Still a plain addSubview.
        [root addChildViewController:host];
        [root.view addSubview:host.view];
        [host didMoveToParentViewController:root];
        SDLog(@"panel attached inside %@ (%@)",
              NSStringFromClass(root.class), NSStringFromClass(window.class));
    }

    // ── animate ─────────────────────────────────────────────────────────────
    host.view.alpha = 0.0;
    panel.view.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
                       host.view.alpha = 1.0;
                       panel.view.transform = CGAffineTransformIdentity;
                     }
                     completion:nil];
}

#pragma mark - Settings page (built at runtime)

// Resolved entirely through the ObjC runtime: PSListController only exists in
// Preferences, and linking it would make this bundle fail to load in
// SpringBoard (where the module actually lives).

static void SDOpenURL(NSURL *url) {
    if (url == nil) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      UIApplication *app = UIApplication.sharedApplication;
      if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
          [app openURL:url options:@{} completionHandler:nil];
      }
    });
}

static id SDGroupSpecifier(NSString *name, NSString *footer) {
    Class specifierClass = NSClassFromString(@"PSSpecifier");
    if (specifierClass == Nil) {
        return nil;
    }
    id spec = ((id(*)(id, SEL, id))objc_msgSend)(
        specifierClass, @selector(groupSpecifierWithName:), name);
    if (spec != nil && footer != nil) {
        ((void(*)(id, SEL, id, id))objc_msgSend)(
            spec, @selector(setProperty:forKey:), footer, @"footerText");
    }
    return spec;
}

static id SDButtonSpecifier(NSString *name, id target, SEL action) {
    Class specifierClass = NSClassFromString(@"PSSpecifier");
    if (specifierClass == Nil) {
        return nil;
    }
    id spec = ((id(*)(id, SEL, id, id, SEL, SEL, Class, long, Class))objc_msgSend)(
        specifierClass,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        name, target, (SEL)0, (SEL)0, (Class)0, 13L /* PSButtonCell */, (Class)0);
    if (spec != nil) {
        ((void(*)(id, SEL, SEL))objc_msgSend)(
            spec, @selector(setButtonAction:), action);
    }
    return spec;
}

static NSArray *SDBuildSpecifiers(id target) {
    NSMutableArray *specs = [NSMutableArray array];
    NSArray<NSString *> *names = SDShortcutNames(NO);

    id intro = SDGroupSpecifier(
        @"怎么用",
        @"在控制中心点磁贴，面板会直接盖在控制中心上并列出全部快捷指令，点任意一个即可运行。");
    if (intro != nil) {
        [specs addObject:intro];
    }

    NSString *status =
        names.count > 0
            ? [NSString stringWithFormat:@"已读到 %lu 个快捷指令。",
                                         (unsigned long)names.count]
            : @"还没读到快捷指令。先打开「快捷指令」创建一个，再点下面的按钮重读。";
    id statusSpec = SDGroupSpecifier(@"状态", status);
    if (statusSpec != nil) {
        [specs addObject:statusSpec];
    }

    id preview = SDButtonSpecifier(@"预览面板效果", target, @selector(sdPreview:));
    if (preview != nil) {
        [specs addObject:preview];
    }

    id reload = SDButtonSpecifier(@"重新读取快捷指令", target, @selector(sdReload:));
    if (reload != nil) {
        [specs addObject:reload];
    }

    id open = SDButtonSpecifier(@"打开「快捷指令」App", target,
                                @selector(sdOpenShortcuts:));
    if (open != nil) {
        [specs addObject:open];
    }

    return specs;
}

static void SDPreviewIMP(id self, SEL _cmd, id sender) {
    UIViewController *host = [[UIViewController alloc] init];
    host.modalPresentationStyle = UIModalPresentationOverFullScreen;
    host.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];

    __weak UIViewController *weakHost = host;
    SDTileController *panel = [[SDTileController alloc] init];
    panel.onRun = ^(NSString *name) {
      NSURLComponents *components =
          [NSURLComponents componentsWithString:@"shortcuts://run-shortcut"];
      components.queryItems =
          @[ [NSURLQueryItem queryItemWithName:@"name" value:name] ];
      SDOpenURL(components.URL);
      [weakHost dismissViewControllerAnimated:YES completion:nil];
    };

    [host addChildViewController:panel];
    CGFloat width = MIN(CGRectGetWidth(host.view.bounds) - 28.0, 380.0);
    panel.view.frame = CGRectMake(0, 0, width, kSDExpandedHeight);
    panel.view.center = CGPointMake(CGRectGetMidX(host.view.bounds),
                                    CGRectGetMidY(host.view.bounds));
    panel.view.autoresizingMask =
        UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin |
        UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    [host.view addSubview:panel.view];
    [panel didMoveToParentViewController:host];
    [panel.view layoutIfNeeded];

    [self presentViewController:host animated:YES completion:nil];
}

static NSArray *SDSpecifiersIMP(id self, SEL _cmd) {
    return SDBuildSpecifiers(self);
}

static void SDReloadIMP(id self, SEL _cmd, id sender) {
    SDShortcutNames(YES);
    if ([self respondsToSelector:@selector(reloadSpecifiers)]) {
        ((void(*)(id, SEL))objc_msgSend)(self, @selector(reloadSpecifiers));
    }
}

static void SDOpenShortcutsIMP(id self, SEL _cmd, id sender) {
    SDOpenURL([NSURL URLWithString:@"shortcuts://"]);
}

static void SDViewDidLoadIMP(id self, SEL _cmd) {
    struct objc_super superInfo;
    superInfo.receiver = self;
    superInfo.super_class = class_getSuperclass(object_getClass(self));
    ((void(*)(struct objc_super *, SEL))objc_msgSendSuper)(&superInfo, _cmd);
    ((void(*)(id, SEL, id))objc_msgSend)(self, @selector(setTitle:),
                                        @"快捷指令面板");
    SDLog(@"settings page loaded");
}

static Class SDRootListControllerClass(void) {
    static Class cls = Nil;
    static BOOL attempted = NO;
    if (attempted) {
        return cls;
    }
    attempted = YES;

    Class base = NSClassFromString(@"PSListController");
    if (base == Nil) {
        return Nil;
    }

    cls = objc_allocateClassPair(base, "SDRootListController", 0);
    if (cls == Nil) {
        cls = NSClassFromString(@"SDRootListController");
        return cls;
    }
    class_addMethod(cls, @selector(specifiers), (IMP)SDSpecifiersIMP, "@@:");
    class_addMethod(cls, @selector(sdPreview:), (IMP)SDPreviewIMP, "v@:@");
    class_addMethod(cls, @selector(sdReload:), (IMP)SDReloadIMP, "v@:@");
    class_addMethod(cls, @selector(sdOpenShortcuts:), (IMP)SDOpenShortcutsIMP, "v@:@");
    class_addMethod(cls, @selector(viewDidLoad), (IMP)SDViewDidLoadIMP, "v@:");
    objc_registerClassPair(cls);
    SDLog(@"settings controller registered");
    return cls;
}

#pragma mark - Tile content (path 2: a real button)

// Drawn inside the module's own content view controller. A UIControl is the
// only thing Control Center cannot swallow, so this path works even if the
// toggle callback never fires.

static void SDTileStubIMP(id self, SEL _cmd) {
}
static void SDTileStubArgIMP(id self, SEL _cmd, id arg) {
}
static void SDTileStubBoolIMP(id self, SEL _cmd, BOOL arg) {
}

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

    UIImage *glyph = [UIImage systemImageNamed:@"bolt.fill"];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *config =
            [UIImageSymbolConfiguration configurationWithPointSize:27.0
                                                            weight:UIImageSymbolWeightSemibold];
        glyph = [UIImage systemImageNamed:@"bolt.fill" withConfiguration:config];
    }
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

    SDLog(@"tile controller ready");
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
    SDLog(@"tile button tapped (%.0fx%.0f)",
          CGRectGetWidth(self.view.bounds), CGRectGetHeight(self.view.bounds));
    SDPresentShortcutPanel(self, SDModuleContext);
}

// Any selector Control Center might send to a toggle content view is answered
// with a no-op instead of an unrecognized-selector crash.
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    NSString *name = NSStringFromSelector(sel);
    if ([name hasPrefix:@"setSelected"] || [name hasSuffix:@"Selected:"] ||
        [name containsString:@"Transition"] || [name hasPrefix:@"setGlyph"] ||
        [name hasPrefix:@"setContent"] || [name hasPrefix:@"setEnabled"] ||
        [name hasPrefix:@"setHighlighted"]) {
        class_addMethod(self, sel, (IMP)SDTileStubArgIMP, "v@:@");
        return YES;
    }
    if ([name hasPrefix:@"set"] && [name hasSuffix:@":"]) {
        class_addMethod(self, sel, (IMP)SDTileStubBoolIMP, "v@:B");
        return YES;
    }
    if ([name hasPrefix:@"is"] || [name hasSuffix:@"Expanded"]) {
        class_addMethod(self, sel, (IMP)SDTileStubIMP, "v@:");
        return YES;
    }
    return [super resolveInstanceMethod:sel];
}

@end

#pragma mark - Module

// Kept as a CCUIToggleModule subclass on purpose: that is the class shape this
// device already loads and displays as a tile, so the tile cannot disappear.
@interface CCUIToggleModule : NSObject
- (void)refreshState;
- (UIViewController *)contentViewController;
@end

@interface ShortcutDockCC : CCUIToggleModule
@end

@implementation ShortcutDockCC {
    SDTileButtonController *_tileController;
}

// Path 1: Control Center tells us the tile was tapped.
- (BOOL)isSelected {
    return NO;
}

- (void)setSelected:(BOOL)selected {
    SDLog(@"toggle callback (selected=%d)", selected);
    SDPresentShortcutPanel([self contentViewController], SDModuleContext);
    [self refreshState];
}

// Path 2: our own button lives in this controller.
- (UIViewController *)contentViewController {
    if (_tileController == nil) {
        _tileController = [[SDTileButtonController alloc] init];
        SDLog(@"content view controller created");
    }
    return _tileController;
}

- (void)setContentModuleContext:(id)context {
    SDModuleContext = context;
    SDLog(@"module context: %@", NSStringFromClass([context class]));
}

- (UIImage *)iconGlyph {
    UIImage *glyph = [UIImage imageNamed:@"Icon"
                                inBundle:[NSBundle bundleForClass:self.class]
           compatibleWithTraitCollection:nil];
    if (glyph == nil) {
        glyph = [UIImage systemImageNamed:@"bolt.fill"];
    }
    return [glyph imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (UIColor *)selectedColor {
    return [UIColor colorWithRed:1.0 green:0.45 blue:0.35 alpha:1.0];
}

+ (void)load {
    SDLog(@"bundle loaded");
    SDRootListControllerClass();
}

@end
