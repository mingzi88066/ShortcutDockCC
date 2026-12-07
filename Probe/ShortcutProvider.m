#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <os/log.h>
#import <sqlite3.h>
#import <notify.h>
#import <objc/message.h>

// A CCSupport module provider: every shortcut the user ticked in the settings
// page becomes its own Control Center tile. CCSupport asks this bundle for the
// module list (numberOfProvidedModules / identifierForModuleAtIndex:) and for
// one module instance per identifier, so the number of tiles is whatever the
// selection holds — no fixed registry.
//
// This bundle is loaded by CCSupport in SpringBoard (the process that can read
// the Shortcuts database) and in Settings (which cannot, and only gets the
// names from the preferences domain this writes).

#define SD_DOMAIN "com.shortcutdock.cc"
#define SD_SELECT_PREFIX "Select:"
#define SD_KNOWN_KEY "KnownShortcuts"
#define SD_KNOWN_KEY_NS @"KnownShortcuts"
#define SD_CHANGED_NOTIFICATION "com.shortcutdock.cc/changed"
#define SD_RELOAD_NOTIFICATION "com.opa334.ccsupport/ReloadProviders"

#ifndef APELIN_BUILD_ID
#define APELIN_BUILD_ID "dev"
#endif

static os_log_t SPLogger(void) {
    static os_log_t logger;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ logger = os_log_create(SD_DOMAIN, "Provider"); });
    return logger;
}
#define SPLog(fmt, ...) os_log_with_type(SPLogger(), OS_LOG_TYPE_DEFAULT, fmt, ##__VA_ARGS__)

@protocol CCSModuleProvider <NSObject>
- (NSUInteger)numberOfProvidedModules;
- (NSString *)identifierForModuleAtIndex:(NSUInteger)index;
- (id)moduleInstanceForModuleIdentifier:(NSString *)identifier;
- (NSString *)displayNameForModuleIdentifier:(NSString *)identifier;
@optional
- (BOOL)providesListControllerForModuleIdentifier:(NSString *)identifier;
- (UIImage *)settingsIconForModuleIdentifier:(NSString *)identifier;
@end

@interface CCUIContentModuleContext : NSObject
- (void)openURL:(NSURL *)url completionHandler:(void (^)(BOOL success))handler;
@end

#pragma mark - Preferences

static NSDictionary *SPAllPreferences(void) {
    CFPropertyListRef values = CFPreferencesCopyMultiple(NULL, CFSTR(SD_DOMAIN),
                                                         kCFPreferencesCurrentUser,
                                                         kCFPreferencesAnyHost);
    NSDictionary *dictionary = values ? (__bridge_transfer NSDictionary *)values : @{};
    return dictionary;
}

#pragma mark - Shortcuts database

static NSArray<NSString *> *SPQueryStrings(sqlite3 *db, NSString *sql) {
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

static NSArray<NSString *> *SPColumns(sqlite3 *db, NSString *table) {
    return SPQueryStrings(db, [NSString stringWithFormat:@"PRAGMA table_info('%@')", table]);
}

// Every shortcut name the Shortcuts database holds, or an empty array with a
// log line saying why. Called in SpringBoard only in practice.
static NSArray<NSString *> *SPReadDatabase(void) {
    NSArray<NSString *> *paths = @[
        @"/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
        @"/private/var/mobile/Library/Shortcuts/Shortcuts.sqlite",
    ];
    for (NSString *path in paths) {
        BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:path];
        sqlite3 *db = NULL;
        int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
        if (rc != SQLITE_OK || db == NULL) {
            SPLog("db %{public}@ exists=%d open rc=%d (%{public}s)", path, (int)exists, rc,
                  db ? sqlite3_errmsg(db) : "no handle");
            if (db != NULL) {
                sqlite3_close(db);
            }
            continue;
        }

        NSArray<NSString *> *tables = SPQueryStrings(
            db, @"SELECT name FROM sqlite_master WHERE type = 'table'");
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
            NSArray<NSString *> *columns = SPColumns(db, table);
            if (![columns containsObject:@"ZNAME"]) {
                continue;
            }
            BOOL tombstone = [columns containsObject:@"ZTOMBSTONE"];
            NSString *sql = [NSString
                stringWithFormat:@"SELECT DISTINCT ZNAME FROM '%@' WHERE ZNAME IS NOT NULL "
                                 @"AND LENGTH(ZNAME) > 0%@",
                                 table, tombstone ? @" AND (ZTOMBSTONE IS NULL OR ZTOMBSTONE = 0)" : @""];
            for (NSString *raw in SPQueryStrings(db, sql)) {
                NSString *name = [raw stringByTrimmingCharactersInSet:
                                          NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (name.length > 0) {
                    [names addObject:name];
                }
            }
        }
        sqlite3_close(db);

        SPLog("db %{public}@ opened=%d tables=%lu names=%lu", path, (int)exists,
              (unsigned long)tables.count, (unsigned long)names.count);
        if (names.count > 0) {
            return [names.array sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        }
    }
    return @[];
}

static void SPWriteKnownShortcuts(NSArray<NSString *> *names) {
    if (names.count == 0) {
        return;
    }
    CFPreferencesSetAppValue(CFSTR(SD_KNOWN_KEY), (__bridge CFPropertyListRef)names,
                             CFSTR(SD_DOMAIN));
    CFPreferencesAppSynchronize(CFSTR(SD_DOMAIN));
    notify_post(SD_CHANGED_NOTIFICATION);
    SPLog("wrote %lu known shortcuts to the preferences domain", (unsigned long)names.count);
}

#pragma mark - The selection

static NSString *SPIdentifierForName(NSString *name) {
    uint32_t hash = 2166136261u;
    const char *bytes = name.UTF8String;
    for (size_t index = 0; bytes != NULL && bytes[index] != '\0'; index++) {
        hash = (hash ^ (uint8_t)bytes[index]) * 16777619u;
    }
    return [NSString stringWithFormat:@"com.shortcutdock.cc.shortcut.%08x", hash];
}

// [ (identifier, name), ... ] for every shortcut whose Select:<name> is on.
static NSArray<NSArray<NSString *> *> *SPSelection(void) {
    NSDictionary *preferences = SPAllPreferences();
    NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray array];

    NSArray<NSString *> *known = preferences[SD_KNOWN_KEY_NS];
    NSMutableOrderedSet<NSString *> *candidates = [NSMutableOrderedSet orderedSet];
    if ([known isKindOfClass:NSArray.class]) {
        [candidates addObjectsFromArray:known];
    }
    for (NSString *key in preferences) {
        if ([key hasPrefix:@SD_SELECT_PREFIX]) {
            NSString *name = [key substringFromIndex:strlen(SD_SELECT_PREFIX)];
            if (name.length > 0) {
                [candidates addObject:name];
            }
        }
    }

    for (NSString *name in candidates) {
        NSString *key = [NSString stringWithFormat:@"%s%@", SD_SELECT_PREFIX, name];
        if (![preferences[key] boolValue]) {
            continue;
        }
        NSString *identifier = SPIdentifierForName(name);
        if (identifier.length == 0) {
            continue;
        }
        [rows addObject:@[ identifier, name ]];
    }
    return rows;
}

