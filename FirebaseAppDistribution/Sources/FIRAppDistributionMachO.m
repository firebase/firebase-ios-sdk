/*
 * Copyright 2019 Google
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#import "FirebaseAppDistribution/Sources/FIRAppDistributionMachO.h"
#import <CommonCrypto/CommonHMAC.h>
#include <mach-o/arch.h>
#import <mach-o/fat.h>
#import <mach-o/loader.h>
#import "FirebaseAppDistribution/Sources/FIRAppDistributionMachOSlice.h"

@interface FIRAppDistributionMachO ()
@property(nonatomic, copy) NSFileHandle* file;
@property(nonatomic, strong) NSMutableArray* slices;
@end

@implementation FIRAppDistributionMachO

- (instancetype)initWithPath:(NSString*)path {
  self = [super init];

  if (self) {
    _file = [NSFileHandle fileHandleForReadingAtPath:path];
    _slices = [NSMutableArray new];
    [self extractSlices];
  }
  return self;
}

// Reads exactly |length| bytes from the file into |buffer|. Returns NO, leaving |buffer| untouched,
// when the file has fewer bytes left than that.
- (BOOL)readBytes:(void*)buffer length:(NSUInteger)length {
  NSData* data = [self.file readDataOfLength:length];

  if (data.length != length) {
    return NO;
  }

  [data getBytes:buffer length:length];

  return YES;
}

- (void)extractSlices {
  struct fat_header fheader;

  if (![self readBytes:&fheader length:sizeof(fheader)]) {
    return;
  }

  uint32_t magicValue = CFSwapInt32BigToHost(fheader.magic);

  // Check to see if the file is a FAT binary (has multiple architectures)
  if (magicValue == FAT_MAGIC) {
    uint32_t archCount = CFSwapInt32BigToHost(fheader.nfat_arch);
    NSMutableArray* archOffsets = [NSMutableArray array];

    // Gather the offsets for each architecture, stopping when the file runs out of entries
    for (uint32_t i = 0; i < archCount; i++) {
      struct fat_arch arch;

      if (![self readBytes:&arch length:sizeof(arch)]) {
        break;
      }

      [archOffsets addObject:@(CFSwapInt32BigToHost(arch.offset))];
    }

    // Iterate the slices based on the offsets we extracted above
    for (NSNumber* archOffset in archOffsets) {
      NSUInteger offset = archOffset.unsignedIntegerValue;
      FIRAppDistributionMachOSlice* slice = [self extractSliceAtOffset:offset];

      if (slice) [_slices addObject:slice];
    }
  } else {
    // If the binary is not FAT, we're dealing with a single architecture
    FIRAppDistributionMachOSlice* slice = [self extractSliceAtOffset:0];

    if (slice) [_slices addObject:slice];
  }
}

- (FIRAppDistributionMachOSlice*)extractSliceAtOffset:(NSUInteger)offset {
  [self.file seekToFileOffset:offset];

  struct mach_header header;

  if (![self readBytes:&header length:sizeof(header)]) {
    return nil;
  }

  uint32_t magicValue = CFSwapInt32BigToHost(header.magic);

  // If we didn't read a valid magic value, something is wrong
  // Bail out immediately to prevent reading random data
  if (magicValue != MH_CIGAM_64 && magicValue != MH_CIGAM) {
    return nil;
  }

  // If the binary is 64-bit, read the reserved bit and discard it
  if (magicValue == MH_CIGAM_64) {
    uint32_t reserved;

    if (![self readBytes:&reserved length:sizeof(reserved)]) {
      return nil;
    }
  }

  for (uint32_t i = 0; i < header.ncmds; i++) {
    struct load_command lc;

    if (![self readBytes:&lc length:sizeof(lc)]) {
      return nil;
    }

    // cmdsize covers the load command header itself, so a smaller value would send the seek
    // below backwards instead of forwards
    if (lc.cmdsize < sizeof(lc)) {
      return nil;
    }

    if (lc.cmd != LC_UUID) {
      // Move to the next load command
      [self.file seekToFileOffset:[self.file offsetInFile] + lc.cmdsize - sizeof(lc)];
      continue;
    }

    // Re-read the load command, but this time as a UUID command
    // so we can easily fetch the UUID
    [self.file seekToFileOffset:[self.file offsetInFile] - sizeof(lc)];
    struct uuid_command uc;

    if (![self readBytes:&uc length:sizeof(uc)]) {
      return nil;
    }

    const NXArchInfo* arch = NXGetArchInfoFromCpuType(header.cputype, header.cpusubtype);

    // NXGetArchInfoFromCpuType returns NULL for a cputype it doesn't recognize, and the slice
    // dereferences it to report its architecture name
    if (!arch) {
      return nil;
    }

    NSUUID* uuid = [[NSUUID alloc] initWithUUIDBytes:uc.uuid];

    return [[FIRAppDistributionMachOSlice alloc] initWithArch:arch uuid:uuid];
  }

  // If we got here, something is wrong. We iterated the load commands
  // and didn't find a UUID load command. This means the binary is corrupt.
  return nil;
}

- (NSString*)codeHash {
  NSMutableString* prehashedString = [NSMutableString new];

  NSArray* sortedSlices =
      [_slices sortedArrayUsingComparator:^NSComparisonResult(id obj1, id obj2) {
        return [[obj1 architectureName] compare:[obj2 architectureName]];
      }];

  for (FIRAppDistributionMachOSlice* slice in sortedSlices) {
    [prehashedString appendString:[slice uuidString]];
  }

  return [self sha1:prehashedString];
}

- (NSString*)sha1:(NSString*)prehashedString {
  NSData* data = [prehashedString dataUsingEncoding:NSUTF8StringEncoding];
  uint8_t digest[CC_SHA1_DIGEST_LENGTH];
  CC_SHA1(data.bytes, (int)data.length, digest);
  NSMutableString* hashedString = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
  for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hashedString appendFormat:@"%02x", digest[i]];

  return hashedString;
}
@end
