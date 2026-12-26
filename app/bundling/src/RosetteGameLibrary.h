#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface RosetteGameLibrary : NSObject
@property(nonatomic, readonly) NSString *dataRoot;
@property(nonatomic, readonly) BOOL newlyCreated;
- (nullable instancetype)initWithDataRoot:(NSString *)root error:(NSError **)error;
- (NSArray<NSDictionary<NSString *, NSString *> *> *)titles;
- (BOOL)addPath:(NSString *)path name:(NSString *)name error:(NSError **)error;
- (BOOL)renamePath:(NSString *)path name:(NSString *)name error:(NSError **)error;
- (BOOL)removePath:(NSString *)path error:(NSError **)error;
- (nullable NSString *)setting:(NSString *)key;
- (BOOL)setSetting:(NSString *)key value:(NSString *)value error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
