// Optional persistent graphics archives for host-owned Metal pipelines.
// A source, translator, OS build or device change gets a separate archive.
#import <CommonCrypto/CommonDigest.h>
#include <sys/sysctl.h>
#include <unistd.h>

static NSString *RosetteMetalArchiveIdentity(id<MTLDevice> device, NSString *source) {
  if (!device || !source.length) return nil;
  NSData *bytes = [source dataUsingEncoding:NSUTF8StringEncoding];
  if (!bytes || bytes.length > UINT32_MAX) return nil;
  char os_build[256] = {0};
  size_t length = sizeof(os_build) - 1;
  if (sysctlbyname("kern.osversion", os_build, &length, NULL, 0) != 0) return nil;
  CC_SHA256_CTX hash;
  CC_SHA256_Init(&hash);
  const char version[] = "rosette-metal-graphics-archive-v1";
  CC_SHA256_Update(&hash, version, sizeof(version));
  CC_SHA256_Update(&hash, os_build, (CC_LONG)strlen(os_build));
  uint64_t device_id = device.registryID;
  CC_SHA256_Update(&hash, &device_id, sizeof(device_id));
  CC_SHA256_Update(&hash, bytes.bytes, (CC_LONG)bytes.length);
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(digest, &hash);
  NSMutableString *result = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
  for (size_t i = 0; i < sizeof(digest); ++i) [result appendFormat:@"%02x", digest[i]];
  return result;
}

static id<MTLBinaryArchive> RosetteMetalOpenArchive(id<MTLDevice> device,
    NSString *source, NSURL **path_out, BOOL *loaded) {
  *path_out = nil;
  *loaded = NO;
  const char *enabled = getenv("ROSETTE_ADVANCED_SHADER_DELIVERY");
  if (!enabled || strcmp(enabled, "1") != 0) return nil;
  NSString *identity = RosetteMetalArchiveIdentity(device, source);
  NSURL *base = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory
                                                       inDomains:NSUserDomainMask].firstObject;
  if (!identity || !base) return nil;
  NSURL *directory = [base URLByAppendingPathComponent:@"Rosette/MetalGraphics" isDirectory:YES];
  if (![[NSFileManager defaultManager] createDirectoryAtURL:directory
      withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil]) return nil;
  NSURL *path = [directory URLByAppendingPathComponent:[identity stringByAppendingString:@".metalarc"]];
  MTLBinaryArchiveDescriptor *desc = [MTLBinaryArchiveDescriptor new];
  if ([[NSFileManager defaultManager] fileExistsAtPath:path.path]) desc.url = path;
  NSError *error = nil;
  id<MTLBinaryArchive> archive = [device newBinaryArchiveWithDescriptor:desc error:&error];
  if (!archive && desc.url) {
    // A stale or incompatible archive cannot prevent ordinary compilation.
    desc.url = nil;
    archive = [device newBinaryArchiveWithDescriptor:desc error:&error];
  }
  if (archive && desc.url) *loaded = YES;
  if (archive) *path_out = path;
  return archive;
}

static BOOL RosetteMetalSaveArchive(id<MTLBinaryArchive> archive, NSURL *path) {
  if (!archive || !path) return NO;
  NSURL *temporary = [path.URLByDeletingLastPathComponent
      URLByAppendingPathComponent:[NSString stringWithFormat:@".%@.tmp", NSUUID.UUID.UUIDString]];
  NSError *error = nil;
  if (![archive serializeToURL:temporary error:&error]) return NO;
  if (rename(temporary.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
    [[NSFileManager defaultManager] removeItemAtURL:temporary error:nil];
    return NO;
  }
  return YES;
}
