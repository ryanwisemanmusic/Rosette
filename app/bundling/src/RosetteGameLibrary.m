#import "RosetteGameLibrary.h"
#import <sqlite3.h>

@interface RosetteGameLibrary ()
@property(nonatomic, readwrite) NSString *dataRoot;
@property(nonatomic, readwrite) BOOL newlyCreated;
@property(nonatomic) sqlite3 *database;
@end

@implementation RosetteGameLibrary
- (BOOL)execute:(const char *)sql error:(NSError **)error {
    char *message = NULL;
    int rc = sqlite3_exec(self.database, sql, NULL, NULL, &message);
    if (rc == SQLITE_OK) return YES;
    if (error) *error = [NSError errorWithDomain:@"RosetteLibrary" code:rc
        userInfo:@{NSLocalizedDescriptionKey: message ? @(message) : @"Database error"}];
    sqlite3_free(message);
    return NO;
}

- (instancetype)initWithDataRoot:(NSString *)root error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _dataRoot = [root copy];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    NSString *path = [root stringByAppendingPathComponent:@"Library.sqlite3"];
    _newlyCreated = ![fm fileExistsAtPath:path];
    int rc = sqlite3_open_v2(path.fileSystemRepresentation, &_database,
                            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL);
    if (rc != SQLITE_OK) {
        if (error) *error = [NSError errorWithDomain:@"RosetteLibrary" code:rc
            userInfo:@{NSLocalizedDescriptionKey: @"Could not open the library database"}];
        return nil;
    }
    sqlite3_busy_timeout(_database, 3000);
    if (![self execute:"PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;"
          "CREATE TABLE IF NOT EXISTS titles (path TEXT PRIMARY KEY, name TEXT NOT NULL, added INTEGER NOT NULL DEFAULT (unixepoch()));"
          "CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);"
                 error:error]) return nil;
    return self;
}

- (void)dealloc { if (_database) sqlite3_close(_database); }

- (BOOL)update:(const char *)sql values:(NSArray<NSString *> *)values error:(NSError **)error {
    sqlite3_stmt *statement = NULL;
    int rc = sqlite3_prepare_v2(self.database, sql, -1, &statement, NULL);
    if (rc == SQLITE_OK) {
        for (NSUInteger i = 0; i < values.count && rc == SQLITE_OK; ++i)
            rc = sqlite3_bind_text(statement, (int)i + 1, values[i].UTF8String, -1, SQLITE_TRANSIENT);
        if (rc == SQLITE_OK) rc = sqlite3_step(statement);
    }
    if (rc != SQLITE_DONE && error) *error = [NSError errorWithDomain:@"RosetteLibrary" code:rc
        userInfo:@{NSLocalizedDescriptionKey: @(sqlite3_errmsg(self.database))}];
    if (statement) sqlite3_finalize(statement);
    return rc == SQLITE_DONE;
}

- (NSArray<NSDictionary<NSString *, NSString *> *> *)titles {
    NSMutableArray *rows = [NSMutableArray array];
    sqlite3_stmt *statement = NULL;
    if (sqlite3_prepare_v2(self.database, "SELECT path,name FROM titles ORDER BY name COLLATE NOCASE,path", -1, &statement, NULL) == SQLITE_OK) {
        while (sqlite3_step(statement) == SQLITE_ROW) {
            const unsigned char *path = sqlite3_column_text(statement, 0);
            const unsigned char *name = sqlite3_column_text(statement, 1);
            if (path && name) [rows addObject:@{@"path": @((const char *)path), @"name": @((const char *)name)}];
        }
    }
    if (statement) sqlite3_finalize(statement);
    return rows;
}

- (BOOL)addPath:(NSString *)path name:(NSString *)name error:(NSError **)error {
    return [self update:"INSERT INTO titles(path,name) VALUES(?,?) ON CONFLICT(path) DO NOTHING" values:@[path, name] error:error];
}
- (BOOL)renamePath:(NSString *)path name:(NSString *)name error:(NSError **)error {
    return [self update:"UPDATE titles SET name=? WHERE path=?" values:@[name, path] error:error];
}
- (BOOL)removePath:(NSString *)path error:(NSError **)error {
    return [self update:"DELETE FROM titles WHERE path=?" values:@[path] error:error];
}
- (NSString *)setting:(NSString *)key {
    sqlite3_stmt *statement = NULL;
    NSString *value = nil;
    if (sqlite3_prepare_v2(self.database, "SELECT value FROM settings WHERE key=?", -1, &statement, NULL) == SQLITE_OK) {
        sqlite3_bind_text(statement, 1, key.UTF8String, -1, SQLITE_TRANSIENT);
        if (sqlite3_step(statement) == SQLITE_ROW) {
            const unsigned char *text = sqlite3_column_text(statement, 0);
            if (text) value = @((const char *)text);
        }
    }
    if (statement) sqlite3_finalize(statement);
    return value;
}
- (BOOL)setSetting:(NSString *)key value:(NSString *)value error:(NSError **)error {
    return [self update:"INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
                  values:@[key, value] error:error];
}
@end
