#pragma once
#include <string>
#import <Foundation/Foundation.h>

namespace firebase {
namespace firestore {
namespace util {

inline NSString *MakeNSString(const std::string &str) {
  return [[NSString alloc] initWithBytes:str.data() length:str.size() encoding:NSUTF8StringEncoding];
}

inline std::string MakeString(NSString *str) {
  return str ? std::string([str UTF8String]) : std::string();
}

}  // namespace util
}  // namespace firestore
}  // namespace firebase
