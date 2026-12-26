#import <Foundation/Foundation.h>
#import "../src/RosetteGameLibrary.h"

// Exercises SQLite persistence without opening an application or running a title.
int main(void) {
    @autoreleasepool {
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSFileManager *files = NSFileManager.defaultManager;
        if (![files createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil]) return 1;
        NSString *iso = [root stringByAppendingPathComponent:@"game.iso"];
        NSData *bytes = [@"disc" dataUsingEncoding:NSUTF8StringEncoding];
        if (![bytes writeToFile:iso atomically:YES]) return 2;
        NSError *error = nil;
        @autoreleasepool {
            RosetteGameLibrary *library = [[RosetteGameLibrary alloc] initWithDataRoot:root error:&error];
            if (!library || !library.newlyCreated) return 3;
            if (![library addPath:iso name:@"First" error:&error] ||
                ![library addPath:iso name:@"Duplicate" error:&error] || library.titles.count != 1) return 4;
            if (![library renamePath:iso name:@"Sergio’s game" error:&error] ||
                ![library setSetting:@"root" value:@"/some/path" error:&error]) return 5;
        }
        @autoreleasepool {
            RosetteGameLibrary *library = [[RosetteGameLibrary alloc] initWithDataRoot:root error:&error];
            if (!library || library.newlyCreated || ![library.titles.firstObject[@"name"] isEqual:@"Sergio’s game"] ||
                ![[library setting:@"root"] isEqual:@"/some/path"]) return 6;
            if (![library removePath:iso error:&error] || library.titles.count != 0 ||
                ![[NSData dataWithContentsOfFile:iso] isEqual:bytes]) return 7;
        }
        [files removeItemAtPath:root error:nil];
        puts("Rosette library SQLite persistence checks passed");
        return 0;
    }
}
