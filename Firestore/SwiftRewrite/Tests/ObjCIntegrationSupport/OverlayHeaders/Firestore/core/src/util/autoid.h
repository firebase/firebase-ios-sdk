#pragma once
#include <string>
#import <Foundation/Foundation.h>

namespace firebase {
namespace firestore {
namespace util {

inline std::string CreateAutoId() {
  NSString *uuid = [[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""];
  return std::string([[uuid substringToIndex:20] UTF8String]);
}

}  // namespace util
}  // namespace firestore
}  // namespace firebase