#pragma mark - Tile

@interface SPTileModule : NSObject
@property (nonatomic, copy) NSString *shortcutName;
@property (nonatomic, strong) id moduleContext;
@end

@implementation SPTileModule

- (BOOL)isSelected {
    return NO;
}

- (void)setSelected:(BOOL)selected {
    [self runShortcut];
}

- (void)runShortcut {
    NSString *name = self.shortcutName;
    if (name.length == 0) {
        return;
    }
    NSURLComponents *components =
        [NSURLComponents componentsWithString:@"shortcuts://run-shortcut"];
    components.queryItems = @[ [NSURLQueryItem queryItemWithName:@"name" value:name] ];
    NSURL *url = components.URL;
    SPLog("running %{public}@ -> %{public}@", name, url.absoluteString);
    if (url == nil) {
        return;
    }

    id context = self.moduleContext;
    SEL contextOpener = NSSelectorFromString(@"openURL:completionHandler:");
    if (context != nil && [context respondsToSelector:contextOpener]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(context, contextOpener, url, ^(BOOL ok) {
          SPLog("context open ok=%d", (int)ok);
        });
        return;
    }

    UIApplication *app = UIApplication.sharedApplication;
    SEL appOpener = NSSelectorFromString(@"openURL:options:completionHandler:");
    if ([app respondsToSelector:appOpener]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(app, appOpener, url, @{}, ^(BOOL ok) {
          SPLog("app open ok=%d", (int)ok);
        });
    }
}

- (void)setContentModuleContext:(id)context {
    self.moduleContext = context;
}

- (UIImage *)iconGlyph {
    return [UIImage systemImageNamed:@"bolt.fill"];
}

- (UIColor *)selectedColor {
    return [UIColor colorWithRed:1.0 green:0.45 blue:0.35 alpha:1.0];
}

@end

#pragma mark - Provider

@interface ShortcutProvider : NSObject <CCSModuleProvider>
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *rows;
@end

@implementation ShortcutProvider

+ (void)load {
    SPLog("ApelinLoaded " APELIN_BUILD_ID);
    SPLog("provider loaded in %{public}@", NSProcessInfo.processInfo.processName);
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSArray<NSString *> *names = SPReadDatabase();
        SPWriteKnownShortcuts(names);
        self.rows = SPSelection();
        SPLog("provider ready: %lu tiles", (unsigned long)self.rows.count);
    }
    return self;
}

- (NSArray<NSArray<NSString *> *> *)rows {
    if (_rows == nil) {
        _rows = SPSelection();
    }
    return _rows;
}

- (NSUInteger)numberOfProvidedModules {
    return self.rows.count;
}

- (NSString *)identifierForModuleAtIndex:(NSUInteger)index {
    if (index >= self.rows.count) {
        return nil;
    }
    return self.rows[index][0];
}

- (id)moduleInstanceForModuleIdentifier:(NSString *)identifier {
    for (NSArray<NSString *> *row in self.rows) {
        if ([row[0] isEqualToString:identifier]) {
            SPTileModule *tile = [[SPTileModule alloc] init];
            tile.shortcutName = row[1];
            SPLog("tile for %{public}@", row[1]);
            return tile;
        }
    }
    return nil;
}

- (NSString *)displayNameForModuleIdentifier:(NSString *)identifier {
    for (NSArray<NSString *> *row in self.rows) {
        if ([row[0] isEqualToString:identifier]) {
            return row[1];
        }
    }
    return identifier;
}

- (BOOL)providesListControllerForModuleIdentifier:(NSString *)identifier {
    return NO;
}

- (UIImage *)settingsIconForModuleIdentifier:(NSString *)identifier {
    return [UIImage systemImageNamed:@"bolt.fill"];
}

@end
